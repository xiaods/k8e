package sandboxcli

// This file is the runtime half of the agent-side language hook (KIP-33)
// installed by hook.go. When the k8e-sandbox-cli binary is invoked through one
// of the interpreter shims (argv[0] == python3 / node / tsx / …), DispatchShim
// runs before the CLI and turns the invocation into a sandbox exec on the
// agent's session:
//
//   python3 train.py            → stage train.py (+ its project), exec in the pod
//   python3 -c 'print(1)'       → exec verbatim
//   python3                     → interactive REPL over the KIP-19 PTY
//   pip install -r reqs.txt     → stage requirements.txt, exec in the pod
//   npm install                 → stage the project, exec in the pod
//
// Transparency rules (the hook must feel like the local interpreter):
//   - stdout/stderr stream as they arrive, not buffered until the end;
//   - the process exit code is the sandbox exit code;
//   - a bare interpreter on a TTY gets a real controlling terminal;
//   - K8E_SANDBOX_HOOK=0 execs the real local interpreter instead;
//   - K8E_SANDBOX_HOOK=auto probes the gateway first and falls back locally.
//
// Failure is closed, not silent: when the hook is on and the sandbox is
// unreachable the invocation fails with an actionable message (running it
// locally would defeat the whole point — the agent believes its code ran
// isolated when it did not).

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/sirupsen/logrus"
	"github.com/xiaods/k8e/pkg/sandbox/client"
	"github.com/xiaods/k8e/pkg/sandbox/envdstream"
	"github.com/xiaods/k8e/pkg/sandbox/langrun"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
)

// shimExeName strips the Windows suffix so the dispatch works for either
// invocation form.
func shimExeName(arg0 string) string {
	name := filepath.Base(arg0)
	name = strings.TrimSuffix(name, ".exe")
	name = strings.TrimSuffix(name, ".cmd")
	return name
}

// DispatchShim handles an invocation whose argv[0] is a language shim. It
// returns an exit code, or -1 when this is not a shim invocation and the CLI
// should run normally.
//
// The dispatch happens before any CLI flag parsing so a shimmed invocation
// never pays for app setup and never collides with a CLI subcommand named
// "python3".
func DispatchShim() int {
	argv := os.Args
	if len(argv) == 0 {
		return -1
	}
	name := shimExeName(argv[0])
	if !langrun.IsShimName(name) {
		return -1
	}
	return runShimInvocation(name, argv)
}

// runShimInvocation routes one shimmed invocation according to the hook mode.
func runShimInvocation(name string, argv []string) int {
	mode := hookMode()
	if mode == "0" {
		return execLocalInterpreter(name, argv)
	}
	if mode == "auto" && !gatewayReachable() {
		return execLocalInterpreter(name, argv)
	}
	code, err := shimRun(name, argv)
	if err != nil {
		// Fail closed with the action an agent can take. The message goes to
		// stderr so stdout stays byte-clean for piped consumers.
		fmt.Fprintf(os.Stderr, "k8e-sandbox: %s did not run: %v\n", name, err)
		fmt.Fprintf(os.Stderr, "  (set %s=0 to run it locally instead of in the sandbox)\n", hookEnvName)
		if code == 0 {
			code = 1
		}
	}
	return code
}

// shim stage / exec ───────────────────────────────────────────────────────

// shimMaxStageBytes reads the staging ceiling from the environment (MB).
func shimMaxStageBytes() int64 {
	if raw := strings.TrimSpace(os.Getenv(hookStageMaxMBEnv)); raw != "" {
		var mb int64
		if _, err := fmt.Sscanf(raw, "%d", &mb); err == nil && mb > 0 {
			return mb << 20
		}
	}
	return langrun.DefaultMaxStageBytes
}

// stdinState classifies the invocation's stdin the way the interpreter does.
func stdinState() (isTTY bool, data []byte) {
	info, err := os.Stdin.Stat()
	if err != nil {
		// Unreadable stdin is treated as "no program": the planner then only
		// stages an explicit script.
		return false, nil
	}
	isTTY = info.Mode()&os.ModeCharDevice != 0
	if isTTY {
		return true, nil
	}
	// Not a terminal: read it. A bare interpreter reads its program from
	// stdin locally, so the bytes must reach the planner; anything else never
	// looks at them (langrun ignores stdin when the argv has a program).
	data, _ = io.ReadAll(io.LimitReader(os.Stdin, shimStdinCap))
	return false, data
}

