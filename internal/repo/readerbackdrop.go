package repo

import (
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

// readerBackdropGet returns one ReaderBackdrop API response. A response younger
// than readerBackdropCacheTTL comes from disk without a request. An older one is
// revalidated, and still served if the site is rate limiting or unreachable.
func readerBackdropGet(cacheDir, apiURL, query string) ([]byte, error) {
	dir := filepath.Join(cacheDir, "readerbackdrop")
	sum := sha256.Sum256([]byte(apiURL + "?" + query))
	bodyPath := filepath.Join(dir, hex.EncodeToString(sum[:16])+".json")
	etagPath := bodyPath + ".etag"
	retryPath := readerBackdropRetryPath(cacheDir)

	var cached []byte
	now := time.Now()
	if info, err := os.Stat(bodyPath); err == nil {
		if cached, err = os.ReadFile(bodyPath); err != nil {
			cached = nil
		} else if age := now.Sub(info.ModTime()); age >= 0 && age < readerBackdropCacheTTL {
			return cached, nil
		}
	}
	until, step := readRetryAfter(retryPath)
	if now.Before(until) {
		if cached != nil {
			return cached, nil
		}
		return nil, &RateLimitedError{Source: "ReaderBackdrop", Until: until}
	}

	etag := ""
	if cached != nil {
		if data, err := os.ReadFile(etagPath); err == nil {
			etag = strings.TrimSpace(string(data))
		}
	}
	body, newETag, notModified, err := readerBackdropRequest(apiURL, query, etag)
	if limited := noteReaderBackdropLimit(retryPath, err, step, now); limited != nil {
		if cached != nil {
			return cached, nil
		}
		return nil, limited
	}
	if err != nil {
		// A refusal such as 403 or 404 is an answer; only an outage is covered
		// by the stale copy.
		var status *httpdiag.StatusError
		outage := !errors.As(err, &status) || status.StatusCode >= 500
		if cached != nil && outage {
			log.Warnf("ReaderBackdrop is unavailable; using its cached response: %v", err)
			return cached, nil
		}
		return nil, err
	}
	_ = os.Remove(retryPath)
	if notModified {
		_ = os.Chtimes(bodyPath, now, now)
		return cached, nil
	}
	// A captive portal or error page served as 200 must not be kept for a day.
	if json.Valid(body) && writeFileAtomic(dir, bodyPath, body) == nil {
		if newETag != "" {
			_ = os.WriteFile(etagPath, []byte(newETag), 0644)
		} else {
			_ = os.Remove(etagPath)
		}
		pruneReaderBackdropCache(dir, now)
	}
	return body, nil
}

func readerBackdropRetryPath(cacheDir string) string {
	return filepath.Join(cacheDir, "readerbackdrop", "retry-after")
}

// noteReaderBackdropLimit starts the wait when err is the site limiting
// requests: a 429, or any response that names a Retry-After. Every later
// request, for the API, a thumbnail or an image, then holds off until it is over.
// It returns nil for any other error. step is the wait chosen last time.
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
	if limited := noteReaderBackdropLimit(retryPath, err, step, now); limited != nil {
		return limited
	}
	return err
}

// FetchPackageFile downloads a package asset into file. A ReaderBackdrop image
// goes through GuardReaderBackdrop.
func (m *Manager) FetchPackageFile(entry *CatalogEntry, rawURL string, file *os.File) error {
	if entry == nil || !IsReaderBackdropRepo(entry.Repo, "") {
		return FetchToFile(rawURL, file)
	}
	return m.GuardReaderBackdrop(func() error { return FetchToFile(rawURL, file) })
}

// readerBackdropRequest asks once: a failing site is not asked again at once.
// Only a dropped connection or timeout gets a second try.
func readerBackdropRequest(apiURL, query, etag string) (body []byte, newETag string, notModified bool, err error) {
	client, err := fetchClient(apiURL, repositoryFetchTimeout)
	if err != nil {
		return nil, "", false, err
	}
	for attempt := 1; ; attempt++ {
		body, newETag, notModified, err = readerBackdropRequestOnce(client, apiURL, query, etag)
		var status *httpdiag.StatusError
		if err == nil || errors.As(err, &status) || !retryableFetchError(err) || attempt == packageFetchAttempts {
			return body, newETag, notModified, err
		}
		log.Warnf("ReaderBackdrop request attempt %d/%d failed; retrying: %v", attempt, packageFetchAttempts, err)
		time.Sleep(time.Duration(attempt) * packageFetchRetryDelay)
	}
}

func readerBackdropRequestOnce(client *http.Client, apiURL, query, etag string) ([]byte, string, bool, error) {
	req, err := http.NewRequest(http.MethodGet, apiURL, nil)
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
		until, _ = time.Parse(time.RFC3339, fields[0])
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
	content := until.UTC().Format(time.RFC3339) + " " + strconv.Itoa(int(step/time.Second))
	if err := writeFileAtomic(filepath.Dir(path), path, []byte(content)); err != nil {
		log.Warnf("Could not record the ReaderBackdrop rate limit, so the next request may come too early: %v", err)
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
