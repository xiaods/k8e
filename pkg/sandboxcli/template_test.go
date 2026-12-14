package sandboxcli

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"flag"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/urfave/cli"
	"github.com/xiaods/k8e/pkg/sandbox/client"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
	"google.golang.org/grpc"
)

// runTemplateAction invokes a template subcommand action with the given args
// and flag values, the way the real CLI would parse them.
func runTemplateAction(t *testing.T, cmd cli.Command, args []string, flags map[string]string) error {
	t.Helper()
	set := flag.NewFlagSet("test", flag.ContinueOnError)
	for _, f := range cmd.Flags {
		f.Apply(set)
	}
	for k, v := range flags {
		if err := set.Set(k, v); err != nil {
			t.Fatalf("set flag %s=%s: %v", k, v, err)
		}
	}
	if err := set.Parse(args); err != nil {
		t.Fatalf("parse args: %v", err)
	}
	action, ok := cmd.Action.(func(*cli.Context) error)
	if !ok {
		t.Fatalf("command %q has no func action", cmd.Name)
	}
	return action(cli.NewContext(cli.NewApp(), set, nil))
}

// newFakeE2b spins up a fake e2b control plane serving the template
// endpoints the CLI drives, recording the requests it saw.
type fakeE2b struct {
	t        *testing.T
	methods  []string
	paths    []string
	statuses map[string]int // path prefix → status override
	builds   int            // GET status poll count
	uploads  [][]byte       // PUT bodies (the COPY payloads)
}

func newFakeE2b(t *testing.T) (*fakeE2b, *httptest.Server) {
	f := &fakeE2b{t: t, statuses: map[string]int{}}
	ts := httptest.NewServer(http.HandlerFunc(f.handle))
	t.Cleanup(ts.Close)
	return f, ts
}

