package sandboxcli

// This file implements the agent-side language hook (KIP-33): `k8e-sandbox-cli
// hook` installs PATH shims for the Python and TypeScript toolchains so that
// any python3 / pip / node / npm / npx / tsx invocation the agent makes on its
// own machine runs in the remote K8E sandbox instead.
//
// The shim itself is a multicall dispatch (the same pattern the k8e binary
// uses for its argv[0] aliases): `hook install` symlinks each interpreter name
// at the k8e-sandbox-cli binary, and cmd/sandboxcli/main.go asks DispatchShim
// before running the CLI. An invocation of `python3 script.py` therefore
// arrives here as argv[0]=="python3" and is translated by langrun into a
// sandbox exec on the agent's session.

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/urfave/cli"
	"github.com/xiaods/k8e/pkg/sandbox/langrun"
)

// hookEnvName selects the hook's behavior for a shimmed invocation:
//
//	"1" (default) run the invocation in the remote sandbox, fail closed when
//	     the sandbox is unreachable;
//	"0"  run the invocation locally (the shim resolves the real interpreter
//	     outside the shim directory and execs it);
//	"auto" run remotely when the gateway answers a probe, else locally.
const hookEnvName = "K8E_SANDBOX_HOOK"

// hookStageMaxMBEnv bounds how much local content one invocation may push
// into the sandbox before running (langrun.DefaultMaxStageBytes by default).
const hookStageMaxMBEnv = "K8E_SANDBOX_STAGE_MAX_MB"

// hookVerboseEnv makes each shimmed invocation print the sandbox it ran in
// (one stderr line), so an agent can see the routing instead of guessing.
const hookVerboseEnv = "K8E_SANDBOX_HOOK_VERBOSE"

// hookMode reports the configured behavior for shimmed invocations.
func hookMode() string {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(hookEnvName))) {
	case "0", "false", "off", "local":
		return "0"
	case "auto":
		return "auto"
	}
	return "1"
}

// HookDir returns the directory the language shims live in:
// $K8E_SANDBOX_HOOK_DIR, otherwise <sandbox data dir>/shims.
func HookDir() (string, error) {
	if dir := strings.TrimSpace(os.Getenv("K8E_SANDBOX_HOOK_DIR")); dir != "" {
		return filepath.Clean(dir), nil
	}
	base, err := dataDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(base, "shims"), nil
}

// resolverExe is the k8e-sandbox-cli binary the shims point at.
func resolverExe() (string, error) {
	exe, err := os.Executable()
	if err != nil {
		return "", fmt.Errorf("resolve this binary: %w", err)
	}
	if resolved, evalErr := filepath.EvalSymlinks(exe); evalErr == nil {
		exe = resolved
	}
	return exe, nil
}

// HookCommand returns the `k8e-sandbox-cli hook` command group (KIP-33).
//
// hook install    symlink the language shims into <sandbox data>/shims and
//
//	print the PATH snippet that activates them;
//
// hook uninstall  remove them;
// hook status     report which interpreters are intercepted, where they
//
//	resolve, and the active hook mode / session;
//
// hook list       list the shim names K8E intercepts.
func HookCommand() cli.Command {
	return cli.Command{
		Name:  "hook",
		Usage: "Route python/typescript invocations on this machine to the K8E sandbox (KIP-33)",
		Subcommands: []cli.Command{
			hookInstallCommand(),
			hookUninstallCommand(),
			hookStatusCommand(),
			hookListCommand(),
		},
	}
}

// hookInstallCommand returns the `hook install` subcommand: write the shims
// and print the PATH snippet that activates them.
func hookInstallCommand() cli.Command {
	return cli.Command{
		Name:  "install",
		Usage: "Install the language shims (python3, node, npm, tsx, …) and print the PATH snippet",
		Flags: []cli.Flag{
			cli.BoolFlag{Name: "force", Usage: "Replace existing shim files even when they point elsewhere"},
		},
		Action: hookInstallAction,
	}
}

