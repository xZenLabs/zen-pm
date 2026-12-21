package releases

import (
	"context"
	"encoding/hex"
	"fmt"
	"sort"
	"strings"
	"time"
)

// ZenPMRelease follows the plugin's update check: newest publication for
// this platform, preferring a stable build of the same version over a beta.
func ZenPMRelease(ctx context.Context, target, tag string, beta bool) (Release, ReleaseAsset, error) {
	items, err := fetchGitHubReleases(ctx, fmt.Sprintf("/repos/xZenLabs/zen-pm/releases?per_page=100&cache_bust=%d", time.Now().Unix()))
	if err != nil {
		return Release{}, ReleaseAsset{}, err
	}
	sort.SliceStable(items, func(i, j int) bool { return items[i].PublishedAt > items[j].PublishedAt })
	var selected Release
	var asset ReleaseAsset
	for _, item := range items {
		if (tag != "" && tag != item.TagName) || (item.Prerelease && !beta) {
			continue
		}
		if selected.TagName != "" && (item.Prerelease || versionBase(item.TagName) != versionBase(selected.TagName)) {
			continue
		}
		name := "ZenPM-koreader-" + target + "-" + strings.TrimPrefix(item.TagName, "v") + ".zip"
		for _, candidate := range item.Assets {
			if candidate.Name != name || !strings.HasPrefix(candidate.URL, "https://github.com/xZenLabs/zen-pm/releases/download/") {
				continue
			}
			digest, ok := strings.CutPrefix(candidate.Digest, "sha256:")
			if _, err := hex.DecodeString(digest); !ok || len(digest) != 64 || err != nil {
				continue
			}
			if tag != "" || !item.Prerelease {
				return item, candidate, nil
			}
			selected, asset = item, candidate
			break
		}
	}
	if selected.TagName == "" {
		return Release{}, ReleaseAsset{}, fmt.Errorf("no compatible ZenPM release for %s", target)
	}
	return selected, asset, nil
}
