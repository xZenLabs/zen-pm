package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/xZenLabs/zen-pm/internal/log"
	"github.com/xZenLabs/zen-pm/internal/maintenance"
	"github.com/xZenLabs/zen-pm/internal/pkg"
	"github.com/xZenLabs/zen-pm/internal/platform"
	"github.com/xZenLabs/zen-pm/internal/readmeimages"
	"github.com/xZenLabs/zen-pm/internal/releases"
	"github.com/xZenLabs/zen-pm/internal/repo"
	"github.com/xZenLabs/zen-pm/internal/state"
)

// Version is injected at build time via ldflags or set by cmd/zenpm.
var Version = "dev"

// Server is the ZenPM HTTP API server.
type Server struct {
	st         *state.State
	repos      *repo.Manager
	pkgs       *pkg.Manager
	port       int
	unixSocket bool

	// IdleTimeout stops an otherwise idle server. It is used by the Android
	// companion so its foreground service does not remain alive indefinitely.
	IdleTimeout time.Duration

	// KOReaderUpdateDir is shared with the plugin even when the backend
	// runs in the Android companion's private storage.
	KOReaderUpdateDir string

	mu             sync.Mutex
	httpServer     *http.Server
	listener       net.Listener
	closed         bool
	done           chan struct{}
	closeDone      sync.Once
	activeRequests atomic.Int32
	backgroundJobs atomic.Int32
	closeAfterJobs atomic.Bool
	lastActivity   atomic.Int64
	StartedAt      time.Time
	readmeImages   readmeImagePreparer
	catalogRefresh *catalogRefresh
	previewJobs    map[string]*previewJob
	packageOps     map[string]packageOperation
	nextPackageOp  uint64
}

type catalogRefresh struct {
	done chan struct{}
	err  error // read only after done is closed
}

type previewJob struct {
	done        chan struct{}
	file        string
	transparent bool
	err         error
}

type packageOperation struct {
	ID        string `json:"id"`
	PackageID string `json:"package_id"`
	Action    string `json:"action"`
	// Status is running, then succeeded, failed or cancelled.
	Status string `json:"status"`
	Error  string `json:"error,omitempty"`
	// CancelRequested reports a cancel the operation has not acted on yet,
	// or did not act on because it had finished.
	CancelRequested bool `json:"cancel_requested,omitempty"`
	// Applying reports that the operation is changing files or records and
	// will not stop on a cancel until that step ends.
	Applying bool `json:"applying,omitempty"`
	// Stage is downloading or installing while an install reports progress.
	Stage string `json:"stage,omitempty"`
	// CurrentPackage is the package being worked on, when it is a dependency
	// rather than PackageID itself.
	CurrentPackage string `json:"current_package,omitempty"`
	// BytesDone and BytesTotal count the current download. BytesTotal is
	// left out when the server did not give a size.
	BytesDone  int64 `json:"bytes_done,omitempty"`
	BytesTotal int64 `json:"bytes_total,omitempty"`

	Update *koreaderUpdate `json:"update,omitempty"`

	cancel context.CancelFunc
}

type readmeImagePreparer interface {
	References(markdown, baseURL string) map[string]string
	Prepare(refs map[string]string) error
	PrepareURL(rawURL string) (string, bool, error)
	CachedURL(rawURL string) (file string, transparent, ok bool)
}

type pkgJSON struct {
	ID                    string            `json:"id"`
	Name                  string            `json:"name"`
	Version               string            `json:"version"`
	Description           string            `json:"description"`
	Author                string            `json:"author"`
	Tags                  []string          `json:"tags"`
	Category              string            `json:"category,omitempty"`
	Platforms             []string          `json:"platforms"`
	IncompatiblePlatforms []string          `json:"incompatible_platforms,omitempty"`
	Conflicts             []string          `json:"conflicts,omitempty"`
	Repo                  string            `json:"repo"`
	RepoTrust             string            `json:"repo_trust,omitempty"`
	RepoDefault           bool              `json:"repo_default,omitempty"`
	Installed             bool              `json:"installed"`
	InstalledVer          string            `json:"installed_version,omitempty"`
	InstalledAt           string            `json:"installed_at,omitempty"`
	InstalledAsset        string            `json:"installed_asset,omitempty"`
	UpdateIgnored         bool              `json:"update_ignored,omitempty"`
	InstalledAssets       []string          `json:"installed_assets,omitempty"`
	InstalledAssetDates   map[string]string `json:"installed_asset_dates,omitempty"`
	InstalledAssetVers    map[string]string `json:"installed_asset_versions,omitempty"`
	InstalledAssetUpdates map[string]bool   `json:"installed_asset_updates,omitempty"`
	InstalledIconPackIDs  map[string]string `json:"installed_icon_pack_ids,omitempty"`
	UnmanagedPatch        bool              `json:"unmanaged_patch,omitempty"`
	LatestVersion         string            `json:"latest_version,omitempty"`
	LatestRelease         string            `json:"latest_release,omitempty"`
	UpdateAvail           bool              `json:"update_available,omitempty"`
	IconURL               string            `json:"icon_url,omitempty"`
	RepoIconURL           string            `json:"repo_icon_url,omitempty"`
	ImageURL              string            `json:"image_url,omitempty"`
	Images                []string          `json:"images,omitempty"`
	Featured              bool              `json:"featured,omitempty"`
	FeaturedImage         string            `json:"featured_image,omitempty"`
	FeaturedOrder         *int              `json:"featured_order,omitempty"`
	Source                string            `json:"source,omitempty"`
	SourceAsset           string            `json:"source_asset,omitempty"`
	SourceType            string            `json:"source_type,omitempty"`
	SourceURL             string            `json:"source_url,omitempty"`
	ReadmeURL             string            `json:"readme_url,omitempty"`
	VersionsURL           string            `json:"versions_url,omitempty"`
	ReleaseNotesURL       string            `json:"release_notes_url,omitempty"`
	PrereleaseNotesURL    string            `json:"prerelease_notes_url,omitempty"`
	PrereleaseVersion     string            `json:"prerelease_version,omitempty"`
	AlphaVersion          string            `json:"alpha_version,omitempty"`
	PublishedAt           string            `json:"published_at,omitempty"`
	Stars                 string            `json:"stars,omitempty"`
	PluginModule          string            `json:"plugin_module,omitempty"`
	PluginModuleAliases   []string          `json:"plugin_module_aliases,omitempty"`
	SourceAssetAliases    []string          `json:"source_asset_aliases,omitempty"`
	Assets                json.RawMessage   `json:"assets,omitempty"`
	Constraints           json.RawMessage   `json:"constraints,omitempty"`
}

func New(st *state.State, repos *repo.Manager, pkgs *pkg.Manager, port int) *Server {
	srv := &Server{st: st, repos: repos, pkgs: pkgs, port: port, done: make(chan struct{})}
	if st != nil {
		srv.KOReaderUpdateDir = st.TmpDir
		srv.readmeImages = readmeimages.New(filepath.Join(st.CacheDir, "readme-images"))
	}
	return srv
}

func (s *Server) ListenAndServe() error {
	addr := fmt.Sprintf("127.0.0.1:%d", s.port)
	return s.listenAndServe(addr, func() (net.Listener, error) {
		return s.listen(addr)
	})
}

func (s *Server) ListenAndServeUnix(path string) error {
	s.unixSocket = true
	bound := false
	err := s.listenAndServe("unix:"+path, func() (net.Listener, error) {
		ln, listenErr := s.listenUnix(path)
		if listenErr == nil {
			bound = true
		}
		return ln, listenErr
	})
	if errors.Is(err, errServerAlreadyRunning) {
		return nil
	}
	if bound && !isAbstractUnixSocket(path) {
		_ = os.Remove(path)
	}
	return err
}

