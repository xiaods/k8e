package sandboxcli

import (
	"bytes"
	"context"
	"encoding/base64"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/xiaods/k8e/pkg/sandbox/client"
	"github.com/xiaods/k8e/pkg/sandbox/langrun"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
	"google.golang.org/grpc"
)

// shimFakeClient is a fake gateway for the shim path: it records what the
// hook pushed, answers CreateSession, and plays a canned exec stream.
type shimFakeClient struct {
	pb.SandboxServiceClient

	sessionID string
	written   map[string]string // remote path → decoded content
	creates   []*pb.CreateSessionRequest
	execReqs  []*pb.ExecRequest
	stream    []string // the frames the exec stream yields
	execErr   error
}

func newShimFake() *shimFakeClient {
	return &shimFakeClient{
		sessionID: "sess-hook-1",
		written:   map[string]string{},
		stream: []string{
			"data: {\"pid\":101}\n\n",
			"data: {\"stdout\":\"" + base64.StdEncoding.EncodeToString([]byte("hello sandbox")) + "\"}\n\n",
			"data: {\"stderr\":\"" + base64.StdEncoding.EncodeToString([]byte("warn")) + "\"}\n\n",
			"data: {\"exit\":7}\n\n",
		},
	}
}

func (c *shimFakeClient) CreateSession(ctx context.Context, req *pb.CreateSessionRequest, _ ...grpc.CallOption) (*pb.CreateSessionResponse, error) {
	c.creates = append(c.creates, req)
	return &pb.CreateSessionResponse{SessionId: c.sessionID, PodIp: "10.42.0.5"}, nil
}

func (c *shimFakeClient) WriteFile(ctx context.Context, req *pb.WriteFileRequest, _ ...grpc.CallOption) (*pb.WriteFileResponse, error) {
	// Emulate sandboxd's offset semantics: mode="w" truncates first, then
	// every chunk lands at its byte offset (chunked 4 MiB writes reassemble
	// into one file, not three overwrites).
	buf := []byte(c.written[req.Path])
	if req.Mode == "w" {
		buf = buf[:0]
	}
	if int(req.Offset) > len(buf) {
		grown := make([]byte, req.Offset)
		copy(grown, buf)
		buf = grown
	}
	var payload []byte
	if req.Encoding == "base64" {
		decoded, err := base64.StdEncoding.DecodeString(req.Content)
		if err != nil {
			return nil, err
		}
		payload = decoded
	} else {
		payload = []byte(req.Content)
	}
	if req.Offset > 0 || len(payload) == 0 {
		copy(buf[req.Offset:], payload)
		if int(req.Offset)+len(payload) > len(buf) {
			buf = append(buf[:req.Offset], payload...)
		}
	} else {
		buf = append(buf[:0], payload...)
	}
	c.written[req.Path] = string(buf)
	return &pb.WriteFileResponse{Ok: true}, nil
}

func (c *shimFakeClient) ExecStream(ctx context.Context, req *pb.ExecRequest, _ ...grpc.CallOption) (pb.SandboxService_ExecStreamClient, error) {
	c.execReqs = append(c.execReqs, req)
	if c.execErr != nil {
		return nil, c.execErr
	}
	return &shimStream{chunks: append([]string{}, c.stream...)}, nil
}

// shimStream plays canned SSE chunks; it satisfies the generated client
// stream interface (Recv plus the embedded grpc.ClientStream surface).
type shimStream struct {
	grpc.ClientStream
	chunks []string
	i      int
}

func (s *shimStream) Recv() (*pb.ExecStreamResponse, error) {
	if s.i >= len(s.chunks) {
		return nil, io.EOF
	}
	chunk := s.chunks[s.i]
	s.i++
	return &pb.ExecStreamResponse{Chunk: chunk}, nil
}

// withShimHome isolates the hook's session + staging manifest into a temp
// sandbox data dir, and pins stdin to a closed file so stdinState never
// blocks on the test runner's own stdin.
func withShimHome(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	t.Setenv("K8E_SANDBOX_CERT_DIR", dir)
	t.Setenv("K8E_SANDBOX_TENANT", "")
	t.Setenv("K8E_SANDBOX_HOOK_DIR", filepath.Join(dir, "shims"))
	stdin, err := os.Open(os.DevNull)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { stdin.Close() })
	oldStdin := os.Stdin
	os.Stdin = stdin
	t.Cleanup(func() { os.Stdin = oldStdin })
	return dir
}

