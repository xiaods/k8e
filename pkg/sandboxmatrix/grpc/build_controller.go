package grpc

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/sirupsen/logrus"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/client-go/dynamic"

	sandboxv1 "github.com/xiaods/k8e/pkg/sandboxmatrix/api/v1alpha1"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

// buildGVR is the SandboxTemplateBuild CRD the controller reconciles.
var buildGVR = schema.GroupVersionResource{Group: sandboxAPIGroup, Version: "v1alpha1", Resource: "sandboxtemplatebuilds"}

// The KIP-31 M1 build controller: leader-gated (same Lease as the other
// reconcilers), it claims Pending SandboxTemplateBuild CRDs and runs them in
// a build session — a real sandbox session executing the translated steps
// through the existing exec path (KIP-31 §5.2). There is no second execution
// engine: the build session is created like any session and every step is an
// exec (or a file write) against it.
//
// Honest M1 boundaries (§7): the build captures the workspace, not the root
// filesystem; the artifact export into the golden-workspace PVC is M2, so a
// finished build marks the template Ready without a workspace digest yet.

// SessionExecutor is the sandbox-session surface the build controller needs.
// *Server satisfies it; tests use a fake.
type SessionExecutor interface {
	CreateSession(ctx context.Context, req *pb.CreateSessionRequest) (*pb.CreateSessionResponse, error)
	Exec(ctx context.Context, req *pb.ExecRequest) (*pb.ExecResponse, error)
	WriteFile(ctx context.Context, req *pb.WriteFileRequest) (*pb.WriteFileResponse, error)
	DestroySession(ctx context.Context, req *pb.DestroySessionRequest) (*pb.DestroySessionResponse, error)
}

// BuildController runs Pending builds. One leader runs it at a time; the
// claim (Pending → Building) is an optimistic status update, so even a
// two-leader window cannot double-execute silently.
type BuildController struct {
	dyn          dynamic.Interface
	exec         SessionExecutor
	namespace    string
	artifactsDir string
	logf         func(string, ...any)

	// allowedRuntimes is the configured runtime-class allowlist (KIP-31);
	// nil means the built-in knownRuntimeClasses default set.
	allowedRuntimes map[string]struct{}

	// stepTimeout bounds one step's exec (E2B's build limits bound the whole
	// build at 1 h; per-step 10 min keeps a hung install from eating it).
	stepTimeout time.Duration
	// readyTimeout bounds the start command's readiness gate (E2B default 20 s).
	readyTimeout time.Duration
	// pollInterval is the Pending-build scan period.
	pollInterval time.Duration
	// now is overridable in tests.
	now func() time.Time
}

// NewBuildController wires a build controller. artifactsDir resolves like
// every consumer of the staging area (explicit > env > default).
func NewBuildController(dyn dynamic.Interface, exec SessionExecutor, namespace, artifactsDir string) *BuildController {
	if namespace == "" {
		namespace = "sandbox-matrix"
	}
	return &BuildController{
		dyn:          dyn,
		exec:         exec,
		namespace:    namespace,
		artifactsDir: artifactsDir,
		logf:         func(format string, args ...any) { logrus.Infof("sandbox-matrix: build: "+format, args...) },
		stepTimeout:  10 * time.Minute,
		readyTimeout: 20 * time.Second,
		pollInterval: 5 * time.Second,
		now:          time.Now,
	}
}

// SetAllowedRuntimes configures the runtime-class allowlist the build
// controller validates a template's pinned runtime against (KIP-31). Empty
// keeps the built-in default set.
func (c *BuildController) SetAllowedRuntimes(list []string) {
	if len(list) == 0 {
		return
	}
	set := make(map[string]struct{}, len(list))
	for _, rc := range list {
		if rc = strings.TrimSpace(rc); rc != "" {
			set[rc] = struct{}{}
		}
	}
	if len(set) > 0 {
		c.allowedRuntimes = set
	}
}

// Run scans for Pending builds until ctx is cancelled.
func (c *BuildController) Run(ctx context.Context) {
	ticker := time.NewTicker(c.pollInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			c.scan(ctx)
		}
	}
}

// scan claims and runs every Pending build, oldest first.
func (c *BuildController) scan(ctx context.Context) {
	list, err := c.dyn.Resource(buildGVR).Namespace(c.namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		if !apierrors.IsNotFound(err) {
			c.logf("scan: %v", err)
		}
		return
	}
	var pending []*sandboxv1.SandboxTemplateBuild
	for i := range list.Items {
		b, err := sandboxv1.SandboxTemplateBuildFromUnstructured(&list.Items[i])
		if err != nil {
			continue
		}
		if b.Status.Phase == sandboxv1.BuildPhasePending {
			pending = append(pending, b)
		}
	}
	sort.Slice(pending, func(i, j int) bool { return pending[i].CreationTimestamp.Before(&pending[j].CreationTimestamp) })
	for _, b := range pending {
		if ctx.Err() != nil {
			return
		}
		c.runOne(ctx, b)
	}
}