func (s *Server) listenAndServe(addr string, bind func() (net.Listener, error)) error {
	s.touch()
	defer s.signalDone()
	state.StartupTrace("HTTP server: configuring routes.")
	mux := http.NewServeMux()
	mux.HandleFunc("/health", s.wrap(s.handleHealth))
	mux.HandleFunc("/repos", s.wrap(s.handleRepos))
	mux.HandleFunc("/repos/", s.wrap(s.handleRepoByName))
	mux.HandleFunc("/repo/refresh", s.wrap(s.handleRepoRefresh))
	mux.HandleFunc("/koreader/plugins/scan", s.wrap(s.handleKOReaderPluginScan))
	mux.HandleFunc("/koreader/update", s.wrap(s.handleKOReaderUpdate))
	mux.HandleFunc("/koreader/update/check", s.wrap(s.handleKOReaderUpdate))
	mux.HandleFunc("/packages", s.wrap(s.handlePackageList))
	mux.HandleFunc("/packages/update", s.wrap(s.handlePackageUpdate))
	mux.HandleFunc("/packages/", s.wrap(s.handlePackageAction))
	mux.HandleFunc("/package-operations/", s.wrap(s.handlePackageOperation))
	mux.HandleFunc("/log", s.wrap(s.handleLog))
	mux.HandleFunc("/log/client", s.wrap(s.handleClientLog))
	mux.HandleFunc("/dialog", s.wrap(s.handleDialog))
	mux.HandleFunc("/foreground", s.wrap(s.handleForeground))
	mux.HandleFunc("/update", s.wrap(s.handleUpdate))
	mux.HandleFunc("/uninstall", s.wrap(s.handleUninstall))

	state.StartupTrace("HTTP server: binding " + addr + ".")
	httpServer := &http.Server{Handler: mux}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	s.httpServer = httpServer
	s.mu.Unlock()

	ln, err := bind()
	if err != nil {
		return err
	}
	s.mu.Lock()
	s.listener = ln
	closed := s.closed
	s.mu.Unlock()
	if closed {
		_ = ln.Close()
		return nil
	}
	state.StartupTrace("HTTP server: listening on " + addr + ".")
	if !s.StartedAt.IsZero() {
		log.Infof("Timing: server listening on %s, %dms after process start", addr, time.Since(s.StartedAt).Milliseconds())
	} else {
		log.Infof("ZenPM server listening on %s", addr)
	}
	// Bind before starting work so a duplicate daemon cannot refresh the same DB.
	// Disk scanning must also stay off the path to the first health response.
	s.runBackground(func() {
		s.pruneKOReaderUpdates(time.Now())
		catalog, needsRefresh := s.initialCatalogState()
		if needsRefresh {
			s.startCatalogRefresh()
		} else {
			s.autoScanKOReaderPlugins()
			s.repos.CacheInstalledUninstallScripts(catalog)
		}
	})
	go s.periodicRefresh()
	if s.IdleTimeout > 0 {
		go s.stopWhenIdle()
	}
	err = httpServer.Serve(ln)
	if errors.Is(err, http.ErrServerClosed) {
		return nil
	}
	return err
}

var errServerAlreadyRunning = errors.New("ZenPM server already running")

// listen binds addr, resolving the two racy port-conflict cases that arise when
// the native installer daemon and the KOReader plugin both target port 18765:
//   - a healthy ZenPM already owns the port → duplicate launch, exit clean(0) so
//     the frontend keeps using the live daemon instead of seeing a crash.
//   - the port is held by a predecessor still shutting down (plugin pkill'd it a
//     moment ago) → retry the bind for a few seconds while the socket drains.
func (s *Server) listen(addr string) (net.Listener, error) {
	const attempts = 10
	for i := 0; ; i++ {
		ln, err := net.Listen("tcp", addr)
		if err == nil {
			return ln, nil
		}
		if !errors.Is(err, syscall.EADDRINUSE) {
			return nil, fmt.Errorf("listen %s: %w", addr, err)
		}
		if s.daemonAlreadyRunning(addr) {
			log.Infof("ZenPM already running on %s — this instance exiting", addr)
			os.Exit(0)
		}
		if i >= attempts {
			return nil, fmt.Errorf("listen %s: %w", addr, err)
		}
		log.Infof("Port %s busy but no healthy daemon — retrying bind (%d/%d)", addr, i+1, attempts)
		time.Sleep(500 * time.Millisecond)
	}
}

func (s *Server) listenUnix(path string) (net.Listener, error) {
	if path == "" {
		return nil, errors.New("Unix socket path is empty")
	}
	if isAbstractUnixSocket(path) {
		ln, err := net.Listen("unix", path)
		if err != nil {
			return nil, fmt.Errorf("listen unix:%s: %w", path, err)
		}
		return ln, nil
	}
	if info, err := os.Lstat(path); err == nil {
		if info.Mode()&os.ModeSocket == 0 {
			return nil, fmt.Errorf("listen unix:%s: existing path is not a socket", path)
		}
		conn, dialErr := net.DialTimeout("unix", path, 200*time.Millisecond)
		if dialErr == nil {
			conn.Close()
			log.Infof("ZenPM already running on unix:%s — this instance exiting", path)
			return nil, errServerAlreadyRunning
		}
		if err := os.Remove(path); err != nil {
			return nil, fmt.Errorf("remove stale Unix socket %s: %w", path, err)
		}
	} else if !os.IsNotExist(err) {
		return nil, fmt.Errorf("inspect Unix socket %s: %w", path, err)
	}

	ln, err := net.Listen("unix", path)
	if err != nil {
		return nil, fmt.Errorf("listen unix:%s: %w", path, err)
	}
	if err := os.Chmod(path, 0o600); err != nil {
		ln.Close()
		_ = os.Remove(path)
		return nil, fmt.Errorf("secure Unix socket %s: %w", path, err)
	}
	return ln, nil
}

func isAbstractUnixSocket(path string) bool {
	return strings.HasPrefix(path, "@")
}

// Close stops a running server and any idle/background bookkeeping attached to
// it. It is safe to call before the listener is fully initialized.
func (s *Server) Close() error {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	s.closed = true
	httpServer := s.httpServer
	listener := s.listener
	s.mu.Unlock()
	s.signalDone()
	if httpServer != nil {
		err := httpServer.Close()
		if err == nil || errors.Is(err, http.ErrServerClosed) {
			return nil
		}
		return err
	}
	if listener != nil {
		return listener.Close()
	}
	return nil
}

// CloseAfterBackgroundJobs requests a non-blocking shutdown that lets active
// requests and accepted package operations finish first. Android calls this
// from its service main thread, so waiting synchronously here would risk an ANR.
func (s *Server) CloseAfterBackgroundJobs() error {
	s.closeAfterJobs.Store(true)
	return s.closeIfWorkFinished()
}

func (s *Server) closeIfWorkFinished() error {
	if s.activeRequests.Load() == 0 && s.backgroundJobs.Load() == 0 {
		return s.Close()
	}
	return nil
}

func (s *Server) signalDone() {
	s.closeDone.Do(func() {
		if s.done == nil {
			s.done = make(chan struct{})
		}
		close(s.done)
	})
}

func (s *Server) touch() {
	s.lastActivity.Store(time.Now().UnixNano())
}

func (s *Server) runBackground(work func()) {
	s.backgroundJobs.Add(1)
	s.touch()
	go func() {
		defer func() {
			remaining := s.backgroundJobs.Add(-1)
			s.touch()
			if remaining == 0 && s.closeAfterJobs.Load() {
				_ = s.closeIfWorkFinished()
			}
		}()
		work()
	}()
}

func (s *Server) stopWhenIdle() {
	interval := s.IdleTimeout / 10
	if interval < 25*time.Millisecond {
		interval = 25 * time.Millisecond
	}
	if interval > 5*time.Second {
		interval = 5 * time.Second
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-s.done:
			return
		case <-ticker.C:
			lastActivity := time.Unix(0, s.lastActivity.Load())
			if s.activeRequests.Load() != 0 || s.backgroundJobs.Load() != 0 || time.Since(lastActivity) < s.IdleTimeout {
				continue
			}
			log.Infof("ZenPM server idle for %s — stopping", s.IdleTimeout)
			_ = s.Close()
			return
		}
	}
}

// daemonAlreadyRunning probes /health to confirm a live ZenPM daemon owns addr,
// distinguishing a duplicate launch from a foreign process squatting the port.
func (s *Server) daemonAlreadyRunning(addr string) bool {
	client := http.Client{Timeout: 2 * time.Second}
	resp, err := client.Get("http://" + addr + "/health")
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	return resp.StatusCode == http.StatusOK
}

// catalogMaxAge is how stale the catalog may get before a refresh is forced.
const catalogMaxAge = 24 * time.Hour