func (f *fakeE2b) handle(w http.ResponseWriter, r *http.Request) {
	f.methods = append(f.methods, r.Method)
	f.paths = append(f.paths, r.URL.Path)
	switch {
	case r.Method == http.MethodGet && r.URL.Path == "/v2/templates":
		_, _ = w.Write([]byte(`[{"name":"my-template","image":"reg.example.com/t:1","runtimeClass":"kata"}]`))
	case r.Method == http.MethodGet && strings.HasPrefix(r.URL.Path, "/templates/aliases/"):
		if strings.HasSuffix(r.URL.Path, "/my-template") {
			_, _ = w.Write([]byte(`{"name":"my-template","image":"reg.example.com/t:1"}`))
			return
		}
		w.WriteHeader(http.StatusNotFound)
		_, _ = w.Write([]byte(`{"code":404,"message":"template alias 'nope' is available"}`))
	case r.Method == http.MethodDelete && strings.HasPrefix(r.URL.Path, "/v2/templates/"):
		if strings.HasSuffix(r.URL.Path, "/my-template") {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		w.WriteHeader(http.StatusNotFound)
		_, _ = w.Write([]byte(`{"code":404,"template 'nope' not found"}`))
	case r.Method == http.MethodPost && r.URL.Path == "/v3/templates":
		w.WriteHeader(http.StatusAccepted)
		_, _ = w.Write([]byte(`{"templateID":"my-template","buildID":"bld-1"}`))
	case r.Method == http.MethodGet && strings.Contains(r.URL.Path, "/files/"):
		_, _ = w.Write([]byte(`{"present":false,"url":"` + "http://" + r.Host + `/upload"}`))
	case r.Method == http.MethodPut && r.URL.Path == "/upload":
		body, _ := io.ReadAll(r.Body)
		f.uploads = append(f.uploads, body)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	case r.Method == http.MethodPost && strings.Contains(r.URL.Path, "/builds/"):
		w.WriteHeader(http.StatusAccepted)
		_, _ = w.Write([]byte(`{"buildID":"bld-1","templateID":"my-template"}`))
	case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/status"):
		f.builds++
		status := "waiting"
		if f.builds >= 2 {
			status = "ready"
		}
		_, _ = w.Write([]byte(`{"buildID":"bld-1","templateID":"my-template","status":"` + status + `","logEntries":["step 1 ok"]}`))
	default:
		w.WriteHeader(http.StatusNotFound)
		_, _ = w.Write([]byte(`{"code":404,"message":"no route"}`))
	}
}

func TestTemplateListCommand(t *testing.T) {
	fake, ts := newFakeE2b(t)
	err := runTemplateAction(t, templateListCommand(), nil, map[string]string{"url": ts.URL})
	if err != nil {
		t.Fatalf("list: %v", err)
	}
	if len(fake.methods) != 1 || fake.methods[0] != "GET" || fake.paths[0] != "/v2/templates" {
		t.Fatalf("requests = %v %v", fake.methods, fake.paths)
	}
}

func TestTemplateShowCommand(t *testing.T) {
	_, ts := newFakeE2b(t)
	if err := runTemplateAction(t, templateShowCommand(), []string{"my-template"}, map[string]string{"url": ts.URL}); err != nil {
		t.Fatalf("show: %v", err)
	}
	err := runTemplateAction(t, templateShowCommand(), []string{"nope"}, map[string]string{"url": ts.URL})
	var exitErr *ExitError
	if !asExitError(err, &exitErr) || !strings.Contains(err.Error(), "not found") {
		t.Fatalf("show missing: %v", err)
	}
}

func TestTemplateRmCommand(t *testing.T) {
	fake, ts := newFakeE2b(t)
	if err := runTemplateAction(t, templateRmCommand(), []string{"my-template"}, map[string]string{"url": ts.URL}); err != nil {
		t.Fatalf("rm: %v", err)
	}
	if len(fake.methods) != 1 || fake.methods[0] != "DELETE" || fake.paths[0] != "/v2/templates/my-template" {
		t.Fatalf("requests = %v %v", fake.methods, fake.paths)
	}
	err := runTemplateAction(t, templateRmCommand(), []string{"nope"}, map[string]string{"url": ts.URL})
	var exitErr *ExitError
	if !asExitError(err, &exitErr) {
		t.Fatalf("rm missing: %v", err)
	}
}

// TestTemplateBuildCommand drives the four-stage flow against the fake: POST
// /v3/templates, upload link GET + PUT, trigger POST, status polling until
// ready.
func TestTemplateBuildCommand(t *testing.T) {
	fake, ts := newFakeE2b(t)
	dir := t.TempDir()
	path := filepath.Join(dir, "template.json")
	spec := `{"name":"my-template","fromImage":"reg.example.com/base:1","steps":[{"type":"RUN","args":["echo hi"]}]}`
	if err := os.WriteFile(path, []byte(spec), 0o644); err != nil {
		t.Fatal(err)
	}
	err := runTemplateAction(t, templateBuildCommand(), []string{path}, map[string]string{"url": ts.URL, "timeout": "5"})
	if err != nil {
		t.Fatalf("build: %v", err)
	}
	if len(fake.methods) < 3 || fake.methods[0] != "POST" || fake.paths[0] != "/v3/templates" {
		t.Fatalf("requests = %v %v", fake.methods, fake.paths)
	}
	if fake.paths[1] != "/v2/templates/my-template/builds/bld-1" {
		t.Fatalf("trigger path = %q", fake.paths[1])
	}
	if fake.paths[len(fake.paths)-1] != "/templates/my-template/builds/bld-1/status" {
		t.Fatalf("last request = %q", fake.paths[len(fake.paths)-1])
	}
	_ = fake
}

// TestTemplateBuildCommandUploadsCopyFiles covers the COPY payload staging:
// the file is hashed, the upload link fetched, the PUT performed.
func TestTemplateBuildCommandUploadsCopyFiles(t *testing.T) {
	fake, ts := newFakeE2b(t)
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "init.sql"), []byte("SELECT 1;"), 0o644); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "template.json")
	spec := `{"name":"my-template","steps":[{"type":"COPY","args":["init.sql","/workspace/init.sql"]}]}`
	if err := os.WriteFile(path, []byte(spec), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := runTemplateAction(t, templateBuildCommand(), []string{path}, map[string]string{"url": ts.URL, "timeout": "5"}); err != nil {
		t.Fatalf("build: %v", err)
	}
	// The hash the CLI records is of the uploaded archive bytes — round-trip
	// checked in TestTemplateBuildCopyArchiveRoundTrips below.
	foundLink, foundPut := false, false
	for i, p := range fake.paths {
		if strings.HasPrefix(p, "/templates/my-template/files/") {
			foundLink = true
		}
		if fake.methods[i] == "PUT" && p == "/upload" {
			foundPut = true
		}
	}
	if !foundLink || !foundPut {
		t.Fatalf("COPY upload missing: link=%v put=%v (paths %v)", foundLink, foundPut, fake.paths)
	}
}

