//go:build darwin || freebsd || netbsd || openbsd

package sandboxcli

import (
	"fmt"
	"os"

	"golang.org/x/sys/unix"
)

// setRawTerminal puts fd into raw mode and returns a function that restores
// the original termios. See termios_linux.go for the rationale.
func setRawTerminal(fd int) (restore func(), err error) {
	termios, err := unix.IoctlGetTermios(fd, unix.TIOCGETA)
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
	if err := unix.IoctlSetTermios(fd, unix.TIOCSETA, &raw); err != nil {
		return nil, fmt.Errorf("set terminal to raw mode: %w", err)
	}
	return func() {
		_ = unix.IoctlSetTermios(fd, unix.TIOCSETA, &saved)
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