func (s *Server) initialCatalogState() ([]*repo.CatalogEntry, bool) {
	catalog, err := s.repos.ReadCatalog()
	if err != nil {
		log.Info("No catalog found — running initial repo refresh")
		return nil, true
	}
	if len(catalog) == 0 {
		log.Info("Catalog is empty — running initial repo refresh")
		return nil, true
	}
	if refreshRequired, _ := s.st.ReadValue(state.CatalogPublishedAtRefreshKey); refreshRequired == "1" {
		log.Info("Catalog metadata needs refresh")
		return catalog, true
	}
	if s.repos.CatalogAge() >= catalogMaxAge {
		log.Info("Catalog is stale or has no valid refresh timestamp — running repo refresh")
		return catalog, true
	}
	return catalog, false
}

// Check the age regularly so a failed startup refresh retries, and a catalog
// already nearly a day old at startup does not wait another full day.
func (s *Server) periodicRefresh() {
	ticker := time.NewTicker(5 * time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-s.done:
			return
		case now := <-ticker.C:
			s.pruneKOReaderUpdates(now)
			if s.repos.CatalogAge() >= catalogMaxAge {
				s.startCatalogRefresh()
			}
		}
	}
}

// Startup, manual and periodic requests share one refresh and its result.
func (s *Server) startCatalogRefresh() *catalogRefresh {
	s.mu.Lock()
	defer s.mu.Unlock()
	if job := s.catalogRefresh; job != nil {
		select {
		case <-job.done:
		default:
			return job
		}
	}
	job := &catalogRefresh{done: make(chan struct{})}
	s.catalogRefresh = job
	s.runBackground(func() {
		defer close(job.done)
		job.err = s.repos.Refresh()
		// Refresh has already logged each repository it could not fetch.
		if failure := (*repo.RefreshError)(nil); errors.As(job.err, &failure) && failure.Partial {
			log.Warnf("Catalog refreshed without %d unavailable repositories", len(failure.Failed))
		} else if job.err != nil {
			log.Warnf("Catalog refresh failed: %v", job.err)
		}
		// Partial refreshes still supply useful catalog entries for scanning.
		s.autoScanKOReaderPlugins()
	})
	return job
}

func (s *Server) autoScanKOReaderPlugins() {
	result, err := s.pkgs.ScanKOReaderPlugins(nil)
	if err != nil {
		log.Infof("KOReader plugin auto-scan not completed: %v", err)
		return
	}
	log.Infof("KOReader plugin scan: scanned=%d matched=%d added=%d updated=%d", result.Scanned, result.Matched, result.Added, result.Updated)
}

const accessErrorBodyLimit = 1024

// responseRecorder captures the status code and a bounded error body written
// by a handler.
type responseRecorder struct {
	http.ResponseWriter
	status        int
	wroteHeader   bool
	errorBody     strings.Builder
	bodyTruncated bool
}

func (rec *responseRecorder) WriteHeader(code int) {
	if rec.wroteHeader {
		return
	}
	rec.wroteHeader = true
	rec.status = code
	rec.ResponseWriter.WriteHeader(code)
}

func (rec *responseRecorder) Write(data []byte) (int, error) {
	if !rec.wroteHeader {
		rec.WriteHeader(http.StatusOK)
	}
	if rec.status >= http.StatusBadRequest {
		remaining := accessErrorBodyLimit - rec.errorBody.Len()
		if remaining <= 0 {
			rec.bodyTruncated = true
		} else {
			capture := data
			if len(capture) > remaining {
				rec.bodyTruncated = true
				capture = capture[:remaining]
			}
			_, _ = rec.errorBody.Write(capture)
		}
	}
	return rec.ResponseWriter.Write(data)
}

func (rec *responseRecorder) errorDetail() string {
	detail := strings.Join(strings.Fields(rec.errorBody.String()), " ")
	if rec.bodyTruncated {
		detail += "..."
	}
	return detail
}

// wrap adds CORS headers, enforces local-only access, and logs every request.
func (s *Server) wrap(h http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		s.activeRequests.Add(1)
		s.touch()
		defer func() {
			remaining := s.activeRequests.Add(-1)
			s.touch()
			if remaining == 0 && s.closeAfterJobs.Load() {
				_ = s.closeIfWorkFinished()
			}
		}()
		w.Header().Set("Access-Control-Allow-Origin", "*")
		w.Header().Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
		w.Header().Set("Access-Control-Allow-Headers", "Content-Type")
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		rec := &responseRecorder{ResponseWriter: w, status: http.StatusOK}
		if !s.unixSocket {
			host, _, _ := net.SplitHostPort(r.RemoteAddr)
			if host != "127.0.0.1" && host != "::1" {
				http.Error(rec, "forbidden", http.StatusForbidden)
				logAccess(r, rec)
				return
			}
		}
		h(rec, r)
		logAccess(r, rec)
	}
}

func logAccess(r *http.Request, rec *responseRecorder) {
	if !shouldLogAccess(r, rec.status) {
		return
	}
	if rec.status >= http.StatusBadRequest {
		message := fmt.Sprintf("%s %s %d %s", r.Method, r.URL.RequestURI(), rec.status, http.StatusText(rec.status))
		if detail := rec.errorDetail(); detail != "" {
			message += fmt.Sprintf(" error=%q", detail)
		}
		log.Warn(message)
		return
	}
	log.Infof("%s %s %d", r.Method, r.URL.RequestURI(), rec.status)
}

func shouldLogAccess(r *http.Request, status int) bool {
	if status >= http.StatusBadRequest {
		return true
	}
	if r.URL.Path == "/log/client" {
		return false
	}
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		return true
	}
	if strings.HasPrefix(r.URL.Path, "/package-operations/") {
		return false
	}
	switch r.URL.Path {
	case "/health", "/log", "/packages", "/repos":
		return false
	default:
		return true
	}
}

func writeJSON(w http.ResponseWriter, code int, v interface{}) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	log.Infof("Health probe served")
	writeJSON(w, http.StatusOK, map[string]interface{}{
		"ok":        true,
		"version":   Version,
		"home":      s.st.Home,
		"cache_dir": s.st.CacheDir,
	})
}