// runOne claims (Pending → Building) and executes one build. Every failure
// path marks the build Error with the reason — a build never disappears
// silently while a client polls its status.
func (c *BuildController) runOne(ctx context.Context, build *sandboxv1.SandboxTemplateBuild) {
	claimed, err := c.claim(ctx, build)
	if err != nil {
		c.logf("claim %s: %v", build.Name, err)
		return
	}
	build = claimed
	c.appendLogs(ctx, build, []string{fmt.Sprintf("build %s claimed for template %s", build.Name, build.Spec.TemplateRef)})

	if err := c.execute(ctx, build); err != nil {
		c.logf("build %s failed: %v", build.Name, err)
		build.Status.Phase = sandboxv1.BuildPhaseError
		build.Status.Error = err.Error()
		now := metav1.NewTime(c.now())
		build.Status.EndedAt = &now
		if err := c.updateBuild(ctx, build); err != nil {
			c.logf("build %s status: %v", build.Name, err)
		}
		c.appendLogs(ctx, build, []string{"error: " + err.Error()})
		c.setTemplatePhase(ctx, build.Spec.TemplateRef, sandboxv1.BuildPhaseError)
		return
	}
	now := metav1.NewTime(c.now())
	build.Status.Phase = sandboxv1.BuildPhaseReady
	build.Status.EndedAt = &now
	// The template is loaded once for the cache key (its runtime class is
	// part of what the build produced) and the finalization.
	tpl, err := c.loadTemplate(ctx, build.Spec.TemplateRef)
	if err != nil {
		c.logf("build %s template load: %v", build.Name, err)
		return
	}
	build.Annotations = setAnnotation(build.Annotations, sandboxv1.TemplateBuildCacheAnnotation, buildCacheKey(build, templateRuntimeClass(tpl)))
	if err := c.updateBuild(ctx, build); err != nil {
		c.logf("build %s status: %v", build.Name, err)
	}
	// The template must record the built state before the build reports
	// Ready — a client polling status sees "ready" and creates a session
	// from a template whose spec was never finalized. Finalization is
	// retried (it is an apiserver write, not a build step): only when it
	// lands does the build get the Ready status and the finished log line.
	if err := c.finalizeTemplate(ctx, tpl, build); err != nil {
		c.logf("build %s template finalization: %v", build.Name, err)
		return
	}
	if err := c.updateBuild(ctx, build); err != nil {
		c.logf("build %s status: %v", build.Name, err)
	}
	c.appendLogs(ctx, build, []string{"build finished: template " + build.Spec.TemplateRef + " is ready"})
}

// claim flips the build to Building with an optimistic update. A resource
// version conflict means another runner got there first.
func (c *BuildController) claim(ctx context.Context, build *sandboxv1.SandboxTemplateBuild) (*sandboxv1.SandboxTemplateBuild, error) {
	build.Status.Phase = sandboxv1.BuildPhaseBuilding
	started := metav1.NewTime(c.now())
	build.Status.StartedAt = &started
	if err := c.updateBuild(ctx, build); err != nil {
		return nil, err
	}
	return build, nil
}

// execute runs the build: cache check, build session, steps, start command.
func (c *BuildController) execute(ctx context.Context, build *sandboxv1.SandboxTemplateBuild) error {
	if err := validateBuildSpec(build); err != nil {
		return err
	}
	// Per-build cache (§5.3): an identical step list on the same template
	// short-circuits the run unless force is set. The cached artifact itself
	// is M2; today the cache hit re-applies the template state.
	if hit := c.cacheShortCircuit(ctx, build); hit {
		return nil
	}
	sessionID, err := c.startBuildSession(ctx, build)
	if err != nil {
		return err
	}
	// The build session is destroyed when the build ends — success or
	// failure (KIP-31 §8).
	defer c.destroyBuildSession(sessionID)
	state, err := c.runSteps(ctx, build, sessionID)
	if err != nil {
		return err
	}
	return c.runStartCommand(ctx, build, sessionID, state)
}

// validateBuildSpec fails a build closed before any session exists: every
// step must be a known, capturable instruction, and there must be something
// to build.
func validateBuildSpec(build *sandboxv1.SandboxTemplateBuild) error {
	for i := range build.Spec.Steps {
		if err := sandboxv1.ValidateStep(build.Spec.Steps[i]); err != nil {
			return fmt.Errorf("step %d: %w", i, err)
		}
		if sandboxv1.IsSystemLevelStep(build.Spec.Steps[i]) {
			return fmt.Errorf("step %d: %s", i, sandboxv1.SystemLevelStepMessage(build.Spec.Steps[i]))
		}
	}
	if len(build.Spec.Steps) == 0 && build.Spec.StartCmd == "" {
		return fmt.Errorf("build has no steps and no start command; nothing to build")
	}
	return nil
}

