package state

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/xZenLabs/zen-pm/internal/cabundle"
	deviceplatform "github.com/xZenLabs/zen-pm/internal/platform"
)

const (
	defaultKindleHome             = "/mnt/us/ZenPM"
	defaultKoboHome               = "/mnt/onboard/.adds/ZenPM"
	kindlePersistDir              = "/mnt/us/.ZenPM"
	koboPersistDir                = "/mnt/onboard/.adds/.ZenPM"
	DefaultZenLabsRepoName        = "ZenLabs"
	DefaultReaderBackdropRepoName = "ReaderBackdrop"
	DefaultReaderBackdropRepoURL  = "https://www.readerbackdrop.com"
	DefaultKindleForgeRepoName    = "KindleForge"
	DefaultKindleForgeRepoURL     = "https://kf.penguins184.xyz"
	CatalogPublishedAtRefreshKey  = "catalog_published_at_refresh_required"
)

// DefaultZenLabsRepoURL may be overridden at link time by development builds.
var DefaultZenLabsRepoURL = "https://repo.zen-labs.org"

var chmodGitHubToken = os.Chmod

// State holds all resolved paths for ZenPM's working directories.
type State struct {
	Home             string
	SQLiteDB         string
	CacheDir         string
	ScriptDir        string
	TmpDir           string
	LockDir          string
	CABundle         string
	RSACABundle      string
	LogFile          string
	GitHubTokenFile  string
	SeededRepoURL    string // non-empty only when the database was just created
	kindleWAFAllowed bool
	store            Store
}

type Store interface {
	Close() error
	ReadRepos() ([]RepoEntry, error)
	WriteRepos([]RepoEntry) error
	ReadInstalled() ([]InstalledEntry, error)
	AppendInstalled(InstalledEntry) error
	SetInstalledUpdateIgnored(id string, ignored bool) error
	SetInstalledUpdateIgnoredVersion(id, version string) error
	RemoveInstalled(string) error
	IsInstalled(string) (bool, string)
	ReadInstalledPatchFiles() ([]PatchFileEntry, error)
	AppendInstalledPatchFile(PatchFileEntry) error
	RemoveInstalledPatchFile(packageID, asset string) error
	ReadValue(string) (string, error)
	WriteValue(string, string) error
	ReadCatalog() ([]CatalogEntry, error)
	WriteCatalog([]CatalogEntry) error
}

// Init resolves ZENPM_HOME (or a platform default), creates all directories,
// and seeds empty databases if missing.
func Init(platformName string) (*State, error) {
	StartupTrace("State initialization: resolving directories.")
	home := os.Getenv("ZENPM_HOME")
	explicitHome := home != ""
	if home == "" {
		switch platformName {
		case "kindle":
			home = defaultKindleHome
		case "kobo":
			home = defaultKoboHome
		default:
			if h, err := os.UserHomeDir(); err == nil {
				home = filepath.Join(h, ".zenpm")
			} else {
				home = "/tmp/.zenpm"
			}
		}
	}

	// Persistent state lives in a dot-directory so it survives app updates.
	persistDir := resolvePersistDir(platformName, home, explicitHome)
	cleanupLegacyJournal(home)

	s := &State{
		Home:             home,
		SQLiteDB:         filepath.Join(persistDir, "zenpm.sqlite3"),
		ScriptDir:        filepath.Join(persistDir, "scripts"),
		CacheDir:         filepath.Join(home, "cache"),
		TmpDir:           filepath.Join(home, "tmp"),
		LockDir:          filepath.Join(home, "locks"),
		CABundle:         filepath.Join(home, "cacert.pem"),
		RSACABundle:      filepath.Join(home, "cacert-rsa.pem"),
		LogFile:          filepath.Join(home, "ZenPM.log"),
		GitHubTokenFile:  filepath.Join(home, "github_token.txt"),
		kindleWAFAllowed: deviceplatform.KindleWAFAllowed(platformName),
	}

	for _, dir := range []string{
		s.CacheDir, s.ScriptDir, s.TmpDir, s.LockDir,
		persistDir,
	} {
		if err := os.MkdirAll(dir, 0755); err != nil {
			return nil, fmt.Errorf("mkdir %s: %w", dir, err)
		}
	}
	if err := cabundle.WriteFile(s.CABundle); err != nil {
		return nil, fmt.Errorf("write CA bundle: %w", err)
	}
	if err := cabundle.WriteRSAFile(s.RSACABundle); err != nil {
		return nil, fmt.Errorf("write RSA CA bundle: %w", err)
	}
	token, err := os.OpenFile(s.GitHubTokenFile, os.O_CREATE, 0600)
	if err != nil {
		return nil, fmt.Errorf("create GitHub token file: %w", err)
	}
	if err := token.Close(); err != nil {
		return nil, fmt.Errorf("close GitHub token file: %w", err)
	}
	// PocketBook's storage mount does not support changing Unix mode bits.
	if err := chmodGitHubToken(s.GitHubTokenFile, 0600); err != nil && !os.IsPermission(err) {
		return nil, fmt.Errorf("restrict GitHub token file: %w", err)
	}
	_ = os.Setenv("ZENPM_GITHUB_TOKEN_FILE", s.GitHubTokenFile)
	StartupTrace("State initialization: directories ready.")

	store, err := newSQLiteStore(s)
	if err != nil {
		return nil, err
	}
	s.store = store
	StartupTrace("State initialization: SQLite ready.")

	if err := seedReposDB(s); err != nil {
		store.Close()
		return nil, err
	}
	if err := reconcileDefaultRepos(s); err != nil {
		store.Close()
		return nil, err
	}
	StartupTrace("State initialization: repositories ready.")

	// Clean up stale temp dirs and locks from interrupted operations.
	cleanupStaleDirs(platformName, s.LockDir)

	return s, nil
}

