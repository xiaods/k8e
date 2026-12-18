package sandboxcli

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/sirupsen/logrus"
	"github.com/urfave/cli"
	"github.com/xiaods/k8e/pkg/sandbox/client"
	"github.com/xiaods/k8e/pkg/sandbox/envdstream"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const errSessionNotFound = "not found"

// ErrSessionGone is returned when a sandbox session has expired or been destroyed.
var ErrSessionGone = errors.New("sandbox session expired or destroyed")

// newClientFromCtx creates a gRPC client using endpoint/apikey from global flags,
// env, and optional ~/.k8e/sandbox/profiles.yaml profile (KIP-17).
func newClientFromCtx(ctx *cli.Context) (*client.Client, *ExitError) {
	resolved, err := ResolveConn(ctx.GlobalString("endpoint"), ctx.GlobalString("apikey"), ctx.GlobalString("profile"), "")
	if err != nil {
		return nil, printErrorExit(err.Error(), 1)
	}
	ApplyResolvedConn(resolved)

	var c *client.Client
	if resolved.Endpoint != "" {
		c, err = client.NewClientWithEndpoint(resolved.Endpoint, resolved.APIKey)
	} else {
		c, err = client.NewClient()
	}
	if err != nil {
		return nil, printErrorExit("sandbox not reachable: "+err.Error(), 2)
	}
	return c, nil
}

// readCode returns code from arg (priority) or stdin pipe.
func readCode(ctx *cli.Context) (string, error) {
	code := ctx.Args().First()
	if code != "" {
		return code, nil
	}
	stat, _ := os.Stdin.Stat()
	if (stat.Mode() & os.ModeCharDevice) != 0 {
		return "", fmt.Errorf("code required (provide as argument or via stdin)")
	}
	data, err := io.ReadAll(os.Stdin)
	if err != nil {
		return "", fmt.Errorf("read stdin: %w", err)
	}
	return string(data), nil
}

// isMultiLine returns true if code contains a newline.
func isMultiLine(code string) bool {
	return strings.Contains(code, "\n")
}

// ensureSession resolves session ID, auto-creating one with manifest if needed.
// Returns (sessionID, needsFinalize, error).
func ensureSession(client *client.Client, ctx *cli.Context) (string, bool, error) {
	sid, err := resolveSession(context.Background(), ctx.String("tenant"), ctx.String("session-id"))
	if err != nil {
		return "", false, err
	}
	if sid != "" {
		return sid, false, nil
	}

	var hosts []string
	if raw := ctx.String("allowed-hosts"); raw != "" {
		hosts = strings.Split(raw, ",")
	}
	// Bound the create RPC: without a deadline a dead gateway hangs the command
	// and leaves a "creating" placeholder that wedges later runs (session.go
	// reclaims it only after the stale window).
	cctx, cancel := context.WithTimeout(context.Background(), sessionCreateTimeout)
	defer cancel()
	resp, err := client.SandboxServiceClient.CreateSession(cctx, &pb.CreateSessionRequest{
		TenantId: ctx.String("tenant"), RuntimeClass: "gvisor", AllowedHosts: hosts,
		Template: ctx.String("template"),
	})
	if err != nil {
		// Never leave a "creating" placeholder behind on failure: the next run
		// must be able to retry immediately instead of waiting for stale recovery.
		_ = clearState(ctx.String("tenant"))
		return "", false, fmt.Errorf("create session: %w", err)
	}
	sid = resp.SessionId

	manifest, mErr := resolveManifest(ctx)
	if mErr != nil {
		client.SandboxServiceClient.DestroySession(withRPCDeadline(), &pb.DestroySessionRequest{SessionId: sid})
		_ = clearState(ctx.String("tenant"))
		return "", false, fmt.Errorf("manifest: %w", mErr)
	}
	if manifest != nil {
		if err := materializeManifest(client, sid, manifest); err != nil {
			client.SandboxServiceClient.DestroySession(withRPCDeadline(), &pb.DestroySessionRequest{SessionId: sid})
			_ = clearState(ctx.String("tenant"))
			return "", false, fmt.Errorf("manifest materialization: %w", err)
		}
	}
	return sid, true, nil
}

// isInterpretedLang returns true for languages that need shell wrapping.
func isInterpretedLang(lang string) bool {
	switch strings.ToLower(lang) {
	case "python", "python3", "py", "node", "nodejs", "js", "javascript", "ts", "typescript":
		return true
	}
	return false
}

// buildCommand wraps code for a given language.
// bash: pass through as-is. python/node/ts: single-line uses -c/-e, multi-line uses temp file.
func buildCommand(lang, code string) string {
	switch strings.ToLower(lang) {
	case "python", "python3", "py":
		if isMultiLine(code) {
			return "python3 /workspace/_k8e_run.py"
		}
		return fmt.Sprintf("python3 -c %q", code)
	case "node", "nodejs", "js", "javascript":
		if isMultiLine(code) {
			return "node /workspace/_k8e_run.js"
		}
		return fmt.Sprintf("node -e %q", code)
	case "ts", "typescript":
		// tsx always creates /tmp/tsx-0. Redirect via TMPDIR.
		return "TMPDIR=/workspace tsx /workspace/_k8e_run.ts"
	default: // bash / sh
		return code
	}
}

// writeCodeFile writes multi-line code to the sandbox workspace via WriteFile RPC.
func writeCodeFile(client *client.Client, sid, lang, code string) error {
	path := "/workspace/_k8e_run.py"
	switch strings.ToLower(lang) {
	case "node", "nodejs", "js", "javascript":
		path = "/workspace/_k8e_run.js"
	case "ts", "typescript":
		path = "/workspace/_k8e_run.ts"
	}
	_, err := client.SandboxServiceClient.WriteFile(withRPCDeadline(), &pb.WriteFileRequest{
		SessionId: sid, Path: path, Content: code, Mode: "w",
	})
	return err
}

// ── RunCommand ──────────────────────────────────────────────────────────────

func RunCommand() cli.Command {
	return cli.Command{
		Name:      "run",
		Usage:     "Run code or a shell command in a sandbox. Auto-creates session if needed.",
		ArgsUsage: "<code>",
		Flags: []cli.Flag{
			cli.StringFlag{Name: "lang", Value: "bash", Usage: "Language hint: python, bash (default), node, ts"},
			cli.IntFlag{Name: "timeout", Value: 30, Usage: "Timeout in seconds. With --background it caps how long the run may live; omit it to leave a background run uncapped"},
			cli.StringFlag{Name: "session-id", EnvVar: "K8E_SANDBOX_SESSION_ID", Usage: "Explicit session ID"},
			cli.StringFlag{Name: "tenant", EnvVar: "K8E_SANDBOX_TENANT", Usage: "Tenant for cross-process session reuse"},
			cli.StringFlag{Name: "template", Usage: "Template reference to create from (KIP-31; only when auto-creating session)"},
			cli.BoolFlag{Name: "background", Usage: "Submit asynchronously, return run_id immediately"},
			cli.BoolFlag{Name: "raw", Usage: "Stream raw output (no JSON wrapper)"},
			cli.StringFlag{Name: "manifest", Usage: "Path to workspace manifest (only when auto-creating session)"},
			cli.StringFlag{Name: "git-repo", Usage: "Git repo to clone (only when auto-creating session)"},
			cli.StringFlag{Name: "git-ref", Value: "main", Usage: "Git ref for --git-repo"},
			cli.StringFlag{Name: "git-path", Value: "repo", Usage: "Destination path for --git-repo"},
			cli.StringFlag{Name: "allowed-hosts", Usage: "Comma-separated FQDN egress allowlist (only when auto-creating session)"},
		},
		Action: runAction,
	}
}