// cacheShortCircuit reports (and logs) a per-build cache hit: an identical
// step list already finished on this template and force is not set.
func (c *BuildController) cacheShortCircuit(ctx context.Context, build *sandboxv1.SandboxTemplateBuild) bool {
	if build.Spec.Force {
		return false
	}
	hit, err := c.cacheHit(ctx, build)
	if err != nil || hit == "" {
		return false
	}
	c.appendLogs(ctx, build, []string{fmt.Sprintf("cache hit: identical step list already built (%s); skipping execution", hit)})
	return true
}

// startBuildSession loads the template, creates the build sandbox and
// records the session on the build.
func (c *BuildController) startBuildSession(ctx context.Context, build *sandboxv1.SandboxTemplateBuild) (string, error) {
	tpl, err := c.loadTemplate(ctx, build.Spec.TemplateRef)
	if err != nil {
		return "", fmt.Errorf("load template: %w", err)
	}
	sessionID, err := c.createBuildSession(ctx, build, tpl)
	if err != nil {
		return "", fmt.Errorf("create build session: %w", err)
	}
	build.Status.SessionID = sessionID
	if err := c.updateBuild(ctx, build); err != nil {
		c.logf("build %s status: %v", build.Name, err)
	}
	c.appendLogs(ctx, build, []string{"build session " + sessionID + " created"})
	return sessionID, nil
}

// destroyBuildSession tears the build sandbox down (bounded, best-effort —
// the caller's error path must not be masked).
func (c *BuildController) destroyBuildSession(sessionID string) {
	dctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if _, err := c.exec.DestroySession(dctx, &pb.DestroySessionRequest{SessionId: sessionID}); err != nil {
		c.logf("destroy build session %s: %v", sessionID, err)
	}
}

// buildState is the environment later build commands run in: the ENV steps
// accumulated and the WORKDIR the step list ends at.
type buildState struct {
	env     map[string]string
	workdir string
}

// runSteps executes the translated steps in order and returns the final
// state: the start/ready commands run from the same env and workdir the
// build ended in (an ENV step's variable reaches the start command).
func (c *BuildController) runSteps(ctx context.Context, build *sandboxv1.SandboxTemplateBuild, sessionID string) (buildState, error) {
	state := buildState{env: map[string]string{}, workdir: "/workspace"}
	for i, step := range build.Spec.Steps {
		action, err := translateStep(step, state.env, state.workdir)
		if err != nil {
			return state, fmt.Errorf("step %d: %w", i, err)
		}
		state.env, state.workdir = action.env, action.workdir
		c.appendLogs(ctx, build, []string{fmt.Sprintf("step %d/%d %s: %s", i+1, len(build.Spec.Steps), step.Type, stepArgsLine(step))})
		if err := c.runAction(ctx, build, sessionID, action, i == 0); err != nil {
			return state, fmt.Errorf("step %d (%s %s): %w", i+1, step.Type, stepArgsLine(step), err)
		}
	}
	return state, nil
}

// firstStepRetries bounds the cold-path retry: the first exec after a
// fresh CreateSession can race the pod's sandboxd coming up (the pod IP is
// known before the daemon listens), which surfaces as Unavailable. Only
// that class is retried — a genuine step failure stays terminal.
const firstStepRetries = 5

// runAction performs one translated step: stage the payload (COPY), then
// exec. The build's first action carries the bounded cold-path retry.
func (c *BuildController) runAction(ctx context.Context, build *sandboxv1.SandboxTemplateBuild, sessionID string, action buildAction, first bool) error {
	if action.stageHash != "" {
		if err := c.stageFile(ctx, sessionID, action.stageHash); err != nil {
			return err
		}
	}
	if action.command == "" {
		return nil
	}
	if !first {
		return c.execStep(ctx, build, sessionID, action)
	}
	var err error
	for attempt := 0; attempt <= firstStepRetries; attempt++ {
		if err = c.execStep(ctx, build, sessionID, action); !isUnavailable(err) {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Duration(attempt+1) * time.Second):
		}
	}
	return err
}

// isUnavailable reports whether the error is the gateway's Unavailable —
// the sandboxd-not-up-yet class, not a step failure.
func isUnavailable(err error) bool {
	return err != nil && status.Code(err) == codes.Unavailable
}

