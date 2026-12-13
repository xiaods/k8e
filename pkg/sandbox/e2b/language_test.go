package e2b

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"

	"github.com/xiaods/k8e/pkg/sandbox/langrun"
	pb "github.com/xiaods/k8e/pkg/sandboxmatrix/grpc/pb/sandbox/v1"
)

func TestSupportedSDKs(t *testing.T) {
	if !reflect.DeepEqual(SupportedSDKs, []string{"python", "typescript"}) {
		t.Fatalf("SupportedSDKs = %v", SupportedSDKs)
	}
}

func TestClassifyCommand(t *testing.T) {
	cases := []struct {
		cmd  string
		want langrun.Language
	}{
		{"python3 -c 'print(1)'", langrun.LangPython},
		{"python3 /workspace/train.py", langrun.LangPython},
		{"pip install pandas", langrun.LangPython},
		{"node -e 'console.log(1)'", langrun.LangJavaScript},
		{"node server.js", langrun.LangJavaScript},
		{"npx cowsay hi", langrun.LangJavaScript},
		{"npm run build", langrun.LangJavaScript},
		{"tsx /workspace/src/index.ts", langrun.LangTypeScript},
		{"echo hello", langrun.LangBash},
	}
	for _, c := range cases {
		if got := classifyCommand(c.cmd); got != c.want {
			t.Errorf("classifyCommand(%q) = %q, want %q", c.cmd, got, c.want)
		}
	}
}

// TestLanguageExecEnvNodeRedirect is the regression test for the Node half of
// KIP-13: sandboxd implements only the Python venv redirect, so the E2B layer
// must hand every Node/TypeScript command the workspace-redirect env or the
// read-only sandbox root kills every npm install.
func TestLanguageExecEnvNodeRedirect(t *testing.T) {
	env := languageExecEnv("npm install express", map[string]string{})
	if env["npm_config_cache"] != "/workspace/.cache/npm" {
		t.Fatalf("npm cache redirect missing: %v", env)
	}
	if env["npm_config_prefix"] != "/workspace/.npm-global" {
		t.Fatalf("npm prefix redirect missing: %v", env)
	}
	if env["PATH"] != "/workspace/.npm-global/bin:"+langrun.SandboxDefaultPath {
		t.Fatalf("PATH must carry the sandbox defaults: %q", env["PATH"])
	}
}

// TestLanguageExecEnvSDKEnvWins pins the precedence: the SDK's per-call envs
// override the language layer per key, so a caller that sets PATH keeps
// responsibility for it (KIP-33).
func TestLanguageExecEnvSDKEnvWins(t *testing.T) {
	env := languageExecEnv("npm install", map[string]string{"PATH": "/usr/bin", "CUSTOM": "yes"})
	if env["PATH"] != "/usr/bin" {
		t.Fatalf("SDK PATH must win: %q", env["PATH"])
	}
	if env["CUSTOM"] != "yes" {
		t.Fatalf("SDK env lost: %v", env)
	}
	if env["npm_config_prefix"] == "" {
		t.Fatalf("language layer env lost: %v", env)
	}
}

// TestLanguageExecEnvPythonPassthrough: sandboxd owns the Python workspace
// defaults (the lazy /workspace/.venv), so a Python command must reach
// sandboxd with exactly the envs the SDK sent — nothing injected.
func TestLanguageExecEnvPythonPassthrough(t *testing.T) {
	sdk := map[string]string{"FOO": "bar"}
	env := languageExecEnv("python3 /workspace/app.py", sdk)
	if !reflect.DeepEqual(env, sdk) {
		t.Fatalf("python command env = %v, want the SDK env untouched", env)
	}
	if env2 := languageExecEnv("echo hi", nil); env2 != nil {
		t.Fatalf("bash command env = %v, want nil", env2)
	}
}

func TestCommandLanguage(t *testing.T) {
	if got := commandLanguage("python3 -V"); got != "python" {
		t.Fatalf("commandLanguage(python) = %q", got)
	}
	if got := commandLanguage("tsx x.ts"); got != "ts" {
		t.Fatalf("commandLanguage(tsx) = %q", got)
	}
	if got := commandLanguage("echo hi"); got != "bash" {
		t.Fatalf("commandLanguage(echo) = %q", got)
	}
}

// httpPostEnvelope builds one authenticated envd Connect-RPC request (the
// envelope form the SDK's streaming RPCs use).
func httpPostEnvelope(t *testing.T, ts *httptest.Server, s *Server, sandboxID, path string, msg map[string]any) (*http.Request, error) {
	payload := envelope(FlagMessage, msg)
	req, err := http.NewRequest("POST", ts.URL+path, bytes.NewReader(payload))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/connect+json")
	for k, v := range envdHeaders(t, s, sandboxID) {
		req.Header.Set(k, v)
	}
	return req, nil
}

// TestRunProcessStreamAppliesLanguageEnv is the end-to-end wiring check: an
// envd process.Start carrying a Node command must hand ExecStream the
// redirect env, and a Python command must hand the SDK env through verbatim.
func TestRunProcessStreamAppliesLanguageEnv(t *testing.T) {
	gw := newFakeGateway()
	s, ts := testServer(t, gw)
	id := createSandboxID(t, ts)

	// Seed a stream for the node command the start request will run.
	gw.mu.Lock()
	gw.streams["node -e"] = []*pb.ExecStreamResponse{
		{Chunk: "data: {\"exit\":0}\n\n"},
	}
	gw.mu.Unlock()

	msg := map[string]any{
		"process": map[string]any{
			"cmd":  "/bin/bash",
			"args": []string{"-l", "-c", "node -e 'console.log(1)'"},
			"envs": map[string]string{"MY_ENV": "1"},
		},
	}
	req, err := httpPostEnvelope(t, ts, s, id, "/e2b/envd/process.Process/Start", msg)
	if err != nil {
		t.Fatal(err)
	}
	resp, err := ts.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()

	past := gw.lastExecStream()
	if past == nil {
		t.Fatal("no ExecStream reached the gateway")
	}
	if past.Env["npm_config_prefix"] != "/workspace/.npm-global" {
		t.Fatalf("node command missed the npm redirect: %v", past.Env)
	}
	if past.Env["MY_ENV"] != "1" {
		t.Fatalf("SDK env lost: %v", past.Env)
	}
}
