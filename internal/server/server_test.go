package server

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/xZenLabs/zen-pm/internal/httpdiag"
	"github.com/xZenLabs/zen-pm/internal/log"
	"github.com/xZenLabs/zen-pm/internal/pkg"
	"github.com/xZenLabs/zen-pm/internal/repo"
	"github.com/xZenLabs/zen-pm/internal/state"
)

func TestCatalogRefreshRunsInBackgroundAndSharesRequests(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	started, release := make(chan struct{}, 1), make(chan struct{})
	var requests atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		select {
		case started <- struct{}{}:
		default:
		}
		<-release
		io.WriteString(w, `{"packages":[{"id":"fresh","name":"Fresh"}]}`)
	}))
	defer upstream.Close()
	defer func() {
		select {
		case <-release:
		default:
			close(release)
		}
	}()
	if err := st.WriteRepos([]state.RepoEntry{{Name: "test", URL: upstream.URL}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	job := srv.startCatalogRefresh() // Same entry point used by daemon startup.
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("refresh did not start")
	}
	for range 3 {
		rec := httptest.NewRecorder()
		srv.handleRepoRefresh(rec, httptest.NewRequest(http.MethodPost, "/repo/refresh?async=1", nil))
		if rec.Code != http.StatusAccepted || srv.startCatalogRefresh() != job {
			t.Fatalf("refresh was not shared: HTTP %d", rec.Code)
		}
	}
	status := httptest.NewRecorder()
	srv.handleRepoRefresh(status, httptest.NewRequest(http.MethodGet, "/repo/refresh", nil))
	if !strings.Contains(status.Body.String(), `"refreshing":true`) {
		t.Fatalf("running status = %s", status.Body.String())
	}
	close(release)
	select {
	case <-job.done:
	case <-time.After(5 * time.Second):
		t.Fatal("refresh did not finish")
	}
	status = httptest.NewRecorder()
	srv.handleRepoRefresh(status, httptest.NewRequest(http.MethodGet, "/repo/refresh", nil))
	if requests.Load() != 1 || !strings.Contains(status.Body.String(), `"refreshing":false`) || job.err != nil {
		t.Fatalf("requests=%d status=%s error=%v", requests.Load(), status.Body.String(), job.err)
	}
	catalog, err := repos.ReadCatalog()
	if err != nil || len(catalog) != 1 || catalog[0].ID != "fresh" {
		t.Fatalf("catalog = %#v, %v", catalog, err)
	}
	// The synchronous endpoint used by older clients still waits for completion.
	rec := httptest.NewRecorder()
	srv.handleRepoRefresh(rec, httptest.NewRequest(http.MethodPost, "/repo/refresh", nil))
	if rec.Code != http.StatusOK || requests.Load() != 2 {
		t.Fatalf("synchronous refresh: status=%d requests=%d", rec.Code, requests.Load())
	}
}

func TestRepoRefreshReportsUnavailableSourceAsPartialSuccess(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	working := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"packages":[{"id":"fresh","name":"Fresh"}]}`)
	}))
	defer working.Close()
	broken := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "forbidden", http.StatusForbidden)
	}))
	defer broken.Close()
	// The broken source is listed first: it must not stop the one after it.
	sources := []state.RepoEntry{{Name: "broken", URL: broken.URL}, {Name: "working", URL: working.URL}}
	if err := st.WriteRepos(sources); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{ID: "stale", Repo: "working"}, {ID: "cached", Repo: "broken"}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)

	for _, method := range []string{http.MethodPost, http.MethodGet} {
		rec := httptest.NewRecorder()
		srv.handleRepoRefresh(rec, httptest.NewRequest(method, "/repo/refresh", nil))
		var result struct {
			OK      bool `json:"ok"`
			Partial bool `json:"partial"`
			Failed  []struct {
				Name   string `json:"name"`
				Error  string `json:"error"`
				Status int    `json:"status"`
			} `json:"failed"`
			Warning    string `json:"warning"`
			Refreshing bool   `json:"refreshing"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &result); err != nil {
			t.Fatalf("%s /repo/refresh body = %s: %v", method, rec.Body.String(), err)
		}
		if rec.Code != http.StatusOK || !result.OK || !result.Partial || result.Refreshing ||
			len(result.Failed) != 1 || result.Failed[0].Name != "broken" ||
			result.Failed[0].Status != http.StatusForbidden || result.Failed[0].Error == "" ||
			!strings.Contains(result.Warning, "broken") {
			t.Fatalf("%s /repo/refresh = HTTP %d %s", method, rec.Code, rec.Body.String())
		}
	}
	catalog, err := repos.ReadCatalog()
	ids := map[string]bool{}
	for _, entry := range catalog {
		ids[entry.ID] = true
	}
	if err != nil || len(catalog) != 2 || !ids["fresh"] || !ids["cached"] {
		t.Fatalf("catalog after a partial refresh = %#v, %v", catalog, err)
	}

	// With no source reachable there is nothing new to load: still an error,
	// which names the sources too.
	if err := st.WriteRepos(sources[:1]); err != nil {
		t.Fatal(err)
	}
	rec := httptest.NewRecorder()
	srv.handleRepoRefresh(rec, httptest.NewRequest(http.MethodPost, "/repo/refresh", nil))
	body := rec.Body.String()
	if rec.Code != http.StatusInternalServerError || !strings.Contains(body, `"ok":false`) ||
		strings.Contains(body, `"partial"`) || !strings.Contains(body, `"name":"broken"`) ||
		!strings.Contains(body, `"status":403`) {
		t.Fatalf("refresh with no reachable source = HTTP %d %s", rec.Code, body)
	}
}

func TestReaderBackdropRateLimitReachesTheClient(t *testing.T) {
	var requests atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		w.Header().Set("Retry-After", "120")
		w.WriteHeader(http.StatusTooManyRequests)
	}))
	defer upstream.Close()
	working := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"packages":[{"id":"fresh","name":"Fresh"}]}`)
	}))
	defer working.Close()
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteRepos([]state.RepoEntry{{Name: "working", URL: working.URL}, {Name: "ReaderBackdrop", URL: upstream.URL}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)

	for _, target := range []string{
		"/repo/refresh?readerbackdrop=1", "/repo/refresh?readerbackdrop=tags", "/repo/refresh?readerbackdrop=collections",
	} {
		rec := httptest.NewRecorder()
		srv.handleRepoRefresh(rec, httptest.NewRequest(http.MethodPost, target, strings.NewReader(`{"page":1}`)))
		var result struct {
			Error      string `json:"error"`
			RetryAfter int    `json:"retry_after"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &result); err != nil {
			t.Fatalf("%s body = %s: %v", target, rec.Body.String(), err)
		}
		if rec.Code != http.StatusTooManyRequests || rec.Header().Get("Retry-After") != strconv.Itoa(result.RetryAfter) ||
			result.RetryAfter < 110 || result.RetryAfter > 120 ||
			result.Error != "ReaderBackdrop is limiting requests; try again in 2 minutes" {
			t.Fatalf("%s = HTTP %d, Retry-After %q, %s", target, rec.Code, rec.Header().Get("Retry-After"), rec.Body.String())
		}
	}
	// Only the first of them was sent; the rest waited as told.
	if requests.Load() != 1 {
		t.Fatalf("ReaderBackdrop got %d requests while rate limiting, want 1", requests.Load())
	}

	// A refresh still updates the other source, and says why this one did not.
	rec := httptest.NewRecorder()
	srv.handleRepoRefresh(rec, httptest.NewRequest(http.MethodPost, "/repo/refresh", nil))
	body := rec.Body.String()
	if rec.Code != http.StatusOK || !strings.Contains(body, `"partial":true`) ||
		!strings.Contains(body, `"name":"ReaderBackdrop"`) || !strings.Contains(body, `"status":429`) || requests.Load() != 1 {
		t.Fatalf("refresh during a rate limit = HTTP %d %s after %d requests", rec.Code, body, requests.Load())
	}
}

func TestDialogPassesUntrustedTextAsOneJSONArgument(t *testing.T) {
	dir := t.TempDir()
	argument := filepath.Join(dir, "argument.json")
	marker := filepath.Join(dir, "injected")
	t.Setenv("PATH", dir)
	t.Setenv("ZENPM_DIALOG_ARGUMENT", argument)
	if err := os.WriteFile(filepath.Join(dir, "lipc-set-prop"), []byte("#!/bin/sh\nprintf '%s' \"$3\" > \"$ZENPM_DIALOG_ARGUMENT\"\n"), 0755); err != nil {
		t.Fatal(err)
	}
	title := "ZenPM'; touch " + marker + "; #"
	message := "quote \" and newline\nthen a slash \\"
	body, err := json.Marshal(map[string]string{"title": title, "message": message})
	if err != nil {
		t.Fatal(err)
	}
	rec := httptest.NewRecorder()
	(&Server{}).handleDialog(rec, httptest.NewRequest(http.MethodPost, "/dialog", bytes.NewReader(body)))
	if rec.Code != http.StatusOK {
		t.Fatalf("dialog response: %d %s", rec.Code, rec.Body.String())
	}
	data, err := os.ReadFile(argument)
	if err != nil {
		t.Fatal(err)
	}
	var payload struct {
		ClientParams struct {
			CustomStrings []struct {
				ReplaceStr string `json:"replaceStr"`
			} `json:"customStrings"`
		} `json:"clientParams"`
	}
	if err := json.Unmarshal(data, &payload); err != nil || len(payload.ClientParams.CustomStrings) != 2 ||
		payload.ClientParams.CustomStrings[0].ReplaceStr != title || payload.ClientParams.CustomStrings[1].ReplaceStr != message {
		t.Fatalf("dialog payload = %q, %v", data, err)
	}
	if _, err := os.Stat(marker); !os.IsNotExist(err) {
		t.Fatalf("injected command ran: %v", err)
	}
}

func TestRepoAPIRejectsLocalURLsBeforeChangingRepos(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteRepos([]state.RepoEntry{{Name: "custom", URL: "https://example.com/repo"}}); err != nil {
		t.Fatal(err)
	}
	srv := New(st, repo.New(st), nil, 0)
	for _, req := range []struct{ method, path, body string }{
		{http.MethodPost, "/repos", `{"name":"bad","url":"file:///etc"}`},
		{http.MethodPut, "/repos/custom", `{"url":"http://127.0.0.1:8080"}`},
	} {
		rec := httptest.NewRecorder()
		r := httptest.NewRequest(req.method, req.path, strings.NewReader(req.body))
		if req.method == http.MethodPost {
			srv.handleRepos(rec, r)
		} else {
			srv.handleRepoByName(rec, r)
		}
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("%s %s: %d %s", req.method, req.path, rec.Code, rec.Body.String())
		}
	}
	repos, err := st.ReadRepos()
	if err != nil || len(repos) != 1 || repos[0].URL != "https://example.com/repo" {
		t.Fatalf("repositories changed: %#v, %v", repos, err)
	}
}