// resolveRunTimeout returns the effective exec timeout for `run`.
//
// A foreground exec keeps the 30s default (the server applies the same default
// when it receives 0). A background run is a *detached* process — the documented
// `run --background` + `expose` flow starts web servers — so it is uncapped
// unless --timeout was passed explicitly: sandboxd SIGKILLs a background run
// once its timeout expires, and inheriting the foreground default used to kill
// every exposed service thirty seconds after submission.
func resolveRunTimeout(ctx *cli.Context, background bool) int32 {
	timeout := int32(ctx.Int("timeout"))
	if timeout < 0 {
		// sandboxd parses timeout as an unsigned integer; a negative value would
		// make the request body unparseable (HTTP 400) instead of meaningful.
		timeout = 0
	}
	if background && !ctx.IsSet("timeout") {
		return 0
	}
	return timeout
}

func runBackground(cli *client.Client, ctx *cli.Context, code, lang string) error {
	sid, _, err := ensureSession(cli, ctx)
	if err != nil {
		return printErrorExit(err.Error(), 2)
	}
	cmd := buildCommand(lang, code)
	timeout := resolveRunTimeout(ctx, true)
	rctx, cancel := rpcCtx(timeout)
	defer cancel()
	resp, err := cli.SandboxServiceClient.Exec(rctx, &pb.ExecRequest{
		SessionId: sid, Command: cmd, Timeout: timeout, Workdir: "/workspace", Background: true,
	})
	if err != nil {
		return printErrorExit("background submit: "+err.Error(), 2)
	}
	printJSON(map[string]any{"run_id": resp.RunId, "status": resp.Status, "session_id": sid, "timeout": timeout})
	return nil
}

func runExec(cli *client.Client, ctx *cli.Context, req *pb.ExecRequest, sid string, needsFinalize, raw bool) error {
	retry := func() (int, error) {
		clearState(ctx.String("tenant"))
		s, f, e := ensureSession(cli, ctx)
		if e != nil {
			return 1, e
		}
		req.SessionId = s
		if raw {
			return runStream(cli, req, s, f, ctx.String("tenant"))
		}
		err := runJSON(cli, req, s, f, ctx.String("tenant"))
		return 0, err
	}

	if raw {
		exitCode, err := runStream(cli, req, sid, needsFinalize, ctx.String("tenant"))
		if isSessionExpired(err) {
			exitCode, err = retry()
		}
		if err != nil {
			return err
		}
		return &ExitError{ExitCode: exitCode}
	}
	if err := runJSON(cli, req, sid, needsFinalize, ctx.String("tenant")); err != nil {
		if isSessionExpired(err) {
			_, retryErr := retry()
			return retryErr
		}
		return err
	}
	return nil
}

func runAction(ctx *cli.Context) error {
	code, err := readCode(ctx)
	if err != nil {
		return printErrorExit(err.Error(), 1)
	}
	lang := ctx.String("lang")
	raw := ctx.Bool("raw")

	cli, exitErr := newClientFromCtx(ctx)
	if exitErr != nil {
		return exitErr
	}
	defer cli.Close()

	// Background mode: submit async, return run_id immediately
	if ctx.Bool("background") {
		return runBackground(cli, ctx, code, lang)
	}

	sid, needsFinalize, err := ensureSession(cli, ctx)
	if err != nil {
		return printErrorExit(err.Error(), 2)
	}

	if isInterpretedLang(lang) && (isMultiLine(code) || strings.HasPrefix(lang, "ts")) {
		if err := writeCodeFile(cli, sid, lang, code); err != nil {
			return printErrorExit("write code: "+err.Error(), 1)
		}
	}

	cmd := buildCommand(lang, code)
	req := &pb.ExecRequest{
		SessionId: sid, Command: cmd, Timeout: resolveRunTimeout(ctx, false), Workdir: "/workspace", Language: lang,
	}
	return runExec(cli, ctx, req, sid, needsFinalize, raw)
}

// rawWriter turns the envd output frames into the bytes the command
// actually printed: stdout payloads to stdout, stderr payloads to stderr,
// the exit code to the returned value.
//
// The pid frame is dropped — it names the guest process, and printing it
// would corrupt the command's output.
type rawWriter struct {
	out  io.Writer
	errw io.Writer
	exit *int
}

// write emits one frame.
func (w *rawWriter) write(f envdstream.Frame) {
	switch {
	case f.Exit != nil:
		w.exit = f.Exit
	case f.PID != nil:
		// The start frame — nothing to print.
	case f.Channel == envdstream.ChannelStderr:
		w.errw.Write(f.Payload)
	case f.Channel == envdstream.ChannelStdout:
		w.out.Write(f.Payload)
	default:
		// Not an envd output frame (an older sandboxd writing plain
		// text, or an SSE comment). Pass it through unchanged rather
		// than dropping it.
		w.out.Write(f.Raw)
	}
}

// runStream executes a command and streams its output verbatim.
//
// The gateway forwards the envd SSE frames, whose payloads are base64 so
// that newlines and ANSI escapes cannot break a frame boundary. `--raw`
// promises "raw output (no JSON wrapper)", so the frames are decoded here
// and the bytes the command actually printed are written to stdout/stderr
// as they arrive.
//
// The exit code comes from the terminal {"exit":N} frame. Without it a
// failing command would be reported as success.
func runStream(client *client.Client, req *pb.ExecRequest, sid string, needsFinalize bool, tenant string) (exitCode int, err error) {
	rctx, cancel := rpcCtx(req.Timeout)
	defer cancel()
	stream, err := client.SandboxServiceClient.ExecStream(rctx, req)
	if err != nil {
		if isSessionExpired(err) {
			return 1, fmt.Errorf("%w: session %s", ErrSessionGone, req.SessionId)
		}
		logrus.Errorf("exec stream: %v", err)
		return 1, err
	}

	var (
		streamErr error
		decoder   envdstream.Decoder
	)
	writer := &rawWriter{out: os.Stdout, errw: os.Stderr}
	emit := func(frames []envdstream.Frame) {
		for _, f := range frames {
			writer.write(f)
		}
	}

	for {
		chunk, recvErr := stream.Recv()
		if recvErr != nil {
			if recvErr.Error() == "EOF" || strings.Contains(recvErr.Error(), "EOF") {
				break
			}
			streamErr = recvErr
			break
		}
		emit(decoder.Feed([]byte(chunk.Chunk)))
	}
	emit(decoder.Flush())

	if needsFinalize {
		_ = finalizeState(tenant, sid)
	}

	if streamErr != nil {
		fmt.Fprintf(os.Stderr, "stream error: %v\n", streamErr)
		return 1, nil
	}
	if writer.exit != nil {
		return *writer.exit, nil
	}
	return 0, nil
}

// rpcCtx returns a context with a deadline for one sandbox RPC: the sandbox
// command timeout plus dial/connect slack. The CLI previously used
// context.Background() everywhere, so a dead gateway hung every command and
// left a stale "creating" session placeholder behind on Ctrl-C.
func rpcCtx(timeoutSecs int32) (context.Context, context.CancelFunc) {
	if timeoutSecs <= 0 {
		timeoutSecs = 30
	}
	return context.WithTimeout(context.Background(), time.Duration(timeoutSecs+15)*time.Second)
}

// withRPCDeadline bounds a one-shot gateway RPC like rpcCtx but returns just
// the context — the cancel is dropped and the timer is garbage-collected
// when the RPC returns. Used for command actions that previously passed a
// bare context.Background(), where a dead gateway would wedge the command
// indefinitely. Not used for streaming/long-poll RPCs (Exec/PollRun/etc.)
// that have their own timeout semantics.
func withRPCDeadline() context.Context {
	ctx, _ := rpcCtx(30)
	return ctx
}

func isSessionExpired(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, ErrSessionGone) {
		return true
	}
	st, ok := status.FromError(err)
	if !ok {
		return false
	}
	switch st.Code() {
	case codes.NotFound:
		return true
	case codes.FailedPrecondition:
		return true
	case codes.Unavailable:
		return true
	}
	return false
}

