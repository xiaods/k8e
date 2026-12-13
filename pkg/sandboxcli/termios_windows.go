//go:build windows

package sandboxcli

import "fmt"

// setRawTerminal is a no-op on Windows: the console API needs a separate
// console-mode dance, and an interactive REPL falls back to a plain (echoing,
// line-buffered) session. The hook still works for every non-interactive
// invocation, which is the agent's common case.
func setRawTerminal(fd int) (restore func(), err error) {
	return func() {}, fmt.Errorf("raw terminal mode is not implemented on Windows; the interactive REPL will run in line mode")
}

// terminalSize reports the console's window size, or 0,0 when unavailable.
func terminalSize() (rows, cols int) { return 0, 0 }
