package httpdiag

import (
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const (
	responseBodyReadLimit = 1024
	responseBodyLogLimit  = 400
)

// UserAgent identifies ZenPM on every request the backend sends, so a site can
// recognise all of its traffic by one value and find the project behind it.
// The KOReader plugin (zenpm_constants.lua) and the Android companion
// (ZenPMUpdater.java) send the same value: change them together.
const UserAgent = "ZenPM/1.0 (+https://github.com/xZenLabs/zen-pm)"

// StatusError is a non-success HTTP response. It keeps the status code so
// callers can report it without parsing the message.
type StatusError struct {
	StatusCode int
	// URL is the address that answered, with any password redacted, or
	// empty when the response did not say.
	URL string
	// RetryAfter is the wait the server asked for in a Retry-After header, or
	// zero when it gave none.
	RetryAfter time.Duration
	message    string
}

func (e *StatusError) Error() string { return e.message }

// parseRetryAfter reads a Retry-After header: a number of seconds or an HTTP date.
func parseRetryAfter(header string, now time.Time) time.Duration {
	header = strings.TrimSpace(header)
	// ParseInt clamps a number too large for it, so such a wait stays long.
	if seconds, err := strconv.ParseInt(header, 10, 64); err == nil || errors.Is(err, strconv.ErrRange) {
		if seconds <= 0 {
			return 0
		}
		// More seconds than a Duration holds must not wrap round to no wait.
		if seconds > math.MaxInt64/int64(time.Second) {
			return math.MaxInt64
		}
		return time.Duration(seconds) * time.Second
	}
	if at, err := http.ParseTime(header); err == nil {
		return max(at.Sub(now), 0)
	}
	return 0
}

// ResponseError builds a bounded diagnostic error for a failed HTTP response.
// Only non-sensitive response metadata is included.
func ResponseError(resp *http.Response) error {
	if resp == nil {
		return errors.New("HTTP request returned no response")
	}

	method, target := "", ""
	if resp.Request != nil {
		method = resp.Request.Method
		if resp.Request.URL != nil {
			target = resp.Request.URL.Redacted()
		}
	}
	if method == "" {
		method = "request"
	}
	if target == "" {
		target = "<unknown>"
	}

	status := strings.TrimSpace(resp.Status)
	if status == "" {
		status = fmt.Sprintf("%d %s", resp.StatusCode, http.StatusText(resp.StatusCode))
	}

	body, bodyErr := io.ReadAll(io.LimitReader(resp.Body, responseBodyReadLimit+1))
	truncated := len(body) > responseBodyReadLimit
	if truncated {
		body = body[:responseBodyReadLimit]
	}
	detail := strings.Join(strings.Fields(string(body)), " ")
	if len(detail) > responseBodyLogLimit {
		detail = detail[:responseBodyLogLimit]
		truncated = true
	}
	if truncated {
		detail += "..."
	}

	requestID := firstHeader(resp.Header, "CF-RAY", "X-GitHub-Request-Id", "X-Request-Id")
	message := fmt.Sprintf(
		"HTTP %s %s returned %s (protocol=%q server=%q request_id=%q content_type=%q",
		method, target, status, resp.Proto, resp.Header.Get("Server"), requestID, resp.Header.Get("Content-Type"),
	)
	if detail != "" {
		message += fmt.Sprintf(" body=%q", detail)
	}
	if bodyErr != nil {
		message += fmt.Sprintf(" body_read_error=%q", bodyErr.Error())
	}
	url := ""
	if target != "<unknown>" {
		url = target
	}
	return &StatusError{
		StatusCode: resp.StatusCode,
		URL:        url,
		RetryAfter: parseRetryAfter(resp.Header.Get("Retry-After"), time.Now()),
		message:    message + ")",
	}
}

func firstHeader(header http.Header, names ...string) string {
	for _, name := range names {
		if value := strings.TrimSpace(header.Get(name)); value != "" {
			return value
		}
	}
	return ""
}