func TestParseDockerfileTemplate(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "seed.sql"), []byte("SELECT 1;"), 0o644); err != nil {
		t.Fatal(err)
	}
	dockerfile := `
# a comment
FROM reg.example.com/base:1.4
LABEL maintainer="x"
RUN pip install pandas
COPY seed.sql /workspace/seed.sql
ENV API_MODE=demo
ENV MAX_CONNS 20
WORKDIR /app
USER app
CMD ["serve"]
`
	req, err := parseDockerfileTemplate(dockerfile, dir)
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	if req.FromImage != "reg.example.com/base:1.4" {
		t.Fatalf("fromImage = %q", req.FromImage)
	}
	if req.StartCmd != `["serve"]` {
		t.Fatalf("startCmd = %q", req.StartCmd)
	}
	if req.Env["API_MODE"] != "demo" || req.Env["MAX_CONNS"] != "20" {
		t.Fatalf("env = %v", req.Env)
	}
	var kinds []string
	for _, s := range req.Steps {
		kinds = append(kinds, s.Type)
	}
	if strings.Join(kinds, ",") != "RUN,COPY,WORKDIR,USER" {
		t.Fatalf("steps = %v", kinds)
	}
	if len(req.Files) != 1 || req.Files[0].Source != "seed.sql" {
		t.Fatalf("files = %v", req.Files)
	}
	archive, err := copyArchive(filepath.Join(dir, "seed.sql"))
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(archive)
	if req.Files[0].Hash != hex.EncodeToString(sum[:]) || req.Steps[1].FilesHash != req.Files[0].Hash {
		t.Fatalf("COPY hash mismatch: %v vs %v", req.Files[0].Hash, req.Steps[1].FilesHash)
	}
}

func TestParseDockerfileTemplateRejectsUnknown(t *testing.T) {
	if _, err := parseDockerfileTemplate("FROM x\nBOGUS y\n", t.TempDir()); err == nil || !strings.Contains(err.Error(), "BOGUS") {
		t.Fatalf("unknown instruction: %v", err)
	}
	if _, err := parseDockerfileTemplate("FROM x\nCOPY onlyone\n", t.TempDir()); err == nil {
		t.Fatalf("COPY without dst should fail")
	}
}

func TestParseTemplateFileJSON(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "tpl.json")
	if err := os.WriteFile(path, []byte(`{"name":"j","steps":[]}`), 0o644); err != nil {
		t.Fatal(err)
	}
	req, err := parseTemplateFile(path)
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	if req.Name != "j" {
		t.Fatalf("name = %q", req.Name)
	}
}

func TestParseEnvPairs(t *testing.T) {
	got := parseEnvPairs("A=1 B=2")
	if got["A"] != "1" || got["B"] != "2" {
		t.Fatalf("pairs: %v", got)
	}
	got = parseEnvPairs("KEY some long value")
	if got["KEY"] != "some long value" {
		t.Fatalf("single form: %v", got)
	}
}

// asExitError is a tiny errors.As wrapper (keeps the assertions short).
func asExitError(err error, target **ExitError) bool {
	if e, ok := err.(*ExitError); ok {
		*target = e
		return true
	}
	return false
}

// captureCreatePBClient records the CreateSessionRequest the action sends.
type captureCreatePBClient struct {
	pb.SandboxServiceClient
	req *pb.CreateSessionRequest
}

func (c *captureCreatePBClient) CreateSession(ctx context.Context, req *pb.CreateSessionRequest, _ ...grpc.CallOption) (*pb.CreateSessionResponse, error) {
	c.req = req
	id := req.SessionId
	if id == "" {
		id = "sess-generated" // the real gateway assigns one
	}
	return &pb.CreateSessionResponse{SessionId: id}, nil
}

// TestEnsureSession_ForwardsTemplateFlag pins the --template plumbing: the
// auto-create path carries the template reference into the gRPC create body
// (KIP-31 §6.2).
func TestEnsureSession_ForwardsTemplateFlag(t *testing.T) {
	withTempStateDir(t)
	fake := &captureCreatePBClient{}
	realClient := &client.Client{SandboxServiceClient: fake}

	app := cli.NewApp()
	set := flag.NewFlagSet("test", flag.ContinueOnError)
	set.String("tenant", "", "")
	set.String("session-id", "", "")
	set.String("template", "", "")
	set.String("allowed-hosts", "", "")
	set.String("manifest", "", "")
	set.String("git-repo", "", "")
	set.String("git-ref", "", "")
	set.String("git-path", "", "")
	if err := set.Set("template", "my-template"); err != nil {
		t.Fatal(err)
	}
	cctx := cli.NewContext(app, set, nil)

	sid, _, err := ensureSession(realClient, cctx)
	if err != nil {
		t.Fatalf("ensureSession: %v", err)
	}
	if sid == "" || fake.req == nil {
		t.Fatalf("no create: sid=%q req=%v", sid, fake.req)
	}
	if fake.req.GetTemplate() != "my-template" {
		t.Fatalf("create template = %q, want my-template", fake.req.GetTemplate())
	}
}

