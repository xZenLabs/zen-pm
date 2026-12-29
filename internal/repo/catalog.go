package repo

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/xZenLabs/zen-pm/internal/cabundle"
	"github.com/xZenLabs/zen-pm/internal/httpdiag"
	"github.com/xZenLabs/zen-pm/internal/log"
	"github.com/xZenLabs/zen-pm/internal/state"
)

const (
	repositoryFetchTimeout = time.Minute
	// ponytail: use a generous total bound; add an idle-body timeout only if valid downloads exceed it.
	packageFetchTimeout    = 10 * time.Minute
	packageFetchAttempts   = 2
	packageFetchRetryDelay = 250 * time.Millisecond
	// A server's Retry-After is waited out only when it is this short; a longer
	// one fails the request instead of blocking it.
	maxRetryAfterWait = 5 * time.Second
	// User-initiated downloads ride out brief Wi-Fi/DNS drops (1s, 2s backoff).
	packageDownloadAttempts = 3
)

var packageDownloadRetryDelay = time.Second

// CatalogEntry is the internal merged-catalog representation.
// Pipe-separated on disk:
// repo|priority|id|name|version|platforms|deps|install_url|uninstall_url|size|description|author|tags|icon_url|repo_icon_url|images|featured|featured_image|category|source|source_asset|source_type|source_url|stars|assets|constraints|conflicts|incompatible_platforms|plugin_module|featured_order|readme_url|published_at|release_notes_url|prerelease_notes_url|prerelease_version|versions_url|plugin_module_aliases|source_asset_aliases|alpha_version
type CatalogEntry struct {
	Repo                  string
	Priority              int
	ID                    string
	Name                  string
	Version               string
	Platforms             []string
	IncompatiblePlatforms []string
	Deps                  []string
	Conflicts             []string
	InstallURL            string
	UninstallURL          string
	Size                  string
	Description           string
	Author                string
	Tags                  []string
	IconURL               string
	RepoIconURL           string
	Images                []string
	Featured              bool
	FeaturedImage         string
	FeaturedOrder         *int
	Category              string
	Source                string
	SourceAsset           string
	SourceType            string
	SourceURL             string
	Stars                 string
	Assets                string
	Constraints           string
	PluginModule          string
	PluginModuleAliases   []string
	SourceAssetAliases    []string
	ReadmeURL             string
	VersionsURL           string
	PublishedAt           string
	ReleaseNotesURL       string
	PrereleaseNotesURL    string
	PrereleaseVersion     string
	AlphaVersion          string
}

func (e *CatalogEntry) CompatibleWith(platforms map[string]bool) bool {
	for _, pl := range e.IncompatiblePlatforms {
		pl = normalizePlatform(pl)
		if pl != "" && platforms[pl] {
			return false
		}
	}
	required := 0
	for _, pl := range e.Platforms {
		pl = normalizePlatform(pl)
		if pl == "" {
			continue
		}
		required++
		if !platforms[pl] {
			return false
		}
	}
	return required > 0
}

func (e *CatalogEntry) serialize() string {
	return strings.Join([]string{
		e.Repo,
		fmt.Sprintf("%d", e.Priority),
		e.ID, e.Name, e.Version,
		strings.Join(e.Platforms, ","),
		strings.Join(e.Deps, ","),
		e.InstallURL, e.UninstallURL,
		e.Size,
		e.Description, e.Author,
		strings.Join(e.Tags, ","),
		e.IconURL,
		e.RepoIconURL,
		strings.Join(e.Images, ","),
		boolField(e.Featured),
		e.FeaturedImage,
		e.Category,
		e.Source,
		e.SourceAsset,
		e.SourceType,
		e.SourceURL,
		e.Stars,
		e.Assets,
		e.Constraints,
		strings.Join(e.Conflicts, ","),
		strings.Join(e.IncompatiblePlatforms, ","),
		e.PluginModule,
		optionalIntField(e.FeaturedOrder),
		e.ReadmeURL,
		e.PublishedAt,
		e.ReleaseNotesURL,
		e.PrereleaseNotesURL,
		e.PrereleaseVersion,
		e.VersionsURL,
		strings.Join(e.PluginModuleAliases, ","),
		strings.Join(e.SourceAssetAliases, ","),
		e.AlphaVersion,
	}, "|")
}

func parseCatalogLine(line string) (*CatalogEntry, error) {
	parts := strings.Split(line, "|")
	return parseModernCatalogLine(parts)
}

func parseModernCatalogLine(parts []string) (*CatalogEntry, error) {
	if len(parts) < 10 {
		return nil, fmt.Errorf("invalid catalog line (got %d fields)", len(parts))
	}
	var priority int
	fmt.Sscanf(parts[1], "%d", &priority)
	e := &CatalogEntry{
		Repo: parts[0], Priority: priority,
		ID: parts[2], Name: parts[3], Version: parts[4],
		InstallURL: parts[7], UninstallURL: parts[8],
		Size: parts[9],
	}
	if parts[5] != "" {
		e.Platforms = strings.Split(parts[5], ",")
	}
	if parts[6] != "" {
		e.Deps = strings.Split(parts[6], ",")
	}
	if len(parts) >= 11 {
		e.Description = parts[10]
	}
	if len(parts) >= 12 {
		e.Author = parts[11]
	}
	if len(parts) >= 13 && parts[12] != "" {
		e.Tags = strings.Split(parts[12], ",")
	}
	if len(parts) >= 14 {
		e.IconURL = parts[13]
	}
	if len(parts) >= 15 {
		e.RepoIconURL = parts[14]
	}
	if len(parts) >= 16 && parts[15] != "" {
		e.Images = strings.Split(parts[15], ",")
	}
	if len(parts) >= 17 {
		e.Featured = parts[16] == "featured" || parts[16] == "true" || parts[16] == "1"
	}
	if len(parts) >= 18 {
		e.FeaturedImage = parts[17]
	}
	if len(parts) >= 19 {
		e.Category = parts[18]
	}
	if len(parts) >= 20 {
		e.Source = parts[19]
	}
	if len(parts) >= 21 {
		e.SourceAsset = parts[20]
	}
	if len(parts) == 22 {
		e.Stars = parts[21]
		e.ensurePluginModule()
		return e, nil
	}
	if len(parts) >= 22 {
		e.SourceType = parts[21]
	}
	if len(parts) >= 23 {
		e.SourceURL = parts[22]
	}
	if len(parts) >= 24 {
		e.Stars = parts[23]
	}
	if len(parts) >= 25 {
		e.Assets = parts[24]
	}
	if len(parts) >= 26 {
		e.Constraints = parts[25]
	}
	if len(parts) >= 31 {
		if parts[26] != "" {
			e.Conflicts = strings.Split(parts[26], ",")
		}
		if parts[27] != "" {
			e.IncompatiblePlatforms = strings.Split(parts[27], ",")
		}
		e.PluginModule = parts[28]
		e.FeaturedOrder = parseOptionalInt(parts[29])
		e.ReadmeURL = parts[30]
	} else if len(parts) >= 30 {
		if parts[26] != "" {
			e.Conflicts = strings.Split(parts[26], ",")
		}
		e.PluginModule = parts[27]
		e.FeaturedOrder = parseOptionalInt(parts[28])
		e.ReadmeURL = parts[29]
	} else {
		if len(parts) >= 27 {
			e.PluginModule = parts[26]
		}
		if len(parts) >= 28 {
			e.FeaturedOrder = parseOptionalInt(parts[27])
		}
		if len(parts) >= 29 {
			e.ReadmeURL = parts[28]
		}
	}
	if len(parts) >= 32 {
		e.PublishedAt = parts[31]
	}
	if len(parts) >= 33 {
		e.ReleaseNotesURL = parts[32]
	}
	if len(parts) >= 34 {
		e.PrereleaseNotesURL = parts[33]
	}
	if len(parts) >= 35 {
		e.PrereleaseVersion = parts[34]
	}
	if len(parts) >= 36 {
		e.VersionsURL = parts[35]
	}
	if len(parts) >= 37 && parts[36] != "" {
		e.PluginModuleAliases = strings.Split(parts[36], ",")
	}
	if len(parts) >= 38 && parts[37] != "" {
		e.SourceAssetAliases = strings.Split(parts[37], ",")
	}
	if len(parts) >= 39 {
		e.AlphaVersion = parts[38]
	}
	e.ensurePluginModule()
	return e, nil
}