// hookUninstallCommand returns the `hook uninstall` subcommand: remove the
// shim directory (the PATH entry in the shell config is the user's to drop).
func hookUninstallCommand() cli.Command {
	return cli.Command{
		Name:   "uninstall",
		Usage:  "Remove the language shims",
		Action: hookUninstallAction,
	}
}

// hookStatusCommand returns the `hook status` subcommand: a JSON report of
// what is installed, what wins on PATH, and the active mode.
func hookStatusCommand() cli.Command {
	return cli.Command{
		Name:   "status",
		Usage:  "Report shim installation, PATH resolution, hook mode and session",
		Action: hookStatusAction,
	}
}

// hookListCommand returns the `hook list` subcommand: the intercepted names
// with their language family and remote binary.
func hookListCommand() cli.Command {
	return cli.Command{
		Name:   "list",
		Usage:  "List the interpreter names the hook intercepts",
		Action: hookListAction,
	}
}

// installShims writes one shim per intercepted name into dir, pointing at exe.
// Existing shims that already point at exe are left alone (idempotent);
// --force replaces anything in the way.
func installShims(dir, exe string, force bool) ([]string, error) {
	if err := os.MkdirAll(dir, 0755); err != nil {
		return nil, fmt.Errorf("create shim dir %s: %w", dir, err)
	}
	var installed []string
	for _, name := range shimFileNames() {
		target := filepath.Join(dir, name)
		if !force {
			if existing, err := os.Readlink(target); err == nil && existing == exe {
				continue // already installed and pointing here
			}
			if _, err := os.Lstat(target); err == nil {
				// A real file (or a foreign symlink) is in the way: never clobber it
				// silently. --force replaces it.
				return nil, fmt.Errorf("%s already exists and is not a k8e hook shim (pass --force to replace it)", target)
			}
		}
		_ = os.Remove(target)
		if err := writeShim(target, exe); err != nil {
			return nil, fmt.Errorf("install %s: %w", name, err)
		}
		installed = append(installed, name)
	}
	return installed, nil
}

// shimFileNames returns the filesystem names of the shims: the interpreter
// names, plus an .exe suffix on Windows where symlinks are not used.
func shimFileNames() []string {
	names := langrun.ShimNames()
	if runtime.GOOS != "windows" {
		return names
	}
	out := make([]string, 0, len(names))
	for _, n := range names {
		out = append(out, n+".exe")
	}
	return out
}

// writeShim creates one shim: a symlink on unix, a small .cmd wrapper on
// Windows (a symlink needs a privilege most agent shells lack).
func writeShim(target, exe string) error {
	if runtime.GOOS == "windows" {
		body := "@echo off\r\n\"" + exe + "\" %*\r\n"
		return os.WriteFile(target, []byte(body), 0644)
	}
	return os.Symlink(exe, target)
}

// shimExeOf resolves which binary a name currently resolves to on PATH, and
// whether that resolution is the hook's own shim directory.
func shimExeOf(name string) (path string, inShimDir bool, err error) {
	dir, derr := HookDir()
	if derr != nil {
		return "", false, derr
	}
	for _, p := range filepath.SplitList(os.Getenv("PATH")) {
		if p == "" {
			p = "."
		}
		candidate := filepath.Join(p, name)
		if runtime.GOOS == "windows" {
			candidate += ".exe"
		}
		if info, serr := os.Stat(candidate); serr != nil || info.IsDir() {
			continue
		}
		abs, aerr := filepath.Abs(candidate)
		if aerr != nil {
			abs = candidate
		}
		return abs, strings.HasPrefix(abs, dir), nil
	}
	return "", false, errors.New("not found on PATH")
}

// pathSnippet returns the shell line that puts the shim directory first on
// PATH, matching the user's shell by file existence (the same heuristic the
// connect command uses for skill discovery).
func pathSnippet(dir string) string {
	if runtime.GOOS == "windows" {
		return fmt.Sprintf("set PATH=%s;%%PATH%%", dir)
	}
	return fmt.Sprintf("export PATH=%s:$PATH", dir)
}

