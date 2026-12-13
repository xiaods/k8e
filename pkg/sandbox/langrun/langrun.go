// Package langrun is the single place that knows how Python and TypeScript
// code runs inside a K8E sandbox.
//
// KIP-33 re-scopes the E2B compatibility surface (KIP-18) to the two official
// SDKs K8E supports — the Python SDK and the TypeScript/JavaScript SDK — and
// adds an agent-side hook that intercepts python/typescript invocations on the
// agent's own machine and routes them to a remote sandbox. Both sides must
// answer the same question — "what does this interpreter invocation become
// inside a sandbox pod?" — so the answer lives here and is shared:
//
//   - the E2B server (pkg/sandbox/e2b) classifies SDK-submitted commands and
//     applies the workspace-redirect environment the sandbox image expects;
//   - the agent hook (pkg/sandboxcli shim/hook) plans a local argv into a
//     sandbox exec: staging the script, mapping paths, deciding when the
//     invocation needs a controlling terminal.
//
// The sandbox image (sandbox/Dockerfile) ships exactly one Python and one
// Node toolchain: python3 + pip (venv at /workspace/.venv), node + npm + npx,
// and tsx + tsc for TypeScript. Everything in the interpreter table below is
// what "support Python and TypeScript" concretely means; interpreters the
// image does not ship are not shimmed and are honestly reported as
// unsupported rather than silently mis-executed.
package langrun

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// Language is the runtime family a command runs in. It is the value carried
// on ExecRequest.language and used by the hook to pick staging rules.
type Language string

// Language values are the runtime families the sandbox can run. The zero
// value is the unknown family, which classifies to bash (the honest default
// for a shell command that names no supported interpreter).
const (
	// LangUnknown is the zero value: no supported interpreter was named, so
	// the command classifies to bash (the honest default for a shell command).
	LangUnknown Language = ""
	// LangBash is a shell command — supported as a command language, not as
	// one of the two SDK languages.
	LangBash Language = "bash"
	// LangPython is the Python toolchain (python3 / pip).
	LangPython Language = "python"
	// LangTypeScript is the TypeScript toolchain (tsx, tsc, ts-node).
	LangTypeScript Language = "ts"
	// LangJavaScript is the Node toolchain (node / npm / npx); the E2B
	// TypeScript SDK lands here because it runs on node.
	LangJavaScript Language = "node"
)

// String returns the wire form (ExecRequest.language).
func (l Language) String() string { return string(l) }

// IsScripting reports whether the language is one of the two supported
// runtimes (Python or the Node/TypeScript family). Bash is a supported
// *command* language but is not a "supported SDK language".
func (l Language) IsScripting() bool {
	switch l {
	case LangPython, LangTypeScript, LangJavaScript:
		return true
	}
	return false
}

// SandboxDefaultPath mirrors sandboxd's built-in PATH default
// (sandboxd/src/exec.zig buildEnvp). Per-call env overrides the sandboxd
// default wholesale, so any caller that touches PATH must carry the sandbox
// defaults with it or the interpreter becomes unresolvable in the pod.
const SandboxDefaultPath = "/workspace/.venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

// nodeGlobalBin is where the npm prefix redirect (below) installs binaries.
const nodeGlobalBin = "/workspace/.npm-global/bin"

// NodeWorkspaceEnv is the Node toolchain workspace redirect — KIP-13 Layer 1.
// sandboxd implements the Python half of KIP-13 (the lazy venv) but not the
// npm half, so the language layer applies it: the sandbox root is read-only,
// and without the redirect every `npm install` dies writing ~/.npm and every
// `npm install -g` dies writing /usr/lib/node_modules.
func NodeWorkspaceEnv() map[string]string {
	return map[string]string{
		"npm_config_cache":  "/workspace/.cache/npm",
		"npm_config_prefix": "/workspace/.npm-global",
		"PATH":              nodeGlobalBin + ":" + SandboxDefaultPath,
	}
}

// PythonWorkspaceEnv is the Python half of the workspace redirect. sandboxd
// already defaults PATH/VIRTUAL_ENV to the workspace venv, so returning nil
// from EnvFor is the honest choice: re-sending them as per-call env would
// let a caller's own PATH override win silently against the sandbox default.
func PythonWorkspaceEnv() map[string]string {
	return map[string]string{
		"VIRTUAL_ENV": "/workspace/.venv",
		"PATH":        SandboxDefaultPath,
	}
}

