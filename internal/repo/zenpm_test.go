package repo

import (
	"net/url"
	"testing"
)

func TestZenPMRedirects(t *testing.T) {
	for raw, want := range map[string]bool{
		"https://github.com/xZenLabs/zen-pm/releases/download/v2/file.zip": true,
		"https://release-assets.githubusercontent.com/asset":               true,
		"http://release-assets.githubusercontent.com/asset":                false,
		"https://github.com/other/repo/releases/download/v2/file.zip":      false,
		"https://example.org/file":                                         false,
	} {
		u, err := url.Parse(raw)
		if err != nil || trustedZenPMRedirect(u) != want {
			t.Errorf("unexpected decision for %s", raw)
		}
	}
}
