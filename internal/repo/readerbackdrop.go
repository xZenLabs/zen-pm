package repo

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/xZenLabs/zen-pm/internal/httpdiag"
	"github.com/xZenLabs/zen-pm/internal/log"
)

const (
	// A ReaderBackdrop API response is reused this long before asking again, so
	// refreshes and browsing do not pull the same listing over and over.
	readerBackdropCacheTTL = 24 * time.Hour
	// Older responses are only a fallback while the site is unavailable.
	readerBackdropCacheMaxAge   = 7 * 24 * time.Hour
	readerBackdropCacheMaxFiles = 200
	// Wait used for a 429 that carries no Retry-After; doubled while it repeats.
	readerBackdropDefaultRetryAfter = 5 * time.Minute
	readerBackdropMaxRetryAfter     = 24 * time.Hour
)

// RateLimitedError reports that a source asked clients to wait.
type RateLimitedError struct {
	Source string
	Until  time.Time
}

func (e *RateLimitedError) Error() string {
	return fmt.Sprintf("%s is limiting requests; try again in %s", e.Source, waitText(e.RetryAfter()))
}

// RetryAfter is how long is left to wait, never less than a second.
func (e *RateLimitedError) RetryAfter() time.Duration {
	return max(time.Until(e.Until), time.Second)
}

func waitText(wait time.Duration) string {
	plural := func(count int, unit string) string {
		if count == 1 {
			return "1 " + unit
		}
		return strconv.Itoa(count) + " " + unit + "s"
	}
	if wait < time.Minute {
		return plural(int((wait+time.Second-1)/time.Second), "second")
	}
	if wait < time.Hour {
		return plural(int((wait+time.Minute-1)/time.Minute), "minute")
	}
	return plural(int((wait+time.Hour-1)/time.Hour), "hour")
}

// decodesAs reports whether data is JSON that decodes into a T, as the decoder
// of a ReaderBackdrop endpoint that answers with a T would accept it.
func decodesAs[T any](data []byte) bool {
	var value T
	return json.Unmarshal(data, &value) == nil
}

// readerBackdropGet returns one ReaderBackdrop API response. A response younger
// than readerBackdropCacheTTL comes from disk without a request. An older one is
// revalidated, and still served if the site is rate limiting or unreachable,
// unless it is older than readerBackdropCacheMaxAge. A new response is kept
// only if valid, the endpoint's own check of its body, accepts it.
func readerBackdropGet(cacheDir, apiURL, query string, valid func([]byte) bool) ([]byte, error) {
	return readerBackdropGetContext(context.Background(), cacheDir, apiURL, query, valid)
}

func readerBackdropGetContext(ctx context.Context, cacheDir, apiURL, query string, valid func([]byte) bool) ([]byte, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	dir := filepath.Join(cacheDir, "readerbackdrop")
	sum := sha256.Sum256([]byte(apiURL + "?" + query))
	bodyPath := filepath.Join(dir, hex.EncodeToString(sum[:16])+".json")
	retryPath := readerBackdropRetryPath(cacheDir)

	now := time.Now()
	cached, etag, modTime := readReaderBackdropCache(bodyPath)
	// stale is the cached response while it may stand in for the site. Past
	// that age it is still revalidated, but no longer served unconfirmed.
	var stale []byte
	if cached != nil {
		age := now.Sub(modTime)
		if age >= 0 && age < readerBackdropCacheTTL {
			return cached, nil
		}
		if age <= readerBackdropCacheMaxAge {
			stale = cached
		}
	}
	until, step := readRetryAfter(retryPath)
	if now.Before(until) {
		if stale != nil {
			return stale, nil
		}
		return nil, &RateLimitedError{Source: "ReaderBackdrop", Until: until}
	}

	body, newETag, notModified, err := readerBackdropRequest(ctx, apiURL, query, etag)
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	// The request can take seconds: a wait the site asks for starts now.
	now = time.Now()
	if limited := noteReaderBackdropLimit(retryPath, err, step, now); limited != nil {
		if stale != nil {
			return stale, nil
		}
		return nil, limited
	}
	if err != nil {
		// A refusal such as 403 or 404 is an answer; only an outage is covered
		// by the stale copy.
		var status *httpdiag.StatusError
		outage := !errors.As(err, &status) || status.StatusCode >= 500
		if stale != nil && outage {
			log.Warnf("ReaderBackdrop is unavailable; using its cached response: %v", err)
			return stale, nil
		}
		return nil, err
	}
	clearRetryAfter(retryPath, until, step)
	if notModified {
		_ = os.Chtimes(bodyPath, now, now)
		return cached, nil
	}
	// A captive portal or error page served as 200 must not be kept for a day,
	// nor a body its endpoint cannot decode, such as a bare JSON string.
	if valid(body) {
		writeReaderBackdropCache(dir, bodyPath, body, newETag, now)
	}
	return body, nil
}