// EnvFor returns the workspace-redirect environment for a language, or nil
// when the language needs none (bash runs with sandboxd's defaults).
func EnvFor(lang Language) map[string]string {
	switch lang {
	case LangJavaScript, LangTypeScript:
		return NodeWorkspaceEnv()
	}
	return nil
}

// MergeEnv applies a language environment as the base layer with the caller's
// per-call env winning per key. Callers that set PATH take responsibility for
// it, which is exactly the precedence the E2B SDK's commands.run(envs=…)
// documents.
func MergeEnv(langEnv, callEnv map[string]string) map[string]string {
	if len(langEnv) == 0 {
		return callEnv
	}
	merged := make(map[string]string, len(langEnv)+len(callEnv))
	for k, v := range langEnv {
		merged[k] = v
	}
	for k, v := range callEnv {
		merged[k] = v
	}
	return merged
}

// ── Interpreter table ───────────────────────────────────────────────────────

// Kind says what an entry in the table does.
type Kind int

// Kind says what an entry in the interpreter table does: an interpreter runs
// code, a package manager manages dependencies or runs project tasks.
const (
	// KindInterpreter runs code (python3, node, tsx).
	KindInterpreter Kind = iota
	// KindPackage manages dependencies or runs project tasks
	// (pip, npm). It never takes a script argument.
	KindPackage
)

// Interpreter describes one shimmed binary.
type Interpreter struct {
	// Name is the canonical invocation name (argv[0] basename).
	Name string
	// Lang is the language family the binary belongs to.
	Lang Language
	// Kind is interpreter vs package manager.
	Kind Kind
	// Remote is the binary name used inside the sandbox. The image ships one
	// toolchain; `python`/`py` become python3 and `ts-node` becomes tsx so the
	// supported runtimes are addressed by the names the image actually has.
	Remote string
	// ValueFlags are short flags that consume the following argument, so the
	// script detector does not mistake their values for script paths
	// (python3 -c script.py must not stage "script.py").
	ValueFlags []string
	// LongValueFlags are the --long forms of ValueFlags.
	LongValueFlags []string
	// ScriptExt is the extension used when the script arrives on stdin
	// (python3 < foo.py, node - < file.js).
	ScriptExt string
}

// interpreters is the complete list of what the agent hook intercepts and
// what the E2B layer treats as a supported language invocation. Anything not
// here is unsupported (ruby, perl, go, rust …) and is reported honestly.
var interpreters = []Interpreter{
	{
		Name: "python3", Lang: LangPython, Kind: KindInterpreter, Remote: "python3",
		ValueFlags: []string{"-c", "-m", "-W", "-X"}, LongValueFlags: []string{"--check"}, ScriptExt: ".py",
	},
	{
		Name: "python", Lang: LangPython, Kind: KindInterpreter, Remote: "python3",
		ValueFlags: []string{"-c", "-m", "-W", "-X"}, LongValueFlags: []string{"--check"}, ScriptExt: ".py",
	},
	{
		Name: "py", Lang: LangPython, Kind: KindInterpreter, Remote: "python3",
		ValueFlags: []string{"-c", "-m", "-W", "-X"}, ScriptExt: ".py",
	},
	{
		Name: "pip", Lang: LangPython, Kind: KindPackage, Remote: "pip",
		ValueFlags: []string{"-r", "-c"}, LongValueFlags: []string{"--requirement", "--constraint"},
	},
	{
		Name: "pip3", Lang: LangPython, Kind: KindPackage, Remote: "pip3",
		ValueFlags: []string{"-r", "-c"}, LongValueFlags: []string{"--requirement", "--constraint"},
	},
	{
		Name: "node", Lang: LangJavaScript, Kind: KindInterpreter, Remote: "node",
		ValueFlags: []string{"-e", "-p", "-r"}, LongValueFlags: []string{"--eval", "--print", "--require"}, ScriptExt: ".js",
	},
	{
		Name: "nodejs", Lang: LangJavaScript, Kind: KindInterpreter, Remote: "node",
		ValueFlags: []string{"-e", "-p", "-r"}, LongValueFlags: []string{"--eval", "--print", "--require"}, ScriptExt: ".js",
	},
	{
		Name: "npm", Lang: LangJavaScript, Kind: KindPackage, Remote: "npm",
	},
	{
		Name: "npx", Lang: LangJavaScript, Kind: KindInterpreter, Remote: "npx",
	},
	{
		Name: "tsx", Lang: LangTypeScript, Kind: KindInterpreter, Remote: "tsx",
		ValueFlags: []string{"-e", "-p", "-r"}, LongValueFlags: []string{"--eval", "--print", "--require"}, ScriptExt: ".ts",
	},
	{
		Name: "ts-node", Lang: LangTypeScript, Kind: KindInterpreter, Remote: "tsx",
		ValueFlags: []string{"-e"}, LongValueFlags: []string{"--eval"}, ScriptExt: ".ts",
	},
}

