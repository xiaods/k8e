package v1alpha1

import (
	"os"
	"path/filepath"
	"strings"
)

// Template artifact staging (KIP-31 §2.2, §6.1). The uploaded COPY payloads
// are content-addressed by their sha256 and staged in one directory shared
// by the E2B build API (which receives the PUTs) and the build controller
// (which streams them into the build sandbox). Both sides resolve the same
// directory: explicit config wins, then the env var, then the default under
// the system temp dir.
//
// This is the honest M1 divergence from E2B (§7 D9): the staging area is a
// local directory, not an object store. Signed upload links point back at
// the server itself. A deployment with S3 swaps the store behind the same
// hash-addressed interface.
const (
	// TemplateArtifactsDirEnv overrides the template artifact staging dir.
	TemplateArtifactsDirEnv = "K8E_TEMPLATE_ARTIFACTS_DIR"
	// DefaultTemplateArtifactsDirName is the directory name used under the
	// system temp dir when neither config nor env chose a location.
	DefaultTemplateArtifactsDirName = "k8e-template-artifacts"
)

// ResolveTemplateArtifactsDir returns the staging dir for template build
// artifacts: the explicit value when non-empty, then the env var, then
// <os.TempDir()>/k8e-template-artifacts. The directory is not created here.
func ResolveTemplateArtifactsDir(explicit string) string {
	if d := strings.TrimSpace(explicit); d != "" {
		return d
	}
	if d := strings.TrimSpace(os.Getenv(TemplateArtifactsDirEnv)); d != "" {
		return d
	}
	return filepath.Join(os.TempDir(), DefaultTemplateArtifactsDirName)
}
