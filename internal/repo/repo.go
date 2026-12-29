package repo

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/xZenLabs/zen-pm/internal/log"
	"github.com/xZenLabs/zen-pm/internal/state"
)

// Manager wraps all repository operations.
type Manager struct {
	st        *state.State
	lan       *lanFeed
	catalogMu sync.Mutex
}

// UserAddedPriority is the fixed priority assigned to all user-added repos.
// Lower numbers = higher priority. Default repos use priority 10.
const UserAddedPriority = 100

func New(st *state.State) *Manager {
	return &Manager{st: st, lan: loadLANFeed(st.Home)}
}

// GetState exposes the underlying state (needed by callers that only hold a Manager).
func (m *Manager) GetState() *state.State {
	return m.st
}

func (m *Manager) List() ([]state.RepoEntry, error) {
	return m.st.ReadRepos()
}

func (m *Manager) Add(name, url string, priority int, trust string) error {
	if !filepath.IsLocal(name) || filepath.Base(name) != name {
		return fmt.Errorf("invalid repository name %q", name)
	}
	if IsKindleForgeRepo(name, url) && !m.st.AllowsKindleWAF() {
		return errors.New("KindleForge is only available on compatible Kindle devices")
	}
	if IsReaderBackdropRepo(name, url) {
		// Callers trust this source without a signature, so pin it to the real site.
		name, url = state.DefaultReaderBackdropRepoName, state.DefaultReaderBackdropRepoURL
	}
	repos, err := m.st.ReadRepos()
	if err != nil {
		return err
	}
	for _, r := range repos {
		if r.Name == name {
			if r.Default {
				return fmt.Errorf("cannot replace default repo %q", name)
			}
			return fmt.Errorf("repo %q already exists", name)
		}
	}
	repos = append(repos, state.RepoEntry{Name: name, URL: url, Priority: priority, Trust: trust})
	return m.st.WriteRepos(repos)
}

func (m *Manager) Remove(name string) error {
	repos, err := m.st.ReadRepos()
	if err != nil {
		return err
	}
	var out []state.RepoEntry
	found := false
	for _, r := range repos {
		if r.Name == name {
			if r.Default {
				return fmt.Errorf("cannot remove default repo %q", name)
			}
			found = true
		} else {
			out = append(out, r)
		}
	}
	if !found {
		return fmt.Errorf("repo %q not found", name)
	}
	if err := m.st.WriteRepos(out); err != nil {
		return err
	}
	if IsReaderBackdropRepo(name, "") {
		// Loaded pages would otherwise outlive the source until the next refresh.
		m.catalogMu.Lock()
		defer m.catalogMu.Unlock()
		return m.st.PruneReaderBackdropCatalog()
	}
	return nil
}

// SourceFailure names a repository that could not be fetched, and why.
type SourceFailure struct {
	Name string
	Err  error
}

// RefreshError names the repositories a refresh could not fetch.
type RefreshError struct {
	Failed []SourceFailure
	// Partial is set when other repositories were refreshed. The catalog is then
	// written, with the cached packages of the failed repositories kept, so
	// callers should treat the error as a warning. The catalog is not marked
	// fresh, so the failed repositories are retried.
	Partial bool
}

func (e *RefreshError) Error() string {
	details := make([]string, 0, len(e.Failed))
	for _, failure := range e.Failed {
		details = append(details, failure.Name+": "+failure.Err.Error())
	}
	summary := "no repositories could be refreshed: "
	if e.Partial {
		summary = "catalog refreshed with cached packages for unavailable repositories: "
	}
	return summary + strings.Join(details, "; ")
}

