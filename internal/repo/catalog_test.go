package repo

import (
	"context"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/xZenLabs/zen-pm/internal/cabundle"
	"github.com/xZenLabs/zen-pm/internal/httpdiag"
	"github.com/xZenLabs/zen-pm/internal/log"
	"github.com/xZenLabs/zen-pm/internal/repohttp"
	"github.com/xZenLabs/zen-pm/internal/state"
)

func TestCacheInstalledUninstallScriptsSkipsNativeKOReaderPackages(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.AppendInstalled(state.InstalledEntry{ID: "reader-plugin"}); err != nil {
		t.Fatal(err)
	}
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		w.Write([]byte("#!/bin/sh\n"))
	}))
	defer srv.Close()

	New(st).CacheInstalledUninstallScripts([]*CatalogEntry{{
		ID: "reader-plugin", Platforms: []string{"kindle", "koreader"}, UninstallURL: srv.URL,
	}})

	if requests.Load() != 0 {
		t.Fatalf("uninstall script requests = %d, want 0", requests.Load())
	}
	if _, err := os.Stat(st.CachedUninstallScriptPath("reader-plugin")); !os.IsNotExist(err) {
		t.Fatalf("cached uninstall script exists or could not be checked: %v", err)
	}
}

func TestAddRejectsKindleForgeOnUnsupportedPlatform(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}

	err = New(st).Add("KindleForge", "https://kf.penguins184.xyz", UserAddedPriority, "trusted")
	if err == nil || !strings.Contains(err.Error(), "compatible Kindle") {
		t.Fatalf("Add KindleForge error = %v", err)
	}
}

func TestPublicRepoURLRejectsLocalTargets(t *testing.T) {
	for _, value := range []string{
		"file:///etc", "http://localhost:8080", "https://localhost./repo",
		"http://127.0.0.1", "http://10.1.2.3", "http://169.254.169.254",
		"http://100.100.100.100", "http://[::1]", "https://device.local",
		"https://user:pass@example.com", "ftp://example.com",
		"http://[::ffff:127.0.0.1]", "http://[fe80::1%25en0]", "http://0.1.2.3",
		"http://127.1", "http://intranet", "http://2130706433",
		"https://repo..example.org", "https://[repo.example.org]",
		"https://example.org:/repo", "https://example.org:0", "https://example.org:65536",
	} {
		if err := ValidatePublicRepoURL(value); err == nil {
			t.Errorf("allowed unsafe repository URL %q", value)
		}
	}
	for _, value := range []string{
		"https://repo.zen-labs.org", "http://example.com/repo", "https://example.com/asset?token=abc",
		"https://repo.example.org.:8443/a%2Fb?token=a%2Bb", "https://[2606:4700:4700::1111]/repo",
		"https://bücher.example/repo", "https://example.org?next=@other.example",
	} {
		if err := ValidatePublicRepoURL(value); err != nil {
			t.Errorf("rejected public URL %q: %v", value, err)
		}
	}
}

func TestRepoMetadataURL(t *testing.T) {
	for base, want := range map[string]string{
		"https://example.org/path/?token=a": "https://example.org/path/manifest.json?token=a",
		"file:///local repo":                "file:///local repo/manifest.json",
		"http://127.0.0.1:8080":             "http://127.0.0.1:8080/manifest.json",
	} {
		if got, err := repoMetadataURL(base, "manifest.json"); err != nil || got != want {
			t.Errorf("manifest for %q = %q, %v, want %q", base, got, err, want)
		}
	}
	for _, base := range []string{"https://10.0.0.1", "http://169.254.169.254", "https://user@example.com"} {
		if _, err := repoMetadataURL(base, "manifest.json"); err == nil {
			t.Errorf("accepted %q for metadata", base)
		}
	}
}

func TestLocalRepositoryRequiresDevelopmentBuild(t *testing.T) {
	const local = "http://localhost:8000"
	t.Setenv("ZENPM_DEFAULT_REPO_URL", local)
	if _, err := fetchClient(local+"/manifest.json", time.Second); err == nil {
		t.Fatal("runtime configuration enabled the local development repository")
	}
	original := state.DefaultZenLabsRepoURL
	t.Cleanup(func() { state.DefaultZenLabsRepoURL = original })
	state.DefaultZenLabsRepoURL = local
	client, err := fetchClient(local+"/manifest.json", time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if err := ValidatePublicRepoURL(local); err == nil {
		t.Fatal("the browser API accepted the local repository")
	}
	for _, other := range []string{"http://localhost:8001", "https://localhost:8000", "http://user@localhost:8000", "http://device.local:8000"} {
		if _, err := fetchClient(other, time.Second); err == nil {
			t.Errorf("local build accepted %s", other)
		}
	}
	originalRequest, _ := http.NewRequest(http.MethodGet, local+"/asset", nil)
	for _, target := range []string{local + "/new", "http://localhost:9000/new", "http://127.0.0.1:8000/new"} {
		redirect, _ := http.NewRequest(http.MethodGet, target, nil)
		err := client.CheckRedirect(redirect, []*http.Request{originalRequest})
		if (err == nil) != (target == local+"/new") {
			t.Errorf("local redirect to %s returned %v", target, err)
		}
	}
}

func TestPublicFetchPreservesTransportSettings(t *testing.T) {
	client, err := fetchClient("https://repo.zen-labs.org/manifest.json", time.Second)
	if err != nil {
		t.Fatal(err)
	}
	standard := cabundle.Client(time.Second).Transport.(*http.Transport)
	transport := client.Transport.(*http.Transport)
	if transport == standard || transport.Proxy != nil || transport != repohttp.PublicTransport() {
		t.Fatal("public requests must use their own shared, direct transport")
	}
	if transport.ForceAttemptHTTP2 != standard.ForceAttemptHTTP2 ||
		transport.TLSHandshakeTimeout != standard.TLSHandshakeTimeout ||
		transport.TLSClientConfig.RootCAs != standard.TLSClientConfig.RootCAs {
		t.Fatal("public transport lost the device TLS or HTTP protocol settings")
	}
	if client.CheckRedirect == nil {
		t.Fatal("public fetch redirect validation is disabled")
	}
	redirect, _ := http.NewRequest(http.MethodGet, "http://127.0.0.1/private", nil)
	original, _ := http.NewRequest(http.MethodGet, "https://repo.zen-labs.org/manifest.json", nil)
	if err := client.CheckRedirect(redirect, []*http.Request{original}); err == nil {
		t.Fatal("public fetch allowed a redirect to a local address")
	}
}

func TestPublicFetchRejectsCredentialedURL(t *testing.T) {
	_, err := fetchBytesWithTimeout("https://user:pass@example.invalid/manifest.json", time.Second)
	if err == nil || !strings.Contains(err.Error(), "public HTTP(S)") {
		t.Fatalf("credentialed public fetch error = %v, want URL rejection", err)
	}
}

func TestAddRejectsEscapingRepoName(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"../outside", "../../outside", "sub/other", ".."} {
		if err := New(st).Add(name, "https://example.com", UserAddedPriority, "trusted"); err == nil {
			t.Errorf("accepted repository name %q", name)
		}
	}
}

func TestRefreshSkipsKindleForgeOnUnsupportedPlatform(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteRepos([]state.RepoEntry{{
		Name: "KindleForge", URL: "file://" + t.TempDir(), Priority: 10, Trust: "trusted",
	}}); err != nil {
		t.Fatal(err)
	}

	if err := New(st).Refresh(); err != nil {
		t.Fatal(err)
	}
	catalog, err := st.ReadCatalog()
	if err != nil || len(catalog) != 0 {
		t.Fatalf("catalog after skipped KindleForge refresh = %#v, %v", catalog, err)
	}
}