// ensurePluginModule derives PluginModule from SourceAsset when not set
// explicitly (e.g. "sudoku.koplugin.zip" -> "sudoku"), so existing catalogs
// without the field still resolve a KOReader plugin directory name.
func (e *CatalogEntry) ensurePluginModule() {
	if e.PluginModule != "" {
		return
	}
	asset := strings.TrimSpace(e.SourceAsset)
	if asset != "" {
		asset = filepath.Base(asset)
		asset = strings.TrimSuffix(asset, ".zip")
		if strings.HasSuffix(asset, ".koplugin") {
			module := strings.TrimSuffix(asset, ".koplugin")
			version := strings.TrimPrefix(strings.TrimSpace(e.Version), "v")
			if version != "" {
				for _, separator := range []string{"-v", "_v", "-", "_"} {
					if trimmed := strings.TrimSuffix(module, separator+version); trimmed != module {
						module = trimmed
						break
					}
				}
			}
			e.PluginModule = module
			return
		}
	}

	source := strings.TrimSuffix(strings.TrimRight(strings.TrimSpace(e.Source), "/"), ".git")
	if module := filepath.Base(source); strings.HasSuffix(module, ".koplugin") {
		e.PluginModule = strings.TrimSuffix(module, ".koplugin")
	}
}

func parseLegacyCatalogLine(parts []string) (*CatalogEntry, error) {
	var priority int
	fmt.Sscanf(parts[1], "%d", &priority)
	e := &CatalogEntry{
		Repo: parts[0], Priority: priority,
		ID: parts[2], Name: parts[3], Version: parts[4],
		InstallURL: parts[7], UninstallURL: parts[8],
		Size: parts[11],
	}
	if parts[5] != "" {
		e.Platforms = strings.Split(parts[5], ",")
	}
	if parts[6] != "" {
		e.Deps = strings.Split(parts[6], ",")
	}
	if len(parts) >= 13 {
		e.Description = parts[12]
	}
	if len(parts) >= 14 {
		e.Author = parts[13]
	}
	if len(parts) >= 15 && parts[14] != "" {
		e.Tags = strings.Split(parts[14], ",")
	}
	if len(parts) >= 16 {
		e.IconURL = parts[15]
	}
	if len(parts) >= 17 {
		e.RepoIconURL = parts[16]
	}
	if len(parts) >= 18 && parts[17] != "" {
		e.Images = strings.Split(parts[17], ",")
	}
	if len(parts) >= 19 {
		e.Featured = parts[18] == "featured" || parts[18] == "true" || parts[18] == "1"
	}
	if len(parts) >= 20 {
		e.FeaturedImage = parts[19]
	}
	return e, nil
}

func boolField(value bool) string {
	if value {
		return "featured"
	}
	return ""
}

func optionalIntField(value *int) string {
	if value == nil {
		return ""
	}
	return strconv.Itoa(*value)
}

func parseOptionalInt(value string) *int {
	if value == "" {
		return nil
	}
	parsed, err := strconv.Atoi(value)
	if err != nil {
		return nil
	}
	return &parsed
}

func isFaviconURL(value string) bool {
	value = strings.ToLower(value)
	return strings.Contains(value, "favicon") || strings.HasSuffix(value, ".ico")
}

// manifestJSON mirrors the repository manifest.json schema.
type manifestJSON struct {
	SchemaVersion string `json:"schema_version"`
	Repo          struct {
		ID      string `json:"id"`
		Name    string `json:"name"`
		URL     string `json:"url"`
		IconURL string `json:"icon_url,omitempty"`
	} `json:"repo"`
	Packages []struct {
		ID                    string          `json:"id"`
		Name                  string          `json:"name"`
		Version               string          `json:"version"`
		Description           string          `json:"description"`
		Author                string          `json:"author"`
		Platforms             []string        `json:"platforms"`
		IncompatiblePlatforms []string        `json:"incompatible_platforms,omitempty"`
		Dependencies          []string        `json:"dependencies"`
		Conflicts             []string        `json:"conflicts,omitempty"`
		InstallURL            string          `json:"install_url"`
		UninstallURL          string          `json:"uninstall_url"`
		Size                  string          `json:"size"`
		IconURL               string          `json:"icon_url,omitempty"`
		ImageURL              string          `json:"image_url,omitempty"`
		Source                string          `json:"source,omitempty"`
		SourceAsset           string          `json:"source_asset,omitempty"`
		SourceAssetAliases    []string        `json:"source_asset_aliases,omitempty"`
		SourceType            string          `json:"source_type,omitempty"`
		SourceURL             string          `json:"source_url,omitempty"`
		ReadmeURL             string          `json:"readme_url,omitempty"`
		VersionsURL           string          `json:"versions_url,omitempty"`
		ReleaseNotesURL       string          `json:"release_notes_url,omitempty"`
		PrereleaseNotesURL    string          `json:"prerelease_notes_url,omitempty"`
		PrereleaseVersion     string          `json:"prerelease_version,omitempty"`
		AlphaVersion          string          `json:"alpha_version,omitempty"`
		PublishedAt           string          `json:"published_at,omitempty"`
		Stars                 string          `json:"stars,omitempty"`
		Assets                json.RawMessage `json:"assets,omitempty"`
		Constraints           json.RawMessage `json:"constraints,omitempty"`
		PluginModule          string          `json:"plugin_module,omitempty"`
		PluginModuleAliases   []string        `json:"plugin_module_aliases,omitempty"`
		Featured              bool            `json:"featured,omitempty"`
		FeaturedImage         string          `json:"featured_image,omitempty"`
		FeaturedOrder         *int            `json:"featured_order,omitempty"`
		Category              string          `json:"category,omitempty"`
		Images                []string        `json:"images,omitempty"`
		Screenshots           []string        `json:"screenshots,omitempty"`
	} `json:"packages"`
}

// kfRegistryEntry mirrors the KindleForge registry.json format (flat JSON array).
type kfRegistryEntry struct {
	Name         string   `json:"name"`
	URI          string   `json:"uri"`
	Description  string   `json:"description"`
	Author       string   `json:"author"`
	ABI          []string `json:"ABI"`
	Dependencies []string `json:"dependencies"`
	Tags         []string `json:"tags"`
}

// readerBackdropImage is the Image object of ReaderBackdrop's Open API v1.
// Fields the API leaves null, such as description or author, decode as empty.
type readerBackdropImage struct {
	ID           string   `json:"id"`
	Title        string   `json:"title"`
	Description  string   `json:"description"`
	Device       string   `json:"device"`
	ImageURL     string   `json:"imageUrl"`
	ThumbnailURL string   `json:"thumbnailUrl"`
	Downloads    int      `json:"downloads"`
	CreatedAt    string   `json:"createdAt"`
	Tags         []string `json:"tags"`
	Author       struct {
		Name string `json:"name"`
	} `json:"author"`
	PageURL string `json:"pageUrl"`
}

