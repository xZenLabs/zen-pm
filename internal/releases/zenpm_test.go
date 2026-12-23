package releases

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestZenPMRelease(t *testing.T) {
	t.Setenv("ZENPM_GITHUB_TOKEN_FILE", "")
	digest := "sha256:" + strings.Repeat("ab", 32)
	item := func(version, date, target, digest string) string {
		return fmt.Sprintf(`{"tag_name":"v%s","published_at":"%s","prerelease":%t,"assets":[
			{"name":"ZenPM-koreader-%s-%s.zip","browser_download_url":"https://github.com/xZenLabs/zen-pm/releases/download/v%s/file.zip","size":4096,"digest":"%s"}]}`,
			version, date, strings.Contains(version, "beta"), target, version, version, digest)
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/repos/xZenLabs/zen-pm/releases" || r.URL.Query().Get("cache_bust") == "" {
			t.Errorf("unexpected release lookup: %s", r.URL)
		}
		fmt.Fprint(w, "["+strings.Join([]string{
			item("1.0.0", "2025-01-01", "linux", digest),
			item("2.0.0-beta2", "2025-03-01", "linux", digest),
			item("2.0.0", "2025-02-01", "linux", digest),
			item("3.0.0-beta1", "2025-04-01", "android", digest),
			item("4.0.0", "2025-05-01", "linux", "invalid"),
		}, ",")+"]")
	}))
	defer srv.Close()
	old := githubAPIBaseURL
	githubAPIBaseURL = srv.URL
	defer func() { githubAPIBaseURL = old }()
	for _, tt := range []struct {
		target, tag string
		beta        bool
		want        string
	}{
		{"linux", "", false, "v2.0.0"},
		{"linux", "", true, "v2.0.0"},
		{"linux", "v1.0.0", true, "v1.0.0"},
		{"linux", "v2.0.0-beta2", false, ""},
		{"linux", "v2.0.0-beta2", true, "v2.0.0-beta2"},
		{"android", "", true, "v3.0.0-beta1"},
		{"ereader", "", true, ""},
	} {
		release, asset, err := ZenPMRelease(context.Background(), tt.target, tt.tag, tt.beta)
		if (err != nil) != (tt.want == "") || release.TagName != tt.want || (err == nil && asset.Digest != digest) {
			t.Errorf("%+v: got %q, %v", tt, release.TagName, err)
		}
	}
}

func TestCancelReleaseLookups(t *testing.T) {
	t.Setenv("ZENPM_GITHUB_TOKEN_FILE", "")
	for _, name := range []string{"zenpm", "github", "versions"} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				cancel()
				select {
				case <-r.Context().Done():
				case <-time.After(2 * time.Second):
					t.Error("request still running after cancellation")
				}
			}))
			defer srv.Close()
			old := githubAPIBaseURL
			githubAPIBaseURL = srv.URL
			defer func() { githubAPIBaseURL = old }()
			var err error
			switch name {
			case "zenpm":
				_, _, err = ZenPMRelease(ctx, "linux", "", false)
			case "github":
				_, _, err = ResolveGitHubReleaseAssetContext(ctx, "https://github.com/owner/repo", "", ".zip")
			case "versions":
				_, _, err = ResolveVersionsAssetContext(ctx, srv.URL, "", ".zip")
			}
			if err != context.Canceled {
				t.Fatalf("lookup returned %v", err)
			}
		})
	}
}