func runJSON(client *client.Client, req *pb.ExecRequest, sid string, needsFinalize bool, tenant string) error {
	rctx, cancel := rpcCtx(req.Timeout)
	defer cancel()
	resp, err := client.SandboxServiceClient.Exec(rctx, req)
	if err != nil {
		if isSessionExpired(err) {
			return fmt.Errorf("%w: session %s", ErrSessionGone, sid)
		}
		return printErrorExit("exec: "+err.Error(), 2)
	}
	if needsFinalize {
		_ = finalizeState(tenant, sid)
	}
	printJSON(map[string]any{
		"stdout":      resp.Stdout,
		"stderr":      resp.Stderr,
		"exit_code":   resp.ExitCode,
		"session_id":  sid,
		"status":      resp.Status,
		"duration_ms": resp.DurationMs,
		"truncated":   resp.Truncated,
		"language":    resp.Language,
	})
	return nil
}

// ── StatusCommand ───────────────────────────────────────────────────────────

func StatusCommand() cli.Command {
	return cli.Command{
		Name:  "status",
		Usage: "Check sandbox service availability and current session",
		Action: func(ctx *cli.Context) error {
			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			// lightweight probe (5s deadline — a dead gateway must fail fast, not
			// hang the status command)
			pctx, pcancel := context.WithTimeout(context.Background(), 5*time.Second)
			_, err := client.SandboxServiceClient.DestroySession(pctx,
				&pb.DestroySessionRequest{SessionId: "healthcheck-probe-noop"})
			pcancel()
			available := err == nil || strings.Contains(err.Error(), errSessionNotFound)
			errMsg := ""
			if !available && err != nil {
				errMsg = err.Error()
			}

			sid, tid := "", ""
			if state, _ := loadState("default"); state != nil && state.SessionID != "" {
				sid = state.SessionID
				tid = state.TenantID
			}
			if envSid := os.Getenv("K8E_SANDBOX_SESSION_ID"); envSid != "" && sid == "" {
				sid = envSid
			}
			if t := os.Getenv("K8E_SANDBOX_TENANT"); t != "" && tid == "" {
				tid = t
			}

			printJSON(map[string]any{"available": available, "session_id": sid, "tenant_id": tid, "error": errMsg})
			return nil
		},
	}
}

// ── CreateCommand ───────────────────────────────────────────────────────────

func CreateCommand() cli.Command {
	return cli.Command{
		Name:  "create",
		Usage: "Create a new sandbox session",
		Flags: []cli.Flag{
			cli.StringFlag{Name: "runtime", Value: "gvisor", Usage: "Runtime class: gvisor, kata, firecracker"},
			cli.StringFlag{Name: "template", Usage: "Template reference to create from (KIP-31; e.g. my-template or my-template:v1)"},
			cli.StringFlag{Name: "tenant", EnvVar: "K8E_SANDBOX_TENANT", Usage: "Tenant identifier"},
			cli.StringFlag{Name: "allowed-hosts", Usage: "Comma-separated FQDN egress allowlist"},
			cli.StringFlag{Name: "session-id", Usage: "Custom session ID"},
			cli.StringSliceFlag{Name: "env", Usage: "Non-sensitive env KEY=VAL (repeatable); applied at exec time"},
			cli.StringSliceFlag{Name: "secret", Usage: "Secret ref ENV_VAR=secretName:key (repeatable); resolved at exec time"},
			cli.StringFlag{Name: "manifest", Usage: "Path to workspace manifest YAML file"},
			cli.StringFlag{Name: "git-repo", Usage: "Git repository URL to clone (shortcut)"},
			cli.StringFlag{Name: "git-ref", Value: "main", Usage: "Git ref for --git-repo"},
			cli.StringFlag{Name: "git-path", Value: "repo", Usage: "Destination path for --git-repo"},
		},
		Action: func(ctx *cli.Context) error {
			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			var hosts []string
			if raw := ctx.String("allowed-hosts"); raw != "" {
				hosts = strings.Split(raw, ",")
			}

			env, envErr := parseEnvFlags(ctx.StringSlice("env"))
			if envErr != nil {
				return printErrorExit(envErr.Error(), 1)
			}
			secretRefs, secErr := parseSecretFlags(ctx.StringSlice("secret"))
			if secErr != nil {
				return printErrorExit(secErr.Error(), 1)
			}

			resp, err := client.SandboxServiceClient.CreateSession(withRPCDeadline(), &pb.CreateSessionRequest{
				SessionId:    ctx.String("session-id"),
				TenantId:     ctx.String("tenant"),
				RuntimeClass: ctx.String("runtime"),
				Template:     ctx.String("template"),
				AllowedHosts: hosts,
				Env:          env,
				SecretRefs:   secretRefs,
			})
			if err != nil {
				return printErrorExit("create session: "+err.Error(), 2)
			}

			sid := resp.SessionId

			// materialize manifest if provided
			manifest, mErr := resolveManifest(ctx)
			if mErr != nil {
				client.SandboxServiceClient.DestroySession(withRPCDeadline(), &pb.DestroySessionRequest{SessionId: sid})
				return printErrorExit("manifest: "+mErr.Error(), 1)
			}
			if manifest != nil {
				if err := materializeManifest(client, sid, manifest); err != nil {
					client.SandboxServiceClient.DestroySession(withRPCDeadline(), &pb.DestroySessionRequest{SessionId: sid})
					return printErrorExit("manifest materialization failed: "+err.Error(), 1)
				}
			}

			// always write state file (unless explicit session-id)
			if ctx.String("session-id") == "" {
				_ = finalizeState(ctx.String("tenant"), resp.SessionId)
			}

			count := 0
			if manifest != nil {
				count = len(manifest.Entries)
			}
			printJSON(map[string]any{"session_id": resp.SessionId, "pod_ip": resp.PodIp, "entries_materialized": count})
			return nil
		},
	}
}

// parseEnvFlags converts repeatable --env KEY=VAL flags into a map.
// Empty input returns nil (no env field on the CreateSession request).
func parseEnvFlags(items []string) (map[string]string, error) {
	if len(items) == 0 {
		return nil, nil
	}
	out := make(map[string]string, len(items))
	for _, item := range items {
		k, v, ok := strings.Cut(item, "=")
		if !ok || k == "" {
			return nil, fmt.Errorf("invalid --env %q, expected KEY=VAL", item)
		}
		out[k] = v
	}
	return out, nil
}

// parseSecretFlags converts --secret ENV_VAR=secretName:key into SecretRef messages.
func parseSecretFlags(items []string) ([]*pb.SecretRef, error) {
	if len(items) == 0 {
		return nil, nil
	}
	out := make([]*pb.SecretRef, 0, len(items))
	for _, item := range items {
		envVar, rest, ok := strings.Cut(item, "=")
		if !ok || envVar == "" {
			return nil, fmt.Errorf("invalid --secret %q, expected ENV_VAR=secretName:key", item)
		}
		secretName, key, ok := strings.Cut(rest, ":")
		if !ok || secretName == "" || key == "" {
			return nil, fmt.Errorf("invalid --secret %q, expected ENV_VAR=secretName:key", item)
		}
		out = append(out, &pb.SecretRef{EnvVar: envVar, SecretName: secretName, Key: key})
	}
	return out, nil
}

// GetCommand fetches a single session from the gateway.
func GetCommand() cli.Command {
	return cli.Command{
		Name:      "get",
		Usage:     "Get sandbox session details (phase, runtime, env keys — never secret values)",
		ArgsUsage: "<session-id>",
		Action: func(ctx *cli.Context) error {
			sid := ctx.Args().First()
			if sid == "" {
				return printErrorExit("session-id required", 1)
			}
			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()
			resp, err := client.SandboxServiceClient.GetSession(withRPCDeadline(), &pb.GetSessionRequest{SessionId: sid})
			if err != nil {
				return printErrorExit("get session: "+err.Error(), 2)
			}
			printJSON(sessionViewJSON(resp))
			return nil
		},
	}
}

// SessionsCommand lists sessions visible to the gateway.
func SessionsCommand() cli.Command {
	return cli.Command{
		Name:  "sessions",
		Usage: "List sandbox sessions (default: Active only)",
		Flags: []cli.Flag{
			cli.StringFlag{Name: "phase", Value: "Active", Usage: "Filter phase, or 'all'"},
		},
		Action: func(ctx *cli.Context) error {
			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()
			resp, err := client.SandboxServiceClient.ListSessions(withRPCDeadline(), &pb.ListSessionsRequest{
				Phase: ctx.String("phase"),
			})
			if err != nil {
				return printErrorExit("list sessions: "+err.Error(), 2)
			}
			list := make([]any, 0, len(resp.Sessions))
			for _, s := range resp.Sessions {
				list = append(list, sessionViewJSON(s))
			}
			printJSON(map[string]any{"sessions": list})
			return nil
		},
	}
}