type readerBackdropResponse struct {
	Images      []readerBackdropImage `json:"images"`
	Total       int                   `json:"total"`
	TotalPages  int                   `json:"totalPages"`
	CurrentPage int                   `json:"currentPage"`
	// A collection's images come with their own count and pages.
	ImagesTotal      int `json:"imagesTotal"`
	ImagesTotalPages int `json:"imagesTotalPages"`
	ImagesPage       int `json:"imagesPage"`
}

type ReaderBackdropTag struct {
	Name       string `json:"name"`
	ImageCount int    `json:"imageCount"`
}

type ReaderBackdropCollection struct {
	ID         string   `json:"id"`
	Name       string   `json:"name"`
	ImageCount int      `json:"imageCount"`
	Tags       []string `json:"tags,omitempty"`
}

const (
	readerBackdropAPIPath = "api/open/v1/"
	// ReaderBackdropMaxPage bounds the pages a client may ask for. The API
	// documents pages 1 to 100 but serves every page it counts in totalPages.
	ReaderBackdropMaxPage = 10000
	// ReaderBackdropMaxSearch is the longest search the API takes, in characters.
	ReaderBackdropMaxSearch  = 100
	readerBackdropPageSize   = 24
	readerBackdropGroupLimit = 24
)

// readerBackdropNSFW reports an NSFW tag. The API leaves such images out of
// /images, and promises nothing for collections, so they are skipped here too.
func readerBackdropNSFW(tags []string) bool {
	for _, tag := range tags {
		if strings.EqualFold(strings.TrimSpace(tag), "nsfw") {
			return true
		}
	}
	return false
}

// FetchCatalog downloads the repo catalog, auto-detecting between ZenPM manifest.json
// and KindleForge registry.json formats.
func FetchCatalog(repoName, repoURL string, priority int, cacheDir string) ([]*CatalogEntry, error) {
	return fetchCatalog(repoName, repoURL, priority, cacheDir, fetchBytes)
}

func fetchCatalog(repoName, repoURL string, priority int, cacheDir string, fetch func(string) ([]byte, error)) ([]*CatalogEntry, error) {
	if IsReaderBackdropRepo(repoName, repoURL) {
		return fetchReaderBackdropCatalog(repoName, repoURL, priority, cacheDir)
	}
	if IsKindleForgeRepo(repoName, repoURL) {
		return fetchKindleForgeCatalog(repoName, repoURL, priority, cacheDir)
	}

	// Try ZenPM manifest.json first.
	manifestURL, err := repoMetadataURL(repoURL, "manifest.json")
	if err != nil {
		return nil, err
	}
	log.Infof("Fetching %s", manifestURL)
	data, err := fetch(manifestURL)
	if err != nil {
		if !shouldTryRegistryFallback(err) {
			return nil, fmt.Errorf("fetch %s: %w", manifestURL, err)
		}
		// Fall back to a KindleForge-compatible registry.json.
		log.Infof("manifest.json failed (%v), trying registry.json", err)
		return fetchKindleForgeCatalog(repoName, repoURL, priority, cacheDir)
	}

	// Cache raw manifest for debugging.
	os.WriteFile(filepath.Join(cacheDir, "manifest-"+repoName+".json"), data, 0644)

	// Try ZenPM format first (object with "packages" key).
	var manifest manifestJSON
	if err := json.Unmarshal(data, &manifest); err == nil && manifest.Packages != nil {
		return parseZenPMCatalog(repoName, repoURL, priority, manifest), nil
	}

	// Try KindleForge format (top-level array).
	var kfEntries []kfRegistryEntry
	if err := json.Unmarshal(data, &kfEntries); err == nil && kfEntries != nil {
		return parseKindleForgeCatalog(repoName, repoURL, priority, kfEntries), nil
	}

	return nil, fmt.Errorf("unrecognized catalog format from %s", repoName)
}

func shouldTryRegistryFallback(err error) bool {
	var requestErr *url.Error
	return !errors.As(err, &requestErr)
}

// IsKindleForgeRepo reports whether a repo is the known KindleForge registry.
func IsKindleForgeRepo(repoName, repoURL string) bool {
	return state.IsKindleForgeRepo(repoName, repoURL)
}

// IsReaderBackdropRepo reports whether a source should use ReaderBackdrop's Open API.
func IsReaderBackdropRepo(repoName, repoURL string) bool {
	return state.IsReaderBackdropRepo(repoName, repoURL)
}

func fetchReaderBackdropCatalog(repoName, repoURL string, priority int, cacheDir string) ([]*CatalogEntry, error) {
	entries, _, _, err := fetchReaderBackdropPage(repoName, repoURL, priority, cacheDir, 1, "", "", "downloads", "")
	return entries, err
}

// fetchReaderBackdropPage returns one page of images, the number of pages that
// can be asked for and the number of images that match.
func fetchReaderBackdropPage(repoName, repoURL string, priority int, cacheDir string, page int, search, tag, sortBy, collection string) ([]*CatalogEntry, int, int, error) {
	if page < 1 || page > ReaderBackdropMaxPage {
		return nil, 0, 0, fmt.Errorf("invalid ReaderBackdrop page %d", page)
	}
	if collection != "" {
		return fetchReaderBackdropCollection(repoName, repoURL, priority, cacheDir, collection, page)
	}
	fetch := func(page int) (readerBackdropResponse, error) {
		return fetchReaderBackdropImages(repoName, repoURL, cacheDir, page, search, tag, sortBy)
	}
	switch sortBy {
	case "":
		sortBy = "downloads"
	case "createdAt":
		sortBy = "newest"
	case "oldest":
		// The API has no such order: read the newest-first pages from the end.
		sortBy = "newest"
		first, err := fetch(1)
		if err != nil {
			return nil, 0, 0, err
		}
		last := first.TotalPages
		if last > 1 {
			// Ask where the end really is: a page the API does not serve
			// comes back as the last one it does.
			end, err := fetch(last)
			if err != nil {
				return nil, 0, 0, err
			}
			if served := end.CurrentPage; served > 0 && served < last {
				last = served
			}
		}
		if page > last {
			return nil, last, first.Total, nil
		}
		response, err := fetch(last - page + 1)
		if err != nil {
			return nil, 0, 0, err
		}
		return parseReaderBackdropCatalog(repoName, repoURL, priority, response.Images), last, first.Total, nil
	}
	response, err := fetch(page)
	if err != nil {
		return nil, 0, 0, err
	}
	if served := response.CurrentPage; served > 0 && served != page {
		// A page past the last one served comes back as another page: stop there.
		return nil, min(served, page-1), response.Total, nil
	}
	return parseReaderBackdropCatalog(repoName, repoURL, priority, response.Images), response.TotalPages, response.Total, nil
}

func fetchReaderBackdropImages(repoName, repoURL, cacheDir string, page int, search, tag, sortBy string) (readerBackdropResponse, error) {
	var response readerBackdropResponse
	query := "sortBy=" + url.QueryEscape(sortBy) + "&limit=" + strconv.Itoa(readerBackdropPageSize) + "&page=" + strconv.Itoa(page)
	if search = strings.TrimSpace(search); search != "" {
		query += "&search=" + url.QueryEscape(search)
	}
	if tag = strings.TrimSpace(tag); tag != "" {
		query += "&tag=" + url.QueryEscape(tag)
	}
	apiURL := joinURL(repoURL, readerBackdropAPIPath+"images")
	data, err := readerBackdropGet(cacheDir, apiURL, query, decodesAs[readerBackdropResponse])
	if err != nil {
		return response, fmt.Errorf("fetch %s?%s: %w", apiURL, query, err)
	}
	_ = os.WriteFile(filepath.Join(cacheDir, "manifest-"+repoName+".json"), data, 0644)
	if err := json.Unmarshal(data, &response); err != nil {
		return response, fmt.Errorf("parse ReaderBackdrop images from %s: %w", repoName, err)
	}
	return response, nil
}