// shimStdinCap bounds the stdin read: a streaming producer would otherwise
// wedge the hook until EOF, and a program that large is better staged as a
// file. Generous on purpose — REPLs and heredocs are small.
const shimStdinCap = 64 << 20

// errShimUnreachable is the failure a shim reports when the gateway cannot be
// reached; the tests inject it through dialShimClientFn without opening a
// socket.
var errShimUnreachable = errors.New("sandbox gateway unreachable (run `k8e-sandbox-cli connect` first)")

// dialShimClientFn is the dial seam for the hook; production uses the real
// dialShimClient, tests inject failures and fakes.
var dialShimClientFn = dialShimClient

// shimRun plans and executes one shimmed invocation in the sandbox.
func shimRun(name string, argv []string) (int, error) {
	c, err := dialShimClientFn()
	if err != nil {
		return 2, err
	}
	defer c.Close()
	return shimRunWithClient(c, name, argv)
}

// shimRunWithClient is the shim path with the gateway client injected, so the
// whole translation (plan → stage → exec → exit code) is testable against a
// fake client without a live sandbox.
func shimRunWithClient(c *client.Client, name string, argv []string) (int, error) {
	stdinIsTTY, stdinScript := stdinState()
	opt := langrun.PlanOptions{
		Cwd:           cwdOfInvocation(),
		StdinIsTTY:    stdinIsTTY,
		StdinScript:   stdinScript,
		MaxStageBytes: shimMaxStageBytes(),
	}
	plan, err := langrun.PlanInterpreter(argv, opt)
	if err != nil {
		return 1, err
	}

	sid, err := ensureShimSession(c)
	if err != nil {
		return 2, err
	}
	if hookVerbose() {
		fmt.Fprintf(os.Stderr, "[k8e-sandbox] %s → session %s\n", name, sid)
	}
	if err := stagePlan(c, sid, plan); err != nil {
		return 1, err
	}
	if plan.Interactive {
		return shimInteractive(c, sid, name, argv)
	}
	return shimExecStream(c, sid, plan, os.Stdout, os.Stderr)
}

// cwdOfInvocation is the local working directory the invocation ran in,
// honoring a CWD the agent changed into (the shim inherits the shell's).
func cwdOfInvocation() string {
	if cwd, err := os.Getwd(); err == nil {
		return cwd
	}
	return ""
}

// dialShimClient connects to the gateway the CLI is configured for: explicit
// endpoint / API key / profile (KIP-17), then the last-connect stamp. It
// reuses exactly the resolution path of the CLI so the hook and `run` share
// one gateway, one credential set and one sandbox.
func dialShimClient() (*client.Client, error) {
	resolved, err := ResolveConn("", "", "", "")
	if err != nil {
		return nil, fmt.Errorf("resolve the sandbox gateway: %w", err)
	}
	ApplyResolvedConn(resolved)
	if resolved.Endpoint != "" {
		c, derr := client.NewClientWithEndpoint(resolved.Endpoint, resolved.APIKey)
		if derr != nil {
			return nil, fmt.Errorf("connect to %s: %w (run `k8e-sandbox-cli connect` first)", resolved.Endpoint, derr)
		}
		return c, nil
	}
	c, err := client.NewClient()
	if err != nil {
		return nil, fmt.Errorf("connect to the local sandbox: %w (run `k8e-sandbox-cli connect` first)", err)
	}
	return c, nil
}

// ensureShimSession resolves the agent's session for the configured tenant,
// creating it once when none exists. The state file is the CLI's own (the
// flock-guarded ~/.k8e/sandbox/<tenant>/state.json), so the hook shares the
// session with `k8e-sandbox-cli run` and with every other shimmed invocation:
// one pod, one workspace, pip installs that survive.
func ensureShimSession(c *client.Client) (string, error) {
	tenant := strings.TrimSpace(os.Getenv("K8E_SANDBOX_TENANT"))
	ctx, cancel := context.WithTimeout(context.Background(), sessionCreateTimeout)
	defer cancel()
	sid, err := resolveSession(ctx, tenant, "")
	if err != nil {
		return "", fmt.Errorf("resolve the session: %w", err)
	}
	if sid != "" {
		return sid, nil
	}
	tenant = nonEmptyTenant(tenant)
	createCtx, createCancel := context.WithTimeout(context.Background(), sessionCreateTimeout)
	defer createCancel()
	resp, err := c.SandboxServiceClient.CreateSession(createCtx, &pb.CreateSessionRequest{
		TenantId:     tenant,
		RuntimeClass: "gvisor",
	})
	if err != nil {
		_ = clearState(tenant)
		return "", fmt.Errorf("create the sandbox session: %w", err)
	}
	if err := finalizeState(tenant, resp.SessionId); err != nil {
		logrus.Debugf("hook: persisting session state: %v", err)
	}
	if err := SaveConnectProfile(""); err != nil {
		logrus.Debugf("hook: save default profile: %v", err)
	}
	return resp.SessionId, nil
}