func sessionViewJSON(s *pb.GetSessionResponse) map[string]any {
	return map[string]any{
		"session_id":      s.SessionId,
		"phase":           s.Phase,
		"runtime_class":   s.RuntimeClass,
		"pod_ip":          s.PodIp,
		"tenant_id":       s.TenantId,
		"expires_at":      s.ExpiresAt,
		"env_keys":        s.EnvKeys,
		"secret_env_vars": s.SecretEnvVars,
		"background_runs": s.BackgroundRuns,
		"template":        s.Template,
	}
}

// resolveManifest builds a Manifest from --manifest, --git-repo flags, or returns nil.
func resolveManifest(ctx *cli.Context) (*Manifest, error) {
	if path := ctx.String("manifest"); path != "" {
		return parseManifest(path)
	}
	if repo := ctx.String("git-repo"); repo != "" {
		return &Manifest{Entries: []ManifestEntry{
			{GitRepo: &GitRepoEntry{
				Path: ctx.String("git-path"),
				Repo: repo,
				Ref:  ctx.String("git-ref"),
			}},
		}}, nil
	}
	return nil, nil
}

// ── DestroyCommand ──────────────────────────────────────────────────────────

func DestroyCommand() cli.Command {
	return cli.Command{
		Name:      "destroy",
		Usage:     "Destroy a sandbox session and free resources",
		ArgsUsage: "<session-id>",
		Action: func(ctx *cli.Context) error {
			sid := ctx.Args().First()
			if sid == "" {
				return printErrorExit("session-id required", 1)
			}
			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			resp, err := client.SandboxServiceClient.DestroySession(withRPCDeadline(),
				&pb.DestroySessionRequest{SessionId: sid})
			if err != nil {
				return printErrorExit("destroy: "+err.Error(), 1)
			}

			// clear state file if it matches this session
			for _, tenant := range []string{"default", os.Getenv("K8E_SANDBOX_TENANT")} {
				if tenant == "" {
					continue
				}
				if state, _ := loadState(tenant); state != nil && state.SessionID == sid {
					_ = clearState(tenant)
					break
				}
			}
			printJSON(map[string]any{"ok": resp.Ok})
			return nil
		},
	}
}

// ── WriteCommand ────────────────────────────────────────────────────────────

func WriteCommand() cli.Command {
	return cli.Command{
		Name:      "write",
		Usage:     "Write a file into the sandbox /workspace (content from stdin)",
		ArgsUsage: "<session-id> <path>",
		Flags: []cli.Flag{
			cli.StringFlag{Name: "mode", Value: "w", Usage: "Write mode: w (overwrite), a (append)"},
		},
		Action: func(ctx *cli.Context) error {
			sid := ctx.Args().Get(0)
			path := ctx.Args().Get(1)
			if sid == "" || path == "" {
				return printErrorExit("usage: k8e-sandbox-cli write <session-id> <path>", 1)
			}
			data, err := io.ReadAll(os.Stdin)
			if err != nil {
				return printErrorExit("read stdin: "+err.Error(), 1)
			}

			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			resp, err := client.SandboxServiceClient.WriteFile(withRPCDeadline(), &pb.WriteFileRequest{
				SessionId: sid, Path: path, Content: string(data), Mode: ctx.String("mode"),
			})
			if err != nil {
				return printErrorExit("write: "+err.Error(), 1)
			}
			printJSON(map[string]any{"ok": resp.Ok, "path": path})
			return nil
		},
	}
}

// ── ReadCommand ─────────────────────────────────────────────────────────────

func ReadCommand() cli.Command {
	return cli.Command{
		Name:      "read",
		Usage:     "Read a file from the sandbox /workspace",
		ArgsUsage: "<session-id> <path>",
		Flags: []cli.Flag{
			cli.BoolFlag{Name: "raw", Usage: "Output raw file content (no JSON wrapper)"},
		},
		Action: func(ctx *cli.Context) error {
			sid := ctx.Args().Get(0)
			path := ctx.Args().Get(1)
			if sid == "" || path == "" {
				return printErrorExit("usage: k8e-sandbox-cli read <session-id> <path>", 1)
			}

			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			resp, err := client.SandboxServiceClient.ReadFile(withRPCDeadline(), &pb.ReadFileRequest{
				SessionId: sid, Path: path,
			})
			if err != nil {
				return printErrorExit("read: "+err.Error(), 1)
			}
			if ctx.Bool("raw") {
				fmt.Print(resp.Content)
			} else {
				printJSON(map[string]any{"content": resp.Content, "path": path})
			}
			return nil
		},
	}
}

// ── Push / Pull: chunked streaming file transfer (constant memory) ─────────
//
// Sandbox-as-tool pattern: agents live OUTSIDE the sandbox and need to move
// local files in and out. The legacy write/read commands buffer the whole
// file (stdin ReadAll + one 64MiB-capped gRPC message + JSON re-marshals at
// every hop). push/pull transfer in bounded base64 chunks at explicit
// offsets, so peak memory is one chunk regardless of file size, files larger
// than the 64MiB gRPC cap work, and binary payloads survive the JSON hop.

// defaultChunkMB bounds per-RPC memory for push/pull. 4MiB keeps gRPC
// messages far under the 64MiB cap with base64's 4/3 overhead.
const defaultChunkMB = 4

func PushCommand() cli.Command {
	return cli.Command{
		Name:      "push",
		Usage:     "Stream a local file into the sandbox (chunked, constant memory)",
		ArgsUsage: "<session-id> <local-file> [remote-path]",
		Flags: []cli.Flag{
			cli.IntFlag{Name: "chunk-mb", Value: defaultChunkMB, Usage: "Chunk size in MiB (memory bound per RPC)"},
		},
		Action: func(ctx *cli.Context) error {
			sid := ctx.Args().Get(0)
			local := ctx.Args().Get(1)
			if sid == "" || local == "" {
				return printErrorExit("usage: k8e-sandbox-cli push <session-id> <local-file> [remote-path]", 1)
			}
			remote := ctx.Args().Get(2)
			if remote == "" {
				remote = filepath.Base(local)
			}

			f, err := os.Open(local)
			if err != nil {
				return printErrorExit("open "+local+": "+err.Error(), 1)
			}
			defer f.Close()

			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			chunk := ctx.Int("chunk-mb") << 20
			buf := make([]byte, chunk) // reused: one chunk of memory total
			var total int64
			for offset := int64(0); ; offset += int64(chunk) {
				n, readErr := io.ReadFull(f, buf)
				if n == 0 && readErr != nil {
					break // clean EOF
				}
				// First chunk truncates/creates the remote file; later chunks
				// pwrite at their offset (mode ignored when offset > 0).
				mode := ""
				if offset == 0 {
					mode = "w"
				}
				resp, werr := client.SandboxServiceClient.WriteFile(withRPCDeadline(), &pb.WriteFileRequest{
					SessionId: sid,
					Path:      remote,
					Content:   base64.StdEncoding.EncodeToString(buf[:n]),
					Mode:      mode,
					Offset:    offset,
					Encoding:  "base64",
				})
				if werr != nil {
					return printErrorExit(fmt.Sprintf("push chunk at offset %d: %s", offset, werr.Error()), 1)
				}
				if !resp.Ok {
					return printErrorExit(fmt.Sprintf("push chunk at offset %d rejected", offset), 1)
				}
				total += int64(n)
				if readErr != nil {
					break // short read = EOF
				}
			}
			if total == 0 {
				// Zero-byte local file: still create/truncate the remote.
				if _, err := client.SandboxServiceClient.WriteFile(withRPCDeadline(), &pb.WriteFileRequest{
					SessionId: sid, Path: remote, Mode: "w",
				}); err != nil {
					return printErrorExit("push: "+err.Error(), 1)
				}
			}
			printJSON(map[string]any{"ok": true, "path": remote, "bytes": total})
			return nil
		},
	}
}