// fetchReaderBackdropCollection returns one page of a collection's images. The
// API cannot sort them.
func fetchReaderBackdropCollection(repoName, repoURL string, priority int, cacheDir, collection string, page int) ([]*CatalogEntry, int, int, error) {
	apiURL := joinURL(repoURL, readerBackdropAPIPath+"collections/"+url.PathEscape(collection))
	query := "limit=" + strconv.Itoa(readerBackdropPageSize) + "&page=" + strconv.Itoa(page)
	data, err := readerBackdropGet(cacheDir, apiURL, query, decodesAs[readerBackdropResponse])
	if err != nil {
		return nil, 0, 0, fmt.Errorf("fetch %s?%s: %w", apiURL, query, err)
	}
	var response readerBackdropResponse
	if err := json.Unmarshal(data, &response); err != nil {
		return nil, 0, 0, fmt.Errorf("parse ReaderBackdrop collection: %w", err)
	}
	if served := response.ImagesPage; served > 0 && served != page {
		return nil, min(served, page-1), response.ImagesTotal, nil
	}
	return parseReaderBackdropCatalog(repoName, repoURL, priority, response.Images),
		max(1, response.ImagesTotalPages), response.ImagesTotal, nil
}

// fetchReaderBackdropTags returns one page of tags and the number of pages:
// the most used first when sortBy is "popular", otherwise alphabetically.
func fetchReaderBackdropTags(repoURL, cacheDir string, page int, search, sortBy string) ([]ReaderBackdropTag, int, error) {
	type tagsResponse struct {
		Tags       []ReaderBackdropTag `json:"tags"`
		TotalPages int                 `json:"totalPages"`
	}
	query := "limit=" + strconv.Itoa(readerBackdropGroupLimit) + "&page=" + strconv.Itoa(page)
	if sortBy == "popular" {
		query += "&sortBy=popular"
	}
	if search = strings.TrimSpace(search); search != "" {
		query += "&search=" + url.QueryEscape(search)
	}
	data, err := readerBackdropGet(cacheDir, joinURL(repoURL, readerBackdropAPIPath+"tags"), query, decodesAs[tagsResponse])
	if err != nil {
		return nil, 0, err
	}
	var response tagsResponse
	if err := json.Unmarshal(data, &response); err != nil {
		return nil, 0, fmt.Errorf("parse ReaderBackdrop tags: %w", err)
	}
	tags := make([]ReaderBackdropTag, 0, len(response.Tags))
	for _, tag := range response.Tags {
		if name := strings.TrimSpace(tag.Name); name != "" && !readerBackdropNSFW([]string{name}) {
			tags = append(tags, tag)
		}
	}
	return tags, response.TotalPages, nil
}

// fetchReaderBackdropCollections returns one page of collections and the
// number of pages: the most liked or followed first when sortBy says so,
// otherwise the newest.
func fetchReaderBackdropCollections(repoURL, cacheDir string, page int, search, sortBy string) ([]ReaderBackdropCollection, int, error) {
	type collectionsResponse struct {
		Collections []ReaderBackdropCollection `json:"collections"`
		TotalPages  int                        `json:"totalPages"`
	}
	query := "limit=" + strconv.Itoa(readerBackdropGroupLimit) + "&page=" + strconv.Itoa(page)
	if sortBy == "likes" || sortBy == "follows" {
		query += "&sortBy=" + sortBy
	}
	if search = strings.TrimSpace(search); search != "" {
		query += "&search=" + url.QueryEscape(search)
	}
	data, err := readerBackdropGet(cacheDir, joinURL(repoURL, readerBackdropAPIPath+"collections"), query, decodesAs[collectionsResponse])
	if err != nil {
		return nil, 0, err
	}
	var response collectionsResponse
	if err := json.Unmarshal(data, &response); err != nil {
		return nil, 0, fmt.Errorf("parse ReaderBackdrop collections: %w", err)
	}
	collections := make([]ReaderBackdropCollection, 0, len(response.Collections))
	for _, collection := range response.Collections {
		if collection.ID != "" && !strings.ContainsAny(collection.ID, "/\\") && !readerBackdropNSFW(collection.Tags) {
			collections = append(collections, collection)
		}
	}
	return collections, response.TotalPages, nil
}

func parseReaderBackdropCatalog(repoName, repoURL string, priority int, images []readerBackdropImage) []*CatalogEntry {
	entries := make([]*CatalogEntry, 0, len(images))
	for _, image := range images {
		image.ID = strings.TrimSpace(image.ID)
		if image.ID == "" || strings.ContainsAny(image.ID, "/\\") || readerBackdropNSFW(image.Tags) {
			continue
		}
		packageID := "readerbackdrop-" + image.ID
		name := strings.TrimSpace(image.Title)
		assetName := strings.NewReplacer("/", "-", "\\", "-").Replace(name)
		if assetName == "" || assetName == "." || assetName == ".." || strings.ContainsRune(assetName, 0) {
			assetName = packageID
		}
		imageURL := strings.TrimSpace(image.ImageURL)
		assetsJSON, _ := json.Marshal([]map[string]string{{
			"arch": "any", "asset": assetName, "url": imageURL,
		}})
		tags := make([]string, 0, len(image.Tags)+1)
		category := "screensavers"
		for _, tag := range image.Tags {
			if name := strings.TrimSpace(tag); name != "" {
				tags = append(tags, name)
				if strings.EqualFold(name, "zen-wallpaper") {
					category = "wallpapers"
				}
			}
		}
		if device := strings.TrimSpace(image.Device); device != "" {
			tags = append(tags, device)
		}
		stars := ""
		if image.Downloads > 0 {
			stars = strconv.Itoa(image.Downloads)
		}
		iconURL := strings.TrimSpace(image.ThumbnailURL)
		if iconURL == "" {
			iconURL = imageURL
		}
		entries = append(entries, &CatalogEntry{
			Repo: repoName, Priority: priority,
			ID: packageID, Name: name,
			Description: strings.TrimSpace(image.Description), Author: strings.TrimSpace(image.Author.Name),
			Platforms: []string{"koreader"}, Category: category, Tags: tags,
			IconURL: iconURL, Images: []string{imageURL},
			RepoIconURL: joinURL(repoURL, "images/logosvg.svg"),
			Source:      strings.TrimSpace(image.PageURL),
			SourceAsset: packageID, Assets: string(assetsJSON),
			Stars: stars, PublishedAt: strings.TrimSpace(image.CreatedAt),
		})
	}
	return entries
}