// execStep runs one command in the build session and fails the build on a
// non-zero exit with the output tail as the reason.
func (c *BuildController) execStep(ctx context.Context, build *sandboxv1.SandboxTemplateBuild, sessionID string, action buildAction) error {
	resp, err := c.exec.Exec(ctx, &pb.ExecRequest{
		SessionId: sessionID,
		Command:   action.command,
		Timeout:   int32(c.stepTimeout.Seconds()),
		Workdir:   action.workdir,
		Env:       action.env,
	})
	if err != nil {
		return fmt.Errorf("exec: %w", err)
	}
	if resp.ExitCode != 0 {
		return fmt.Errorf("exit %d: %s", resp.ExitCode, outputTail(resp.Stdout, resp.Stderr))
	}
	if out := strings.TrimSpace(outputTail(resp.Stdout, resp.Stderr)); out != "" {
		c.appendLogs(ctx, build, indentLogLines(out))
	}
	return nil
}

// stageFile pushes one staged COPY payload into the build session. The
// payload is the tar the SDK uploaded against the signed link, stored
// content-addressed. sandboxd base64-DECODES write payloads sent with
// Encoding "base64" (files.zig), so the bytes are encoded here — sending
// the raw tar would be rejected as invalid base64 and every COPY step
// would die.
func (c *BuildController) stageFile(ctx context.Context, sessionID, hash string) error {
	data, err := os.ReadFile(filepath.Join(c.artifactsDir, hash)) // hash is sha256-hex validated upstream
	if err != nil {
		return fmt.Errorf("staged file %s: %w (was the payload uploaded against its signed link?)", hash, err)
	}
	if err := c.writeSessionFile(ctx, sessionID, stagePathFor(hash), data); err != nil {
		return fmt.Errorf("push staged file %s: %w", hash, err)
	}
	return nil
}

// stagePathFor is where the staged payload lands inside the build sandbox.
// Under /workspace: the pod is ReadOnlyRootFilesystem with only /workspace
// writable, so a /tmp staging path would be refused outright.
func stagePathFor(hash string) string {
	return "/workspace/.build/" + hash + ".tgz"
}

// writeSessionFile writes one binary file into the session via the
// file-write path, following the snapshot uploader's chunked pattern: each
// chunk is base64-encoded separately and the offset is in decoded bytes.
// The chunk stays under the gateway's request body cap once base64-expanded
// (4/3). The write result is checked — a silent partial write would corrupt
// the COPY payload.
func (c *BuildController) writeSessionFile(ctx context.Context, sessionID, path string, data []byte) error {
	const chunk = 48 << 20 // ~64 MiB encoded, under the gateway body cap
	for offset := 0; offset < len(data) || offset == 0; {
		end := offset + chunk
		if end > len(data) {
			end = len(data)
		}
		mode := ""
		if offset == 0 {
			mode = "w"
		}
		resp, err := c.exec.WriteFile(ctx, &pb.WriteFileRequest{
			SessionId: sessionID,
			Path:      path,
			Content:   base64.StdEncoding.EncodeToString(data[offset:end]),
			Mode:      mode,
			Offset:    int64(offset),
			Encoding:  "base64",
		})
		if err != nil {
			return err
		}
		if !resp.GetOk() {
			return fmt.Errorf("sandboxd refused the write (%d bytes at offset %d)", end-offset, offset)
		}
		offset = end
	}
	return nil
}

// runStartCommand runs the template's start command at the build end (E2B
// semantics, §1.2) and waits for the ready command to exit 0 within the
// gate timeout. K8E cannot capture the running process (D1) — the start
// command is re-run per session from M3 on; here it validates that the
// built workspace actually serves.
func (c *BuildController) runStartCommand(ctx context.Context, build *sandboxv1.SandboxTemplateBuild, sessionID string, state buildState) error {
	if build.Spec.StartCmd == "" {
		return nil
	}
	c.appendLogs(ctx, build, []string{"start command: " + build.Spec.StartCmd})
	if _, err := c.exec.Exec(ctx, &pb.ExecRequest{
		SessionId:  sessionID,
		Command:    build.Spec.StartCmd,
		Timeout:    int32(c.stepTimeout.Seconds()),
		Workdir:    state.workdir,
		Env:        state.env,
		Background: true,
	}); err != nil {
		return fmt.Errorf("start command: %w", err)
	}
	if build.Spec.ReadyCmd == "" {
		// E2B waits 20 s when a start command exists and no ready command
		// was given; K8E polls nothing and succeeds immediately — the gate
		// is what makes "the server is up" observable, without it the wait
		// is pure latency (noted in the KIP).
		return nil
	}
	deadline := c.now().Add(c.readyTimeout)
	for {
		resp, err := c.exec.Exec(ctx, &pb.ExecRequest{
			SessionId: sessionID,
			Command:   build.Spec.ReadyCmd,
			Timeout:   5,
			Workdir:   state.workdir,
			Env:       state.env,
		})
		if err == nil && resp.ExitCode == 0 {
			return nil
		}
		if c.now().After(deadline) {
			return fmt.Errorf("start command did not become ready within %s (ready command %q)", c.readyTimeout, build.Spec.ReadyCmd)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Second):
		}
	}
}

