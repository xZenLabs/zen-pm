package repo

import (
	"context"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"strings"
)

// FetchZenPMArchive uses the package downloader with the self-updater's
// narrower allowlist for GitHub release redirects.
func FetchZenPMArchive(ctx context.Context, rawURL string, file *os.File) error {
	if !strings.HasPrefix(rawURL, "https://github.com/xZenLabs/zen-pm/releases/download/") {
		return fmt.Errorf("untrusted ZenPM release URL")
	}
	client, err := fetchClient(rawURL, packageFetchTimeout)
	if err != nil {
		return err
	}
	client.CheckRedirect = func(request *http.Request, via []*http.Request) error {
		if len(via) > 5 || !trustedZenPMRedirect(request.URL) {
			return fmt.Errorf("invalid ZenPM release redirect")
		}
		return nil
	}
	return fetchToFileHTTP(ctx, rawURL, file, client)
}

func trustedZenPMRedirect(u *url.URL) bool {
	if u.Scheme != "https" || u.User != nil {
		return false
	}
	switch u.Host {
	case "github.com":
		return strings.HasPrefix(u.Path, "/xZenLabs/zen-pm/releases/download/")
	case "objects.githubusercontent.com", "release-assets.githubusercontent.com", "github-releases.githubusercontent.com":
		return true
	}
	return false
}
