package repo

import (
	"database/sql"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/xZenLabs/zen-pm/internal/httpdiag"
	"github.com/xZenLabs/zen-pm/internal/state"
)

// ageReaderBackdropCache makes every cached response look as old as age.
func ageReaderBackdropCache(t *testing.T, cacheDir string, age time.Duration) {
	t.Helper()
	files, err := filepath.Glob(filepath.Join(cacheDir, "readerbackdrop", "*.json"))
	if err != nil || len(files) == 0 {
		t.Fatalf("no cached ReaderBackdrop responses to age: %v", err)
	}
	at := time.Now().Add(-age)
	for _, file := range files {
		if err := os.Chtimes(file, at, at); err != nil {
			t.Fatal(err)
		}
	}
}

func TestReaderBackdropResponsesAreCachedAndRevalidated(t *testing.T) {
	var requests, revalidations atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		if r.Header.Get("If-None-Match") == `"v1"` {
			revalidations.Add(1)
			w.WriteHeader(http.StatusNotModified)
			return
		}
		w.Header().Set("ETag", `"v1"`)
		fmt.Fprintf(w, `{"images":[{"id":"page%s"}],"totalPages":3}`, r.URL.Query().Get("page"))
	}))
	defer srv.Close()
	cacheDir := t.TempDir()
	load := func(page int) string {
		t.Helper()
		entries, _, _, err := fetchReaderBackdropPage("ReaderBackdrop", srv.URL, 10, cacheDir, page, "", "", "", "")
		if err != nil || len(entries) != 1 {
			t.Fatalf("page %d: entries=%v err=%v", page, entries, err)
		}
		return entries[0].ID
	}

	for range 3 {
		if id := load(1); id != "readerbackdrop-page1" {
			t.Fatalf("page 1 = %s", id)
		}
	}
	if requests.Load() != 1 {
		t.Fatalf("the same page was requested %d times, want 1", requests.Load())
	}
	// Another page is another response.
	if id := load(2); id != "readerbackdrop-page2" || requests.Load() != 2 {
		t.Fatalf("page 2 = %s after %d requests", id, requests.Load())
	}

	// Past its lifetime a response is revalidated, not downloaded again.
	ageReaderBackdropCache(t, cacheDir, readerBackdropCacheTTL+time.Minute)
	if id := load(1); id != "readerbackdrop-page1" || revalidations.Load() != 1 {
		t.Fatalf("stale page 1 = %s after %d revalidations", id, revalidations.Load())
	}
	// The 304 renews it.
	if load(1); requests.Load() != 3 {
		t.Fatalf("a revalidated page was requested again: %d requests", requests.Load())
	}
}

func TestReaderBackdropHonoursRetryAfter(t *testing.T) {
	var requests atomic.Int32
	limited := atomic.Bool{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		if limited.Load() {
			w.Header().Set("Retry-After", "120")
			w.WriteHeader(http.StatusTooManyRequests)
			return
		}
		fmt.Fprint(w, `{"images":[{"id":"cached"}]}`)
	}))
	defer srv.Close()
	cacheDir := t.TempDir()
	load := func(page int) ([]*CatalogEntry, error) {
		entries, _, _, err := fetchReaderBackdropPage("ReaderBackdrop", srv.URL, 10, cacheDir, page, "", "", "", "")
		return entries, err
	}
	if _, err := load(1); err != nil {
		t.Fatal(err)
	}
	ageReaderBackdropCache(t, cacheDir, readerBackdropCacheTTL+time.Minute)
	limited.Store(true)

	// A page never seen cannot be served: the error says how long to wait.
	_, err := load(2)
	var rateLimited *RateLimitedError
	if !errors.As(err, &rateLimited) {
		t.Fatalf("load during a rate limit = %v, want RateLimitedError", err)
	}
	if wait := rateLimited.RetryAfter(); wait < 110*time.Second || wait > 120*time.Second {
		t.Fatalf("wait = %s, want the server's 120 seconds", wait)
	}
	if rateLimited.Error() != "ReaderBackdrop is limiting requests; try again in 2 minutes" {
		t.Fatalf("message = %q", rateLimited.Error())
	}
	// A page seen before is served from its stale copy.
	if entries, err := load(1); err != nil || len(entries) != 1 || entries[0].ID != "readerbackdrop-cached" {
		t.Fatalf("stale page during a rate limit: entries=%v err=%v", entries, err)
	}
	// Until the wait is over nothing is sent, even once the site would answer.
	limited.Store(false)
	if _, err := load(3); !errors.As(err, &rateLimited) || requests.Load() != 2 {
		t.Fatalf("requests during the wait = %d, error = %v; want 2 and a rate limit", requests.Load(), err)
	}
	// The tags and collections share the limit.
	if _, _, err := fetchReaderBackdropTags(srv.URL, cacheDir, 1, "", "popular"); !errors.As(err, &rateLimited) || requests.Load() != 2 {
		t.Fatalf("tags during the wait: %d requests, error = %v", requests.Load(), err)
	}

	// When the wait is over, requests resume.
	retryPath := filepath.Join(cacheDir, "readerbackdrop", "retry-after")
	writeRetryAfter(retryPath, time.Now().Add(-time.Second), 0)
	if entries, err := load(3); err != nil || len(entries) != 1 || requests.Load() != 3 {
		t.Fatalf("after the wait: entries=%v err=%v requests=%d", entries, err, requests.Load())
	}
	if _, err := os.Stat(retryPath); !os.IsNotExist(err) {
		t.Fatalf("a successful request should clear the rate limit: %v", err)
	}
}