func TestReaderBackdropPageRefresh(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/open/v1/tags" {
			if r.URL.RawQuery != "limit=24&page=2&sortBy=popular&search=quo+te" {
				t.Errorf("tags query = %s", r.URL.RawQuery)
			}
			_, _ = io.WriteString(w, `{"tags":[{"name":"quote","imageCount":12}],"total":214,"totalPages":3,"currentPage":2}`)
			return
		}
		if r.URL.Path == "/api/open/v1/collections" {
			if r.URL.RawQuery != "limit=24&page=2&sortBy=follows" {
				t.Errorf("collections query = %s", r.URL.RawQuery)
			}
			_, _ = io.WriteString(w, `{"collections":[{"id":"books","name":"Books","imageCount":1}],"total":60,"totalPages":3,"currentPage":2}`)
			return
		}
		if r.URL.Path == "/api/open/v1/collections/books" {
			if r.URL.Query().Get("limit") != "24" || r.URL.Query().Get("page") != "2" {
				t.Errorf("collection images query = %s", r.URL.RawQuery)
			}
			_, _ = io.WriteString(w, `{"collection":{"id":"books"},"images":[{"id":"book","title":"Book"}],"imagesTotal":25,"imagesTotalPages":2,"imagesPage":2}`)
			return
		}
		if r.URL.Query().Get("search") != "forest" || r.URL.Query().Get("tag") != "quote" {
			http.Error(w, "unexpected filters", http.StatusBadRequest)
			return
		}
		if r.URL.Query().Get("page") != "2" {
			http.Error(w, "unexpected page", http.StatusBadRequest)
			return
		}
		if r.URL.Query().Get("sortBy") != "newest" {
			t.Errorf("sort query = %s", r.URL.RawQuery)
		}
		_, _ = io.WriteString(w, `{"images":[],"total":192,"totalPages":4,"currentPage":2}`)
	}))
	defer upstream.Close()
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteRepos([]state.RepoEntry{{Name: "ReaderBackdrop", URL: upstream.URL}}); err != nil {
		t.Fatal(err)
	}
	repositories := repo.New(st)
	srv := New(st, repositories, pkg.New(st, repositories, "host"), 0)
	req := httptest.NewRequest(http.MethodPost, "/repo/refresh?readerbackdrop=1", strings.NewReader(`{"page":2,"search":"forest","tag":"quote","sort_by":"createdAt"}`))
	rec := httptest.NewRecorder()

	srv.handleRepoRefresh(rec, req)

	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"page":2`) || !strings.Contains(rec.Body.String(), `"total":192`) || !strings.Contains(rec.Body.String(), `"total_pages":4`) {
		t.Fatalf("response = %d %s", rec.Code, rec.Body.String())
	}
	rec = httptest.NewRecorder()
	srv.handleRepoRefresh(rec, httptest.NewRequest(http.MethodPost, "/repo/refresh?readerbackdrop=tags", strings.NewReader(`{"page":2,"search":"quo te","sort_by":"popular"}`)))
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"tags":[{"name":"quote","imageCount":12}]`) || !strings.Contains(rec.Body.String(), `"total_pages":3`) {
		t.Fatalf("tags response = %d %s", rec.Code, rec.Body.String())
	}
	rec = httptest.NewRecorder()
	srv.handleRepoRefresh(rec, httptest.NewRequest(http.MethodPost, "/repo/refresh?readerbackdrop=collections", strings.NewReader(`{"page":2,"sort_by":"follows"}`)))
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"collections":[{"id":"books","name":"Books","imageCount":1}]`) || !strings.Contains(rec.Body.String(), `"total_pages":3`) {
		t.Fatalf("collections response = %d %s", rec.Code, rec.Body.String())
	}
	rec = httptest.NewRecorder()
	srv.handleRepoRefresh(rec, httptest.NewRequest(http.MethodPost, "/repo/refresh?readerbackdrop=1", strings.NewReader(`{"page":2,"collection":"books"}`)))
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"package_ids":["readerbackdrop-book"]`) ||
		!strings.Contains(rec.Body.String(), `"total":25`) || !strings.Contains(rec.Body.String(), `"total_pages":2`) {
		t.Fatalf("collection response = %d %s", rec.Code, rec.Body.String())
	}
	for _, tc := range []struct{ kind, body string }{
		{"1", `{"page":1,"sort_by":"invalid"}`},
		{"1", `{"page":10001}`},
		{"1", `{"page":1,"collection":"../books"}`},
		{"1", `{"page":1,"collection":".."}`},
		{"1", `{"page":1,"search":"` + strings.Repeat("é", 101) + `"}`},
		{"tags", `{"page":0}`},
		{"tags", `{"page":10001}`},
		{"tags", `{"page":1,"sort_by":"newest"}`},
		{"tags", `{"page":1,"search":"` + strings.Repeat("é", 101) + `"}`},
		{"collections", `{"page":0}`},
		{"collections", `{"page":1,"sort_by":"popular"}`},
		{"tags", `{"page":1,"sort_by":"likes"}`},
		{"collections", `{"page":1,"search":"` + strings.Repeat("é", 101) + `"}`},
	} {
		rec = httptest.NewRecorder()
		srv.handleRepoRefresh(rec, httptest.NewRequest(http.MethodPost, "/repo/refresh?readerbackdrop="+tc.kind, strings.NewReader(tc.body)))
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("invalid filters %s: %d %s", tc.body, rec.Code, rec.Body.String())
		}
	}
}

func TestTailLog(t *testing.T) {
	path := filepath.Join(t.TempDir(), "zenpm.log")
	for _, content := range []string{"", "\n\n", "one", "one\n\n", "one\ntwo\nthree\n", strings.Repeat("long line", 2000) + "\nlast\n"} {
		if err := os.WriteFile(path, []byte(content), 0644); err != nil {
			t.Fatal(err)
		}
		for _, n := range []int{1, 2, 200} {
			lines := strings.Split(strings.TrimRight(content, "\n"), "\n")
			if len(lines) > n {
				lines = lines[len(lines)-n:]
			}
			want := strings.Join(lines, "\n")
			if got, err := tailLog(path, n); err != nil || got != want {
				t.Fatalf("tailLog(%d bytes, %d) = %q, %v; want %q", len(content), n, got, err, want)
			}
		}
	}
	// Polling a large log must not allocate space for its entire history.
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if _, err := f.Seek(8<<20, io.SeekStart); err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(f, "\nprevious\nlast\n"); err != nil {
		t.Fatal(err)
	}
	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)
	got, err := tailLog(path, 1)
	runtime.ReadMemStats(&after)
	if err != nil || got != "last" {
		t.Fatalf("large log tail = %q, %v", got, err)
	}
	if allocated := after.TotalAlloc - before.TotalAlloc; allocated > 1<<20 {
		t.Fatalf("tailing one line allocated %d bytes", allocated)
	}
	// Even a huge line or an arbitrarily large tail request has a fixed ceiling.
	got, err = tailLog(path, 1000000)
	if err != nil || len(got) > log.MaxBytes || !strings.HasSuffix(got, "\nprevious\nlast") {
		t.Fatalf("bounded tail: bytes=%d error=%v", len(got), err)
	}
}

type fakeReadmeImagePreparer struct {
	refs           map[string]string
	markdown       string
	baseURL        string
	file           string
	rawURL         string
	started        chan struct{}
	release        chan struct{}
	finished       chan struct{}
	previewStarted chan struct{}
	previewRelease chan struct{}
	cachedURLs     map[string]string
	previewCalls   atomic.Int32
	previewErr     error
	transparent    bool
}

func (f *fakeReadmeImagePreparer) References(markdown, baseURL string) map[string]string {
	f.markdown = markdown
	f.baseURL = baseURL
	return f.refs
}

func (f *fakeReadmeImagePreparer) Prepare(refs map[string]string) error {
	close(f.started)
	<-f.release
	close(f.finished)
	return nil
}

func (f *fakeReadmeImagePreparer) CachedURL(rawURL string) (string, bool, bool) {
	file, ok := f.cachedURLs[rawURL]
	return file, f.transparent, ok
}

func (f *fakeReadmeImagePreparer) PrepareURL(rawURL string) (string, bool, error) {
	f.previewCalls.Add(1)
	f.rawURL = rawURL
	if f.previewStarted != nil {
		close(f.previewStarted)
		<-f.previewRelease
	}
	return f.file, f.transparent, f.previewErr
}

func TestListenUnixBindsSocket(t *testing.T) {
	path := filepath.Join(t.TempDir(), "zenpm.sock")
	srv := &Server{}
	ln, err := srv.listenUnix(path)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	conn, err := net.DialTimeout("unix", path, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	conn.Close()
}

func TestListenAndServeUnixServesHealth(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "pkg", Name: "Package", Version: "1.0.0", Repo: "ZenLabs", InstallURL: "install.sh",
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	socketFile, err := os.CreateTemp("", "zenpm-*.sock")
	if err != nil {
		t.Fatal(err)
	}
	path := socketFile.Name()
	if err := socketFile.Close(); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	serveErr := make(chan error, 1)
	go func() { serveErr <- srv.ListenAndServeUnix(path) }()

	var conn net.Conn
	for deadline := time.Now().Add(time.Second); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
		conn, err = net.DialTimeout("unix", path, 50*time.Millisecond)
		if err == nil {
			break
		}
	}
	if conn == nil {
		t.Fatalf("dial Unix socket: %v", err)
	}
	defer conn.Close()
	if _, err := conn.Write([]byte("GET /health HTTP/1.0\r\nHost: localhost\r\n\r\n")); err != nil {
		t.Fatal(err)
	}
	response, err := http.ReadResponse(bufio.NewReader(conn), &http.Request{Method: http.MethodGet})
	if err != nil {
		t.Fatal(err)
	}
	if response.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, want %d", response.StatusCode, http.StatusOK)
	}
	response.Body.Close()

	if err := srv.Close(); err != nil {
		t.Fatal(err)
	}
	if err := <-serveErr; err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("socket remains after shutdown: %v", err)
	}
}