// captureStdout swaps os.Stdout for a pipe, runs fn, and returns what was
// printed. The hook must write the interpreter's output to the real stdout
// stream, so the tests capture it there.
func captureStdout(t *testing.T, fn func()) string {
	t.Helper()
	old := os.Stdout
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	os.Stdout = w
	out := make(chan string, 1)
	go func() {
		buf, _ := io.ReadAll(r)
		out <- string(buf)
	}()
	fn()
	w.Close()
	os.Stdout = old
	return <-out
}

// TestShimExecStreamOutputAndExitCode is the transparency contract: the
// sandbox's stdout and stderr land on the caller's streams and the exit code
// is the program's own (7 here, not 0).
func TestShimExecStreamOutputAndExitCode(t *testing.T) {
	withShimHome(t)
	fake := newShimFake()
	c := &client.Client{SandboxServiceClient: fake}

	var out, errw bytes.Buffer
	code, err := shimExecStream(c, "sess-1", &langrun.Plan{
		Lang:    langrun.LangPython,
		Command: "python3 '-c' 'print(41+1)'",
	}, &out, &errw)
	if err != nil {
		t.Fatal(err)
	}
	if code != 7 {
		t.Fatalf("exit = %d, want 7", code)
	}
	if !strings.Contains(out.String(), "hello sandbox") {
		t.Fatalf("stdout = %q", out.String())
	}
	if !strings.Contains(errw.String(), "warn") {
		t.Fatalf("stderr = %q", errw.String())
	}
	if len(fake.execReqs) != 1 {
		t.Fatalf("exec requests = %d", len(fake.execReqs))
	}
	if got := fake.execReqs[0].Command; got != "python3 '-c' 'print(41+1)'" {
		t.Fatalf("exec command = %q", got)
	}
	if fake.execReqs[0].Language != "python" {
		t.Fatalf("exec language = %q", fake.execReqs[0].Language)
	}
}

// TestShimStagePlanPushesFilesOnce covers the hot-path expectation: the hook
// runs on EVERY interpreter invocation, so the second run of the same script
// must not re-upload it (the staging manifest records size + mtime).
func TestShimStagePlanPushesFilesOnce(t *testing.T) {
	dir := withShimHome(t)
	script := filepath.Join(dir, "train.py")
	if err := os.WriteFile(script, []byte("print(1)\n"), 0644); err != nil {
		t.Fatal(err)
	}
	fake := newShimFake()
	c := &client.Client{SandboxServiceClient: fake}
	plan := &langrun.Plan{
		Lang:    langrun.LangPython,
		Command: "python3 '/workspace/train.py'",
		Stage:   []langrun.StageFile{{Local: script, Remote: "/workspace/train.py"}},
	}

	for i, want := range []int{1, 0} {
		fake.written = map[string]string{}
		if err := stagePlan(c, "sess-1", plan); err != nil {
			t.Fatalf("run %d: %v", i, err)
		}
		if len(fake.written) != want {
			t.Fatalf("run %d: writes = %d, want %d (paths %v)", i, len(fake.written), want, keysOf(fake.written))
		}
	}
	// A changed script must upload again.
	if err := os.WriteFile(script, []byte("print(2)\n"), 0644); err != nil {
		t.Fatal(err)
	}
	fake.written = map[string]string{}
	if err := stagePlan(c, "sess-1", plan); err != nil {
		t.Fatal(err)
	}
	if len(fake.written) != 1 {
		t.Fatalf("a changed file must re-upload: %v", keysOf(fake.written))
	}
}

// TestShimStagePlanInMemoryFilesAlwaysUpload: stdin scripts have no local
// stat to compare, so they are always written.
func TestShimStagePlanInMemoryFilesAlwaysUpload(t *testing.T) {
	withShimHome(t)
	fake := newShimFake()
	c := &client.Client{SandboxServiceClient: fake}
	plan := &langrun.Plan{
		Lang:    langrun.LangPython,
		Command: "python3 '/workspace/_k8e_stdin.py'",
		Stage:   []langrun.StageFile{{Remote: "/workspace/_k8e_stdin.py", Data: []byte("print('x')")}},
	}
	for i := 0; i < 2; i++ {
		fake.written = map[string]string{}
		if err := stagePlan(c, "sess-1", plan); err != nil {
			t.Fatal(err)
		}
		if got := fake.written["/workspace/_k8e_stdin.py"]; got != "print('x')" {
			t.Fatalf("run %d: staged content = %q", i, got)
		}
	}
}