func TestReaderBackdropBacksOffWithoutRetryAfter(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusTooManyRequests)
	}))
	defer srv.Close()
	cacheDir := t.TempDir()
	retryPath := filepath.Join(cacheDir, "readerbackdrop", "retry-after")
	for _, want := range []time.Duration{5 * time.Minute, 10 * time.Minute, 20 * time.Minute} {
		_, err := readerBackdropGet(cacheDir, srv.URL+"/api/open/v1/images", "page=1", decodesAs[readerBackdropResponse])
		var rateLimited *RateLimitedError
		if !errors.As(err, &rateLimited) {
			t.Fatalf("error = %v, want RateLimitedError", err)
		}
		if wait := rateLimited.RetryAfter(); wait < want-10*time.Second || wait > want {
			t.Fatalf("wait = %s, want %s", wait, want)
		}
		// Let the wait run out, keeping how long it was.
		_, step := readRetryAfter(retryPath)
		writeRetryAfter(retryPath, time.Now().Add(-time.Second), step)
	}
}

func TestReaderBackdropSuccessKeepsALimitRecordedMeanwhile(t *testing.T) {
	cacheDir := t.TempDir()
	retryPath := readerBackdropRetryPath(cacheDir)
	// A wait that is over is on record when the API request starts.
	writeRetryAfter(retryPath, time.Now().Add(-time.Second), 5*time.Minute)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// A thumbnail runs into the limit again while this request is in flight.
		limit := &httpdiag.StatusError{StatusCode: http.StatusTooManyRequests}
		noteReaderBackdropLimit(retryPath, limit, 5*time.Minute, time.Now())
		fmt.Fprint(w, `{"images":[{"id":"one"}]}`)
	}))
	defer srv.Close()

	if _, err := readerBackdropGet(cacheDir, srv.URL+"/api/open/v1/images", "page=1", decodesAs[readerBackdropResponse]); err != nil {
		t.Fatal(err)
	}
	if until, step := readRetryAfter(retryPath); !time.Now().Before(until) || step != 10*time.Minute {
		t.Fatalf("after a success, the limit recorded meanwhile ends at %s with step %s; want it kept, with a 10 minute step", until, step)
	}
}

func TestReaderBackdropRetryDeadlineKeepsFractionalSeconds(t *testing.T) {
	retryPath := readerBackdropRetryPath(t.TempDir())
	whole := time.Now().Add(time.Minute).Truncate(time.Second)
	want := whole.Add(900 * time.Millisecond)
	writeRetryAfter(retryPath, want, 0)
	if until, _ := readRetryAfter(retryPath); !until.Equal(want) {
		t.Fatalf("recorded wait ends at %s, want %s", until.Format(time.RFC3339Nano), want.Format(time.RFC3339Nano))
	}

	// A record an earlier version wrote, in whole seconds, still reads.
	if err := os.WriteFile(retryPath, []byte(whole.UTC().Format(time.RFC3339)+" 300"), 0644); err != nil {
		t.Fatal(err)
	}
	if until, step := readRetryAfter(retryPath); !until.Equal(whole) || step != 5*time.Minute {
		t.Fatalf("whole-second record reads as %s with step %s", until, step)
	}
}