func TestServerStopsWhenIdle(t *testing.T) {
	srv := New(nil, nil, nil, 0)
	srv.IdleTimeout = 25 * time.Millisecond
	srv.touch()
	go srv.stopWhenIdle()

	select {
	case <-srv.done:
	case <-time.After(time.Second):
		t.Fatal("idle server did not stop")
	}
}

func TestServerIdleTimeoutWaitsForBackgroundWork(t *testing.T) {
	srv := New(nil, nil, nil, 0)
	srv.IdleTimeout = 25 * time.Millisecond
	srv.touch()
	srv.backgroundJobs.Add(1)
	go srv.stopWhenIdle()

	select {
	case <-srv.done:
		t.Fatal("server stopped while background work was active")
	case <-time.After(100 * time.Millisecond):
	}

	srv.backgroundJobs.Add(-1)
	srv.touch()
	select {
	case <-srv.done:
	case <-time.After(time.Second):
		t.Fatal("server did not stop after background work completed")
	}
}

func TestCloseAfterBackgroundJobsDefersShutdown(t *testing.T) {
	srv := New(nil, nil, nil, 0)
	started := make(chan struct{})
	release := make(chan struct{})
	srv.runBackground(func() {
		close(started)
		<-release
	})
	<-started

	if err := srv.CloseAfterBackgroundJobs(); err != nil {
		t.Fatal(err)
	}
	select {
	case <-srv.done:
		t.Fatal("server stopped while background work was active")
	case <-time.After(50 * time.Millisecond):
	}

	close(release)
	select {
	case <-srv.done:
	case <-time.After(time.Second):
		t.Fatal("server did not stop after background work completed")
	}
}

func TestCloseAfterBackgroundJobsClosesImmediatelyWhenIdle(t *testing.T) {
	srv := New(nil, nil, nil, 0)
	if err := srv.CloseAfterBackgroundJobs(); err != nil {
		t.Fatal(err)
	}
	select {
	case <-srv.done:
	case <-time.After(time.Second):
		t.Fatal("idle server did not stop immediately")
	}
}

func TestCloseAfterBackgroundJobsWaitsForRequestToStartBackgroundWork(t *testing.T) {
	srv := New(nil, nil, nil, 0)
	requestStarted := make(chan struct{})
	startBackground := make(chan struct{})
	backgroundStarted := make(chan struct{})
	releaseBackground := make(chan struct{})
	requestDone := make(chan struct{})

	handler := srv.wrap(func(w http.ResponseWriter, _ *http.Request) {
		close(requestStarted)
		<-startBackground
		srv.runBackground(func() {
			close(backgroundStarted)
			<-releaseBackground
		})
		w.WriteHeader(http.StatusAccepted)
	})
	go func() {
		req := httptest.NewRequest(http.MethodPost, "/packages/plugin/install", nil)
		req.RemoteAddr = "127.0.0.1:1234"
		handler(httptest.NewRecorder(), req)
		close(requestDone)
	}()
	<-requestStarted

	if err := srv.CloseAfterBackgroundJobs(); err != nil {
		t.Fatal(err)
	}
	select {
	case <-srv.done:
		t.Fatal("server stopped while package request was active")
	case <-time.After(50 * time.Millisecond):
	}

	close(startBackground)
	<-backgroundStarted
	<-requestDone
	select {
	case <-srv.done:
		t.Fatal("server stopped after request returned but background work was active")
	case <-time.After(50 * time.Millisecond):
	}

	close(releaseBackground)
	select {
	case <-srv.done:
	case <-time.After(time.Second):
		t.Fatal("server did not stop after request and background work completed")
	}
}

func TestWrapAllowsUnixSocketRequest(t *testing.T) {
	srv := &Server{unixSocket: true}
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/health", nil)
	req.RemoteAddr = "@"

	srv.wrap(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	})(rec, req)

	if rec.Code != http.StatusNoContent {
		t.Fatalf("status = %d, want %d", rec.Code, http.StatusNoContent)
	}
}

func TestInitialCatalogStateRefreshesEmptySQLiteCatalog(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)

	catalog, needsRefresh := srv.initialCatalogState()
	if !needsRefresh {
		t.Fatal("empty sqlite catalog did not request initial refresh")
	}
	if catalog != nil {
		t.Fatalf("catalog = %#v, want nil", catalog)
	}
}

func TestInitialCatalogStateUsesExistingCatalog(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID:         "pkg",
		Name:       "Package",
		Version:    "1.0.0",
		Repo:       "ZenLabs",
		InstallURL: "install.sh",
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	if _, needsRefresh := srv.initialCatalogState(); !needsRefresh {
		t.Fatal("catalog without a refresh timestamp was considered fresh")
	}
	marker := filepath.Join(st.CacheDir, "catalog.refreshed")
	if err := os.WriteFile(marker, []byte("refreshed"), 0644); err != nil {
		t.Fatal(err)
	}

	catalog, needsRefresh := srv.initialCatalogState()
	if needsRefresh {
		t.Fatal("existing catalog requested initial refresh")
	}
	if len(catalog) != 1 || catalog[0].ID != "pkg" {
		t.Fatalf("catalog = %#v", catalog)
	}
	future := time.Now().Add(time.Hour)
	if err := os.Chtimes(marker, future, future); err != nil {
		t.Fatal(err)
	}
	if _, needsRefresh := srv.initialCatalogState(); !needsRefresh {
		t.Fatal("catalog from before a clock correction was considered fresh")
	}
}

func TestInitialCatalogStateRefreshesCatalogMissingPublicationDates(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "pkg", Name: "Package", Version: "1.0.0", Repo: "ZenLabs", InstallURL: "install.sh",
	}}); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteValue(state.CatalogPublishedAtRefreshKey, "1"); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)

	catalog, needsRefresh := srv.initialCatalogState()
	if !needsRefresh || len(catalog) != 1 {
		t.Fatalf("catalog = %#v, needsRefresh = %t", catalog, needsRefresh)
	}
}

