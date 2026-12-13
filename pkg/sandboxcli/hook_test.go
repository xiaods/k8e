package sandboxcli

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// TestShimFileNames covers the shim name list: every intercepted interpreter
// gets exactly one filesystem entry, suffixed on Windows.
func TestShimFileNames(t *testing.T) {
	names := shimFileNames()
	if len(names) == 0 {
		t.Fatal("no shim names")
	}
	for _, n := range names {
		if runtime.GOOS == "windows" {
			if !strings.HasSuffix(n, ".exe") {
				t.Errorf("windows shim %q must carry the .exe suffix", n)
			}
		} else if strings.ContainsAny(n, ".") {
			t.Errorf("unix shim %q must be the bare name", n)
		}
	}
}

// TestInstallShimsIdempotent asserts a second install is a no-op and a
// foreign file in the way is never clobbered without --force.
func TestInstallShimsIdempotent(t *testing.T) {
	dir := t.TempDir()
	exe := "/bin/true"
	if runtime.GOOS == "windows" {
		exe = `C:\Windows\System32\cmd.exe`
	}

	first, err := installShims(dir, exe, false)
	if err != nil {
		t.Fatalf("first install: %v", err)
	}
	if len(first) == 0 {
		t.Fatal("first install must install something")
	}
	if info, serr := os.Lstat(filepath.Join(dir, first[0])); serr != nil || info.Mode()&os.ModeSymlink == 0 && runtime.GOOS != "windows" {
		t.Fatalf("shim %s is not a symlink", first[0])
	}

	// A second, non-forced install pointing at the same binary is a no-op.
	second, err := installShims(dir, exe, false)
	if err != nil {
		t.Fatalf("second install: %v", err)
	}
	if len(second) != 0 {
		t.Fatalf("idempotent install re-installed %v", second)
	}

	// Something that is not one of our shims must not be replaced silently.
	rogue := filepath.Join(dir, shimFileNames()[0])
	_ = os.Remove(rogue)
	if err := os.WriteFile(rogue, []byte("#!/bin/sh\nexit 0\n"), 0755); err != nil {
		t.Fatal(err)
	}
	if _, err := installShims(dir, exe, false); err == nil {
		t.Fatal("a foreign file must block install until --force")
	}
	forced, err := installShims(dir, exe, true)
	if err != nil {
		t.Fatalf("forced install: %v", err)
	}
	if len(forced) == 0 {
		t.Fatal("--force must replace the foreign file")
	}
}

// TestHookMode pins the env-driven behavior of a shimmed invocation: the
// default is the sandbox (the whole point of the hook), and the escape hatches
// are explicit.
func TestHookMode(t *testing.T) {
	cases := map[string]string{
		"":      "1",
		"1":     "1",
		"true":  "1",
		"0":     "0",
		"off":   "0",
		"local": "0",
		"auto":  "auto",
		"AUTO":  "auto",
		"bogus": "1",
	}
	for in, want := range cases {
		t.Setenv(hookEnvName, in)
		if got := hookMode(); got != want {
			t.Errorf("hookMode(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestHookDirEnvOverride(t *testing.T) {
	t.Setenv("K8E_SANDBOX_HOOK_DIR", "/tmp/custom-shims")
	if got, err := HookDir(); err != nil || got != "/tmp/custom-shims" {
		t.Fatalf("HookDir() = %q, %v", got, err)
	}
	t.Setenv("K8E_SANDBOX_HOOK_DIR", "")
	t.Setenv("K8E_SANDBOX_CERT_DIR", t.TempDir())
	if got, err := HookDir(); err != nil || !strings.HasSuffix(got, "shims") {
		t.Fatalf("HookDir() = %q, %v", got, err)
	}
}

func TestPathSnippet(t *testing.T) {
	got := pathSnippet("/tmp/shims")
	if runtime.GOOS == "windows" {
		if !strings.Contains(got, "set PATH=") {
			t.Fatalf("windows snippet = %q", got)
		}
		return
	}
	if !strings.Contains(got, "export PATH=/tmp/shims:$PATH") {
		t.Fatalf("unix snippet = %q", got)
	}
}