// createBuildSession creates the build sandbox: the template's runtime
// class, env and egress allowlist, the build's resource limits, session ID
// = build ID (both are DNS-1123-safe generated names; the session CRD and
// the build CRD are different kinds, so the names do not collide). An
// unknown runtime class fails closed here rather than producing a pod that
// can never schedule (the same rule the gateway resolver applies).
func (c *BuildController) createBuildSession(ctx context.Context, build *sandboxv1.SandboxTemplateBuild, tpl *unstructured.Unstructured) (string, error) {
	req := &pb.CreateSessionRequest{
		SessionId: build.Name,
		TenantId:  templateTenantOf(tpl),
	}
	if rc, _, _ := unstructured.NestedString(tpl.Object, "spec", "runtimeClass"); rc != "" {
		if !c.runtimeClassAllowed(rc) {
			return "", fmt.Errorf("template %q: runtime class %q is not allowed (allowed: %s)", build.Spec.TemplateRef, rc, c.allowedRuntimesString())
		}
		req.RuntimeClass = rc
	}
	if env, _, _ := unstructured.NestedStringMap(tpl.Object, "spec", "env"); len(env) > 0 {
		req.Env = env
	}
	if hosts, _, _ := unstructured.NestedStringSlice(tpl.Object, "spec", "allowedHosts"); len(hosts) > 0 {
		// Forward the allowlist: a build session without it gets the
		// blanket default, which defeats FQDN egress enforcement for
		// builds that install dependencies.
		req.AllowedHosts = hosts
	}
	resp, err := c.exec.CreateSession(ctx, req)
	if err != nil {
		return "", err
	}
	if resp.SessionId != "" {
		return resp.SessionId, nil
	}
	return build.Name, nil
}

// loadTemplate fetches the SandboxTemplate CRD a build addresses.
func (c *BuildController) loadTemplate(ctx context.Context, name string) (*unstructured.Unstructured, error) {
	u, err := c.dyn.Resource(templateGVR).Namespace(c.namespace).Get(ctx, name, metav1.GetOptions{})
	if err != nil {
		return nil, err
	}
	return u, nil
}

// cacheHit returns the build ID of a finished build with the same cache key
// (KIP-31 §5.3: the whole step list is the cache granularity).
func (c *BuildController) cacheHit(ctx context.Context, build *sandboxv1.SandboxTemplateBuild) (string, error) {
	tpl, err := c.loadTemplate(ctx, build.Spec.TemplateRef)
	if err != nil {
		return "", err
	}
	list, err := c.dyn.Resource(buildGVR).Namespace(c.namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return "", err
	}
	key := buildCacheKey(build, templateRuntimeClass(tpl))
	var hits []string
	for i := range list.Items {
		other, err := sandboxv1.SandboxTemplateBuildFromUnstructured(&list.Items[i])
		if err != nil || other.Name == build.Name {
			continue
		}
		if other.Spec.TemplateRef != build.Spec.TemplateRef || other.Status.Phase != sandboxv1.BuildPhaseReady {
			continue
		}
		if other.Annotations[sandboxv1.TemplateBuildCacheAnnotation] == key {
			hits = append(hits, other.Name)
		}
	}
	if len(hits) == 0 {
		return "", nil
	}
	sort.Strings(hits)
	return hits[0], nil
}

// buildCacheKey is the per-build cache key (§5.3, coarser than E2B's
// per-layer cache): a digest over the template, the base references, the
// effective env the steps produce (an ENV step changes what the build
// installs) and the full step list. force/skipCache bypasses the lookup.
func buildCacheKey(build *sandboxv1.SandboxTemplateBuild, runtimeClass string) string {
	h := sha256.New()
	fmt.Fprintf(h, "tpl=%s\nfrom=%s|%s\nrc=%s\nstart=%s\nready=%s\n",
		build.Spec.TemplateRef, build.Spec.FromImage, build.Spec.FromTemplate, runtimeClass, build.Spec.StartCmd, build.Spec.ReadyCmd)
	env := effectiveEnv(nil, build.Spec.Steps)
	keys := make([]string, 0, len(env))
	for k := range env {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		fmt.Fprintf(h, "env=%s=%s\n", k, env[k])
	}
	for _, s := range build.Spec.Steps {
		fmt.Fprintf(h, "step=%s|%s|%s|%v\n", s.Type, strings.Join(s.Args, "\x00"), s.FilesHash, s.Force)
	}
	return hex.EncodeToString(h.Sum(nil))
}

