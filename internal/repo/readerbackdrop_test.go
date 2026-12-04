package repo

import (
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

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
	if _, err := fetchReaderBackdropTags(srv.URL, cacheDir); !errors.As(err, &rateLimited) || requests.Load() != 2 {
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
		_, err := readerBackdropGet(cacheDir, srv.URL+"/api/images", "page=1")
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
	get := func() ([]byte, error) { return readerBackdropGet(cacheDir, srv.URL+"/api/images", "page=1") }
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
		if r.URL.Path == "/api/images/abc/download" {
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
	imageURL := srv.URL + "/api/images/abc/download"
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