// TestShimRunEndToEnd drives the whole hook path with the gateway faked:
// session creation, staging, exec, exit code — the shape a laptop agent gets
// for `python3 train.py` once the hook is installed.
func TestShimRunEndToEnd(t *testing.T) {
	dir := withShimHome(t)
	script := filepath.Join(dir, "train.py")
	if err := os.WriteFile(script, []byte("print(1)\n"), 0644); err != nil {
		t.Fatal(err)
	}
	oldWd, _ := os.Getwd()
	if err := os.Chdir(dir); err != nil {
		t.Fatal(err)
	}
	defer os.Chdir(oldWd)

	fake := newShimFake()
	c := &client.Client{SandboxServiceClient: fake}

	var code int
	out := captureStdout(t, func() {
		var err error
		code, err = shimRunWithClient(c, "python3", []string{"python3", "train.py"})
		if err != nil {
			t.Errorf("shim run: %v", err)
		}
	})
	if code != 7 {
		t.Fatalf("exit = %d, want 7", code)
	}
	if !strings.Contains(out, "hello sandbox") {
		t.Fatalf("stdout = %q", out)
	}
	if len(fake.creates) == 0 {
		t.Fatal("the hook must create a session when none exists")
	}
	if got := fake.written["/workspace/train.py"]; got != "print(1)\n" {
		t.Fatalf("staged script = %q", got)
	}
	if len(fake.execReqs) != 1 {
		t.Fatalf("exec requests = %d", len(fake.execReqs))
	}
	if fake.execReqs[0].Command != "'python3' '/workspace/train.py'" {
		t.Fatalf("exec command = %q", fake.execReqs[0].Command)
	}
}

// TestShimRunReusesSession: a second invocation must reuse the session the
// first one created (one pod, one workspace — the state file the CLI's own
// `run` shares).
func TestShimRunReusesSession(t *testing.T) {
	dir := withShimHome(t)
	oldWd, _ := os.Getwd()
	if err := os.Chdir(dir); err != nil {
		t.Fatal(err)
	}
	defer os.Chdir(oldWd)

	fake := newShimFake()
	c := &client.Client{SandboxServiceClient: fake}
	for i := 0; i < 2; i++ {
		if _, err := shimRunWithClient(c, "python3", []string{"python3", "-c", "pass"}); err != nil {
			t.Fatalf("run %d: %v", i, err)
		}
	}
	if len(fake.creates) != 1 {
		t.Fatalf("create calls = %d, want 1 (the session must be reused)", len(fake.creates))
	}
}

// TestShimRunUnsupportedInterpreter covers the honest decline: the hook's
// language table IS the sandbox's toolchain, and anything else is reported,
// never silently mis-executed.
func TestShimRunUnsupportedInterpreter(t *testing.T) {
	withShimHome(t)
	fake := newShimFake()
	c := &client.Client{SandboxServiceClient: fake}
	code, err := shimRunWithClient(c, "ruby", []string{"ruby", "app.rb"})
	if err == nil || code == 0 {
		t.Fatalf("unsupported interpreter must fail: code=%d err=%v", code, err)
	}
	if !strings.Contains(err.Error(), "unsupported") {
		t.Fatalf("error must name the lack of support: %v", err)
	}
}

// TestShimRunGatewayFailureFailsClosed pins the security property: with the
// hook on, an unreachable gateway fails the invocation rather than running
// it locally and letting the agent believe it was isolated.
func TestShimRunGatewayFailureFailsClosed(t *testing.T) {
	withShimHome(t)
	t.Setenv(hookEnvName, "1")
	t.Setenv("K8E_SANDBOX_ENDPOINT", "127.0.0.1:1") // nothing listens
	saved := dialShimClientFn
	dialShimClientFn = func() (*client.Client, error) { return nil, errShimUnreachable }
	defer func() { dialShimClientFn = saved }()
	if code := runShimInvocation("python3", []string{"python3", "-c", "pass"}); code == 0 {
		t.Fatal("an unreachable gateway must not let the invocation succeed")
	}
}

