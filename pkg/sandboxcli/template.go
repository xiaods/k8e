package sandboxcli

// k8e-sandbox-cli template — the KIP-31 template surface. list/show/rm
// hit the template registry endpoints (GET /v2/templates,
// GET /templates/aliases/{alias}, DELETE /v2/templates/{alias}); build
// drives the E2B build flow end to end: read a JSON or Dockerfile-ish
// template file, POST /v3/templates, upload COPY payloads, trigger the
// build and poll its status.
//
// The commands speak HTTP to the e2b control plane (default
// http://127.0.0.1:3676, the e2b server's default listen address) with the
// same API key the gRPC commands use.

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/urfave/cli"
)

// defaultE2bURL is the e2b control plane's default listen address.
const defaultE2bURL = "http://127.0.0.1:3676"

// templateBuildPollInterval is how often `template build` re-checks the
// build status while it waits.
const templateBuildPollInterval = 2 * time.Second

// e2bControlClient is the minimal HTTP client for the e2b control-plane
// surface the template commands drive.
type e2bControlClient struct {
	baseURL  string
	apiKey   string
	insecure bool
	http     *http.Client
}

// templateAPIKey resolves the control-plane credential: the global
// --apikey flag, then the environment, then the profile file (ResolveConn).
func templateAPIKey(ctx *cli.Context) string {
	for _, v := range []string{ctx.String("apikey"), ctx.GlobalString("apikey")} {
		if key := strings.TrimSpace(v); key != "" {
			return key
		}
	}
	resolved, err := ResolveConn("", "", "", "")
	if err != nil {
		return strings.TrimSpace(os.Getenv("K8E_SANDBOX_APIKEY"))
	}
	return resolved.APIKey
}

// newE2bControlClient builds the client from the --url flag (env
// K8E_SANDBOX_E2B_URL) and the resolved API key. A plaintext (http://) URL
// is rejected unless the host is loopback or insecure mode is explicit —
// the Bearer API key must not cross a network in the clear. The same rule
// guards redirects and the server-provided upload URLs.
func newE2bControlClient(ctx *cli.Context) (*e2bControlClient, error) {
	rawURL := strings.TrimSpace(ctx.String("url"))
	if rawURL == "" {
		rawURL = defaultE2bURL
	}
	insecure := ctx.Bool("insecure") || strings.TrimSpace(os.Getenv(insecureEnv)) != ""
	u, err := url.Parse(strings.TrimRight(rawURL, "/"))
	if err != nil {
		return nil, fmt.Errorf("invalid --url %q: %w", rawURL, err)
	}
	if err := checkE2bURLSecurity(u, insecure); err != nil {
		return nil, err
	}
	return &e2bControlClient{
		baseURL:  strings.TrimRight(rawURL, "/"),
		apiKey:   templateAPIKey(ctx),
		insecure: insecure,
		http: &http.Client{
			Timeout: 60 * time.Second,
			CheckRedirect: func(req *http.Request, via []*http.Request) error {
				return checkE2bURLSecurity(req.URL, insecure)
			},
		},
	}, nil
}

// insecureEnv opts into plaintext http:// against non-loopback hosts.
const insecureEnv = "K8E_SANDBOX_E2B_INSECURE"

// checkE2bURLSecurity rejects plaintext http URLs that are neither loopback
// nor explicitly allowed: the control plane carries the Bearer API key.
func checkE2bURLSecurity(u *url.URL, insecure bool) error {
	if u.Scheme != "http" || insecure {
		return nil
	}
	host := u.Hostname()
	if host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" {
		return nil
	}
	return fmt.Errorf("refusing plaintext http://%s: the API key would cross the network in the clear; use https or set --insecure / %s", u.Host, insecureEnv)
}

// do performs one control-plane request, decoding a 2xx body into out (when
// non-nil) and surfacing the {code, message} error dialect as an error.
func (c *e2bControlClient) do(method, path string, body any, out any) (int, error) {
	return c.doCtx(context.Background(), method, path, body, out)
}