func (s *Server) handleRepos(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		repos, err := s.repos.List()
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
			return
		}
		type repoJSON struct {
			Name     string `json:"name"`
			URL      string `json:"url"`
			Priority int    `json:"priority"`
			Trust    string `json:"trust"`
			Default  bool   `json:"default"`
			IconURL  string `json:"icon_url,omitempty"`
		}
		repoIcons := make(map[string]string)
		if catalog, err := s.repos.ReadCatalog(); err == nil {
			for _, entry := range catalog {
				if entry.RepoIconURL != "" && repoIcons[entry.Repo] == "" {
					repoIcons[entry.Repo] = entry.RepoIconURL
				}
			}
		}
		result := make([]repoJSON, len(repos))
		for i, e := range repos {
			result[i] = repoJSON{Name: e.Name, URL: e.URL, Priority: e.Priority, Trust: e.Trust, Default: e.Default, IconURL: repoIcons[e.Name]}
		}
		writeJSON(w, http.StatusOK, result)
	case http.MethodPost:
		var body struct {
			Name string `json:"name"`
			URL  string `json:"url"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Name == "" || body.URL == "" {
			http.Error(w, "name and url required", http.StatusBadRequest)
			return
		}
		base, err := repo.ParsePublicRepoURL(body.URL)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		body.URL = base.String()

		// Priority and trust are backend-determined — callers cannot set them.
		priority := repo.UserAddedPriority

		trust := "trusted"
		if repo.IsKindleForgeRepo(body.Name, body.URL) {
			log.Infof("Repo %s: KindleForge registry — trust=%s", body.Name, trust)
		} else if repo.IsReaderBackdropRepo(body.Name, body.URL) {
			log.Infof("Repo %s: ReaderBackdrop API — trust=%s", body.Name, trust)
		} else {
			// Auto-detect trust via manifest.json.sig signature.
			var sigErr error
			trust, sigErr = repo.VerifyRepoSignature(body.URL)
			if sigErr != nil {
				trust = "warn-unsigned"
				log.Infof("Repo %s: %v — trust=%s", body.Name, sigErr, trust)
			} else {
				log.Infof("Repo %s signature: trust=%s", body.Name, trust)
			}
		}

		// Warn on plain-HTTP repos (signatures are meaningless over HTTP).
		var warning string
		if safety := repo.CheckRepoURLSafety(body.URL); safety != "" {
			log.Warnf("Repo %s: %s", body.Name, safety)
			warning = safety
			if trust == "signed" {
				trust = "warn-unsigned"
			}
		}

		if err := s.repos.Add(body.Name, body.URL, priority, trust); err != nil {
			writeJSON(w, http.StatusConflict, map[string]string{"error": err.Error()})
			return
		}
		// Bring ZenPM WAF to foreground so the user sees the newly added repo.
		s.foreground()
		resp := map[string]interface{}{"ok": true}
		if warning != "" {
			resp["warning"] = warning
		}
		writeJSON(w, http.StatusCreated, resp)
	default:
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

func (s *Server) handleRepoByName(w http.ResponseWriter, r *http.Request) {
	name := strings.TrimPrefix(r.URL.Path, "/repos/")
	if name == "" {
		http.Error(w, "missing name", http.StatusBadRequest)
		return
	}

	// Check if this is a default repo before allowing mutation.
	repos, _ := s.repos.List()
	isDefault := false
	for _, repo := range repos {
		if repo.Name == name && repo.Default {
			isDefault = true
			break
		}
	}

	switch r.Method {
	case http.MethodPut:
		if isDefault {
			writeJSON(w, http.StatusForbidden, map[string]string{"error": "cannot modify default repo"})
			return
		}
		var body struct {
			URL      string `json:"url"`
			Priority int    `json:"priority"`
			Trust    string `json:"trust"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.URL == "" {
			http.Error(w, "url required", http.StatusBadRequest)
			return
		}
		base, err := repo.ParsePublicRepoURL(body.URL)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		body.URL = base.String()
		if body.Priority == 0 {
			body.Priority = 100
		}
		if body.Trust == "" {
			body.Trust = "warn-unsigned"
		}
		if err := s.repos.Remove(name); err != nil {
			writeJSON(w, http.StatusNotFound, map[string]string{"error": err.Error()})
			return
		}
		if err := s.repos.Add(name, body.URL, body.Priority, body.Trust); err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
	case http.MethodDelete:
		if isDefault {
			writeJSON(w, http.StatusForbidden, map[string]string{"error": "cannot remove default repo"})
			return
		}
		if err := s.repos.Remove(name); err != nil {
			writeJSON(w, http.StatusNotFound, map[string]string{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
	default:
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

// readerBackdropGroupSorts lists the orders ReaderBackdrop offers for its
// tags and its collections; "" is the API's default for each.
var readerBackdropGroupSorts = map[string][]string{
	"tags":        {"", "popular", "name"},
	"collections": {"", "likes", "follows", "newest"},
}

func (s *Server) handleRepoRefresh(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodGet {
		s.mu.Lock()
		job := s.catalogRefresh
		s.mu.Unlock()
		var err error
		refreshing := false
		if job != nil {
			select {
			case <-job.done:
				err = job.err
			default:
				refreshing = true
			}
		}
		result := refreshResult(err)
		result["refreshing"] = refreshing
		writeJSON(w, http.StatusOK, result)
		return
	}
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	if kind := r.URL.Query().Get("readerbackdrop"); kind == "tags" || kind == "collections" {
		var request struct {
			Page   int    `json:"page"`
			Search string `json:"search"`
			SortBy string `json:"sort_by"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 2048)).Decode(&request); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		if request.Page < 1 || request.Page > repo.ReaderBackdropMaxPage ||
			utf8.RuneCountInString(request.Search) > repo.ReaderBackdropMaxSearch ||
			!slices.Contains(readerBackdropGroupSorts[kind], request.SortBy) {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid ReaderBackdrop filters"})
			return
		}
		var items interface{}
		var totalPages int
		var err error
		if kind == "tags" {
			items, totalPages, err = s.repos.ReaderBackdropTags(request.Page, request.Search, request.SortBy)
		} else {
			items, totalPages, err = s.repos.ReaderBackdropCollections(request.Page, request.Search, request.SortBy)
		}
		if err != nil {
			writeSourceError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]interface{}{kind: items, "page": request.Page, "total_pages": totalPages})
		return
	}
	if r.URL.Query().Get("readerbackdrop") == "1" {
		var request struct {
			Page       int    `json:"page"`
			Search     string `json:"search"`
			Tag        string `json:"tag"`
			SortBy     string `json:"sort_by"`
			Collection string `json:"collection"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 2048)).Decode(&request); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}
		if request.Page < 1 || request.Page > repo.ReaderBackdropMaxPage ||
			utf8.RuneCountInString(request.Search) > repo.ReaderBackdropMaxSearch || len(request.Tag) > 100 ||
			len(request.Collection) > 100 || strings.ContainsAny(request.Collection, "/\\") || request.Collection == "." || request.Collection == ".." ||
			(request.SortBy != "" && request.SortBy != "downloads" && request.SortBy != "createdAt" && request.SortBy != "oldest") {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid ReaderBackdrop filters"})
			return
		}
		totalPages, total, ids, err := s.repos.LoadReaderBackdropPage(request.Page, request.Search, request.Tag, request.SortBy, request.Collection)
		if err != nil {
			writeSourceError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]interface{}{
			"ok": true, "page": request.Page, "total": total, "total_pages": totalPages, "package_ids": ids,
		})
		return
	}
	job := s.startCatalogRefresh()
	if r.URL.Query().Get("async") == "1" {
		writeJSON(w, http.StatusAccepted, map[string]bool{"ok": true})
		return
	}
	select {
	case <-r.Context().Done():
		return
	case <-job.done:
	}
	result := refreshResult(job.err)
	result["log"], _ = tailLog(s.st.LogFile, 200)
	status := http.StatusOK
	if result["ok"] == false {
		status = http.StatusInternalServerError
	}
	writeJSON(w, status, result)
}

// writeSourceError passes a source's rate limit on to the client as a 429 with
// the wait, so it can tell "try again later" from a broken source.
func writeSourceError(w http.ResponseWriter, err error) {
	writeFetchError(w, err, "")
}

// refreshResult names the repositories a refresh could not fetch. When others
// did update, it is a success marked partial: clients must still reload the catalog.
func refreshResult(err error) map[string]interface{} {
	result := map[string]interface{}{"ok": true}
	var failure *repo.RefreshError
	if errors.As(err, &failure) {
		failed := make([]map[string]interface{}, 0, len(failure.Failed))
		for _, source := range failure.Failed {
			explained := describeFetchError(source.Err, "")
			item := map[string]interface{}{"name": source.Name, "error": source.Err.Error()}
			// A cause ZenPM does not know stays out of the reader's way.
			if explained.Explained {
				item["message"] = explained.Message
			}
			if explained.Status != 0 {
				item["status"] = explained.Status
			}
			failed = append(failed, item)
		}
		result["failed"] = failed
		if failure.Partial {
			result["partial"], result["warning"] = true, err.Error()
			return result
		}
	}
	if err != nil {
		result["ok"], result["error"] = false, err.Error()
	}
	return result
}

func (s *Server) handleKOReaderPluginScan(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var request struct {
		PluginDirs []string `json:"plugin_dirs"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&request); err != nil && err != io.EOF {
		writeJSON(w, http.StatusBadRequest, map[string]interface{}{"ok": false, "error": err.Error()})
		return
	}
	result, err := s.pkgs.ScanKOReaderPlugins(request.PluginDirs)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]interface{}{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]interface{}{
		"ok": true, "scanned": result.Scanned, "matched": result.Matched,
		"added": result.Added, "updated": result.Updated,
	})
}

func (s *Server) handlePackageList(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET required", http.StatusMethodNotAllowed)
		return
	}
	plat := r.URL.Query().Get("platform")
	allowPrerelease := r.URL.Query().Get("beta") == "1" || r.URL.Query().Get("beta") == "true"
	allowAlpha := r.URL.Query().Get("alpha") == "1" || r.URL.Query().Get("alpha") == "true"
	catalog, err := s.repos.ReadCatalog()
	if err != nil {
		// Catalog doesn't exist yet — return empty list so WAF can show "no packages" instead of error.
		log.Warnf("GET /packages: catalog missing at %s (run repo refresh)", s.st.CacheDir)
		writeJSON(w, http.StatusOK, []struct{}{})
		return
	}
	if len(catalog) == 0 {
		log.Warn("GET /packages: catalog is empty — try repo refresh")
	}

	installed, _ := s.st.ReadInstalled()
	installedSet := make(map[string]bool, len(installed))
	installedVersion := make(map[string]string, len(installed))
	installedAt := make(map[string]string, len(installed))
	installedAsset := make(map[string]string, len(installed))
	updateIgnored := make(map[string]bool, len(installed))
	updateIgnoredVersion := make(map[string]string, len(installed))
	for _, e := range installed {
		installedSet[e.ID] = true
		installedVersion[e.ID] = e.Version
		installedAt[e.ID] = e.InstalledAt
		installedAsset[e.ID] = e.Asset
		updateIgnored[e.ID] = e.UpdateIgnored
		updateIgnoredVersion[e.ID] = e.UpdateIgnoredVersion
	}

	patchFiles, _ := s.st.ReadInstalledPatchFiles()
	installedAssets := make(map[string][]string)
	installedAssetDates := make(map[string]map[string]string)
	installedAssetVersions := make(map[string]map[string]string)
	installedIconPackIDs := make(map[string]map[string]string)
	for _, f := range patchFiles {
		installedAssets[f.PackageID] = append(installedAssets[f.PackageID], f.Asset)
		if installedAssetDates[f.PackageID] == nil {
			installedAssetDates[f.PackageID] = make(map[string]string)
			installedAssetVersions[f.PackageID] = make(map[string]string)
			installedIconPackIDs[f.PackageID] = make(map[string]string)
		}
		installedAssetDates[f.PackageID][f.Asset] = f.InstalledAt
		installedAssetVersions[f.PackageID][f.Asset] = f.Version
		if f.InstallPath != "" {
			installedIconPackIDs[f.PackageID][f.Asset] = filepath.Base(f.InstallPath)
		}
	}

	filtered := repo.FilterByPlatform(catalog, plat)
	platformList := platformValues(plat)
	repoEntries, _ := s.repos.List()
	repoTrust := make(map[string]string, len(repoEntries))
	repoDefault := make(map[string]bool, len(repoEntries))
	for _, r := range repoEntries {
		repoTrust[r.Name] = r.Trust
		repoDefault[r.Name] = r.Default
	}
	seen := make(map[string]bool, len(filtered))
	result := make([]pkgJSON, 0, len(filtered)+len(installed))
	for _, e := range filtered {
		seen[e.ID] = true
		iconURL := e.IconURL
		if repo.IsReaderBackdropRepo(e.Repo, "") && strings.TrimSpace(iconURL) != "" {
			iconURL = "/packages/" + e.ID + "/preview"
		}
		item := pkgJSON{
			ID: e.ID, Name: e.Name, Version: e.Version,
			Description: e.Description, Author: e.Author,
			Tags:      e.Tags,
			Category:  e.Category,
			Platforms: e.Platforms, Repo: e.Repo, RepoTrust: repoTrust[e.Repo], RepoDefault: repoDefault[e.Repo], Installed: installedSet[e.ID] || len(installedAssets[e.ID]) > 0,
			IncompatiblePlatforms: e.IncompatiblePlatforms,
			Conflicts:             e.Conflicts,
			IconURL:               iconURL,
			RepoIconURL:           e.RepoIconURL,
			ImageURL:              firstString(e.Images),
			Images:                e.Images,
			Featured:              e.Featured,
			FeaturedImage:         e.FeaturedImage,
			FeaturedOrder:         e.FeaturedOrder,
			Source:                e.Source,
			SourceAsset:           e.SourceAsset,
			SourceType:            e.SourceType,
			SourceURL:             e.SourceURL,
			ReadmeURL:             e.ReadmeURL,
			VersionsURL:           e.VersionsURL,
			ReleaseNotesURL:       e.ReleaseNotesURL,
			PrereleaseNotesURL:    e.PrereleaseNotesURL,
			PrereleaseVersion:     e.PrereleaseVersion,
			AlphaVersion:          e.AlphaVersion,
			PublishedAt:           e.PublishedAt,
			Stars:                 e.Stars,
			PluginModule:          e.PluginModule,
			PluginModuleAliases:   e.PluginModuleAliases,
			SourceAssetAliases:    e.SourceAssetAliases,
			Assets:                rawJSON(e.Assets),
			Constraints:           rawJSON(e.Constraints),
		}
		if files := installedAssets[e.ID]; len(files) > 0 {
			item.InstalledAssets = files
			item.InstalledAssetDates = installedAssetDates[e.ID]
			item.InstalledAssetVers = installedAssetVersions[e.ID]
			item.InstalledAssetUpdates = make(map[string]bool)
			if pkg.IsIconPackPackage(e) {
				item.InstalledIconPackIDs = installedIconPackIDs[e.ID]
			}
		}
		if item.Installed {
			item.InstalledVer = installedVersion[e.ID]
			item.InstalledAt = installedAt[e.ID]
			item.InstalledAsset = installedAsset[e.ID]
			for asset, version := range item.InstalledAssetVers {
				assetItem := item
				assetItem.InstalledVer = version
				applyUpdateInfo(&assetItem, allowPrerelease, allowAlpha)
				item.InstalledAssetUpdates[asset] = assetItem.UpdateAvail
				if pkg.IsIconPackPackage(e) && (item.InstalledVer == "" || releases.VersionGreater(item.InstalledVer, version)) {
					item.InstalledVer = version
				}
			}
			applyUpdateInfo(&item, allowPrerelease, allowAlpha)
			item.UpdateIgnored = updateIgnored[e.ID]
			if item.UpdateAvail && updateIgnoredVersion[e.ID] == item.LatestVersion {
				item.UpdateIgnored = true
			}
		}
		result = append(result, item)
	}

	// Include installed packages not in any catalog.
	for _, e := range installed {
		if !seen[e.ID] {
			name := e.Name
			if name == "" {
				name = e.ID
			}
			item := pkgJSON{
				ID: e.ID, Name: name, Version: e.Version,
				Repo: e.Repo, Installed: true,
				InstalledVer:   e.Version,
				InstalledAt:    e.InstalledAt,
				InstalledAsset: e.Asset,
				UpdateIgnored:  e.UpdateIgnored,
				Platforms:      platformList,
			}
			result = append(result, item)
		}
	}
	if patches, err := s.pkgs.UnmanagedKOReaderPatches(); err == nil {
		for _, patch := range patches {
			result = append(result, pkgJSON{
				ID:              "local-patch:" + patch.Asset,
				Name:            patch.Asset,
				Category:        "patches",
				Platforms:       []string{"koreader"},
				Installed:       true,
				InstalledAssets: []string{patch.Asset},
				UnmanagedPatch:  true,
			})
		}
	}

	writeJSON(w, http.StatusOK, result)
}

func platformValues(platform string) []string {
	var out []string
	for _, value := range strings.Split(platform, ",") {
		value = strings.TrimSpace(value)
		if value != "" {
			out = append(out, value)
		}
	}
	return out
}

func applyUpdateInfo(item *pkgJSON, allowPrerelease, allowAlpha bool) {
	if item == nil {
		return
	}
	alphaChannel := allowAlpha && item.ID == "zen-ui"
	latest := item.Version
	if alphaChannel {
		latest = item.AlphaVersion
	} else if allowPrerelease && releases.VersionGreater(item.PrereleaseVersion, latest) {
		latest = item.PrereleaseVersion
	}
	if latest == "" || !hasKnownVersion(item.InstalledVer) {
		return
	}
	item.LatestVersion = latest
	if sameReleaseWithCommitSuffix(latest, item.InstalledVer) {
		return
	}
	installedAlpha := strings.Contains(strings.ToLower(releases.NormalizeVersion(item.InstalledVer)), "-alpha")
	item.UpdateAvail = releases.VersionGreater(latest, item.InstalledVer) || alphaChannel && !installedAlpha
	if item.UpdateAvail {
		item.LatestRelease = latest
	}
}

func sameReleaseWithCommitSuffix(latest, installed string) bool {
	latest = releases.NormalizeVersion(latest)
	installed = releases.NormalizeVersion(installed)
	prefix := installed + "-"
	if !strings.HasPrefix(latest, prefix) {
		return false
	}
	suffix := strings.TrimPrefix(latest, prefix)
	if len(suffix) != 40 {
		return false
	}
	for _, digit := range suffix {
		if !(digit >= '0' && digit <= '9') && !(digit >= 'a' && digit <= 'f') {
			return false
		}
	}
	return true
}

func hasKnownVersion(version string) bool {
	version = releases.NormalizeVersion(version)
	return version != "" && version != "0.0.0"
}

func firstString(values []string) string {
	if len(values) == 0 {
		return ""
	}
	return values[0]
}

func rawJSON(value string) json.RawMessage {
	value = strings.TrimSpace(value)
	if value == "" || !json.Valid([]byte(value)) {
		return nil
	}
	return json.RawMessage(value)
}

func (s *Server) handlePackageAction(w http.ResponseWriter, r *http.Request) {
	// Expects: /packages/{id}/{install,reinstall,uninstall,assets,preview,readme,release-notes,releases}
	path := strings.TrimPrefix(r.URL.Path, "/packages/")
	parts := strings.SplitN(path, "/", 2)
	if len(parts) < 2 || parts[0] == "" {
		http.Error(w, "invalid path", http.StatusBadRequest)
		return
	}
	id, action := parts[0], parts[1]
	if action == "preview" {
		s.handlePackagePreview(w, r, id)
		return
	}
	if action == "assets" {
		s.handlePackageAssets(w, r, id)
		return
	}
	if action == "readme" {
		s.handlePackageReadme(w, r, id)
		return
	}
	if action == "release-notes" {
		s.handlePackageReleaseNotes(w, r, id)
		return
	}
	if action == "releases" {
		s.handlePackageReleases(w, r, id)
		return
	}
	if action == "update-ignored" {
		s.handlePackageUpdateIgnored(w, r, id)
		return
	}
	if action != "install" && action != "reinstall" && action != "uninstall" {
		http.Error(w, "unknown action: "+action, http.StatusBadRequest)
		return
	}
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}

	asset := r.URL.Query().Get("asset")
	releaseTag := r.URL.Query().Get("release")
	directGitHub := r.URL.Query().Get("github") == "1" || r.URL.Query().Get("github") == "true"

	if action == "install" || action == "reinstall" {
		if err := s.pkgs.CheckInstall(id); err != nil {
			log.Errorf("Package %s %s failed: %v", id, action, err)
			writeJSON(w, http.StatusConflict, map[string]interface{}{"ok": false, "error": err.Error()})
			return
		}
	}

	operationID, ctx := s.startPackageOperation(id, action)

	// Fire async; current clients poll the operation endpoint while older clients
	// can continue observing the package list and log.
	log.Infof("Package %s: starting %s", id, action)
	s.runBackground(func() {
		err := s.performPackageAction(ctx, id, action, asset, releaseTag, directGitHub)
		if s.finishPackageOperation(operationID, err) == "cancelled" {
			log.Infof("Package %s: %s cancelled", id, action)
		} else if err != nil {
			log.Errorf("Package %s %s failed: %v", id, action, err)
		} else {
			log.Infof("Package %s: %s complete", id, action)
		}
	})

	writeJSON(w, http.StatusAccepted, map[string]interface{}{
		"ok": true, "started": true, "operation_id": operationID,
	})
}

func (s *Server) performPackageAction(ctx context.Context, id, action, asset, releaseTag string, directGitHub bool) error {
	if action == "install" {
		if directGitHub {
			return s.pkgs.InstallGitHubReleaseContext(ctx, id, releaseTag, asset)
		}
		if releaseTag != "" {
			return s.pkgs.InstallReleaseContext(ctx, id, releaseTag, asset)
		}
		return s.pkgs.InstallAssetContext(ctx, id, asset)
	}
	if action == "reinstall" {
		if directGitHub {
			return s.pkgs.ReinstallGitHubReleaseContext(ctx, id, asset, releaseTag)
		}
		return s.pkgs.ReinstallContext(ctx, id, asset, releaseTag)
	}
	return s.pkgs.UninstallContext(ctx, id, asset)
}

// startPackageOperation records a running operation and returns its id and
// the context it runs under, which a cancel request ends.
func (s *Server) startPackageOperation(packageID, action string) (string, context.Context) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.packageOps == nil {
		s.packageOps = make(map[string]packageOperation)
	}
	// Retain a small terminal history for clients retrying a lost response.
	if len(s.packageOps) >= 64 {
		for id, operation := range s.packageOps {
			if operation.Status != "running" {
				delete(s.packageOps, id)
				if len(s.packageOps) < 64 {
					break
				}
			}
		}
	}
	s.nextPackageOp++
	id := strconv.FormatUint(s.nextPackageOp, 10)
	ctx, cancel := context.WithCancel(context.Background())
	s.packageOps[id] = packageOperation{
		ID: id, PackageID: packageID, Action: action, Status: "running", cancel: cancel,
	}
	ctx = pkg.WithCriticalHook(ctx, func(entering bool) {
		s.setPackageOperationApplying(id, entering)
	})
	ctx = pkg.WithProgressHook(ctx, func(progress pkg.Progress) {
		s.setPackageOperationProgress(id, progress)
	})
	return id, ctx
}

// setPackageOperationProgress records how far a running operation has got.
func (s *Server) setPackageOperationProgress(id string, progress pkg.Progress) {
	s.mu.Lock()
	defer s.mu.Unlock()
	operation, ok := s.packageOps[id]
	if !ok || operation.Status != "running" {
		return
	}
	operation.Stage = progress.Stage
	operation.CurrentPackage = ""
	if progress.Package != operation.PackageID {
		operation.CurrentPackage = progress.Package
	}
	operation.BytesDone = max(progress.Downloaded, 0)
	operation.BytesTotal = max(progress.Total, 0)
	s.packageOps[id] = operation
}

// setPackageOperationApplying tracks the operation's critical sections. A
// cancel that arrived during one takes effect as it ends.
func (s *Server) setPackageOperationApplying(id string, applying bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	operation, ok := s.packageOps[id]
	if !ok {
		return
	}
	operation.Applying = applying
	if !applying && operation.CancelRequested && operation.cancel != nil {
		operation.cancel()
	}
	s.packageOps[id] = operation
}

// finishPackageOperation records how the operation ended and returns its
// final status. An operation that a cancel stopped is cancelled; one that
// finished before the cancel could stop it keeps its own result.
func (s *Server) finishPackageOperation(id string, err error) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	operation, ok := s.packageOps[id]
	if !ok {
		return ""
	}
	operation.Applying = false
	operation.Status = "succeeded"
	if err != nil && operation.CancelRequested && errors.Is(err, context.Canceled) {
		operation.Status = "cancelled"
		operation.CancelRequested = false
	} else if err != nil {
		operation.Status = "failed"
		operation.Error = err.Error()
	}
	if operation.cancel != nil {
		operation.cancel()
		operation.cancel = nil
	}
	s.packageOps[id] = operation
	return operation.Status
}

// cancelPackageOperation asks a running operation to stop. It stops at once
// while downloading, or as soon as a step that changes files has finished.
func (s *Server) cancelPackageOperation(id string) (packageOperation, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	operation, ok := s.packageOps[id]
	if !ok {
		return packageOperation{}, false
	}
	if operation.Status == "running" && !operation.CancelRequested {
		operation.CancelRequested = true
		if !operation.Applying && operation.cancel != nil {
			operation.cancel()
		}
		s.packageOps[id] = operation
		log.Infof("Package %s: cancel of %s requested", operation.PackageID, operation.Action)
	}
	return operation, true
}

func (s *Server) handlePackageOperation(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	id := strings.TrimPrefix(r.URL.Path, "/package-operations/")
	if cancelID, ok := strings.CutSuffix(id, "/cancel"); ok {
		if r.Method != http.MethodPost {
			http.Error(w, "POST required", http.StatusMethodNotAllowed)
			return
		}
		if cancelID == "" || strings.Contains(cancelID, "/") {
			http.Error(w, "invalid operation id", http.StatusBadRequest)
			return
		}
		operation, ok := s.cancelPackageOperation(cancelID)
		if !ok {
			http.Error(w, "package operation not found", http.StatusNotFound)
			return
		}
		writeJSON(w, http.StatusOK, operation)
		return
	}
	if r.Method != http.MethodGet {
		http.Error(w, "GET required", http.StatusMethodNotAllowed)
		return
	}
	if id == "" || strings.Contains(id, "/") {
		http.Error(w, "invalid operation id", http.StatusBadRequest)
		return
	}
	s.mu.Lock()
	operation, ok := s.packageOps[id]
	s.mu.Unlock()
	if !ok {
		http.Error(w, "package operation not found", http.StatusNotFound)
		return
	}
	writeJSON(w, http.StatusOK, operation)
}

func (s *Server) handlePackagePreview(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "GET required", http.StatusMethodNotAllowed)
		return
	}
	catalog, err := s.repos.ReadCatalog()
	if err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	for _, entry := range catalog {
		if entry.ID != id || !repo.IsReaderBackdropRepo(entry.Repo, "") || strings.TrimSpace(entry.IconURL) == "" {
			continue
		}
		if s.readmeImages == nil {
			http.Error(w, "image cache unavailable", http.StatusServiceUnavailable)
			return
		}
		s.mu.Lock()
		if s.previewJobs == nil {
			s.previewJobs = make(map[string]*previewJob)
		}
		job := s.previewJobs[entry.IconURL]
		if job == nil {
			job = &previewJob{done: make(chan struct{})}
			s.previewJobs[entry.IconURL] = job
			s.runBackground(func() {
				defer close(job.done)
				// A thumbnail already on disk reaches no site, so no rate limit
				// holds it back.
				if file, transparent, ok := s.readmeImages.CachedURL(entry.IconURL); ok {
					job.file, job.transparent = file, transparent
					return
				}
				// Thumbnails wait out the site's rate limit like its API does.
				job.err = s.repos.GuardReaderBackdrop(func() (err error) {
					job.file, job.transparent, err = s.readmeImages.PrepareURL(entry.IconURL)
					return err
				})
			})
		}
		s.mu.Unlock()
		if r.URL.Query().Get("async") == "1" {
			select {
			case <-job.done:
			default:
				w.WriteHeader(http.StatusAccepted)
				return
			}
		} else {
			<-job.done
		}
		s.mu.Lock()
		if s.previewJobs[entry.IconURL] == job {
			delete(s.previewJobs, entry.IconURL)
		}
		s.mu.Unlock()
		if job.err != nil {
			writeFetchError(w, job.err, entry.IconURL)
			return
		}
		if job.transparent {
			w.Header().Set("X-ZenPM-Transparent", "true")
		}
		w.Header().Set("Cache-Control", "public, max-age=86400")
		http.ServeFile(w, r, job.file)
		return
	}
	http.Error(w, "package preview not found", http.StatusNotFound)
}

func (s *Server) handlePackageUpdateIgnored(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		UpdateIgnored        *bool   `json:"update_ignored"`
		UpdateIgnoredVersion *string `json:"update_ignored_version"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, "update_ignored required", http.StatusBadRequest)
		return
	}
	if body.UpdateIgnoredVersion != nil {
		version := strings.TrimSpace(*body.UpdateIgnoredVersion)
		if version == "" || body.UpdateIgnored == nil || *body.UpdateIgnored {
			http.Error(w, "valid update_ignored_version required", http.StatusBadRequest)
			return
		}
		if err := s.st.SetInstalledUpdateIgnoredVersion(id, version); err != nil {
			http.Error(w, err.Error(), http.StatusNotFound)
			return
		}
		writeJSON(w, http.StatusOK, map[string]interface{}{
			"ok": true, "update_ignored": true, "update_ignored_version": version,
		})
		return
	}
	if body.UpdateIgnored == nil {
		http.Error(w, "update_ignored required", http.StatusBadRequest)
		return
	}
	if err := s.st.SetInstalledUpdateIgnored(id, *body.UpdateIgnored); err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	writeJSON(w, http.StatusOK, map[string]interface{}{"ok": true, "update_ignored": *body.UpdateIgnored})
}