func TestHandlePackageUpdateStartsAllInstalledUpdates(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	rec := httptest.NewRecorder()

	srv.handlePackageUpdate(rec, httptest.NewRequest(http.MethodPost, "/packages/update", nil))

	if rec.Code != http.StatusAccepted {
		t.Fatalf("status = %d, want %d; body=%s", rec.Code, http.StatusAccepted, rec.Body.String())
	}
	var response struct {
		OK      bool `json:"ok"`
		Started bool `json:"started"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if !response.OK || !response.Started {
		t.Fatalf("response = %#v, want started update", response)
	}
}

func TestKindleMaintenanceEndpointsRejectOtherPlatforms(t *testing.T) {
	t.Setenv("ZENPM_PLATFORM", "host")
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)

	for _, path := range []string{"/update", "/uninstall"} {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodPost, path, nil)
		if path == "/update" {
			srv.handleUpdate(rec, req)
		} else {
			srv.handleUninstall(rec, req)
		}
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("%s status = %d, want %d", path, rec.Code, http.StatusBadRequest)
		}
	}
}

func TestPackageListIncludesFeaturedOrder(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	featuredOrder := 10
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "pkg", Name: "Package", Version: "1.0.0", Repo: "ZenLabs", InstallURL: "install.sh",
		Platforms: []string{"host"}, Featured: true, FeaturedOrder: &featuredOrder,
		ReadmeURL: "https://repo.zen-labs.org/packages/host/pkg/README.md", VersionsURL: "https://repo.zen-labs.org/packages/host/pkg/versions.json", ReleaseNotesURL: "https://repo.zen-labs.org/packages/host/pkg/RELEASE_NOTES.md",
		PrereleaseNotesURL: "https://repo.zen-labs.org/packages/host/pkg/PRERELEASE_NOTES.md", PrereleaseVersion: "1.1.0-rc.1", AlphaVersion: "1.1.0-alpha1", PublishedAt: "2026-07-24T12:00:00Z",
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	req := httptest.NewRequest(http.MethodGet, "/packages?platform=host", nil)
	rec := httptest.NewRecorder()
	srv.handlePackageList(rec, req)

	var packages []pkgJSON
	if err := json.Unmarshal(rec.Body.Bytes(), &packages); err != nil {
		t.Fatal(err)
	}
	if len(packages) != 1 || packages[0].FeaturedOrder == nil || *packages[0].FeaturedOrder != featuredOrder {
		t.Fatalf("packages = %#v", packages)
	}
	if packages[0].ReadmeURL != "https://repo.zen-labs.org/packages/host/pkg/README.md" {
		t.Fatalf("ReadmeURL = %q", packages[0].ReadmeURL)
	}
	if packages[0].VersionsURL != "https://repo.zen-labs.org/packages/host/pkg/versions.json" {
		t.Fatalf("VersionsURL = %q", packages[0].VersionsURL)
	}
	if packages[0].ReleaseNotesURL != "https://repo.zen-labs.org/packages/host/pkg/RELEASE_NOTES.md" || packages[0].PrereleaseNotesURL != "https://repo.zen-labs.org/packages/host/pkg/PRERELEASE_NOTES.md" || packages[0].PrereleaseVersion != "1.1.0-rc.1" || packages[0].AlphaVersion != "1.1.0-alpha1" {
		t.Fatalf("release notes metadata = %#v", packages[0])
	}
	if packages[0].PublishedAt != "2026-07-24T12:00:00Z" {
		t.Fatalf("PublishedAt = %q", packages[0].PublishedAt)
	}
}

func TestPackageListReportsInstalledIconPackMetadata(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "solariconpack-zen", Name: "Solar", Category: "iconpacks", Version: "2.0.0", Repo: "ZenLabs", Platforms: []string{"koreader"},
	}}); err != nil {
		t.Fatal(err)
	}
	for asset, version := range map[string]string{"colour.zip": "1.0.0", "mono.zip": "2.0.0"} {
		if err := st.AppendInstalledPatchFile(state.PatchFileEntry{
			PackageID: "solariconpack-zen", Asset: asset, Version: version, Repo: "ZenLabs",
			InstallPath: filepath.Join("icons", "zen", "zen-solar-"+strings.TrimSuffix(asset, ".zip")),
		}); err != nil {
			t.Fatal(err)
		}
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	rec := httptest.NewRecorder()
	srv.handlePackageList(rec, httptest.NewRequest(http.MethodGet, "/packages?platform=koreader", nil))
	var packages []pkgJSON
	if err := json.Unmarshal(rec.Body.Bytes(), &packages); err != nil {
		t.Fatal(err)
	}
	if len(packages) != 1 || packages[0].InstalledVer != "1.0.0" || !packages[0].UpdateAvail || packages[0].LatestVersion != "2.0.0" {
		t.Fatalf("installed pack versions were lost: %s", rec.Body.String())
	}
	item := packages[0]
	if item.InstalledAssetVers["colour.zip"] != "1.0.0" || item.InstalledAssetVers["mono.zip"] != "2.0.0" ||
		!item.InstalledAssetUpdates["colour.zip"] || item.InstalledAssetUpdates["mono.zip"] {
		t.Fatalf("per-pack update information = %+v", item)
	}
	if item.InstalledIconPackIDs["colour.zip"] != "zen-solar-colour" || item.InstalledIconPackIDs["mono.zip"] != "zen-solar-mono" {
		t.Fatalf("per-asset icon pack IDs = %+v", item.InstalledIconPackIDs)
	}
}

func TestReaderBackdropUsesPreparedPreview(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	original := "https://cdn.example/wallpaper.png"
	if err := st.WriteCatalog([]state.CatalogEntry{
		{ID: "readerbackdrop-missing", Repo: "ReaderBackdrop", Platforms: []string{"koreader"}, IconURL: original},
		{ID: "readerbackdrop-thumb", Repo: "ReaderBackdrop", Platforms: []string{"koreader"}, IconURL: "https://cdn.example/thumb.png"},
	}); err != nil {
		t.Fatal(err)
	}
	repositories := repo.New(st)
	srv := New(st, repositories, pkg.New(st, repositories, "host"), 0)
	rec := httptest.NewRecorder()
	srv.handlePackageList(rec, httptest.NewRequest(http.MethodGet, "/packages?platform=koreader", nil))
	var packages []pkgJSON
	if err := json.Unmarshal(rec.Body.Bytes(), &packages); err != nil {
		t.Fatal(err)
	}
	if len(packages) != 2 || packages[0].IconURL != "/packages/readerbackdrop-missing/preview" || packages[1].IconURL != "/packages/readerbackdrop-thumb/preview" {
		t.Fatalf("preview URLs = %#v", packages)
	}

	preview := filepath.Join(t.TempDir(), "preview.png")
	if err := os.WriteFile(preview, []byte("prepared preview"), 0644); err != nil {
		t.Fatal(err)
	}
	preparer := &fakeReadmeImagePreparer{file: preview, transparent: true}
	srv.readmeImages = preparer
	rec = httptest.NewRecorder()
	srv.handlePackageAction(rec, httptest.NewRequest(http.MethodGet, "/packages/readerbackdrop-missing/preview", nil))
	if rec.Code != http.StatusOK || rec.Body.String() != "prepared preview" || preparer.rawURL != original || rec.Header().Get("X-ZenPM-Transparent") != "true" {
		t.Fatalf("preview response = %d %q, source=%q", rec.Code, rec.Body.String(), preparer.rawURL)
	}

	preparer = &fakeReadmeImagePreparer{
		file: preview, previewStarted: make(chan struct{}), previewRelease: make(chan struct{}),
	}
	srv.readmeImages = preparer
	rec = httptest.NewRecorder()
	srv.handlePackageAction(rec, httptest.NewRequest(http.MethodGet, "/packages/readerbackdrop-missing/preview?async=1", nil))
	if rec.Code != http.StatusAccepted {
		t.Fatalf("async preview start = %d %q", rec.Code, rec.Body.String())
	}
	select {
	case <-preparer.previewStarted:
	case <-time.After(time.Second):
		t.Fatal("async preview preparation did not start")
	}
	rec = httptest.NewRecorder()
	srv.handlePackageAction(rec, httptest.NewRequest(http.MethodGet, "/packages/readerbackdrop-missing/preview?async=1", nil))
	if rec.Code != http.StatusAccepted || preparer.previewCalls.Load() != 1 {
		t.Fatalf("shared async preview = %d calls=%d", rec.Code, preparer.previewCalls.Load())
	}
	close(preparer.previewRelease)
	srv.mu.Lock()
	job := srv.previewJobs[original]
	srv.mu.Unlock()
	<-job.done
	rec = httptest.NewRecorder()
	srv.handlePackageAction(rec, httptest.NewRequest(http.MethodGet, "/packages/readerbackdrop-missing/preview?async=1", nil))
	if rec.Body.String() != "prepared preview" || preparer.previewCalls.Load() != 1 {
		t.Fatalf("async preview body = %q calls=%d", rec.Body.String(), preparer.previewCalls.Load())
	}
}

func TestReaderBackdropThumbnailsShareTheRateLimit(t *testing.T) {
	var apiRequests atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		apiRequests.Add(1)
		io.WriteString(w, `[{"name":"quote","count":12}]`)
	}))
	defer upstream.Close()
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteRepos([]state.RepoEntry{{Name: "ReaderBackdrop", URL: upstream.URL}}); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{
		{ID: "readerbackdrop-one", Repo: "ReaderBackdrop", Platforms: []string{"koreader"}, IconURL: "https://cdn.example/one.png"},
		{ID: "readerbackdrop-two", Repo: "ReaderBackdrop", Platforms: []string{"koreader"}, IconURL: "https://cdn.example/two.png"},
	}); err != nil {
		t.Fatal(err)
	}
	repositories := repo.New(st)
	srv := New(st, repositories, pkg.New(st, repositories, "host"), 0)
	// The first thumbnail is told to slow down.
	preparer := &fakeReadmeImagePreparer{
		previewErr: fmt.Errorf("download: %w", &httpdiag.StatusError{StatusCode: http.StatusTooManyRequests, RetryAfter: 2 * time.Minute}),
	}
	srv.readmeImages = preparer

	for _, id := range []string{"readerbackdrop-one", "readerbackdrop-two"} {
		rec := httptest.NewRecorder()
		srv.handlePackageAction(rec, httptest.NewRequest(http.MethodGet, "/packages/"+id+"/preview", nil))
		wait, _ := strconv.Atoi(rec.Header().Get("Retry-After"))
		if rec.Code != http.StatusTooManyRequests || wait < 110 || wait > 120 ||
			!strings.Contains(rec.Body.String(), "ReaderBackdrop is limiting requests; try again in 2 minutes") {
			t.Fatalf("%s preview = HTTP %d, Retry-After %q, %s", id, rec.Code, rec.Header().Get("Retry-After"), rec.Body.String())
		}
	}
	// The second thumbnail was not asked for, and neither is the API.
	if calls := preparer.previewCalls.Load(); calls != 1 {
		t.Fatalf("thumbnails requested during the wait = %d, want 1", calls)
	}
	// A thumbnail already on disk needs no request, so the wait does not hold it back.
	cached := filepath.Join(t.TempDir(), "two.png")
	if err := os.WriteFile(cached, []byte("cached thumbnail"), 0644); err != nil {
		t.Fatal(err)
	}
	preparer.cachedURLs = map[string]string{"https://cdn.example/two.png": cached}
	cachedRec := httptest.NewRecorder()
	srv.handlePackageAction(cachedRec, httptest.NewRequest(http.MethodGet, "/packages/readerbackdrop-two/preview", nil))
	if cachedRec.Code != http.StatusOK || cachedRec.Body.String() != "cached thumbnail" || preparer.previewCalls.Load() != 1 {
		t.Fatalf("cached thumbnail during the wait = HTTP %d %q after %d requests", cachedRec.Code, cachedRec.Body.String(), preparer.previewCalls.Load())
	}
	rec := httptest.NewRecorder()
	srv.handleRepoRefresh(rec, httptest.NewRequest(http.MethodPost, "/repo/refresh?readerbackdrop=tags", strings.NewReader(`{"page":1}`)))
	if rec.Code != http.StatusTooManyRequests || apiRequests.Load() != 0 {
		t.Fatalf("tags during a thumbnail rate limit = HTTP %d after %d API requests", rec.Code, apiRequests.Load())
	}
}

func TestPackageListIncludesInstalledAsset(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "pkg", Name: "Package", Version: "1.1.0", Repo: "ZenLabs", InstallURL: "install.sh", Platforms: []string{"host"},
	}}); err != nil {
		t.Fatal(err)
	}
	if err := st.AppendInstalled(state.InstalledEntry{
		ID: "pkg", Name: "Package", Version: "1.0.0", Repo: "ZenLabs", Asset: "pkg-armv7.zip", UpdateIgnored: true, InstalledAt: "2026-07-24T12:00:00Z",
	}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	req := httptest.NewRequest(http.MethodGet, "/packages?platform=host", nil)
	rec := httptest.NewRecorder()
	srv.handlePackageList(rec, req)

	var packages []pkgJSON
	if err := json.Unmarshal(rec.Body.Bytes(), &packages); err != nil {
		t.Fatal(err)
	}
	if len(packages) != 1 || packages[0].InstalledAsset != "pkg-armv7.zip" || packages[0].InstalledAt != "2026-07-24T12:00:00Z" || !packages[0].UpdateIgnored || !packages[0].UpdateAvail || packages[0].LatestVersion != "1.1.0" {
		t.Fatalf("packages = %#v", packages)
	}
}

func TestPackageUpdateIgnoredStoresInstalledPackagePreference(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.AppendInstalled(state.InstalledEntry{ID: "pkg", Name: "Package", Version: "1.0.0", Repo: "ZenLabs"}); err != nil {
		t.Fatal(err)
	}
	srv := New(st, nil, nil, 0)
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodPost, "/packages/pkg/update-ignored", strings.NewReader(`{"update_ignored":true}`))
	srv.handlePackageAction(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want %d; body=%s", rec.Code, http.StatusOK, rec.Body.String())
	}
	installed, err := st.ReadInstalled()
	if err != nil || len(installed) != 1 || !installed[0].UpdateIgnored {
		t.Fatalf("installed = %#v, %v", installed, err)
	}
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "/packages/pkg/update-ignored", strings.NewReader(`{"update_ignored":false,"update_ignored_version":"1.1.0"}`))
	srv.handlePackageAction(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want %d; body=%s", rec.Code, http.StatusOK, rec.Body.String())
	}
	installed, err = st.ReadInstalled()
	if err != nil || len(installed) != 1 || installed[0].UpdateIgnored || installed[0].UpdateIgnoredVersion != "1.1.0" {
		t.Fatalf("installed after version preference = %#v, %v", installed, err)
	}
}

func TestPackageListIgnoresOnlySelectedUpdateVersion(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "pkg", Name: "Package", Version: "1.1.0", Repo: "ZenLabs", InstallURL: "install.sh", Platforms: []string{"host"},
	}}); err != nil {
		t.Fatal(err)
	}
	if err := st.AppendInstalled(state.InstalledEntry{
		ID: "pkg", Name: "Package", Version: "1.0.0", Repo: "ZenLabs", UpdateIgnoredVersion: "1.1.0",
	}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	list := func() pkgJSON {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "/packages?platform=host", nil)
		srv.handlePackageList(rec, req)
		var packages []pkgJSON
		if err := json.Unmarshal(rec.Body.Bytes(), &packages); err != nil {
			t.Fatal(err)
		}
		if len(packages) != 1 {
			t.Fatalf("packages = %#v", packages)
		}
		return packages[0]
	}
	if item := list(); !item.UpdateAvail || !item.UpdateIgnored || item.LatestVersion != "1.1.0" {
		t.Fatalf("ignored version item = %#v", item)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "pkg", Name: "Package", Version: "1.2.0", Repo: "ZenLabs", InstallURL: "install.sh", Platforms: []string{"host"},
	}}); err != nil {
		t.Fatal(err)
	}
	if item := list(); !item.UpdateAvail || item.UpdateIgnored || item.LatestVersion != "1.2.0" {
		t.Fatalf("next version item = %#v", item)
	}
}

func TestPackageListIncludesInstalledPackageMissingFromCatalog(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "catalog-plugin", Name: "Catalog Plugin", Version: "1.0.0", Repo: "ZenLabs", Platforms: []string{"koreader"},
	}}); err != nil {
		t.Fatal(err)
	}
	if err := st.AppendInstalled(state.InstalledEntry{
		ID: "local-plugin", Name: "local-plugin", Version: "2.3.4",
	}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	req := httptest.NewRequest(http.MethodGet, "/packages?platform=koreader", nil)
	rec := httptest.NewRecorder()
	srv.handlePackageList(rec, req)

	var packages []pkgJSON
	if err := json.Unmarshal(rec.Body.Bytes(), &packages); err != nil {
		t.Fatal(err)
	}
	for _, item := range packages {
		if item.ID == "local-plugin" {
			if !item.Installed || item.Name != "local-plugin" || item.InstalledVer != "2.3.4" ||
				len(item.Platforms) != 1 || item.Platforms[0] != "koreader" {
				t.Fatalf("unmatched installed plugin = %#v", item)
			}
			return
		}
	}
	t.Fatalf("unmatched installed plugin missing from %#v", packages)
}

func TestPackageListIncludesConflicts(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "patch", Name: "Patch", Version: "1.0.0", Repo: "ZenLabs", InstallURL: "install.sh", Platforms: []string{"host"}, IncompatiblePlatforms: []string{"android"}, Conflicts: []string{"zen-ui"},
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	req := httptest.NewRequest(http.MethodGet, "/packages?platform=host", nil)
	rec := httptest.NewRecorder()
	srv.handlePackageList(rec, req)

	var packages []pkgJSON
	if err := json.Unmarshal(rec.Body.Bytes(), &packages); err != nil {
		t.Fatal(err)
	}
	if len(packages) != 1 || len(packages[0].IncompatiblePlatforms) != 1 || packages[0].IncompatiblePlatforms[0] != "android" || len(packages[0].Conflicts) != 1 || packages[0].Conflicts[0] != "zen-ui" {
		t.Fatalf("packages = %#v", packages)
	}
}

func TestApplyUpdateInfoRequiresKnownInstalledVersion(t *testing.T) {
	for _, installedVersion := range []string{"", "0.0.0", "v0.0.0"} {
		item := pkgJSON{Version: "1.2.0", InstalledVer: installedVersion}
		applyUpdateInfo(&item, false, false)
		if item.UpdateAvail {
			t.Errorf("installed version %q marked update available", installedVersion)
		}
	}

	item := pkgJSON{Version: "1.2.0", InstalledVer: "1.1.0"}
	applyUpdateInfo(&item, false, false)
	if !item.UpdateAvail || item.LatestRelease != "1.2.0" {
		t.Fatalf("update info = %#v", item)
	}
}

func TestApplyUpdateInfoIgnoresTagCommitSuffixForSameRelease(t *testing.T) {
	item := pkgJSON{
		Version:      "v1.0.41-7779138817115c22c74fe1c0630436b1f0fb63ff",
		InstalledVer: "1.0.41",
	}
	applyUpdateInfo(&item, false, false)
	if item.UpdateAvail || item.LatestRelease != "" {
		t.Fatalf("update info = %#v", item)
	}
}

func TestApplyUpdateInfoOffersNewerPrerelease(t *testing.T) {
	for _, versions := range [][2]string{
		{"1.0.0-alpha2", "1.0.0-alpha1"},
		{"1.0.0-beta2", "1.0.0-beta1"},
		{"1.0.0-rc2", "1.0.0-rc1"},
	} {
		item := pkgJSON{Version: versions[0], InstalledVer: versions[1]}
		applyUpdateInfo(&item, false, false)
		if !item.UpdateAvail || item.LatestRelease != versions[0] {
			t.Errorf("latest %q, installed %q: update info = %#v", versions[0], versions[1], item)
		}
	}
}

func TestApplyUpdateInfoDoesNotOfferSameVersionPrereleaseToStableInstall(t *testing.T) {
	item := pkgJSON{Version: "2.5.4-beta2", InstalledVer: "2.5.4"}
	applyUpdateInfo(&item, true, false)
	if item.UpdateAvail {
		t.Fatalf("update info = %#v, want no update", item)
	}
}

func TestApplyUpdateInfoUsesNewerCatalogPrerelease(t *testing.T) {
	item := pkgJSON{Version: "1.2.0", PrereleaseVersion: "1.3.0-beta.1", InstalledVer: "1.2.0"}
	applyUpdateInfo(&item, true, false)
	if !item.UpdateAvail || item.LatestVersion != "1.3.0-beta.1" || item.LatestRelease != "1.3.0-beta.1" {
		t.Fatalf("update info = %#v", item)
	}
}

func TestApplyUpdateInfoAlphaChannelExcludesBeta(t *testing.T) {
	item := pkgJSON{ID: "zen-ui", Version: "1.2.0", PrereleaseVersion: "1.3.0-beta1", AlphaVersion: "1.3.0-alpha9", InstalledVer: "1.2.0"}
	applyUpdateInfo(&item, false, false)
	if item.LatestVersion != "1.2.0" {
		t.Fatalf("disabled prerelease update info = %#v", item)
	}

	applyUpdateInfo(&item, true, true)
	if item.LatestVersion != "1.3.0-alpha9" || !item.UpdateAvail {
		t.Fatalf("alpha update info = %#v", item)
	}

	item = pkgJSON{ID: "zen-ui", Version: "1.2.0", PrereleaseVersion: "1.3.0-beta1", AlphaVersion: "1.3.0-alpha9", InstalledVer: "1.3.0-beta1"}
	applyUpdateInfo(&item, true, true)
	if item.LatestVersion != "1.3.0-alpha9" || !item.UpdateAvail || item.LatestRelease != "1.3.0-alpha9" {
		t.Fatalf("alpha update from beta info = %#v", item)
	}

	item = pkgJSON{ID: "zen-ui", Version: "1.2.0", PrereleaseVersion: "1.3.0-beta1", InstalledVer: "1.2.0"}
	applyUpdateInfo(&item, true, true)
	if item.LatestVersion != "" || item.UpdateAvail {
		t.Fatalf("alpha channel without alpha = %#v", item)
	}

	item.ID = "other"
	applyUpdateInfo(&item, false, true)
	if item.LatestVersion != "1.2.0" {
		t.Fatalf("non-ZenOS alpha update info = %#v", item)
	}
}

func TestPackageListIncludesUnmanagedKOReaderPatch(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	root := filepath.Join(t.TempDir(), "koreader")
	t.Setenv("ZENPM_HOME", home)
	t.Setenv("ZENPM_KOREADER_DIR", root)
	if err := os.MkdirAll(filepath.Join(root, "patches"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "reader.lua"), nil, 0644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "patches", "legacy.lua.disabled"), nil, 0644); err != nil {
		t.Fatal(err)
	}

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "pkg", Name: "Package", Version: "1.0.0", Repo: "ZenLabs", InstallURL: "install.sh", Platforms: []string{"koreader"},
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	req := httptest.NewRequest(http.MethodGet, "/packages?platform=koreader", nil)
	rec := httptest.NewRecorder()
	srv.handlePackageList(rec, req)

	var packages []pkgJSON
	if err := json.Unmarshal(rec.Body.Bytes(), &packages); err != nil {
		t.Fatal(err)
	}
	for _, item := range packages {
		if item.UnmanagedPatch {
			if item.ID != "local-patch:legacy.lua" || item.Name != "legacy.lua" || len(item.InstalledAssets) != 1 || item.InstalledAssets[0] != "legacy.lua" {
				t.Fatalf("unmanaged patch item = %#v", item)
			}
			return
		}
	}
	t.Fatalf("unmanaged patch missing from %#v", packages)
}

func TestKOReaderPluginScanEndpoint(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	plugins := filepath.Join(t.TempDir(), "plugins")
	t.Setenv("ZENPM_HOME", home)
	t.Setenv("ZENPM_KOREADER_PLUGIN_DIR", plugins)
	if err := os.MkdirAll(filepath.Join(plugins, "reader.koplugin"), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(plugins, "reader.koplugin", "_meta.lua"), []byte(`return { version = "1.2.3" }`), 0644); err != nil {
		t.Fatal(err)
	}

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "reader", Name: "Reader", Version: "9.0.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "reader",
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	req := httptest.NewRequest(http.MethodPost, "/koreader/plugins/scan", nil)
	rec := httptest.NewRecorder()
	srv.handleKOReaderPluginScan(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body.String())
	}
	var response struct {
		OK      bool `json:"ok"`
		Scanned int  `json:"scanned"`
		Matched int  `json:"matched"`
		Added   int  `json:"added"`
		Updated int  `json:"updated"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if !response.OK || response.Scanned != 1 || response.Matched != 1 || response.Added != 1 || response.Updated != 0 {
		t.Fatalf("response = %+v", response)
	}
}

func TestKOReaderPluginAutoScanFindsStorefrontUpdates(t *testing.T) {
	t.Setenv("ZENPM_HOME", filepath.Join(t.TempDir(), "ZenPM"))
	plugins, extra := t.TempDir(), t.TempDir()
	t.Setenv("ZENPM_KOREADER_PLUGIN_DIR", plugins)
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	catalog := []state.CatalogEntry{
		{ID: "bookends", Name: "Bookends", Version: "5.24.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "bookends"},
		{ID: "bookshelf", Name: "Bookshelf", Version: "4.4.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "bookshelf"},
		{ID: "simple-ui", Name: "Simple UI", Version: "2.7.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "simple_ui"},
	}
	if err := st.WriteCatalog(catalog); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	// Report extra paths even when they are still empty, then simulate Storefront.
	body, err := json.Marshal(map[string]interface{}{"plugin_dirs": []string{extra}})
	if err != nil {
		t.Fatal(err)
	}
	rec := httptest.NewRecorder()
	srv.handleKOReaderPluginScan(rec, httptest.NewRequest(http.MethodPost, "/koreader/plugins/scan", bytes.NewReader(body)))
	if rec.Code != http.StatusOK {
		t.Fatalf("initial scan = %d: %s", rec.Code, rec.Body.String())
	}
	if err := st.WriteValue("koreader_plugins_scanned", "3"); err != nil {
		t.Fatal(err)
	}
	versions := []string{"5.23.1", "4.3.5", "2.6.0"}
	for i, entry := range catalog {
		dir := filepath.Join(extra, entry.PluginModule+".koplugin")
		if i == 0 {
			dir = filepath.Join(plugins, entry.PluginModule+".koplugin")
		}
		if err := os.Mkdir(dir, 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "_meta.lua"), []byte(fmt.Sprintf(`return { version = %q }`, versions[i])), 0644); err != nil {
			t.Fatal(err)
		}
	}
	srv.autoScanKOReaderPlugins()
	rec = httptest.NewRecorder()
	srv.handlePackageList(rec, httptest.NewRequest(http.MethodGet, "/packages?platform=koreader", nil))
	var packages []pkgJSON
	if err := json.Unmarshal(rec.Body.Bytes(), &packages); err != nil {
		t.Fatal(err)
	}
	if len(packages) != 3 {
		t.Fatalf("packages = %#v", packages)
	}
	for _, item := range packages {
		if !item.Installed || !item.UpdateAvail {
			t.Fatalf("Storefront update missing: %#v", item)
		}
		for i, entry := range catalog {
			if item.ID == entry.ID && (item.InstalledVer != versions[i] || item.LatestVersion != entry.Version) {
				t.Fatalf("incorrect Storefront versions: %#v", item)
			}
		}
	}
}

func TestInitialCatalogStateRefreshesStaleCatalog(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "pkg", Name: "Package", Version: "1.0.0", Repo: "ZenLabs", InstallURL: "install.sh",
	}}); err != nil {
		t.Fatal(err)
	}
	// Stamp a refresh marker dated well past the staleness window.
	marker := filepath.Join(st.CacheDir, "catalog.refreshed")
	if err := os.WriteFile(marker, []byte("old"), 0644); err != nil {
		t.Fatal(err)
	}
	stale := time.Now().Add(-catalogMaxAge - time.Hour)
	if err := os.Chtimes(marker, stale, stale); err != nil {
		t.Fatal(err)
	}

	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)

	catalog, needsRefresh := srv.initialCatalogState()
	if !needsRefresh {
		t.Fatal("stale catalog did not request refresh")
	}
	if len(catalog) != 1 {
		t.Fatalf("catalog = %#v, want existing entry returned alongside refresh", catalog)
	}
}

