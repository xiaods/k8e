# KIP-33: Python/TypeScript E2B scope and the agent language hook

| Author | Updated | Status |
|--------|---------|--------|
| @xiaods | 2026-12-13 | Implemented — `pkg/sandbox/langrun` is the shared language layer; the E2B layer ships command→language routing; `k8e-sandbox-cli hook install` ships the agent-side hook. |

## Summary

Two changes, one goal — **the E2B surface targets exactly the two official SDKs
K8E supports (Python and TypeScript), and an agent's own laptop runs its Python
and TypeScript in the sandbox instead of on the host**:

1. **Scoped language model, shared by both sides of the gateway.** A new
   package `pkg/sandbox/langrun` is the single place that knows what "support
   Python and TypeScript" means: the interpreter table (python3, pip, node,
   npm, npx, tsx — the exact toolchain `sandbox/Dockerfile` ships), command →
   language classification, the workspace-redirect environment (KIP-13's Node
   half, which sandboxd never implemented), and the planner that turns a local
   interpreter argv into a sandbox exec. The E2B server (KIP-18) classifies
   SDK-submitted commands with it; the agent hook plans local invocations with
   it — the same answer on both sides.
2. **The agent-side language hook.** `k8e-sandbox-cli hook install` symlinks
   the toolchain binaries at the CLI (a multicall dispatch on `argv[0]`, the
   same pattern the `k8e` binary uses). Every `python3 script.py`,
   `pip install`, `node -e`, `npm install`, `tsx app.ts` the agent runs in its
   shell is planned by `langrun`, staged into the agent's sandbox session, and
   executed in the pod — streaming stdout/stderr and the exit code back, with
   a real interactive REPL over the KIP-19 PTY.

```bash
k8e-sandbox-cli connect --endpoint <server>:50051 --apikey <key>   # once
k8e-sandbox-cli hook install                                      # once
export PATH=~/.k8e/sandbox/shims:$PATH

python3 train.py          # → runs in the sandbox pod
pip install pandas        # → installs into the sandbox's /workspace/.venv
node -e 'console.log(1)'  # → runs in the sandbox pod
npm install               # → stages the project, installs in /workspace
```

## Motivation

KIP-18 made the official E2B SDK work unchanged, and KIP-30/KIP-32 made the
gateway reachable from outside the cluster. What the deployment story still
lacked was the "last mile" on the agent's own machine:

- **Agents run code locally by default.** A Claude Code / Codex / Pi / dsh
  agent on a customer laptop that has `k8e-sandbox-cli` on PATH will still
  run `python3` and `npm` on the host unless every prompt remembers to route
  them through the CLI. The sandbox's isolation guarantee therefore depends on
  the model's discipline — the weakest possible enforcement.
- **The supported runtime set was implicit.** `pkg/sandbox/e2b` accepted any
   shell command and `sandboxd` happened to ship Python and Node, but nothing
   tied "what the E2B SDKs submit" to "what the sandbox image can run", and
   the Node half of KIP-13 (the npm workspace redirect) was never implemented
   — so a TypeScript SDK workflow that installed a package died on the
   read-only root.
- **One deployment, two surfaces.** k8e scales from a single node to a full
   cluster, and the customer's laptop talks to it remotely. The hook is the
   piece that makes the laptop behave like part of the matrix: the agent's
   session, workspace, and warm-pooled pod are shared between the SDK, the
   CLI, and the shims.

## Design

### 1. `pkg/sandbox/langrun` — the shared language layer

| Concept | Where | Notes |
|---|---|---|
| `Language` | `langrun.go` | `python` / `ts` / `node` / `bash`; the value carried on `ExecRequest.language` |
| Interpreter table | `interpreters` | The complete shim list. `python`/`py` → `python3`, `ts-node` → `tsx` (the names the image ships); `ruby`, `perl`, `go`, … are **not** in it and are reported with `ErrUnsupported` |
| `ClassifyCommand` | `langrun.go` | Labels a shell command with the language of its program (env assignments, `bash -lc` shapes and quoting handled) |
| `EnvFor` / `MergeEnv` | `langrun.go` | The Node workspace redirect (`npm_config_cache` / `npm_config_prefix` / PATH) as a base layer under the caller's env; Python needs none (sandboxd owns the venv defaults) |
| `PlanInterpreter` | `langrun.go` | Local argv → `Plan{Command, Workdir, Env, Stage, Interactive}` |

The planning rules mirror the local interpreters' own, so the hook feels
transparent rather than magical:

| Local invocation | Plan |
|---|---|
| `python3 train.py --lr 1e-4` | stage `train.py` (+ its project when the cwd is one), exec the same argv remotely |
| `python3 -c 'print(1)'` | exec verbatim, nothing staged |
| `python3 -m pytest tests/` | exec verbatim (module invocations never stage stdin) |
| `python3` on a TTY | interactive REPL over the KIP-19 PTY primitive |
| `python3` with piped stdin, `python3 -` | the stdin bytes are staged as the program, exactly what local python does |
| `pip install -r requirements.txt` | stage the requirements file (or the project) |
| `npm install` / `npm run …` | stage the project (markers: `package.json`, `pyproject.toml`, `requirements.txt`, `tsconfig.json`, `Pipfile`, `setup.py`), run inside the staged copy |
| `tsx app.ts`, `node server.js` | stage the script (+ project) |

