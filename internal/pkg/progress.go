package pkg

import (
	"context"

	"github.com/xZenLabs/zen-pm/internal/repo"
)

// Progress stages a package operation reports.
const (
	StageDownloading = "downloading"
	StageInstalling  = "installing"
)

// Progress is how far a package operation has got.
type Progress struct {
	// Package is the package being worked on: the one the operation was
	// started for, or a dependency it installs first.
	Package string
	// Stage is StageDownloading or StageInstalling.
	Stage string
	// Downloaded and Total count the bytes of the current download. Total is
	// -1 when the server did not give a size, and both are 0 outside a
	// download.
	Downloaded int64
	Total      int64
}

type progressHookKey struct{}

// WithProgressHook returns a context under which package operations report
// their progress to hook. A download reports every write, so hook must be
// cheap.
func WithProgressHook(ctx context.Context, hook func(Progress)) context.Context {
	return context.WithValue(ctx, progressHookKey{}, hook)
}

func progressHook(ctx context.Context) func(Progress) {
	hook, _ := ctx.Value(progressHookKey{}).(func(Progress))
	return hook
}

// reportProgress passes progress to ctx's hook, if it has one.
func reportProgress(ctx context.Context, progress Progress) {
	if hook := progressHook(ctx); hook != nil {
		hook(progress)
	}
}

// withDownloadProgress returns a context under which a download of pkgID's
// asset reports its bytes as StageDownloading.
func withDownloadProgress(ctx context.Context, pkgID string) context.Context {
	hook := progressHook(ctx)
	if hook == nil {
		return ctx
	}
	return repo.WithDownloadProgress(ctx, func(done, total int64) {
		hook(Progress{Package: pkgID, Stage: StageDownloading, Downloaded: done, Total: total})
	})
}

// progressOnly returns a context that cannot be cancelled and carries only
// ctx's progress hook, for work inside a critical section that must still
// report how far it has got.
func progressOnly(ctx context.Context) context.Context {
	background := context.Background()
	if hook := progressHook(ctx); hook != nil {
		return WithProgressHook(background, hook)
	}
	return background
}