// doCtx is do with a caller-supplied context: the overall build deadline
// rides each request's context, so one slow status call cannot block for the
// client's full 60s timeout after the build wait has already expired.
func (c *e2bControlClient) doCtx(ctx context.Context, method, path string, body any, out any) (int, error) {
	var reader io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return 0, err
		}
		reader = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.baseURL+path, reader)
	if err != nil {
		return 0, err
	}
	if c.apiKey != "" {
		req.Header.Set("Authorization", "Bearer "+c.apiKey)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return resp.StatusCode, err
	}
	if resp.StatusCode >= 400 {
		var e struct {
			Code    any    `json:"code"`
			Message string `json:"message"`
		}
		_ = json.Unmarshal(data, &e)
		if e.Message == "" {
			e.Message = strings.TrimSpace(string(data))
		}
		return resp.StatusCode, fmt.Errorf("%s", e.Message)
	}
	if out != nil && len(data) > 0 {
		if err := json.Unmarshal(data, out); err != nil {
			return resp.StatusCode, fmt.Errorf("decode response: %w", err)
		}
	}
	return resp.StatusCode, nil
}

// --- wire shapes (clients mirror the server's unexported ones) -------------

// templateStep mirrors the recorded build-layer shape (KIP-31 §1.4).
type templateStep struct {
	Type      string   `json:"type"`
	Args      []string `json:"args,omitempty"`
	FilesHash string   `json:"filesHash,omitempty"`
	Force     bool     `json:"force,omitempty"`
}

// templateFileRef names one local COPY payload to upload.
type templateFileRef struct {
	Hash      string `json:"hash"`
	Source    string `json:"source"`
	SizeBytes int64  `json:"sizeBytes"`
	// data is the exact bytes the upload PUTs — the gzip tar the build
	// controller consumes — kept so the hash recorded at parse time and the
	// bytes uploaded can never diverge. Never serialized.
	data []byte `json:"-"`
}

// templateBuildRequest is the POST /v3/templates body.
type templateBuildRequest struct {
	Name         string            `json:"name"`
	Tags         []string          `json:"tags"`
	CPUCount     int32             `json:"cpuCount"`
	MemoryMB     int32             `json:"memoryMB"`
	FromImage    string            `json:"fromImage"`
	FromTemplate string            `json:"fromTemplate"`
	StartCmd     string            `json:"startCmd"`
	ReadyCmd     string            `json:"readyCmd"`
	Steps        []templateStep    `json:"steps"`
	Env          map[string]string `json:"env"`
	AllowedHosts []string          `json:"allowedHosts"`
	RuntimeClass string            `json:"runtimeClass"`
	Files        []templateFileRef `json:"files"`
}

// templateInfo is the read view GET /v2/templates serves.
type templateInfo struct {
	Name         string   `json:"name"`
	Image        string   `json:"image,omitempty"`
	RuntimeClass string   `json:"runtimeClass,omitempty"`
	Tags         []string `json:"tags,omitempty"`
	Phase        string   `json:"phase,omitempty"`
}

// --- commands ---------------------------------------------------------------

// TemplateCommand is the `template` command group.
func TemplateCommand() cli.Command {
	return cli.Command{
		Name:  "template",
		Usage: "Manage sandbox templates: list, show, build, rm",
		Subcommands: []cli.Command{
			templateListCommand(),
			templateShowCommand(),
			templateBuildCommand(),
			templateRmCommand(),
		},
	}
}

// templateURLFlag is the e2b control-plane endpoint flag every template
// subcommand carries.
func templateURLFlag() cli.StringFlag {
	return cli.StringFlag{
		Name:   "url",
		Value:  defaultE2bURL,
		Usage:  "e2b control-plane URL (env K8E_SANDBOX_E2B_URL)",
		EnvVar: "K8E_SANDBOX_E2B_URL",
	}
}

// templateInsecureFlag opts into plaintext http against non-loopback hosts.
func templateInsecureFlag() cli.BoolFlag {
	return cli.BoolFlag{
		Name:   "insecure",
		Usage:  "Allow plaintext http against non-loopback hosts (the API key crosses the network in the clear; env " + insecureEnv + ")",
		EnvVar: insecureEnv,
	}
}

