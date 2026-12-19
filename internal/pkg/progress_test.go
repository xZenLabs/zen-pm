package pkg

import (
	"context"
	"sync"
	"testing"
)

type progressRecorder struct {
	mu     sync.Mutex
	events []Progress
}

func (r *progressRecorder) hook(progress Progress) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.events = append(r.events, progress)
}

// stages returns each stage in the order first reported.
func (r *progressRecorder) stages() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	var stages []string
	for _, event := range r.events {
		if len(stages) == 0 || stages[len(stages)-1] != event.Stage {
			stages = append(stages, event.Stage)
		}
	}
	return stages
}

func (r *progressRecorder) lastDownload() (Progress, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for i := len(r.events) - 1; i >= 0; i-- {
		if r.events[i].Stage == StageDownloading {
			return r.events[i], true
		}
	}
	return Progress{}, false
}

func TestInstallReportsDownloadThenInstall(t *testing.T) {
	p := newCancelTestPlugin(t)
	var recorder progressRecorder
	ctx := WithProgressHook(context.Background(), recorder.hook)
	if err := p.manager.InstallAssetContext(ctx, "plugin", ""); err != nil {
		t.Fatal(err)
	}
	stages := recorder.stages()
	if len(stages) != 2 || stages[0] != StageDownloading || stages[1] != StageInstalling {
		t.Fatalf("stages = %v, want downloading then installing", stages)
	}
	last, ok := recorder.lastDownload()
	if !ok || last.Package != "plugin" || last.Downloaded <= 0 || last.Total != last.Downloaded {
		t.Fatalf("last download progress = %#v, want the whole archive", last)
	}
}

// A reinstall runs its install inside a critical section with a context that
// cannot be cancelled; it must still report progress.
func TestReinstallReportsProgress(t *testing.T) {
	p := newCancelTestPlugin(t)
	if err := p.manager.Install("plugin"); err != nil {
		t.Fatal(err)
	}
	var recorder progressRecorder
	ctx := WithProgressHook(context.Background(), recorder.hook)
	if err := p.manager.ReinstallContext(ctx, "plugin", "", ""); err != nil {
		t.Fatal(err)
	}
	if _, ok := recorder.lastDownload(); !ok {
		t.Fatalf("reinstall reported no download: %v", recorder.stages())
	}
}

func TestProgressOnlyDropsCancellation(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	called := false
	ctx = WithProgressHook(ctx, func(Progress) { called = true })
	ctx = WithCriticalHook(ctx, func(bool) { t.Fatal("critical hook carried over") })
	inner := progressOnly(ctx)
	if inner.Err() != nil {
		t.Fatal("progressOnly kept the cancellation")
	}
	if err := critical(inner, func() error { return nil }); err != nil {
		t.Fatal(err)
	}
	reportProgress(inner, Progress{Stage: StageInstalling})
	if !called {
		t.Fatal("progressOnly dropped the progress hook")
	}
}
