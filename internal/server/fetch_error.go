package server

import (
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"syscall"
	"time"

	"github.com/xZenLabs/zen-pm/internal/httpdiag"
	"github.com/xZenLabs/zen-pm/internal/repo"
)

// fetchFailure explains why the backend could not fetch something from a
// website, in a sentence a reader can act on. Message is shown to the reader;
// Detail keeps the whole error chain for the logs.
type fetchFailure struct {
	Message string
	Detail  string
	// Explained is false when the cause is not one ZenPM knows: Message is
	// then the error itself.
	Explained bool
	// Status is the HTTP status the website answered, or zero when the request
	// never got an answer.
	Status int
}

// describeFetchError turns an error from fetching rawURL into a fetchFailure.
// rawURL names the site when the error itself does not.
func describeFetchError(err error, rawURL string) fetchFailure {
	failure := fetchFailure{Detail: err.Error(), Explained: true}
	site := fetchErrorHost(err, rawURL)

	var limited *repo.RateLimitedError
	var status *httpdiag.StatusError
	var dnsErr *net.DNSError
	var certErr x509.CertificateInvalidError
	var unknownAuthority x509.UnknownAuthorityError
	var hostnameErr x509.HostnameError
	var netErr net.Error
	switch {
	case errors.As(err, &limited):
		failure.Status = http.StatusTooManyRequests
		failure.Message = limited.Error()
	case errors.As(err, &status):
		failure.Status = status.StatusCode
		failure.Message = httpStatusMessage(site, status.StatusCode)
	case errors.Is(err, syscall.ENETUNREACH) || errors.As(err, &dnsErr) && strings.Contains(dnsErr.Err, "network is unreachable"):
		// Go's resolver reports a missing network as a DNS failure whose
		// text, not chain, names the cause.
		failure.Message = "No network connection. Turn on Wi-Fi, then try again."
	case dnsErr != nil && dnsErr.IsNotFound:
		failure.Message = fmt.Sprintf("Could not find %s. Check the network connection, then try again.", site)
	case dnsErr != nil:
		failure.Message = fmt.Sprintf("Could not look up %s. Check the network connection and DNS settings, then try again.", site)
	case errors.As(err, &certErr) && certErr.Reason == x509.Expired && certErr.Cert != nil && time.Now().Before(certErr.Cert.NotBefore):
		failure.Message = "The device date and time are wrong, so secure websites cannot be checked. Set the date and time, then try again."
	case errors.As(err, &certErr) || errors.As(err, &unknownAuthority) || errors.As(err, &hostnameErr):
		failure.Message = fmt.Sprintf("Could not verify the security certificate of %s.", site)
	case errors.As(err, &netErr) && netErr.Timeout():
		failure.Message = fmt.Sprintf("Timed out waiting for %s. Check the network connection, then try again.", site)
	case errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF):
		failure.Message = "The connection closed before the download finished. Try again on a different network."
	case errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, syscall.EHOSTUNREACH) || errors.Is(err, syscall.ECONNRESET):
		failure.Message = fmt.Sprintf("Could not connect to %s. Check the network connection, then try again.", site)
	default:
		failure.Message, failure.Explained = failure.Detail, false
	}
	return failure
}

func httpStatusMessage(site string, code int) string {
	switch {
	case code == http.StatusNotFound || code == http.StatusGone:
		return fmt.Sprintf("The file is no longer on %s (HTTP %d).", site, code)
	case code == http.StatusUnauthorized || code == http.StatusForbidden:
		return fmt.Sprintf("Access was refused by %s (HTTP %d).", site, code)
	case code == http.StatusTooManyRequests:
		return fmt.Sprintf("Too many requests to %s (HTTP %d). Try again in a few minutes.", site, code)
	case code >= 500:
		return fmt.Sprintf("The server at %s is having problems (HTTP %d). Try again later.", site, code)
	default:
		return fmt.Sprintf("The server at %s answered HTTP %d.", site, code)
	}
}

// fetchErrorHost names the site a failed request went to: the host in the
// error chain, else the one in rawURL.
func fetchErrorHost(err error, rawURL string) string {
	var urlErr *url.Error
	if errors.As(err, &urlErr) {
		if parsed, parseErr := url.Parse(urlErr.URL); parseErr == nil && parsed.Hostname() != "" {
			return parsed.Hostname()
		}
	}
	var dnsErr *net.DNSError
	if errors.As(err, &dnsErr) && dnsErr.Name != "" {
		return dnsErr.Name
	}
	var status *httpdiag.StatusError
	if errors.As(err, &status) && status.URL != "" {
		rawURL = status.URL
	}
	if parsed, parseErr := url.Parse(strings.TrimSpace(rawURL)); parseErr == nil && parsed.Hostname() != "" {
		return parsed.Hostname()
	}
	return "the website"
}

// writeFetchError answers a request whose content had to come from rawURL and
// could not. The body's error is the sentence to show; detail and status are
// for logs and clients that branch on them.
func writeFetchError(w http.ResponseWriter, err error, rawURL string) {
	failure := describeFetchError(err, rawURL)
	body := map[string]interface{}{"error": failure.Message, "detail": failure.Detail}
	if failure.Status != 0 {
		body["status"] = failure.Status
	}
	var limited *repo.RateLimitedError
	if errors.As(err, &limited) {
		seconds := int((limited.RetryAfter() + time.Second - 1) / time.Second)
		w.Header().Set("Retry-After", fmt.Sprint(seconds))
		body["retry_after"] = seconds
		writeJSON(w, http.StatusTooManyRequests, body)
		return
	}
	writeJSON(w, http.StatusBadGateway, body)
}
