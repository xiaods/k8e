//go:build linux

package sandboxcli

import (
	"fmt"
	"os"

	"golang.org/x/sys/unix"
)

// setRawTerminal puts fd into raw mode (no echo, no line editing, signals
// delivered as input bytes) and returns a function that restores the original
// termios. It is how the interactive REPL makes the local terminal a
// transparent front-end for the sandbox's PTY: with raw mode on, Ctrl-C
// arrives as the 0x03 byte, is written to the remote PTY, and the kernel-side
// signal generation happens in the sandbox — exactly what a real terminal
// session does.
func setRawTerminal(fd int) (restore func(), err error) {
	termios, err := unix.IoctlGetTermios(fd, unix.TCGETS)
	if err != nil {
		return nil, fmt.Errorf("read terminal settings: %w", err)
	}
	saved := *termios
	raw := *termios
	raw.Iflag &^= unix.IGNBRK | unix.BRKINT | unix.PARMRK | unix.ISTRIP | unix.INLCR | unix.IGNCR | unix.ICRNL | unix.IXON
	raw.Oflag &^= unix.OPOST
	raw.Lflag &^= unix.ECHO | unix.ECHONL | unix.ICANON | unix.ISIG | unix.IEXTEN
	raw.Cflag &^= unix.CSIZE | unix.PARENB
	raw.Cflag |= unix.CS8
	raw.Cc[unix.VMIN] = 1
	raw.Cc[unix.VTIME] = 0
	if err := unix.IoctlSetTermios(fd, unix.TCSETS, &raw); err != nil {
		return nil, fmt.Errorf("set terminal to raw mode: %w", err)
	}
	return func() {
		_ = unix.IoctlSetTermios(fd, unix.TCSETS, &saved)
	}, nil
}

// terminalSize reports the terminal's window size in rows/columns.
func terminalSize() (rows, cols int) {
	ws, err := unix.IoctlGetWinsize(int(os.Stdout.Fd()), unix.TIOCGWINSZ)
	if err != nil {
		return 0, 0
	}
	return int(ws.Row), int(ws.Col)
}