// handlePackageUpdate starts an update of every installed package. Like the
// per-package action endpoint, it returns immediately while the backend works.
func (s *Server) handlePackageUpdate(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}

	log.Info("Updating all installed packages")
	s.runBackground(func() {
		if err := s.pkgs.Update(""); err != nil {
			log.Errorf("Update all packages failed: %v", err)
			return
		}
		log.Info("Update all packages complete")
	})
	writeJSON(w, http.StatusAccepted, map[string]interface{}{"ok": true, "started": true})
}

func (s *Server) packageReleaseMetadata(id string) (string, string, string, string, []string, error) {
	catalog, err := s.repos.ReadCatalog()
	if err != nil {
		return "", "", "", "", nil, err
	}
	for _, entry := range catalog {
		if entry.ID == id {
			return strings.TrimSpace(entry.VersionsURL), strings.TrimSpace(entry.Source), strings.ToLower(strings.TrimSpace(entry.SourceType)), strings.TrimSpace(entry.SourceAsset), entry.SourceAssetAliases, nil
		}
	}
	return "", "", "", "", nil, fmt.Errorf("package %q not found", id)
}

func (s *Server) packageReadmeMetadata(id string) (string, string, error) {
	catalog, err := s.repos.ReadCatalog()
	if err != nil {
		return "", "", err
	}
	for _, entry := range catalog {
		if entry.ID == id {
			if entry.ReadmeURL != "" {
				return entry.ReadmeURL, repositoryImageBaseURL(entry.Source), nil
			}
			return "", "", fmt.Errorf("package %q has no README URL", id)
		}
	}
	return "", "", fmt.Errorf("package %q not found", id)
}