// Close releases the database connection and its background goroutines.
func (s *State) Close() error { return s.store.Close() }

func cleanupLegacyJournal(home string) {
	path := filepath.Join(home, "journal")
	if _, err := os.Lstat(path); os.IsNotExist(err) {
		return
	} else if err != nil {
		StartupTrace(fmt.Sprintf("Legacy journal cleanup failed: %v", err))
		return
	}
	if err := os.RemoveAll(path); err != nil {
		StartupTrace(fmt.Sprintf("Legacy journal cleanup failed: %v", err))
		return
	}
	StartupTrace("Legacy journal cleanup complete.")
}

func cleanupStaleDirs(platform, lockDir string) {
	// Remove stale lock directories from previous crashed runs.
	if entries, err := os.ReadDir(lockDir); err == nil {
		for _, e := range entries {
			if e.IsDir() {
				_ = os.RemoveAll(filepath.Join(lockDir, e.Name()))
			}
		}
	}
	switch platform {
	case "kindle":
		_ = os.RemoveAll("/mnt/us/ZPM-Update-Temp")
	default:
	}
}

func resolvePersistDir(platform, home string, explicitHome bool) string {
	if explicitHome {
		return filepath.Join(home, "state")
	}
	switch platform {
	case "kindle":
		return kindlePersistDir
	case "kobo":
		return koboPersistDir
	default:
		return filepath.Join(home, "state") // host dev: keep in home/state
	}
}

func seedReposDB(s *State) error {
	repos, err := s.ReadRepos()
	if err != nil {
		return err
	}
	if len(repos) > 0 {
		return nil
	}

	// Default repos seeded on first run. ReaderBackdrop is opt-in.
	defaults := []RepoEntry{
		{Name: DefaultZenLabsRepoName, URL: DefaultZenLabsRepoURL, Priority: 10, Trust: "trusted", Default: true},
	}

	// Allow override via env var for custom setups.
	if url := os.Getenv("ZENPM_DEFAULT_REPO_URL"); url != "" {
		defaults = append(defaults, RepoEntry{
			Name: "default", URL: url, Priority: 10, Trust: "warn-unsigned", Default: true,
		})
	}

	s.SeededRepoURL = defaults[0].URL
	return s.WriteRepos(defaults)
}

