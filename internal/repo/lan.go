package repo

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strings"
	"time"

	"github.com/xZenLabs/zen-pm/internal/cabundle"
	"github.com/xZenLabs/zen-pm/internal/log"
	"github.com/xZenLabs/zen-pm/internal/releases"
	"github.com/xZenLabs/zen-pm/internal/repohttp"
	"github.com/xZenLabs/zen-pm/internal/state"
	"golang.org/x/net/idna"
)

// Only the device owner can supply a pin. Neither the repository database
// nor POST /repos nor a downloaded manifest grants access to a LAN address.
type lanFeed struct {
	base      *url.URL
	hostname  string
	transport *http.Transport
}

func loadLANFeed(home string) *lanFeed {
	dialer := &net.Dialer{Timeout: 30 * time.Second}
	return loadLANFeedWithDial(home, dialer.DialContext)
}

func loadLANFeedWithDial(home string, dial func(context.Context, string, string) (net.Conn, error)) *lanFeed {
	if home == "" {
		return nil
	}
	data, err := os.ReadFile(filepath.Join(home, "lan-repository.json"))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	var config struct {
		URL string `json:"url"`
		IP  string `json:"ip"`
	}
	if err != nil || json.Unmarshal(data, &config) != nil {
		log.Warn("Cannot read lan-repository.json; LAN repository disabled")
		return nil
	}
	base, err := ParsePublicRepoURL(config.URL)
	ip, ipErr := netip.ParseAddr(config.IP)
	if err != nil || base.Scheme != "https" || net.ParseIP(base.Hostname()) != nil ||
		base.RawQuery != "" || base.ForceQuery || base.Path == "" || base.Path == "/" ||
		!cleanFeedPath(base) || ipErr != nil || !ip.IsPrivate() || ip.Zone() != "" {
		log.Warn("Invalid HTTPS directory or private IP in lan-repository.json; LAN repository disabled")
		return nil
	}
	base.Path = strings.TrimSuffix(base.Path, "/") + "/"
	port := httpsPort(base)
	host, err := canonicalLANHost(base.Hostname())
	if err != nil || !repohttp.PublicHost(host) || net.ParseIP(host) != nil {
		log.Warn("Invalid LAN repository hostname")
		return nil
	}
	address := net.JoinHostPort(ip.String(), port)
	// Keep the URL hostname for TLS verification. No DNS, proxy, shared
	// public connection pool or fallback to an unpinned address.
	transport := cabundle.Client(repositoryFetchTimeout).Transport.(*http.Transport).Clone()
	transport.Proxy = nil
	transport.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		name, dialPort, err := net.SplitHostPort(addr)
		if err != nil || dialPort != port || !sameLANHost(name, host) {
			return nil, fmt.Errorf("unexpected LAN repository authority")
		}
		return dial(ctx, network, address)
	}
	return &lanFeed{base: base, hostname: host, transport: transport}
}

// Ignore the optional DNS root dot for comparisons only. The request URL
// still supplies the hostname for TLS verification.
func canonicalLANHost(name string) (string, error) {
	ascii, err := idna.Lookup.ToASCII(name)
	return strings.TrimSuffix(ascii, "."), err
}

func sameLANHost(name, ascii string) bool {
	canonical, err := canonicalLANHost(name)
	return err == nil && canonical == ascii
}

func cleanFeedPath(u *url.URL) bool {
	// Reject ambiguous paths instead of relying on proxy normalization.
	return u.EscapedPath() == u.Path && !strings.ContainsAny(u.Path, `\;`) &&
		path.Clean(u.Path) == strings.TrimSuffix(u.Path, "/")
}

func (f *lanFeed) matches(base string) bool {
	if f == nil {
		return false
	}
	u, err := ParsePublicRepoURL(base)
	return err == nil && u.Scheme == "https" && f.sameAuthority(u) && u.RawQuery == "" && !u.ForceQuery && cleanFeedPath(u) && strings.TrimSuffix(u.Path, "/")+"/" == f.base.Path
}

func httpsPort(u *url.URL) string {
	if port := u.Port(); port != "" {
		return port
	}
	return "443"
}

func (f *lanFeed) sameAuthority(u *url.URL) bool {
	return httpsPort(u) == httpsPort(f.base) && sameLANHost(u.Hostname(), f.hostname)
}

func (f *lanFeed) RoundTrip(req *http.Request) (*http.Response, error) {
	u := req.URL
	if req.Method != http.MethodGet || u.Scheme != "https" || !f.sameAuthority(u) ||
		req.Host != u.Host || u.User != nil || u.Fragment != "" || u.RawQuery != "" || u.ForceQuery ||
		!cleanFeedPath(u) || !strings.HasPrefix(u.Path, f.base.Path) {
		return nil, fmt.Errorf("request outside pinned LAN repository")
	}
	return f.transport.RoundTrip(req)
}

func (f *lanFeed) client(timeout time.Duration) *http.Client {
	return &http.Client{Transport: f, Timeout: timeout, CheckRedirect: func(*http.Request, []*http.Request) error {
		return fmt.Errorf("LAN repository redirects are disabled")
	}}
}

func (m *Manager) metadataFetcher(base string) func(string) ([]byte, error) {
	if m == nil || !m.lan.matches(base) {
		return fetchBytes
	}
	return func(rawURL string) ([]byte, error) {
		return fetchHTTPBytes(rawURL, m.lan.client(repositoryFetchTimeout), packageFetchAttempts)
	}
}

// Persist the registration that supplied the cached entry, never a value from the manifest.
func lanSource(source state.RepoEntry) string { return source.URL + "\n" + source.Trust }

// Bind downloads to the configured source, not just a URL supplied by a
// package. A different catalog cannot opt into the pinned connection.
func (m *Manager) entryFeed(entry *CatalogEntry) (*lanFeed, error) {
	if entry != nil && entry.LANSource != "" && (m == nil || m.lan == nil) {
		return nil, fmt.Errorf("LAN repository pin no longer configured")
	}
	if m == nil || m.lan == nil || entry == nil {
		return nil, nil
	}
	sources, err := m.List()
	if err != nil {
		return nil, err
	}
	for _, source := range sources {
		if source.Name == entry.Repo && m.lan.matches(source.URL) {
			if entry.LANSource != lanSource(source) {
				return nil, fmt.Errorf("LAN repository source changed; refresh the catalog")
			}
			return m.lan, nil
		}
	}
	if entry.LANSource != "" {
		return nil, fmt.Errorf("LAN repository no longer registered; refresh the catalog")
	}
	return nil, nil
}

// FetchVersions uses the same source policy for browsing and installing.
func (m *Manager) FetchVersions(ctx context.Context, entry *CatalogEntry) ([]releases.Release, error) {
	f, err := m.entryFeed(entry)
	if err != nil {
		return nil, err
	}
	if f != nil {
		return releases.FetchVersionsWithClient(ctx, entry.VersionsURL, f.client(15*time.Second))
	}
	return releases.FetchVersionsContext(ctx, entry.VersionsURL)
}
