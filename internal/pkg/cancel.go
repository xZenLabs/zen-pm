package pkg

import "context"

// Package operations can be cancelled while they only read or download, but
// never while they change files or installed-state records: a half-written
// plugin or a package uninstalled for a reinstall that never happens would be
// worse than finishing. Those steps run as critical sections, and the caller
// that owns the context's cancel function learns of them through a hook so it
// can hold a cancellation back until the section ends.

type criticalHookKey struct{}

// WithCriticalHook returns a context that reports each critical section to
// hook: hook(true) as one starts and hook(false) once it has ended. A caller
// that cancels the context while a section runs should wait for hook(false),
// so the operation stops at the next point where stopping leaves no partial
// change.
func WithCriticalHook(ctx context.Context, hook func(entering bool)) context.Context {
	return context.WithValue(ctx, criticalHookKey{}, hook)
}

// critical runs fn as a critical section, unless ctx was cancelled first.
// fn must not be given ctx: anything it calls runs to completion.
func critical(ctx context.Context, fn func() error) error {
	if hook, ok := ctx.Value(criticalHookKey{}).(func(bool)); ok && hook != nil {
		hook(true)
		defer hook(false)
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return fn()
}