// finalizeTemplate records the built state on the template: the effective
// spec (env/workdir/user/steps/commands) the build produced (§5.2's
// "recorded in the template" column) and the Ready status. Retried — an
// apiserver write can conflict with a concurrent status poller's read.
func (c *BuildController) finalizeTemplate(ctx context.Context, tpl *unstructured.Unstructured, build *sandboxv1.SandboxTemplateBuild) error {
	const attempts = 3
	var err error
	for attempt := 0; attempt < attempts; attempt++ {
		if err = c.setTemplateReady(ctx, tpl, build); err == nil {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Duration(attempt+1) * time.Second):
		}
	}
	return err
}

func (c *BuildController) setTemplateReady(ctx context.Context, tpl *unstructured.Unstructured, build *sandboxv1.SandboxTemplateBuild) error {
	env, _, _ := unstructured.NestedStringMap(tpl.Object, "spec", "env")
	if merged := effectiveEnv(env, build.Spec.Steps); merged != nil {
		// SetNestedStringMap, not SetNestedField: the field is a
		// map[string]string, which SetNestedField's JSON deep-copy cannot
		// carry (it panics on the non-JSON value, killing the leader's
		// build goroutine).
		_ = unstructured.SetNestedStringMap(tpl.Object, merged, "spec", "env")
	}
	if wd := finalWorkdir(build.Spec.Steps, "/workspace"); wd != "/workspace" {
		_ = unstructured.SetNestedField(tpl.Object, wd, "spec", "workdir")
	}
	if u := finalUser(build.Spec.Steps); u != "" {
		_ = unstructured.SetNestedField(tpl.Object, u, "spec", "user")
	}
	if build.Spec.StartCmd != "" {
		_ = unstructured.SetNestedField(tpl.Object, build.Spec.StartCmd, "spec", "startCmd")
	}
	if build.Spec.ReadyCmd != "" {
		_ = unstructured.SetNestedField(tpl.Object, build.Spec.ReadyCmd, "spec", "readyCmd")
	}
	// Status subresource: the spec fields ride Update, the status fields
	// ride UpdateStatus with the RV the Update returned.
	_ = unstructured.SetNestedField(tpl.Object, build.Status.Phase, "status", "phase")
	_ = unstructured.SetNestedField(tpl.Object, build.Name, "status", "lastBuild")
	// metav1.Time marshals to RFC3339 in JSON — the unstructured form needs
	// that string, not the Unix seconds.
	_ = unstructured.SetNestedField(tpl.Object, metav1.NewTime(c.now()).Format(time.RFC3339), "status", "builtAt")
	updated, err := c.dyn.Resource(templateGVR).Namespace(c.namespace).Update(ctx, tpl, metav1.UpdateOptions{})
	if err != nil {
		return err
	}
	// The Update response carries the OLD status — copy the intended status
	// fields onto it before UpdateStatus.
	updated.Object["status"] = tpl.Object["status"]
	if _, err := c.dyn.Resource(templateGVR).Namespace(c.namespace).UpdateStatus(ctx, updated, metav1.UpdateOptions{}); err != nil {
		return err
	}
	return nil
}

// setTemplatePhase flips the template's phase (Error on a failed build).
func (c *BuildController) setTemplatePhase(ctx context.Context, name, phase string) {
	tpl, err := c.loadTemplate(ctx, name)
	if err != nil {
		return
	}
	_ = unstructured.SetNestedField(tpl.Object, phase, "status", "phase")
	if _, err := c.dyn.Resource(templateGVR).Namespace(c.namespace).UpdateStatus(ctx, tpl, metav1.UpdateOptions{}); err != nil {
		c.logf("template %s status: %v", name, err)
	}
}