**Project staging.** An invocation inside a project directory stages a bounded
view of the project tree (`DefaultMaxStageBytes` = 256 MiB, override
`K8E_SANDBOX_STAGE_MAX_MB`) into `/workspace/<basename>`, skipping dependency
caches and build output (`node_modules`, `.venv`, `__pycache__`, `dist`, …):
the sandbox reinstalls them, which is the point of running remotely. Files
outside a project stage on their own, keeping their relative path under the
invocation's cwd.

### 2. The E2B layer (server side)

`pkg/sandbox/e2b/language.go` is the compatibility layer's scope statement:
`SupportedSDKs = ["python", "typescript"]`, `classifyCommand` over every
SDK-submitted command, and `languageExecEnv`, which is now applied on the one
surface every SDK command travels (`process.Process/Start` → `runProcessStream`).

The concrete bug this closes: the Node half of KIP-13. The sandbox root is
read-only, `sandboxd` redirects only Python (the lazy `/workspace/.venv`), and
nothing redirected npm — so `Sandbox.create()` + `commands.run("npm install …")`
died writing `~/.npm`. Node and TypeScript commands now leave the E2B layer
with `npm_config_cache=/workspace/.cache/npm`,
`npm_config_prefix=/workspace/.npm-global`, and a PATH that carries the
sandbox's own defaults. The SDK's per-call envs still win per key
(`commands.run(envs={…})`), which is the documented precedence.

Nothing declines a bash command: the E2B SDKs submit a shell, and the
classification only decides which workspace environment the shell's program
receives.

### 3. The agent hook (client side)

```
agent shell on the laptop
  python3 train.py                       argv[0] == python3 → the shim symlink
     │
     ▼
k8e-sandbox-cli (DispatchShim, before the CLI parser runs)
     │ langrun.PlanInterpreter → Plan (stage train.py, command = python3 /workspace/train.py)
     │
     ├─ resolve the session: ~/.k8e/sandbox/<tenant>/state.json (flock-guarded,
     │   shared with `k8e-sandbox-cli run` and every other shimmed invocation)
     ├─ stage: WriteFile in 4 MiB base64 chunks; a per-tenant manifest
     │   (staged.json, size+mtime) skips files that are already current —
     │   the hook runs on *every* invocation, so re-uploading would dominate
     ├─ exec: ExecStream, frames decoded and written to stdout/stderr as they
     │   arrive; the exit frame is the process exit code
     └─ interactive: CreateTerminal / TerminalStream / TerminalWrite /
         TerminalResize / TerminalSignal (KIP-19), local TTY in raw mode so
         Ctrl-C travels as a byte and the kernel-side signal happens in the
         sandbox
     │
     ▼
sandbox gateway :50051 (mTLS) → sandboxd :2024 in the pod
```

Commands:

| Command | Purpose |
|---|---|
| `k8e-sandbox-cli hook install [--force]` | Symlink the 11 shims into `~/.k8e/sandbox/shims` (`$K8E_SANDBOX_HOOK_DIR`) and print the PATH snippet |
| `k8e-sandbox-cli hook uninstall` | Remove them |
| `k8e-sandbox-cli hook status` | JSON: which shims are installed, which currently win on PATH, the active mode |
| `k8e-sandbox-cli hook list` | The intercepted names and their remote binary |

Environment:

| Variable | Default | Meaning |
|---|---|---|
| `K8E_SANDBOX_HOOK` | `1` | `1` = run in the sandbox, **fail closed** when unreachable; `0` = run the real local interpreter; `auto` = probe the gateway, fall back locally |
| `K8E_SANDBOX_STAGE_MAX_MB` | 256 | Ceiling on staged file content per invocation |
| `K8E_SANDBOX_HOOK_VERBOSE` | off | Print `[k8e-sandbox] python3 → session <id>` on stderr for every routed invocation |
| `K8E_SANDBOX_HOOK_DIR` | `~/.k8e/sandbox/shims` | Where the shims live |
| `K8E_SANDBOX_TENANT` | `default` | Session reuse tenant — shared with the CLI |

**Fail-closed is the contract.** With the hook installed (the default mode
`1`), an invocation whose sandbox is unreachable fails with an actionable
message instead of running locally. The requirement is "commands that trigger
python/typescript execute in the remote sandbox"; a silent local fallback
would let an agent believe code ran isolated when it did not. `K8E_SANDBOX_HOOK=0`
is the documented escape hatch (and `auto` for harnesses that prefer
resilience), and it goes through the real interpreter found *outside* the shim
directory — exit 127 with a clear message when there is none.

**Windows.** The shims are `.cmd` wrappers and the interactive REPL runs in
line mode (no raw terminal); every non-interactive path is identical.

### 4. Deployment shapes this serves