// nonEmptyTenant maps an empty tenant to the state file's default tenant, so
// the hook and the CLI resolve the same session for the same configuration.
func nonEmptyTenant(tenant string) string {
	if tenant != "" {
		return tenant
	}
	return "default"
}

// hookVerbose reports whether shimmed invocations announce where they ran.
func hookVerbose() bool {
	v := strings.ToLower(strings.TrimSpace(os.Getenv(hookVerboseEnv)))
	return v == "1" || v == "true" || v == "on" || v == "yes"
}

// gatewayReachable probes the gateway with the CLI's noop handshake: the same
// cheap DestroySession probe `status` uses, with a short deadline so an
// unreachable gateway degrades a shimmed invocation in milliseconds rather
// than seconds.
func gatewayReachable() bool {
	c, err := dialShimClientFn()
	if err != nil {
		return false
	}
	defer c.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_, err = c.SandboxServiceClient.DestroySession(ctx, &pb.DestroySessionRequest{
		SessionId: "healthcheck-probe-noop",
	})
	return err == nil || strings.Contains(err.Error(), errSessionNotFound)
}

// ── staging ──────────────────────────────────────────────────────────────

// stagePlan pushes every staged file into the sandbox, skipping the ones the
// manifest already covers (same size + mtime). Idempotence matters here: the
// hook runs on *every* interpreter invocation, and re-uploading a project on
// every `python3 script.py` would dwarf the exec itself.
func stagePlan(c *client.Client, sid string, plan *langrun.Plan) error {
	if len(plan.Stage) == 0 {
		return nil
	}
	manifest := loadStageManifest()
	changed := false
	for _, s := range plan.Stage {
		data, size, mtime, err := stageFileBytes(s)
		if err != nil {
			return fmt.Errorf("stage %s: %w", s.Remote, err)
		}
		if s.Local != "" {
			if entry, ok := manifest[s.Remote]; ok && entry.Size == size && entry.Mtime == mtime {
				continue // the sandbox copy is already current
			}
		}
		if err := writeShimFile(c, sid, s.Remote, data); err != nil {
			return fmt.Errorf("stage %s: %w", s.Remote, err)
		}
		if s.Local != "" {
			manifest[s.Remote] = stageManifestEntry{Size: size, Mtime: mtime}
			changed = true
		}
	}
	if changed {
		if err := saveStageManifest(manifest); err != nil {
			logrus.Debugf("hook: persisting the stage manifest: %v", err)
		}
	}
	return nil
}

// stageFileBytes returns the bytes of one staged item, plus the on-disk
// size/mtime for the manifest (in-memory items carry no stat).
func stageFileBytes(s langrun.StageFile) (data []byte, size int64, mtime int64, err error) {
	if s.Local == "" {
		return s.Data, int64(len(s.Data)), 0, nil
	}
	info, serr := os.Stat(s.Local)
	if serr != nil {
		return nil, 0, 0, serr
	}
	data, rerr := os.ReadFile(s.Local)
	if rerr != nil {
		return nil, 0, 0, rerr
	}
	return data, info.Size(), info.ModTime().UnixNano(), nil
}

// writeShimFile writes one file into the sandbox in base64 chunks, the same
// chunked transfer `push` uses: constant memory, binary-safe, and able to
// exceed the gRPC message cap.
const shimChunkBytes = 4 << 20