func repositoryImageBaseURL(source string) string {
	if repository, ok := releases.GitHubRepository(source); ok {
		return "https://github.com/" + repository + "/raw/HEAD/"
	}
	source = strings.TrimSpace(source)
	if source == "" {
		return ""
	}
	return strings.TrimRight(source, "/") + "/"
}

func (s *Server) handlePackageReadme(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET required", http.StatusMethodNotAllowed)
		return
	}
	readmeURL, imageBaseURL, err := s.packageReadmeMetadata(id)
	if err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	document, err := releases.FetchReadmeDocument(readmeURL)
	if err != nil {
		log.Warnf("Could not load README for %s: %v", id, err)
		writeFetchError(w, err, readmeURL)
		return
	}
	response := map[string]interface{}{
		"readme":                document.Readme,
		"readme_base_url":       document.BaseURL,
		"readme_image_base_url": imageBaseURL,
	}
	var refs map[string]string
	if s.readmeImages != nil {
		refs = s.readmeImages.References(document.Readme, imageBaseURL)
		response["readme_image_refs"] = refs
	}
	writeJSON(w, http.StatusOK, response)
	if len(refs) > 0 {
		s.runBackground(func() {
			if err := s.readmeImages.Prepare(refs); err != nil {
				log.Warnf("Could not prepare README images for %s: %v", id, err)
			}
		})
	}
}