func TestRefreshKeepsCatalogWhenRepositoriesAreUnavailable(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteRepos([]state.RepoEntry{{
		Name: "offline", URL: "file://" + filepath.Join(t.TempDir(), "missing"), Priority: 10,
	}}); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "cached", Name: "Cached", Version: "1.0.0", Repo: "offline", Platforms: []string{"koreader"},
	}}); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteValue(state.CatalogPublishedAtRefreshKey, "1"); err != nil {
		t.Fatal(err)
	}

	err = New(st).Refresh()
	if err == nil {
		t.Fatal("Refresh() succeeded with no reachable repositories")
	}
	if failure := (*RefreshError)(nil); !errors.As(err, &failure) || failure.Partial ||
		len(failure.Failed) != 1 || failure.Failed[0].Name != "offline" {
		t.Fatalf("Refresh() with no reachable repositories should name them without being partial, got %v", err)
	}
	catalog, err := st.ReadCatalog()
	if err != nil {
		t.Fatal(err)
	}
	if len(catalog) != 1 || catalog[0].ID != "cached" {
		t.Fatalf("catalog after failed refresh = %#v, want cached entry", catalog)
	}
	if marker, _ := st.ReadValue(state.CatalogPublishedAtRefreshKey); marker != "1" {
		t.Fatal("failed refresh cleared the metadata refresh requirement")
	}
	if New(st).CatalogAge() < 24*time.Hour {
		t.Fatal("failed refresh marked the cached catalog fresh")
	}
}

func TestRefreshKeepsLoadedReaderBackdropEntries(t *testing.T) {
	refreshStarted := make(chan struct{})
	finishRefresh := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("page") == "1" {
			close(refreshStarted)
			<-finishRefresh
			_, _ = fmt.Fprint(w, `{"images":[{"id":"current","title":"Current"}]}`)
			return
		}
		_, _ = fmt.Fprint(w, `{"images":[{"id":"loaded","title":"Loaded"}]}`)
	}))
	defer srv.Close()
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteRepos([]state.RepoEntry{{Name: "ReaderBackdrop", URL: srv.URL}}); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "readerbackdrop-previous", Repo: "ReaderBackdrop", Platforms: []string{"koreader"},
	}}); err != nil {
		t.Fatal(err)
	}

	m := New(st)
	refreshDone := make(chan error, 1)
	go func() { refreshDone <- m.Refresh() }()
	<-refreshStarted
	_, _, _, loadErr := m.LoadReaderBackdropPage(2, "", "", "", "")
	close(finishRefresh)
	if loadErr != nil {
		t.Fatal(loadErr)
	}
	if err := <-refreshDone; err != nil {
		t.Fatal(err)
	}
	catalog, err := st.ReadCatalog()
	ids := make(map[string]bool, len(catalog))
	for _, entry := range catalog {
		ids[entry.ID] = true
	}
	if err != nil || !ids["readerbackdrop-previous"] || !ids["readerbackdrop-loaded"] || !ids["readerbackdrop-current"] {
		t.Fatalf("catalog after refresh = %#v, %v", catalog, err)
	}
}

func TestReaderBackdropIsOptInAndRemovable(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = fmt.Fprint(w, `{"repo":{"name":"Custom"},"packages":[]}`)
	}))
	defer srv.Close()
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	m := New(st)
	// A lookalike name must not earn trust for another host.
	if err := m.Add("readerbackdrop", "https://example.com/images", UserAddedPriority, "trusted"); err != nil {
		t.Fatal(err)
	}
	repos, err := m.List()
	if err != nil || len(repos) != 2 || repos[1].Name != state.DefaultReaderBackdropRepoName ||
		repos[1].URL != state.DefaultReaderBackdropRepoURL || repos[1].Default {
		t.Fatalf("repos after opting in = %#v, %v", repos, err)
	}

	cached := []state.CatalogEntry{
		{ID: "readerbackdrop-installed", Repo: "ReaderBackdrop", Platforms: []string{"koreader"}},
		{ID: "readerbackdrop-loaded", Repo: "ReaderBackdrop", Platforms: []string{"koreader"}},
		{ID: "custom", Repo: "Custom", Platforms: []string{"koreader"}},
	}
	if err := st.WriteCatalog(cached); err != nil {
		t.Fatal(err)
	}
	if err := st.AppendInstalled(state.InstalledEntry{ID: "readerbackdrop-installed", Repo: "ReaderBackdrop"}); err != nil {
		t.Fatal(err)
	}
	catalogIDs := func() map[string]bool {
		t.Helper()
		catalog, err := st.ReadCatalog()
		if err != nil {
			t.Fatal(err)
		}
		ids := make(map[string]bool, len(catalog))
		for _, entry := range catalog {
			ids[entry.ID] = true
		}
		return ids
	}
	if err := m.Remove(state.DefaultReaderBackdropRepoName); err != nil {
		t.Fatal(err)
	}
	if ids := catalogIDs(); len(ids) != 2 || !ids["readerbackdrop-installed"] || !ids["custom"] {
		t.Fatalf("catalog after removing ReaderBackdrop = %#v", ids)
	}

	// A refresh without the source must not bring loaded pages back.
	if err := st.WriteRepos([]state.RepoEntry{{Name: "Custom", URL: srv.URL}}); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog(cached); err != nil {
		t.Fatal(err)
	}
	if err := m.Refresh(); err != nil {
		t.Fatal(err)
	}
	if ids := catalogIDs(); len(ids) != 1 || !ids["readerbackdrop-installed"] {
		t.Fatalf("catalog after refreshing without ReaderBackdrop = %#v", ids)
	}
}

func TestRefreshKeepsReaderBackdropAddedMeanwhile(t *testing.T) {
	refreshStarted := make(chan struct{})
	finishRefresh := make(chan struct{})
	custom := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		close(refreshStarted)
		<-finishRefresh
		_, _ = fmt.Fprint(w, `{"repo":{"name":"Custom"},"packages":[]}`)
	}))
	defer custom.Close()
	images := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = fmt.Fprint(w, `{"images":[{"id":"loaded","title":"Loaded"}]}`)
	}))
	defer images.Close()
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteRepos([]state.RepoEntry{{Name: "Custom", URL: custom.URL}}); err != nil {
		t.Fatal(err)
	}

	m := New(st)
	refreshDone := make(chan error, 1)
	go func() { refreshDone <- m.Refresh() }()
	<-refreshStarted
	// The user opts in and opens the category before the refresh finishes.
	if err := st.WriteRepos([]state.RepoEntry{{Name: "Custom", URL: custom.URL}, {Name: "ReaderBackdrop", URL: images.URL}}); err != nil {
		t.Fatal(err)
	}
	_, _, _, loadErr := m.LoadReaderBackdropPage(1, "", "", "", "")
	close(finishRefresh)
	if loadErr != nil {
		t.Fatal(loadErr)
	}
	if err := <-refreshDone; err != nil {
		t.Fatal(err)
	}
	catalog, err := st.ReadCatalog()
	if err != nil || len(catalog) != 1 || catalog[0].ID != "readerbackdrop-loaded" {
		t.Fatalf("catalog after refresh = %#v, %v", catalog, err)
	}
}