// hookInstallAction writes the shims (idempotent, --force for foreign files)
// and prints the activation snippet.
func hookInstallAction(ctx *cli.Context) error {
	dir, err := HookDir()
	if err != nil {
		return printErrorExit("hook: "+err.Error(), 1)
	}
	exe, err := resolverExe()
	if err != nil {
		return printErrorExit("hook: "+err.Error(), 1)
	}
	installed, err := installShims(dir, exe, ctx.Bool("force"))
	if err != nil {
		return printErrorExit("hook: "+err.Error(), 1)
	}
	fmt.Fprintf(os.Stderr, "✓ k8e language hook installed in %s (%d shims)\n", dir, len(installed))
	if len(installed) == 0 {
		fmt.Fprintln(os.Stderr, "  (all shims were already installed)")
	}
	fmt.Fprintf(os.Stderr, "\nActivate it by putting the shim directory first on PATH:\n\n  %s\n\n", pathSnippet(dir))
	fmt.Fprintln(os.Stderr, "The hook then intercepts every python3 / pip / node / npm / npx / tsx invocation and runs it in the K8E sandbox.")
	fmt.Fprintf(os.Stderr, "Disable it for one command with %s=0, or probe-first with %s=auto.\n", hookEnvName, hookEnvName)
	printJSON(map[string]any{"shim_dir": dir, "installed": installed, "path_snippet": pathSnippet(dir), "mode": hookMode()})
	return nil
}

// hookUninstallAction removes the shim directory.
func hookUninstallAction(ctx *cli.Context) error {
	dir, err := HookDir()
	if err != nil {
		return printErrorExit("hook: "+err.Error(), 1)
	}
	if err := os.RemoveAll(dir); err != nil {
		return printErrorExit("hook: remove "+dir+": "+err.Error(), 1)
	}
	fmt.Fprintf(os.Stderr, "✓ removed the k8e language hook (%s)\n", dir)
	fmt.Fprintln(os.Stderr, "  Remove the PATH entry from your shell configuration to finish.")
	printJSON(map[string]any{"shim_dir": dir, "removed": true})
	return nil
}

// hookStatusAction prints the JSON status report.
func hookStatusAction(ctx *cli.Context) error {
	dir, err := HookDir()
	if err != nil {
		return printErrorExit("hook: "+err.Error(), 1)
	}
	exe, _ := resolverExe()
	status := map[string]any{
		"shim_dir": dir,
		"mode":     hookMode(),
		"resolves": map[string]any{},
	}
	files, ferr := os.ReadDir(dir)
	present := map[string]bool{}
	if ferr == nil {
		for _, f := range files {
			present[f.Name()] = true
		}
	}
	status["installed"] = present

	resolves := map[string]any{}
	for _, name := range langrun.ShimNames() {
		fileName := name
		if runtime.GOOS == "windows" {
			fileName = name + ".exe"
		}
		entry := map[string]any{"installed": present[fileName]}
		if path, inShimDir, serr := shimExeOf(fileName); serr == nil {
			entry["on_path"] = path
			entry["intercepted"] = inShimDir
		} else {
			entry["on_path"] = ""
			entry["intercepted"] = false
		}
		resolves[name] = entry
	}
	status["resolves"] = resolves
	status["exe"] = exe
	printJSON(status)
	return nil
}

// hookListAction prints the intercepted interpreter table.
func hookListAction(ctx *cli.Context) error {
	names := langrun.ShimNames()
	out := make([]map[string]string, 0, len(names))
	for _, n := range names {
		interp, _ := langrun.InterpreterFor(n)
		out = append(out, map[string]string{
			"name":   n,
			"lang":   string(interp.Lang),
			"remote": interp.Remote,
		})
	}
	printJSON(map[string]any{"shims": out})
	return nil
}
