package langrun

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

// fakeFS is a PlanOptions.Stat implementation backed by a map, so the planner
// is testable without touching a filesystem.
type fakeFS map[string]FileFacts

func (f fakeFS) stat(path string) FileFacts {
	path = filepath.Clean(path)
	if facts, ok := f[path]; ok {
		return facts
	}
	return FileFacts{}
}

func opts(files fakeFS) PlanOptions {
	return PlanOptions{
		Cwd:  "/home/agent/proj",
		Stat: files.stat,
	}
}

// mkProjects writes a project tree on disk and returns the planner options
// bound to the real filesystem (for the project-staging tests).
func mkProjects(t *testing.T) PlanOptions {
	t.Helper()
	root := t.TempDir()
	proj := filepath.Join(root, "proj")
	for _, p := range []string{
		"train.py", "data/values.csv", "pkg/lib.py", "requirements.txt",
		"sub/deep/nested.py", "node/only.txt",
	} {
		full := filepath.Join(proj, p)
		if err := os.MkdirAll(filepath.Dir(full), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte("content:"+p), 0644); err != nil {
			t.Fatal(err)
		}
	}
	// Dependency caches must be skipped by the stager.
	for _, d := range []string{"node_modules/left", ".venv/bins", "__pycache__"} {
		full := filepath.Join(proj, d)
		if err := os.MkdirAll(full, 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(full, "skip.me"), []byte("x"), 0644); err != nil {
			t.Fatal(err)
		}
	}
	return PlanOptions{Cwd: proj}
}

func TestClassifyCommand(t *testing.T) {
	cases := []struct {
		cmd  string
		want Language
	}{
		{"python3 -c 'print(1)'", LangPython},
		{"python3 train.py --lr 1e-4", LangPython},
		{"/usr/bin/python3 train.py", LangPython},
		{"./.venv/bin/python -m pytest", LangPython},
		{"FOO=bar python3 x.py", LangPython},
		{"node -e 'console.log(1)'", LangJavaScript},
		{"node server.js", LangJavaScript},
		{"tsx src/index.ts", LangTypeScript},
		{"npm install", LangJavaScript},
		{"npx cowsay hello", LangJavaScript},
		{"/bin/bash -l -c 'python3 -m pytest'", LangPython},
		{"/bin/bash -l -c 'node -e \"console.log(1)\"'", LangJavaScript},
		{"/bin/bash -l -c 'echo hello | tee out.txt'", LangBash},
		{"pip install pandas", LangPython},
		{"pip3 install -r requirements.txt", LangPython},
		{"echo hi", LangBash},
		{"ls -la", LangBash},
		{"python3 -m pip install 'requests>=2'", LangPython},
	}
	for _, c := range cases {
		if got := ClassifyCommand(c.cmd); got != c.want {
			t.Errorf("ClassifyCommand(%q) = %q, want %q", c.cmd, got, c.want)
		}
	}
}

func TestEnvFor(t *testing.T) {
	node := EnvFor(LangJavaScript)
	if node == nil || node["npm_config_prefix"] != "/workspace/.npm-global" {
		t.Fatalf("node env missing the npm prefix redirect: %v", node)
	}
	if node["PATH"] != "/workspace/.npm-global/bin:"+SandboxDefaultPath {
		t.Fatalf("node PATH must carry the sandbox defaults: %q", node["PATH"])
	}
	ts := EnvFor(LangTypeScript)
	if ts == nil || ts["npm_config_cache"] != "/workspace/.cache/npm" {
		t.Fatalf("typescript env missing the npm cache redirect: %v", ts)
	}
	// sandboxd owns the Python defaults; the language layer must not re-send
	// them as per-call env (a caller PATH override would then win silently).
	if py := EnvFor(LangPython); py != nil {
		t.Fatalf("python env must be nil (sandboxd defaults own it), got %v", py)
	}
	if b := EnvFor(LangBash); b != nil {
		t.Fatalf("bash env must be nil, got %v", b)
	}
}

func TestMergeEnvCallerWins(t *testing.T) {
	merged := MergeEnv(NodeWorkspaceEnv(), map[string]string{"PATH": "/usr/bin:/bin"})
	if merged["npm_config_cache"] != "/workspace/.cache/npm" {
		t.Fatalf("language env lost: %v", merged)
	}
	if merged["PATH"] != "/usr/bin:/bin" {
		t.Fatalf("caller env must win per key: %q", merged["PATH"])
	}
	if merged = MergeEnv(nil, map[string]string{"A": "b"}); merged["A"] != "b" || len(merged) != 1 {
		t.Fatalf("nil language env must pass the caller env through: %v", merged)
	}
}