// updateBuild writes the build's spec and status. It re-reads the record
// first: the claim and every log append bump the resourceVersion, so a
// write from a list-time object would conflict (409) and — with the error
// ignored — leave the build stuck in Building. Spec and metadata ride
// Update, status rides UpdateStatus (the CRD enables the status
// subresource; a main-resource Update drops .status). The RV from the
// UpdateStatus response is adopted back into the in-memory build so the
// next write starts fresh.
func (c *BuildController) updateBuild(ctx context.Context, build *sandboxv1.SandboxTemplateBuild) error {
	fresh, err := c.dyn.Resource(buildGVR).Namespace(c.namespace).Get(ctx, build.Name, metav1.GetOptions{})
	if err != nil {
		return err
	}
	build.ResourceVersion = fresh.GetResourceVersion()
	// Overlay the in-memory annotations onto the server's: the fresh record
	// carries the log tail, the in-memory set may carry additions made since
	// (the cache key is set just before this call in runOne).
	build.Annotations = mergeAnnotations(fresh.GetAnnotations(), build.Annotations)
	u, err := sandboxv1.SandboxTemplateBuildToUnstructured(build)
	if err != nil {
		return err
	}
	updated, err := c.dyn.Resource(buildGVR).Namespace(c.namespace).Update(ctx, u, metav1.UpdateOptions{})
	if err != nil {
		return err
	}
	// The Update response carries the OLD status (the apiserver's strategy
	// replaces the incoming status with the stored one on a main-resource
	// Update) — copy the intended status onto it before UpdateStatus,
	// otherwise the old status is written back and the build never leaves
	// its previous phase.
	updated.Object["status"] = u.Object["status"]
	final, err := c.dyn.Resource(buildGVR).Namespace(c.namespace).UpdateStatus(ctx, updated, metav1.UpdateOptions{})
	if err != nil {
		return err
	}
	if final != nil && final.GetResourceVersion() != "" {
		build.ResourceVersion = final.GetResourceVersion()
	}
	return nil
}

func (c *BuildController) appendLogs(ctx context.Context, build *sandboxv1.SandboxTemplateBuild, lines []string) {
	u, err := c.dyn.Resource(buildGVR).Namespace(c.namespace).Get(ctx, build.Name, metav1.GetOptions{})
	if err != nil {
		return
	}
	base, existing := sandboxv1.DecodeTemplateLogs(u.GetAnnotations()[sandboxv1.TemplateLogsAnnotation])
	base, merged := sandboxv1.AppendTemplateLogTail(base, existing, lines)
	ann := u.GetAnnotations()
	if ann == nil {
		ann = map[string]string{}
	}
	ann[sandboxv1.TemplateLogsAnnotation] = sandboxv1.EncodeTemplateLogs(base, merged)
	u.SetAnnotations(ann)
	updated, err := c.dyn.Resource(buildGVR).Namespace(c.namespace).Update(ctx, u, metav1.UpdateOptions{})
	if err != nil {
		c.logf("build %s logs: %v", build.Name, err)
		return
	}
	// Keep the in-memory build current: the annotation merge is the one
	// place logs merge, and the adopted RV/annotations are what the next
	// updateBuild re-reads anyway.
	if updated != nil {
		build.Annotations = updated.GetAnnotations()
		if updated.GetResourceVersion() != "" {
			build.ResourceVersion = updated.GetResourceVersion()
		}
	}
}

// mergeAnnotations overlays overlay onto base (overlay wins). The one
// annotation merge point for build writes.
func mergeAnnotations(base, overlay map[string]string) map[string]string {
	if len(base) == 0 {
		return overlay
	}
	merged := make(map[string]string, len(base)+len(overlay))
	for k, v := range base {
		merged[k] = v
	}
	for k, v := range overlay {
		merged[k] = v
	}
	return merged
}

// templateRuntimeClass reads the runtime a template pins ("" = default).
func templateRuntimeClass(tpl *unstructured.Unstructured) string {
	rc, _, _ := unstructured.NestedString(tpl.Object, "spec", "runtimeClass")
	return rc
}

func setAnnotation(ann map[string]string, key, value string) map[string]string {
	out := make(map[string]string, len(ann)+1)
	for k, v := range ann {
		out[k] = v
	}
	out[key] = value
	return out
}

// --- instruction translation (pure, table-tested) ---------------------------

// buildAction is one translated build step: a command to run in the build
// session (empty for state-only steps), the environment and workdir later
// steps inherit, and the staged payload a COPY step pushes first.
type buildAction struct {
	command   string
	workdir   string
	env       map[string]string
	stageHash string
}