func TestHandlePackageActionReturnsPreflightInstallErrors(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID:         "reader",
		Name:       "Reader",
		Version:    "1.0.0",
		Repo:       "ZenLabs",
		Deps:       []string{"missing"},
		InstallURL: "install.sh",
	}}); err != nil {
		t.Fatal(err)
	}

	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)

	req := httptest.NewRequest(http.MethodPost, "/packages/reader/install", nil)
	rec := httptest.NewRecorder()
	srv.handlePackageAction(rec, req)

	if rec.Code != http.StatusConflict {
		t.Fatalf("status = %d, want %d; body=%s", rec.Code, http.StatusConflict, rec.Body.String())
	}
	if body := rec.Body.String(); !strings.Contains(body, "unknown dependency") {
		t.Fatalf("body = %q, want dependency error", body)
	}
}

func TestPackageActionReportsDefinitiveOperationResult(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)

	rec := httptest.NewRecorder()
	srv.handlePackageAction(rec, httptest.NewRequest(http.MethodPost, "/packages/missing/uninstall", nil))
	if rec.Code != http.StatusAccepted {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body.String())
	}
	var started struct {
		OperationID string `json:"operation_id"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &started); err != nil || started.OperationID == "" {
		t.Fatalf("response = %s, %v", rec.Body.String(), err)
	}

	for deadline := time.Now().Add(time.Second); srv.backgroundJobs.Load() != 0 && time.Now().Before(deadline); {
		time.Sleep(time.Millisecond)
	}
	status := httptest.NewRecorder()
	srv.handlePackageOperation(status, httptest.NewRequest(http.MethodGet, "/package-operations/"+started.OperationID, nil))
	if status.Code != http.StatusOK {
		t.Fatalf("operation status = %d, body = %s", status.Code, status.Body.String())
	}
	var operation packageOperation
	if err := json.Unmarshal(status.Body.Bytes(), &operation); err != nil {
		t.Fatal(err)
	}
	if operation.PackageID != "missing" || operation.Action != "uninstall" || operation.Status != "failed" ||
		!strings.Contains(operation.Error, "not installed") {
		t.Fatalf("operation = %#v", operation)
	}
}

func TestPackageOperationLifecycle(t *testing.T) {
	srv := New(nil, nil, nil, 0)
	id, _ := srv.startPackageOperation("reader", "install")
	srv.finishPackageOperation(id, nil)

	rec := httptest.NewRecorder()
	srv.handlePackageOperation(rec, httptest.NewRequest(http.MethodGet, "/package-operations/"+id, nil))
	var operation packageOperation
	if err := json.Unmarshal(rec.Body.Bytes(), &operation); err != nil {
		t.Fatal(err)
	}
	if rec.Code != http.StatusOK || operation.Status != "succeeded" || operation.PackageID != "reader" {
		t.Fatalf("status = %d, operation = %#v", rec.Code, operation)
	}
	if rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("Cache-Control = %q, want no-store", rec.Header().Get("Cache-Control"))
	}

	missing := httptest.NewRecorder()
	srv.handlePackageOperation(missing, httptest.NewRequest(http.MethodGet, "/package-operations/missing", nil))
	if missing.Code != http.StatusNotFound {
		t.Fatalf("missing status = %d, want 404", missing.Code)
	}
}

func cancelPackageOperationRequest(t *testing.T, srv *Server, method, id string) (int, packageOperation) {
	t.Helper()
	rec := httptest.NewRecorder()
	srv.handlePackageOperation(rec, httptest.NewRequest(method, "/package-operations/"+id+"/cancel", nil))
	var operation packageOperation
	if rec.Code == http.StatusOK {
		if err := json.Unmarshal(rec.Body.Bytes(), &operation); err != nil {
			t.Fatal(err)
		}
	}
	return rec.Code, operation
}

func TestPackageOperationCancelStopsDownload(t *testing.T) {
	srv := New(nil, nil, nil, 0)
	id, ctx := srv.startPackageOperation("reader", "install")
	code, operation := cancelPackageOperationRequest(t, srv, http.MethodPost, id)
	if code != http.StatusOK || !operation.CancelRequested || operation.Applying || operation.Status != "running" {
		t.Fatalf("cancel = %d, %#v", code, operation)
	}
	if ctx.Err() == nil {
		t.Fatal("cancel outside a critical section did not end the operation context")
	}
	if status := srv.finishPackageOperation(id, fmt.Errorf("install reader: fetch: %w", ctx.Err())); status != "cancelled" {
		t.Fatalf("status = %q, want cancelled", status)
	}
	rec := httptest.NewRecorder()
	srv.handlePackageOperation(rec, httptest.NewRequest(http.MethodGet, "/package-operations/"+id, nil))
	var final packageOperation
	if err := json.Unmarshal(rec.Body.Bytes(), &final); err != nil {
		t.Fatal(err)
	}
	if final.Status != "cancelled" || final.Error != "" || final.CancelRequested {
		t.Fatalf("operation = %#v", final)
	}
}

func TestPackageOperationCancelWaitsForCriticalSection(t *testing.T) {
	srv := New(nil, nil, nil, 0)
	id, ctx := srv.startPackageOperation("reader", "reinstall")
	srv.setPackageOperationApplying(id, true)
	code, operation := cancelPackageOperationRequest(t, srv, http.MethodPost, id)
	if code != http.StatusOK || !operation.CancelRequested || !operation.Applying {
		t.Fatalf("cancel = %d, %#v", code, operation)
	}
	if ctx.Err() != nil {
		t.Fatal("cancel interrupted a critical section")
	}
	srv.setPackageOperationApplying(id, false)
	if ctx.Err() == nil {
		t.Fatal("cancel was not applied once the critical section ended")
	}
}

func TestPackageOperationCancelAfterCriticalWorkKeepsResult(t *testing.T) {
	srv := New(nil, nil, nil, 0)
	id, _ := srv.startPackageOperation("reader", "uninstall")
	srv.setPackageOperationApplying(id, true)
	cancelPackageOperationRequest(t, srv, http.MethodPost, id)
	if status := srv.finishPackageOperation(id, nil); status != "succeeded" {
		t.Fatalf("status = %q, want succeeded", status)
	}
	id, ctx := srv.startPackageOperation("reader", "install")
	cancelPackageOperationRequest(t, srv, http.MethodPost, id)
	// A failure the cancel did not cause stays a failure.
	if status := srv.finishPackageOperation(id, errors.New("disk full")); status != "failed" || ctx.Err() == nil {
		t.Fatalf("status = %q", status)
	}
	code, operation := cancelPackageOperationRequest(t, srv, http.MethodPost, id)
	if code != http.StatusOK || operation.Status != "failed" || operation.Error != "disk full" {
		t.Fatalf("cancel of a finished operation = %d, %#v", code, operation)
	}

	if code, _ := cancelPackageOperationRequest(t, srv, http.MethodGet, id); code != http.StatusMethodNotAllowed {
		t.Fatalf("GET cancel = %d, want 405", code)
	}
	if code, _ := cancelPackageOperationRequest(t, srv, http.MethodPost, "missing"); code != http.StatusNotFound {
		t.Fatalf("missing cancel = %d, want 404", code)
	}
	if code, _ := cancelPackageOperationRequest(t, srv, http.MethodPost, "a/b"); code != http.StatusBadRequest {
		t.Fatalf("nested cancel = %d, want 400", code)
	}
}

func TestHandlePackageReleasesWithoutVersionsURLReturnsEmpty(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "reader", Name: "Reader", Repo: "ZenLabs", Source: "https://github.com/owner/reader",
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)

	rec := httptest.NewRecorder()
	srv.handlePackageReleases(rec, httptest.NewRequest(http.MethodGet, "/packages/reader/releases", nil), "reader")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body.String())
	}
	var response struct {
		Releases []json.RawMessage `json:"releases"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if len(response.Releases) != 0 {
		t.Fatalf("response = %#v", response)
	}
}

