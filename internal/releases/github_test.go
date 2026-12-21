package releases

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestFetchGitHubReleasesAnonymousFallback(t *testing.T) {
	for _, tt := range []struct {
		name            string
		token           string
		status          int
		anonymousStatus int
		wantAttempts    int
		wantError       string
	}{
		{"rejected token", "expired-token", 401, 200, 2, ""},
		{"anonymous unauthorized", "expired-token", 401, 401, 2, "authenticated GitHub request returned HTTP 401; anonymous retry failed: GitHub request:"},
		{"anonymous rate limited", "expired-token", 401, 403, 2, "authenticated GitHub request returned HTTP 401; anonymous retry failed: GitHub request:"},
		{"token forbidden", "developer-token", 403, 200, 1, "returned 403"},
		{"no token", "", 401, 200, 1, "returned 401"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			tokenPath := filepath.Join(t.TempDir(), "github_token.txt")
			if err := os.WriteFile(tokenPath, []byte(tt.token), 0600); err != nil {
				t.Fatal(err)
			}
			t.Setenv("ZENPM_GITHUB_TOKEN_FILE", tokenPath)
			attempts := 0
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				attempts++
				status, wantAuth := tt.anonymousStatus, ""
				if attempts == 1 {
					status = tt.status
					if tt.token != "" {
						wantAuth = "Bearer " + tt.token
					}
				}
				if got := r.Header.Get("Authorization"); got != wantAuth {
					t.Errorf("attempt %d: Authorization = %q, want %q", attempts, got, wantAuth)
				}
				if r.URL.RequestURI() != "/repos/owner/repo/releases?per_page=1" {
					t.Errorf("unexpected request: %s", r.URL.RequestURI())
				}
				w.WriteHeader(status)
				fmt.Fprint(w, `[{"tag_name":"v2.0","assets":[{"name":"plugin.zip","browser_download_url":"https://example.test/plugin.zip"}]}]`)
			}))
			defer srv.Close()
			oldBase := githubAPIBaseURL
			githubAPIBaseURL = srv.URL
			t.Cleanup(func() { githubAPIBaseURL = oldBase })

			got, err := FetchGitHubReleases("https://github.com/owner/repo", 1)
			if tt.wantError == "" {
				if err != nil || len(got) != 1 || got[0].TagName != "v2.0" {
					t.Fatalf("releases = %#v, error = %v", got, err)
				}
			} else if err == nil || !strings.Contains(err.Error(), tt.wantError) {
				t.Fatalf("error = %v, want %q", err, tt.wantError)
			}
			if err != nil && tt.wantAttempts == 2 && !strings.Contains(err.Error(), fmt.Sprintf("returned %d", tt.anonymousStatus)) {
				t.Fatalf("error lost anonymous status: %v", err)
			}
			if attempts != tt.wantAttempts {
				t.Fatalf("attempts = %d, want %d", attempts, tt.wantAttempts)
			}
			if data, err := os.ReadFile(tokenPath); err != nil || string(data) != tt.token {
				t.Fatalf("saved token changed: %q, error = %v", data, err)
			}
		})
	}
}

func TestGitHubRequestAnonymousTransportFailure(t *testing.T) {
	tokenPath := filepath.Join(t.TempDir(), "github_token.txt")
	if err := os.WriteFile(tokenPath, []byte("expired-token"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ZENPM_GITHUB_TOKEN_FILE", tokenPath)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		conn, _, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		conn.Close()
	}))
	defer srv.Close()
	oldBase := githubAPIBaseURL
	githubAPIBaseURL = srv.URL
	t.Cleanup(func() { githubAPIBaseURL = oldBase })

	_, retry, err := githubRequestOnce(context.Background(), "/releases", "application/json")
	if !retry || !errors.Is(err, io.EOF) {
		t.Fatalf("retry = %v, error = %v; want retryable wrapped EOF", retry, err)
	}
	for _, want := range []string{"authenticated GitHub request returned HTTP 401", "anonymous retry failed: GitHub request:", "/releases"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error = %v, want %q", err, want)
		}
	}
}

func TestFetchGitHubReleasesRetriesTransientFailure(t *testing.T) {
	attempts := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		attempts++
		if attempts == 1 {
			http.Error(w, "try again", http.StatusBadGateway)
			return
		}
		fmt.Fprint(w, `[{"tag_name":"v2.0","assets":[{"name":"plugin.zip","browser_download_url":"https://example.test/plugin.zip"}]}]`)
	}))
	defer srv.Close()

	oldBase := githubAPIBaseURL
	githubAPIBaseURL = srv.URL
	t.Cleanup(func() { githubAPIBaseURL = oldBase })

	if _, err := FetchGitHubReleases("https://github.com/owner/repo", 1); err != nil {
		t.Fatal(err)
	}
	if attempts != 2 {
		t.Fatalf("attempts = %d, want 2", attempts)
	}
}