// readerBackdropCacheMu makes a cached body and its ETag one unit within this
// process. Pages load concurrently, and a body paired with another response's
// ETag would be confirmed as current by every revalidation.
var readerBackdropCacheMu sync.Mutex

// readReaderBackdropCache returns a cached response, the ETag it came with and
// when it was last confirmed, or a nil body when there is none.
func readReaderBackdropCache(bodyPath string) (body []byte, etag string, modTime time.Time) {
	readerBackdropCacheMu.Lock()
	defer readerBackdropCacheMu.Unlock()
	info, err := os.Stat(bodyPath)
	if err != nil {
		return nil, "", time.Time{}
	}
	if body, err = os.ReadFile(bodyPath); err != nil {
		return nil, "", time.Time{}
	}
	if data, err := os.ReadFile(bodyPath + ".etag"); err == nil {
		etag = strings.TrimSpace(string(data))
	}
	return body, etag, info.ModTime()
}

func writeReaderBackdropCache(dir, bodyPath string, body []byte, etag string, now time.Time) {
	readerBackdropCacheMu.Lock()
	defer readerBackdropCacheMu.Unlock()
	if writeFileAtomic(dir, bodyPath, body) != nil {
		return
	}
	// An ETag that cannot be stored must not leave the last response's behind.
	etagPath := bodyPath + ".etag"
	if etag == "" || os.WriteFile(etagPath, []byte(etag), 0644) != nil {
		_ = os.Remove(etagPath)
	}
	pruneReaderBackdropCache(dir, now)
}

func readerBackdropRetryPath(cacheDir string) string {
	return filepath.Join(cacheDir, "readerbackdrop", "retry-after")
}

// noteReaderBackdropLimit starts the wait when err is the site limiting
// requests: a 429, or any response that names a Retry-After. Every later
// request, for the API, a thumbnail or an image, then holds off until it is over.
// It returns nil for any other error. step is the wait chosen last time, and
// now is when the response arrived, which is when the wait starts.
func noteReaderBackdropLimit(retryPath string, err error, step time.Duration, now time.Time) *RateLimitedError {
	var status *httpdiag.StatusError
	if !errors.As(err, &status) || (status.StatusCode != http.StatusTooManyRequests && status.RetryAfter <= 0) {
		return nil
	}
	wait, nextStep := status.RetryAfter, time.Duration(0)
	if wait <= 0 {
		// No Retry-After: back off further each time the limit is hit again.
		wait = readerBackdropDefaultRetryAfter
		if step > 0 {
			wait = 2 * step
		}
		nextStep = min(wait, readerBackdropMaxRetryAfter)
	}
	wait = min(wait, readerBackdropMaxRetryAfter)
	log.Warnf("ReaderBackdrop is limiting requests (HTTP %d); not asking again for %s", status.StatusCode, waitText(wait))
	writeRetryAfter(retryPath, now.Add(wait), nextStep)
	return &RateLimitedError{Source: "ReaderBackdrop", Until: now.Add(wait)}
}