func TestInterpreterTable(t *testing.T) {
	if _, ok := InterpreterFor("ruby"); ok {
		t.Fatal("ruby must not be shimmed (the sandbox image does not ship it)")
	}
	for _, name := range []string{"python", "python3", "py", "pip", "pip3", "node", "nodejs", "npm", "npx", "tsx", "ts-node"} {
		if !IsShimName(name) {
			t.Errorf("%q must be a shim name", name)
		}
	}
	// The image ships one toolchain; aliases address it by real names.
	if interp, _ := InterpreterFor("python"); interp.Remote != "python3" {
		t.Errorf("python → %q, want python3", interp.Remote)
	}
	if interp, _ := InterpreterFor("ts-node"); interp.Remote != "tsx" {
		t.Errorf("ts-node → %q, want tsx", interp.Remote)
	}
	if names := ShimNames(); len(names) != len(interpreters) {
		t.Fatalf("ShimNames = %v", names)
	}
}

func TestPlanInlineCode(t *testing.T) {
	plan, err := PlanInterpreter([]string{"python3", "-c", "print(40+2)"}, opts(nil))
	if err != nil {
		t.Fatal(err)
	}
	if plan.Command != "'python3' '-c' 'print(40+2)'" {
		t.Fatalf("command = %q", plan.Command)
	}
	if len(plan.Stage) != 0 {
		t.Fatalf("inline code must stage nothing: %v", plan.Stage)
	}
	if plan.Interactive {
		t.Fatal("inline code is not interactive")
	}
	if plan.Lang != LangPython {
		t.Fatalf("lang = %q", plan.Lang)
	}
}

func TestPlanNodeInlineCode(t *testing.T) {
	plan, err := PlanInterpreter([]string{"node", "-e", "console.log(1)"}, opts(nil))
	if err != nil {
		t.Fatal(err)
	}
	if plan.Command != "'node' '-e' 'console.log(1)'" {
		t.Fatalf("command = %q", plan.Command)
	}
	if plan.Env["npm_config_prefix"] == "" {
		t.Fatal("node invocation must carry the npm workspace redirect")
	}
}

func TestPlanScriptOutsideProject(t *testing.T) {
	files := fakeFS{
		"/tmp/oneoff.py":   {Exists: true, IsRegular: true, Size: 10},
		"/home/agent/proj": {Exists: true, IsDir: true},
	}
	plan, err := PlanInterpreter([]string{"python3", "/tmp/oneoff.py", "--flag", "value"}, PlanOptions{
		Cwd:  "/home/agent/proj",
		Stat: files.stat,
	})
	if err != nil {
		t.Fatal(err)
	}
	if plan.Command != "'python3' '/workspace/oneoff.py' '--flag' 'value'" {
		t.Fatalf("command = %q", plan.Command)
	}
	if len(plan.Stage) != 1 || plan.Stage[0].Local != "/tmp/oneoff.py" {
		t.Fatalf("stage = %v", plan.Stage)
	}
	if plan.Workdir != "" {
		t.Fatalf("workdir = %q, want empty", plan.Workdir)
	}
}

func TestPlanScriptInsideProjectStagesProject(t *testing.T) {
	opt := mkProjects(t)
	plan, err := PlanInterpreter([]string{"python3", "train.py", "data/values.csv"}, opt)
	if err != nil {
		t.Fatal(err)
	}
	if plan.Workdir != "/workspace/proj" {
		t.Fatalf("workdir = %q, want the staged project", plan.Workdir)
	}
	if plan.Command != "'python3' '/workspace/proj/train.py' 'data/values.csv'" {
		t.Fatalf("command = %q", plan.Command)
	}
	staged := map[string]bool{}
	for _, s := range plan.Stage {
		staged[s.Remote] = true
	}
	// The script, its data and the project manifest all travel.
	for _, want := range []string{
		"/workspace/proj/train.py",
		"/workspace/proj/data/values.csv",
		"/workspace/proj/requirements.txt",
	} {
		if !staged[want] {
			t.Errorf("project staging missing %s", want)
		}
	}
	// Dependency caches must not be staged — the sandbox rebuilds them.
	for _, skip := range []string{
		"/workspace/proj/node_modules/left/skip.me",
		"/workspace/proj/.venv/bins/skip.me",
		"/workspace/proj/__pycache__/skip.me",
	} {
		if staged[skip] {
			t.Errorf("dependency cache was staged: %s", skip)
		}
	}
}

func TestPlanScriptInSubdirKeepsRelativePath(t *testing.T) {
	opt := mkProjects(t)
	plan, err := PlanInterpreter([]string{"python3", "sub/deep/nested.py"}, opt)
	if err != nil {
		t.Fatal(err)
	}
	if plan.Command != "'python3' '/workspace/proj/sub/deep/nested.py'" {
		t.Fatalf("command = %q", plan.Command)
	}
	if plan.Workdir != "/workspace/proj" {
		t.Fatalf("workdir = %q", plan.Workdir)
	}
}