func TestRefreshPartialAndEmptyCatalogs(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "manifest.json"), []byte(`{"packages":[{"id":"new","name":"New"}]}`), 0644); err != nil {
		t.Fatal(err)
	}
	repos := []state.RepoEntry{{Name: "online", URL: "file://" + dir}, {Name: "offline", URL: "file://" + dir + "/missing"}}
	if err := st.WriteRepos(repos); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{ID: "cached", Repo: "offline"}}); err != nil {
		t.Fatal(err)
	}
	m := New(st)
	var failure *RefreshError
	if err := m.Refresh(); !errors.As(err, &failure) || !failure.Partial ||
		len(failure.Failed) != 1 || failure.Failed[0].Name != "offline" {
		t.Fatalf("partial refresh should name only the unavailable repo, got %v", err)
	}
	catalog, err := m.ReadCatalog()
	if err != nil || len(catalog) != 2 || m.CatalogAge() < 24*time.Hour {
		t.Fatalf("partial catalog = %#v, error = %v, age = %v", catalog, err, m.CatalogAge())
	}
	for _, entry := range catalog {
		if want := map[string]string{"new": "online", "cached": "offline"}[entry.ID]; entry.Repo != want {
			t.Fatalf("partial catalog entry %s came from %q, want %q", entry.ID, entry.Repo, want)
		}
	}
	if err := os.WriteFile(filepath.Join(dir, "manifest.json"), []byte(`{"packages":[]}`), 0644); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{ID: "removed", Repo: "online"}}); err != nil {
		t.Fatal(err)
	}
	if err := m.Refresh(); err == nil {
		t.Fatal("partial refresh should report the unavailable repo")
	}
	if catalog, err := m.ReadCatalog(); err != nil || len(catalog) != 0 {
		t.Fatalf("empty reachable repo retained removed packages: %#v, %v", catalog, err)
	}
	if err := st.AppendInstalled(state.InstalledEntry{ID: "removed", Repo: "online"}); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{ID: "removed", Repo: "online", Category: "screensavers"}}); err != nil {
		t.Fatal(err)
	}
	if err := m.Refresh(); err == nil {
		t.Fatal("partial refresh should report the unavailable repo")
	}
	if catalog, err := m.ReadCatalog(); err != nil || len(catalog) != 1 || catalog[0].Category != "screensavers" {
		t.Fatalf("installed removed package lost its catalog metadata: %#v, %v", catalog, err)
	}
	if err := st.RemoveInstalled("removed"); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteRepos(repos[:1]); err != nil {
		t.Fatal(err)
	}
	if err := m.Refresh(); err != nil {
		t.Fatal(err)
	}
	catalog, err = m.ReadCatalog()
	if err != nil || len(catalog) != 0 || m.CatalogAge() > time.Minute {
		t.Fatalf("empty catalog = %#v, error = %v, age = %v", catalog, err, m.CatalogAge())
	}
}

func TestFilterByPlatformRequiresAllEntryPlatforms(t *testing.T) {
	entries := []*CatalogEntry{
		{ID: "kindle-only", Platforms: []string{"kindle"}},
		{ID: "koreader-only", Platforms: []string{"koreader"}},
		{ID: "kindle-koreader", Platforms: []string{"kindle", "koreader"}},
		{ID: "kobo-koreader", Platforms: []string{"kobo", "koreader"}},
	}

	filtered := FilterByPlatform(entries, "kindle,koreader")

	assertEntryIDs(t, filtered, []string{"kindle-only", "koreader-only", "kindle-koreader"})
}

func TestFilterByPlatformExcludesMultiPlatformEntryWhenAnyRequirementMissing(t *testing.T) {
	entries := []*CatalogEntry{
		{ID: "kindle-only", Platforms: []string{"kindle"}},
		{ID: "kindle-koreader", Platforms: []string{"kindle", "koreader"}},
	}

	filtered := FilterByPlatform(entries, "kindle")

	assertEntryIDs(t, filtered, []string{"kindle-only"})
}

func TestFilterByPlatformDoesNotShowKindleKoreaderOnKoboKoreader(t *testing.T) {
	entries := []*CatalogEntry{
		{ID: "koreader-only", Platforms: []string{"koreader"}},
		{ID: "kobo-only", Platforms: []string{"kobo"}},
		{ID: "kindle-koreader", Platforms: []string{"kindle", "koreader"}},
	}

	filtered := FilterByPlatform(entries, "kobo,koreader")

	assertEntryIDs(t, filtered, []string{"koreader-only", "kobo-only"})
}

func TestFilterByPlatformTreatsKindleForgeAsKindle(t *testing.T) {
	entries := []*CatalogEntry{
		{ID: "kindle-only", Platforms: []string{"kindle"}},
		{ID: "kindleforge-only", Platforms: []string{"kindleforge"}},
	}

	filtered := FilterByPlatform(entries, "kindle")

	assertEntryIDs(t, filtered, []string{"kindle-only", "kindleforge-only"})
}

func TestFilterByPlatformSupportsAndroidKoreader(t *testing.T) {
	entries := []*CatalogEntry{
		{ID: "android-only", Platforms: []string{"android"}},
		{ID: "android-koreader", Platforms: []string{"android", "koreader"}},
		{ID: "not-android", Platforms: []string{"koreader"}, IncompatiblePlatforms: []string{"android", "host"}},
		{ID: "host-only", Platforms: []string{"host"}},
	}

	filtered := FilterByPlatform(entries, "android,koreader")

	assertEntryIDs(t, filtered, []string{"android-only", "android-koreader"})

	filtered = FilterByPlatform(entries, "host,koreader")

	assertEntryIDs(t, filtered, []string{"host-only"})
}

func TestKindleForgeCategoryUsesFirstMappedTag(t *testing.T) {
	got := kindleForgeCategory([]string{"unknown", "Audio", "Games"})
	if got != "media" {
		t.Fatalf("kindleForgeCategory() = %q, want %q", got, "media")
	}
}

func TestParseKindleForgeCatalogMapsTagsToCategory(t *testing.T) {
	entries := parseKindleForgeCatalog("KindleForge", "https://example.invalid", 1, []kfRegistryEntry{
		{URI: "notebook", Tags: []string{"tools", "games"}},
	})

	if len(entries) != 1 {
		t.Fatalf("got %d entries, want 1", len(entries))
	}
	if entries[0].Category != "utility" {
		t.Fatalf("Category = %q, want %q", entries[0].Category, "utility")
	}
	if entries[0].InstallURL != "https://example.invalid/notebook/install.sh" {
		t.Fatalf("InstallURL = %q", entries[0].InstallURL)
	}
	if entries[0].UninstallURL != "https://example.invalid/notebook/uninstall.sh" {
		t.Fatalf("UninstallURL = %q", entries[0].UninstallURL)
	}
}