// parseZenPMCatalog converts the ZenPM manifest.json format to CatalogEntry list.
func parseZenPMCatalog(repoName, repoURL string, priority int, manifest manifestJSON) []*CatalogEntry {
	repoIcon := joinURL(repoURL, "favicon.svg")
	if manifest.Repo.IconURL != "" {
		resolvedRepoIcon := resolveURL(repoURL, manifest.Repo.IconURL)
		if !isFaviconURL(resolvedRepoIcon) {
			repoIcon = resolvedRepoIcon
		}
	}
	var entries []*CatalogEntry
	for _, p := range manifest.Packages {
		iconURL := p.IconURL
		if iconURL != "" {
			iconURL = resolveURL(repoURL, iconURL)
		}
		images := resolveURLList(repoURL, appendURLLists([]string{p.ImageURL}, p.Images, p.Screenshots))
		featuredImage := ""
		if p.FeaturedImage != "" {
			featuredImage = resolveURL(repoURL, p.FeaturedImage)
		}
		source := resolveURL(repoURL, p.Source)
		entry := &CatalogEntry{
			Repo:                  repoName,
			Priority:              priority,
			ID:                    p.ID,
			Name:                  p.Name,
			Version:               p.Version,
			Description:           p.Description,
			Author:                p.Author,
			Platforms:             p.Platforms,
			IncompatiblePlatforms: p.IncompatiblePlatforms,
			Deps:                  p.Dependencies,
			Conflicts:             p.Conflicts,
			InstallURL:            packageScriptURL(repoURL, p.ID, p.Platforms, p.InstallURL, "install.sh"),
			UninstallURL:          packageScriptURL(repoURL, p.ID, p.Platforms, p.UninstallURL, "uninstall.sh"),
			Size:                  p.Size,
			IconURL:               iconURL,
			RepoIconURL:           repoIcon,
			Images:                images,
			Featured:              p.Featured,
			FeaturedImage:         featuredImage,
			FeaturedOrder:         p.FeaturedOrder,
			Category:              p.Category,
			Source:                source,
			SourceAsset:           p.SourceAsset,
			SourceAssetAliases:    p.SourceAssetAliases,
			SourceType:            p.SourceType,
			SourceURL:             resolveURL(repoURL, p.SourceURL),
			ReadmeURL:             resolveURL(repoURL, p.ReadmeURL),
			VersionsURL:           resolveURL(repoURL, strings.TrimSpace(p.VersionsURL)),
			ReleaseNotesURL:       resolveURL(repoURL, p.ReleaseNotesURL),
			PrereleaseNotesURL:    resolveURL(repoURL, p.PrereleaseNotesURL),
			PrereleaseVersion:     strings.TrimSpace(p.PrereleaseVersion),
			AlphaVersion:          strings.TrimSpace(p.AlphaVersion),
			PublishedAt:           strings.TrimSpace(p.PublishedAt),
			Stars:                 strings.TrimSpace(p.Stars),
			Assets:                resolveAssetURLs(repoURL, p.Assets),
			Constraints:           compactJSONField(p.Constraints),
			PluginModule:          strings.TrimSpace(p.PluginModule),
			PluginModuleAliases:   p.PluginModuleAliases,
		}
		entry.ensurePluginModule()
		entries = append(entries, entry)
	}
	return entries
}

// packageScriptURL fills in the conventional ZenLabs Kindle package scripts
// directory when a manifest omits an explicit script URL.
func packageScriptURL(repoURL, packageID string, platforms []string, configuredURL, script string) string {
	if strings.TrimSpace(configuredURL) != "" {
		return resolveURL(repoURL, configuredURL)
	}
	if packageID == "" {
		return ""
	}
	for _, platform := range platforms {
		if normalizePlatform(platform) == "kindle" {
			return joinURL(repoURL, "packages/kindle/"+url.PathEscape(packageID)+"/scripts/"+script)
		}
	}
	return ""
}

func compactJSONField(value json.RawMessage) string {
	trimmed := bytes.TrimSpace(value)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return ""
	}
	var out bytes.Buffer
	if err := json.Compact(&out, trimmed); err != nil {
		return string(trimmed)
	}
	return out.String()
}

func resolveAssetURLs(repoURL string, value json.RawMessage) string {
	value = bytes.TrimSpace(value)
	if len(value) == 0 || bytes.Equal(value, []byte("null")) {
		return ""
	}
	var assets []map[string]interface{}
	if err := json.Unmarshal(value, &assets); err != nil {
		return compactJSONField(value)
	}
	for _, asset := range assets {
		if url, ok := asset["url"].(string); ok && url != "" {
			asset["url"] = resolveURL(repoURL, url)
		}
	}
	encoded, err := json.Marshal(assets)
	if err != nil {
		return compactJSONField(value)
	}
	return string(encoded)
}

// parseKindleForgeCatalog converts the KindleForge registry.json flat array to CatalogEntry list.
func parseKindleForgeCatalog(repoName, repoURL string, priority int, entries []kfRegistryEntry) []*CatalogEntry {
	repoIcon := joinURL(repoURL, "favicon.svg")
	var result []*CatalogEntry
	for _, e := range entries {
		if e.URI == "" {
			continue
		}
		result = append(result, &CatalogEntry{
			Repo:         repoName,
			Priority:     priority,
			ID:           e.URI,
			Name:         e.Name,
			Version:      "0.0.0", // KindleForge registry has no version field
			Description:  e.Description,
			Author:       e.Author,
			Tags:         e.Tags,
			Platforms:    []string{"kindle"}, // KindleForge is Kindle-only
			Deps:         e.Dependencies,
			InstallURL:   resolveURL(repoURL, e.URI+"/install.sh"),
			UninstallURL: resolveURL(repoURL, e.URI+"/uninstall.sh"),
			Size:         "",
			IconURL:      repoIcon,
			RepoIconURL:  repoIcon,
			Category:     kindleForgeCategory(e.Tags),
		})
	}
	return result
}

func kindleForgeCategory(tags []string) string {
	for _, tag := range tags {
		if category := categoryFromTag(tag); category != "" {
			return category
		}
	}
	return ""
}

func categoryFromTag(tag string) string {
	tag = strings.ToLower(strings.TrimSpace(tag))
	tag = strings.ReplaceAll(tag, "-", "")
	tag = strings.ReplaceAll(tag, "_", "")
	tag = strings.ReplaceAll(tag, " ", "")
	switch tag {
	case "game", "games":
		return "games"
	case "media", "audio", "music", "video", "image", "images", "photo", "photos", "comic", "comics":
		return "media"
	case "productivity", "reader", "read", "book", "books", "notes", "note", "office", "writing", "write":
		return "productivity"
	case "utility", "utilities", "tool", "tools", "system", "network", "internet", "browser", "font", "fonts":
		return "utility"
	case "theme", "themes":
		return "theme"
	default:
		return ""
	}
}

func appendURLLists(first []string, rest ...[]string) []string {
	out := make([]string, 0)
	for _, value := range first {
		if value != "" {
			out = append(out, value)
		}
	}
	for _, values := range rest {
		for _, value := range values {
			if value != "" {
				out = append(out, value)
			}
		}
	}
	return out
}

func resolveURLList(base string, values []string) []string {
	if len(values) == 0 {
		return nil
	}
	out := make([]string, 0, len(values))
	for _, value := range values {
		if value != "" {
			out = append(out, resolveURL(base, value))
		}
	}
	return out
}

// fetchKindleForgeCatalog fetches registry.json from the repo URL.
func fetchKindleForgeCatalog(repoName, repoURL string, priority int, cacheDir string) ([]*CatalogEntry, error) {
	regURL, err := repoMetadataURL(repoURL, "registry.json")
	if err != nil {
		return nil, err
	}
	log.Infof("Fetching registry for repo %s: %s", repoName, regURL)
	data, err := fetchBytes(regURL)
	if err != nil {
		return nil, fmt.Errorf("fetch %s: %w", regURL, err)
	}

	os.WriteFile(filepath.Join(cacheDir, "manifest-"+repoName+".json"), data, 0644)

	var entries []kfRegistryEntry
	if err := json.Unmarshal(data, &entries); err != nil {
		return nil, fmt.Errorf("parse registry.json from %s: %w", repoName, err)
	}
	log.Infof("Registry %s: %d packages", repoName, len(entries))
	return parseKindleForgeCatalog(repoName, repoURL, priority, entries), nil
}
func MergeCatalogs(all []*CatalogEntry) []*CatalogEntry {
	sort.SliceStable(all, func(i, j int) bool {
		if all[i].Priority != all[j].Priority {
			return all[i].Priority < all[j].Priority
		}
		return all[i].Name < all[j].Name
	})
	seen := make(map[string]bool, len(all))
	var out []*CatalogEntry
	for _, e := range all {
		if !seen[e.ID] {
			seen[e.ID] = true
			out = append(out, e)
		}
	}
	return out
}