// Refresh fetches every configured repository and writes the merged catalog.
// A repository that fails does not block the others: see RefreshError.
func (m *Manager) Refresh() error {
	repos, err := m.st.ReadRepos()
	if err != nil {
		return err
	}
	if len(repos) == 0 {
		return fmt.Errorf("no repositories configured")
	}
	previous, err := m.ReadCatalog()
	if err != nil {
		previous = nil
	}
	var all []*CatalogEntry
	failed := make(map[string]bool)
	var failures []SourceFailure
	refreshed := 0
	for _, r := range repos {
		if IsKindleForgeRepo(r.Name, r.URL) && !m.st.AllowsKindleWAF() {
			log.Infof("Skipping KindleForge on an unsupported device")
			continue
		}
		log.Infof("Refreshing repo %s from %s", r.Name, r.URL)
		entries, err := fetchCatalog(r.Name, r.URL, r.Priority, m.st.CacheDir, m.metadataFetcher(r.URL))
		if err != nil {
			log.Warnf("Repo %s: %v", r.Name, err)
			failed[r.Name] = true
			failures = append(failures, SourceFailure{Name: r.Name, Err: err})
			continue
		}
		log.Infof("Repo %s: %d packages", r.Name, len(entries))
		if m.lan.matches(r.URL) && !IsReaderBackdropRepo(r.Name, r.URL) {
			for _, entry := range entries {
				entry.LANSource = lanSource(r)
			}
		}
		refreshed++
		all = append(all, entries...)
	}
	if refreshed == 0 && len(failures) > 0 {
		return &RefreshError{Failed: failures}
	}
	for _, entry := range previous {
		if entry != nil && failed[entry.Repo] {
			all = append(all, entry)
		}
	}
	m.catalogMu.Lock()
	latest, latestErr := m.ReadCatalog()
	if latestErr != nil {
		latest = previous
	}
	// Checked under the lock: the source can be added or removed, and a page
	// loaded, while the fetches above run.
	_, sourceErr := m.readerBackdropSource()
	sourceRemoved := errors.Is(sourceErr, errReaderBackdropNotConfigured)
	if sourceErr != nil && !sourceRemoved {
		// The source may still be configured: leave the catalog as it is
		// rather than write it without the source's entries.
		m.catalogMu.Unlock()
		return fmt.Errorf("read repositories: %w", sourceErr)
	}
	if sourceRemoved {
		// Remove has pruned the catalog, so what was fetched or kept for the
		// source must not bring its entries back. Installed images return below.
		all = slices.DeleteFunc(all, func(entry *CatalogEntry) bool {
			return IsReaderBackdropRepo(entry.Repo, "")
		})
	}
	present := make(map[string]bool, len(all))
	for _, entry := range all {
		present[entry.ID] = true
	}
	for _, entry := range latest {
		if !sourceRemoved && entry != nil && IsReaderBackdropRepo(entry.Repo, "") && !present[entry.ID] {
			all = append(all, entry)
			present[entry.ID] = true
		}
	}
	if installed, err := m.st.ReadInstalled(); err == nil {
		installedSet := make(map[string]bool, len(installed))
		for _, entry := range installed {
			installedSet[entry.ID] = true
		}
		for _, entry := range previous {
			if entry != nil && installedSet[entry.ID] && !present[entry.ID] {
				all = append(all, entry)
			}
		}
	}
	merged := MergeCatalogs(all)
	writeErr := m.st.WriteCatalog(toStateCatalog(merged))
	m.catalogMu.Unlock()
	if writeErr != nil {
		return fmt.Errorf("write merged catalog: %w", writeErr)
	}
	m.CacheInstalledUninstallScripts(merged)
	log.Infof("Catalog refreshed: %d packages total", len(merged))
	if len(failures) > 0 {
		return &RefreshError{Failed: failures, Partial: true}
	}
	if err := m.st.WriteValue(state.CatalogPublishedAtRefreshKey, ""); err != nil {
		log.Warnf("Could not clear catalog metadata refresh marker: %v", err)
	}
	m.touchRefreshMarker()
	return nil
}

// errReaderBackdropNotConfigured tells a source that is not there apart from
// repositories that could not be read.
var errReaderBackdropNotConfigured = errors.New("ReaderBackdrop source is not configured")

func (m *Manager) readerBackdropSource() (state.RepoEntry, error) {
	repositories, err := m.st.ReadRepos()
	if err != nil {
		return state.RepoEntry{}, err
	}
	for _, source := range repositories {
		if IsReaderBackdropRepo(source.Name, source.URL) {
			return source, nil
		}
	}
	return state.RepoEntry{}, errReaderBackdropNotConfigured
}

// LoadReaderBackdropPage adds one Open API page to the local catalog.
func (m *Manager) LoadReaderBackdropPage(page int, search, tag, sortBy, collection string) (int, int, []string, error) {
	source, err := m.readerBackdropSource()
	if err != nil {
		return 0, 0, nil, err
	}
	entries, totalPages, total, err := fetchReaderBackdropPage(
		source.Name, source.URL, source.Priority, m.st.CacheDir, page, search, tag, sortBy, collection)
	if err != nil {
		return 0, 0, nil, err
	}
	m.catalogMu.Lock()
	defer m.catalogMu.Unlock()
	catalog, err := m.ReadCatalog()
	if err != nil && !os.IsNotExist(err) {
		return 0, 0, nil, err
	}
	fetched := make(map[string]bool, len(entries))
	ids := make([]string, 0, len(entries))
	for _, entry := range entries {
		fetched[entry.ID] = true
		ids = append(ids, entry.ID)
	}
	all := make([]*CatalogEntry, 0, len(catalog)+len(entries))
	for _, entry := range catalog {
		if entry != nil && !fetched[entry.ID] {
			all = append(all, entry)
		}
	}
	all = append(all, entries...)
	if err := m.st.WriteCatalog(toStateCatalog(MergeCatalogs(all))); err != nil {
		return 0, 0, nil, fmt.Errorf("write ReaderBackdrop catalog page: %w", err)
	}
	// ponytail: requested pages stay cached; add eviction only if catalog growth becomes measurable.
	return totalPages, total, ids, nil
}

