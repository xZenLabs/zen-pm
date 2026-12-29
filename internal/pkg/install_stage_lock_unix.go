//go:build unix

package pkg

import (
	"errors"
	"os"
	"syscall"
)

// claimInstallStage takes a non-blocking exclusive flock on the stage
// directory, so a stale-stage sweep in any process can see it is in use. The
// kernel drops the lock if the process dies. A filesystem without flock
// support leaves the stage unclaimed rather than failing the install.
func claimInstallStage(root *os.Root, stage string) func() {
	dir, err := root.Open(stage)
	if err != nil {
		return func() {}
	}
	if err := syscall.Flock(int(dir.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		dir.Close()
		return func() {}
	}
	return func() { dir.Close() }
}

// installStageOwned reports whether a live install holds the stage's lock.
func installStageOwned(root *os.Root, stage string) bool {
	dir, err := root.Open(stage)
	if err != nil {
		return false
	}
	defer dir.Close()
	err = syscall.Flock(int(dir.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
	if err == nil {
		_ = syscall.Flock(int(dir.Fd()), syscall.LOCK_UN)
		return false
	}
	return errors.Is(err, syscall.EWOULDBLOCK)
}