func reconcileDefaultRepos(s *State) error {
	repos, err := s.ReadRepos()
	if err != nil {
		return err
	}
	changed := false
	hasZenLabs := false
	removedReaderBackdrop := false

	filtered := repos[:0]
	for i := range repos {
		if repos[i].Name == DefaultZenLabsRepoName {
			hasZenLabs = true
			if repos[i].URL != DefaultZenLabsRepoURL || repos[i].Priority != 10 || repos[i].Trust != "trusted" || !repos[i].Default {
				repos[i].URL = DefaultZenLabsRepoURL
				repos[i].Priority = 10
				repos[i].Trust = "trusted"
				repos[i].Default = true
				changed = true
			}
		}
		if IsReaderBackdropRepo(repos[i].Name, repos[i].URL) && repos[i].Default {
			// ReaderBackdrop used to be an automatic default. Drop that legacy
			// entry: it is opt-in now. A source added since has no Default and
			// stays. The versions with the automatic default set Default on
			// every ReaderBackdrop entry at each start, so one added back then
			// is stored exactly like the automatic one and goes with it.
			removedReaderBackdrop = true
			continue
		}
		if IsKindleForgeRepo(repos[i].Name, repos[i].URL) {
			// KindleForge used to be an automatic default. Remove that legacy
			// entry so frontends can expose it as an explicit opt-in instead.
			if !s.kindleWAFAllowed || repos[i].Default {
				changed = true
				continue
			}
		}
		filtered = append(filtered, repos[i])
	}
	repos = filtered

	if !hasZenLabs {
		repos = append([]RepoEntry{{Name: DefaultZenLabsRepoName, URL: DefaultZenLabsRepoURL, Priority: 10, Trust: "trusted", Default: true}}, repos...)
		changed = true
	}
	if !changed && !removedReaderBackdrop {
		return nil
	}
	// The catalog goes first: if it cannot be cleaned, the repositories are
	// unchanged and the next start finds the same work to do.
	if !changed {
		// Only ReaderBackdrop went: keep the rest of the catalog.
		if err := s.PruneReaderBackdropCatalog(); err != nil {
			return err
		}
		return s.WriteRepos(repos)
	}
	// As before, a reset that fails does not stop the start: the next refresh
	// rebuilds the catalog from the repositories that are left.
	_ = s.pruneCatalog(false)
	if err := s.WriteRepos(repos); err != nil {
		return err
	}
	s.SeededRepoURL = DefaultZenLabsRepoURL
	return nil
}

// PruneReaderBackdropCatalog drops cached ReaderBackdrop entries once the
// source is gone. Installed images stay: uninstalling needs their entry.
func (s *State) PruneReaderBackdropCatalog() error {
	return s.pruneCatalog(true)
}

// pruneCatalog drops the ReaderBackdrop entries of images that are not
// installed and, unless keepOtherSources is set, every other source's entries.
// An installed image keeps its entry either way: no refresh brings it back
// without the source, and uninstalling needs it.
func (s *State) pruneCatalog(keepOtherSources bool) error {
	catalog, err := s.ReadCatalog()
	if err != nil {
		return err
	}
	installed, err := s.ReadInstalled()
	if err != nil {
		return err
	}
	installedSet := make(map[string]bool, len(installed))
	for _, entry := range installed {
		installedSet[entry.ID] = true
	}
	kept := catalog[:0]
	for _, entry := range catalog {
		keep := keepOtherSources
		if IsReaderBackdropRepo(entry.Repo, "") {
			keep = installedSet[entry.ID]
		}
		if keep {
			kept = append(kept, entry)
		}
	}
	if len(kept) == len(catalog) {
		return nil
	}
	return s.WriteCatalog(kept)
}

// AllowsKindleWAF reports whether the Kindle WAF and KindleForge are available
// on this device.
func (s *State) AllowsKindleWAF() bool {
	return s.kindleWAFAllowed
}

// IsKindleForgeRepo reports whether a name or URL identifies KindleForge.
func IsKindleForgeRepo(name, url string) bool {
	name = strings.ToLower(strings.TrimSpace(name))
	url = strings.ToLower(strings.TrimRight(strings.TrimSpace(url), "/"))
	return name == strings.ToLower(DefaultKindleForgeRepoName) || url == strings.ToLower(DefaultKindleForgeRepoURL)
}

// IsReaderBackdropRepo reports whether a name or URL identifies ReaderBackdrop.
func IsReaderBackdropRepo(name, url string) bool {
	name = strings.ToLower(strings.TrimSpace(name))
	url = strings.ToLower(strings.TrimRight(strings.TrimSpace(url), "/"))
	return name == strings.ToLower(DefaultReaderBackdropRepoName) ||
		url == strings.ToLower(DefaultReaderBackdropRepoURL) || url == "https://readerbackdrop.com"
}