// ErrUnsupported is returned for an interpreter K8E does not support. The
// message names the supported set instead of failing opaquely.
var ErrUnsupported = fmt.Errorf("langrun: unsupported interpreter (K8E supports the Python and TypeScript/Node toolchains: python3, pip, node, npm, npx, tsx)")

// InterpreterFor looks an interpreter up by invocation name.
func InterpreterFor(name string) (Interpreter, bool) {
	for _, i := range interpreters {
		if i.Name == name {
			return i, true
		}
	}
	return Interpreter{}, false
}

// IsShimName reports whether name is one of the binaries the agent hook
// intercepts (the multicall dispatch in cmd/sandboxcli).
func IsShimName(name string) bool {
	_, ok := InterpreterFor(name)
	return ok
}

// ShimNames returns every intercepted binary name, in table order, for
// `hook status` and `hook list`.
func ShimNames() []string {
	out := make([]string, 0, len(interpreters))
	for _, i := range interpreters {
		out = append(out, i.Name)
	}
	return out
}

// ── Command classification (E2B server side) ───────────────────────────────

// ClassifyCommand labels a shell command string with the language of the
// program it runs. The E2B SDKs submit `/bin/bash -l -c <command>`; the label
// drives the workspace-redirect environment (EnvFor) and the command views.
//
// The classification is deliberately conservative: a command is Python when
// its first word (or the word after env assignments) is one of the Python
// binaries, Node/TypeScript likewise. Everything else — including pipelines
// and compound commands, which can name two languages — is bash, which is
// the honest answer for a classifier that must pick one.
func ClassifyCommand(cmd string) Language {
	words := fieldWords(cmd)
	for len(words) > 0 {
		word := words[0]
		words = words[1:]
		// Env assignments before the command (FOO=bar python3 …) are skipped.
		if isEnvAssignment(word) {
			continue
		}
		base := baseOf(word)
		if interp, ok := InterpreterFor(base); ok {
			return interp.Lang
		}
		// `bash -lc "python3 x.py"` is the E2B SDK's own shape.
		if base == "sh" || base == "bash" {
			if lang := classifyShellWords(words); lang != LangUnknown {
				return lang
			}
		}
		return LangBash
	}
	return LangBash
}

// fieldWords splits a shell command into words on whitespace, honoring
// quoting enough to not read the code inside `-c 'python …'` as a command.
func fieldWords(cmd string) []string {
	var words []string
	var cur strings.Builder
	inSingle, inDouble := false, false
	flush := func() {
		if cur.Len() > 0 {
			words = append(words, cur.String())
			cur.Reset()
		}
	}
	for i := 0; i < len(cmd); i++ {
		c := cmd[i]
		switch {
		case inSingle:
			if c == '\'' {
				inSingle = false
			} else {
				cur.WriteByte(c)
			}
		case inDouble:
			if c == '"' {
				inDouble = false
			} else {
				cur.WriteByte(c)
			}
		case c == '\'':
			inSingle = true
		case c == '"':
			inDouble = true
		case c == ' ' || c == '\t' || c == '\n':
			flush()
		default:
			cur.WriteByte(c)
		}
	}
	flush()
	return words
}

