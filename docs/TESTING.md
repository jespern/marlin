# Testing marlin

marlin's bar: **`zig build test && zig build e2e` green is the definition of
"works"** — a successful manual run is anecdote, not evidence. Features land
with their tests in the same commit. Expect more test code than core code;
that is intended, not accidental.

Run `scripts/install-git-hooks.sh` once after cloning. The repo-owned
pre-commit hook checks the complete staged snapshot with Zig's canonical
formatter, and the pre-push hook runs the same whole-tree `fmt-check` gate as
CI. Use `zig build fmt` during implementation to format all Zig source and
`build.zig`.

## The pyramid

| Layer | Command | What it proves | Network | When it runs |
|---|---|---|---|---|
| 0. Format | `zig build fmt-check` | Zig source matches the canonical formatter | none | every commit |
| 1. Unit | `zig build test` | each module's logic, in a sibling `<name>_test.zig` | none | every save |
| 1b. Web UI | `zig build web-test` | modular web UI protocol, markdown/XSS, shell formatting, SGR, storage, and DOM integration (`src/client/webui/test/*.test.js` via `node --test`, zero npm deps) | none | web UI changes / pre-release |
| 2. Fixture | `zig build test` (same step) | real recorded provider streams still parse | none | every save |
| 3. e2e | `zig build e2e` | the REAL binary against a scripted fake provider | localhost only | every commit |
| 3b. Real-TTY | `zig build tty-test` | the REAL interactive TUI inside a real POSIX PTY rendered via `libghostty-vt` against `marlin-fakeprov` (supports `-- --filter <name>`) | localhost only | every commit |
| 3c. Lifecycle fuzzing | `zig build fuzz` | random session operations, process exit and recovery against an isolated daemon | Unix socket only | on demand |
| 3d. Live turn fuzzing | `zig build fuzz-live` | random steering, approvals, reconnections and shell handovers | localhost only | on demand |
| 3e. Working-day soak | `zig build soak` | repeated turns, process exit and daemon resources on one store | localhost only | six cycles per history mode in CI, longer runs on demand |
| 3f. [Frame latency](#terminal-performance) | `zig build bench` | startup, terminal interaction, idle CPU, memory and binary size | isolated daemon and local pipe | 20 samples per route in CI |
| 3g. Daily drive | `zig build daily` | randomized terminal interactions over many tabs with daemon handovers | Unix socket only | shorter run in CI |
| 3h. Encrypted reconnect | `zig build ssh-test` | system OpenSSH and a disposable peer, real remote client and separate observer | local only after Go module download | every commit |
| 4. Smoke | `zig build smoke` | live provider behavior hasn't drifted | real OpenRouter (~1¢) | nightly / manual |

**No mocks inside marlin — ever.** The binary under e2e test is the same one
users run; what we fake is the network peer (the fake provider), never an
internal component. If something can't be tested without an internal mock,
that's an architecture smell to fix, not a mock to write.

## Layer 1 — unit tests

Tests live in a sibling file, `foo_test.zig` next to `foo.zig`, never inline
in the source. A source file is for reading end to end; its test file reads
as the spec. Zig has no friend access, so anything a test reaches into is
`pub` in the source — internal modules already treat `pub` as "reachable
from a sibling", so that promises nothing new. Each test file starts with
`test { std.testing.refAllDecls(foo); }` so every declaration in the module
is compiled. Shared fixtures go in `src/testing/`. Every test file is forced
through the compiler by the import block at the bottom of `src/main.zig` —
when you add one, add it there or its tests silently never run.

New tests always go in the sibling `*_test.zig` file.

**The bug rule: every bug found at a higher layer gets reproduced as a test at
the LOWEST layer that can express it** — a protocol bug becomes a unit test on
proto.zig, not another e2e scenario. e2e catches regressions; unit tests
explain them.

## Layer 2 — fixture tests (recorded reality)

`src/testing/fixture_tests.zig` replays real captured SSE streams through the
parser pipeline at pathological chunk sizes (1 byte, primes, huge).

Recording a new fixture:

```bash
export OPENROUTER_API_KEY=...
scripts/record-fixture.sh <name> [model]     # → src/testing/fixtures/sse/<name>.sse
```

Review the capture (no secrets — generation IDs are fine), commit it, add a
replay test asserting the semantic content (text, calls, usage). When a
provider changes their stream format: re-record, watch what breaks, fix, keep
BOTH fixtures (old format + new) — providers roll back too.

Wanted-but-not-yet-recorded: mid-stream disconnect, 429 with Retry-After, and
real reasoning deltas (o-series / Claude via OpenRouter). Parallel tool calls
are covered synthetically and by the full-binary e2e batch scenario.

Guest adapters are tested at their process boundary in `guest/*_test.zig`
and provider adapter tests: executable fixture peers validate argv and JSONL
in both directions. Guest launch regressions in `loop_test.zig` distinguish a
missing or non-directory cwd from a missing executable for both backends;
an unavailable cwd reports the path and `/cwd` recovery instructions. The Codex fixture
covers initialize/account checks, durable `thread/resume`, item-to-block
projection, approval responses, token usage, and secret-environment scrubbing.
The resume peer returns a 65 MiB history if the client forgets `excludeTurns`.
Both normal turns and `/compact` must resume without requesting history.
Separate cases distinguish a missing thread from a rejected resume option.
The provider-error and idle-recap scenarios verify local failure summaries
and model-generated success summaries, respectively, including cache hits.

To verify a Codex upgrade offline, use a temporary `CODEX_HOME` and a local
Responses API fixture. Put distinct markers in an earlier user message and
assistant reply, restart the app-server, resume the same ID with
`excludeTurns`, then send a new marker. Check that the provider receives all
three in its next request. With Codex 0.177.3 this passed. In a separate
65-turn synthetic history the resume reply shrank from 68,184,912 to 2,328
bytes and `thread/turns/list` still returned all 65 turns.

## Layer 3 — e2e scenarios

```bash
zig build e2e                # all scenarios
```

For an interactive deterministic model, start the bundled fake server in one
terminal:

```bash
zig build fake-model
```

Then select `/model local/testing` in Marlin. No API key or endpoint variable
is required. The default script accepts any request, returns a stable response,
and repeats until interrupted. Pass a scenario to drive a specific sequence:

```bash
zig build fake-model -- src/testing/scenarios/02_tool_roundtrip.json
```

Scenarios live in `src/testing/scenarios/`. Provider-backed scenarios use
the same JSON file in two programs.

- **marlin-fakeprov** (`src/testing/fake_provider_main.zig`) serves `steps`:
  for request N it validates the request body against `expect_contains` (so we
  assert what marlin SENDS — both directions are under test), then replays the
  scripted SSE events or an HTTP error. With `expect_disconnect`, the provider
  waits for the client to close the connection before accepting the next
  request. TTY scenario 06 checks this for both Ctrl+Enter and Ctrl+C.
- **e2e-runner** (`src/testing/e2e_runner.zig`) reads `check`: spawns the fake
  provider, then the real marlin binary with an isolated `XDG_STATE_HOME` temp
  dir and private dynamic endpoint overrides, then selects `local/testing` for
  provider-neutral scenarios. It asserts exit code, stdout/stderr substrings or
  exact `stdout_equals` / `stderr_equals` goldens, and — marlin's superpower —
  **the block log in the SQLite store** (`db_kinds`: the exact ordered list of
  block kinds the run must have persisted). The append-only store means every
  e2e test can verify the full causal history, not just the final output.

OpenRouter-only behavior keeps using `openrouter/test/model`; this prevents
generic scenarios from accidentally inheriting provider features such as
server-side web search.

Adding a scenario: copy an existing file, keep the naming convention
(`NN_short_name.json` — they run in sorted order), cover exactly one behavior
per scenario. If the fake provider needs a new capability (delays, dropped
connections, malformed chunks), extend `Step` in fake_provider_main.zig —
it's ~200 lines on purpose.

Current coverage: basic completion, tool round-trip (fragmented args),
--continue across invocations, provider 500 → system_note + exit 1, oversized
tool output → blob + inline elision, concurrent safe tool batches with
provider-order transcript reconstruction, and reasoning-only terminal responses
that either recover on the bounded retry or become a visible error without an
empty `assistant_msg`. A configured-provider scenario loads `[providers.acme]`,
supplies its named credential, and crosses the same real OpenAI-compatible
HTTP/SSE boundary through a dynamic test-only URL override.

The runner is fail-bounded as well as hermetic. Each Marlin invocation has a
30-second wall-clock deadline; timeout terminates its complete process group.
Per-scenario daemons inherit that group in tests, fake providers never inherit
the runner's output pipes, and every exit path terminates/reaps the provider
before attempting daemon shutdown. Unit coverage deliberately cancels a shell
whose grandchild ignores SIGTERM and proves the grandchild is gone, preventing
a failed test from keeping `tee` (or an agent turn) alive indefinitely.

Destructive process fixtures register independent PID-file cleanup before
spawning, so assertion failures and early returns still remove their children.
Their termination-resistant loops also expire after 30 seconds if the test
runner is killed before its defers can run. The escaped-process-group test
requires `ps` access and skips before spawning when a sandbox denies it; the
independent failure-cleanup regression still runs without that access.

To inspect leftovers from older versions of that fixture, run
`python3 scripts/cleanup_process_tests.py` in a terminal with process access.
Add `--apply` to remove them. The script accepts only orphaned, same-user
process-group leaders with the exact old fixture command, revalidates their
start time and group membership before signaling, and checks for survivors.

Compaction regressions live at the lowest expressive layers: context unit
tests prove range edges cannot bisect a calls-first parallel turn and legacy
orphan results are omitted; TUI tests prove summaries/file contents never enter
scrollback or editor history; provider-error tests prove gateway envelopes are
reduced to a bounded actionable note.

### Daemon shutdown and lifecycle fuzzing

`MARLIN_E2E_FILTER=61_shutdown zig build e2e` starts the daemon as a direct
child. It checks the exit code and removal of the socket after the shutdown
reply or SIGTERM, then reopens the same store. Cases cover an empty daemon,
an idle session, an attached client and a parked `wait_for_session` call.
The runner waits for the daemon's ready byte before connecting.

```sh
zig build fuzz              # 100 cases starting at a random seed
zig build fuzz -- 1 2000    # seeds 1 through 2000
zig build fuzz -- 3 1       # replay one case
```

Each seed gets a private directory and one to eight sessions. The runner
performs 32 operations including renaming, archiving, restoring, toggling
plan mode, listing sessions and connecting and dropping subscribers and
watchers. It may leave questions and agent waits pending. It stops its own
daemon via the protocol, SIGTERM or SIGKILL, restarts it and checks session
IDs, titles, archive flags and plan mode against the expected values. Only
the forced crash may leave a stale socket.

Both fuzz commands use private daemons and need no credentials or external
network. Failures print a replay command. The seed reproduces the action
sequence on the same revision and toolchain. Thread scheduling and generated
IDs can vary. Reduce a failing case to a fixed regression before changing
the implementation.

### Live turns and shell handovers

```sh
zig build fuzz-live             # 100 cases starting at a random seed
zig build fuzz-live -- 1 500    # seeds 1 through 500
zig build fuzz-live -- 1 1      # replay the case included in zig build e2e
```

Each case starts a real shell and a separate native turn against the
[scripted provider](../src/testing/scenarios/62_live_turn.json). The provider
sends a complete line so Marlin flushes the text, then waits on a pipe.
The runner queues two to six inputs, retracts one and checks the pending
list after every edit. Some seeds attach another client mid-stream to
check the text and queue it receives.

The runner releases the stream, disconnects at the approval prompt and
verifies the same pending approval and queue on reconnect. It repeats
the edits, uses the shell while approval is pending and optionally
detaches and reattaches at a new width. The first approval reply must
win over a conflicting reply. The tool must append exactly one marker
if granted and leave no file if denied. This uses the e2e suite's
legacy approval mode.

Once the turn is idle, the runner requests a daemon handover. It checks
the shell screen and a shell variable, then reads the successor's transcript
to check the prompt, retained inputs in order, approval, tool call, result
and final answer. Both daemon process groups must exit at shutdown.
The full randomized run is opt-in because it starts a provider, shell
and two daemon processes per seed.

Automated providers bind an exclusive loopback port chosen by the OS.
The fixed case verifies that another listener cannot share the same port.
Protocol waits for an expected message, pending approval, session state or
handover use a five-second deadline. Unrelated messages do not reset it.

### Working-day soak

```sh
zig build soak                       # 100 cycles, handover every 10, seed 1
zig build soak -- 6 2 1              # short CI regression
zig build soak -- 1000 25 1          # 40 handovers in one workspace
zig build soak -- 1000 1001 1 growing  # one conversation, no handovers
zig build soak -- 1000 1001 1 fixed    # fresh conversation per turn
```

Arguments are the cycle count, handover interval, initial seed and history
mode. The first two must be positive. Each cycle advances the seed by one.
Replay failures from the start of the run so they have the same history.

The [runner](../src/testing/live_fuzz.zig) repeats the live scenario on the
same store and shell tab. The default `growing` mode reuses one conversation.
In `fixed` mode the runner archives each conversation after sampling and
opens a new one on the next cycle. Both runs accumulate durable logs. The
fixed quantity is the prior conversation history loaded by each turn.
Keep the seed range identical and set the handover interval above the
cycle count to compare memory without restarting either daemon.

Each cycle opens a fresh shell.
The terminal reports active presence so idle measurements exclude background
phone notification helpers. The runner verifies the new transcript entries,
closes the shell and checks its process actually exited, including when a
handover changed its parent. It also waits for each predecessor to exit.

Each row records the cycle, daemon generation, whether a handover occurred,
elapsed milliseconds, resident memory in KiB, open file descriptors and
remaining direct children. The final two columns, `context_rows` and
`context_bytes`, count prior blocks and their serialized body bytes loaded
for the first provider request. The runner matches diagnostics to the
replayed turn ID. It requires both counters to be zero for a fresh
conversation and positive for subsequent turns in a growing conversation.
Missing counters fail the check.

The sample is taken after replay with one client still attached. Elapsed
time includes diagnostics and, in fixed mode, archiving. A leftover child,
an unexpected restart or more descriptors than on the previous fresh
successor fails the run. Compare memory separately for active and freshly
restarted daemons. The runner reports memory without a pass/fail ceiling.

The [resource probes](../src/testing/soak.zig) use macOS process information
and kqueue, or Linux procfs and pidfds. Missing measurements fail explicitly.
The workload uses a scripted native provider and local sockets. Guest CLI
and SSH sessions need separate coverage.

## Layer 4 — live smoke

```bash
export OPENROUTER_API_KEY=...
zig build smoke              # skips (exit 0) when the key is unset
```

Four checks against a cheap real model: completion, tool round trip,
--continue recall. Catches the category fixtures can't: live provider drift.
CI runs it nightly and on manual dispatch, never on PRs. Without the
`OPENROUTER_API_KEY` repository secret the job skips with a visible warning
rather than failing; set the secret to arm it.

## Release preflight

Before tagging, dispatch `release.yml` on the candidate commit with the
`version` input (for example `v0.1.5`). It runs the macOS/Linux checks and
builds, executes, and packages all four release binaries. Manual runs upload
artifacts but cannot publish a release or update Homebrew. After CI and this
preflight pass, tag that same commit and push the tag to publish the release,
verify the public installer, and update the Homebrew tap.

## CI

The [CI workflow](../.github/workflows/ci.yml) runs format, installer,
unit/fixture, e2e and real-TTY checks on macOS and Linux for pushes to
`main` and pull requests. Linux also checks the release configuration and
reboot convergence. Smoke runs separately on schedule or manual dispatch.
See the [daily-driver baseline](HEALTH.md) for measured performance,
client compatibility checks and gaps in coverage.

## Reboot and crash recovery

`zig build converge` runs the [same two-turn fixture](../src/testing/reboot_convergence.sh)
twice, restarting between turns by coordinated reboot in one run and by
SIGKILL in the other. It runs with a clean environment and checks the
block log, session metadata and a second paused session's draft, tab order
and ordered inputs. Both legs must retain the seeded values.

### Proposed wider recovery coverage

The following matrix and canonical state dump are design goals. The current
convergence test compares the fields described above.

1. **Oracle: canonical state dump.** `marlin dump-state` (hidden subcommand
   or runner-side) serializes everything the daemon considers durable truth
   — sessions, block logs, blob hashes, pending approvals, session state
   machines — as canonical JSON, ids/timestamps normalized. Every reboot
   test is then: `dump → reboot → dump → diff == ∅`, modulo an explicit
   allowlist (the reboot's own system_note; in-flight turn demoted to
   resumable). No per-scenario assertions; the diff catches categories
   nobody thought to assert.
2. **Matrix, not authorship.** Dimensions: turn state (idle / mid-stream /
   mid-tool / awaiting-approval) × session count/mix × background bash task
   (y/n) × reboot flavor (`/reboot` / `/reboot!` / `kill -9`+restart) ×
   store (fresh / needs-migration fixture) × UI snapshot (valid / corrupt /
   missing). The runner iterates the product; `delay_ms_between_events`
   freezes mid-stream/mid-tool states deterministically.
3. **Convergence family (the load-bearing test; `zig build converge`, run
   in CI's Linux leg).** Identical scripted
   setup; branch A `/reboot`, branch B `kill -9` at the equivalent moment;
   both restart, both dump. Dumps must be identical modulo the specified
   quiesce delta (`/reboot` may contain one more finalized block — that
   difference is pinned, not tolerated). Divergence means crash recovery
   broke or reboot does secret cleanup crashes won't get.
4. **Hand-authored scenarios only for non-matrix adversaries:** `--build`
   fails mid-compile (old daemon must keep running), candidate passes build
   but fails `--version` sanity exec, unparseable UI snapshot (default
   layout, same session), migration fails halfway (store untouched or
   cleanly rolled back), stale client vs new daemon (handshake rejects
   cleanly). One behavior per file, as usual.

Bug rule applies: matrix-found divergences get reproduced at the lowest
layer that expresses them (store recovery → store.zig unit test), never
enshrined as another e2e.

## Rules going into M1 (daemon + protocol)

1. **Every protocol message type ships with a golden transcript test** —
   recorded NDJSON exchanges replayed against the daemon, asserting responses
   byte-for-byte (modulo ids/timestamps, which get normalized).
2. The e2e runner grows a daemon mode: spawn `marlin daemon`, drive it with a
   scripted protocol client over the socket, assert both the wire traffic and
   the resulting block log.
3. Concurrency bugs get deterministic reproductions: the fake provider's
   `delay_ms_between_events` exists precisely to freeze races into scenarios.
4. Unit-test time stays under ~5s and e2e under ~30s locally. When they
   outgrow that, split steps — never skip them.

Agent Skills coverage lives in `src/daemon/skills_test.zig` (YAML scalar forms,
metadata isolation, malformed input, symlink cycles, bundle boundaries, project
precedence and cwd isolation). Scenario `28_skill_invocation.json` exercises the
native catalog, model-driven activation, a bundled reference read, project-over-user
precedence, explicit slash activation, and persisted instructions across turns.

Skill-only marketplace coverage is in `src/daemon/plugins_test.zig`: real Git
fixtures exercise clone/install, namespaced lookup, atomic updates, rollback,
uninstall, and path/symlink/component rejection. `29_plugins.json` exercises the
CLI and daemon worker, then namespaced slash and model-driven activation through
a real provider roundtrip. TUI tests assert `/plugin` is routed to the installer
instead of becoming a user prompt. Completion coverage checks namespaced skill
selection, argument preservation, built-in precedence, and stale cwd isolation.
The plugin scenario also verifies opt-in catalog delivery, uninstall/reinstall
updates to an already attached client, and project skills after a cwd change.

Guest runtime limits are covered by config duration parsing, v13→v14 storage
migration, live watcher allowance changes and cancellation with the deadline off.
`30_guest_runtime.json` exercises query/set/reset and session isolation over the
real daemon protocol, including restoration after unloading a session.

Directory completion is covered by scenario `31_cwd_completion.json`: relative
and absolute paths, the daemon's isolated HOME, non-directory filtering, missing
paths, request correlation, and cwd changes. TUI tests exercise delayed replies,
stale query/session/cwd rejection, and Tab/arrow navigation over protocol results.

Pause/resume coverage uses real socket clients and isolated daemon restarts in
`32_pause_round` through `43_pause_child`: queued screenshots, reconnect/replay,
forced shell interruption, pending approvals/questions, manual versus reboot
intent, kill-9 during suspension, requester disconnect, natural completion races,
Claude/Codex process teardown and vendor-session resume, three cycles across four
concurrent sessions, and parent/child coordination.
`42` parks each shell tool behind a per-cycle file gate until the pause is
acknowledged. `43` uses the fake provider's optional `gate` field: it creates
`<gate>.ready` after receiving the child request and waits for `<gate>.release`
before responding (bounded to 30 seconds). These scenarios do not depend on
short sleeps or catching ephemeral stream deltas. The guest peers in
`fixtures/pause/` replace only external vendor processes. `44`–`48` exercise
expired authentication via Claude results/envelopes/stderr and Codex stream/RPC
errors, requiring actionable login instructions and exactly one guest invocation.
Store tests cover atomic queued-input draining and attachment GC pins. TUI tests
cover commands, draft preservation, pause metadata, and login-required alerts.
Use `MARLIN_E2E_FILTER=pause zig build e2e` or
`MARLIN_E2E_FILTER=guest_ zig build e2e` for focused iteration; the unfiltered suite
remains the required final check.

Scrollback rendering tests compare visible terminal cells while guest activity
appears/disappears, streamed output finalizes, the composer/plan changes height,
and turns settle. A separate wire-event test fills the bounded history window,
keeps its first blocks intact under new output, and checks forward paging.

Scenario `49_session_restore` checks full-access grants from creation and live
updates, unloaded listings, two daemon restarts, durable revocation, an actual
write tool after restart, and prompt history when replay contains only the
final answer. Store tests cover v14 migration and a 200-prompt history beyond
a large output tail. Client tests cover history retention and late reply routing.

Scenario `50_codex_question` substitutes an external app-server peer which parses
the generated MCP TOML and launches the real `cc_approve` process. It checks
question delivery and exact selected/free-text answer round trips, picker replay
after reconnect, fresh/resumed threads, and default/full-access modes. The fixture
uses the system Python 3 standard library. Provider tests also cover command-path escaping
and retain bridge-free account model discovery.

Project-permission coverage: `project_permissions_test.zig` exercises persisted
roots through a reopened store and new sessions, nested checkouts, verified
linked-worktree backlinks, forged gitdir pointers, protected ancestors, symlink
substitution and revocation. Scenario `51_project_permissions` uses the actual
daemon protocol across two reboots, and checks sibling isolation and protected
root refusal. The native Seatbelt test proves a declared cache write succeeds
while a sibling write and protected read fail. Codex fixture peers assert fresh
and resumed named-profile configuration, the required capability, and exclusion
from full-access/plan/read-only modes. Claude's argv tests retain its permission
bridge; its sandbox policy is supplied as invocation-local JSON.

Default permissions checks on macOS, 2026-12-15. In disposable repositories,
Codex 0.177.3 sandboxed fetch, stage, commit and worktree add/remove succeeded.
Claude Code 2.1.337 used a loopback fake Messages endpoint and isolated HOME.
Stage, commit and fetch succeeded in both main and linked checkouts. Creating
a new worktree failed on writes under `.git/worktrees`, including with an
explicit path grant. Both sandboxes blocked writes to config and hooks.
Antigravity 1.5.25 advertised and accepted Auto via ACP with `--sandbox`.
No model prompt was sent to Antigravity. Its fixture covers fresh and resumed
sessions, mode fallback, an actual materialized image and a neighboring path.

Offline manual evidence on 2026-11-23: installed Codex 0.169.0 accepted the named
profile over app-server and its real sandbox allowed Git/cache writes while
blocking a sibling write and a synthetic protected-root read. Claude Code
2.1.314 ran a synthetic Python script against a loopback-only fake Messages API
with an isolated HOME and synthetic
API key: external guide read and declared cache write succeeded; an undeclared
write and a synthetic protected-root read hidden inside the script failed.
These probes made no external inference request and used no real account or
vendor credential.

### Additional daily-driver checks

`zig build daily` runs 2,000 steps over 250 tabs and three daemon
handovers in one PTY. Each step pairs an interaction with a tab switch.
It visits every tab before taking a random walk. The driver seeds a
disposable SQLite store, checks transcript markers, drafts, paste, scrolling,
resize, the command picker and work tree, and verifies that the daemon PID
changes on each reboot. Reproduce CI with
`zig build daily -- --steps 300 --roots 100 --restarts 2 --seed 1`.
Repeat with the same parameters to replay a failure. The seed fixes the
input sequence. OS scheduling can still vary.

`zig build test` also compares 512 seeded editor interactions with forced
redraws. Two Ghostty terminals consume the emitted escape sequences.
The check compares graphemes, cell widths, styles and cursor state after
every step, including wrapping, Unicode edits and window size changes.

`zig build ssh-test` needs OpenSSH, ssh-keygen and Go 1.26 or newer.
Only this test builds the [SSH peer](../src/testing/sshpeer/main.go).
OpenSSH uses temporary keys, a pinned host and a private ProxyCommand
over pipes. The peer runs only the test binary's `_pipe` bridge. The
test drops the encrypted stream during a turn, holds the next login
until a second terminal sees completion, and checks the original draft,
reading position and result. This simulates the transport loss of a
sleeping laptop. It does not suspend the OS or contact a remote machine.

`zig build tty-test -- --filter 11_local` checks that the conversation
stays visible above a local command and an interactive shell, including
after reattachment. It runs `! make install` against an isolated Makefile
whose install target only prints markers and reads input. Switching tabs
during the command must preserve its output and the tab count. Local output
stays out of the session transcript. Scenario `15_panes` repeats the
command and focus checks in a split.

`zig build tty-test -- --filter 12_remote` runs the TUI with separate
local and remote stores. A test SSH executable starts the real Marlin
pipe transport. The test checks command routing, clipboard bytes,
shell switching, cross-host transcript search and reopening a named
workspace in a fresh process.

`zig build soak-guests -- 10` cycles the Claude Code, Codex and Antigravity
handover fixtures and the SSH reboot fixture. Each repetition uses isolated
state and a simulated SSH executable. The native soak exercises repeated
handovers in one store. `zig build fuzz-live -- 365 10` exercises simultaneous
approval viewers, conflicting decisions, reconnects and shell handovers.

Run `python3 scripts/bench-catalog.py zig-out/bin/marlin` after building.
The harness starts a private daemon, creates 1,000 sessions, restarts,
warms the catalog and compares stdout on 50 timed invocations. Adjust
`--roots` and `--samples` to change the workload.

### Terminal performance

```sh
zig build bench
zig build bench -- --roots 1000 --json /tmp/before.json
# After changing the code, on the same host
zig build bench -- --roots 1000 --baseline /tmp/before.json --json /tmp/after.json
zig build bench -- --rtt-ms 40 --samples 20
zig build bench -- --resume --roots 1000 --rtt-ms 40 --samples 20
zig build bench -- --check
```

The [driver](../scripts/bench_frames.py) uses standard-library Python and
the existing [real terminal harness](../src/testing/tty_harness.zig).
It starts private daemons with fresh home, config, database and socket
paths. Only the test runner depends on Python. No live accounts, network
hosts or model calls are needed.

The default run uses 250 root tabs, 10,000 blocks each in the first two
tabs, a 120×36 viewport, 50 samples per operation and a 1 s idle window.
The default attaches by explicit handle. With `--resume`, one explicit
warmup saves focus on the older tab, then bare launches must restore it.
Both routes verify the same tail and the same number of live sessions.
Version 2 reports include the launch mode and a separate readiness check.
Use the same runner on both binaries when comparing older builds.

Adjust `--roots`, `--blocks`, `--samples` and `--idle-ms`. Use a quiet
machine, the same optimization mode and the same workload for comparisons.
A saved baseline checks workload, OS family and architecture. The raw
report includes a binary digest, size, timings in nanoseconds, resident
memory, descriptor counts and child counts.

| Measurement | Start and observable endpoint | p95 target |
|---|---|---:|
| Startup | Launch to the daemon ready byte with a fresh store and warm OS caches | report |
| Attach | Launch a new client against the populated daemon until its requested transcript tail is visible | local <100 ms |
| Ready | From the same launch, press Ctrl+S as soon as the tail appears and wait for the full session count | report |
| Key | Write the last character of a draft until the full draft is visible | <8 ms |
| Tab | Alt+1 or Alt+2 until the other warm tab's tail is visible | <8 ms |
| Page | Page Up until the tail leaves the viewport and older text is visible | <8 ms |
| Picker | Ctrl+Shift+P until the navigator appears | <16 ms |
| Tree | Ctrl+S until the work tree shows the expected session count | <16 ms |
| Search | Enter on a prepared query until a matching snippet outside the initial replay is visible | local <50 ms |

The [probe](../src/testing/frames.zig) discards a startup, an attach per
route and one warm pair of interactions. It times observed terminal text,
including PTY and Ghostty processing. These numbers exclude physical pixel
presentation. The report uses nearest-rank percentiles. `--check` fails if
any targeted p95 reaches its limit. CI fails on functional errors and
uploads each OS's measurements. Shared runners have variable load, so
timing targets are opt-in. Repeat both builds before attributing a change.

The pipe route uses Marlin's remote client and real `_pipe` through a
local SSH stand-in. `--rtt-ms` adds half the requested delay each way
using an [event-driven relay](../scripts/bench_link.py). This includes
relay startup and excludes real SSH authentication, congestion and packet
loss. Attach and search wait on the transport. Cached tab switches and
local editing keep the same targets on both routes.

RSS is a live snapshot after the interactions. Idle CPU is cumulative
process time consumed during the final observation window, excluding the
bridge and runner. Linux clock ticks can round a small delta to zero.
Output chunks count PTY reads, which may split or combine frames and
include work finishing after the last key. Use [the soak](#working-day-soak)
for long-term growth and handover checks.