func TestReaderBackdropStaleCopyCoversOutagesOnly(t *testing.T) {
	status := atomic.Int32{}
	status.Store(http.StatusOK)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if code := int(status.Load()); code != http.StatusOK {
			w.WriteHeader(code)
			return
		}
		fmt.Fprint(w, `{"images":[{"id":"cached"}]}`)
	}))
	defer srv.Close()
	cacheDir := t.TempDir()
	get := func() ([]byte, error) {
		return readerBackdropGet(cacheDir, srv.URL+"/api/open/v1/images", "page=1", decodesAs[readerBackdropResponse])
	}
	if _, err := get(); err != nil {
		t.Fatal(err)
	}
	ageReaderBackdropCache(t, cacheDir, readerBackdropCacheTTL+time.Minute)

	status.Store(http.StatusBadGateway)
	if data, err := get(); err != nil || string(data) != `{"images":[{"id":"cached"}]}` {
		t.Fatalf("during an outage: %q, %v; want the cached response", data, err)
	}
	// Being refused is an answer the user should see.
	status.Store(http.StatusForbidden)
	if _, err := get(); err == nil {
		t.Fatal("a 403 was hidden behind the cached response")
	}
}

func TestReaderBackdropStaleCopyHasAMaximumAge(t *testing.T) {
	var mode atomic.Value
	mode.Store("ok")
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch mode.Load() {
		case "down":
			w.WriteHeader(http.StatusBadGateway)
		case "limited":
			w.Header().Set("Retry-After", "120")
			w.WriteHeader(http.StatusTooManyRequests)
		default:
			if r.Header.Get("If-None-Match") == `"v1"` {
				w.WriteHeader(http.StatusNotModified)
				return
			}
			w.Header().Set("ETag", `"v1"`)
			fmt.Fprint(w, `{"images":[{"id":"cached"}]}`)
		}
	}))
	defer srv.Close()
	cacheDir := t.TempDir()
	get := func() ([]byte, error) {
		return readerBackdropGet(cacheDir, srv.URL+"/api/open/v1/images", "page=1", decodesAs[readerBackdropResponse])
	}
	if _, err := get(); err != nil {
		t.Fatal(err)
	}
	tooOld := readerBackdropCacheMaxAge + time.Hour

	// An outage is not covered by a response past the maximum age...
	ageReaderBackdropCache(t, cacheDir, tooOld)
	mode.Store("down")
	if data, err := get(); err == nil {
		t.Fatalf("an outage was covered by a response past the maximum age: %q", data)
	}
	// ...and neither is a rate limit, when it starts or while it lasts.
	mode.Store("limited")
	var rateLimited *RateLimitedError
	for _, when := range []string{"start", "wait"} {
		if data, err := get(); !errors.As(err, &rateLimited) {
			t.Fatalf("rate limit (%s): %q, %v; want RateLimitedError", when, data, err)
		}
	}
	// The site can still confirm it, which renews it.
	if err := os.Remove(readerBackdropRetryPath(cacheDir)); err != nil {
		t.Fatal(err)
	}
	mode.Store("ok")
	if data, err := get(); err != nil || string(data) != `{"images":[{"id":"cached"}]}` {
		t.Fatalf("revalidating an old response: %q, %v", data, err)
	}
	mode.Store("down")
	if _, err := get(); err != nil {
		t.Fatalf("a renewed response was not served: %v", err)
	}
}

func TestReaderBackdropWaitStartsWhenTheResponseArrives(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(1200 * time.Millisecond)
		w.Header().Set("Retry-After", "1")
		w.WriteHeader(http.StatusTooManyRequests)
	}))
	defer srv.Close()
	cacheDir := t.TempDir()
	_, err := readerBackdropGet(cacheDir, srv.URL+"/api/open/v1/images", "page=1", decodesAs[readerBackdropResponse])
	var rateLimited *RateLimitedError
	if !errors.As(err, &rateLimited) || !time.Now().Before(rateLimited.Until) {
		t.Fatalf("error = %v; want a wait that is not over when a slow response arrives", err)
	}
	if until, _ := readRetryAfter(readerBackdropRetryPath(cacheDir)); !time.Now().Before(until) {
		t.Fatalf("recorded wait ended at %s, before the response arrived", until)
	}

	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	slow := func() error {
		time.Sleep(1200 * time.Millisecond)
		return &httpdiag.StatusError{StatusCode: http.StatusTooManyRequests, RetryAfter: time.Second}
	}
	if err := New(st).GuardReaderBackdrop(slow); !errors.As(err, &rateLimited) || !time.Now().Before(rateLimited.Until) {
		t.Fatalf("thumbnail error = %v; want a wait that is not over when a slow response arrives", err)
	}
}