// WriteMergedCatalog persists the merged catalog to disk.
func WriteMergedCatalog(path string, entries []*CatalogEntry) error {
	var sb strings.Builder
	for _, e := range entries {
		sb.WriteString(e.serialize())
		sb.WriteByte('\n')
	}
	return os.WriteFile(path, []byte(sb.String()), 0644)
}

// ReadMergedCatalog loads a previously written merged catalog.
func ReadMergedCatalog(path string) ([]*CatalogEntry, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var entries []*CatalogEntry
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		if line == "" {
			continue
		}
		e, err := parseCatalogLine(line)
		if err != nil {
			continue // skip malformed lines
		}
		entries = append(entries, e)
	}
	return entries, nil
}

// FilterByPlatform returns entries whose required platforms are all present in
// the given comma-separated platform capability filter.
// An empty platform string returns all entries.
func FilterByPlatform(entries []*CatalogEntry, platform string) []*CatalogEntry {
	if platform == "" {
		return entries
	}
	platforms := parsePlatformFilter(platform)
	if len(platforms) == 0 {
		return entries
	}
	var out []*CatalogEntry
	for _, e := range entries {
		if e.CompatibleWith(platforms) {
			out = append(out, e)
		}
	}
	return out
}

func parsePlatformFilter(platform string) map[string]bool {
	platforms := make(map[string]bool)
	for _, value := range strings.Split(platform, ",") {
		value = normalizePlatform(value)
		if value != "" {
			platforms[value] = true
		}
	}
	return platforms
}

func normalizePlatform(platform string) string {
	platform = strings.ToLower(strings.TrimSpace(platform))
	if platform == "kindleforge" {
		return "kindle"
	}
	return platform
}

// FetchBytes downloads or reads (file://) a URL and returns raw bytes.
func FetchBytes(url string) ([]byte, error) {
	return fetchBytesWithTimeout(url, packageFetchTimeout)
}

// DownloadProgress receives how many bytes of a download have been written
// and its expected size, which is -1 when the server did not give one. A
// retry starts the count again from zero.
type DownloadProgress func(done, total int64)

type downloadProgressKey struct{}

// WithDownloadProgress returns a context under which FetchToFileContext
// reports each download's progress to progress.
func WithDownloadProgress(ctx context.Context, progress DownloadProgress) context.Context {
	return context.WithValue(ctx, downloadProgressKey{}, progress)
}

func downloadProgressFrom(ctx context.Context) DownloadProgress {
	progress, _ := ctx.Value(downloadProgressKey{}).(DownloadProgress)
	return progress
}

// progressWriter counts the bytes written through it.
type progressWriter struct {
	w        io.Writer
	progress DownloadProgress
	done     int64
	total    int64
}

// newProgressWriter wraps w when ctx carries a DownloadProgress.
func newProgressWriter(ctx context.Context, w io.Writer) io.Writer {
	progress := downloadProgressFrom(ctx)
	if progress == nil {
		return w
	}
	progress(0, -1)
	return &progressWriter{w: w, progress: progress, total: -1}
}

func (p *progressWriter) Write(data []byte) (int, error) {
	n, err := p.w.Write(data)
	p.done += int64(n)
	p.progress(p.done, p.total)
	return n, err
}

// setTotal records the size announced before the body is copied.
func (p *progressWriter) setTotal(total int64) {
	if total < 0 {
		total = -1
	}
	p.total = total
	p.progress(p.done, p.total)
}

// FetchToFile streams a package asset into file without holding it in memory.
func FetchToFile(rawURL string, file *os.File) error {
	return FetchToFileContext(context.Background(), rawURL, file)
}

// FetchToFileContext is FetchToFile that stops when ctx is cancelled: the
// request is aborted, no retry is made, and ctx's error is returned unwrapped.
func FetchToFileContext(ctx context.Context, rawURL string, file *os.File) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if strings.HasPrefix(rawURL, "file://") {
		source, err := os.Open(strings.TrimPrefix(rawURL, "file://"))
		if err != nil {
			return err
		}
		defer source.Close()
		dst := newProgressWriter(ctx, file)
		if counter, ok := dst.(*progressWriter); ok {
			if info, err := source.Stat(); err == nil {
				counter.setTotal(info.Size())
			}
		}
		buf := make([]byte, 32*1024)
		for {
			if err := ctx.Err(); err != nil {
				return err
			}
			n, readErr := source.Read(buf)
			if n > 0 {
				if _, err := dst.Write(buf[:n]); err != nil {
					return err
				}
			}
			if readErr == io.EOF {
				return ctx.Err()
			}
			if readErr != nil {
				return readErr
			}
		}
	}
	client, err := fetchClient(rawURL, packageFetchTimeout)
	if err != nil {
		return err
	}
	return fetchToFileHTTP(ctx, rawURL, file, client)
}

func fetchToFileHTTP(ctx context.Context, rawURL string, file *os.File, client *http.Client) error {
	for attempt := 1; attempt <= packageDownloadAttempts; attempt++ {
		if err := file.Truncate(0); err != nil {
			return err
		}
		if _, err := file.Seek(0, io.SeekStart); err != nil {
			return err
		}
		retry, err := fetchHTTPOnceContext(ctx, rawURL, client, newProgressWriter(ctx, file))
		if err == nil {
			return nil
		}
		if ctxErr := ctx.Err(); ctxErr != nil {
			return ctxErr
		}
		err = addDNSHint(addTLSClockHint(err, time.Now()))
		if !retry || attempt == packageDownloadAttempts {
			return err
		}
		log.Warnf("Package fetch attempt %d/%d failed; retrying: %v", attempt, packageDownloadAttempts, err)
		wait := time.NewTimer(max(time.Duration(attempt)*packageDownloadRetryDelay, retryAfter(err)))
		select {
		case <-ctx.Done():
			wait.Stop()
			return ctx.Err()
		case <-wait.C:
		}
	}
	return nil
}

func fetchBytes(url string) ([]byte, error) {
	return fetchBytesWithTimeout(url, repositoryFetchTimeout)
}

func fetchBytesWithTimeout(rawURL string, timeout time.Duration, query ...string) ([]byte, error) {
	return fetchBytesContext(context.Background(), rawURL, timeout, query...)
}

func fetchBytesContext(ctx context.Context, rawURL string, timeout time.Duration, query ...string) ([]byte, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if strings.HasPrefix(rawURL, "file://") {
		return os.ReadFile(strings.TrimPrefix(rawURL, "file://"))
	}
	client, err := fetchClient(rawURL, timeout)
	if err != nil {
		return nil, err
	}
	return fetchHTTPBytesContext(ctx, rawURL, client, packageFetchAttempts, query...)
}

// Keep a separate connection pool for public requests. A proxy would resolve
// the destination itself, beyond the reach of the dialer's address check.
var publicRepoTransport = sync.OnceValue(func() *http.Transport {
	transport := cabundle.Client(repositoryFetchTimeout).Transport.(*http.Transport).Clone()
	transport.Proxy = nil
	dialer := &net.Dialer{
		Timeout:   30 * time.Second,
		KeepAlive: 30 * time.Second,
		Control: func(_, address string, _ syscall.RawConn) error {
			// Control runs after DNS resolution, before each actual connect.
			host, _, err := net.SplitHostPort(address)
			if err != nil || !publicRepoIP(net.ParseIP(host)) {
				return fmt.Errorf("refusing non-public repository address %q", address)
			}
			return nil
		},
	}
	transport.DialContext = dialer.DialContext
	return transport
})