| Shape | Where the hook runs | Gateway |
|---|---|---|
| Single node, agent on the node | the node's own shell | `127.0.0.1:50051` (auto-discovery) |
| Single/multi node, **agent on a customer laptop** | the laptop's shell | `connect --endpoint <server>:50051 --apikey <key>` (mTLS, KIP-14/17) |
| dsh with the plugin bundle | *inside* the sandbox (seam replacement, KIP-20) | not applicable — the plugin's own transport |
| E2B SDK on the laptop | the SDK's HTTP path (KIP-18/32) | the same session family through the gateway |

The laptop case is the reason the hook shares the CLI's session state: the
E2B SDK session, `k8e-sandbox-cli run` and the shims all resolve through
`~/.k8e/sandbox/<tenant>/state.json`, so one pod and one `/workspace` back the
agent's whole toolchain (`pip install` in one invocation is present in the
next).

## Honest divergences

| # | Local | Remote | Where it shows |
|---|---|---|---|
| **D1** | stderr is a separate fd | sandboxd streams stderr separately (`{"stderr":…}` frames), so both arrive on their real streams | `tsx app.ts 2>err.log` works; only merge semantics at the *terminal* are the usual PTY single-stream |
| **D2** | a streaming stdin producer (`cat \| python3`) reads incrementally | the hook buffers stdin (≤64 MiB) when the invocation has no other program | a stdin program that never exits blocks the hook instead of the interpreter |
| **D3** | process-level signals (SIGSTOP, job control) | forwarded: window resize → `TerminalResize`; process-directed TERM/INT/HUP → `TerminalSignal`; tty-generated Ctrl-C/Z travel as bytes through the PTY | job control beyond that is out of scope |
| **D4** | the local filesystem is right there | only what the plan stages exists remotely | an unmarked directory touching files outside its tree stages just the script; put a marker file down or stage explicitly |
| **D5** | any interpreter | the image's toolchain | `ErrUnsupported` with the supported names, never a silent mis-execution |

## Test plan

- **langrun (unit, hermetic):** classification (env assignments, `bash -lc`
  shapes, quoting); the interpreter table (aliases, non-shimmed names);
  planning: inline code, scripts inside/outside projects, module invocations
  (must not stage stdin), stdin-script detection, interactive detection,
  pip `-r` staging, npm project staging, the staging limit, value-flag
  protection (`-c` values are never staged), shell quoting round-trips.
- **e2b (unit, against the existing fake gateway):** `SupportedSDKs`; the
  Node redirect arriving on `ExecStream`; SDK env precedence; Python
  passthrough (sandboxd owns those defaults); end-to-end wiring through
  `process.Process/Start`.
- **sandboxcli (unit):** `hookMode` for every env value; hook install
  idempotence and the foreign-file refusal without `--force`; `HookDir`
  override; stage-plan push-once (the manifest) and re-push on change;
  in-memory staging; the end-to-end shim path against a fake gateway
  (session creation, staging, exec, exit code); session reuse; the
  unsupported-interpreter decline; the `K8E_SANDBOX_HOOK=0` fallback and its
  exit 127.
- **manual (laptop):** against a live cluster — `hook install`, then
  `python3 -c`, a script with sibling data, `pip install`, `npm install`, and
  a bare REPL, verifying stdout/stderr/exit codes and that the session is
  shared with `k8e-sandbox-cli run`.

## Alternatives considered

- **Per-harness plugins (the dsh route) for every harness** — the strongest
  isolation but a per-harness integration each; the PATH shim works for every
  harness at once (Claude Code, Codex, Pi, dsh, plain shells) because it sits
  at the layer all of them use.
- **A `LD_PRELOAD` / ptrace interceptor** — rejected: hostile to system
  integrity tooling, macOS-unfriendly, and unnecessary when PATH is an
  ordinary, audited seam.
- **Shell `command_not_found` hooks / `PYTHONSTARTUP`** — do not cover `node`
  or the toolchain, and are per-shell.
- **A distinct shim binary** — rejected for weight: the CLI already holds the
  mTLS material, profile resolution and session state, and the `k8e` binary's
  own argv[0] multicall is the established pattern (`cmd/k8e`).
- **Doing the classification inside sandboxd (Zig)** — rejected for KIP-18's
  own reason: protocol translation belongs at the boundary; sandboxd owns
  primitives. KIP-13's npm redirect was the one sandbox-side gap, and the E2B
  layer closes it without a daemon change.

## Related KIPs

- [KIP-18](kip-18-sandbox-e2b-compat.md) — the E2B compatibility layer this
  rescopes (language routing; npm redirect; supported-SDK contract).
- [KIP-13](kip-13-immutable-root-package-isolation.md) — the workspace
  isolation model; the Node half is implemented by `langrun`, not sandboxd.
- [KIP-19](kip-19-sandbox-pty-terminal-primitive.md) — the PTY primitive the
  interactive REPL path uses.
- [KIP-17](kip-17-sandbox-cli-profiles-and-apikey-ttl.md) — profiles / mTLS,
  the credential path the hook reuses.
- [KIP-20](kip-20-dsh-k8e-sandbox-plugin.md) — the in-sandbox seam model
  (orthogonal: the hook is for the agent's *own* machine).