func TestReaderBackdropDoesNotCacheInvalidResponses(t *testing.T) {
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if requests.Add(1) == 1 {
			fmt.Fprint(w, `<html>Sign in to the Wi-Fi</html>`)
			return
		}
		fmt.Fprint(w, `{"images":[{"id":"real"}]}`)
	}))
	defer srv.Close()
	cacheDir := t.TempDir()
	if _, _, _, err := fetchReaderBackdropPage("ReaderBackdrop", srv.URL, 10, cacheDir, 1, "", "", "", ""); err == nil {
		t.Fatal("an HTML page parsed as a ReaderBackdrop response")
	}
	entries, _, _, err := fetchReaderBackdropPage("ReaderBackdrop", srv.URL, 10, cacheDir, 1, "", "", "", "")
	if err != nil || len(entries) != 1 || entries[0].ID != "readerbackdrop-real" {
		t.Fatalf("after an invalid response: entries=%v err=%v", entries, err)
	}
}

func TestReaderBackdropDoesNotCacheResponsesItsEndpointRejects(t *testing.T) {
	var requests atomic.Int32
	down := atomic.Bool{}
	down.Store(true)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		switch {
		case down.Load():
			// Valid JSON, but not what any endpoint answers with.
			fmt.Fprint(w, `"maintenance"`)
		case r.URL.Path == "/api/open/v1/tags":
			fmt.Fprint(w, `{"tags":[{"name":"quote"}],"totalPages":1}`)
		case r.URL.Path == "/api/open/v1/collections":
			fmt.Fprint(w, `{"collections":[{"id":"art","name":"Art"}],"totalPages":1}`)
		default:
			fmt.Fprint(w, `{"images":[{"id":"real"}]}`)
		}
	}))
	defer srv.Close()
	cacheDir := t.TempDir()
	page := func() error {
		_, _, _, err := fetchReaderBackdropPage("ReaderBackdrop", srv.URL, 10, cacheDir, 1, "", "", "", "")
		return err
	}
	tags := func() error {
		_, _, err := fetchReaderBackdropTags(srv.URL, cacheDir, 1, "", "popular")
		return err
	}
	collection := func() error {
		_, _, _, err := fetchReaderBackdropPage("ReaderBackdrop", srv.URL, 10, cacheDir, 1, "", "", "", "art")
		return err
	}
	collections := func() error {
		_, _, err := fetchReaderBackdropCollections(srv.URL, cacheDir, 1, "", "likes")
		return err
	}
	endpoints := map[string]func() error{"page": page, "tags": tags, "collection": collection, "collections": collections}
	for name, fetch := range endpoints {
		if err := fetch(); err == nil {
			t.Fatalf("%s: a JSON string parsed as a ReaderBackdrop response", name)
		}
	}
	// Once the site is back its answers are used, and kept.
	down.Store(false)
	for name, fetch := range endpoints {
		before := requests.Load()
		if err := fetch(); err != nil || requests.Load() != before+1 {
			t.Fatalf("%s after the site recovered: %v after %d requests; want a new request", name, err, requests.Load()-before)
		}
		if err := fetch(); err != nil || requests.Load() != before+1 {
			t.Fatalf("%s: a valid response was not cached: %v after %d requests", name, err, requests.Load()-before)
		}
	}
}