func PullCommand() cli.Command {
	return cli.Command{
		Name:      "pull",
		Usage:     "Stream a file out of the sandbox to a local path (chunked, constant memory)",
		ArgsUsage: "<session-id> <remote-path> [local-file]",
		Flags: []cli.Flag{
			cli.IntFlag{Name: "chunk-mb", Value: defaultChunkMB, Usage: "Chunk size in MiB (memory bound per RPC)"},
		},
		Action: func(ctx *cli.Context) error {
			sid := ctx.Args().Get(0)
			remote := ctx.Args().Get(1)
			if sid == "" || remote == "" {
				return printErrorExit("usage: k8e-sandbox-cli pull <session-id> <remote-path> [local-file]", 1)
			}
			local := ctx.Args().Get(2)
			if local == "" {
				local = filepath.Base(remote)
			}

			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			out, err := os.Create(local)
			if err != nil {
				return printErrorExit("create "+local+": "+err.Error(), 1)
			}
			defer out.Close()

			chunk := ctx.Int("chunk-mb") << 20
			var total int64
			for offset := int64(0); ; offset += int64(chunk) {
				resp, rerr := client.SandboxServiceClient.ReadFile(withRPCDeadline(), &pb.ReadFileRequest{
					SessionId: sid,
					Path:      remote,
					Offset:    offset,
					Length:    int64(chunk),
					Encoding:  "base64",
				})
				if rerr != nil {
					return printErrorExit(fmt.Sprintf("pull chunk at offset %d: %s", offset, rerr.Error()), 1)
				}
				if resp.Encoding != "base64" {
					return printErrorExit("pull: gateway/sandboxd does not support binary chunked reads (upgrade the server)", 1)
				}
				data, derr := base64.StdEncoding.DecodeString(resp.Content)
				if derr != nil {
					return printErrorExit("pull: decode chunk: "+derr.Error(), 1)
				}
				if _, err := out.Write(data); err != nil {
					return printErrorExit("write "+local+": "+err.Error(), 1)
				}
				total += int64(len(data))
				if len(data) < chunk {
					break // short window = EOF
				}
			}
			printJSON(map[string]any{"ok": true, "path": remote, "local": local, "bytes": total})
			return nil
		},
	}
}

// ── ListCommand ─────────────────────────────────────────────────────────────

func ListCommand() cli.Command {
	return cli.Command{
		Name:      "list",
		Usage:     "List files in the sandbox /workspace (real mtimes; --since for changed-files diff)",
		ArgsUsage: "<session-id>",
		Flags: []cli.Flag{
			cli.Int64Flag{Name: "since", Usage: "only files modified after this unix timestamp (0 = all)"},
		},
		Action: func(ctx *cli.Context) error {
			sid := ctx.Args().First()
			if sid == "" {
				return printErrorExit("session-id required", 1)
			}

			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			resp, err := client.SandboxServiceClient.ListFiles(withRPCDeadline(), &pb.ListFilesRequest{
				SessionId: sid,
				Since:     ctx.Int64("since"),
			})
			if err != nil {
				return printErrorExit("list: "+err.Error(), 1)
			}
			files := make([]map[string]any, len(resp.Files))
			for i, f := range resp.Files {
				files[i] = map[string]any{"path": f.Path, "modified": f.Modified}
			}
			printJSON(map[string]any{"files": files})
			return nil
		},
	}
}

// ── SubagentCommand ─────────────────────────────────────────────────────────

func SubagentCommand() cli.Command {
	return cli.Command{
		Name:      "subagent",
		Usage:     "Spawn a child sandbox under a parent session (max depth 1)",
		ArgsUsage: "<parent-session-id>",
		Action: func(ctx *cli.Context) error {
			parentSid := ctx.Args().First()
			if parentSid == "" {
				return printErrorExit("parent-session-id required", 1)
			}

			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			resp, err := client.SandboxServiceClient.RunSubAgent(withRPCDeadline(), &pb.RunSubAgentRequest{
				ParentSessionId: parentSid,
			})
			if err != nil {
				return printErrorExit("subagent: "+err.Error(), 1)
			}
			printJSON(map[string]any{"session_id": resp.SessionId})
			return nil
		},
	}
}

// ── ConfirmCommand ──────────────────────────────────────────────────────────

func ConfirmCommand() cli.Command {
	return cli.Command{
		Name:      "confirm",
		Usage:     "Register an irreversible action and wait for human approval",
		ArgsUsage: "<session-id> <action>",
		Flags: []cli.Flag{
			cli.IntFlag{Name: "timeout", Value: 30, Usage: "Approval timeout in seconds"},
			cli.BoolFlag{Name: "no-wait", Usage: "Register only, return approval_id immediately"},
		},
		Action: func(ctx *cli.Context) error {
			sid := ctx.Args().Get(0)
			action := ctx.Args().Get(1)
			if sid == "" || action == "" {
				return printErrorExit("usage: k8e-sandbox-cli confirm <session-id> <action>", 1)
			}

			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			// Phase 1: register
			resp, err := client.SandboxServiceClient.ConfirmAction(withRPCDeadline(), &pb.ConfirmActionRequest{
				SessionId: sid, Action: action,
			})
			if err != nil {
				return printErrorExit("confirm register: "+err.Error(), 2)
			}

			if ctx.Bool("no-wait") {
				printJSON(map[string]any{"approved": resp.Approved, "approval_id": resp.ApprovalId})
				return nil
			}

			// Print approval prompt to stderr immediately
			fmt.Fprintf(os.Stderr, "[k8e-sandbox] ⚠  Approval required: %s\n", action)
			fmt.Fprintf(os.Stderr, "[k8e-sandbox]    To approve: k8e-sandbox-cli approve %s\n", resp.ApprovalId)
			fmt.Fprintf(os.Stderr, "[k8e-sandbox]    Timeout: %ds\n", ctx.Int("timeout"))

			// Phase 2: poll for approval (blocks)
			cctx, cancel := context.WithTimeout(context.Background(), timeDuration(ctx.Int("timeout")))
			defer cancel()

			pollResp, err := client.SandboxServiceClient.ConfirmAction(cctx, &pb.ConfirmActionRequest{
				ApprovalId: resp.ApprovalId,
			})
			if err != nil {
				return printErrorExit("confirm timeout: "+err.Error(), 1)
			}
			printJSON(map[string]any{"approved": pollResp.Approved, "approval_id": resp.ApprovalId})
			return nil
		},
	}
}

// ── ApproveCommand ──────────────────────────────────────────────────────────

func ApproveCommand() cli.Command {
	return cli.Command{
		Name:      "approve",
		Usage:     "Approve or reject a pending sandbox action",
		ArgsUsage: "<approval-id>",
		Flags: []cli.Flag{
			cli.BoolFlag{Name: "reject", Usage: "Reject the pending action"},
			cli.StringFlag{Name: "reason", Usage: "Reason for rejection"},
		},
		Action: func(ctx *cli.Context) error {
			aid := ctx.Args().First()
			if aid == "" {
				return printErrorExit("approval-id required", 1)
			}
			approved := !ctx.Bool("reject")

			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			resp, err := client.SandboxServiceClient.ApproveAction(withRPCDeadline(), &pb.ApproveActionRequest{
				ApprovalId: aid, Approved: approved, Reason: ctx.String("reason"),
			})
			if err != nil {
				return printErrorExit("approve: "+err.Error(), 1)
			}
			printJSON(map[string]any{"ok": resp.Ok})
			return nil
		},
	}
}

// timeDuration converts seconds to time.Duration.
func timeDuration(seconds int) time.Duration {
	return time.Duration(seconds) * time.Second
}

// ── BenchmarkCommand ──────────────────────────────────────────────────────