// LockAcquire grabs a named lock via mkdir (atomic on Linux/macOS).
func (s *State) LockAcquire(name string) error {
	if err := os.Mkdir(filepath.Join(s.LockDir, name+".lock"), 0755); err != nil {
		return fmt.Errorf("operation lock busy: %s", name)
	}
	return nil
}

// LockRelease removes the named lock directory.
func (s *State) LockRelease(name string) {
	os.Remove(filepath.Join(s.LockDir, name+".lock"))
}

// --- Repo entries ---

// RepoEntry represents one line in repos.db.
// Format: name|url|priority|trust|default
// The "default" field is "default" for built-in repos, "" for user-added.
type RepoEntry struct {
	Name     string
	URL      string
	Priority int
	Trust    string
	Default  bool
}

func (s *State) ReadRepos() ([]RepoEntry, error) {
	return s.store.ReadRepos()
}

func (s *State) WriteRepos(repos []RepoEntry) error {
	return s.store.WriteRepos(repos)
}

func (s *State) CachedUninstallScriptPath(id string) string {
	return filepath.Join(s.ScriptDir, safePackageID(id)+"-uninstall.sh")
}

func safePackageID(id string) string {
	var b strings.Builder
	// Escape bytes reversibly so distinct package IDs cannot select the
	// same cached script by substituting a separator for an underscore.
	for i := 0; i < len(id); i++ {
		r := id[i]
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' || r == '.' {
			b.WriteByte(r)
		} else {
			fmt.Fprintf(&b, "%%%02X", r)
		}
	}
	if b.Len() == 0 {
		return "%"
	}
	return b.String()
}

// --- Installed entries ---

// InstalledEntry represents one line in installed.db.
// Format: id|version|repo|installed_at|name
// The name field was added later; old entries have only 4 fields.
type InstalledEntry struct {
	ID                   string
	Name                 string // display name (falls back to ID if empty)
	Version              string
	Repo                 string
	Asset                string // selected release asset, empty when ZenPM did not install it
	AssetArch            string // selected release asset architecture
	InstallPath          string // native install location, when ZenPM needs it for removal
	LauncherAddPending   bool   // new KOReader plugin install awaiting ZenOS Launcher handling
	UpdateIgnored        bool   // excludes this installed package from bulk updates
	UpdateIgnoredVersion string // suppresses only this offered update version
	InstalledAt          string
}

// PatchFileEntry represents one installed patch file within a patch package.
type PatchFileEntry struct {
	PackageID   string
	Asset       string // patch file name, e.g. "2-menu-size.lua"
	Name        string // package display name
	Version     string
	Repo        string
	InstallPath string // native install location, when ZenPM needs it for removal
	InstalledAt string
}

func (s *State) ReadInstalled() ([]InstalledEntry, error) {
	return s.store.ReadInstalled()
}

func (s *State) AppendInstalled(e InstalledEntry) error {
	return s.store.AppendInstalled(e)
}

func (s *State) SetInstalledUpdateIgnored(id string, ignored bool) error {
	return s.store.SetInstalledUpdateIgnored(id, ignored)
}

func (s *State) SetInstalledUpdateIgnoredVersion(id, version string) error {
	return s.store.SetInstalledUpdateIgnoredVersion(id, version)
}

func (s *State) RemoveInstalled(id string) error {
	return s.store.RemoveInstalled(id)
}

func (s *State) IsInstalled(id string) (bool, string) {
	return s.store.IsInstalled(id)
}

func (s *State) ReadInstalledPatchFiles() ([]PatchFileEntry, error) {
	return s.store.ReadInstalledPatchFiles()
}

func (s *State) AppendInstalledPatchFile(e PatchFileEntry) error {
	return s.store.AppendInstalledPatchFile(e)
}

func (s *State) RemoveInstalledPatchFile(packageID, asset string) error {
	return s.store.RemoveInstalledPatchFile(packageID, asset)
}

// ReadValue returns a small piece of persistent state by key. Missing keys
// return an empty value.
func (s *State) ReadValue(key string) (string, error) {
	return s.store.ReadValue(key)
}

// WriteValue persists a small piece of state by key.
func (s *State) WriteValue(key, value string) error {
	return s.store.WriteValue(key, value)
}

func (s *State) ReadCatalog() ([]CatalogEntry, error) {
	return s.store.ReadCatalog()
}

func (s *State) WriteCatalog(entries []CatalogEntry) error {
	return s.store.WriteCatalog(entries)
}