func TestPackageReadmeURLPrefersHostedCatalogMetadata(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "reader", Name: "Reader", Repo: "ZenLabs", Source: "https://github.com/owner/reader",
		ReadmeURL: "https://repo.zen-labs.org/packages/koreader/reader/README.md",
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)

	readmeURL, imageBaseURL, err := srv.packageReadmeMetadata("reader")
	if err != nil {
		t.Fatal(err)
	}
	if readmeURL != "https://repo.zen-labs.org/packages/koreader/reader/README.md" || imageBaseURL != "https://github.com/owner/reader/raw/HEAD/" {
		t.Fatalf("packageReadmeMetadata() = %q, %q", readmeURL, imageBaseURL)
	}
}

func TestHandlePackageReleasesUsesVersionsURL(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)
	versionsServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{
			"releases": [{
				"tag_name": "v1.39.4",
				"assets": [{
					"name": "rakuyomi-kindlehf.zip",
					"url": "https://github.com/tachibana-shin/rakuyomi/releases/download/v1.39.4/rakuyomi-kindlehf.zip",
					"size": 13555927,
					"digest": "sha256:9fe424cd22cba0f427c62a2711e34eb5598767dbc5909cc68014adcdc6948716"
				}]
			}]
		}`))
	}))
	defer versionsServer.Close()

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID:          "rakuyomi",
		Name:        "Rakuyomi",
		Repo:        "ZenLabs",
		Source:      "https://github.com/tachibana-shin/rakuyomi",
		VersionsURL: versionsServer.URL,
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	rec := httptest.NewRecorder()
	srv.handlePackageReleases(rec, httptest.NewRequest(http.MethodGet, "/packages/rakuyomi/releases", nil), "rakuyomi")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body.String())
	}
	var response struct {
		Releases []struct {
			TagName string `json:"tag_name"`
			Assets  []struct {
				Name string `json:"name"`
			} `json:"assets"`
		} `json:"releases"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if len(response.Releases) != 1 || response.Releases[0].TagName != "v1.39.4" || len(response.Releases[0].Assets) != 1 || response.Releases[0].Assets[0].Name != "rakuyomi-kindlehf.zip" {
		t.Fatalf("response = %#v", response)
	}
}