func TestGitHubRepository(t *testing.T) {
	tests := map[string]string{
		"https://github.com/owner/repo":      "owner/repo",
		"https://github.com/owner/repo.git/": "owner/repo",
		"ftp://github.com/owner/repo":        "",
		"https://example.com/owner/repo":     "",
		"https://github.com/owner":           "",
	}
	for source, want := range tests {
		got, ok := GitHubRepository(source)
		if got != want || ok != (want != "") {
			t.Fatalf("GitHubRepository(%q) = %q, %v; want %q, %v", source, got, ok, want, want != "")
		}
	}
}

func TestFetchReadmeRejectsNonHTTPURL(t *testing.T) {
	if _, err := FetchReadme("file:///README.md"); err == nil {
		t.Fatal("FetchReadme accepted a file URL")
	}
}

func TestFetchReadmeDocumentUsesFinalRedirectURL(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/README.md":
			http.Redirect(w, r, "/docs/README.md", http.StatusFound)
		case "/docs/README.md":
			fmt.Fprint(w, "# Reader")
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	document, err := FetchReadmeDocument(srv.URL + "/README.md")
	if err != nil {
		t.Fatal(err)
	}
	if document.Readme != "# Reader" || document.BaseURL != srv.URL+"/docs/" {
		t.Fatalf("document = %#v", document)
	}
}

func TestFetchGitHubMetadata(t *testing.T) {
	tokenPath := filepath.Join(t.TempDir(), "github_token.txt")
	if err := os.WriteFile(tokenPath, []byte("developer-token\n"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ZENPM_GITHUB_TOKEN_FILE", tokenPath)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer developer-token" {
			t.Errorf("Authorization = %q", r.Header.Get("Authorization"))
		}
		switch r.URL.RequestURI() {
		case "/repos/owner/repo/releases?per_page=2":
			fmt.Fprint(w, `[
				{"tag_name":"v2.0","name":"Two","draft":false,"assets":[
					{"name":"plugin.zip","browser_download_url":"https://example.test/plugin.zip","size":42,"digest":"sha256:abcd"},
					{"name":"notes.txt","browser_download_url":"https://example.test/notes.txt"}
				]},
				{"tag_name":"v1.0","name":"One","draft":true,"assets":[
					{"name":"old.zip","browser_download_url":"https://example.test/old.zip"}
				]}
			]`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	oldBase := githubAPIBaseURL
	githubAPIBaseURL = srv.URL
	t.Cleanup(func() { githubAPIBaseURL = oldBase })

	got, err := FetchGitHubReleases("https://github.com/owner/repo", 2)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0].TagName != "v2.0" || len(got[0].Assets) != 1 || got[0].Assets[0].Name != "plugin.zip" || got[0].Assets[0].Size != 42 || got[0].Assets[0].Digest != "sha256:abcd" {
		t.Fatalf("releases = %#v", got)
	}
}

func TestFetchGitHubReleasesCapsLimitAtGitHubMaximum(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.RequestURI() != "/repos/owner/repo/releases?per_page=100" {
			http.NotFound(w, r)
			return
		}
		fmt.Fprint(w, `[{"tag_name":"v2.0","assets":[{"name":"plugin.zip","browser_download_url":"https://example.test/plugin.zip"}]}]`)
	}))
	defer srv.Close()

	oldBase := githubAPIBaseURL
	githubAPIBaseURL = srv.URL
	t.Cleanup(func() { githubAPIBaseURL = oldBase })

	got, err := FetchGitHubReleases("https://github.com/owner/repo", 101)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0].TagName != "v2.0" {
		t.Fatalf("releases = %#v", got)
	}
}

func TestGitHubReleaseURL(t *testing.T) {
	got, err := GitHubReleaseURL("https://github.com/owner/repo", "v1.2.0")
	if err != nil {
		t.Fatal(err)
	}
	if got != "https://github.com/owner/repo/releases/tag/v1.2.0" {
		t.Fatalf("release URL = %q", got)
	}
}

func TestResolveGitHubReleaseAsset(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.RequestURI() != "/repos/owner/repo/releases?per_page=30" {
			http.NotFound(w, r)
			return
		}
		fmt.Fprint(w, `[
			{"tag_name":"v3.0","prerelease":true,"assets":[{"name":"preview.koplugin.zip","browser_download_url":"https://example.test/preview.zip"}]},
			{"tag_name":"v2.0","assets":[{"name":"reader.koplugin.zip","browser_download_url":"https://example.test/reader.zip"}]}
		]`)
	}))
	defer srv.Close()

	oldBase := githubAPIBaseURL
	githubAPIBaseURL = srv.URL
	t.Cleanup(func() { githubAPIBaseURL = oldBase })

	release, asset, err := ResolveGitHubReleaseAsset("https://github.com/owner/repo", "", ".koplugin.zip")
	if err != nil {
		t.Fatal(err)
	}
	if release.TagName != "v2.0" || asset.URL != "https://example.test/reader.zip" {
		t.Fatalf("resolved = %#v / %#v, want v2.0 reader asset", release, asset)
	}
}

