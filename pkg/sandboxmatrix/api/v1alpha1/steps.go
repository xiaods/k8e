package v1alpha1

import (
	"fmt"
	"path"
	"regexp"
	"strings"
)

// Build step semantics (KIP-31 §1.4, §5.2). The E2B instruction set is
// Dockerfile-shaped: COPY / RUN / ENV / WORKDIR / USER. Everything else is
// refused with a clear message rather than silently mis-executed, and steps
// that write outside /workspace are refused because the sandbox root
// filesystem is read-only (ReadOnlyRootFilesystem) — K8E templates capture
// the workspace, not the root (§7 D2).

// TemplateStepTypes are the instruction types a build step may have.
var TemplateStepTypes = []string{"COPY", "RUN", "ENV", "WORKDIR", "USER"}

// TemplateFileHashPattern is the sha256-hex shape a COPY payload is
// addressed by. It is also the path-safety check for the artifact staging
// directory: anything that is not a bare sha256 hex string is refused
// before it can reach a file path or a shell command (the E2B filesHash is
// the content address, so nothing else is meaningful anyway).
var TemplateFileHashPattern = regexp.MustCompile(`^[a-f0-9]{64}$`)

// systemRunPattern matches RUN commands that install system packages or
// manage system services — the classes of step that cannot be captured into
// a workspace artifact. The match is a prefix heuristic (after optional
// sudo/env prefixes), not a sandbox: the build runs with the same isolation
// as any session and the root fs is read-only anyway, so the check exists to
// fail with the honest message instead of a confusing exec error.
var systemRunPattern = regexp.MustCompile(`^\s*(sudo\s+|doas\s+|env\s+\S+=\S+\s+)*(apt|apt-get|apk|yum|dnf|dnf5|dpkg|pacman|zypper|systemctl|service)\s`)

// ValidateStep checks one build step's shape: a known type and the argument
// shape that type carries.
func ValidateStep(step TemplateStep) error {
	switch strings.ToUpper(strings.TrimSpace(step.Type)) {
	case "COPY":
		return validateCopyStep(step)
	case "RUN":
		if len(step.Args) < 1 || strings.TrimSpace(step.Args[0]) == "" {
			return fmt.Errorf("RUN step wants a command arg")
		}
	case "ENV":
		if len(step.Args) < 2 || len(step.Args)%2 != 0 {
			return fmt.Errorf("ENV step wants [key, value, ...] pairs, got %d args", len(step.Args))
		}
	case "WORKDIR":
		if len(step.Args) < 1 || strings.TrimSpace(step.Args[0]) == "" {
			return fmt.Errorf("WORKDIR step wants a directory arg")
		}
	case "USER":
		if len(step.Args) < 1 || strings.TrimSpace(step.Args[0]) == "" {
			return fmt.Errorf("USER step wants a user arg")
		}
	default:
		return fmt.Errorf("unknown build step type %q (want COPY, RUN, ENV, WORKDIR or USER)", step.Type)
	}
	return nil
}

// validateCopyStep checks a COPY step: [src, dest] args and a sha256
// filesHash — the content address the payload is staged (and later read)
// by, which is also the path-safety check for the staging directory.
func validateCopyStep(step TemplateStep) error {
	if len(step.Args) < 2 {
		return fmt.Errorf("COPY step wants [src, dest] args, got %d", len(step.Args))
	}
	if !TemplateFileHashPattern.MatchString(step.FilesHash) {
		return fmt.Errorf("COPY step wants a sha256 filesHash (the staged payload address)")
	}
	return nil
}

// IsSystemLevelStep reports whether the step writes outside /workspace and
// therefore cannot be captured into a workspace artifact (KIP-31 §5.2): a
// RUN command that installs system packages or manages system services, or
// a COPY whose destination escapes /workspace.
func IsSystemLevelStep(step TemplateStep) bool {
	switch strings.ToUpper(strings.TrimSpace(step.Type)) {
	case "RUN":
		return systemRunPattern.MatchString(step.Args[0])
	case "COPY":
		return !isWorkspacePath(step.Args[1])
	default:
		return false
	}
}

// isWorkspacePath reports whether a destination is inside /workspace (the
// only writable surface of a sandbox pod). The path is cleaned first, so
// "/workspace/../etc" resolves to "/etc" and is refused — a prefix check
// alone would let traversal escape.
func isWorkspacePath(p string) bool {
	p = strings.TrimSpace(p)
	if p == "" {
		return false
	}
	if !strings.HasPrefix(p, "/") {
		return true // relative destinations resolve against the workdir
	}
	p = path.Clean(p)
	if p == "/workspace" {
		return true
	}
	return strings.HasPrefix(p, "/workspace/")
}

// SystemLevelStepMessage is the error body for a refused system-level step.
func SystemLevelStepMessage(step TemplateStep) string {
	return fmt.Sprintf("system-level build step %s %q cannot be captured: the sandbox root filesystem is read-only and K8E templates capture /workspace only; use a pre-baked image (KIP-31 §7 D4)", strings.ToUpper(step.Type), stepArgsPreview(step))
}

func stepArgsPreview(step TemplateStep) string {
	if len(step.Args) == 0 {
		return ""
	}
	return strings.Join(step.Args, " ")
}