func TestHandlePackageReleasesUsesSourceAssetsFromVersionsURL(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)
	versionsServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"releases":[
			{"tag_name":"v0.2.3","name":"v0.2.3","assets":[{"name":"source-code.zip","url":"https://api.github.com/repos/Ko-Insight/KoInsight/zipball/v0.2.3"}]},
			{"tag_name":"v0.2.2","name":"v0.2.2","assets":[]}
		]}`))
	}))
	defer versionsServer.Close()

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "koinsight", Name: "KoInsight", Repo: "ZenLabs",
		SourceType: "source", SourceURL: "https://codeload.github.com/Ko-Insight/KoInsight/zip/refs/heads/master",
		VersionsURL: versionsServer.URL,
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	rec := httptest.NewRecorder()
	srv.handlePackageReleases(rec, httptest.NewRequest(http.MethodGet, "/packages/koinsight/releases", nil), "koinsight")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body.String())
	}
	var response struct {
		Releases []struct {
			TagName string `json:"tag_name"`
			Assets  []struct {
				Name string `json:"name"`
				URL  string `json:"url"`
			} `json:"assets"`
		} `json:"releases"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if len(response.Releases) != 1 || response.Releases[0].TagName != "v0.2.3" || len(response.Releases[0].Assets) != 1 {
		t.Fatalf("response = %#v", response)
	}
	asset := response.Releases[0].Assets[0]
	if asset.Name != "source-code.zip" || asset.URL != "https://api.github.com/repos/Ko-Insight/KoInsight/zipball/v0.2.3" {
		t.Fatalf("source asset = %#v", asset)
	}
}

func TestHandlePackageReleasesHidesCompatibilityAssetBesideCanonicalAsset(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)
	versionsServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"releases":[
			{"tag_name":"v3.0.0","assets":[
				{"name":"zenos.koplugin.zip","url":"https://example.com/zenos.zip"},
				{"name":"zen_ui.koplugin.zip","url":"https://example.com/zen-ui.zip"}
			]},
			{"tag_name":"v2.5.4","assets":[
				{"name":"zen_ui.koplugin.zip","url":"https://example.com/zen-ui-old.zip"}
			]}
		]}`))
	}))
	defer versionsServer.Close()

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "zen-ui", Name: "ZenOS", Repo: "ZenLabs", VersionsURL: versionsServer.URL,
		SourceType: "release", SourceAsset: "zenos.koplugin.zip",
		SourceAssetAliases: []string{"zen_ui.koplugin.zip"},
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	rec := httptest.NewRecorder()
	srv.handlePackageReleases(rec, httptest.NewRequest(http.MethodGet, "/packages/zen-ui/releases", nil), "zen-ui")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body.String())
	}
	var response struct {
		Releases []struct {
			Assets []struct {
				Name string `json:"name"`
			} `json:"assets"`
		} `json:"releases"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if len(response.Releases) != 2 || len(response.Releases[0].Assets) != 1 || response.Releases[0].Assets[0].Name != "zenos.koplugin.zip" {
		t.Fatalf("canonical release assets = %#v", response.Releases)
	}
	if len(response.Releases[1].Assets) != 1 || response.Releases[1].Assets[0].Name != "zen_ui.koplugin.zip" {
		t.Fatalf("legacy-only release assets = %#v", response.Releases)
	}

	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "zen-ui", Name: "ZenOS", Repo: "ZenLabs", VersionsURL: versionsServer.URL,
		SourceType: "release", SourceAsset: "zen_ui.koplugin.zip",
		SourceAssetAliases: []string{"zen_ui.koplugin.zip"},
	}}); err != nil {
		t.Fatal(err)
	}
	rec = httptest.NewRecorder()
	srv.handlePackageReleases(rec, httptest.NewRequest(http.MethodGet, "/packages/zen-ui/releases", nil), "zen-ui")
	if rec.Code != http.StatusOK {
		t.Fatalf("legacy source status = %d, body = %s", rec.Code, rec.Body.String())
	}
	response.Releases = nil
	if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if len(response.Releases) != 2 || len(response.Releases[1].Assets) != 1 || response.Releases[1].Assets[0].Name != "zen_ui.koplugin.zip" {
		t.Fatalf("current legacy source asset was hidden = %#v", response.Releases)
	}
}

func TestPackageReadmeURLRequiresHostedMetadata(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "reader", Name: "Reader", Repo: "ZenLabs", Source: "https://github.com/owner/reader",
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)
	if _, _, err := srv.packageReadmeMetadata("reader"); err == nil || !strings.Contains(err.Error(), "no README URL") {
		t.Fatalf("packageReadmeMetadata() error = %v", err)
	}
}