// writeShimFile writes one staged file into the sandbox in 4 MiB base64
// chunks — the chunked transfer `push` uses, so memory stays bounded, binary
// payloads survive, and files larger than the gRPC message cap still land.
// An empty file still gets created remotely.
func writeShimFile(c *client.Client, sid, path string, data []byte) error {
	// An empty file still has to exist remotely: `python3 empty.py` must not
	// fail with "no such file" because the staging loop had nothing to write.
	if len(data) == 0 {
		ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
		defer cancel()
		resp, werr := c.SandboxServiceClient.WriteFile(ctx, &pb.WriteFileRequest{
			SessionId: sid, Path: path, Mode: "w",
		})
		if werr != nil {
			return werr
		}
		if !resp.GetOk() {
			return errors.New("gateway rejected the write")
		}
		return nil
	}
	for offset := 0; offset < len(data); offset += shimChunkBytes {
		end := offset + shimChunkBytes
		if end > len(data) {
			end = len(data)
		}
		mode := "w"
		if offset > 0 {
			mode = "" // offset > 0 writes at its position, no truncation
		}
		req := &pb.WriteFileRequest{
			SessionId: sid,
			Path:      path,
			Mode:      mode,
			Offset:    int64(offset),
			Encoding:  "base64",
			Content:   base64.StdEncoding.EncodeToString(data[offset:end]),
		}
		ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
		resp, werr := c.SandboxServiceClient.WriteFile(ctx, req)
		cancel()
		if werr != nil {
			return werr
		}
		if !resp.GetOk() {
			return errors.New("gateway rejected the write")
		}
	}
	return nil
}

// stageManifestEntry records the local stat of one staged file.
type stageManifestEntry struct {
	Size  int64 `json:"size"`
	Mtime int64 `json:"mtime_ns"`
}

// stageManifest is the per-tenant skip list: Remote path → local stat. It
// lives next to the session state file.
func stageManifestPath() (string, error) {
	tenant := nonEmptyTenant(strings.TrimSpace(os.Getenv("K8E_SANDBOX_TENANT")))
	return filepath.Join(stateDir(tenant), "staged.json"), nil
}

// loadStageManifest reads the tenant's staging manifest (an absent or
// corrupt file is an empty manifest, never an error: the worst case is one
// redundant upload).
func loadStageManifest() map[string]stageManifestEntry {
	path, err := stageManifestPath()
	if err != nil {
		return map[string]stageManifestEntry{}
	}
	out := map[string]stageManifestEntry{}
	if raw, rerr := os.ReadFile(path); rerr == nil {
		_ = json.Unmarshal(raw, &out)
	}
	return out
}