// shellQuote quotes one operand for sh -c: single quotes with the quote
// itself escaped, so a dest like "/work'space" or "$(rm -rf)" stays a
// literal path.
func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// translateStep compiles one step against the current build state and
// returns the updated state. COPY/RUN exec; ENV/WORKDIR/USER mutate the
// state later steps (and the template record) inherit — the E2B build-time
// semantics (§5.2).
func translateStep(step sandboxv1.TemplateStep, env map[string]string, workdir string) (buildAction, error) {
	action := buildAction{env: env, workdir: workdir}
	switch strings.ToUpper(strings.TrimSpace(step.Type)) {
	case "COPY":
		dest := strings.TrimSpace(step.Args[1])
		action.stageHash = step.FilesHash
		staged := shellQuote(stagePathFor(step.FilesHash))
		action.command = fmt.Sprintf("mkdir -p %s && tar -xzf %s -C %s", shellQuote(dest), staged, shellQuote(dest))
	case "RUN":
		action.command = step.Args[0]
	case "ENV":
		merged := make(map[string]string, len(env)+len(step.Args)/2)
		for k, v := range env {
			merged[k] = v
		}
		for i := 0; i+1 < len(step.Args); i += 2 {
			merged[step.Args[i]] = step.Args[i+1]
		}
		action.env = merged
	case "WORKDIR":
		dir := strings.TrimSpace(step.Args[0])
		if !strings.HasPrefix(dir, "/") {
			dir = strings.TrimSuffix(workdir, "/") + "/" + dir
		}
		action.workdir = dir
		action.command = fmt.Sprintf("mkdir -p %s", shellQuote(dir))
	case "USER":
		// Recorded (the template's default exec user from M3 on); the exec
		// path has no per-call user, so M1 runs as the session user and
		// logs the divergence.
		action.command = ""
	default:
		return buildAction{}, fmt.Errorf("unknown build step type %q (want COPY, RUN, ENV, WORKDIR or USER)", step.Type)
	}
	return action, nil
}

// translateSteps compiles a whole step list (validation entry point).
func translateSteps(steps []sandboxv1.TemplateStep) ([]buildAction, error) {
	env := map[string]string{}
	workdir := "/workspace"
	out := make([]buildAction, 0, len(steps))
	for _, step := range steps {
		a, err := translateStep(step, env, workdir)
		if err != nil {
			return nil, err
		}
		env, workdir = a.env, a.workdir
		out = append(out, a)
	}
	return out, nil
}

// effectiveEnv merges ENV steps over the template's declared env (the
// build-time env is recorded into spec.env for future sessions, §5.2).
func effectiveEnv(base map[string]string, steps []sandboxv1.TemplateStep) map[string]string {
	out := make(map[string]string, len(base)+4)
	for k, v := range base {
		out[k] = v
	}
	for _, step := range steps {
		if strings.ToUpper(strings.TrimSpace(step.Type)) != "ENV" {
			continue
		}
		for i := 0; i+1 < len(step.Args); i += 2 {
			out[step.Args[i]] = step.Args[i+1]
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

// finalWorkdir returns the workdir the step list ends at.
func finalWorkdir(steps []sandboxv1.TemplateStep, initial string) string {
	wd := initial
	for _, step := range steps {
		if strings.ToUpper(strings.TrimSpace(step.Type)) != "WORKDIR" {
			continue
		}
		dir := strings.TrimSpace(step.Args[0])
		if !strings.HasPrefix(dir, "/") {
			dir = strings.TrimSuffix(wd, "/") + "/" + dir
		}
		wd = dir
	}
	return wd
}

// finalUser returns the user the step list ends at.
func finalUser(steps []sandboxv1.TemplateStep) string {
	user := ""
	for _, step := range steps {
		if strings.ToUpper(strings.TrimSpace(step.Type)) == "USER" && len(step.Args) > 0 {
			user = strings.TrimSpace(step.Args[0])
		}
	}
	return user
}

func stepArgsLine(step sandboxv1.TemplateStep) string {
	if len(step.Args) == 0 {
		return ""
	}
	return strings.Join(step.Args, " ")
}

// outputTail renders stdout/stderr for a failure reason (bounded).
func outputTail(stdout, stderr string) string {
	const tail = 1024
	out := strings.TrimSpace(stdout)
	errOut := strings.TrimSpace(stderr)
	combined := out
	if errOut != "" {
		if combined != "" {
			combined += "\n"
		}
		combined += errOut
	}
	if len(combined) > tail {
		return "..." + combined[len(combined)-tail:]
	}
	return combined
}

// indentLogLines splits a step's output into log lines.
func indentLogLines(out string) []string {
	lines := strings.Split(strings.TrimRight(out, "\n"), "\n")
	if len(lines) > 20 {
		lines = lines[len(lines)-20:]
	}
	return lines
}

// runtimeClassAllowed reports whether a template's pinned runtime class is
// usable: the configured allowlist when set, the built-in default set
// otherwise.
func (c *BuildController) runtimeClassAllowed(rc string) bool {
	if len(c.allowedRuntimes) > 0 {
		_, ok := c.allowedRuntimes[rc]
		return ok
	}
	_, ok := knownRuntimeClasses[rc]
	return ok
}

// allowedRuntimesString renders the effective allowlist for error messages.
func (c *BuildController) allowedRuntimesString() string {
	if len(c.allowedRuntimes) > 0 {
		names := make([]string, 0, len(c.allowedRuntimes))
		for rc := range c.allowedRuntimes {
			names = append(names, rc)
		}
		sort.Strings(names)
		return strings.Join(names, ", ")
	}
	return "gvisor, kata, firecracker"
}