func TestHandlePackageReadmeReturnsMarkdownAndBaseURL(t *testing.T) {
	readmeServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/README.md" {
			http.Redirect(w, r, "/docs/README.md", http.StatusFound)
			return
		}
		if r.URL.Path != "/docs/README.md" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte("# Reader\n\n![Logo](logo.png)"))
	}))
	defer readmeServer.Close()

	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "reader", Name: "Reader", Repo: "ZenLabs", Source: "https://github.com/owner/reader", ReadmeURL: readmeServer.URL + "/README.md",
	}}); err != nil {
		t.Fatal(err)
	}
	srv := New(st, repo.New(st), pkg.New(st, repo.New(st), "host"), 0)
	imageURL := "https://github.com/owner/reader/raw/HEAD/logo.png"
	imageRef := filepath.Join(st.CacheDir, "readme-images", "logo.ref")
	preparer := &fakeReadmeImagePreparer{
		refs:     map[string]string{imageURL: imageRef},
		started:  make(chan struct{}),
		release:  make(chan struct{}),
		finished: make(chan struct{}),
	}
	srv.readmeImages = preparer
	rec := httptest.NewRecorder()
	srv.handlePackageReadme(rec, httptest.NewRequest(http.MethodGet, "/packages/reader/readme", nil), "reader")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body.String())
	}
	var response struct {
		Readme        string            `json:"readme"`
		ReadmeBaseURL string            `json:"readme_base_url"`
		ImageBaseURL  string            `json:"readme_image_base_url"`
		ImageRefs     map[string]string `json:"readme_image_refs"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if response.Readme != "# Reader\n\n![Logo](logo.png)" || response.ReadmeBaseURL != readmeServer.URL+"/docs/" || response.ImageBaseURL != "https://github.com/owner/reader/raw/HEAD/" {
		t.Fatalf("response = %#v", response)
	}
	if response.ImageRefs[imageURL] != imageRef || preparer.markdown != response.Readme || preparer.baseURL != response.ImageBaseURL {
		t.Fatalf("image preparation metadata = %#v / %#v", response.ImageRefs, preparer)
	}
	select {
	case <-preparer.started:
	case <-time.After(time.Second):
		t.Fatal("README image preparation did not start")
	}
	close(preparer.release)
	select {
	case <-preparer.finished:
	case <-time.After(time.Second):
		t.Fatal("README image preparation did not finish")
	}
}

func TestHandlePackageReleaseNotesIncludesPrereleaseDocuments(t *testing.T) {
	notesServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/RELEASE_NOTES.md":
			_, _ = w.Write([]byte("# Stable"))
		case "/PRERELEASE_NOTES.md":
			_, _ = w.Write([]byte("# Preview"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer notesServer.Close()

	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "reader", Name: "Reader", Version: "1.0.0", Repo: "ZenLabs", Source: "https://github.com/owner/reader",
		ReleaseNotesURL: notesServer.URL + "/RELEASE_NOTES.md", PrereleaseNotesURL: notesServer.URL + "/PRERELEASE_NOTES.md",
		PrereleaseVersion: "1.1.0-rc.1",
	}}); err != nil {
		t.Fatal(err)
	}
	srv := New(st, repo.New(st), pkg.New(st, repo.New(st), "host"), 0)
	rec := httptest.NewRecorder()
	srv.handlePackageReleaseNotes(rec, httptest.NewRequest(http.MethodGet, "/packages/reader/release-notes?prerelease=1", nil), "reader")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, body = %s", rec.Code, rec.Body.String())
	}
	var response struct {
		ReleaseNotes string `json:"release_notes"`
		Version      string `json:"version"`
		BaseURL      string `json:"release_notes_base_url"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if response.ReleaseNotes != "# Preview\n\n# Stable" || response.Version != "1.1.0-rc.1" || response.BaseURL != notesServer.URL+"/" {
		t.Fatalf("response = %#v", response)
	}

	for _, prereleaseVersion := range []string{"1.40.1", "1.43.4", "1.43.4-rc.1"} {
		t.Run(prereleaseVersion, func(t *testing.T) {
			if err := st.WriteCatalog([]state.CatalogEntry{{
				ID: "reader", Name: "Reader", Version: "1.43.4", Repo: "ZenLabs",
				ReleaseNotesURL: notesServer.URL + "/RELEASE_NOTES.md", PrereleaseNotesURL: notesServer.URL + "/PRERELEASE_NOTES.md",
				PrereleaseVersion: prereleaseVersion,
			}}); err != nil {
				t.Fatal(err)
			}
			rec := httptest.NewRecorder()
			srv.handlePackageReleaseNotes(rec, httptest.NewRequest(http.MethodGet, "/packages/reader/release-notes?prerelease=1", nil), "reader")
			if rec.Code != http.StatusOK {
				t.Fatalf("status = %d, body = %s", rec.Code, rec.Body.String())
			}
			if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil {
				t.Fatal(err)
			}
			if response.ReleaseNotes != "# Stable\n\n# Preview" || response.Version != "1.43.4" {
				t.Fatalf("response = %#v, want stable and prerelease notes", response)
			}
		})
	}

	for _, query := range []string{"", "?prerelease=0"} {
		rec := httptest.NewRecorder()
		srv.handlePackageReleaseNotes(rec, httptest.NewRequest(http.MethodGet, "/packages/reader/release-notes"+query, nil), "reader")
		if rec.Code != http.StatusOK {
			t.Fatalf("status = %d, body = %s", rec.Code, rec.Body.String())
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &response); err != nil {
			t.Fatal(err)
		}
		if response.ReleaseNotes != "# Stable" || response.Version != "1.43.4" {
			t.Fatalf("response = %#v, want only stable release notes", response)
		}
	}
}

func TestShouldLogAccessSkipsRoutineSuccessfulPolling(t *testing.T) {
	tests := []struct {
		method string
		target string
		status int
		want   bool
	}{
		{http.MethodGet, "/health", http.StatusOK, false},
		{http.MethodGet, "/packages?platform=kindle", http.StatusOK, false},
		{http.MethodGet, "/log?tail=500", http.StatusOK, false},
		{http.MethodGet, "/repos", http.StatusOK, false},
		{http.MethodGet, "/package-operations/42", http.StatusOK, false},
		{http.MethodGet, "/packages?platform=kindle", http.StatusInternalServerError, true},
		{http.MethodPost, "/packages/reader/uninstall", http.StatusAccepted, true},
		{http.MethodGet, "/packages/reader/assets", http.StatusOK, true},
	}

	for _, tt := range tests {
		req := httptest.NewRequest(tt.method, tt.target, nil)
		if got := shouldLogAccess(req, tt.status); got != tt.want {
			t.Fatalf("shouldLogAccess(%s %s, %d) = %v, want %v", tt.method, tt.target, tt.status, got, tt.want)
		}
	}
}

func TestWrapLogsHTTPErrorDetail(t *testing.T) {
	logPath := filepath.Join(t.TempDir(), "zenpm.log")
	log.Init(logPath)
	t.Cleanup(func() { log.Init("") })

	srv := &Server{unixSocket: true}
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/packages/reader/releases", nil)
	responseDetail := "versions request: upstream returned HTTP 429 Too Many Requests"
	srv.wrap(func(w http.ResponseWriter, _ *http.Request) {
		http.Error(w, responseDetail, http.StatusBadGateway)
	})(rec, req)
	if rec.Body.String() != responseDetail+"\n" {
		t.Fatalf("response body = %q, want complete handler error", rec.Body.String())
	}

	data, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatal(err)
	}
	line := string(data)
	for _, detail := range []string{
		"WARN",
		"GET /packages/reader/releases",
		"502 Bad Gateway",
		`error="versions request: upstream returned HTTP 429 Too Many Requests"`,
	} {
		if !strings.Contains(line, detail) {
			t.Fatalf("access log = %q, want %q", line, detail)
		}
	}
}

func TestShouldLogClientMessageKeepsImportantWAFLogs(t *testing.T) {
	tests := map[string]bool{
		"[home] script loaded":                                   false,
		"[package-card] id=reader imageSrc=icon.svg":             false,
		"[waf] package action request: POST /packages/a/install": true,
		"[details] uninstall started for reader":                 true,
		"[sources.js] JS ERROR: boom":                            true,
		"[installed] Daemon unreachable after 5 retries":         true,
	}

	for message, want := range tests {
		if got := shouldLogClientMessage(message); got != want {
			t.Fatalf("shouldLogClientMessage(%q) = %v, want %v", message, got, want)
		}
	}
}

func TestPackageOperationReportsProgress(t *testing.T) {
	srv := New(nil, nil, nil, 0)
	id, _ := srv.startPackageOperation("reader", "install")
	read := func() packageOperation {
		t.Helper()
		rec := httptest.NewRecorder()
		srv.handlePackageOperation(rec, httptest.NewRequest(http.MethodGet, "/package-operations/"+id, nil))
		var operation packageOperation
		if err := json.Unmarshal(rec.Body.Bytes(), &operation); err != nil {
			t.Fatal(err)
		}
		return operation
	}
	report := func(progress pkg.Progress) { srv.setPackageOperationProgress(id, progress) }

	report(pkg.Progress{Package: "libfoo", Stage: pkg.StageDownloading, Downloaded: 512, Total: 2048})
	operation := read()
	if operation.Stage != "downloading" || operation.CurrentPackage != "libfoo" ||
		operation.BytesDone != 512 || operation.BytesTotal != 2048 {
		t.Fatalf("dependency download = %#v", operation)
	}
	report(pkg.Progress{Package: "reader", Stage: pkg.StageDownloading, Downloaded: 100, Total: -1})
	operation = read()
	if operation.CurrentPackage != "" || operation.BytesDone != 100 || operation.BytesTotal != 0 {
		t.Fatalf("download of unknown size = %#v", operation)
	}
	report(pkg.Progress{Package: "reader", Stage: pkg.StageInstalling})
	operation = read()
	if operation.Stage != "installing" || operation.BytesDone != 0 {
		t.Fatalf("installing = %#v", operation)
	}
	srv.finishPackageOperation(id, nil)
	report(pkg.Progress{Package: "reader", Stage: pkg.StageDownloading, Downloaded: 1})
	if operation = read(); operation.Status != "succeeded" || operation.Stage != "installing" {
		t.Fatalf("a finished operation changed: %#v", operation)
	}
}

// An install started through the API reports its download while it runs.
func TestPackageActionReportsDownloadProgress(t *testing.T) {
	t.Setenv("ZENPM_HOME", filepath.Join(t.TempDir(), "ZenPM"))
	koHome := t.TempDir()
	t.Setenv("HOME", koHome)
	if err := os.MkdirAll(filepath.Join(koHome, ".config", "koreader", "plugins"), 0755); err != nil {
		t.Fatal(err)
	}
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	started := make(chan struct{}, 1)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", "1048576")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("PK"))
		w.(http.Flusher).Flush()
		select {
		case started <- struct{}{}:
		case <-r.Context().Done():
		}
		<-r.Context().Done()
	}))
	defer upstream.Close()
	defer upstream.CloseClientConnections()
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID:        "plugin",
		Name:      "Plugin",
		Version:   "1.0.0",
		Repo:      "ZenLabs",
		Platforms: []string{"koreader"},
		Source:    "https://github.com/owner/plugin",
		Assets:    `[{"arch":"any","asset":"plugin.koplugin.zip","url":"` + upstream.URL + `/plugin.koplugin.zip"}]`,
	}}); err != nil {
		t.Fatal(err)
	}
	repos := repo.New(st)
	srv := New(st, repos, pkg.New(st, repos, "host"), 0)

	rec := httptest.NewRecorder()
	srv.handlePackageAction(rec, httptest.NewRequest(http.MethodPost, "/packages/plugin/install", nil))
	var accepted struct {
		OperationID string `json:"operation_id"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &accepted); err != nil || rec.Code != http.StatusAccepted {
		t.Fatalf("start = %d %s", rec.Code, rec.Body.String())
	}
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("the download did not start")
	}
	var operation packageOperation
	for deadline := time.Now().Add(2 * time.Second); time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
		status := httptest.NewRecorder()
		srv.handlePackageOperation(status, httptest.NewRequest(http.MethodGet, "/package-operations/"+accepted.OperationID, nil))
		if err := json.Unmarshal(status.Body.Bytes(), &operation); err != nil {
			t.Fatal(err)
		}
		if operation.BytesDone == 2 {
			break
		}
	}
	if operation.Status != "running" || operation.Stage != "downloading" ||
		operation.BytesDone != 2 || operation.BytesTotal != 1048576 || operation.CurrentPackage != "" {
		t.Fatalf("operation mid-download = %#v", operation)
	}

	if code, _ := cancelPackageOperationRequest(t, srv, http.MethodPost, accepted.OperationID); code != http.StatusOK {
		t.Fatalf("cancel = %d", code)
	}
	for deadline := time.Now().Add(5 * time.Second); srv.backgroundJobs.Load() != 0 && time.Now().Before(deadline); {
		time.Sleep(time.Millisecond)
	}
	if srv.backgroundJobs.Load() != 0 {
		t.Fatal("the cancelled install did not finish")
	}
}