func BenchmarkCommand() cli.Command {
	return cli.Command{
		Name:  "benchmark",
		Usage: "Measure warm pool performance: cold start, warm claim, reset latency",
		Flags: []cli.Flag{
			cli.IntFlag{Name: "pool-size", Value: 3, Usage: "Number of warm pods to pre-create"},
			cli.IntFlag{Name: "iterations", Value: 3, Usage: "Number of iterations per metric"},
		},
		Action: runBenchmark,
	}
}

func runBenchmark(ctx *cli.Context) error {
	poolSize := ctx.Int("pool-size")
	iters := ctx.Int("iterations")

	cli, exitErr := newClientFromCtx(ctx)
	if exitErr != nil {
		return exitErr
	}
	defer cli.Close()

	tenant := ctx.String("tenant")
	if tenant == "" {
		tenant = "bench-" + fmt.Sprint(time.Now().Unix())
	}

	// Phase 1: Cold start
	fmt.Fprintf(os.Stderr, "\n[bench] Phase 1/3: Cold start (%d iterations)\n", iters)
	results := benchColdStart(cli, tenant, iters)

	// Phase 2: Pre-create warm pool and run warm claim benchmarks
	cleanup, err := benchPreCreateWarmPool(cli, tenant, poolSize)
	if err != nil {
		return err
	}
	defer cleanup()

	fmt.Fprintf(os.Stderr, "[bench] Phase 2/3: Warm claim (%d iterations)\n", iters)
	mergeResults(results, benchWarmClaim(cli, tenant, iters))

	// Phase 3: Full lifecycle
	fmt.Fprintf(os.Stderr, "[bench] Phase 3/3: Full lifecycle (%d iterations)\n", iters)
	mergeResults(results, benchLifecycle(cli, tenant, iters))

	printBenchmarkResults(results)
	return nil
}

// ── CatalogCommand ─────────────────────────────────────────────────────────

// CatalogCommand emits a machine-readable inventory of the CLI's command
// surface (KIP-16 M9: single-catalog multi-adapter projection — the proto/CLI
// surface is the seed for SDK stubs). Callers pass the full command list.
func CatalogCommand(commands []cli.Command) cli.Command {
	return cli.Command{
		Name:  "catalog",
		Usage: "Emit the CLI command/flag inventory as JSON (KIP-16 M9 catalog)",
		Action: func(ctx *cli.Context) error {
			entries := make([]map[string]any, 0, len(commands))
			for _, c := range commands {
				flags := make([]map[string]any, 0, len(c.Flags))
				for _, f := range c.Flags {
					flags = append(flags, map[string]any{
						"name":  flagName(f),
						"usage": f.String(),
					})
				}
				entries = append(entries, map[string]any{
					"name":  c.Name,
					"usage": c.Usage,
					"flags": flags,
				})
			}
			printJSON(map[string]any{"catalog_version": 1, "commands": entries})
			return nil
		},
	}
}

// flagName extracts a flag's canonical long name from GetName(), preferring
// the multi-char name over a single-char shorthand.
func flagName(f cli.Flag) string {
	for _, part := range strings.Split(f.GetName(), ",") {
		p := strings.TrimSpace(part)
		p = strings.TrimLeft(p, "-")
		if len(p) > 1 {
			return p
		}
	}
	return strings.TrimLeft(strings.TrimSpace(strings.Split(f.GetName(), ",")[0]), "-")
}

// benchPreCreateWarmPool creates poolSize sessions and returns a cleanup function.
func benchPreCreateWarmPool(c *client.Client, tenant string, poolSize int) (func(), error) {
	sids := make([]string, 0, poolSize)
	for i := 0; i < poolSize; i++ {
		resp, err := c.SandboxServiceClient.CreateSession(withRPCDeadline(), &pb.CreateSessionRequest{
			TenantId: tenant, RuntimeClass: "gvisor",
		})
		if err != nil {
			for _, sid := range sids {
				c.SandboxServiceClient.DestroySession(withRPCDeadline(), &pb.DestroySessionRequest{SessionId: sid})
			}
			return nil, printErrorExit("warm pool create: "+err.Error(), 2)
		}
		sids = append(sids, resp.SessionId)
	}
	return func() {
		for _, sid := range sids {
			c.SandboxServiceClient.DestroySession(withRPCDeadline(), &pb.DestroySessionRequest{SessionId: sid})
		}
	}, nil
}

// mergeResults copies all entries from src into dst.
func mergeResults(dst, src map[string][]time.Duration) {
	for k, v := range src {
		dst[k] = v
	}
}

func benchColdStart(c *client.Client, tenant string, n int) map[string][]time.Duration {
	result := map[string][]time.Duration{"cold_total": {}, "cold_create": {}, "cold_exec": {}}
	for i := 0; i < n; i++ {
		t0 := time.Now()
		resp, err := c.SandboxServiceClient.CreateSession(withRPCDeadline(), &pb.CreateSessionRequest{
			TenantId: tenant, RuntimeClass: "gvisor",
		})
		tCreate := time.Since(t0)
		if err != nil {
			fmt.Fprintf(os.Stderr, "  cold start %d: create failed: %v\n", i+1, err)
			continue
		}
		result["cold_create"] = append(result["cold_create"], tCreate)

		_, execErr := c.SandboxServiceClient.Exec(context.Background(), &pb.ExecRequest{
			SessionId: resp.SessionId, Command: "true", Timeout: 30,
		})
		tExec := time.Since(t0)
		result["cold_exec"] = append(result["cold_exec"], tExec)
		result["cold_total"] = append(result["cold_total"], tExec)
		fmt.Fprintf(os.Stderr, "  cold %d/%d: create=%v total=%v\n", i+1, n, tCreate.Round(time.Millisecond), tExec.Round(time.Millisecond))

		c.SandboxServiceClient.DestroySession(withRPCDeadline(), &pb.DestroySessionRequest{SessionId: resp.SessionId})
		if execErr != nil {
			fmt.Fprintf(os.Stderr, "  cold start %d: exec failed: %v\n", i+1, execErr)
		}
		time.Sleep(200 * time.Millisecond) // let PVC cleanup
	}
	return result
}

func benchWarmClaim(c *client.Client, tenant string, n int) map[string][]time.Duration {
	result := map[string][]time.Duration{"warm_total": {}, "warm_create": {}, "warm_exec": {}}
	for i := 0; i < n; i++ {
		t0 := time.Now()
		resp, err := c.SandboxServiceClient.CreateSession(withRPCDeadline(), &pb.CreateSessionRequest{
			TenantId: tenant, RuntimeClass: "gvisor",
		})
		tCreate := time.Since(t0)
		if err != nil {
			fmt.Fprintf(os.Stderr, "  warm claim %d: create failed: %v\n", i+1, err)
			continue
		}
		result["warm_create"] = append(result["warm_create"], tCreate)

		_, execErr := c.SandboxServiceClient.Exec(context.Background(), &pb.ExecRequest{
			SessionId: resp.SessionId, Command: "true", Timeout: 30,
		})
		tExec := time.Since(t0)
		result["warm_exec"] = append(result["warm_exec"], tExec)
		result["warm_total"] = append(result["warm_total"], tExec)
		fmt.Fprintf(os.Stderr, "  warm %d/%d: claim=%v total=%v\n", i+1, n, tCreate.Round(time.Millisecond), tExec.Round(time.Millisecond))

		c.SandboxServiceClient.DestroySession(withRPCDeadline(), &pb.DestroySessionRequest{SessionId: resp.SessionId})
		if execErr != nil {
			fmt.Fprintf(os.Stderr, "  warm claim %d: exec failed: %v\n", i+1, execErr)
		}
		// after destroy, reconciler will create a new warm pod — give it time
		time.Sleep(5 * time.Second)
	}
	return result
}