func templateListCommand() cli.Command {
	return cli.Command{
		Name:  "list",
		Usage: "List templates visible to your tenant",
		Flags: []cli.Flag{templateURLFlag(), templateInsecureFlag()},
		Action: func(ctx *cli.Context) error {
			c, err := newE2bControlClient(ctx)
			if err != nil {
				return printErrorExit(err.Error(), 1)
			}
			var templates []templateInfo
			if _, err := c.do(http.MethodGet, "/v2/templates", nil, &templates); err != nil {
				return printErrorExit("list templates: "+err.Error(), 1)
			}
			if templates == nil {
				templates = []templateInfo{}
			}
			printJSON(map[string]any{"templates": templates})
			return nil
		},
	}
}

func templateShowCommand() cli.Command {
	return cli.Command{
		Name:      "show",
		Usage:     "Show a template (by E2B name or alias)",
		ArgsUsage: "<template-name>",
		Flags:     []cli.Flag{templateURLFlag(), templateInsecureFlag()},
		Action: func(ctx *cli.Context) error {
			name := ctx.Args().First()
			if name == "" {
				return printErrorExit("template name required", 1)
			}
			c, err := newE2bControlClient(ctx)
			if err != nil {
				return printErrorExit(err.Error(), 1)
			}
			var info templateInfo
			status, err := c.do(http.MethodGet, "/templates/aliases/"+name, nil, &info)
			if err != nil {
				if status == http.StatusNotFound {
					return printErrorExit(fmt.Sprintf("template %q not found", name), 1)
				}
				return printErrorExit(fmt.Sprintf("template %q: %s", name, err.Error()), 1)
			}
			if status == http.StatusNoContent || info.Name == "" {
				return printErrorExit(fmt.Sprintf("template %q not found", name), 1)
			}
			printJSON(info)
			return nil
		},
	}
}

func templateRmCommand() cli.Command {
	return cli.Command{
		Name:      "rm",
		Usage:     "Delete a template (build records are kept)",
		ArgsUsage: "<template-name>",
		Flags:     []cli.Flag{templateURLFlag(), templateInsecureFlag()},
		Action: func(ctx *cli.Context) error {
			name := ctx.Args().First()
			if name == "" {
				return printErrorExit("template name required", 1)
			}
			c, err := newE2bControlClient(ctx)
			if err != nil {
				return printErrorExit(err.Error(), 1)
			}
			if _, err := c.do(http.MethodDelete, "/v2/templates/"+name, nil, nil); err != nil {
				return printErrorExit(fmt.Sprintf("rm template %q: %s", name, err.Error()), 1)
			}
			printJSON(map[string]any{"ok": true, "deleted": name})
			return nil
		},
	}
}

func templateBuildCommand() cli.Command {
	return cli.Command{
		Name:      "build",
		Usage:     "Build a template from a JSON or Dockerfile-ish file (POST, upload COPY files, trigger, poll)",
		ArgsUsage: "<template-file>",
		Flags: []cli.Flag{
			templateURLFlag(),
			templateInsecureFlag(),
			cli.StringFlag{Name: "name", Usage: "Template name for Dockerfile-ish files (JSON files carry their own name)"},
			cli.IntFlag{Name: "timeout", Value: 300, Usage: "Build wait timeout in seconds"},
		},
		Action: templateBuildAction,
	}
}

