package repo

import (
	"context"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/xZenLabs/zen-pm/internal/state"
)

func TestLANFeedRequiresLocalOptIn(t *testing.T) {
	home := t.TempDir()
	if loadLANFeed(home) != nil {
		t.Fatal("LAN enabled by default")
	}
	for _, data := range []string{
		`{`,
		`{"url":"http://example.com/feed/","ip":"192.168.1.5"}`,
		`{"url":"https://example.com/","ip":"192.168.1.5"}`,
		`{"url":"https://example.com/feed/../","ip":"192.168.1.5"}`,
		`{"url":"https://example.com/feed/","ip":"127.0.0.1"}`,
		`{"url":"https://example.com/feed/","ip":"169.254.1.1"}`,
		`{"url":"https://example.com/feed/","ip":"::1"}`,
		`{"url":"https://example.com/feed/","ip":"8.8.8.8"}`,
		`{"url":"https://example.com/feed/","ip":"192.168.1.0/24"}`,
	} {
		if err := os.WriteFile(filepath.Join(home, "lan-repository.json"), []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		if loadLANFeed(home) != nil {
			t.Errorf("accepted %q", data)
		}
	}
}

func TestLANFeedCanonicalHost(t *testing.T) {
	home := t.TempDir()
	data := `{"url":"https://bücher.example:8443/feed/","ip":"192.168.1.5"}`
	if err := os.WriteFile(filepath.Join(home, "lan-repository.json"), []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
	f := loadLANFeed(home)
	if !f.matches("https://xn--bcher-kva.example:8443/feed/") || !f.matches("https://bücher.example:8443/feed/") {
		t.Fatal("equivalent IDNA names should select the pin")
	}
	if f.matches("https://xn--bcher-kva.example/feed/") || f.matches("https://other.example:8443/feed/") {
		t.Fatal("different authority matched")
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel() // Exercise the real authority check without opening a socket.
	for _, addr := range []string{"xn--bcher-kva.example:8443", "bücher.example:8443"} {
		if _, err := f.transport.DialContext(ctx, "tcp", addr); !errors.Is(err, context.Canceled) {
			t.Fatalf("%s: %v", addr, err)
		}
	}
}

func TestLANFeedPinnedDestination(t *testing.T) {
	for _, tc := range []struct {
		pinPort, sourcePort, ip, authority, want string
	}{
		{"", ":443", "192.168.1.5", "example.com:443", "192.168.1.5:443"},
		{":443", "", "192.168.1.5", "example.com:443", "192.168.1.5:443"},
		{":8443", ":8443", "fd00::5", "example.com:8443", "[fd00::5]:8443"},
	} {
		t.Run("pin"+tc.pinPort+"_source"+tc.sourcePort, func(t *testing.T) {
			home := t.TempDir()
			data := fmt.Sprintf(`{"url":"https://example.com%s/feed/","ip":"%s"}`, tc.pinPort, tc.ip)
			if err := os.WriteFile(filepath.Join(home, "lan-repository.json"), []byte(data), 0600); err != nil {
				t.Fatal(err)
			}
			stop := errors.New("captured dial")
			var got string
			f := loadLANFeedWithDial(home, func(_ context.Context, _, addr string) (net.Conn, error) {
				got = addr
				return nil, stop
			})
			if !f.matches("https://example.com"+tc.sourcePort+"/feed/") || f.matches("https://example.com:9443/feed/") {
				t.Fatal("incorrect HTTPS port comparison")
			}
			for _, addr := range []string{"example.com:9443", "other.example:443"} {
				if _, err := f.transport.DialContext(t.Context(), "tcp", addr); err == nil || got != "" {
					t.Fatalf("unexpected authority accepted: %s", addr)
				}
			}
			_, err := f.transport.DialContext(t.Context(), "tcp", tc.authority)
			if !errors.Is(err, stop) || got != tc.want {
				t.Fatalf("dialed %q, want %q: %v", got, tc.want, err)
			}
		})
	}
}

func TestRegistryFallbackUsesCatalogFetcher(t *testing.T) {
	const base = "https://example.com/feed/"
	var requests []string
	_, err := fetchCatalog("home", base, 100, t.TempDir(), func(raw string) ([]byte, error) {
		requests = append(requests, raw)
		if raw == base+"manifest.json" {
			return nil, fmt.Errorf("HTTP 404")
		}
		return []byte(`[]`), nil
	})
	if err != nil || len(requests) != 2 || requests[1] != base+"registry.json" {
		t.Fatalf("fallback requests %v: %v", requests, err)
	}
}

func TestLANFeedRejectsCachedEntryAfterNameReuse(t *testing.T) {
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	data := `{"url":"https://example.com/feed/","ip":"192.168.1.5"}`
	if err := os.WriteFile(filepath.Join(st.Home, "lan-repository.json"), []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
	m := New(st)
	if err := m.Add("home", "https://old.example/feed/", 100, "warn-unsigned"); err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{ID: "demo", Repo: "home", VersionsURL: "https://example.com/feed/versions.json"}}); err != nil {
		t.Fatal(err)
	}
	if err := m.Remove("home"); err != nil {
		t.Fatal(err)
	}
	if err := m.Add("home", "https://example.com/feed/", 100, "signed"); err != nil {
		t.Fatal(err)
	}
	entries, err := m.ReadCatalog()
	if err != nil || len(entries) != 1 {
		t.Fatalf("cached entries: %v, %v", entries, err)
	}
	if feed, err := m.entryFeed(entries[0]); feed != nil || err == nil {
		t.Fatal("a cached entry inherited the replacement source's pin")
	}
}

func TestLANFeedRefreshAndDownload(t *testing.T) {
	t.Run("original", func(t *testing.T) {
		testLANFeedRefreshAndDownload(t, "example.com", "example.com")
	})
	t.Run("absolute pin", func(t *testing.T) {
		testLANFeedRefreshAndDownload(t, "example.com.", "example.com")
	})
	t.Run("absolute source", func(t *testing.T) {
		testLANFeedRefreshAndDownload(t, "example.com", "example.com.")
	})
}

func testLANFeedRefreshAndDownload(t *testing.T, pinHost, sourceHost string) {
	base := "https://" + sourceHost + "/feed/"
	t.Setenv("ZENPM_HOME", t.TempDir())
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteRepos([]state.RepoEntry{{Name: "home", URL: base, Priority: 100, Trust: "warn-unsigned"}}); err != nil {
		t.Fatal(err)
	}
	if New(st).lan != nil {
		t.Fatal("stored source alone must not grant LAN access")
	}
	data := fmt.Sprintf(`{"url":"https://%s:443/feed","ip":"192.168.1.5"}`, pinHost)
	if err := os.WriteFile(filepath.Join(st.Home, "lan-repository.json"), []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
	m := New(st)
	if m.lan == nil || m.lan.transport.Proxy != nil || m.lan.transport.TLSClientConfig.InsecureSkipVerify {
		t.Fatal("expected isolated HTTPS transport")
	}
	if m.lan.matches(base + "other/") {
		t.Fatal("unexpected source match")
	}
	if f, err := m.entryFeed(&CatalogEntry{Repo: "other", VersionsURL: base + "versions.json"}); err != nil || f != nil {
		t.Fatal("pin leaked to unrelated catalog")
	}
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.TrimSuffix(r.Host, ".") != "example.com" || r.TLS.ServerName != "example.com" {
			t.Error("TLS or Host did not use the configured name")
		}
		switch r.URL.Path {
		case "/feed/manifest.json":
			io.WriteString(w, `{"packages":[{"id":"demo","name":"Demo","platforms":["koreader"],"versions_url":"versions.json"}]}`)
		case "/feed/versions.json":
			io.WriteString(w, `{"releases":[{"tag_name":"v1","assets":[{"name":"demo.zip","url":"https://example.com/feed/demo.zip"}]}]}`)
		case "/feed/demo.zip":
			io.WriteString(w, "archive")
		case "/feed/redirect":
			http.Redirect(w, r, "/feed/demo.zip", http.StatusFound)
		default:
			t.Errorf("unexpected request %s", r.URL)
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	// Redirect only the final socket dial, after authority checking and pinning.
	m.lan = loadLANFeedWithDial(st.Home, func(ctx context.Context, network, addr string) (net.Conn, error) {
		if addr != "192.168.1.5:443" {
			return nil, fmt.Errorf("unexpected pinned destination %s", addr)
		}
		return (&net.Dialer{}).DialContext(ctx, network, srv.Listener.Addr().String())
	})
	tr := m.lan.transport
	tr.TLSClientConfig.RootCAs = x509.NewCertPool()
	tr.TLSClientConfig.RootCAs.AddCert(srv.Certificate())
	if err := m.Refresh(); err != nil {
		t.Fatal(err)
	}
	catalog, err := m.ReadCatalog()
	if err != nil || len(catalog) != 1 {
		t.Fatalf("catalog: %v, %v", catalog, err)
	}
	entry := catalog[0]
	versions, err := m.FetchVersions(t.Context(), entry)
	if err != nil || len(versions) != 1 || len(versions[0].Assets) != 1 {
		t.Fatalf("versions: %v, %v", versions, err)
	}
	file, err := os.CreateTemp(t.TempDir(), "asset")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if err := m.FetchPackageFile(entry, versions[0].Assets[0].URL, file); err != nil {
		t.Fatal(err)
	}
	if got, err := os.ReadFile(file.Name()); err != nil || string(got) != "archive" {
		t.Fatalf("archive: %q, %v", got, err)
	}
	client := m.lan.client(time.Second)
	for _, target := range []string{
		"http://example.com/feed/demo.zip", "https://other.example/feed/demo.zip",
		"https://example.com:8443/feed/demo.zip", "https://example.com/feeds/demo.zip",
		base + "../demo.zip", base + "%2e%2e/demo.zip", base + "demo.zip?query", base + "redirect",
	} {
		resp, err := client.Get(target)
		if err == nil {
			resp.Body.Close()
			t.Errorf("accepted %s", target)
		} else if !strings.Contains(err.Error(), "LAN repository") {
			t.Errorf("unexpected error: %v", err)
		}
	}
}
