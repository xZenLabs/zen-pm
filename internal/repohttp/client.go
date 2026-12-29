// Package repohttp applies the same public network policy to catalogs and release metadata.
package repohttp

import (
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/xZenLabs/zen-pm/internal/cabundle"
	"github.com/xZenLabs/zen-pm/internal/state"
)

// Keep a separate connection pool for public requests. A proxy would resolve
// the destination itself, beyond the reach of the dialer's address check.
var PublicTransport = sync.OnceValue(func() *http.Transport {
	transport := cabundle.Client(time.Minute).Transport.(*http.Transport).Clone()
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

func Client(rawURL string, timeout time.Duration) (*http.Client, error) {
	target, err := ParseURL(rawURL, true)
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
	client.Transport = PublicTransport()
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
	return ParseURL(rawURL, false)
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

func ParseURL(rawURL string, allowLocalRepo bool) (*url.URL, error) {
	if !repoHTTPOrigin.MatchString(rawURL) {
		return nil, errInvalidRepoURL
	}
	target, err := url.Parse(rawURL)
	if err != nil || (target.Scheme != "http" && target.Scheme != "https") ||
		target.User != nil || target.Fragment != "" ||
		!(PublicHost(target.Hostname()) || allowLocalRepo && localRepoURL(target)) {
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

func PublicHost(host string) bool {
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
