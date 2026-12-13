//go:build windows

package sandboxcli

import "os"

// notifyShimSignals subscribes the interactive REPL to the process-directed
// signals only; Windows has no SIGWINCH (the console raises a
// WINDOW_BUFFER_SIZE_EVENT on the input stream, which the byte path already
// forwards as input).
func notifyShimSignals(ch chan os.Signal) chan os.Signal {
	return ch
}

// isWindowResize is always false on Windows.
func isWindowResize(sig os.Signal) bool {
	return false
}