// GuardReaderBackdrop runs one request for a ReaderBackdrop thumbnail or image
// under the same rate limit as its API: the request is not sent while the site
// has asked clients to wait, and a rate limit it runs into starts that wait.
func (m *Manager) GuardReaderBackdrop(request func() error) error {
	retryPath := readerBackdropRetryPath(m.st.CacheDir)
	now := time.Now()
	until, step := readRetryAfter(retryPath)
	if now.Before(until) {
		return &RateLimitedError{Source: "ReaderBackdrop", Until: until}
	}
	err := request()
	if limited := noteReaderBackdropLimit(retryPath, err, step, time.Now()); limited != nil {
		return limited
	}
	return err
}

// FetchPackageFile downloads a package asset into file. A ReaderBackdrop image
// goes through GuardReaderBackdrop.
func (m *Manager) FetchPackageFile(entry *CatalogEntry, rawURL string, file *os.File) error {
	return m.FetchPackageFileContext(context.Background(), entry, rawURL, file)
}

// FetchPackageFileContext is FetchPackageFile that stops downloading when ctx
// is cancelled.
func (m *Manager) FetchPackageFileContext(ctx context.Context, entry *CatalogEntry, rawURL string, file *os.File) error {
	if entry == nil || !IsReaderBackdropRepo(entry.Repo, "") {
		feed, err := m.entryFeed(entry)
		if err != nil {
			return err
		}
		if feed != nil {
			return fetchToFileHTTP(ctx, rawURL, file, feed.client(packageFetchTimeout))
		}
		return FetchToFileContext(ctx, rawURL, file)
	}
	imageURL, err := m.readerBackdropImageURL(ctx, rawURL)
	if err != nil {
		return err
	}
	// The address comes from the API: it must not name a file on the device.
	if !strings.HasPrefix(imageURL, "https://") && !strings.HasPrefix(imageURL, "http://") {
		return fmt.Errorf("invalid ReaderBackdrop image URL %q", imageURL)
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return m.GuardReaderBackdrop(func() error { return FetchToFileContext(ctx, imageURL, file) })
}

// readerBackdropImageURL returns where to download an image. Catalog entries
// saved before the Open API name a website endpoint, <site>/api/images/<id>/download,
// that is closed to apps: the API is asked for the address of those.
func (m *Manager) readerBackdropImageURL(ctx context.Context, rawURL string) (string, error) {
	site, rest, _ := strings.Cut(rawURL, "/api/images/")
	id, legacy := strings.CutSuffix(rest, "/download")
	if !legacy {
		return rawURL, nil
	}
	data, err := readerBackdropGetContext(ctx, m.st.CacheDir, joinURL(site, readerBackdropAPIPath+"images/"+id), "", decodesAs[readerBackdropImage])
	if err != nil {
		return "", err
	}
	var image readerBackdropImage
	if err := json.Unmarshal(data, &image); err != nil {
		return "", fmt.Errorf("parse ReaderBackdrop image %s: %w", id, err)
	}
	return strings.TrimSpace(image.ImageURL), nil
}

// readerBackdropRequest asks once: a failing site is not asked again at once.
// Only a dropped connection or timeout gets a second try.
func readerBackdropRequest(ctx context.Context, apiURL, query, etag string) (body []byte, newETag string, notModified bool, err error) {
	client, err := fetchClient(apiURL, repositoryFetchTimeout)
	if err != nil {
		return nil, "", false, err
	}
	for attempt := 1; ; attempt++ {
		body, newETag, notModified, err = readerBackdropRequestOnce(ctx, client, apiURL, query, etag)
		var status *httpdiag.StatusError
		if err == nil || errors.As(err, &status) || !retryableFetchError(err) || attempt == packageFetchAttempts {
			return body, newETag, notModified, err
		}
		log.Warnf("ReaderBackdrop request attempt %d/%d failed; retrying: %v", attempt, packageFetchAttempts, err)
		select {
		case <-ctx.Done():
			return nil, "", false, ctx.Err()
		case <-time.After(time.Duration(attempt) * packageFetchRetryDelay):
		}
	}
}

func readerBackdropRequestOnce(ctx context.Context, client *http.Client, apiURL, query, etag string) ([]byte, string, bool, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, apiURL, nil)
	if err != nil {
		return nil, "", false, err
	}
	req.URL.RawQuery = query
	setFetchHeaders(req)
	if etag != "" {
		req.Header.Set("If-None-Match", etag)
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, "", false, addDNSHint(addTLSClockHint(err, time.Now()))
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotModified && etag != "" {
		return nil, etag, true, nil
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		err := httpdiag.ResponseError(resp)
		log.Warn(err.Error())
		return nil, "", false, err
	}
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, "", false, err
	}
	return body, resp.Header.Get("ETag"), false, nil
}