// TestShimRunHookZeroFallsBackLocal: the documented escape hatch —
// K8E_SANDBOX_HOOK=0 runs the real local interpreter.
func TestShimRunHookZeroFallsBackLocal(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix-specific exec fallback test")
	}
	withShimHome(t)
	t.Setenv(hookEnvName, "0")
	// /bin/sh stands in for the real interpreter: the fallback resolves it on
	// PATH (outside the shim dir) and runs it with the caller's argv.
	tmpPath := t.TempDir()
	link := filepath.Join(tmpPath, "python3")
	if err := os.Symlink("/bin/sh", link); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", tmpPath)
	code := runShimInvocation("python3", []string{"python3", "-c", "exit 9"})
	if code != 9 {
		t.Fatalf("fallback exit = %d, want 9", code)
	}
}

// TestShimRunHookZeroMissingInterpreter: when there is nothing to fall back
// to, the message names the interpreter instead of a bare 127 with no context.
func TestShimRunHookZeroMissingInterpreter(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix-specific exec fallback test")
	}
	withShimHome(t)
	t.Setenv(hookEnvName, "0")
	t.Setenv("PATH", t.TempDir())
	if code := runShimInvocation("npx", []string{"npx"}); code != 127 {
		t.Fatalf("missing interpreter exit = %d, want 127", code)
	}
}

func keysOf(m map[string]string) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	return out
}

// TestExecLocalInterpreterPropagatesDisable covers the propagation rule: a
// nested python3 the fallback's child spawns must not route through the hook
// again — K8E_SANDBOX_HOOK=0 means "run this invocation locally", not "run
// half of it locally".
func TestExecLocalInterpreterPropagatesDisable(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix-specific exec fallback test")
	}
	withShimHome(t)
	t.Setenv(hookEnvName, "0")
	// The throwaway python3 on PATH is /bin/sh; it re-invokes `python3 -c
	// 'echo $K8E_SANDBOX_HOOK'` through PATH — which resolves to the shim. The
	// nested call must see K8E_SANDBOX_HOOK=0 from the parent's env and run
	// locally, not fail trying to reach a sandbox.
	tmpDir := t.TempDir()
	link := filepath.Join(tmpDir, "python3")
	if err := os.Symlink("/bin/sh", link); err != nil {
		t.Fatal(err)
	}
	// A shim dir with a python3 shim that would fail closed when the hook is
	// active — proving the disable propagated rather than the nested call
	// routing remotely and erroring.
	shims := filepath.Join(withShimHome(t), "shims")
	if err := os.MkdirAll(shims, 0755); err != nil {
		t.Fatal(err)
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(exe, filepath.Join(shims, "python3")); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", shims+":"+tmpDir)
	// The nested python3 resolves to the shim; its own command asserts the
	// env var (0 = propagated and used, anything else = the hook was still
	// live, which would fail closed against an unreachable gateway).
	code := runShimInvocation("python3", []string{"python3", "-c", "test \"$K8E_SANDBOX_HOOK\" = 0"})
	if code != 0 {
		t.Fatalf("nested call exit = %d, want 0 (the disable must propagate, not route remotely)", code)
	}
}

// TestWriteShimFileEmptyCreatesTheRemoteFile pins the empty-file case: a
// zero-byte script must still exist remotely, or `python3 empty.py` would
// fail with "no such file" simply because the staging loop had nothing to
// write.
func TestWriteShimFileEmptyCreatesTheRemoteFile(t *testing.T) {
	withShimHome(t)
	fake := newShimFake()
	c := &client.Client{SandboxServiceClient: fake}
	if err := writeShimFile(c, "sess-1", "/workspace/empty.py", []byte{}); err != nil {
		t.Fatal(err)
	}
	if got, ok := fake.written["/workspace/empty.py"]; !ok {
		t.Fatal("an empty file must be created remotely")
	} else if got != "" {
		t.Fatalf("remote content = %q, want empty", got)
	}

	// And a multi-chunk write reassembles exactly.
	fake.written = map[string]string{}
	big := make([]byte, shimChunkBytes*2+1234)
	for i := range big {
		big[i] = byte(i % 251)
	}
	if err := writeShimFile(c, "sess-1", "/workspace/big.bin", big); err != nil {
		t.Fatal(err)
	}
	if got := fake.written["/workspace/big.bin"]; got != string(big) {
		t.Fatalf("chunked write mismatch: %d vs %d bytes", len(got), len(big))
	}
}
