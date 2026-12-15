# Permissions and secret boundary

Status: **largely landed** (the M3.5 track; M4–M6a have since shipped on top
of it). The "Landed in the working tree" items below are in tree and tested.
Protected-read refusals (read_file/grep, refusal-as-data), capture-time
secret redaction, and the Linux (Landlock) backend have since landed too;
the genuinely open items are once/session capability grants (the `/allow`
escape hatch) and pattern-based secret scrubbing. Workspace snapshots,
drift detection, undo, and write leases remain deferred to the workspace
track; permissions must not quietly depend on them.

Current progress:

- **Landed in the working tree:** the central tool-subprocess environment
  builder strips provider credentials and configured secret-name patterns;
  both `bash` and ripgrep-backed search use it. Unit and end-to-end tests prove
  the boundary without changing the existing approval transcript.
- **Landed in the working tree:** typed capability names plus lexical path
  assessment for exact-workspace, outside-workspace, and protected targets.
  This is preview/policy input only; symlink-safe enforcement remains at the
  future I/O integration boundary.
- **Landed in the working tree:** the runtime-verified macOS Seatbelt
  adapter. The canary proves four legs on the running OS before the backend
  is claimed: workspace write allowed, sibling write denied, protected-
  directory read denied, protected-file read denied. All profile parameters
  are symlink-resolved first — Seatbelt `subpath` filters match real paths,
  and TMPDIR/workspace spellings routinely sit behind the `/tmp` and `/var`
  symlinks (an unresolved parameter silently never matches).
- **Landed in the working tree:** the auto-inside policy for shell. A bash
  call that will execute under the verified Seatbelt backend runs without a
  per-call prompt; an explicit deny policy still wins, and a session that
  never verified a backend keeps legacy ask behavior. Scope is deliberately
  shell-only: direct write/edit tools bypass the kernel sandbox, so they
  keep asking until symlink-safe direct-tool enforcement lands.
- **Landed in the working tree:** auto-inside for direct workspace writes and
  symlink-safe protected-path checks. `write_file`/`edit`, `ccAutoAllow`, and
  saved project write roots (`project_permissions.allowsPath` / `allowsEdit`)
  skip prompts only when symlink-safe checks prove the REAL target stays inside
  the allowed root AND is not a protected credential path (deepest existing
  ancestor realpath; nonexistent trailing components cannot be symlinks; fails
  closed on resolution errors). Outside-workspace or unprovable targets keep
  the legacy prompt. Gated on the same per-session sandbox regime as shell
  auto-inside.
- **Next:** rich once/session escalation grants (the `/allow` escape
  hatch). Typed protected-read refusals for direct read tools have landed
  (files.zig / search.zig refuse as tool-result data).

Guest sessions (ARCHITECTURE.md, Guest-first control plane) use their vendor's own
sandbox. Marlin passes the policy through supported vendor settings and parks
requests for additional authority on its approval bar; it does not interpret
shell text as proof of what a command can write.

- Claude Code root sessions in default mode use its built-in Bash sandbox and
  auto-allow confined commands. Ordinary external reads remain available;
  workspace writes, temporary files and saved project write roots are allowed.
  The existing protected credential roots are denied in both its sandbox and
  file-tool settings. A Bash prompt that reaches `cc_approval` always asks:
  this includes an unsandboxed retry, even when its command looks harmless.
  Without a usable vendor sandbox, default mode retains approvals; a saved
  project profile requires the sandbox (`failIfUnavailable`). Full access and
  read-only child/plan sessions keep their separate vendor modes.
- Codex uses `workspace-write` and `on-request` by default. In a Git
  checkout or a project with saved grants it selects a named profile extending
  `:workspace` with the paths below and protected credential-root denials.
  Fresh and resumed threads receive the profile and `experimentalApi`.
  Full access retains `danger-full-access` and `never`. Plan and read-only
  sessions receive no extra roots. One-off Codex grants expire after the turn.