func (m *Manager) ReaderBackdropTags(page int, search, sortBy string) ([]ReaderBackdropTag, int, error) {
	source, err := m.readerBackdropSource()
	if err != nil {
		return nil, 0, err
	}
	return fetchReaderBackdropTags(source.URL, m.st.CacheDir, page, search, sortBy)
}

func (m *Manager) ReaderBackdropCollections(page int, search, sortBy string) ([]ReaderBackdropCollection, int, error) {
	source, err := m.readerBackdropSource()
	if err != nil {
		return nil, 0, err
	}
	return fetchReaderBackdropCollections(source.URL, m.st.CacheDir, page, search, sortBy)
}

// refreshMarkerPath is a tiny file whose mtime records the last successful
// catalog refresh. Backend-agnostic (works for both flat and sqlite stores).
func (m *Manager) refreshMarkerPath() string {
	return filepath.Join(m.st.CacheDir, "catalog.refreshed")
}

func (m *Manager) touchRefreshMarker() {
	if err := os.WriteFile(m.refreshMarkerPath(), []byte(time.Now().UTC().Format(time.RFC3339)), 0644); err != nil {
		log.Warnf("Could not write refresh marker: %v", err)
	}
}

// CatalogAge treats missing or future timestamps as stale, including after a
// device clock correction. Only a complete successful refresh proves freshness.
func (m *Manager) CatalogAge() time.Duration {
	info, err := os.Stat(m.refreshMarkerPath())
	if err != nil || info.ModTime().After(time.Now()) {
		return time.Duration(1<<63 - 1)
	}
	return time.Since(info.ModTime())
}

func (m *Manager) CacheInstalledUninstallScripts(catalog []*CatalogEntry) {
	installed, err := m.st.ReadInstalled()
	if err != nil || len(installed) == 0 {
		return
	}
	installedSet := make(map[string]bool, len(installed))
	for _, e := range installed {
		installedSet[e.ID] = true
	}
	for _, e := range catalog {
		if !installedSet[e.ID] || e.UninstallURL == "" || isNativeKOReaderPackage(e) {
			continue
		}
		path := m.st.CachedUninstallScriptPath(e.ID)
		if _, err := os.Stat(path); err == nil {
			continue
		}
		data, err := fetchBytes(e.UninstallURL)
		if err != nil {
			log.Warnf("Could not cache uninstall script for %s: %v", e.ID, err)
			continue
		}
		if err := m.CacheUninstallScript(e.ID, data); err != nil {
			log.Warnf("Could not write uninstall script cache for %s: %v", e.ID, err)
		}
	}
}

// CacheUninstallScript publishes a complete file without following an existing link.
func (m *Manager) CacheUninstallScript(id string, data []byte) error {
	return writeFileAtomic(m.st.ScriptDir, m.st.CachedUninstallScriptPath(id), data)
}

func isNativeKOReaderPackage(entry *CatalogEntry) bool {
	for _, platform := range entry.Platforms {
		if strings.EqualFold(strings.TrimSpace(platform), "koreader") {
			return true
		}
	}
	return false
}

func (m *Manager) ReadCatalog() ([]*CatalogEntry, error) {
	entries, err := m.st.ReadCatalog()
	if err != nil {
		return nil, err
	}
	catalog := fromStateCatalog(entries)
	repositories, err := m.st.ReadRepos()
	if err == nil {
		fillMissingKindleScriptURLs(catalog, repositories)
	}
	return catalog, nil
}