func (s *Server) packageReleaseNotesMetadata(id string, prerelease bool) ([]string, string, string, error) {
	catalog, err := s.repos.ReadCatalog()
	if err != nil {
		return nil, "", "", err
	}
	for _, entry := range catalog {
		if entry.ID != id {
			continue
		}
		var notesURLs []string
		if entry.ReleaseNotesURL != "" {
			notesURLs = append(notesURLs, entry.ReleaseNotesURL)
		}
		version := entry.Version
		if prerelease && entry.PrereleaseNotesURL != "" && entry.PrereleaseNotesURL != entry.ReleaseNotesURL {
			if len(notesURLs) == 0 || releases.VersionGreater(entry.PrereleaseVersion, entry.Version) {
				notesURLs = append([]string{entry.PrereleaseNotesURL}, notesURLs...)
				version = entry.PrereleaseVersion
			} else {
				notesURLs = append(notesURLs, entry.PrereleaseNotesURL)
			}
		}
		if len(notesURLs) == 0 {
			return nil, "", "", fmt.Errorf("package %q has no release notes URL", id)
		}
		return notesURLs, repositoryImageBaseURL(entry.Source), version, nil
	}
	return nil, "", "", fmt.Errorf("package %q not found", id)
}

func (s *Server) handlePackageReleaseNotes(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET required", http.StatusMethodNotAllowed)
		return
	}
	prerelease := r.URL.Query().Get("prerelease") == "1" || r.URL.Query().Get("prerelease") == "true"
	notesURLs, imageBaseURL, version, err := s.packageReleaseNotesMetadata(id, prerelease)
	if err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	var bodies []string
	var baseURL string
	for _, notesURL := range notesURLs {
		document, err := releases.FetchReadmeDocument(notesURL)
		if err != nil {
			log.Warnf("Could not load release notes for %s: %v", id, err)
			writeFetchError(w, err, notesURL)
			return
		}
		if baseURL == "" {
			baseURL = document.BaseURL
		}
		bodies = append(bodies, document.Readme)
	}
	writeJSON(w, http.StatusOK, map[string]string{
		"release_notes":                strings.Join(bodies, "\n\n"),
		"release_notes_base_url":       baseURL,
		"release_notes_image_base_url": imageBaseURL,
		"version":                      version,
	})
}