// isEnvAssignment reports whether a word is a shell environment assignment
// (`FOO=bar`), which the command classifier skips when looking for the command.
func isEnvAssignment(word string) bool {
	i := strings.IndexByte(word, '=')
	if i <= 0 {
		return false
	}
	for _, r := range word[:i] {
		if !(r == '_' || (r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9')) {
			return false
		}
	}
	return true
}

// classifyShellWords inspects the words after `bash`/`sh` for a -c value and
// classifies that value the same way. `bash -lc "python3 x.py"` is Python.
func classifyShellWords(words []string) Language {
	for i := 0; i < len(words); i++ {
		w := words[i]
		if w == "-c" && i+1 < len(words) {
			return ClassifyCommand(words[i+1])
		}
		if strings.HasPrefix(w, "-") && !strings.HasPrefix(w, "--") && strings.Contains(w, "c") && len(w) > 2 && i+1 < len(words) {
			// `bash -lc cmd`: a combined flag whose value is the next word.
			return ClassifyCommand(words[i+1])
		}
	}
	return LangUnknown
}

// baseOf strips a word down to the binary name the interpreter table is keyed
// on (`/usr/bin/python3` → `python3`).
func baseOf(word string) string {
	// Strip a leading env-assignment prefix that survived fieldWords (FOO=bar).
	if i := strings.IndexByte(word, '='); i > 0 && isEnvAssignment(word) {
		word = word[i+1:]
	}
	if i := strings.LastIndex(word, "/"); i >= 0 {
		word = word[i+1:]
	}
	return word
}

// ── Execution planning (agent hook side) ───────────────────────────────────

// DefaultMaxStageBytes bounds how much local file content one invocation may
// push into the sandbox before it runs (the hook's guard against staging a
// monorepo). Over the limit the staging is refused with an actionable error
// rather than silently truncated.
const DefaultMaxStageBytes = 256 << 20

// FileFacts is the minimal stat result the planner consumes. It exists (with
// PlanOptions.Stat) so the planner is unit-testable without a filesystem.
type FileFacts struct {
	Exists    bool
	IsDir     bool
	IsRegular bool
	Size      int64
}

// StageFile is one piece of local content that must exist in the sandbox
// before the command runs. It is either file-backed (Local, absolute) or
// in-memory (Data, used for stdin scripts).
type StageFile struct {
	Local  string
	Remote string
	Data   []byte
}

// Plan is the sandbox-side execution plan for one local interpreter
// invocation.
type Plan struct {
	// Lang is the language family of the invocation.
	Lang Language
	// Command is the shell command line executed in the sandbox.
	Command string
	// Workdir is the sandbox working directory ("" means /workspace).
	Workdir string
	// Env is the per-call env (language redirect merged under caller values).
	Env map[string]string
	// Stage is the local content to push before exec, in push order.
	Stage []StageFile
	// Interactive reports that the invocation needs a controlling terminal
	// (a bare `python3` REPL on a TTY). Callers run it through the PTY
	// terminal primitive (KIP-19) instead of a pipe-based exec.
	Interactive bool
}

// PlanOptions supplies the local context the planner needs.
type PlanOptions struct {
	// Cwd is the absolute local working directory of the invocation.
	Cwd string
	// StdinIsTTY reports whether stdin is a terminal, which makes a bare
	// interpreter invocation interactive instead of a stdin script.
	StdinIsTTY bool
	// StdinScript carries the invocation's stdin bytes when it is not a TTY.
	// The planner decides whether they are the program (see PlanInterpreter):
	// a bare interpreter with no arguments reads its program from stdin,
	// exactly as the local interpreter does; an invocation with arguments
	// never does.
	StdinScript []byte
	// MaxStageBytes bounds staged content; 0 means DefaultMaxStageBytes.
	MaxStageBytes int64
	// Stat resolves a local path for the planner. nil means os.Stat.
	Stat func(path string) FileFacts
}

// stat resolves a path with the injected stat function (os.Stat in
// production), so the planner is testable without a filesystem.
func (o *PlanOptions) stat(path string) FileFacts {
	if o.Stat != nil {
		return o.Stat(path)
	}
	info, err := os.Stat(path)
	if err != nil {
		return FileFacts{}
	}
	return FileFacts{Exists: true, IsDir: info.IsDir(), IsRegular: info.Mode().IsRegular(), Size: info.Size()}
}

// maxStage returns the effective staging ceiling for this plan (the explicit
// value, or the package default).
func (o *PlanOptions) maxStage() int64 {
	if o.MaxStageBytes > 0 {
		return o.MaxStageBytes
	}
	return DefaultMaxStageBytes
}

// PlanInterpreter maps a local interpreter argv onto a sandbox exec plan.
//
// The mapping preserves argv verbatim except for the one transformation that
// remote execution requires: local file arguments are staged into the sandbox
// workspace and their path is rewritten to the staged path. Everything else —
// flags, flags' values, trailing arguments — reaches the sandbox interpreter
// exactly as the caller wrote it, so `python3 -u -O train.py --lr 1e-4` runs
// in the pod with the same argv.
func PlanInterpreter(argv []string, opt PlanOptions) (*Plan, error) {
	if len(argv) == 0 {
		return nil, fmt.Errorf("langrun: empty invocation")
	}
	name := filepath.Base(argv[0])
	interp, ok := InterpreterFor(name)
	if !ok {
		return nil, ErrUnsupported
	}
	args := argv[1:]
	cwd := opt.Cwd
	if cwd == "" {
		cwd, _ = os.Getwd()
	}

	if interp.Kind == KindPackage {
		return planPackage(interp, args, cwd, &opt)
	}
	// npx's first positional is a package name, never a local program: it is
	// always argv-verbatim (and never a REPL or a stdin script).
	if interp.Remote == "npx" {
		return &Plan{
			Lang:    interp.Lang,
			Env:     EnvFor(interp.Lang),
			Command: shellJoin(append([]string{interp.Remote}, args...)),
		}, nil
	}

	scriptIdx, scriptLocal := findScriptArg(interp, args, &opt)

	plan := &Plan{
		Lang: interp.Lang,
		Env:  EnvFor(interp.Lang),
	}

	// A script from stdin: `python3 -`, `node -`, or a bare invocation whose
	// stdin is not a terminal (the local interpreter's own rule: with no
	// other program source, stdin IS the program).
	if scriptIdx >= 0 && scriptLocal == "-" {
		return planScriptFromStdin(interp, args, scriptIdx, &opt, plan)
	}
	// A script file: when the invocation sits in a project directory the
	// whole project stages (so the script's data files travel with it);
	// otherwise only the script itself.
	if scriptIdx >= 0 {
		return planScriptFile(interp, args, scriptIdx, scriptLocal, cwd, &opt, plan)
	}
	// Inline code (-c / -e) or an invocation with arguments: argv verbatim.
	// `python3 -m pytest`, `node --version` and `python3 -i` all have a
	// program source that is not stdin, so the planner never stages a
	// program for them.
	if len(args) > 0 {
		return planWithArgs(interp, args, &opt, plan)
	}
	// Bare interpreter: a TTY makes it the interactive REPL; piped stdin
	// makes the stdin bytes the program.
	if opt.StdinIsTTY {
		plan.Interactive = true
		plan.Command = shellQuote(interp.Remote)
		return plan, nil
	}
	return planScriptFromStdin(interp, args, -1, &opt, plan)
}

// planScriptFromStdin stages the stdin bytes as the program and rewrites the
// argv entry that named stdin (scriptIdx < 0: a bare invocation with no argv
// entry to rewrite — the staged file is appended).
func planScriptFromStdin(interp Interpreter, args []string, scriptIdx int, opt *PlanOptions, plan *Plan) (*Plan, error) {
	remote, err := stageStdin(interp, opt, plan)
	if err != nil {
		return nil, err
	}
	if scriptIdx < 0 {
		plan.Command = shellJoin(append([]string{interp.Remote, remote}, args...))
		return plan, nil
	}
	plan.Command = shellJoin(append([]string{interp.Remote}, rewriteArg(args, scriptIdx, remote)...))
	return plan, nil
}

// planScriptFile stages the script named by args[scriptIdx] (together with
// its project, when the invocation sits in one) and rewrites that argv entry
// to the staged path.
func planScriptFile(interp Interpreter, args []string, scriptIdx int, scriptLocal, cwd string, opt *PlanOptions, plan *Plan) (*Plan, error) {
	remote, err := stageScript(scriptLocal, cwd, opt, plan)
	if err != nil {
		return nil, err
	}
	plan.Command = shellJoin(append([]string{interp.Remote}, rewriteArg(args, scriptIdx, remote)...))
	return plan, nil
}

// planWithArgs carries an argv that names its own program source (inline code,
// a module, flags) verbatim — except `python3 -i`, which asks for the REPL.
func planWithArgs(interp Interpreter, args []string, opt *PlanOptions, plan *Plan) (*Plan, error) {
	if forcesInteractive(interp, args) && opt.StdinIsTTY {
		plan.Interactive = true
		plan.Command = shellQuote(interp.Remote)
		return plan, nil
	}
	plan.Command = shellJoin(append([]string{interp.Remote}, args...))
	return plan, nil
}

// rewriteArg returns a copy of args with args[idx] replaced by value.
func rewriteArg(args []string, idx int, value string) []string {
	out := make([]string, len(args))
	copy(out, args)
	out[idx] = value
	return out
}

// findScriptArg returns the index (into args) and the absolute local path of
// the script argument, or (-1, ""). A positional is a script when it is `-` or
// an existing regular file, resolved against the invocation's cwd. Arguments
// consumed by a value flag are never positional, and directories never count
// (python3 tests/ is an argument, not a script).
func findScriptArg(interp Interpreter, args []string, opt *PlanOptions) (int, string) {
	skipNext := false
	for i, a := range args {
		if skipNext {
			skipNext = false
			continue
		}
		if a == "--" {
			break
		}
		if a == "-" {
			return i, "-"
		}
		if strings.HasPrefix(a, "-") && a != "-" {
			if isValueFlag(interp, a) {
				skipNext = true
			}
			continue
		}
		candidate := resolveLocal(a, opt.Cwd)
		if facts := opt.stat(candidate); facts.Exists && facts.IsRegular {
			return i, candidate
		}
	}
	return -1, ""
}

// resolveLocal makes a possibly-relative path absolute against the invocation's
// cwd, so staging and stat see the file the caller meant.
func resolveLocal(path, cwd string) string {
	if filepath.IsAbs(path) {
		return filepath.Clean(path)
	}
	if cwd == "" {
		cwd, _ = os.Getwd()
	}
	return filepath.Join(cwd, path)
}

// isValueFlag reports whether a short or long flag consumes the next argument.
func isValueFlag(interp Interpreter, arg string) bool {
	if strings.HasPrefix(arg, "--") {
		if strings.Contains(arg, "=") {
			return false // `--flag=value` consumes nothing.
		}
		for _, f := range interp.LongValueFlags {
			if arg == f {
				return true
			}
		}
		return false
	}
	for _, f := range interp.ValueFlags {
		if arg == f {
			return true
		}
	}
	return false
}

// forcesInteractive reports whether the argv asks for the interactive REPL
// even though it carries flags: python's -i is the documented form.
func forcesInteractive(interp Interpreter, args []string) bool {
	if interp.Lang != LangPython {
		return false
	}
	for _, a := range args {
		if a == "-i" || a == "--interactive" {
			return true
		}
	}
	return false
}

// stageStdin adds the stdin script to the plan and returns its sandbox path.
func stageStdin(interp Interpreter, opt *PlanOptions, plan *Plan) (string, error) {
	if opt.StdinScript == nil {
		return "", fmt.Errorf("langrun: %s reads a script from stdin but no stdin was provided", interp.Name)
	}
	remote := "/workspace/_k8e_stdin" + interp.ScriptExt
	plan.Stage = append(plan.Stage, StageFile{Remote: remote, Data: opt.StdinScript})
	return remote, nil
}

// projectMarkers identify a directory as a Python/TypeScript project whose
// manifest files must travel with the invocation.
var projectMarkers = []string{
	"package.json", "pyproject.toml", "requirements.txt", "setup.py", "tsconfig.json", "Pipfile",
}

// projectOf returns the nearest ancestor of cwd (starting with cwd itself)
// that carries a real project marker, plus its basename for the staged path.
// Returns ("", "") when the invocation is not inside a project, in which
// case only the explicit file arguments are staged.
func projectOf(cwd string, opt *PlanOptions) (string, string) {
	dir := cwd
	for depth := 0; depth < 8 && dir != "" && dir != string(filepath.Separator); depth++ {
		for _, marker := range projectMarkers {
			path := filepath.Join(dir, marker)
			facts := opt.stat(path)
			if !facts.Exists || facts.IsDir || facts.Size == 0 {
				continue
			}
			return dir, filepath.Base(dir)
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	return "", ""
}

// stageScript stages the script a positional argument named, together with
// its project when the invocation sits in one, and returns the sandbox path
// the argv entry must be rewritten to.
func stageScript(scriptLocal, cwd string, opt *PlanOptions, plan *Plan) (string, error) {
	abs, err := filepath.Abs(scriptLocal)
	if err != nil {
		return "", fmt.Errorf("stage %s: %w", scriptLocal, err)
	}
	facts := opt.stat(abs)
	if !facts.Exists {
		return "", fmt.Errorf("stage %s: file not found", scriptLocal)
	}
	if !facts.IsRegular {
		return "", fmt.Errorf("stage %s: not a regular file", scriptLocal)
	}
	if facts.Size > opt.maxStage() {
		return "", fmt.Errorf("stage %s: %d bytes exceeds the %d-byte staging limit", scriptLocal, facts.Size, opt.maxStage())
	}

	if root, name := projectOf(cwd, opt); root != "" {
		if err := stageDir(root, "/workspace/"+name, opt, plan); err != nil {
			return "", err
		}
		// Run inside the staged copy so the script's sibling data files and
		// relative imports resolve exactly as they did locally.
		plan.Workdir = "/workspace/" + name
		if rel, err := filepath.Rel(root, abs); err == nil && !strings.HasPrefix(rel, "..") {
			return "/workspace/" + name + "/" + filepath.ToSlash(rel), nil
		}
		// The script lives outside the project: stage it on its own, but keep
		// the project's staged workdir (relative data files still resolve).
		if remote, err := appendStagedFile(abs, cwd, opt, plan); err == nil {
			return remote, nil
		}
		return "/workspace/" + filepath.Base(abs), nil
	}

	return appendStagedFile(abs, cwd, opt, plan)
}

// appendStagedFile adds a single local file to the plan (deduplicated by
// sandbox path) and returns its sandbox path.
func appendStagedFile(abs, cwd string, opt *PlanOptions, plan *Plan) (string, error) {
	remote := remoteFor(abs, cwd)
	if !hasStageEntry(plan, remote) {
		plan.Stage = append(plan.Stage, StageFile{Local: abs, Remote: remote})
	}
	return remote, nil
}

// remoteFor maps a local absolute path onto a sandbox path. A file inside the
// invocation's cwd keeps its relative path (train.py → /workspace/train.py,
// pkg/lib.py → /workspace/pkg/lib.py); a file outside it lands under
// /workspace with just its basename so the sandbox path is always real.
func remoteFor(abs, cwd string) string {
	if cwd != "" {
		if rel, err := filepath.Rel(cwd, abs); err == nil && !strings.HasPrefix(rel, "..") {
			return "/workspace/" + filepath.ToSlash(rel)
		}
	}
	return "/workspace/" + filepath.Base(abs)
}

// planPackage plans a package-manager invocation (pip/npm). It stages the
// file arguments pip's flags name and, when the invocation sits in a project
// directory, stages the project so package.json / requirements stay in one
// piece.
func planPackage(interp Interpreter, args []string, cwd string, opt *PlanOptions) (*Plan, error) {
	plan := &Plan{
		Lang: interp.Lang,
		Env:  EnvFor(interp.Lang),
	}
	root, name := projectOf(cwd, opt)
	if root != "" {
		if err := stageDir(root, "/workspace/"+name, opt, plan); err != nil {
			return nil, err
		}
		plan.Workdir = "/workspace/" + name
	}

	// pip file arguments (-r requirements.txt, -c constraints.txt) are
	// rewritten to their staged paths. Inside a staged project the file is
	// already there (a relative value resolves under the staged workdir), so
	// only files outside the project are staged individually.
	argv2 := make([]string, len(args))
	copy(argv2, args)
	for i := 0; i+1 < len(argv2); i++ {
		if !isValueFlag(interp, argv2[i]) {
			continue
		}
		val := resolveLocal(argv2[i+1], cwd)
		facts := opt.stat(val)
		if !facts.Exists || !facts.IsRegular {
			continue
		}
		if root != "" {
			if rel, err := filepath.Rel(root, val); err == nil && !strings.HasPrefix(rel, "..") {
				continue // travels with the staged project
			}
		}
		remote, err := appendStagedFile(val, cwd, opt, plan)
		if err != nil {
			return nil, err
		}
		argv2[i+1] = remote
	}
	plan.Command = shellJoin(append([]string{interp.Remote}, argv2...))
	return plan, nil
}

// stageDir stages a bounded view of a local directory tree into the sandbox
// at a destination root. Dependency caches and build output are skipped: the
// sandbox reinstalls them (that is the point of running remotely), and
// shipping them would dwarf every legitimate project.
func stageDir(root, remoteRoot string, opt *PlanOptions, plan *Plan) error {
	var total int64
	return walkStage(root, root, remoteRoot, opt, plan, &total)
}

// walkStage is stageDir's recursive worker: it walks one directory level,
// skips dependency caches and noise files, enforces the running staging total
// against the ceiling, and appends every kept file to the plan.
func walkStage(root, dir, remoteRoot string, opt *PlanOptions, plan *Plan, total *int64) error {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return fmt.Errorf("stage %s: %w", root, err)
	}
	for _, e := range entries {
		local := filepath.Join(dir, e.Name())
		remote := remoteRoot + "/" + e.Name()
		if e.IsDir() {
			if skipStageDir(e.Name()) {
				continue
			}
			if err := walkStage(root, local, remote, opt, plan, total); err != nil {
				return err
			}
			continue
		}
		if skipStageFile(e.Name()) {
			continue
		}
		info, err := e.Info()
		if err != nil {
			continue
		}
		if *total+info.Size() > opt.maxStage() {
			return fmt.Errorf("stage %s: exceeds the %d-byte staging limit (K8E_SANDBOX_STAGE_MAX_MB)", root, opt.maxStage())
		}
		*total += info.Size()
		if !hasStageEntry(plan, remote) {
			plan.Stage = append(plan.Stage, StageFile{Local: local, Remote: remote})
		}
	}
	return nil
}

// hasStageEntry reports whether the plan already stages a given sandbox path
// (a file can be reached both as the script and inside the staged project).
func hasStageEntry(plan *Plan, remote string) bool {
	for _, s := range plan.Stage {
		if s.Remote == remote {
			return true
		}
	}
	return false
}

// stageSkipDirs are never staged: dependency caches, version control and
// build output. The remote sandbox rebuilds them from the project manifests.
var stageSkipDirs = map[string]bool{
	"node_modules": true, ".git": true, ".venv": true, "venv": true, "env": true,
	"__pycache__": true, ".mypy_cache": true, ".pytest_cache": true, ".ruff_cache": true,
	".next": true, ".nuxt": true, "dist": true, "build": true, ".turbo": true,
	".cache": true, ".gradle": true, "target": true, ".idea": true, ".vscode": true,
}

// stageSkipFiles are never staged (OS/editor noise).
var stageSkipFiles = map[string]bool{
	".DS_Store": true, "Thumbs.db": true,
}

// skipStageDir reports whether a directory name is dependency-cache or build
// output that must not travel with a staged project.
func skipStageDir(name string) bool { return stageSkipDirs[name] }

// skipStageFile reports whether a file name is OS/editor noise or a compiled
// artifact that must not travel with a staged project.
func skipStageFile(name string) bool {
	if stageSkipFiles[name] {
		return true
	}
	return strings.HasSuffix(name, ".pyc") || strings.HasSuffix(name, ".pyo")
}

// ── shell quoting ──────────────────────────────────────────────────────────

// shellQuote single-quotes a string for /bin/sh, escaping embedded quotes.
func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// shellJoin builds a shell command line from argv, quoting every argument so
// the sandbox's /bin/sh -c sees exactly the argv the caller built.
func shellJoin(argv []string) string {
	parts := make([]string, 0, len(argv))
	for _, a := range argv {
		parts = append(parts, shellQuote(a))
	}
	return strings.Join(parts, " ")
}