- Antigravity starts default interactive turns with `agy acp --sandbox` and
  selects [Auto](https://antigravity.google/docs/ide/extensions/acp/) when the
  session offers it. Antigravity decides which commands and edits it can run.
  Remaining requests reach Marlin. If Auto is unavailable the guest keeps
  asking. Plan, child, full-access and explicit deny policies skip this
  selection. Full access continues to answer through Marlin.
- When Antigravity or Muse asks to read a single uploaded image, Marlin can
  answer once if the file belongs to an input or steering message in this
  session. The private directory, regular file and SHA-256 digest must match.
  A changed file, a symlink, an ambiguous request or an upload from a different
  session gets the usual approval policy. Other guest read policies still apply.

### Git metadata in default mode

For Codex and Claude Code, Marlin derives a sandbox write root from the
checkout’s real `.git` directory. A linked checkout must have a matching
backlink in the main repository. An arbitrary pointer or symlink cannot add
a write root. Marlin keeps `config`, `config.worktree`, their lock files,
`hooks`, `info` and `modules` read-only under that root. An explicit saved grant
for the whole directory or an ancestor takes precedence over these defaults.
Vendor restrictions still apply.

This allows Git to update objects, refs, the index and fetch state. It also
allows changes to history and refs. The sandbox cannot distinguish a routine
commit from a destructive local Git operation. A custom hooks directory in
the working tree has the permissions of that directory. The destination of a
new worktree needs its own write access if outside the sandbox. Claude Code
can still ask to create a worktree even when the destination is writable.

These are filesystem scopes, not a policy against every external effect a
program can cause. Networking stays available as before (Claude uses its own
proxy with all hosts permitted, local binding and Unix sockets; Codex has
network access enabled). Managed vendor restrictions still take precedence.
No vendor settings file or dependency pin is changed.

## Product contract

Marlin approves capabilities, not command prefixes. Every tool call continues
through the existing daemon approval gate, but the request describes the
operation and scope being granted. A grant is either for one operation or the
current session. Owner-selected project write roots are durable; there are no
durable global command-prefix grants.

The terminal approval card shows the guest's reason above the action and
the existing yes/no keys. If the reason is blank, it uses a Bash description
or Antigravity's tool summary when available. The client decodes the complete
request before limiting the reason and action previews to 1 KiB each. An
ellipsis marks clipping. The preview has no effect on the approval decision.

The initial capability vocabulary is deliberately small:

| Capability | Default | Example scope |
|---|---|---|
| `fs.read` | allow | workspace or ordinary external path |
| `fs.read_protected` | deny, explicit escalation | protected path outside the workspace |
| `fs.write_workspace` | allow when sandbox verified | canonical session cwd |
| `fs.write_outside` | ask | one external root |
| `process.exec` | allow when sandbox verified | one sandboxed shell call |
| `network.fetch` | allow for the built-in GET tool | one URL/host |
| `env.secret` | deny | one named environment variable |

For native sessions, `--yolo` bypasses approval prompts while protected-path,
secret-environment and sandbox boundaries remain enforced. Guest full access
uses the vendor's separate bypass mode described above.

Capability permissions are enabled by default (`MARLIN_PERMISSIONS=0` opts
out until TOML config lands). Default-on is safe ahead of the full exit
matrix because every enforcement-affecting surface is canary-gated and fails
closed: on a platform whose sandbox did not prove itself at daemon startup,
behavior is byte-identical to legacy ask (the e2e suite pins this). The
outstanding exit items — rich escalation grants and symlink-safe direct-tool
enforcement — are UX and direct-tool gaps that the flag neither fixes nor
worsens; direct tools keep their legacy policy either way.
Secret-environment isolation is a daemon boundary and remains active
independently of this flag.

`/permissions full|default` changes the live approval gate and persists the
session mode across tab switches and daemon restarts. A vendor process keeps
the sandbox it started with until its next turn. Other sessions keep their own
mode. Full access remains opt-in.

### Permission history

Each actual mode change writes a local `permission_changes` row in the same
transaction as the session update. `old_mode` and `new_mode` use `default`
and `auto` (Full Permissions). The model is captured at the time of the
change. A pending request contributes its approval ID, call ID and tool.
The log contains no prompt or arguments. `last_seq` anchors the change in
the transcript even after the bounded attention log expires. A null approval
ID means no approval was parked. History starts when the updated daemon runs.

```sql
SELECT datetime(at_ms / 1000, 'unixepoch') AS utc, model, old_mode, new_mode,
       tool, approval_id, session_id, last_seq
FROM permission_changes
ORDER BY id DESC LIMIT 50;
```

### Saved project write roots

Use the existing command; paths are resolved on the daemon host, including
`~` over a remote connection:

```text
/permissions allow ~/Library/Caches/go-build
/permissions allow ../my-project-worktrees
/permissions list
/permissions revoke ~/Library/Caches/go-build
/permissions clear
```

`allow` requires an existing directory and records its canonical path in the
owner's store, outside the repository. It grants that directory and its
contents, not every path mentioned by a shell command. Review the directory:
a cache shared across projects becomes writable by sessions in this project.
Credential roots and their ancestors are refused. A later symlink substitution
invalidates the grant instead of silently changing its target.

Grants apply to new turns and new sessions in the same checkout, survive daemon
restart, and follow a linked worktree only when the main checkout's own Git
metadata has a matching backlink. A forged `.git` pointer cannot inherit another
project's grants. Similarly named sibling projects remain independent. Revocation
and clear affect subsequent turns; an already running guest keeps the sandbox
it started with. Native file tools check the declared target before approval;
Bash uses the verified Seatbelt/Landlock write roots. A native platform without
a verified sandbox keeps its approval fallback.

Saving grants does not select full access or change the current session's mode.
If it is already in full access, use `/permissions default` to return to the
bounded policy. Grants are exposed only as owner commands, never model tools.
The existing `kv` store holds the record; no schema migration is needed.

`/sandbox on|off` toggles the shell sandbox per session; the config flag only
seeds each session's default. Off means prompts return AND approved shell
calls run unwrapped — the two travel together so "off" is never silent yolo.
The toggle is client-initiated only (the model has no path to it), is
rejected mid-turn, refuses to enable without a verified backend, and is
in-memory: a daemon restart returns the
session to the configured default. The daemon probes the sandbox at every
startup regardless of the flag so a later toggle-on needs no re-probe; the
TUI shows the effective state (sandboxed / sandbox off / no sandbox) at the
far right of the status line, alongside the DNS-blocklist indicator.

The exact canonical launch directory is the authority boundary. With a verified
platform sandbox, file operations and shell commands inside it run without
per-call approval. This includes destructive operations and repo-local secrets:
without M4.5 snapshots, `rm -rf` inside the workspace is allowed and is not
Marlin-undoable. Snapshotting later adds recovery; it is not what grants write
authority.

If sandbox verification fails or the platform has no adapter, shell calls keep
the legacy ask behavior. Marlin never claims sandboxed yolo based solely on
path classification in userspace.

## Secret boundary

The daemon owns provider credentials. Tool subprocesses do not inherit known
credential variables or variables matching the configured secret-name policy.
The built-in baseline strips provider keys plus `*_API_KEY`, `*_TOKEN`,
`*_SECRET`, and `AWS_*`; ordinary process context such as `PATH`, `HOME`, and
locale remains available.

Tool output is redacted before it becomes an immutable block. First ship exact
known-value redaction for credentials loaded by the daemon; add conservative,
configurable secret-shape detection separately so false positives are visible
and reversible before persistence.

Protected paths are enforced in the tool/sandbox layer, never only described
in the system prompt. Outside the selected workspace, the starter policy covers
Marlin's credentials file, `.env*`, private-key material, SSH/AWS credentials,
and browser credential stores. Inside the workspace, the user's directory
selection is authoritative—including repo-local `.env` and key files. Direct
file tools return a typed refusal for protected external paths. Symlink
resolution is part of enforcement.

The platform sandbox enforces the subset of this policy expressible as path
roots: sandboxed shells cannot read `~/.ssh`, `~/.aws`, `~/.gnupg`, or the
Marlin credentials file (kernel-denied via symlink-resolved profile
parameters, verified by the startup canary). Basename-shaped rules (`.env*`,
`*.pem`, key files at arbitrary locations) are not kernel-denied to shells;
they remain direct-tool enforcement plus a candidate for later hardening. A
workspace selected inside a protected root cannot receive both its write
grant and the read denial; sandboxed execution refuses it with a typed error
rather than running half-enforced.

## Approval and grant behavior

An approval request carries:

- capability and human-readable action;
- concrete scope (path/root/host where applicable);
- why the call crossed the current policy;
- original tool and arguments for inspection;
- allowed decisions: deny, allow once, or allow for this session.

Session grants live in daemon session state and are reconstructable from
durable approval blocks after `/reboot --build`. A broader request never
silently reuses a narrower grant. Interrupt, kill, and shutdown deny a pending
request exactly as they do today.

Command-prefix allowlists are intentionally excluded. `git status` and
`git push --force` sharing a prefix is evidence that strings are the wrong
security boundary.

## Shell sandbox contract

The baseline shell sandbox permits ordinary reads, writes within the canonical
session cwd and a Marlin-owned temporary location, process execution, and
network access. It denies writes outside the workspace and reads of the
protected credential roots. The write boundary also covers implicit paths
selected by subprocesses, including toolchain caches, package stores, config
files, and temporary directories. Sandboxed tools receive a private writable
`TMPDIR` below the host temporary root; they do not receive write access to the
entire shared `/tmp`. Marlin points `XDG_CACHE_HOME` at a `cache` subdirectory
of that private root, covering toolchains that follow the XDG convention
without introducing persistent workspace-cache semantics. Agents should use
`$TMPDIR` for other disposable state and keep deliberately persistent caches
in the workspace rather than treating an outside-write denial as a build
failure. Network isolation is a later hardening decision; M3.5 must state
clearly that allowed shell commands can still exfiltrate workspace data.

Use Seatbelt on macOS and Landlock on Linux, with seccomp added only for a
specific syscall threat model. `sandbox-exec` and its SBPL language are
deprecated/private interfaces, so the macOS adapter must self-test at runtime:
prove that an inside write succeeds, a sibling write fails, and protected
reads fail before enabling automatic shell execution. Two SBPL facts the
canary pins down because no public documentation guarantees them: `subpath`
parameters match only fully symlink-resolved paths, and rule conflicts
resolve last-match-wins (the protected-read denial must follow the broad
read allow). Repeat this in CI against supported macOS releases (the canary
runs as a macOS-gated unit test). If a platform sandbox is unavailable or its
probe fails, never claim enforcement and never promote shell calls to
automatic execution; retain the legacy per-call approval fallback.

A sandbox denial is data, not a crash. The tool result identifies the blocked
capability and scope so the model can re-plan or request escalation. A granted
escalation reruns the call with only that capability added.

## Network blocklists

Networking remains allow-by-default. Marlin-owned network tools may subscribe
to hostname blocklists as defense in depth; this is not presented as
an exfiltration boundary. The built-in `fetch` tool enforces the policy before
each connection and redirect. The `bash` boundary also performs a conservative
shell-aware preflight for literal destinations supplied to common network
commands (`curl`, `wget`, HTTPie, Git, SSH/SCP, rsync, netcat, and related
tools), and refuses the entire shell command when one matches.

Shell preflight is best-effort screening rather than enforcement. Variables,
string construction, aliases, scripts, interpreters, subprocess redirects,
direct IP connections, custom DNS, DNS-over-HTTPS, and unrecognized programs
can bypass it. Arbitrary subprocess sockets remain outside complete coverage
until a proxy or platform network filter exists. The TUI therefore describes
coverage as `fetch enforced · shell literals screened`.

The primary configuration is:

```toml
[network]
blocklists = "hagezi-tif-mini"
allow = "false-positive.example"
deny = "local-deny.example"
```

Each value accepts a comma-separated set. `MARLIN_NETWORK_BLOCKLISTS`,
`MARLIN_NETWORK_ALLOW`, and `MARLIN_NETWORK_DENY` are final environment
overrides for temporary or automated runs.

On first startup, Marlin atomically creates `~/.config/marlin/config.toml` when
it does not exist and selects `hagezi-tif-mini`. Existing config files are never
rewritten, including existing files without a network section. Keeping the
generated entry, changing it, or removing it is the user's explicit policy.

The daemon loads and refreshes configured feeds at startup. The TUI handshake
reports whether policy was configured separately from whether rules loaded,
shows compact DNS-block (`⊘`) and sandbox (`⛨`) status glyphs for native
sessions, and emits a short startup notice. Guest sessions omit both glyphs. A load failure is fail-open
and is reported differently from an unconfigured policy.

Runtime controls are session-scoped and in-memory:

```text
/network status
/network on
/network off
```

New and rehydrated sessions default to filtering on whenever at least one
blocking rule loaded. Child tasks inherit their parent's setting. `/network
off` bypasses the policy for that session without unloading the daemon-global
index; `/network on` is rejected when no rules loaded. Changes to subscribed
lists or explicit allow/deny rules still require a config edit and daemon
reboot.

Precedence is explicit deny, explicit allow, subscribed blocklist, then the
default allow. Rules apply to a domain and its subdomains. Every redirect from
the built-in `fetch` tool is checked before Marlin connects to the next host;
a blocked result is a normal failed tool result that names the URL, matching
domain, and source list. A matching Bash preflight names the recognized program
and host and states that the shell command was not run. No connection is made
by the guarded operation, there is no approval prompt or automatic bypass, and
the model may re-plan. A user can add an explicit allow and reboot, or
deliberately disable filtering for the session and retry.

The starter catalog contains the security-only HaGeZi Threat Intelligence
Feeds mini list (GPL-3.0; malware, phishing, scams, spam, cryptojacking, and
command-and-control domains). It is selected in newly generated config,
refreshed at most every 12 hours on daemon startup, cached under the user's
cache directory, and falls back to the last-known-good copy. If no copy is
available, refresh failure is visible
in daemon logs and networking fails open. Marlin intentionally does not ship
ad/tracker lists in the security preset.

## Implementation slices

1. **Secret environment:** central subprocess environment builder, known-name
   scrubbing, and tests proving provider keys cannot reach `bash` or helper
   subprocesses.
2. **Capability contract:** typed capability/scope/risk structures, path
   canonicalization, protected-path policy, and policy unit tests.
3. **Rich approvals:** protocol and block schema for capability requests,
   allow-once/session decisions, in-memory grants, reboot reconstruction, and
   TUI cards.
4. **Direct-tool enforcement:** read/write/edit/grep/glob/fetch classification,
   symlink-safe protected paths, and outside-write escalation.
5. **Shell sandbox:** macOS and Linux adapters, structured denial reporting,
   narrow rerun after escalation, and unavailable-platform fallback.
6. **Capture redaction:** exact known-value scrub before blob/block persistence,
   followed by optional secret-shape rules.
7. **Rollout:** adversarial fixtures, flag-off/legacy equivalence, opt-in daily
   use, then decide which capability defaults can replace per-tool prompts.

## Exit criterion

`bash -c env` cannot reveal provider credentials; protected files cannot be
read through direct paths or symlinks without explicit escalation; an outside
write is blocked by the kernel sandbox; approval cards identify the exact
capability and scope; allow-once and allow-session survive the expected
lifecycle; and disabling capability mode reproduces the existing approval
transcript.
