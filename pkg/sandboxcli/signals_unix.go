//go:build !windows

package sandboxcli

import (
	"os"
	"os/signal"
	"syscall"
)

// notifyShimSignals subscribes the interactive REPL to window resizes and the
// process-directed signals that must reach the sandbox session. Ctrl-C and
// Ctrl-Z are delivered as input bytes through the PTY instead (raw mode), so
// only the signals the kernel sends to the shim itself are forwarded here.
func notifyShimSignals(ch chan os.Signal) chan os.Signal {
	signal.Notify(ch, syscall.SIGWINCH, syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP)
	return ch
}

// isWindowResize reports whether a forwarded signal is a terminal resize.
func isWindowResize(sig os.Signal) bool {
	return sig == syscall.SIGWINCH
}
