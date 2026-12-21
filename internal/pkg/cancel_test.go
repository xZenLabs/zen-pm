package pkg

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/xZenLabs/zen-pm/internal/repo"
	"github.com/xZenLabs/zen-pm/internal/state"
)

type cancelTestPlugin struct {
	manager *Manager
	st      *state.State
	koRoot  string
	// block makes the archive download stall until the request is abandoned.
	block     atomic.Bool
	downloads atomic.Int32
	// started receives once per stalled download.
	started chan struct{}
	// onDownload, when set, runs as the archive is requested.
	onDownload func()
}

func newCancelTestPlugin(t *testing.T) *cancelTestPlugin {
	t.Helper()
	p := &cancelTestPlugin{started: make(chan struct{}, 4)}
	home := filepath.Join(t.TempDir(), "ZenPM")
	t.Setenv("ZENPM_HOME", home)
	koHome := t.TempDir()
	t.Setenv("HOME", koHome)
	koRoot := filepath.Join(koHome, ".config", "koreader")
	if err := os.MkdirAll(filepath.Join(koRoot, "plugins"), 0755); err != nil {
		t.Fatal(err)
	}
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/plugin.koplugin.zip" {
			http.NotFound(w, r)
			return
		}
		p.downloads.Add(1)
		if p.onDownload != nil {
			p.onDownload()
		}
		if p.block.Load() {
			w.Header().Set("Content-Length", "1048576")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("PK"))
			w.(http.Flusher).Flush()
			p.started <- struct{}{}
			<-r.Context().Done()
			return
		}
		_, _ = w.Write(zipContents(t, map[string]string{"plugin.koplugin/_meta.lua": `return { version = "1.0.0" }`}))
	}))
	t.Cleanup(srv.Close)

	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID:        "plugin",
		Name:      "Plugin",
		Version:   "1.0.0",
		Repo:      "ZenLabs",
		Platforms: []string{"koreader"},
		Source:    "https://github.com/owner/plugin",
		Assets:    `[{"arch":"any","asset":"plugin.koplugin.zip","url":"` + srv.URL + `/plugin.koplugin.zip"}]`,
	}}); err != nil {
		t.Fatal(err)
	}
	p.manager, p.st, p.koRoot = New(st, repo.New(st), "host"), st, koRoot
	return p
}

func TestInstallContextStopsDuringDownload(t *testing.T) {
	p := newCancelTestPlugin(t)
	manager, st, koRoot := p.manager, p.st, p.koRoot
	p.block.Store(true)

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- manager.InstallAssetContext(ctx, "plugin", "") }()
	select {
	case <-p.started:
	case <-time.After(5 * time.Second):
		t.Fatal("download did not start")
	}
	cancel()

	var err error
	select {
	case err = <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("install did not stop after cancel")
	}
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v, want context.Canceled", err)
	}
	if n := p.downloads.Load(); n != 1 {
		t.Fatalf("downloads = %d, want 1: a cancelled download must not be retried", n)
	}
	if ok, _ := st.IsInstalled("plugin"); ok {
		t.Fatal("cancelled install was recorded as installed")
	}
	if _, err := os.Stat(filepath.Join(koRoot, "plugins", "plugin.koplugin")); !os.IsNotExist(err) {
		t.Fatalf("cancelled install changed the plugins directory: %v", err)
	}
	if entries, err := os.ReadDir(st.TmpDir); err != nil || len(entries) != 0 {
		t.Fatalf("temporary install files remain: %v, %v", entries, err)
	}
}

func TestInstallContextCancelledBeforeStartChangesNothing(t *testing.T) {
	p := newCancelTestPlugin(t)
	manager, st := p.manager, p.st
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := manager.InstallAssetContext(ctx, "plugin", ""); !errors.Is(err, context.Canceled) {
		t.Fatalf("err = %v, want context.Canceled", err)
	}
	if p.downloads.Load() != 0 {
		t.Fatal("cancelled install downloaded its asset")
	}
	if ok, _ := st.IsInstalled("plugin"); ok {
		t.Fatal("cancelled install was recorded as installed")
	}
}

// Once a reinstall has uninstalled the package it must install it again, even
// if the context is cancelled meanwhile.
func TestReinstallContextFinishesOnceStarted(t *testing.T) {
	p := newCancelTestPlugin(t)
	manager, st, koRoot := p.manager, p.st, p.koRoot
	if err := manager.Install("plugin"); err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var sections []bool
	ctx = WithCriticalHook(ctx, func(entering bool) { sections = append(sections, entering) })
	// The download comes after the uninstall, inside the critical section.
	p.onDownload = cancel
	if err := manager.ReinstallContext(ctx, "plugin", "", ""); err != nil {
		t.Fatalf("reinstall stopped after uninstalling: %v", err)
	}
	if ctx.Err() == nil {
		t.Fatal("test did not cancel during the reinstall")
	}
	if len(sections) != 2 || !sections[0] || sections[1] {
		t.Fatalf("critical sections = %v, want one", sections)
	}
	if ok, _ := st.IsInstalled("plugin"); !ok {
		t.Fatal("plugin is not installed after reinstall")
	}
	if _, err := os.Stat(filepath.Join(koRoot, "plugins", "plugin.koplugin", "_meta.lua")); err != nil {
		t.Fatalf("plugin files missing after reinstall: %v", err)
	}
}

func TestCriticalRunsToEndOnceStarted(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	var events []string
	ctx = WithCriticalHook(ctx, func(entering bool) {
		if entering {
			events = append(events, "enter")
		} else {
			events = append(events, "leave")
		}
	})
	err := critical(ctx, func() error {
		cancel()
		events = append(events, "ran")
		return nil
	})
	if err != nil || len(events) != 3 || events[0] != "enter" || events[1] != "ran" || events[2] != "leave" {
		t.Fatalf("err = %v, events = %v", err, events)
	}

	events = nil
	ran := false
	err = critical(ctx, func() error { ran = true; return nil })
	if !errors.Is(err, context.Canceled) || ran {
		t.Fatalf("critical after cancel: err = %v, ran = %t", err, ran)
	}
	if len(events) != 2 {
		t.Fatalf("hook events = %v, want enter and leave", events)
	}

	// Without a hook a critical section still honours a prior cancel.
	if err := critical(context.Background(), func() error { return nil }); err != nil {
		t.Fatal(err)
	}
}

func TestCancelWhileWaitingForOperationLock(t *testing.T) {
	m := newCancelTestPlugin(t).manager
	if err := m.Install("plugin"); err != nil {
		t.Fatal(err)
	}
	if err := m.lockOperation(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer m.unlockOperation()
	for name, action := range map[string]func(context.Context) error{
		"install":   func(ctx context.Context) error { return m.InstallAssetContext(ctx, "plugin", "") },
		"uninstall": func(ctx context.Context) error { return m.UninstallContext(ctx, "plugin", "") },
		"reinstall": func(ctx context.Context) error { return m.ReinstallContext(ctx, "plugin", "", "") },
	} {
		t.Run(name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
			defer cancel()
			var applied atomic.Bool
			ctx = WithCriticalHook(ctx, func(entering bool) {
				if entering {
					applied.Store(true)
				}
			})
			done := make(chan error, 1)
			go func() { done <- action(ctx) }()
			select {
			case err := <-done:
				if !errors.Is(err, context.DeadlineExceeded) || applied.Load() {
					t.Fatalf("waiting operation returned %v, applied = %t", err, applied.Load())
				}
			case <-time.After(2 * time.Second):
				t.Fatal("cancelled operation still waiting for lock")
			}
		})
	}
}