func fillMissingKindleScriptURLs(catalog []*CatalogEntry, repositories []state.RepoEntry) {
	urls := make(map[string]string, len(repositories))
	for _, repository := range repositories {
		urls[repository.Name] = repository.URL
	}
	for _, entry := range catalog {
		if entry == nil || urls[entry.Repo] == "" {
			continue
		}
		entry.InstallURL = packageScriptURL(urls[entry.Repo], entry.ID, entry.Platforms, entry.InstallURL, "install.sh")
		entry.UninstallURL = packageScriptURL(urls[entry.Repo], entry.ID, entry.Platforms, entry.UninstallURL, "uninstall.sh")
	}
}

// FetchScript downloads a script URL to a temp file and returns its path.
func (m *Manager) FetchScript(ctx context.Context, scriptURL string) (string, error) {
	data, err := fetchBytesContext(ctx, scriptURL, repositoryFetchTimeout)
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	if err != nil {
		return "", fmt.Errorf("fetch %s: %w", scriptURL, err)
	}
	file, err := os.CreateTemp(m.st.TmpDir, "script-*.sh")
	if err != nil {
		return "", fmt.Errorf("create script: %w", err)
	}
	_, err = file.Write(data)
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		_ = os.Remove(file.Name())
		return "", fmt.Errorf("write script: %w", err)
	}
	return file.Name(), nil
}

func toStateCatalog(entries []*CatalogEntry) []state.CatalogEntry {
	out := make([]state.CatalogEntry, 0, len(entries))
	for _, e := range entries {
		if e == nil {
			continue
		}
		out = append(out, state.CatalogEntry{
			Repo: e.Repo, LANSource: e.LANSource, Priority: e.Priority, ID: e.ID, Name: e.Name, Version: e.Version,
			Platforms: e.Platforms, IncompatiblePlatforms: e.IncompatiblePlatforms, Deps: e.Deps, Conflicts: e.Conflicts, InstallURL: e.InstallURL, UninstallURL: e.UninstallURL,
			Size: e.Size, Description: e.Description, Author: e.Author, Tags: e.Tags,
			IconURL: e.IconURL, RepoIconURL: e.RepoIconURL, Images: e.Images,
			Featured: e.Featured, FeaturedImage: e.FeaturedImage, FeaturedOrder: e.FeaturedOrder, Category: e.Category, Source: e.Source, SourceAsset: e.SourceAsset,
			SourceType: e.SourceType, SourceURL: e.SourceURL, Stars: e.Stars, Assets: e.Assets, Constraints: e.Constraints,
			PluginModule: e.PluginModule, PluginModuleAliases: e.PluginModuleAliases, SourceAssetAliases: e.SourceAssetAliases, ReadmeURL: e.ReadmeURL, VersionsURL: e.VersionsURL, PublishedAt: e.PublishedAt,
			ReleaseNotesURL: e.ReleaseNotesURL, PrereleaseNotesURL: e.PrereleaseNotesURL, PrereleaseVersion: e.PrereleaseVersion, AlphaVersion: e.AlphaVersion,
		})
	}
	return out
}

func fromStateCatalog(entries []state.CatalogEntry) []*CatalogEntry {
	out := make([]*CatalogEntry, 0, len(entries))
	for _, e := range entries {
		entry := &CatalogEntry{
			Repo: e.Repo, LANSource: e.LANSource, Priority: e.Priority, ID: e.ID, Name: e.Name, Version: e.Version,
			Platforms: e.Platforms, IncompatiblePlatforms: e.IncompatiblePlatforms, Deps: e.Deps, Conflicts: e.Conflicts, InstallURL: e.InstallURL, UninstallURL: e.UninstallURL,
			Size: e.Size, Description: e.Description, Author: e.Author, Tags: e.Tags,
			IconURL: e.IconURL, RepoIconURL: e.RepoIconURL, Images: e.Images,
			Featured: e.Featured, FeaturedImage: e.FeaturedImage, FeaturedOrder: e.FeaturedOrder, Category: e.Category, Source: e.Source, SourceAsset: e.SourceAsset,
			SourceType: e.SourceType, SourceURL: e.SourceURL, Stars: e.Stars, Assets: e.Assets, Constraints: e.Constraints,
			PluginModule: e.PluginModule, PluginModuleAliases: e.PluginModuleAliases, SourceAssetAliases: e.SourceAssetAliases, ReadmeURL: e.ReadmeURL, VersionsURL: e.VersionsURL, PublishedAt: e.PublishedAt,
			ReleaseNotesURL: e.ReleaseNotesURL, PrereleaseNotesURL: e.PrereleaseNotesURL, PrereleaseVersion: e.PrereleaseVersion, AlphaVersion: e.AlphaVersion,
		}
		entry.ensurePluginModule()
		out = append(out, entry)
	}
	return out
}
