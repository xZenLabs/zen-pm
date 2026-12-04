package httpdiag

import (
	"math"
	"net/http"
	"testing"
	"time"
)

func TestResponseErrorKeepsStatusAndRetryAfter(t *testing.T) {
	now := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	for header, want := range map[string]time.Duration{
		"":     0,
		"120":  2 * time.Minute,
		" 5 ":  5 * time.Second,
		"0":    0,
		"-30":  0,
		"soon": 0,
		// Too many seconds for a Duration, or for an int64, is still a long wait.
		"9223372037":                    math.MaxInt64,
		"99999999999999999999":          math.MaxInt64,
		"-99999999999999999999":         0,
		"Fri, 04 Dec 2026 12:10:00 GMT": 10 * time.Minute,
		"Fri, 04 Dec 2026 11:00:00 GMT": 0, // Already past.
	} {
		if got := parseRetryAfter(header, now); got != want {
			t.Errorf("parseRetryAfter(%q) = %s, want %s", header, got, want)
		}
	}

	resp := &http.Response{
		StatusCode: http.StatusTooManyRequests,
		Status:     "429 Too Many Requests",
		Header:     http.Header{"Retry-After": []string{"90"}},
		Body:       http.NoBody,
	}
	err, ok := ResponseError(resp).(*StatusError)
	if !ok || err.StatusCode != http.StatusTooManyRequests || err.RetryAfter != 90*time.Second {
		t.Fatalf("ResponseError() = %#v", err)
	}
}