func TestFetchCatalogUsesKindleForgeRegistryOnly(t *testing.T) {
	var manifestRequests int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/manifest.json":
			atomic.AddInt32(&manifestRequests, 1)
			http.Error(w, "manifest should not be fetched", http.StatusInternalServerError)
		case "/registry.json":
			w.Header().Set("Content-Type", "application/json")
			w.Write([]byte(`[{"name":"Notebook","uri":"notebook","tags":["tools"]}]`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	entries, err := FetchCatalog("KindleForge", srv.URL, 1, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if got := atomic.LoadInt32(&manifestRequests); got != 0 {
		t.Fatalf("manifest requests = %d, want 0", got)
	}
	assertEntryIDs(t, entries, []string{"notebook"})
}

func TestFetchCatalogUsesReaderBackdropAPI(t *testing.T) {
	var requested string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requested = r.URL.RequestURI()
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"images":[
			{"id":"abc123","title":"Moonlight","description":null,"imageUrl":"https://utfs.io/image","thumbnailUrl":"https://utfs.io/thumb","thumbHash":null,"device":"Kobo Clara","downloads":42,"views":50,"createdAt":"2026-09-10T12:00:00.000Z","tags":["books"],"author":{"id":"u1","name":"Artist"},"pageUrl":"https://readerbackdrop.com/backgrounds/abc123"},
			{"id":"wallpaper","title":"Zen","imageUrl":"https://utfs.io/wallpaper","device":null,"tags":["ZEN-WALLPAPER"],"author":null},
			{"id":"hidden","title":"Hidden","imageUrl":"https://utfs.io/hidden","tags":["art","NSFW"]}
		]}`))
	}))
	defer srv.Close()

	entries, err := FetchCatalog("ReaderBackdrop", srv.URL, 42, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if requested != "/api/open/v1/images?sortBy=downloads&limit=24&page=1" {
		t.Fatalf("requested %q", requested)
	}
	if len(entries) != 2 {
		t.Fatalf("entries = %#v", entries)
	}
	entry := entries[0]
	if entry.ID != "readerbackdrop-abc123" || entry.Name != "Moonlight" || entry.Category != "screensavers" || entry.Priority != 42 {
		t.Fatalf("entry = %#v", entry)
	}
	if entry.Source != "https://readerbackdrop.com/backgrounds/abc123" || entry.Author != "Artist" || entry.IconURL != "https://utfs.io/thumb" {
		t.Fatalf("source/icon = %q, %q", entry.Source, entry.IconURL)
	}
	for _, want := range []string{`"asset":"Moonlight"`, `"url":"https://utfs.io/image"`} {
		if !strings.Contains(entry.Assets, want) {
			t.Fatalf("assets = %q, want %q", entry.Assets, want)
		}
	}
	if entries[1].Category != "wallpapers" {
		t.Fatalf("wallpaper category = %q", entries[1].Category)
	}
}

func TestLoadReaderBackdropPageAddsSearchResults(t *testing.T) {
	var requested string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requested = r.URL.RequestURI()
		_, _ = w.Write([]byte(`{"images":[{"id":"page2","title":"Moon Library","imageUrl":"https://example.invalid/moon.png"}],"total":123,"totalPages":3,"currentPage":2}`))
	}))
	defer srv.Close()

	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteRepos([]state.RepoEntry{{Name: "ReaderBackdrop", URL: srv.URL, Priority: 100}}); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{ID: "existing", Name: "Existing", Repo: "ZenLabs"}}); err != nil {
		t.Fatal(err)
	}
	totalPages, total, ids, err := New(st).LoadReaderBackdropPage(2, "moon library#@127.0.0.1/?x=1&", "black and white#@127.0.0.1", "", "")
	if err != nil {
		t.Fatal(err)
	}
	if requested != "/api/open/v1/images?sortBy=downloads&limit=24&page=2&search=moon+library%23%40127.0.0.1%2F%3Fx%3D1%26&tag=black+and+white%23%40127.0.0.1" {
		t.Fatalf("requested %q", requested)
	}
	if totalPages != 3 {
		t.Fatalf("total pages = %d", totalPages)
	}
	if total != 123 {
		t.Fatalf("total images = %d", total)
	}
	if len(ids) != 1 || ids[0] != "readerbackdrop-page2" {
		t.Fatalf("package IDs = %v", ids)
	}
	catalog, err := st.ReadCatalog()
	if err != nil || len(catalog) != 2 {
		t.Fatalf("catalog = %#v, %v", catalog, err)
	}
}

func TestReaderBackdropDateSort(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("sortBy") != "newest" || r.URL.Query().Get("tag") != "zen-wallpaper" {
			t.Errorf("query = %s", r.URL.RawQuery)
		}
		fmt.Fprintf(w, `{"images":[{"id":"page%s"}],"total":25,"totalPages":2}`, r.URL.Query().Get("page"))
	}))
	defer srv.Close()
	for _, tc := range []struct {
		sort string
		page int
		want string
	}{
		{"createdAt", 1, "readerbackdrop-page1"},
		{"oldest", 1, "readerbackdrop-page2"},
		{"oldest", 2, "readerbackdrop-page1"},
	} {
		entries, pages, total, err := fetchReaderBackdropPage("ReaderBackdrop", srv.URL, 10, t.TempDir(), tc.page, "", "zen-wallpaper", tc.sort, "")
		if err != nil || pages != 2 || total != 25 || len(entries) != 1 || entries[0].ID != tc.want {
			t.Fatalf("%s page %d: entries=%v pages=%d total=%d err=%v", tc.sort, tc.page, entries, pages, total, err)
		}
	}
}

func TestReaderBackdropFollowsTotalPages(t *testing.T) {
	// 3281 images, as the site had on 2026-12-10: 137 pages of 24. capped
	// answers every later page with page 100, as the API did on 2026-12-08.
	var capped atomic.Bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		page, _ := strconv.Atoi(r.URL.Query().Get("page"))
		if r.URL.Query().Get("limit") != "24" {
			t.Errorf("query = %s", r.URL.RawQuery)
		}
		if capped.Load() {
			page = min(page, 100)
		}
		if page > 137 {
			fmt.Fprintf(w, `{"images":[],"total":3281,"totalPages":137,"currentPage":%d}`, page)
			return
		}
		fmt.Fprintf(w, `{"images":[{"id":"%d"}],"total":3281,"totalPages":137,"currentPage":%d}`, page, page)
	}))
	defer srv.Close()
	for _, tc := range []struct {
		capped bool
		sort   string
		page   int
		want   string
		pages  int
	}{
		{false, "downloads", 137, "readerbackdrop-137", 137},
		{false, "downloads", 138, "", 137},
		{false, "oldest", 1, "readerbackdrop-137", 137},
		{false, "oldest", 137, "readerbackdrop-1", 137},
		// A page past the last one served is not shown again.
		{true, "downloads", 100, "readerbackdrop-100", 137},
		{true, "downloads", 101, "", 100},
		{true, "oldest", 1, "readerbackdrop-100", 100},
		{true, "oldest", 38, "readerbackdrop-63", 100},
		{true, "oldest", 100, "readerbackdrop-1", 100},
		{true, "oldest", 101, "", 100},
	} {
		capped.Store(tc.capped)
		entries, pages, total, err := fetchReaderBackdropPage("ReaderBackdrop", srv.URL, 10, t.TempDir(), tc.page, "", "", tc.sort, "")
		got := ""
		if len(entries) == 1 {
			got = entries[0].ID
		}
		if err != nil || pages != tc.pages || total != 3281 || len(entries) > 1 || got != tc.want {
			t.Fatalf("capped=%t %s page %d: entries=%v pages=%d total=%d err=%v", tc.capped, tc.sort, tc.page, entries, pages, total, err)
		}
	}
}

func TestReaderBackdropCollections(t *testing.T) {
	var imageRequests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/open/v1/collections":
			if r.URL.RawQuery != "limit=24&page=2&sortBy=likes&search=book" {
				t.Errorf("query = %s", r.URL.RawQuery)
			}
			io.WriteString(w, `{"collections":[{"id":"books","name":"Books","imageCount":101,"tags":["reading"]},{"id":"hidden","name":"Hidden","tags":["nsfw"]},{"id":"a/b","name":"Bad"}],"total":26,"totalPages":2,"currentPage":2}`)
		case "/api/open/v1/collections/books":
			imageRequests.Add(1)
			if r.URL.Query().Get("limit") != "24" {
				t.Errorf("collection images query = %s", r.URL.RawQuery)
			}
			page, _ := strconv.Atoi(r.URL.Query().Get("page"))
			fmt.Fprintf(w, `{"collection":{"id":"books"},"images":[{"id":"collection%d"},{"id":"hidden","tags":["nsfw"]}],"imagesTotal":25,"imagesTotalPages":2,"imagesPage":%d}`, page, min(page, 2))
		case "/api/open/v1/collections/empty":
			io.WriteString(w, `{"collection":{"id":"empty"},"images":[],"imagesTotal":0,"imagesTotalPages":0,"imagesPage":1}`)
		default:
			t.Errorf("unexpected path %s", r.URL.Path)
		}
	}))
	defer srv.Close()
	collections, pages, err := fetchReaderBackdropCollections(srv.URL, t.TempDir(), 2, " book ", "likes")
	if err != nil || pages != 2 || len(collections) != 1 || collections[0].ID != "books" || collections[0].ImageCount != 101 {
		t.Fatalf("collections=%v pages=%d err=%v", collections, pages, err)
	}
	for page, want := range map[int]string{1: "readerbackdrop-collection1", 2: "readerbackdrop-collection2", 3: ""} {
		entries, pages, total, err := fetchReaderBackdropPage("ReaderBackdrop", srv.URL, 10, t.TempDir(), page, "", "", "createdAt", "books")
		got := ""
		if len(entries) == 1 {
			got = entries[0].ID
		}
		if err != nil || pages != 2 || total != 25 || len(entries) > 1 || got != want {
			t.Fatalf("page %d: entries=%v pages=%d total=%d err=%v", page, entries, pages, total, err)
		}
	}
	if imageRequests.Load() != 3 {
		t.Fatalf("collection image requests = %d", imageRequests.Load())
	}
	entries, pages, total, err := fetchReaderBackdropPage("ReaderBackdrop", srv.URL, 10, t.TempDir(), 1, "", "", "", "empty")
	if err != nil || pages != 1 || total != 0 || len(entries) != 0 {
		t.Fatalf("empty collection: entries=%v pages=%d total=%d err=%v", entries, pages, total, err)
	}
}

func TestReaderBackdropPopularTags(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("sortBy") == "popular" {
			io.WriteString(w, `{"tags":[{"name":"png","imageCount":898},{"name":"NSFW","imageCount":5},{"name":" "}],"totalPages":127}`)
			return
		}
		io.WriteString(w, `{"tags":[{"name":"abstract","imageCount":3}],"totalPages":127}`)
	}))
	defer srv.Close()
	tags, pages, err := fetchReaderBackdropTags(srv.URL, t.TempDir(), 1, "", "popular")
	if err != nil || pages != 127 || len(tags) != 1 || tags[0].Name != "png" || tags[0].ImageCount != 898 {
		t.Fatalf("popular tags = %v, %d, %v", tags, pages, err)
	}
	tags, _, err = fetchReaderBackdropTags(srv.URL, t.TempDir(), 1, "", "name")
	if err != nil || len(tags) != 1 || tags[0].Name != "abstract" {
		t.Fatalf("tags by name = %v, %v", tags, err)
	}
}

func TestFetchCatalogFallbackLogNamesActualRepository(t *testing.T) {
	logPath := filepath.Join(t.TempDir(), "zenpm.log")
	log.Init(logPath)
	defer log.Init("")

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/registry.json" {
			w.Write([]byte(`[{"name":"Notebook","uri":"notebook"}]`))
			return
		}
		http.NotFound(w, r)
	}))
	defer srv.Close()

	if _, err := FetchCatalog("ZenLabs", srv.URL, 1, t.TempDir()); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatal(err)
	}
	logs := string(data)
	if !strings.Contains(logs, "Fetching registry for repo ZenLabs:") {
		t.Fatalf("log = %q, want actual repository name", logs)
	}
	if strings.Contains(logs, "Fetching KindleForge registry") {
		t.Fatalf("log = %q, contains misleading KindleForge label", logs)
	}
}

func TestRegistryFallbackSkipsTransportErrors(t *testing.T) {
	transportErr := fmt.Errorf("clock hint: %w", &url.Error{
		Op:  "Get",
		URL: "https://repo.example/manifest.json",
		Err: fmt.Errorf("TLS certificate validation failed"),
	})
	if shouldTryRegistryFallback(transportErr) {
		t.Fatal("transport error triggered registry fallback")
	}
	if !shouldTryRegistryFallback(fmt.Errorf("HTTP 404 Not Found")) {
		t.Fatal("HTTP response error did not trigger registry fallback")
	}
}

func TestAddTLSClockHintExplainsNotYetValidCertificate(t *testing.T) {
	now := time.Date(2012, time.January, 15, 15, 38, 23, 0, time.UTC)
	notBefore := time.Date(2026, time.July, 17, 4, 51, 13, 0, time.UTC)
	certErr := x509.CertificateInvalidError{
		Cert:   &x509.Certificate{NotBefore: notBefore, NotAfter: notBefore.Add(90 * 24 * time.Hour)},
		Reason: x509.Expired,
	}
	err := addTLSClockHint(fmt.Errorf("request failed: %w", certErr), now)

	for _, want := range []string{"device clock appears incorrect", now.Format(time.RFC3339), notBefore.Format(time.RFC3339), "sync the device date and time"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("error = %q, want %q", err, want)
		}
	}
}

func TestAddDNSHintExplainsLookupTimeout(t *testing.T) {
	dnsErr := &net.DNSError{Err: "i/o timeout", Name: "github.com", Server: "192.168.1.1:53", IsTimeout: true}
	err := addDNSHint(fmt.Errorf("Get \"https://github.com/x\": %w", dnsErr))

	for _, want := range []string{"could not look up github.com", "check the network connection and DNS settings", "192.168.1.1:53"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("error = %q, want %q", err, want)
		}
	}
	if !errors.As(err, &dnsErr) {
		t.Fatalf("hint dropped wrapped DNS error: %v", err)
	}

	notFound := fmt.Errorf("lookup: %w", &net.DNSError{Err: "no such host", Name: "example.invalid", IsNotFound: true})
	if got := addDNSHint(notFound); got != notFound {
		t.Fatalf("not-found error changed to %q", got)
	}
}

func TestAddDNSHintExplainsTemporaryFailure(t *testing.T) {
	dnsErr := &net.DNSError{Err: "server misbehaving", Name: "github.com", IsTemporary: true}
	err := addDNSHint(dnsErr)
	if !errors.Is(err, dnsErr) || !strings.Contains(err.Error(), "check the network connection and DNS settings") || strings.Contains(err.Error(), "did not respond") {
		t.Fatalf("temporary DNS error hint = %v", err)
	}
}

func TestAddTLSClockHintLeavesExpiredCertificateErrorUnchanged(t *testing.T) {
	now := time.Date(2026, time.August, 4, 0, 0, 0, 0, time.UTC)
	certErr := x509.CertificateInvalidError{
		Cert:   &x509.Certificate{NotBefore: now.Add(-48 * time.Hour), NotAfter: now.Add(-24 * time.Hour)},
		Reason: x509.Expired,
	}
	err := fmt.Errorf("request failed: %w", certErr)

	if got := addTLSClockHint(err, now); got != err {
		t.Fatalf("expired certificate error changed to %q", got)
	}
}

func TestFetchCatalogIncludesHTTPFailureDetail(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if got := r.Header.Get("User-Agent"); got != httpdiag.UserAgent {
			t.Errorf("User-Agent = %q", got)
		}
		if got := r.Header.Get("Accept"); got != "application/json, text/plain, */*" {
			t.Errorf("Accept = %q", got)
		}
		w.WriteHeader(http.StatusForbidden)
		w.Write([]byte("blocked by test WAF"))
	}))
	defer srv.Close()

	_, err := FetchCatalog("blocked", srv.URL, 10, t.TempDir())
	if err == nil || !strings.Contains(err.Error(), "blocked by test WAF") {
		t.Fatalf("FetchCatalog() error = %v, want HTTP failure detail", err)
	}
}

func TestFetchHTTPBytesRetriesHeaderTimeout(t *testing.T) {
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if requests.Add(1) == 1 {
			time.Sleep(100 * time.Millisecond)
			return
		}
		w.Write([]byte("package data"))
	}))
	defer srv.Close()

	data, err := fetchHTTPBytes(srv.URL, &http.Client{Timeout: 25 * time.Millisecond}, 2)
	if err != nil {
		t.Fatal(err)
	}
	if string(data) != "package data" {
		t.Fatalf("FetchHTTPBytes() = %q", data)
	}
	if got := requests.Load(); got != 2 {
		t.Fatalf("requests = %d, want 2", got)
	}
}

func TestFetchHTTPBytesRetriesTransientStatus(t *testing.T) {
	for _, status := range []int{http.StatusRequestTimeout, http.StatusServiceUnavailable} {
		t.Run(fmt.Sprint(status), func(t *testing.T) {
			var requests atomic.Int32
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if requests.Add(1) == 1 {
					w.WriteHeader(status)
					return
				}
				_, _ = w.Write([]byte("package data"))
			}))
			defer srv.Close()

			data, err := fetchHTTPBytes(srv.URL, srv.Client(), 2)
			if err != nil || string(data) != "package data" {
				t.Fatalf("fetchHTTPBytes() = %q, %v", data, err)
			}
			if got := requests.Load(); got != 2 {
				t.Fatalf("requests = %d, want 2", got)
			}
		})
	}
}

func TestFetchHTTPBytesHonoursRetryAfter(t *testing.T) {
	for _, tc := range []struct {
		name       string
		status     int
		retryAfter string
		requests   int32
		minElapsed time.Duration
	}{
		// Asking again at once is what a 429 objects to.
		{"rate limit without a wait", http.StatusTooManyRequests, "", 1, 0},
		{"short wait", http.StatusTooManyRequests, "1", 2, time.Second},
		{"long wait", http.StatusTooManyRequests, "120", 1, 0},
		{"long maintenance", http.StatusServiceUnavailable, "3600", 1, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var requests atomic.Int32
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if requests.Add(1) == 1 {
					if tc.retryAfter != "" {
						w.Header().Set("Retry-After", tc.retryAfter)
					}
					w.WriteHeader(tc.status)
					return
				}
				_, _ = w.Write([]byte("package data"))
			}))
			defer srv.Close()

			started := time.Now()
			data, err := fetchHTTPBytes(srv.URL, srv.Client(), 2)
			if got := requests.Load(); got != tc.requests {
				t.Fatalf("requests = %d, want %d", got, tc.requests)
			}
			if elapsed := time.Since(started); elapsed < tc.minElapsed || tc.minElapsed == 0 && elapsed > time.Second {
				t.Fatalf("took %s, want at least %s and no long wait", elapsed, tc.minElapsed)
			}
			if tc.requests == 1 {
				var status *httpdiag.StatusError
				if !errors.As(err, &status) || status.StatusCode != tc.status {
					t.Fatalf("error = %v, want HTTP %d", err, tc.status)
				}
			} else if err != nil || string(data) != "package data" {
				t.Fatalf("fetchHTTPBytes() = %q, %v", data, err)
			}
		})
	}
}

func TestFetchToFileDiscardsPartialDownloadBeforeRetry(t *testing.T) {
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if requests.Add(1) == 1 {
			w.Header().Set("Content-Length", "12")
			_, _ = w.Write([]byte("partial"))
			return
		}
		_, _ = w.Write([]byte("complete"))
	}))
	defer srv.Close()
	file, err := os.CreateTemp(t.TempDir(), "asset-*")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if err := FetchToFile(srv.URL, file); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(file.Name())
	if err != nil || string(data) != "complete" || requests.Load() != 2 {
		t.Fatalf("download = %q, requests = %d, error = %v", data, requests.Load(), err)
	}
}

func TestFetchHTTPBytesRejectsNon2xx(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNotModified)
	}))
	defer srv.Close()

	if _, err := fetchHTTPBytes(srv.URL, srv.Client(), 1); err == nil || !strings.Contains(err.Error(), "304") {
		t.Fatalf("fetchHTTPBytes() error = %v, want HTTP 304", err)
	}
}

func TestRetryableFetchErrorIncludesResetAndEOF(t *testing.T) {
	for _, err := range []error{
		fmt.Errorf("read failed: %w", syscall.ECONNRESET),
		fmt.Errorf("read failed: %w", syscall.ECONNABORTED),
		fmt.Errorf("connect failed: %w", syscall.ENETUNREACH),
		fmt.Errorf("connect failed: %w", syscall.EHOSTUNREACH),
		io.EOF,
		io.ErrUnexpectedEOF,
	} {
		if !retryableFetchError(err) {
			t.Errorf("retryableFetchError(%v) = false", err)
		}
	}
}

func TestFetchToFileContextStopsDuringRetryWait(t *testing.T) {
	oldDelay := packageDownloadRetryDelay
	packageDownloadRetryDelay = time.Hour
	defer func() { packageDownloadRetryDelay = oldDelay }()

	ctx, cancel := context.WithCancel(context.Background())
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		w.WriteHeader(http.StatusServiceUnavailable)
		time.AfterFunc(10*time.Millisecond, cancel)
	}))
	defer srv.Close()

	file, err := os.CreateTemp(t.TempDir(), "asset")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	done := make(chan error, 1)
	go func() { done <- FetchToFileContext(ctx, srv.URL, file) }()
	select {
	case err = <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("FetchToFileContext kept waiting to retry after cancel")
	}
	if err != context.Canceled || requests.Load() != 1 {
		t.Fatalf("err = %v, requests = %d; want context.Canceled after 1", err, requests.Load())
	}
}

func TestFetchToFileRetriesThroughTransientFailures(t *testing.T) {
	oldDelay := packageDownloadRetryDelay
	packageDownloadRetryDelay = time.Millisecond
	defer func() { packageDownloadRetryDelay = oldDelay }()

	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if requests.Add(1) < packageDownloadAttempts {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.Write([]byte("payload"))
	}))
	defer srv.Close()

	file, err := os.CreateTemp(t.TempDir(), "asset")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if err := FetchToFile(srv.URL, file); err != nil {
		t.Fatalf("FetchToFile() error = %v", err)
	}
	if requests.Load() != packageDownloadAttempts {
		t.Fatalf("requests = %d, want %d", requests.Load(), packageDownloadAttempts)
	}
	data, err := os.ReadFile(file.Name())
	if err != nil || string(data) != "payload" {
		t.Fatalf("file = %q, %v; want payload", data, err)
	}
}

func TestPackageFetchTimeoutAccommodatesSlowKindleTransfers(t *testing.T) {
	if packageFetchTimeout < 10*time.Minute || packageFetchTimeout <= repositoryFetchTimeout {
		t.Fatalf("package timeout = %s, repository timeout = %s", packageFetchTimeout, repositoryFetchTimeout)
	}
}

func TestCatalogSourceAssetRoundTrip(t *testing.T) {
	featuredOrder := 10
	entry := &CatalogEntry{
		Repo:                  "ZenLabs",
		Priority:              10,
		ID:                    "sudoku-koplugin",
		Name:                  "Sudoku",
		Version:               "1.2.1",
		InstallURL:            "install.sh",
		Source:                "omer-faruq/sudoku.koplugin",
		SourceAsset:           "sudoku.koplugin.zip",
		SourceType:            "release",
		SourceURL:             "https://example.invalid/source.zip",
		Stars:                 "42",
		Assets:                `[{"arch":"arm","asset":"pkg.zip","url":"https://example.invalid/pkg.zip","size":"12"}]`,
		Constraints:           `{"abi":["hf","sf"]}`,
		Conflicts:             []string{"zen-ui"},
		IncompatiblePlatforms: []string{"android", "host"},
		FeaturedOrder:         &featuredOrder,
		ReadmeURL:             "https://example.invalid/readme.md",
		VersionsURL:           "https://example.invalid/versions.json",
		ReleaseNotesURL:       "https://example.invalid/release-notes.md",
		PrereleaseNotesURL:    "https://example.invalid/prerelease-notes.md",
		PrereleaseVersion:     "1.3.0-rc.1",
		AlphaVersion:          "1.3.0-alpha1",
		PluginModule:          "zenos",
		PluginModuleAliases:   []string{"zen_ui"},
		SourceAssetAliases:    []string{"zen_ui.koplugin.zip"},
	}

	got, err := parseCatalogLine(entry.serialize())
	if err != nil {
		t.Fatal(err)
	}
	if got.SourceAsset != entry.SourceAsset {
		t.Fatalf("SourceAsset = %q, want %q", got.SourceAsset, entry.SourceAsset)
	}
	if got.Stars != entry.Stars {
		t.Fatalf("Stars = %q, want %q", got.Stars, entry.Stars)
	}
	if got.FeaturedOrder == nil || *got.FeaturedOrder != featuredOrder {
		t.Fatalf("FeaturedOrder = %v, want %d", got.FeaturedOrder, featuredOrder)
	}
	if got.PluginModule != "zenos" || len(got.PluginModuleAliases) != 1 || got.PluginModuleAliases[0] != "zen_ui" || len(got.SourceAssetAliases) != 1 || got.SourceAssetAliases[0] != "zen_ui.koplugin.zip" {
		t.Fatalf("plugin identity aliases = %#v", got)
	}
	if got.SourceType != entry.SourceType || got.SourceURL != entry.SourceURL || got.Assets != entry.Assets || got.Constraints != entry.Constraints || got.ReadmeURL != entry.ReadmeURL || got.VersionsURL != entry.VersionsURL || got.ReleaseNotesURL != entry.ReleaseNotesURL || got.PrereleaseNotesURL != entry.PrereleaseNotesURL || got.PrereleaseVersion != entry.PrereleaseVersion || got.AlphaVersion != entry.AlphaVersion || len(got.Conflicts) != 1 || got.Conflicts[0] != "zen-ui" || len(got.IncompatiblePlatforms) != 2 || got.IncompatiblePlatforms[0] != "android" || got.IncompatiblePlatforms[1] != "host" {
		t.Fatalf("round trip = %#v, want source/assets fields from %#v", got, entry)
	}
}

func TestParseZenPMCatalogDerivesPluginModuleFromSource(t *testing.T) {
	manifest := manifestJSON{}
	if err := json.Unmarshal([]byte(`{
		"packages": [{
			"id": "zlibrary-2",
			"name": "Zlibrary",
			"version": "1.0.41",
			"platforms": ["koreader"],
			"source": "https://github.com/ZlibraryKO/zlibrary.koplugin",
			"source_asset": "zlibrary_plugin_v1.0.41.zip"
		}]
	}`), &manifest); err != nil {
		t.Fatal(err)
	}

	entries := parseZenPMCatalog("ZenLabs", "https://example.invalid/repo", 10, manifest)
	if len(entries) != 1 || entries[0].PluginModule != "zlibrary" {
		t.Fatalf("entries = %#v, want zlibrary plugin module", entries)
	}
}

func TestCatalogEntryDerivesPluginModuleFromVersionedAsset(t *testing.T) {
	for _, test := range []struct {
		asset, version, module string
	}{
		{"foot-cream-v1.8.3.koplugin.zip", "1.8.3", "foot-cream"},
		{"remote_turner-1.6.8.koplugin.zip", "1.6.8", "remote_turner"},
		{"paperdots_v6.3.koplugin.zip", "6.3", "paperdots"},
		{"paperdots_6.3.koplugin.zip", "v6.3", "paperdots"},
	} {
		entry := CatalogEntry{SourceAsset: test.asset, Version: test.version}
		entry.ensurePluginModule()
		if entry.PluginModule != test.module {
			t.Fatalf("module for %q = %q, want %q", test.asset, entry.PluginModule, test.module)
		}
	}
}

func TestParseZenPMCatalogPreservesPluginIdentityAliases(t *testing.T) {
	manifest := manifestJSON{}
	if err := json.Unmarshal([]byte(`{
		"packages": [{
			"id": "zen-ui",
			"name": "ZenOS",
			"version": "3.0.0",
			"platforms": ["koreader"],
			"source_asset": "zenos.koplugin.zip",
			"source_asset_aliases": ["zen_ui.koplugin.zip"],
			"plugin_module": "zenos",
			"plugin_module_aliases": ["zen_ui"]
		}]
	}`), &manifest); err != nil {
		t.Fatal(err)
	}

	entries := parseZenPMCatalog("ZenLabs", "https://example.invalid/repo", 10, manifest)
	if len(entries) != 1 || entries[0].PluginModule != "zenos" || len(entries[0].PluginModuleAliases) != 1 || entries[0].PluginModuleAliases[0] != "zen_ui" || len(entries[0].SourceAssetAliases) != 1 || entries[0].SourceAssetAliases[0] != "zen_ui.koplugin.zip" {
		t.Fatalf("entries = %#v", entries)
	}
}

func TestFromStateCatalogDerivesMissingPluginModule(t *testing.T) {
	entries := fromStateCatalog([]state.CatalogEntry{{
		ID: "zlibrary-2", Platforms: []string{"koreader"},
		Source: "https://github.com/ZlibraryKO/zlibrary.koplugin", SourceAsset: "zlibrary_plugin_v1.0.41.zip",
	}})
	if len(entries) != 1 || entries[0].PluginModule != "zlibrary" {
		t.Fatalf("entries = %#v, want zlibrary plugin module", entries)
	}
}

func TestParseZenPMCatalogIncludesManifestDBFields(t *testing.T) {
	manifest := manifestJSON{}
	if err := json.Unmarshal([]byte(`{
		"packages": [
			{
				"id": "koreader-rsvp-plugin",
				"name": "Koreader Rsvp Plugin",
				"version": "0.0.0-source",
				"platforms": ["koreader"],
				"install_url": "packages/koreader/install-plugin.sh",
				"uninstall_url": "packages/koreader/uninstall-plugin.sh",
				"source": "https://github.com/karpushchenko/koreader-rsvp-plugin",
				"source_type": "source",
				"source_url": "https://codeload.github.com/karpushchenko/koreader-rsvp-plugin/zip/refs/heads/main",
				"readme_url": "packages/koreader/koreader-rsvp-plugin/README.md",
				"versions_url": "packages/koreader/koreader-rsvp-plugin/versions.json",
				"release_notes_url": "packages/koreader/koreader-rsvp-plugin/RELEASE_NOTES.md",
				"prerelease_version": "1.1.0-rc.1",
				"alpha_version": "1.1.0-alpha1",
				"prerelease_notes_url": "packages/koreader/koreader-rsvp-plugin/PRERELEASE_NOTES.md",
				"published_at": "2026-07-24T12:00:00Z",
				"featured_order": 10,
				"stars": "31",
				"assets": [{"arch":"arm","asset":"plugin.zip","url":"packages/koreader/plugin.zip","size":"12"}],
				"constraints": {"abi":["hf","sf"]},
				"conflicts": ["zen-ui"],
				"incompatible_platforms": ["android", "host"],
				"launcher": {"kobo":{"type":"nickelmenu"}}
			},
			{
				"id": "koreader-null-stars",
				"name": "Koreader Null Stars",
				"version": "0.0.0-source",
				"platforms": ["koreader"],
				"install_url": "packages/koreader/install-plugin.sh",
				"stars": null
			},
			{
				"id": "kindle-browser",
				"name": "Kindle Browser",
				"version": "1.0.0",
				"platforms": ["kindle"]
			}
		]
	}`), &manifest); err != nil {
		t.Fatal(err)
	}

	entries := parseZenPMCatalog("ZenLabs", "https://example.invalid/repo", 10, manifest)
	if len(entries) != 3 {
		t.Fatalf("got %d entries, want 3", len(entries))
	}
	if entries[0].Stars != "31" {
		t.Fatalf("Stars = %q, want %q", entries[0].Stars, "31")
	}
	if entries[0].SourceType != "source" {
		t.Fatalf("SourceType = %q, want source", entries[0].SourceType)
	}
	if entries[0].SourceURL != "https://codeload.github.com/karpushchenko/koreader-rsvp-plugin/zip/refs/heads/main" {
		t.Fatalf("SourceURL = %q", entries[0].SourceURL)
	}
	if entries[0].ReadmeURL != "https://example.invalid/repo/packages/koreader/koreader-rsvp-plugin/README.md" {
		t.Fatalf("ReadmeURL = %q", entries[0].ReadmeURL)
	}
	if entries[0].VersionsURL != "https://example.invalid/repo/packages/koreader/koreader-rsvp-plugin/versions.json" {
		t.Fatalf("VersionsURL = %q", entries[0].VersionsURL)
	}
	if entries[0].ReleaseNotesURL != "https://example.invalid/repo/packages/koreader/koreader-rsvp-plugin/RELEASE_NOTES.md" {
		t.Fatalf("ReleaseNotesURL = %q", entries[0].ReleaseNotesURL)
	}
	if entries[0].PrereleaseNotesURL != "https://example.invalid/repo/packages/koreader/koreader-rsvp-plugin/PRERELEASE_NOTES.md" || entries[0].PrereleaseVersion != "1.1.0-rc.1" {
		t.Fatalf("prerelease notes = %q / %q", entries[0].PrereleaseNotesURL, entries[0].PrereleaseVersion)
	}
	if entries[0].AlphaVersion != "1.1.0-alpha1" {
		t.Fatalf("AlphaVersion = %q", entries[0].AlphaVersion)
	}
	if entries[0].PublishedAt != "2026-07-24T12:00:00Z" {
		t.Fatalf("PublishedAt = %q", entries[0].PublishedAt)
	}
	if entries[0].UninstallURL != "https://example.invalid/repo/packages/koreader/uninstall-plugin.sh" {
		t.Fatalf("UninstallURL = %q", entries[0].UninstallURL)
	}
	if entries[0].Assets != `[{"arch":"arm","asset":"plugin.zip","size":"12","url":"https://example.invalid/repo/packages/koreader/plugin.zip"}]` {
		t.Fatalf("Assets = %q", entries[0].Assets)
	}
	if entries[0].Constraints != `{"abi":["hf","sf"]}` {
		t.Fatalf("Constraints = %q", entries[0].Constraints)
	}
	if len(entries[0].Conflicts) != 1 || entries[0].Conflicts[0] != "zen-ui" {
		t.Fatalf("Conflicts = %#v", entries[0].Conflicts)
	}
	if len(entries[0].IncompatiblePlatforms) != 2 || entries[0].IncompatiblePlatforms[0] != "android" || entries[0].IncompatiblePlatforms[1] != "host" {
		t.Fatalf("IncompatiblePlatforms = %#v", entries[0].IncompatiblePlatforms)
	}
	if entries[0].FeaturedOrder == nil || *entries[0].FeaturedOrder != 10 {
		t.Fatalf("FeaturedOrder = %v, want 10", entries[0].FeaturedOrder)
	}
	if entries[1].Stars != "" {
		t.Fatalf("null Stars = %q, want empty", entries[1].Stars)
	}
	if entries[2].InstallURL != "https://example.invalid/repo/packages/kindle/kindle-browser/scripts/install.sh" {
		t.Fatalf("Kindle InstallURL = %q", entries[2].InstallURL)
	}
	if entries[2].UninstallURL != "https://example.invalid/repo/packages/kindle/kindle-browser/scripts/uninstall.sh" {
		t.Fatalf("Kindle UninstallURL = %q", entries[2].UninstallURL)
	}
}

func TestFillMissingKindleScriptURLsForCachedCatalog(t *testing.T) {
	entries := []*CatalogEntry{{
		Repo:      "ZenLabs",
		ID:        "kindle-browser",
		Platforms: []string{"kindle"},
	}}
	fillMissingKindleScriptURLs(entries, []state.RepoEntry{{Name: "ZenLabs", URL: "https://example.invalid/repo"}})

	if entries[0].InstallURL != "https://example.invalid/repo/packages/kindle/kindle-browser/scripts/install.sh" {
		t.Fatalf("Kindle InstallURL = %q", entries[0].InstallURL)
	}
	if entries[0].UninstallURL != "https://example.invalid/repo/packages/kindle/kindle-browser/scripts/uninstall.sh" {
		t.Fatalf("Kindle UninstallURL = %q", entries[0].UninstallURL)
	}
}

func assertEntryIDs(t *testing.T, entries []*CatalogEntry, want []string) {
	t.Helper()
	if len(entries) != len(want) {
		t.Fatalf("got %d entries, want %d", len(entries), len(want))
	}
	for i, entry := range entries {
		if entry.ID != want[i] {
			t.Fatalf("entry %d = %q, want %q", i, entry.ID, want[i])
		}
	}
}

func TestFetchToFileContextReportsDownloadProgress(t *testing.T) {
	body := strings.Repeat("x", 100000)
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// The first attempt fails partway, so the count must start again.
		if requests.Add(1) == 1 {
			w.Header().Set("Content-Length", strconv.Itoa(len(body)))
			_, _ = w.Write([]byte(body[:1000]))
			return
		}
		w.Header().Set("Content-Length", strconv.Itoa(len(body)))
		_, _ = w.Write([]byte(body))
	}))
	defer srv.Close()
	file, err := os.CreateTemp(t.TempDir(), "asset-*")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()

	var reports [][2]int64
	ctx := WithDownloadProgress(context.Background(), func(done, total int64) {
		reports = append(reports, [2]int64{done, total})
	})
	if err := FetchToFileContext(ctx, srv.URL, file); err != nil {
		t.Fatal(err)
	}
	if len(reports) == 0 {
		t.Fatal("no progress was reported")
	}
	last := reports[len(reports)-1]
	if last[0] != int64(len(body)) || last[1] != int64(len(body)) {
		t.Fatalf("last report = %v, want %d of %d", last, len(body), len(body))
	}
	restarted := false
	for i := 1; i < len(reports); i++ {
		if reports[i][0] < reports[i-1][0] {
			restarted = true
		}
	}
	if !restarted {
		t.Fatalf("the retry did not start the count again: %v", reports)
	}
}

func TestFetchToFileContextReportsUnknownSize(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.(http.Flusher).Flush() // chunked: no Content-Length
		_, _ = w.Write([]byte("data"))
	}))
	defer srv.Close()
	file, err := os.CreateTemp(t.TempDir(), "asset-*")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	var lastDone, lastTotal int64
	ctx := WithDownloadProgress(context.Background(), func(done, total int64) { lastDone, lastTotal = done, total })
	if err := FetchToFileContext(ctx, srv.URL, file); err != nil {
		t.Fatal(err)
	}
	if lastDone != 4 || lastTotal != -1 {
		t.Fatalf("last report = %d of %d, want 4 of -1", lastDone, lastTotal)
	}
}

func TestPublicTransportRejectsResolvedLoopback(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests.Add(1)
	}))
	defer server.Close()

	client, err := fetchClient("https://repo.zen-labs.org", time.Second)
	if err != nil {
		t.Fatal(err)
	}
	// Exercise the actual dialer without relying on external DNS.
	target, _ := url.Parse(server.URL)
	conn, err := client.Transport.(*http.Transport).DialContext(t.Context(), "tcp", net.JoinHostPort("localhost", target.Port()))
	if conn != nil {
		conn.Close()
	}
	if err == nil || !strings.Contains(err.Error(), "non-public repository address") {
		t.Fatalf("public dial to localhost = %v", err)
	}
	if _, err := FetchBytes(server.URL); err != nil || requests.Load() != 1 {
		t.Fatalf("explicit local fetch = %v, requests = %d", err, requests.Load())
	}
}

func TestCacheUninstallScriptKeepsDistinctIDsAndReplacesLinks(t *testing.T) {
	dir := t.TempDir()
	st := &state.State{ScriptDir: dir}
	manager := New(st)
	first := st.CachedUninstallScriptPath("a_b")
	if err := manager.CacheUninstallScript("a_b", []byte("first")); err != nil {
		t.Fatal(err)
	}
	second := st.CachedUninstallScriptPath("a/b")
	if filepath.Dir(second) != dir || second == first || second == st.CachedUninstallScriptPath("a%2Fb") {
		t.Fatalf("ambiguous script path %q", second)
	}
	if err := os.Symlink(first, second); err != nil {
		t.Fatal(err)
	}
	if err := manager.CacheUninstallScript("a/b", []byte("second")); err != nil {
		t.Fatal(err)
	}
	for path, want := range map[string]string{first: "first", second: "second"} {
		if data, err := os.ReadFile(path); err != nil || string(data) != want {
			t.Fatalf("cached script %q = %q, %v", path, data, err)
		}
	}
}

func TestCancelLocalAssetCopy(t *testing.T) {
	dir := t.TempDir()
	src := filepath.Join(dir, "asset")
	const size = 1 << 20
	if err := os.WriteFile(src, make([]byte, size), 0600); err != nil {
		t.Fatal(err)
	}
	dst, err := os.CreateTemp(dir, "copy")
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Close()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	ctx = WithDownloadProgress(ctx, func(done, total int64) {
		if done > 0 && total == size {
			cancel()
		}
	})
	if err := FetchToFileContext(ctx, "file://"+src, dst); err != context.Canceled {
		t.Fatalf("cancelled copy returned %v", err)
	}
	if info, err := dst.Stat(); err != nil || info.Size() <= 0 || info.Size() >= size {
		t.Fatalf("expected partial copy, got %v, %v", info, err)
	}
}

func TestCancelPreApplyRequests(t *testing.T) {
	m := New(&state.State{CacheDir: t.TempDir(), TmpDir: t.TempDir()})
	for _, name := range []string{"script", "legacy image"} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				cancel()
				select {
				case <-r.Context().Done():
				case <-time.After(2 * time.Second):
					t.Error("request still running after cancellation")
				}
			}))
			defer srv.Close()
			var err error
			if name == "script" {
				_, err = m.FetchScript(ctx, srv.URL+"/install.sh")
			} else {
				_, err = m.readerBackdropImageURL(ctx, srv.URL+"/api/images/abc/download")
			}
			if err != context.Canceled {
				t.Fatalf("request returned %v", err)
			}
		})
	}
}