func TestPlanModuleRunIsNotStaged(t *testing.T) {
	files := fakeFS{
		"/home/agent/proj":       {Exists: true, IsDir: true},
		"/home/agent/proj/tests": {Exists: true, IsDir: true},
	}
	// `python3 -m pytest tests/`: tests/ is a directory, not a script, and
	// -m's value is protected by the value-flag skip.
	plan, err := PlanInterpreter([]string{"python3", "-m", "pytest", "tests/"}, PlanOptions{
		Cwd:  "/home/agent/proj",
		Stat: files.stat,
	})
	if err != nil {
		t.Fatal(err)
	}
	if plan.Command != "'python3' '-m' 'pytest' 'tests/'" {
		t.Fatalf("command = %q", plan.Command)
	}
	if len(plan.Stage) != 0 {
		t.Fatalf("module invocation must not stage a directory: %v", plan.Stage)
	}
}

func TestPlanInteractiveREPL(t *testing.T) {
	opt := opts(nil)
	opt.StdinScript = nil
	opt.StdinIsTTY = true
	plan, err := PlanInterpreter([]string{"python3"}, opt)
	if err != nil {
		t.Fatal(err)
	}
	if !plan.Interactive {
		t.Fatal("bare python3 on a TTY must be interactive")
	}
	if plan.Command != "'python3'" {
		t.Fatalf("command = %q", plan.Command)
	}
}

func TestPlanStdinScript(t *testing.T) {
	cases := []struct {
		argv []string
		want string
	}{
		{[]string{"python3"}, "/workspace/_k8e_stdin.py"},
		{[]string{"python3", "-"}, "/workspace/_k8e_stdin.py"},
		{[]string{"node"}, "/workspace/_k8e_stdin.js"},
		{[]string{"node", "-"}, "/workspace/_k8e_stdin.js"},
		{[]string{"tsx"}, "/workspace/_k8e_stdin.ts"},
	}
	for _, c := range cases {
		opt := opts(nil)
		opt.StdinScript = []byte("print('hi')")
		plan, err := PlanInterpreter(c.argv, opt)
		if err != nil {
			t.Fatalf("%v: %v", c.argv, err)
		}
		if plan.Interactive {
			t.Fatalf("%v: piped stdin is not interactive", c.argv)
		}
		if len(plan.Stage) != 1 || plan.Stage[0].Remote != c.want {
			t.Fatalf("%v: stage = %v, want %s", c.argv, plan.Stage, c.want)
		}
		if plan.Stage[0].Data == nil {
			t.Fatalf("%v: stdin script must carry its bytes", c.argv)
		}
	}
}

func TestPlanStdinScriptMissingBytes(t *testing.T) {
	opt := opts(nil)
	// An invocation that names stdin as its script but carries no bytes must
	// fail honestly rather than run a program that reads EOF.
	if _, err := PlanInterpreter([]string{"node", "-"}, opt); err == nil {
		t.Fatal("node - with no stdin must fail honestly")
	}
}

func TestPlanNoProgramAndNoStdinRunsArgvVerbatim(t *testing.T) {
	// `python3 -m pytest </dev/null`: a module invocation must run the module
	// verbatim, not stage stdin as an empty program. Flags-only invocations
	// (`node --version`) behave the same way — they never read a program from
	// stdin.
	for _, argv := range [][]string{{"python3", "-m", "pytest"}, {"node", "--version"}, {"python3", "-i", "-O"}} {
		plan, err := PlanInterpreter(argv, opts(nil))
		if err != nil {
			t.Fatalf("%v: %v", argv, err)
		}
		if len(plan.Stage) != 0 {
			t.Fatalf("%v: nothing should stage: %v", argv, plan.Stage)
		}
		if plan.Interactive {
			t.Fatalf("%v: not interactive without a TTY", argv)
		}
	}
}

func TestPlanPipStagesRequirementsOnlyWithoutProject(t *testing.T) {
	// cwd carries no project marker, so only the -r file stages.
	files := fakeFS{
		"/tmp/req/requirements.txt": {Exists: true, IsRegular: true, Size: 20},
		"/home/agent/opt":           {Exists: true, IsDir: true},
	}
	plan, err := PlanInterpreter([]string{"pip", "install", "-r", "/tmp/req/requirements.txt", "pandas"}, PlanOptions{
		Cwd:  "/home/agent/opt",
		Stat: files.stat,
	})
	if err != nil {
		t.Fatal(err)
	}
	if plan.Command != "'pip' 'install' '-r' '/workspace/requirements.txt' 'pandas'" {
		t.Fatalf("command = %q", plan.Command)
	}
	if len(plan.Stage) != 1 {
		t.Fatalf("stage = %v", plan.Stage)
	}
}