func benchLifecycle(c *client.Client, tenant string, n int) map[string][]time.Duration {
	result := map[string][]time.Duration{"lifecycle_create": {}, "lifecycle_exec": {}, "lifecycle_destroy": {}}
	for i := 0; i < n; i++ {
		t0 := time.Now()
		resp, err := c.SandboxServiceClient.CreateSession(withRPCDeadline(), &pb.CreateSessionRequest{
			TenantId: tenant, RuntimeClass: "gvisor",
		})
		tCreate := time.Since(t0)
		if err != nil {
			fmt.Fprintf(os.Stderr, "  lifecycle %d: create failed: %v\n", i+1, err)
			continue
		}
		result["lifecycle_create"] = append(result["lifecycle_create"], tCreate)

		_, execErr := c.SandboxServiceClient.Exec(context.Background(), &pb.ExecRequest{
			SessionId: resp.SessionId, Command: "sleep 0.5", Timeout: 30,
		})
		tExec := time.Since(t0)
		result["lifecycle_exec"] = append(result["lifecycle_exec"], tExec)

		_, destroyErr := c.SandboxServiceClient.DestroySession(withRPCDeadline(), &pb.DestroySessionRequest{SessionId: resp.SessionId})
		tDestroy := time.Since(t0)
		result["lifecycle_destroy"] = append(result["lifecycle_destroy"], tDestroy)
		fmt.Fprintf(os.Stderr, "  lifecycle %d/%d: create=%v exec=%v destroy=%v\n", i+1, n,
			tCreate.Round(time.Millisecond), tExec.Round(time.Millisecond), tDestroy.Round(time.Millisecond))

		if execErr != nil {
			fmt.Fprintf(os.Stderr, "  lifecycle %d: exec failed: %v\n", i+1, execErr)
		}
		if destroyErr != nil {
			fmt.Fprintf(os.Stderr, "  lifecycle %d: destroy failed: %v\n", i+1, destroyErr)
		}
	}
	return result
}

func avg(ds []time.Duration) time.Duration {
	if len(ds) == 0 {
		return 0
	}
	var sum time.Duration
	for _, d := range ds {
		sum += d
	}
	return sum / time.Duration(len(ds))
}

func printBenchmarkResults(results map[string][]time.Duration) {
	fmt.Fprintln(os.Stderr, "")
	fmt.Fprintln(os.Stderr, "═══ Benchmark Results ═══")

	sections := []struct {
		title string
		keys  []string
	}{
		{"Cold Start (no warm pool)", []string{"cold_create", "cold_exec", "cold_total"}},
		{"Warm Claim (from pool)", []string{"warm_create", "warm_exec", "warm_total"}},
		{"Full Lifecycle", []string{"lifecycle_create", "lifecycle_exec", "lifecycle_destroy"}},
	}

	for _, sec := range sections {
		fmt.Fprintf(os.Stderr, "\n  %s\n", sec.title)
		fmt.Fprintln(os.Stderr, "  ─────────────────────────────────────────────")
		for _, key := range sec.keys {
			ds := results[key]
			if len(ds) == 0 {
				fmt.Fprintf(os.Stderr, "  %-25s  (no data)\n", key)
				continue
			}
			fmt.Fprintf(os.Stderr, "  %-25s  avg=%8v  samples=%d\n", key, avg(ds).Round(time.Microsecond), len(ds))
		}
	}
	fmt.Fprintln(os.Stderr, "")
}

// ── PollCommand ─────────────────────────────────────────────────────────────

func PollCommand() cli.Command {
	return cli.Command{
		Name:      "poll",
		Usage:     "Check status of a background sandbox execution",
		ArgsUsage: "<run-id>",
		Action: func(ctx *cli.Context) error {
			runID := ctx.Args().First()
			if runID == "" {
				return printErrorExit("usage: k8e-sandbox-cli poll <run-id>", 1)
			}
			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			resp, err := client.SandboxServiceClient.PollRun(context.Background(), &pb.PollRunRequest{RunId: runID})
			if err != nil {
				return printErrorExit("poll: "+err.Error(), 1)
			}
			printJSON(map[string]any{
				"run_id":      resp.RunId,
				"status":      resp.Status,
				"stdout":      resp.Stdout,
				"stderr":      resp.Stderr,
				"exit_code":   resp.ExitCode,
				"duration_ms": resp.DurationMs,
				"truncated":   resp.Truncated,
			})
			return nil
		},
	}
}

// ── LogCommand ─────────────────────────────────────────────────────────────

func LogCommand() cli.Command {
	return cli.Command{
		Name:      "log",
		Usage:     "Replay a session's exec transcript (windowed, offset-resumable)",
		ArgsUsage: "<session-id>",
		Flags: []cli.Flag{
			cli.Int64Flag{Name: "offset", Usage: "byte offset to start from (0 = start)"},
			cli.Int64Flag{Name: "limit", Usage: "max bytes per window (0 = server default)"},
			cli.BoolFlag{Name: "follow", Usage: "poll for new output until EOF is stable"},
		},
		Action: func(ctx *cli.Context) error {
			sid := ctx.Args().First()
			if sid == "" {
				return printErrorExit("usage: k8e-sandbox-cli log <session-id>", 1)
			}
			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			offset := ctx.Int64("offset")
			follow := ctx.Bool("follow")
			lastNext := int64(-1)
			for {
				resp, err := client.SandboxServiceClient.GetTranscript(withRPCDeadline(), &pb.GetTranscriptRequest{
					SessionId: sid,
					Offset:    offset,
					Limit:     ctx.Int64("limit"),
				})
				if err != nil {
					return printErrorExit("log: "+err.Error(), 1)
				}
				if resp.Output != "" {
					fmt.Print(resp.Output)
				}
				offset = resp.NextOffset
				if resp.Eof {
					if !follow {
						break
					}
					if lastNext == resp.NextOffset {
						// No new output; brief pause then poll again.
						time.Sleep(500 * time.Millisecond)
					} else {
						lastNext = resp.NextOffset
					}
				}
			}
			return nil
		},
	}
}

// ── EventsCommand ──────────────────────────────────────────────────────────

func EventsCommand() cli.Command {
	return cli.Command{
		Name:      "events",
		Usage:     "Read the daemon NDJSON event stream (exec/bg events, KIP-16 M5)",
		ArgsUsage: "<session-id>",
		Flags: []cli.Flag{
			cli.Int64Flag{Name: "limit", Value: 500, Usage: "max events to return"},
		},
		Action: func(ctx *cli.Context) error {
			sid := ctx.Args().First()
			if sid == "" {
				return printErrorExit("usage: k8e-sandbox-cli events <session-id>", 1)
			}
			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			resp, err := client.SandboxServiceClient.GetEvents(withRPCDeadline(), &pb.GetEventsRequest{
				SessionId: sid,
				Limit:     ctx.Int64("limit"),
			})
			if err != nil {
				return printErrorExit("events: "+err.Error(), 1)
			}
			printJSON(map[string]any{
				"events":    resp.Events,
				"returned":  resp.Returned,
				"truncated": resp.Truncated,
			})
			return nil
		},
	}
}

// ── PsCommand ──────────────────────────────────────────────────────────────