// readRetryAfter returns when requests may resume and, when the site gave no
// Retry-After, the wait that was chosen, so the next one can be longer.
func readRetryAfter(path string) (until time.Time, step time.Duration) {
	data, err := os.ReadFile(path)
	if err != nil {
		return time.Time{}, 0
	}
	fields := strings.Fields(string(data))
	if len(fields) > 0 {
		// Also reads the whole seconds an earlier version wrote.
		until, _ = time.Parse(time.RFC3339Nano, fields[0])
	}
	if len(fields) > 1 {
		if seconds, err := strconv.Atoi(fields[1]); err == nil && seconds > 0 {
			step = time.Duration(seconds) * time.Second
		}
	}
	// A wait further away than the longest one allowed comes from a clock
	// change, not from the site.
	if time.Until(until) > readerBackdropMaxRetryAfter {
		until = time.Time{}
	}
	return until, step
}

func writeRetryAfter(path string, until time.Time, step time.Duration) {
	readerBackdropRetryMu.Lock()
	defer readerBackdropRetryMu.Unlock()
	// Whole seconds would end the wait up to a second early.
	content := until.UTC().Format(time.RFC3339Nano) + " " + strconv.Itoa(int(step/time.Second))
	if err := writeFileAtomic(filepath.Dir(path), path, []byte(content)); err != nil {
		log.Warnf("Could not record the ReaderBackdrop rate limit, so the next request may come too early: %v", err)
	}
}

// readerBackdropRetryMu makes comparing the recorded wait and removing it one
// step within this process: API pages, thumbnails and images are requested
// concurrently and share the record.
var readerBackdropRetryMu sync.Mutex

// clearRetryAfter removes the wait a request found on record when it started,
// now that the site has answered it. A wait recorded since then, by a request
// that ran alongside, stands, and so does its backoff step.
func clearRetryAfter(path string, seenUntil time.Time, seenStep time.Duration) {
	readerBackdropRetryMu.Lock()
	defer readerBackdropRetryMu.Unlock()
	if until, step := readRetryAfter(path); until.Equal(seenUntil) && step == seenStep {
		_ = os.Remove(path)
	}
}

// writeFileAtomic replaces path in one step: page loads run concurrently and
// must never read half a response.
func writeFileAtomic(dir, path string, data []byte) error {
	if err := os.MkdirAll(dir, 0755); err != nil {
		return err
	}
	temp, err := os.CreateTemp(dir, "tmp-*")
	if err != nil {
		return err
	}
	_, err = temp.Write(data)
	if closeErr := temp.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Rename(temp.Name(), path)
	}
	if err != nil {
		_ = os.Remove(temp.Name())
	}
	return err
}

// pruneReaderBackdropCache drops responses too old to be a useful fallback and
// keeps the cache bounded: every search a user types is a response of its own.
func pruneReaderBackdropCache(dir string, now time.Time) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	type cachedFile struct {
		path    string
		modTime time.Time
	}
	var files []cachedFile
	for _, entry := range entries {
		info, err := entry.Info()
		if err != nil || !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		files = append(files, cachedFile{filepath.Join(dir, entry.Name()), info.ModTime()})
	}
	sort.Slice(files, func(i, j int) bool { return files[i].modTime.After(files[j].modTime) })
	for index, file := range files {
		if index >= readerBackdropCacheMaxFiles || now.Sub(file.modTime) > readerBackdropCacheMaxAge {
			_ = os.Remove(file.path)
			_ = os.Remove(file.path + ".etag")
		}
	}
}