func fetchClient(rawURL string, timeout time.Duration) (*http.Client, error) {
	target, err := parseRepoHTTPURL(rawURL, true)
	if err != nil {
		return nil, err
	}
	client := cabundle.Client(timeout)
	if localRepoURL(target) {
		client.CheckRedirect = func(request *http.Request, via []*http.Request) error {
			if len(via) >= 10 || request.URL.Scheme != target.Scheme || request.URL.Host != target.Host || request.URL.User != nil {
				return fmt.Errorf("refusing local repository redirect")
			}
			return nil
		}
		return client, nil
	}
	client.Transport = publicRepoTransport()
	client.CheckRedirect = func(request *http.Request, via []*http.Request) error {
		if len(via) >= 10 {
			return fmt.Errorf("stopped after 10 redirects")
		}
		if via[len(via)-1].URL.Scheme == "https" && request.URL.Scheme != "https" {
			return fmt.Errorf("refusing HTTPS downgrade")
		}
		return ValidatePublicRepoURL(request.URL.String())
	}
	return client, nil
}

// ParsePublicRepoURL is the boundary for browser-provided repository URLs.
// This excludes the development repository even in a local build.
func ParsePublicRepoURL(rawURL string) (*url.URL, error) {
	return parseRepoHTTPURL(rawURL, false)
}

func localRepoURL(target *url.URL) bool {
	// httptest servers use ephemeral ports on numeric loopback addresses.
	if testing.Testing() && net.ParseIP(target.Hostname()).IsLoopback() {
		return true
	}
	// Only build.sh --dev --local sets this link-time default. Runtime
	// configuration and saved repository URLs cannot enable local requests.
	return state.DefaultZenLabsRepoURL == "http://localhost:8000" &&
		target.Scheme == "http" && target.Host == "localhost:8000"
}

// Require an explicit HTTP(S) origin with nonempty host labels or a bracketed
// IP literal. Leave paths and queries to net/url so signed URLs stay intact.
// URL.String percent-encodes non-ASCII hostnames when a URL is saved.
const (
	repoHostLabel = `[\pL\pM\pN_%-]+`
	repoHostName  = repoHostLabel + `(?:\.` + repoHostLabel + `)*\.?`
)

var repoHTTPOrigin = regexp.MustCompile(`(?i)^https?://(?:` + repoHostName + `|\[[0-9a-f:.]+\])(?::[0-9]+)?(?:[/?]|$)`)
var errInvalidRepoURL = errors.New("repository URL must be a public HTTP(S) address")

func parseRepoHTTPURL(rawURL string, allowLocalRepo bool) (*url.URL, error) {
	if !repoHTTPOrigin.MatchString(rawURL) {
		return nil, errInvalidRepoURL
	}
	target, err := url.Parse(rawURL)
	if err != nil || (target.Scheme != "http" && target.Scheme != "https") ||
		target.User != nil || target.Fragment != "" ||
		!(publicRepoHost(target.Hostname()) || allowLocalRepo && localRepoURL(target)) {
		return nil, errInvalidRepoURL
	}
	if port := target.Port(); port != "" {
		if n, err := strconv.ParseUint(port, 10, 16); err != nil || n == 0 {
			return nil, fmt.Errorf("repository URL port must be between 1 and 65535")
		}
	}
	return target, nil
}

func ValidatePublicRepoURL(rawURL string) error {
	_, err := ParsePublicRepoURL(rawURL)
	return err
}

func publicRepoHost(host string) bool {
	host = strings.TrimSuffix(strings.ToLower(host), ".")
	if host == "" || strings.Contains(host, "%") || host == "localhost" || strings.HasSuffix(host, ".localhost") ||
		strings.HasSuffix(host, ".local") || strings.HasSuffix(host, ".internal") {
		return false
	}
	if ip := net.ParseIP(host); ip != nil {
		return publicRepoIP(ip)
	}
	// Reject malformed literals and single-label names resolved by local search domains.
	return !strings.Contains(host, ":") && strings.Contains(host, ".") && strings.Trim(host, "0123456789.") != ""
}

func publicRepoIP(ip net.IP) bool {
	if v4 := ip.To4(); v4 != nil {
		// Exclude this network, carrier-grade NAT and reserved addresses.
		if v4[0] == 0 || (v4[0] == 100 && v4[1]&0xc0 == 64) || v4[0] >= 240 {
			return false
		}
	}
	return ip.IsGlobalUnicast() && !ip.IsPrivate()
}

func fetchHTTPBytes(url string, client *http.Client, attempts int, query ...string) ([]byte, error) {
	return fetchHTTPBytesContext(context.Background(), url, client, attempts, query...)
}

func fetchHTTPBytesContext(ctx context.Context, url string, client *http.Client, attempts int, query ...string) ([]byte, error) {
	var lastErr error
	for attempt := 1; attempt <= attempts; attempt++ {
		var data bytes.Buffer
		retry, err := fetchHTTPOnceContext(ctx, url, client, &data, query...)
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if err == nil {
			return data.Bytes(), nil
		}
		lastErr = addDNSHint(addTLSClockHint(err, time.Now()))
		if !retry || attempt == attempts {
			return nil, lastErr
		}
		log.Warnf("Package fetch attempt %d/%d failed; retrying: %v", attempt, attempts, lastErr)
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(max(time.Duration(attempt)*packageFetchRetryDelay, retryAfter(lastErr))):
		}
	}
	return nil, lastErr
}

func fetchHTTPOnceContext(ctx context.Context, url string, client *http.Client, dst io.Writer, query ...string) (bool, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return false, err
	}
	if len(query) != 0 {
		req.URL.RawQuery = query[0]
	}
	setFetchHeaders(req)
	resp, err := client.Do(req)
	if err != nil {
		return retryableFetchError(err), err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		err := httpdiag.ResponseError(resp)
		resp.Body.Close()
		log.Warn(err.Error())
		return retryableStatus(resp.StatusCode, retryAfter(err)), err
	}
	if counter, ok := dst.(*progressWriter); ok {
		counter.setTotal(resp.ContentLength)
	}
	_, err = io.Copy(dst, resp.Body)
	resp.Body.Close()
	if err != nil {
		return retryableFetchError(err), err
	}
	return false, nil
}

func setFetchHeaders(req *http.Request) {
	req.Header.Set("Accept", "application/json, text/plain, */*")
	req.Header.Set("User-Agent", httpdiag.UserAgent)
}

// retryableStatus honours the server's Retry-After: a short wait is retried
// after it, a long one is not retried. A 429 that names no wait is not retried
// either, since asking again at once is what it objects to.
func retryableStatus(status int, wait time.Duration) bool {
	if wait > 0 {
		return wait <= maxRetryAfterWait
	}
	return status == http.StatusRequestTimeout || (status >= 500 && status < 600)
}

// retryAfter is the wait a failed response asked for, or zero.
func retryAfter(err error) time.Duration {
	var status *httpdiag.StatusError
	if errors.As(err, &status) {
		return status.RetryAfter
	}
	return 0
}

func retryableFetchError(err error) bool {
	var netErr net.Error
	return errors.As(err, &netErr) && (netErr.Timeout() || netErr.Temporary()) ||
		errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.ECONNABORTED) ||
		errors.Is(err, syscall.ENETUNREACH) || errors.Is(err, syscall.EHOSTUNREACH) ||
		errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF)
}

