package e2b

import (
	"github.com/xiaods/k8e/pkg/sandbox/langrun"
)

// This file is the E2B compatibility layer's Python/TypeScript scope (KIP-33).
//
// KIP-18 made the official `e2b` SDK work against K8E; KIP-33 narrows the
// supported client set to the two SDKs K8E actually targets and makes that
// set load-bearing instead of incidental:
//
//   - the Python SDK (`pip install e2b`), whose commands.run /
//     sandbox.commands surface submits `/bin/bash -l -c <command>`, and
//   - the TypeScript/JavaScript SDK (`npm i e2b`), same command shape.
//
// What changed concretely:
//
//  1. Command → language classification (langrun.ClassifyCommand) drives the
//     workspace-redirect environment on the one surface every SDK command
//     travels (process.Process/Start → runProcessStream). The Node half of
//     KIP-13 is closed here because sandboxd only implements the Python half.
//  2. every supported runtime is named in one place (langrun's interpreter
//     table), shared with the agent-side hook (pkg/sandboxcli shim/hook), so
//     "what runs in a sandbox" is the same answer on both sides of the
//     gateway.
//
// Nothing here declines a bash command: the SDKs' commands.run is a shell,
// and the classification only decides which workspace environment the shell's
// program gets.

// SupportedSDKs is the complete list of E2B client SDKs K8E supports. It is
// reported by the /e2b/api endpoints' capability views and documents the
// scope honestly: Go/Ruby/Java SDKs are not targeted, and their surfaces
// (e.g. native gRPC envd) are not implemented.
var SupportedSDKs = []string{"python", "typescript"}

// classifyCommand labels a submitted shell command with the language of the
// program it runs. It is a thin wrapper over langrun so the e2b layer never
// grows its own idea of what a Python command looks like.
func classifyCommand(command string) langrun.Language {
	return langrun.ClassifyCommand(command)
}

// languageExecEnv computes the per-call env for one E2B process.Start/
// commands.run invocation: the workspace redirect for the command's language
// as the base layer, with the SDK's own envs winning per key.
//
// The redirect exists because the sandbox root is read-only
// (ReadOnlyRootFilesystem, KIP-13): without it every Node/TypeScript SDK
// workflow that installs a package dies inside ~/.npm or /usr/lib/node_modules.
// Python needs nothing here — sandboxd's buildEnvp already defaults
// PATH/VIRTUAL_ENV to /workspace/.venv — so EnvFor returns nil for it and
// the SDK's env reaches sandboxd untouched.
func languageExecEnv(command string, sdkEnv map[string]string) map[string]string {
	return langrun.MergeEnv(langrun.EnvFor(classifyCommand(command)), sdkEnv)
}

// commandLanguage reports the language a submitted command runs, for log
// lines and capability views.
func commandLanguage(command string) string {
	if l := classifyCommand(command); l != langrun.LangUnknown {
		return string(l)
	}
	return string(langrun.LangBash)
}