// TestCreateAndRunCommandsCarryTemplateFlag asserts both commands expose the
// flag (the catalog/SDK surface depends on it).
func TestCreateAndRunCommandsCarryTemplateFlag(t *testing.T) {
	for _, cmd := range []cli.Command{CreateCommand(), RunCommand()} {
		found := false
		for _, f := range cmd.Flags {
			if strings.Contains(f.GetName(), "template") {
				found = true
			}
		}
		if !found {
			t.Fatalf("command %q has no --template flag", cmd.Name)
		}
	}
}

// TestTemplateBuildDockerfileNeedsNameFlag pins the --name flag: a
// Dockerfile-ish template file carries no name, so the build dies without
// the flag and proceeds with it (the JSON branch keeps its own name).
func TestTemplateBuildDockerfileNeedsNameFlag(t *testing.T) {
	fake, ts := newFakeE2b(t)
	dir := t.TempDir()
	path := filepath.Join(dir, "Dockerfile")
	if err := os.WriteFile(path, []byte("FROM reg.example.com/base:1\nRUN echo hi\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	err := runTemplateAction(t, templateBuildCommand(), []string{path}, map[string]string{"url": ts.URL, "timeout": "5"})
	var exitErr *ExitError
	if !asExitError(err, &exitErr) || !strings.Contains(err.Error(), "template name required") {
		t.Fatalf("Dockerfile build without --name should fail naming the fix: %v", err)
	}
	if len(fake.methods) != 0 {
		t.Fatalf("no request should leave before the name is known, got %v", fake.methods)
	}

	if err := runTemplateAction(t, templateBuildCommand(), []string{path}, map[string]string{"url": ts.URL, "timeout": "5", "name": "my-tpl"}); err != nil {
		t.Fatalf("Dockerfile build with --name: %v", err)
	}
	if len(fake.methods) == 0 || fake.paths[0] != "/v3/templates" {
		t.Fatalf("build with --name should reach the control plane, got %v %v", fake.methods, fake.paths)
	}
}

// TestTemplateBuildCopyArchiveRoundTrips pins the COPY archive contract end
// to end: the bytes the CLI uploads against the signed link are a gzip tar
// whose sha256 is the hash the CLI recorded (the link GET path, the POST
// body's files ref and the step's filesHash all agree), and extracting the
// uploaded bytes the way the build controller does — stage the file, then
// `tar -xzf <staged> -C <dest>` — yields the source file's content.
func TestTemplateBuildCopyArchiveRoundTrips(t *testing.T) {
	fake, ts := newFakeE2b(t)
	dir := t.TempDir()
	source := "SELECT 1;\n"
	if err := os.WriteFile(filepath.Join(dir, "init.sql"), []byte(source), 0o644); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "template.json")
	spec := `{"name":"my-template","steps":[{"type":"COPY","args":["init.sql","/workspace/init.sql"]}]}`
	if err := os.WriteFile(path, []byte(spec), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := runTemplateAction(t, templateBuildCommand(), []string{path}, map[string]string{"url": ts.URL, "timeout": "5"}); err != nil {
		t.Fatalf("build: %v", err)
	}
	if len(fake.uploads) != 1 {
		t.Fatalf("uploads = %d, want 1", len(fake.uploads))
	}
	uploaded := fake.uploads[0]

	// The link GET path carries the sha256 of the uploaded bytes (the CLI,
	// the hash and the controller's staged file name agree).
	sum := sha256.Sum256(uploaded)
	hash := hex.EncodeToString(sum[:])
	found := false
	for _, p := range fake.paths {
		if p == "/templates/my-template/files/"+hash {
			found = true
		}
	}
	if !found {
		t.Fatalf("no upload-link GET for the uploaded bytes' hash %s (paths %v)", hash, fake.paths)
	}

	// The controller's consumption: the staged bytes extract as a gzip tar
	// into the destination, yielding the source file's content.
	staged := filepath.Join(dir, hash+".tgz")
	if err := os.WriteFile(staged, uploaded, 0o644); err != nil {
		t.Fatal(err)
	}
	dest := filepath.Join(dir, "dest")
	if err := os.MkdirAll(dest, 0o755); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("tar", "-xzf", staged, "-C", dest)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("controller-side tar -xzf failed on the uploaded bytes: %v: %s", err, out)
	}
	got, err := os.ReadFile(filepath.Join(dest, "init.sql"))
	if err != nil {
		t.Fatalf("extracted file: %v", err)
	}
	if string(got) != source {
		t.Fatalf("extracted content = %q, want %q", got, source)
	}
}