func addTLSClockHint(err error, now time.Time) error {
	var certErr x509.CertificateInvalidError
	if !errors.As(err, &certErr) || certErr.Reason != x509.Expired || certErr.Cert == nil || !now.Before(certErr.Cert.NotBefore) {
		return err
	}
	return fmt.Errorf(
		"device clock appears incorrect (device time %s is before certificate validity %s); sync the device date and time: %w",
		now.UTC().Format(time.RFC3339),
		certErr.Cert.NotBefore.UTC().Format(time.RFC3339),
		err,
	)
}

func addDNSHint(err error) error {
	var dnsErr *net.DNSError
	if !errors.As(err, &dnsErr) || !(dnsErr.IsTimeout || dnsErr.IsTemporary) {
		return err
	}
	return fmt.Errorf("could not look up %s; check the network connection and DNS settings, then try again: %w", dnsErr.Name, err)
}

// Verification and refresh must request the same path, even when the
// repository URL carries a query. Local file URLs use literal filesystem paths.
func repoMetadataURL(base, filename string) (string, error) {
	if strings.HasPrefix(base, "file://") {
		return joinURL(base, filename), nil
	}
	target, err := parseRepoHTTPURL(base, true)
	if err != nil {
		return "", err
	}
	return target.JoinPath(filename).String(), nil
}

func joinURL(base, path string) string {
	return strings.TrimRight(base, "/") + "/" + strings.TrimLeft(path, "/")
}

func resolveURL(base, rel string) string {
	if rel == "" {
		return ""
	}
	if strings.HasPrefix(rel, "http://") || strings.HasPrefix(rel, "https://") || strings.HasPrefix(rel, "file://") {
		return rel
	}
	return joinURL(base, rel)
}

// KnownPubKeyURL is the URL where the ZenLabs Ed25519 public key is hosted.
const KnownPubKeyURL = "https://repo.zen-labs.org/zenpm-key.pub"

var (
	knownRepoPubKey     ed25519.PublicKey
	knownRepoPubKeyOnce sync.Once
)

// KnownRepoPubKey fetches and returns the Ed25519 public key from KnownPubKeyURL.
// Supports PEM and raw hex formats. Cached after first successful fetch.
func KnownRepoPubKey() ed25519.PublicKey {
	knownRepoPubKeyOnce.Do(func() {
		data, err := fetchBytes(KnownPubKeyURL)
		if err != nil {
			log.Warnf("KnownRepoPubKey: fetch %s failed: %v", KnownPubKeyURL, err)
			return
		}
		// Try PEM format first.
		if key := parsePEMPubKey(string(data)); key != nil {
			knownRepoPubKey = key
			log.Infof("KnownRepoPubKey: loaded key from %s (PEM)", KnownPubKeyURL)
			return
		}
		// Try raw hex.
		trimmed := strings.TrimSpace(string(data))
		if b, err := hex.DecodeString(trimmed); err == nil && len(b) == ed25519.PublicKeySize {
			knownRepoPubKey = ed25519.PublicKey(b)
			log.Infof("KnownRepoPubKey: loaded key from %s (hex)", KnownPubKeyURL)
			return
		}
		log.Warnf("KnownRepoPubKey: unrecognized key format from %s", KnownPubKeyURL)
	})
	return knownRepoPubKey
}

func parsePEMPubKey(pemData string) ed25519.PublicKey {
	block, _ := pem.Decode([]byte(pemData))
	if block == nil {
		return nil
	}
	pub, err := x509.ParsePKIXPublicKey(block.Bytes)
	if err != nil {
		return nil
	}
	edKey, ok := pub.(ed25519.PublicKey)
	if !ok {
		return nil
	}
	return edKey
}

// VerifyRepoSignature fetches manifest.json and manifest.json.sig from repoURL and verifies
// the Ed25519 signature. Returns "signed" if valid, "warn-unsigned" otherwise.
func (m *Manager) VerifyRepoSignature(repoURL string) (string, error) {
	fetch := m.metadataFetcher(repoURL)
	pk := KnownRepoPubKey()
	if pk == nil {
		log.Warnf("VerifyRepoSignature: no public key configured")
		return "warn-unsigned", fmt.Errorf("no public key configured")
	}

	manifestURL, err := repoMetadataURL(repoURL, "manifest.json")
	if err != nil {
		return "warn-unsigned", err
	}
	sigURL, err := repoMetadataURL(repoURL, "manifest.json.sig")
	if err != nil {
		return "warn-unsigned", err
	}

	manifestData, err := fetch(manifestURL)
	if err != nil {
		log.Infof("VerifyRepoSignature: fetch manifest.json failed: %v", err)
		return "warn-unsigned", fmt.Errorf("fetch manifest.json: %w", err)
	}
	log.Infof("VerifyRepoSignature: fetched manifest.json (%d bytes)", len(manifestData))

	sigHex, err := fetch(sigURL)
	if err != nil {
		log.Infof("VerifyRepoSignature: no manifest.json.sig: %v", err)
		return "warn-unsigned", fmt.Errorf("no manifest.json.sig: %w", err)
	}
	log.Infof("VerifyRepoSignature: fetched manifest.json.sig (%d bytes)", len(sigHex))

	// The .sig file may be raw binary (64-byte Ed25519 signature) or hex-encoded.
	// Try raw binary first — it's the standard openssl pkeyutl output.
	var sig []byte
	raw := sigHex
	// Trim trailing newline that some editors add to binary files.
	if len(raw) > 0 && raw[len(raw)-1] == '\n' {
		raw = raw[:len(raw)-1]
	}
	if len(raw) == ed25519.SignatureSize {
		sig = raw
		log.Infof("VerifyRepoSignature: using raw binary signature")
	} else {
		// Fall back to hex-encoded.
		sigStr := strings.TrimSpace(string(sigHex))
		var err error
		sig, err = hex.DecodeString(sigStr)
		if err != nil {
			preview := sigStr
			if len(preview) > 40 {
				preview = preview[:40]
			}
			log.Warnf("VerifyRepoSignature: invalid sig (len=%d preview=%q): %v", len(sigStr), preview, err)
			return "warn-unsigned", fmt.Errorf("invalid signature: %w", err)
		}
		log.Infof("VerifyRepoSignature: using hex-encoded signature")
	}

	if len(sig) != ed25519.SignatureSize {
		log.Warnf("VerifyRepoSignature: sig wrong size: got %d, want %d", len(sig), ed25519.SignatureSize)
		return "warn-unsigned", fmt.Errorf("sig wrong size: %d", len(sig))
	}

	if !ed25519.Verify(pk, manifestData, sig) {
		log.Warnf("VerifyRepoSignature: signature verification failed (manifest=%d bytes, sig=%d bytes, pubkey=%d bytes)", len(manifestData), len(sig), len(pk))
		return "warn-unsigned", fmt.Errorf("signature verification failed")
	}

	log.Infof("VerifyRepoSignature: signature valid")
	return "signed", nil
}

// CheckRepoURLSafety verifies the repo URL uses HTTPS. Returns a warning message
// for plain-HTTP URLs (excluding localhost and file://), or empty string if safe.
func CheckRepoURLSafety(repoURL string) string {
	if strings.HasPrefix(repoURL, "https://") || strings.HasPrefix(repoURL, "file://") {
		return ""
	}
	if strings.HasPrefix(repoURL, "http://") {
		u, err := url.Parse(repoURL)
		if err != nil {
			return "cannot parse repo URL"
		}
		host := u.Hostname()
		if host == "127.0.0.1" || host == "localhost" || host == "::1" {
			return ""
		}
		return "repo URL uses plain HTTP — consider using HTTPS for security"
	}
	return ""
}