func PsCommand() cli.Command {
	return cli.Command{
		Name:      "ps",
		Usage:     "List processes running in the sandbox pod (KIP-16 M5 process topology)",
		ArgsUsage: "<session-id>",
		Action: func(ctx *cli.Context) error {
			sid := ctx.Args().First()
			if sid == "" {
				return printErrorExit("usage: k8e-sandbox-cli ps <session-id>", 1)
			}
			client, exitErr := newClientFromCtx(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()

			resp, err := client.SandboxServiceClient.GetProcesses(withRPCDeadline(), &pb.GetProcessesRequest{
				SessionId: sid,
			})
			if err != nil {
				return printErrorExit("ps: "+err.Error(), 1)
			}
			procs := make([]map[string]any, len(resp.Processes))
			for i, p := range resp.Processes {
				procs[i] = map[string]any{"pid": p.Pid, "comm": p.Comm, "state": p.State}
			}
			printJSON(map[string]any{"processes": procs})
			return nil
		},
	}
}

const (
	// sessionIDFlagUsage is shared by every KIP-24 command (S1192).
	sessionIDFlagUsage = "Explicit session ID (default: active session)"
	// sessionErrPrefix is the shared error prefix for session resolution.
	sessionErrPrefix = "session: "
)

// resolvePortArg reads the service port from --port or the positional arg,
// validating the [1, 65535] range (shared by expose/unexpose).
func resolvePortArg(ctx *cli.Context) (int32, *ExitError) {
	port := ctx.Int("port")
	if port == 0 && ctx.NArg() > 0 {
		parsed, err := strconv.Atoi(ctx.Args().First())
		if err != nil {
			return 0, printErrorExit("port must be an integer", 2)
		}
		port = parsed
	}
	if port <= 0 || port > 65535 {
		return 0, printErrorExit("port required (positional or --port), in [1, 65535]", 2)
	}
	return int32(port), nil
}

// dialSession opens the gateway client and resolves the active session id
// (shared boilerplate of the KIP-24 commands). The caller owns client.Close.
func dialSession(ctx *cli.Context) (*client.Client, string, *ExitError) {
	cl, exitErr := newClientFromCtx(ctx)
	if exitErr != nil {
		return nil, "", exitErr
	}
	sid, _, err := ensureSession(cl, ctx)
	if err != nil {
		cl.Close()
		return nil, "", printErrorExit(sessionErrPrefix+err.Error(), 2)
	}
	return cl, sid, nil
}

// ── ExposeCommand ──────────────────────────────────────────────────────────
// KIP-24: register a sandbox-internal service port with the k8e API Gateway
// (reverse-proxied via the gateway's HTTP expose proxy; no inbound pod exposure).

func ExposeCommand() cli.Command {
	return cli.Command{
		Name:  "expose",
		Usage: "Expose a sandbox-internal service through the k8e API Gateway (returns a gateway URL; KIP-24)",
		Flags: []cli.Flag{
			cli.IntFlag{Name: "port", Usage: "In-pod service port (or positional arg)"},
			cli.StringFlag{Name: "host", Value: "127.0.0.1", Usage: "In-pod listen address"},
			cli.StringFlag{Name: "session-id", Usage: sessionIDFlagUsage},
		},
		Action: func(ctx *cli.Context) error {
			port, exitErr := resolvePortArg(ctx)
			if exitErr != nil {
				return exitErr
			}
			client, sid, exitErr := dialSession(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()
			resp, err := client.SandboxServiceClient.ExposeService(withRPCDeadline(), &pb.ExposeServiceRequest{
				SessionId: sid, Port: int32(port), Host: ctx.String("host"),
			})
			if err != nil {
				return printErrorExit("expose: "+err.Error(), 2)
			}
			printJSON(map[string]any{"url": resp.Url, "port": port, "session_id": sid})
			return nil
		},
	}
}

// ── UnexposeCommand ─────────────────────────────────────────────────────────

func UnexposeCommand() cli.Command {
	return cli.Command{
		Name:  "unexpose",
		Usage: "Tear down a public tunnel for a sandbox-internal service port",
		Flags: []cli.Flag{
			cli.IntFlag{Name: "port", Usage: "In-pod service port (or positional arg)"},
			cli.StringFlag{Name: "session-id", Usage: sessionIDFlagUsage},
		},
		Action: func(ctx *cli.Context) error {
			port, exitErr := resolvePortArg(ctx)
			if exitErr != nil {
				return exitErr
			}
			client, sid, exitErr := dialSession(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()
			resp, err := client.SandboxServiceClient.UnexposeService(withRPCDeadline(), &pb.UnexposeServiceRequest{
				SessionId: sid, Port: int32(port),
			})
			if err != nil {
				return printErrorExit("unexpose: "+err.Error(), 2)
			}
			printJSON(map[string]any{"ok": resp.Ok, "port": port, "session_id": sid})
			return nil
		},
	}
}

// ── ExposedCommand ──────────────────────────────────────────────────────────

func ExposedCommand() cli.Command {
	return cli.Command{
		Name:  "exposed",
		Usage: "List live public tunnels for the current session",
		Flags: []cli.Flag{
			cli.StringFlag{Name: "session-id", Usage: sessionIDFlagUsage},
		},
		Action: func(ctx *cli.Context) error {
			client, sid, exitErr := dialSession(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()
			resp, err := client.SandboxServiceClient.ListExposed(withRPCDeadline(), &pb.ListExposedRequest{
				SessionId: sid,
			})
			if err != nil {
				return printErrorExit("exposed: "+err.Error(), 2)
			}
			services := make([]any, 0, len(resp.Services))
			for _, s := range resp.Services {
				services = append(services, map[string]any{
					"port":       s.Port,
					"url":        s.Url,
					"host":       s.Host,
					"started_at": s.StartedAt,
				})
			}
			printJSON(map[string]any{"session_id": sid, "services": services})
			return nil
		},
	}
}

// ── AllowHostsCommand ───────────────────────────────────────────────────────
// KIP-24: freely configure the session's egress allowlist (live CNP re-apply).
// Full replacement via positional args / --hosts; --add / --remove helpers
// read the current list from GetSession first.

func AllowHostsCommand() cli.Command {
	return cli.Command{
		Name:  "allow-hosts",
		Usage: "Set the session egress allowlist (live). Positional/comma-separated --hosts replaces the list; --add / --remove adjust it",
		Flags: []cli.Flag{
			cli.StringFlag{Name: "hosts", Usage: "Comma-separated full replacement list"},
			cli.StringFlag{Name: "add", Usage: "Comma-separated hosts to add"},
			cli.StringFlag{Name: "remove", Usage: "Comma-separated hosts to remove"},
			cli.StringFlag{Name: "session-id", Usage: sessionIDFlagUsage},
			cli.BoolFlag{Name: "clear", Usage: "Clear the allowlist (fall back to matrix defaults)"},
		},
		Action: func(ctx *cli.Context) error {
			client, sid, exitErr := dialSession(ctx)
			if exitErr != nil {
				return exitErr
			}
			defer client.Close()
			hosts, err := resolveAllowedHosts(ctx, client, sid)
			if err != nil {
				return printErrorExit(err.Error(), 2)
			}
			resp, err := client.SandboxServiceClient.UpdateAllowedHosts(withRPCDeadline(), &pb.UpdateAllowedHostsRequest{
				SessionId: sid, Hosts: hosts,
			})
			if err != nil {
				return printErrorExit("allow-hosts: "+err.Error(), 2)
			}
			printJSON(map[string]any{"session_id": sid, "allowed_hosts": resp.Hosts})
			return nil
		},
	}
}

// splitHosts splits a comma-separated host list, trimming whitespace and
// dropping empty entries.
func splitHosts(raw string) []string {
	var out []string
	for _, h := range strings.Split(raw, ",") {
		h = strings.TrimSpace(h)
		if h != "" {
			out = append(out, h)
		}
	}
	return out
}

// resolveAllowedHosts computes the new egress allowlist from CLI args
// (KIP-24): --clear empties it; --hosts/positional replace it; --add/--remove
// adjust the current list read from the gateway.
func resolveAllowedHosts(ctx *cli.Context, client *client.Client, sid string) ([]string, error) {
	switch {
	case ctx.Bool("clear"):
		return nil, nil
	case ctx.String("hosts") != "":
		return splitHosts(ctx.String("hosts")), nil
	case ctx.NArg() > 0:
		return splitHosts(ctx.Args().First()), nil
	case ctx.String("add") != "" || ctx.String("remove") != "":
		return adjustAllowedHosts(ctx, client, sid)
	default:
		return nil, fmt.Errorf("provide hosts (positional or --hosts) or --add/--remove")
	}
}

// adjustAllowedHosts reads the current allowlist and applies --remove then
// --add (full replacement semantics on the live list).
func adjustAllowedHosts(ctx *cli.Context, client *client.Client, sid string) ([]string, error) {
	cur, err := client.SandboxServiceClient.GetSession(withRPCDeadline(), &pb.GetSessionRequest{SessionId: sid})
	if err != nil {
		return nil, fmt.Errorf("allow-hosts: read current: %w", err)
	}
	hosts := append([]string(nil), cur.AllowedHosts...)
	removed := map[string]bool{}
	for _, h := range splitHosts(ctx.String("remove")) {
		removed[h] = true
	}
	kept := hosts[:0]
	for _, h := range hosts {
		if !removed[h] {
			kept = append(kept, h)
		}
	}
	return append(kept, splitHosts(ctx.String("add"))...), nil
}