func TestResolveGitHubReleaseAssetSpecificTag(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.RequestURI() != "/repos/owner/repo/releases?per_page=30" {
			http.NotFound(w, r)
			return
		}
		fmt.Fprint(w, `[
			{"tag_name":"v1.4.1","assets":[{"name":"localsend-koplugin-armv7.zip","browser_download_url":"https://example.test/v1.4.1.zip"}]},
			{"tag_name":"v1.4.3","assets":[{"name":"localsend-koplugin-armv7.zip","browser_download_url":"https://example.test/v1.4.3.zip"}]}
		]`)
	}))
	defer srv.Close()

	oldBase := githubAPIBaseURL
	githubAPIBaseURL = srv.URL
	t.Cleanup(func() { githubAPIBaseURL = oldBase })

	release, asset, err := ResolveGitHubReleaseAsset("https://github.com/owner/repo", "1.4.3", "localsend-koplugin-armv7.zip")
	if err != nil {
		t.Fatal(err)
	}
	if release.TagName != "v1.4.3" || asset.URL != "https://example.test/v1.4.3.zip" {
		t.Fatalf("resolved = %#v / %#v, want v1.4.3 localsend asset", release, asset)
	}
}

func TestLatestGitHubReleaseRespectsPrereleaseSetting(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.RequestURI() != "/repos/owner/repo/releases?per_page=100" {
			http.NotFound(w, r)
			return
		}
		fmt.Fprint(w, `[
			{"tag_name":"v2.5.3-beta3","prerelease":true,"assets":[{"name":"plugin.zip","browser_download_url":"https://example.test/beta.zip"}]},
			{"tag_name":"v2.5.2","assets":[{"name":"plugin.zip","browser_download_url":"https://example.test/stable.zip"}]}
		]`)
	}))
	defer srv.Close()

	oldBase := githubAPIBaseURL
	githubAPIBaseURL = srv.URL
	t.Cleanup(func() { githubAPIBaseURL = oldBase })

	stable, _, err := LatestGitHubRelease("https://github.com/owner/repo", "plugin.zip", false)
	if err != nil {
		t.Fatal(err)
	}
	if stable.TagName != "v2.5.2" {
		t.Fatalf("stable tag = %q, want v2.5.2", stable.TagName)
	}

	beta, _, err := LatestGitHubRelease("https://github.com/owner/repo", "plugin.zip", true)
	if err != nil {
		t.Fatal(err)
	}
	if beta.TagName != "v2.5.3-beta3" {
		t.Fatalf("beta tag = %q, want v2.5.3-beta3", beta.TagName)
	}
}

func TestVersionGreaterPrefersStableOverSameVersionPrerelease(t *testing.T) {
	if VersionGreater("2.5.4-beta2", "2.5.4") {
		t.Fatal("2.5.4-beta2 ranked above 2.5.4")
	}
	if !VersionGreater("2.5.4", "2.5.4-beta2") {
		t.Fatal("2.5.4 did not rank above 2.5.4-beta2")
	}
}

func TestVersionGreaterOrdersAlphaBelowBeta(t *testing.T) {
	if !VersionGreater("2.5.4-beta1", "2.5.4-alpha9") {
		t.Fatal("beta did not rank above alpha")
	}
	if VersionGreater("2.5.4-alpha9", "2.5.4-beta1") {
		t.Fatal("alpha ranked above beta")
	}
}

func TestLatestGitHubReleasePrefersStableOverMatchingPrerelease(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `[
			{"tag_name":"v1.1.2-beta1","prerelease":true,"assets":[{"name":"plugin.zip","browser_download_url":"https://example.test/beta.zip"}]},
			{"tag_name":"v1.1.2","assets":[{"name":"plugin.zip","browser_download_url":"https://example.test/stable.zip"}]}
		]`)
	}))
	defer srv.Close()

	oldBase := githubAPIBaseURL
	githubAPIBaseURL = srv.URL
	t.Cleanup(func() { githubAPIBaseURL = oldBase })

	release, _, err := LatestGitHubRelease("https://github.com/owner/repo", "plugin.zip", true)
	if err != nil {
		t.Fatal(err)
	}
	if release.TagName != "v1.1.2" {
		t.Fatalf("tag = %q, want v1.1.2", release.TagName)
	}
}
