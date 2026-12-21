package server

import (
	"context"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/xZenLabs/zen-pm/internal/pkg"
	"github.com/xZenLabs/zen-pm/internal/releases"
	"github.com/xZenLabs/zen-pm/internal/repo"
)

// KOReader verifies the staged file and swaps its own plugin directory.
// Neither the download URL nor a filesystem path comes from the caller.
type koreaderUpdate struct {
	Version string `json:"version"`
	Archive string `json:"archive,omitempty"`
	Digest  string `json:"digest,omitempty"`
	expires time.Time
}

const updateRetention = 24 * time.Hour

// Expire staged results before removing their files. Leave a grace period
// for a reader that just polled, and age out orphaned files after restarts.
func (s *Server) pruneKOReaderUpdates(now time.Time) {
	if s.KOReaderUpdateDir == "" {
		return
	}
	keep := make(map[string]bool)
	s.mu.Lock()
	for id, op := range s.packageOps {
		if op.Update == nil || op.Update.Archive == "" {
			continue
		}
		keep[op.Update.Archive] = true
		if op.Status != "running" && !now.Before(op.Update.expires) {
			delete(s.packageOps, id)
		}
	}
	s.mu.Unlock()

	files, _ := os.ReadDir(s.KOReaderUpdateDir)
	for _, file := range files {
		name := file.Name()
		if keep[name] || !strings.HasPrefix(name, "zenpm-update-") || !strings.HasSuffix(name, ".zip") {
			continue
		}
		if info, err := file.Info(); err == nil && info.Mode().IsRegular() && now.Sub(info.ModTime()) >= updateRetention {
			_ = os.Remove(filepath.Join(s.KOReaderUpdateDir, name))
		}
	}
}

func (s *Server) handleKOReaderUpdate(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST required", http.StatusMethodNotAllowed)
		return
	}
	query := r.URL.Query()
	target := query.Get("target")
	switch target {
	case "ereader", "linux", "macos", "android":
	default:
		http.Error(w, "unsupported ZenPM target", http.StatusBadRequest)
		return
	}
	action := "update"
	if r.URL.Path == "/koreader/update/check" {
		action = "check"
	}
	id, ctx := s.startPackageOperation("zenpm-koreader", action)
	s.runBackground(func() {
		tag := query.Get("release")
		release, asset, err := releases.ZenPMRelease(ctx, target, tag, query.Get("beta") == "1")
		if ctx.Err() != nil {
			err = ctx.Err()
		}
		var update *koreaderUpdate
		if err == nil {
			switch {
			case action == "check":
				// KOReader compares both the plugin and Android companion versions.
				update = &koreaderUpdate{Version: strings.TrimPrefix(release.TagName, "v")}
			case tag == "" && !releases.VersionGreater(release.TagName, query.Get("current")):
				update = &koreaderUpdate{Version: "up_to_date"}
			default:
				update, err = s.stageKOReaderUpdate(ctx, id, release.TagName, asset, repo.FetchZenPMArchive)
			}
		}
		if err == nil {
			s.mu.Lock()
			op := s.packageOps[id]
			op.Update = update
			s.packageOps[id] = op
			s.mu.Unlock()
		}
		s.finishPackageOperation(id, err)
	})
	writeJSON(w, http.StatusAccepted, map[string]any{"ok": true, "started": true, "operation_id": id})
}

func (s *Server) stageKOReaderUpdate(ctx context.Context, id, tag string, asset releases.ReleaseAsset,
	fetch func(context.Context, string, *os.File) error,
) (*koreaderUpdate, error) {
	if err := os.MkdirAll(s.KOReaderUpdateDir, 0755); err != nil {
		return nil, err
	}
	file, err := os.CreateTemp(s.KOReaderUpdateDir, "zenpm-update-*.zip")
	if err != nil {
		return nil, err
	}
	ctx = repo.WithDownloadProgress(ctx, func(done, total int64) {
		if total <= 0 {
			total = asset.Size
		}
		s.setPackageOperationProgress(id, pkg.Progress{
			Package: "zenpm-koreader", Stage: pkg.StageDownloading, Downloaded: done, Total: total,
		})
	})
	err = fetch(ctx, asset.URL, file)
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		os.Remove(file.Name())
		return nil, err
	}
	return &koreaderUpdate{
		Version: strings.TrimPrefix(tag, "v"),
		Archive: filepath.Base(file.Name()),
		Digest:  asset.Digest,
		expires: time.Now().Add(updateRetention),
	}, nil
}