// templateBuildAction runs the four-stage E2B build flow.
func templateBuildAction(ctx *cli.Context) error {
	path := ctx.Args().First()
	if path == "" {
		return printErrorExit("template file required (JSON or Dockerfile-ish)", 1)
	}
	req, err := parseTemplateFile(path)
	if err != nil {
		return printErrorExit("template file: "+err.Error(), 1)
	}
	// A Dockerfile-ish file carries no name — the --name flag supplies it. A
	// JSON template's explicit name stays authoritative.
	if req.Name == "" {
		req.Name = strings.TrimSpace(ctx.String("name"))
	}
	if req.Name == "" {
		return printErrorExit("template name required: --name, or a JSON template with a name field", 1)
	}

	c, err := newE2bControlClient(ctx)
	if err != nil {
		return printErrorExit(err.Error(), 1)
	}
	var created struct {
		TemplateID string `json:"templateID"`
		BuildID    string `json:"buildID"`
	}
	if _, err := c.do(http.MethodPost, "/v3/templates", req, &created); err != nil {
		return printErrorExit("request build: "+err.Error(), 1)
	}
	if err := uploadTemplateFiles(c, created.TemplateID, filepath.Dir(path), req.Files); err != nil {
		return printErrorExit("upload files: "+err.Error(), 1)
	}
	trigger := "/v2/templates/" + created.TemplateID + "/builds/" + created.BuildID
	if _, err := c.do(http.MethodPost, trigger, map[string]any{}, nil); err != nil {
		return printErrorExit("trigger build: "+err.Error(), 1)
	}
	status, err := waitForTemplateBuild(c, created.TemplateID, created.BuildID,
		time.Duration(ctx.Int("timeout"))*time.Second)
	if err != nil {
		return printErrorExit("build status: "+err.Error(), 1)
	}
	out := map[string]any{
		"template_id": created.TemplateID,
		"build_id":    created.BuildID,
		"status":      status.Status,
	}
	if status.Reason != "" {
		out["reason"] = status.Reason
	}
	if len(status.LogEntries) > 0 {
		out["logs"] = status.LogEntries
	}
	printJSON(out)
	if status.Status != "ready" {
		return &ExitError{Message: "build " + created.BuildID + " finished with status " + status.Status, ExitCode: 1}
	}
	return nil
}

// uploadTemplateFiles stages each local COPY payload: the content-addressed
// GET returns present=true when the server already holds the hash (skip the
// PUT), else a signed upload URL.
func uploadTemplateFiles(c *e2bControlClient, templateID, dir string, files []templateFileRef) error {
	for _, f := range files {
		link, err := templateUploadLink(c, templateID, f.Hash)
		if err != nil {
			return fmt.Errorf("upload link for %s: %w", f.Source, err)
		}
		if link.Present {
			continue
		}
		data := f.data
		if data == nil {
			// Refs built outside the parse path (tests) read the source.
			data, err = os.ReadFile(filepath.Join(dir, f.Source))
			if err != nil {
				return fmt.Errorf("read %s: %w", f.Source, err)
			}
		}
		if err := putTemplateUpload(c, f.Source, link.URL, data); err != nil {
			return err
		}
	}
	return nil
}

// templateUpload is the GET /templates/{tid}/files/{hash} body.
type templateUpload struct {
	Present bool   `json:"present"`
	URL     string `json:"url"`
}

// templateUploadLink fetches the signed upload link for one payload.
func templateUploadLink(c *e2bControlClient, templateID, hash string) (*templateUpload, error) {
	var link templateUpload
	path := "/templates/" + templateID + "/files/" + hash
	if _, err := c.do(http.MethodGet, path, nil, &link); err != nil {
		return nil, err
	}
	if !link.Present && link.URL == "" {
		return nil, fmt.Errorf("empty upload URL")
	}
	return &link, nil
}

// putTemplateUpload PUTs the payload against the signed upload link. The URL
// is server-provided: the same plaintext rule as the base URL applies (the
// PUT carries the template payload, and a redirect could otherwise bounce it
// off-host in the clear).
func putTemplateUpload(c *e2bControlClient, source, link string, data []byte) error {
	u, err := url.Parse(link)
	if err != nil {
		return fmt.Errorf("upload link for %s: %v", source, err)
	}
	if err := checkE2bURLSecurity(u, c.insecure); err != nil {
		return fmt.Errorf("upload link for %s: %v", source, err)
	}
	req, err := http.NewRequest(http.MethodPut, link, bytes.NewReader(data))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/gzip")
	resp, err := c.http.Do(req)
	if err != nil {
		return fmt.Errorf("upload %s: %w", source, err)
	}
	_, _ = io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	if resp.StatusCode >= 400 {
		return fmt.Errorf("upload %s: HTTP %d", source, resp.StatusCode)
	}
	return nil
}