func TestRefreshDoesNotRestoreASourceRemovedMeanwhile(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	m := New(st)
	removed := make(chan error, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// The user turns the source off while the refresh is fetching it.
		removed <- m.Remove("ReaderBackdrop")
		fmt.Fprint(w, `{"images":[{"id":"popular","title":"Popular"}]}`)
	}))
	defer srv.Close()
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{"packages":[{"id":"plugin","name":"Plugin","version":"1.0.0"}]}`)
	}))
	defer other.Close()
	if err := st.WriteRepos([]state.RepoEntry{
		{Name: "Other", URL: other.URL},
		{Name: "ReaderBackdrop", URL: srv.URL},
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{
		{ID: "readerbackdrop-loaded", Repo: "ReaderBackdrop"},
		{ID: "readerbackdrop-installed", Repo: "ReaderBackdrop"},
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.AppendInstalled(state.InstalledEntry{ID: "readerbackdrop-installed", Repo: "ReaderBackdrop"}); err != nil {
		t.Fatal(err)
	}

	if err := m.Refresh(); err != nil {
		t.Fatal(err)
	}
	if err := <-removed; err != nil {
		t.Fatal(err)
	}
	catalog, err := m.ReadCatalog()
	if err != nil {
		t.Fatal(err)
	}
	ids := make([]string, 0, len(catalog))
	for _, entry := range catalog {
		ids = append(ids, entry.ID)
	}
	sort.Strings(ids)
	// Only the installed image keeps its entry: uninstalling needs it.
	if strings.Join(ids, ",") != "plugin,readerbackdrop-installed" {
		t.Fatalf("catalog after removing the source during a refresh = %v", ids)
	}
}

func TestRefreshKeepsReaderBackdropWhenSourcesCannotBeRead(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	m := New(st)
	// Renaming the table makes reading the sources fail while the catalog can
	// still be written.
	renameTable := func(from, to string) error {
		db, err := sql.Open("sqlite", st.SQLiteDB)
		if err != nil {
			return err
		}
		defer db.Close()
		_, err = db.Exec("ALTER TABLE " + from + " RENAME TO " + to)
		return err
	}
	broken := make(chan error, 1)
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// The sources become unreadable while the refresh is fetching them.
		broken <- renameTable("repos", "repos_unreadable")
		fmt.Fprint(w, `{"packages":[{"id":"plugin","name":"Plugin","version":"1.0.0"}]}`)
	}))
	defer other.Close()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{"images":[{"id":"popular","title":"Popular"}]}`)
	}))
	defer srv.Close()
	if err := st.WriteRepos([]state.RepoEntry{
		{Name: "Other", URL: other.URL},
		{Name: "ReaderBackdrop", URL: srv.URL},
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{ID: "readerbackdrop-loaded", Repo: "ReaderBackdrop"}}); err != nil {
		t.Fatal(err)
	}

	refreshErr := m.Refresh()
	if err := <-broken; err != nil {
		t.Fatal(err)
	}
	if err := renameTable("repos_unreadable", "repos"); err != nil {
		t.Fatal(err)
	}
	var partial *RefreshError
	if refreshErr == nil || errors.As(refreshErr, &partial) {
		t.Fatalf("refresh error = %v; want the failure to read the sources", refreshErr)
	}
	// ReaderBackdrop may still be configured, so its loaded pages stay.
	catalog, err := m.ReadCatalog()
	if err != nil || len(catalog) != 1 || catalog[0].ID != "readerbackdrop-loaded" {
		t.Fatalf("catalog after a refresh that could not read the sources = %#v, %v", catalog, err)
	}
}

func TestRefreshDoesNotPullReaderBackdropAgain(t *testing.T) {
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		fmt.Fprint(w, `{"images":[{"id":"popular","title":"Popular"}]}`)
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
	m := New(st)
	for range 3 {
		if err := m.Refresh(); err != nil {
			t.Fatal(err)
		}
	}
	catalog, err := m.ReadCatalog()
	if err != nil || len(catalog) != 1 || catalog[0].ID != "readerbackdrop-popular" || requests.Load() != 1 {
		t.Fatalf("catalog = %#v, %v after %d requests; want one entry from one request", catalog, err, requests.Load())
	}
}

func TestPruneReaderBackdropCache(t *testing.T) {
	dir := t.TempDir()
	now := time.Now()
	write := func(name string, age time.Duration) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte("{}"), 0644); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(path, now.Add(-age), now.Add(-age)); err != nil {
			t.Fatal(err)
		}
		return path
	}
	expired := write("expired.json", readerBackdropCacheMaxAge+time.Hour)
	expiredETag := write("expired.json.etag", time.Hour)
	limit := write("retry-after", readerBackdropCacheMaxAge+time.Hour)
	for index := range readerBackdropCacheMaxFiles + 5 {
		write(fmt.Sprintf("page%03d.json", index), time.Duration(index)*time.Minute)
	}
	pruneReaderBackdropCache(dir, now)
	kept, _ := filepath.Glob(filepath.Join(dir, "page*.json"))
	if len(kept) != readerBackdropCacheMaxFiles {
		t.Fatalf("kept %d responses, want the newest %d", len(kept), readerBackdropCacheMaxFiles)
	}
	if _, err := os.Stat(filepath.Join(dir, "page000.json")); err != nil {
		t.Fatalf("the newest response was pruned: %v", err)
	}
	for _, path := range []string{expired, expiredETag} {
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatalf("%s outlived the cache: %v", filepath.Base(path), err)
		}
	}
	if _, err := os.Stat(limit); err != nil {
		t.Fatalf("pruning removed the rate limit record: %v", err)
	}
}