func (s *Server) handlePackageReleases(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET required", http.StatusMethodNotAllowed)
		return
	}
	versionsURL, source, sourceType, sourceAsset, sourceAssetAliases, err := s.packageReleaseMetadata(id)
	if err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	items := []releases.Release{}
	directGitHub := r.URL.Query().Get("github") == "1" || r.URL.Query().Get("github") == "true"
	if directGitHub {
		items, err = releases.FetchGitHubReleases(source, 100)
	} else if versionsURL != "" {
		items, err = releases.FetchVersions(versionsURL)
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadGateway)
		return
	}
	if sourceAsset != "" && len(sourceAssetAliases) > 0 {
		aliases := make(map[string]bool, len(sourceAssetAliases))
		for _, alias := range sourceAssetAliases {
			alias = strings.TrimSpace(alias)
			if alias != "" && alias != sourceAsset {
				aliases[alias] = true
			}
		}
		for index := range items {
			hasCanonical := false
			for _, asset := range items[index].Assets {
				if strings.TrimSpace(asset.Name) == sourceAsset {
					hasCanonical = true
					break
				}
			}
			if !hasCanonical {
				continue
			}
			visible := items[index].Assets[:0]
			for _, asset := range items[index].Assets {
				if !aliases[strings.TrimSpace(asset.Name)] {
					visible = append(visible, asset)
				}
			}
			items[index].Assets = visible
		}
	}
	if sourceType == "source" {
		installable := make([]releases.Release, 0, len(items))
		for _, item := range items {
			assets := make([]releases.ReleaseAsset, 0, len(item.Assets))
			for _, asset := range item.Assets {
				if strings.TrimSpace(asset.Name) != "" && strings.TrimSpace(asset.URL) != "" {
					assets = append(assets, asset)
				}
			}
			if len(assets) > 0 {
				item.Assets = assets
				installable = append(installable, item)
			}
		}
		items = installable
	}
	writeJSON(w, http.StatusOK, map[string]interface{}{"releases": items})
}

func (s *Server) handlePackageAssets(w http.ResponseWriter, r *http.Request, id string) {
	if r.Method != http.MethodGet {
		http.Error(w, "GET required", http.StatusMethodNotAllowed)
		return
	}
	res, err := s.pkgs.SelectAsset(id)
	if err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	writeJSON(w, http.StatusOK, map[string]interface{}{
		"auto":         res.Auto,
		"needs_choice": res.NeedsChoice,
		"candidates":   res.Candidates,
	})
}

func (s *Server) handleLog(w http.ResponseWriter, r *http.Request) {
	n := 200
	if t := r.URL.Query().Get("tail"); t != "" {
		if parsed, err := strconv.Atoi(t); err == nil && parsed > 0 {
			n = parsed
		}
	}
	content, err := tailLog(s.st.LogFile, n)
	if err != nil {
		log.Warnf("GET /log: log file not found at %s", s.st.LogFile)
		http.Error(w, "log not found", http.StatusNotFound)
		return
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	fmt.Fprint(w, content)
}

// handleClientLog receives frontend log messages and writes them to the server log file.
func (s *Server) handleClientLog(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		Message string `json:"message"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Message == "" {
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	if shouldLogClientMessage(body.Message) {
		log.Infof("[client] %s", body.Message)
	} else if os.Getenv("ZENPM_CLIENT_DEBUG") == "1" {
		log.Debugf("[client] %s", body.Message)
	}
	w.WriteHeader(http.StatusNoContent)
}

func shouldLogClientMessage(message string) bool {
	lower := strings.ToLower(message)
	if strings.Contains(message, "JS ERROR") {
		return true
	}
	for _, word := range []string{
		"error", "failed", "unreachable", "package action",
		"install started", "uninstall started", "reinstall started",
		"refreshsources", "update failed",
	} {
		if strings.Contains(lower, word) {
			return true
		}
	}
	return false
}

func tailLog(path string, n int) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return "", err
	}
	// Grow the window only when the requested lines do not fit. Status polling
	// must not read and allocate the entire accumulated log every few seconds.
	for window := int64(4096); ; window *= 2 {
		window = min(window, info.Size(), log.MaxBytes)
		start := info.Size() - window
		data := make([]byte, window)
		read, err := f.ReadAt(data, start)
		if err != nil && err != io.EOF {
			return "", err
		}
		lines := strings.Split(strings.TrimRight(string(data[:read]), "\n"), "\n")
		if len(lines) > n {
			return strings.Join(lines[len(lines)-n:], "\n"), nil
		}
		if start == 0 || window == log.MaxBytes {
			return strings.Join(lines, "\n"), nil
		}
	}
}

// handleDialog shows a native Kindle UI alert dialog via LIPC pillowAlert.
func (s *Server) handleDialog(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	var body struct {
		Title   string `json:"title"`
		Message string `json:"message"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Title == "" {
		http.Error(w, "title required", http.StatusBadRequest)
		return
	}

	log.Infof("Dialog requested: title=%q message=%q", body.Title, body.Message)

	payload, err := json.Marshal(map[string]interface{}{
		"clientParams": map[string]interface{}{
			"alertId": "appAlert1", "show": true,
			"customStrings": []map[string]string{
				{"matchStr": "alertTitle", "replaceStr": body.Title},
				{"matchStr": "alertText", "replaceStr": body.Message},
			},
		},
	})
	if err != nil {
		http.Error(w, "invalid dialog", http.StatusBadRequest)
		return
	}
	cmd := exec.Command("lipc-set-prop", "com.lab126.pillow", "pillowAlert", string(payload))
	out, err := cmd.CombinedOutput()
	if err != nil {
		log.Warnf("Native dialog failed: %v — output: %s", err, string(out))
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	if len(out) > 0 {
		log.Infof("Dialog command output: %s", string(out))
	}
	log.Infof("Dialog shown successfully")
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

// handleForeground brings the ZenPM WAF to the foreground via LIPC.
func (s *Server) handleForeground(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	s.foreground()
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

// foreground brings the ZenPM WAF to the foreground via LIPC.
func (s *Server) foreground() {
	if s.st == nil || !s.st.AllowsKindleWAF() {
		log.Info("Foreground skipped: Kindle WAF is unavailable on this device")
		return
	}
	cmd := exec.Command("lipc-set-prop", "com.lab126.appmgrd", "start", "app://com.zenlabs.zenpm")
	out, err := cmd.CombinedOutput()
	if err != nil {
		log.Warnf("Foreground failed: %v — output: %s", err, string(out))
		return
	}
	log.Info("Foreground requested")
}

// handleUpdate starts the standalone updater script. It replaces the payload
// outside the running daemon while keeping the WAF open for a manual restart.
func (s *Server) handleUpdate(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	if platform.Detect() != platform.Kindle || !s.st.AllowsKindleWAF() {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "self-update is only available on compatible Kindle devices"})
		return
	}
	log.Info("Starting self-update")
	args := []string{"/mnt/us/ZenPM/update.sh"}
	if r.URL.Query().Get("beta") == "1" || r.URL.Query().Get("beta") == "true" {
		args = append(args, "--beta")
	}
	cmd := exec.Command("sh", args...)
	cmd.Stdout = os.Stderr
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		log.Errorf("Failed to start update: %v", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusAccepted, map[string]bool{"ok": true})
}

// handleUninstall starts a detached helper that removes the running Kindle app.
func (s *Server) handleUninstall(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	if platform.Detect() != platform.Kindle {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "self-uninstall is only available on Kindle"})
		return
	}
	removeSettings := r.URL.Query().Get("remove_settings") == "1" || r.URL.Query().Get("remove_settings") == "true"
	if err := maintenance.Start("uninstall", removeSettings); err != nil {
		log.Errorf("Failed to start uninstall: %v", err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusAccepted, map[string]bool{"ok": true})
}