// templateBuildStatus is the GET .../builds/{bid}/status body.
type templateBuildStatus struct {
	BuildID    string   `json:"buildID"`
	TemplateID string   `json:"templateID"`
	Status     string   `json:"status"`
	LogEntries []string `json:"logEntries"`
	Reason     string   `json:"reason,omitempty"`
}

// waitForTemplateBuild polls the build status until it leaves
// waiting/building or the timeout passes. Each poll's request context
// carries the remaining deadline, so a slow call is cut at the deadline
// rather than at the client's full per-request timeout.
func waitForTemplateBuild(c *e2bControlClient, templateID, buildID string, timeout time.Duration) (*templateBuildStatus, error) {
	deadline := time.Now().Add(timeout)
	path := "/templates/" + templateID + "/builds/" + buildID + "/status"
	for {
		var st templateBuildStatus
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return nil, fmt.Errorf("build %s still polling after %s", buildID, timeout)
		}
		ctx, cancel := context.WithTimeout(context.Background(), remaining)
		_, err := c.doCtx(ctx, http.MethodGet, path, nil, &st)
		cancel()
		if err != nil {
			return nil, err
		}
		if st.Status != "waiting" && st.Status != "building" {
			return &st, nil
		}
		time.Sleep(templateBuildPollInterval)
	}
}

func parseCopyInstruction(rest, dir string) (*templateStep, *templateFileRef, error) {
	var args []string
	for _, f := range strings.Fields(rest) {
		if !strings.HasPrefix(f, "--") {
			args = append(args, f)
		}
	}
	if len(args) != 2 {
		return nil, nil, fmt.Errorf("COPY expects <src> <dst>, got %q", rest)
	}
	src, dst := args[0], args[1]
	archive, err := copyArchive(filepath.Join(dir, src))
	if err != nil {
		return nil, nil, fmt.Errorf("COPY %s: %w", src, err)
	}
	sum := sha256.Sum256(archive)
	hash := hex.EncodeToString(sum[:])
	step := &templateStep{Type: "COPY", Args: []string{src, dst}, FilesHash: hash}
	file := &templateFileRef{Hash: hash, Source: src, SizeBytes: int64(len(archive)), data: archive}
	return step, file, nil
}