func TestReaderBackdropFilesShareTheRateLimit(t *testing.T) {
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		if r.URL.Path == "/f/abc" {
			w.Header().Set("Retry-After", "120")
			w.WriteHeader(http.StatusTooManyRequests)
			return
		}
		fmt.Fprint(w, `{"images":[{"id":"abc"}]}`)
	}))
	defer srv.Close()
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	m := New(st)
	file, err := os.CreateTemp(t.TempDir(), "image-*")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	imageURL := srv.URL + "/f/abc"
	image := &CatalogEntry{ID: "readerbackdrop-abc", Repo: "ReaderBackdrop"}

	// A download that is told to slow down starts the wait...
	var rateLimited *RateLimitedError
	if err := m.FetchPackageFile(image, imageURL, file); !errors.As(err, &rateLimited) || requests.Load() != 1 {
		t.Fatalf("download = %v after %d requests, want a rate limit after 1", err, requests.Load())
	}
	if wait := rateLimited.RetryAfter(); wait < 110*time.Second || wait > 120*time.Second {
		t.Fatalf("wait = %s, want the server's 120 seconds", wait)
	}
	// ...which further downloads, thumbnails and the API all keep to.
	if err := m.FetchPackageFile(image, imageURL, file); !errors.As(err, &rateLimited) {
		t.Fatalf("second download = %v, want a rate limit", err)
	}
	thumbnailRequested := false
	if err := m.GuardReaderBackdrop(func() error { thumbnailRequested = true; return nil }); !errors.As(err, &rateLimited) || thumbnailRequested {
		t.Fatalf("thumbnail during the wait: requested=%t err=%v", thumbnailRequested, err)
	}
	if _, _, _, err := fetchReaderBackdropPage("ReaderBackdrop", srv.URL, 10, st.CacheDir, 1, "", "", "", ""); !errors.As(err, &rateLimited) {
		t.Fatalf("API during the wait = %v, want a rate limit", err)
	}
	if requests.Load() != 1 {
		t.Fatalf("ReaderBackdrop got %d requests during the wait, want 1", requests.Load())
	}

	// Other sources are not held back by it.
	err = m.FetchPackageFile(&CatalogEntry{ID: "plugin", Repo: "ZenLabs"}, imageURL, file)
	if errors.As(err, &rateLimited) || requests.Load() != 2 {
		t.Fatalf("another source's download = %v after %d requests, want it sent", err, requests.Load())
	}
}

func TestReaderBackdropDownloadsComeFromTheImageURL(t *testing.T) {
	var requested []string
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requested = append(requested, r.URL.Path)
		switch r.URL.Path {
		case "/api/open/v1/images/old":
			fmt.Fprintf(w, `{"id":"old","imageUrl":"%s/cdn/old"}`, srv.URL)
		case "/api/open/v1/images/local":
			fmt.Fprint(w, `{"id":"local","imageUrl":"file:///etc/hosts"}`)
		case "/cdn/old", "/cdn/new":
			fmt.Fprint(w, r.URL.Path)
		default:
			http.Error(w, "closed to apps", http.StatusForbidden)
		}
	}))
	defer srv.Close()
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	m := New(st)
	entry := &CatalogEntry{Repo: "ReaderBackdrop"}
	for _, tc := range []struct{ url, want, requests string }{
		{"/cdn/new", "/cdn/new", "/cdn/new"},
		// An entry saved before the Open API names the closed website endpoint.
		{"/api/images/old/download", "/cdn/old", "/api/open/v1/images/old /cdn/old"},
		{"/api/images/local/download", "", "/api/open/v1/images/local"},
	} {
		requested = nil
		file, err := os.Create(filepath.Join(t.TempDir(), "image"))
		if err != nil {
			t.Fatal(err)
		}
		fetchErr := m.FetchPackageFile(entry, srv.URL+tc.url, file)
		file.Close()
		data, err := os.ReadFile(file.Name())
		if err != nil || string(data) != tc.want || (fetchErr == nil) != (tc.want != "") ||
			strings.Join(requested, " ") != tc.requests {
			t.Fatalf("%s: got %q after %v, errors %v, %v", tc.url, data, requested, fetchErr, err)
		}
	}
}