// saveStageManifest persists the staging manifest atomically (temp file +
// rename), so a crash never leaves a truncated manifest behind.
func saveStageManifest(m map[string]stageManifestEntry) error {
	path, err := stageManifestPath()
	if err != nil {
		return err
	}
	raw, merr := json.Marshal(m)
	if merr != nil {
		return merr
	}
	tmp := path + ".tmp"
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		return err
	}
	if err := os.WriteFile(tmp, raw, 0600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// ── exec ─────────────────────────────────────────────────────────────────

// shimTimeoutSecs is the in-container backstop for a shimmed exec. It mirrors
// the gateway layer's choice: long enough that no honest interpreter invocation is
// cut, short enough that a wedged process does not live forever.
const shimTimeoutSecs = 24 * 60 * 60

// shimExecStream runs the planned command and streams output the way the
// caller's own interpreter would: stdout and stderr on their real streams,
// exit code from the sandbox.
func shimExecStream(c *client.Client, sid string, plan *langrun.Plan, out, errw io.Writer) (int, error) {
	req := &pb.ExecRequest{
		SessionId: sid,
		Command:   plan.Command,
		Timeout:   shimTimeoutSecs,
		Workdir:   plan.Workdir,
		Env:       plan.Env,
		Language:  plan.Lang.String(),
	}
	rctx, cancel := context.WithTimeout(context.Background(), time.Duration(shimTimeoutSecs+30)*time.Second)
	defer cancel()
	stream, err := c.SandboxServiceClient.ExecStream(rctx, req)
	if err != nil {
		return 1, fmt.Errorf("start the exec: %w", err)
	}
	writer := &rawWriter{out: out, errw: errw}
	var decoder envdstream.Decoder
	var streamErr error
	for {
		chunk, recvErr := stream.Recv()
		if recvErr != nil {
			if recvErr.Error() == "EOF" || strings.Contains(recvErr.Error(), "EOF") {
				break
			}
			streamErr = recvErr
			break
		}
		for _, frame := range decoder.Feed([]byte(chunk.Chunk)) {
			writer.write(frame)
		}
	}
	for _, frame := range decoder.Flush() {
		writer.write(frame)
	}
	if streamErr != nil {
		return 1, fmt.Errorf("exec stream: %w", streamErr)
	}
	if writer.exit != nil {
		return *writer.exit, nil
	}
	return 0, nil
}

// shimInteractive runs an interactive REPL over the KIP-19 PTY primitive:
// a controlling terminal in the sandbox, the local terminal in raw mode, and
// the terminal's own signal generation (Ctrl-C, Ctrl-Z) driven by the bytes
// that arrive over the wire.
func shimInteractive(c *client.Client, sid, name string, argv []string) (int, error) {
	interp, ok := langrun.InterpreterFor(name)
	if !ok {
		return 1, langrun.ErrUnsupported
	}
	remoteArgv := append([]string{interp.Remote}, argv[1:]...)
	rows, cols := terminalSizeOrDefault()
	createCtx, createCancel := context.WithTimeout(context.Background(), 30*time.Second)
	resp, err := c.SandboxServiceClient.CreateTerminal(createCtx, &pb.CreateTerminalRequest{
		SessionId: sid,
		Argv:      remoteArgv,
		Workdir:   "/workspace",
		Rows:      rows,
		Cols:      cols,
	})
	createCancel()
	if err != nil {
		return 1, fmt.Errorf("start the interactive session: %w", err)
	}
	terminalID := resp.TerminalId

	// Raw mode must be restored on every exit path; the deferred order is
	// terminal → destroy, so the sandbox session is released even when the
	// stream errors out.
	restore, restoreErr := setRawTerminal(int(os.Stdin.Fd()))
	defer func() {
		if restoreErr == nil {
			restore()
		}
		destroyCtx, destroyCancel := context.WithTimeout(context.Background(), 10*time.Second)
		_, _ = c.SandboxServiceClient.TerminalDestroy(destroyCtx, &pb.TerminalDestroyRequest{
			TerminalId: terminalID, GraceMs: 300,
		})
		destroyCancel()
	}()

	streamCtx, streamCancel := context.WithCancel(context.Background())
	defer streamCancel()

	// Terminal output → the local TTY.
	stream, err := c.SandboxServiceClient.TerminalStream(streamCtx, &pb.TerminalStreamRequest{TerminalId: terminalID})
	if err != nil {
		return 1, fmt.Errorf("open the terminal stream: %w", err)
	}

	// Local stdin → the remote terminal. A quit signal (Ctrl-D at the REPL,
	// an EOF from a closed stdin) ends the pump cleanly.
	inputDone := make(chan struct{})
	go pumpStdinToTerminal(streamCtx, c, terminalID, inputDone)

	// Window resizes and process-directed signals are forwarded; signals the
	// TTY itself generates (Ctrl-C) travel as input bytes through the PTY.
	sigCh := notifyShimSignals(make(chan os.Signal, 4))

	exit := make(chan int, 1)
	go func() { exit <- drainTerminal(stream) }()

	return waitShimTerminal(streamCtx, c, terminalID, stream, exit, inputDone, sigCh), nil
}

// pumpStdinToTerminal copies local stdin into the remote terminal until EOF.
// It never returns an error to the caller: a write failure ends the pump, and
// the terminal's own exit (or the 10s wait deadline) decides the outcome.
func pumpStdinToTerminal(ctx context.Context, c *client.Client, terminalID string, done chan<- struct{}) {
	defer close(done)
	buf := make([]byte, 4096)
	for {
		n, rerr := os.Stdin.Read(buf)
		if n > 0 {
			wctx, wcancel := context.WithTimeout(ctx, 30*time.Second)
			_, _ = c.SandboxServiceClient.TerminalWrite(wctx, &pb.TerminalWriteRequest{
				TerminalId: terminalID, Data: buf[:n],
			})
			wcancel()
		}
		if rerr != nil {
			return
		}
	}
}

// waitShimTerminal waits for the terminal session to end, reacting to the
// three events that can end it early: the terminal exiting, the local stdin
// closing, and a forwarded signal (a resize re-renders; anything else kills
// the session).
func waitShimTerminal(ctx context.Context, c *client.Client, terminalID string, stream pb.SandboxService_TerminalStreamClient, exit chan int, inputDone chan struct{}, sigCh chan os.Signal) int {
	select {
	case code := <-exit:
		return code
	case <-inputDone:
		select {
		case code := <-exit:
			return code
		case <-time.After(10 * time.Second):
			// The REPL's stdin closed but the process did not exit: destroy
			// the terminal rather than waiting forever.
			return 0
		}
	case sig := <-sigCh:
		if isWindowResize(sig) {
			resizeShimTerminal(ctx, c, terminalID)
			return shimInteractiveWait(stream, exit)
		}
		killShimTerminal(ctx, c, terminalID)
		select {
		case code := <-exit:
			return code
		case <-time.After(10 * time.Second):
			return 1
		}
	}
}

// resizeShimTerminal forwards the local terminal's current size to the
// sandbox terminal (best-effort).
func resizeShimTerminal(ctx context.Context, c *client.Client, terminalID string) {
	r, cc := terminalSizeOrDefault()
	rctx, rcancel := context.WithTimeout(ctx, 10*time.Second)
	_, _ = c.SandboxServiceClient.TerminalResize(rctx, &pb.TerminalResizeRequest{
		TerminalId: terminalID, Rows: r, Cols: cc,
	})
	rcancel()
}

// killShimTerminal signals the sandbox terminal's process group to die
// (best-effort; the terminal's own exit frame still decides the code).
func killShimTerminal(ctx context.Context, c *client.Client, terminalID string) {
	rctx, rcancel := context.WithTimeout(ctx, 10*time.Second)
	_, _ = c.SandboxServiceClient.TerminalSignal(rctx, &pb.TerminalSignalRequest{
		TerminalId: terminalID, Signal: pb.TerminalSignal_TERMINAL_SIGNAL_KILL,
	})
	rcancel()
}

// shimInteractiveWait continues draining a terminal after a resize signal
// (the resize handler must not return before the session ends). The timeout
// is the honest bound for a session the caller can no longer influence.
func shimInteractiveWait(stream pb.SandboxService_TerminalStreamClient, exit chan int) int {
	select {
	case code := <-exit:
		return code
	case <-time.After(30 * time.Minute):
		return 1
	}
}

// drainTerminal copies terminal frames to stdout and returns the exit code
// the terminal reported.
func drainTerminal(stream pb.SandboxService_TerminalStreamClient) int {
	for {
		frame, err := stream.Recv()
		if err != nil {
			return 1
		}
		if data := frame.GetData(); len(data) > 0 {
			_, _ = os.Stdout.Write(data)
		}
		if ex := frame.GetExit(); ex != nil {
			return int(ex.ExitCode)
		}
	}
}

// execLocalInterpreter runs the invocation against the real interpreter found
// outside the hook's shim directory, so K8E_SANDBOX_HOOK=0 makes the shim
// transparent instead of breaking the command entirely.
func execLocalInterpreter(name string, argv []string) int {
	shimDir, err := HookDir()
	if err != nil {
		fmt.Fprintf(os.Stderr, "k8e-sandbox: cannot resolve the shim dir: %v\n", err)
		return 1
	}
	bin := ""
	for _, dir := range filepath.SplitList(os.Getenv("PATH")) {
		if dir == "" || isSameDir(dir, shimDir) {
			continue
		}
		candidate := filepath.Join(dir, argv[0])
		if info, serr := os.Stat(candidate); serr == nil && !info.IsDir() {
			bin = candidate
			break
		}
	}
	if bin == "" {
		fmt.Fprintf(os.Stderr, "k8e-sandbox: %s is not installed on this machine (the hook shim cannot fall back to it)\n", name)
		return 127
	}
	cmd := exec.Command(bin, argv[1:]...)
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	cmd.Dir = cwdOfInvocation()
	// Propagate the disable: a nested `python3` the local interpreter spawns
	// must not route through the hook again (the user asked for local
	// execution for this invocation, not for half of it).
	cmd.Env = append(os.Environ(), hookEnvName+"=0")
	if err := cmd.Run(); err != nil {
		if exitErr, ok := err.(*exec.ExitError); ok {
			return exitErr.ExitCode()
		}
		fmt.Fprintf(os.Stderr, "k8e-sandbox: %v\n", err)
		return 1
	}
	return 0
}

// isSameDir reports whether two directory paths point at the same directory.
func isSameDir(a, b string) bool {
	absA, aerr := filepath.Abs(a)
	absB, berr := filepath.Abs(b)
	if aerr != nil || berr != nil {
		return a == b
	}
	return filepath.Clean(absA) == filepath.Clean(absB)
}

// terminalSizeOrDefault returns the terminal's size, defaulting to the
// conventional 24x80 when it cannot be read (a piped invocation, or a
// terminal that does not report one).
func terminalSizeOrDefault() (rows, cols int32) {
	r, c := terminalSize()
	if r <= 0 || c <= 0 {
		return 24, 80
	}
	return int32(r), int32(c)
}