// copyArchive packages one COPY source as the gzip tar the build controller
// consumes: the staged payload is extracted into the step's destination with
// `tar -xzf <staged> -C <dest>`, so raw file bytes would die at extraction.
// The archive is deterministic — a single entry named for the source's base,
// zero mtime, USTAR headers, no gzip name — so the sha256 recorded at parse
// time, the bytes uploaded, and the content the controller stages all agree.
func copyArchive(src string) ([]byte, error) {
	data, err := os.ReadFile(src)
	if err != nil {
		return nil, err
	}
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	if err := tw.WriteHeader(&tar.Header{
		Name:   filepath.Base(src),
		Mode:   0o644,
		Size:   int64(len(data)),
		Format: tar.FormatUSTAR,
	}); err != nil {
		return nil, err
	}
	if _, err := tw.Write(data); err != nil {
		return nil, err
	}
	if err := tw.Close(); err != nil {
		return nil, err
	}
	if err := gz.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// parseEnvPairs decodes an ENV line: "ENV k=v k2=v2" pairs, or the single
// "ENV key value..." form where the rest of the line is the value.
func parseEnvPairs(rest string) map[string]string {
	out := map[string]string{}
	fields := strings.Fields(rest)
	for i := 0; i < len(fields); i++ {
		if k, v, ok := strings.Cut(fields[i], "="); ok {
			out[k] = v
			continue
		}
		if i+1 < len(fields) {
			out[fields[i]] = strings.Join(fields[i+1:], " ")
		}
		break
	}
	return out
}

// --- template file parsing --------------------------------------------------

// parseTemplateFile reads a template file: JSON (the POST /v3/templates
// body shape) or Dockerfile-ish (FROM/RUN/COPY/ENV/WORKDIR/USER plus
// CMD/ENTRYPOINT as the start command).
func parseTemplateFile(path string) (*templateBuildRequest, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if strings.HasPrefix(strings.TrimSpace(string(data)), "{") {
		var req templateBuildRequest
		if err := json.Unmarshal(data, &req); err != nil {
			return nil, fmt.Errorf("parse JSON: %w", err)
		}
		if err := resolveJSONCopyFiles(&req, filepath.Dir(path)); err != nil {
			return nil, err
		}
		return &req, nil
	}
	return parseDockerfileTemplate(string(data), filepath.Dir(path))
}

// resolveJSONCopyFiles hashes the local COPY sources a JSON template names
// (relative to the template file's directory) so the upload stage can stage
// them — the same derivation the Dockerfile-ish parser does inline. A step
// that already carries a filesHash is left alone.
func resolveJSONCopyFiles(req *templateBuildRequest, dir string) error {
	for i := range req.Steps {
		step := &req.Steps[i]
		if !strings.EqualFold(strings.TrimSpace(step.Type), "COPY") || step.FilesHash != "" || len(step.Args) < 2 {
			continue
		}
		data, err := copyArchive(filepath.Join(dir, step.Args[0]))
		if err != nil {
			return fmt.Errorf("COPY %s: %w", step.Args[0], err)
		}
		sum := sha256.Sum256(data)
		hash := hex.EncodeToString(sum[:])
		step.FilesHash = hash
		req.Files = append(req.Files, templateFileRef{Hash: hash, Source: step.Args[0], SizeBytes: int64(len(data)), data: data})
	}
	return nil
}

// dockerfileNoops are instructions a template build carries no meaning for
// (they describe a container image, not a K8E workspace template).
var dockerfileNoops = map[string]bool{
	"LABEL": true, "EXPOSE": true, "ARG": true, "MAINTAINER": true,
	"VOLUME": true, "SHELL": true, "ONBUILD": true, "STOPSIGNAL": true,
	"HEALTHCHECK": true,
}

// parseDockerfileTemplate converts a Dockerfile-ish file into the build
// request: FROM → fromImage, RUN/COPY/WORKDIR/USER → steps, ENV → the env
// map, COPY sources become uploaded files, CMD/ENTRYPOINT → startCmd.
func parseDockerfileTemplate(content, dir string) (*templateBuildRequest, error) {
	req := &templateBuildRequest{}
	for i, line := range strings.Split(content, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		instr, rest, _ := strings.Cut(line, " ")
		instr = strings.ToUpper(strings.TrimSpace(instr))
		rest = strings.TrimSpace(rest)
		if err := applyDockerfileLine(req, instr, rest, dir); err != nil {
			return nil, fmt.Errorf("line %d: %w", i+1, err)
		}
	}
	return req, nil
}

// applyDockerfileLine maps one instruction onto the build request.
func applyDockerfileLine(req *templateBuildRequest, instr, rest, dir string) error {
	switch instr {
	case "FROM":
		req.FromImage = rest
	case "RUN":
		req.Steps = append(req.Steps, templateStep{Type: "RUN", Args: []string{rest}})
	case "WORKDIR":
		req.Steps = append(req.Steps, templateStep{Type: "WORKDIR", Args: []string{rest}})
	case "USER":
		req.Steps = append(req.Steps, templateStep{Type: "USER", Args: []string{rest}})
	case "ENV":
		for k, v := range parseEnvPairs(rest) {
			if req.Env == nil {
				req.Env = map[string]string{}
			}
			req.Env[k] = v
		}
	case "COPY":
		step, file, err := parseCopyInstruction(rest, dir)
		if err != nil {
			return err
		}
		req.Steps = append(req.Steps, *step)
		req.Files = append(req.Files, *file)
	case "CMD", "ENTRYPOINT":
		req.StartCmd = rest
	case "":
		return nil
	default:
		if !dockerfileNoops[instr] {
			return fmt.Errorf("unsupported instruction %q", instr)
		}
	}
	return nil
}
