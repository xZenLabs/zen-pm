//go:build !unix

package pkg

import "os"

// Without flock, ownership is unknown and the sweep falls back to age alone.
func claimInstallStage(*os.Root, string) func() { return func() {} }

func installStageOwned(*os.Root, string) bool { return false }