func TestPlanNpmInProjectStagesProject(t *testing.T) {
	opt := mkProjects(t)
	// A package.json makes the tree a Node project.
	if err := os.WriteFile(filepath.Join(opt.Cwd, "package.json"), []byte(`{"name":"proj"}`), 0644); err != nil {
		t.Fatal(err)
	}
	plan, err := PlanInterpreter([]string{"npm", "install", "express"}, opt)
	if err != nil {
		t.Fatal(err)
	}
	if plan.Workdir != "/workspace/proj" {
		t.Fatalf("workdir = %q", plan.Workdir)
	}
	if plan.Command != "'npm' 'install' 'express'" {
		t.Fatalf("command = %q", plan.Command)
	}
	staged := map[string]bool{}
	for _, s := range plan.Stage {
		staged[s.Remote] = true
	}
	if !staged["/workspace/proj/package.json"] {
		t.Fatal("package.json must travel with an npm invocation")
	}
	if plan.Env == nil || plan.Env["npm_config_prefix"] == "" {
		t.Fatal("npm invocation must carry the npm workspace redirect")
	}
}

func TestPlanTsxFile(t *testing.T) {
	files := fakeFS{
		"/home/agent/app/src/index.ts": {Exists: true, IsRegular: true, Size: 5},
		"/home/agent/app":              {Exists: true, IsDir: true},
	}
	plan, err := PlanInterpreter([]string{"tsx", "src/index.ts"}, PlanOptions{
		Cwd:  "/home/agent/app",
		Stat: files.stat,
	})
	if err != nil {
		t.Fatal(err)
	}
	if plan.Command != "'tsx' '/workspace/src/index.ts'" {
		t.Fatalf("command = %q", plan.Command)
	}
	if plan.Lang != LangTypeScript {
		t.Fatalf("lang = %q", plan.Lang)
	}
}

func TestPlanUnsupportedInterpreter(t *testing.T) {
	if _, err := PlanInterpreter([]string{"ruby", "app.rb"}, opts(nil)); err != ErrUnsupported {
		t.Fatalf("err = %v, want ErrUnsupported", err)
	}
}

func TestPlanStagingLimit(t *testing.T) {
	files := fakeFS{
		"/tmp/big.py": {Exists: true, IsRegular: true, Size: 1024},
	}
	opt := PlanOptions{Cwd: "/tmp", Stat: files.stat, MaxStageBytes: 512}
	if _, err := PlanInterpreter([]string{"python3", "/tmp/big.py"}, opt); err == nil {
		t.Fatal("a file over the staging limit must be refused, not truncated")
	}
}

func TestPlanValueFlagNotStaged(t *testing.T) {
	// python3 -c script.py: "-c" consumes "script.py" as CODE, so it must
	// never be detected as a script path and staged.
	files := fakeFS{
		"/home/agent/w/script.py": {Exists: true, IsRegular: true, Size: 8},
	}
	plan, err := PlanInterpreter([]string{"python3", "-c", "script.py"}, PlanOptions{
		Cwd:  "/home/agent/w",
		Stat: files.stat,
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(plan.Stage) != 0 {
		t.Fatalf("-c value must not be staged: %v", plan.Stage)
	}
}

func TestShellJoinPreservesArgv(t *testing.T) {
	got := shellJoin([]string{"python3", "-c", "print('hi')", "/tmp/a b.txt"})
	want := `'python3' '-c' 'print('\''hi'\'')' '/tmp/a b.txt'`
	if got != want {
		t.Fatalf("shellJoin = %q, want %q", got, want)
	}
}

func TestRemoteFor(t *testing.T) {
	cwd := "/home/agent/proj"
	cases := map[string]string{
		filepath.Join(cwd, "train.py"):            "/workspace/train.py",
		filepath.Join(cwd, "pkg", "lib.py"):       "/workspace/pkg/lib.py",
		"/tmp/oneoff.py":                          "/workspace/oneoff.py",
		filepath.Join(cwd, "..", "other", "x.py"): "/workspace/x.py",
	}
	for local, want := range cases {
		if got := remoteFor(local, cwd); got != want {
			t.Errorf("remoteFor(%q) = %q, want %q", local, got, want)
		}
	}
}

func TestPlanEnvIsMergeable(t *testing.T) {
	plan, err := PlanInterpreter([]string{"node", "-e", "1"}, opts(nil))
	if err != nil {
		t.Fatal(err)
	}
	merged := MergeEnv(plan.Env, map[string]string{"CUSTOM": "yes"})
	if merged["CUSTOM"] != "yes" || merged["npm_config_prefix"] == "" {
		t.Fatalf("merged env lost a side: %v", merged)
	}
	if !reflect.DeepEqual(MergeEnv(nil, plan.Env), plan.Env) {
		t.Fatal("nil language env must pass through unchanged")
	}
}
