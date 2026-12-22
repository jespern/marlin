# marlin architecture

Status: implemented and verified through M6a (`task` plus bounded `task_batch`). This began
as the pre-code design and most of it is now law — but not all of it: anything
marked **(v2)**, **(design)**, or **(not yet implemented)** describes intent,
not the binary. When this document and the code disagree on a shipped area,
the code and the per-milestone docs (M*_PLAN.md, PERMISSIONS.md, PROTOCOL.md)
win; fix this file rather than trusting it.

Product thesis, standing over every section below: Marlin is a **daily
driver** — a **guest-first multi-agent session multiplexer and control plane**,
with a built-in native agent loop alongside it, meant to be lived in all day
and nothing else. It consolidates a heterogeneous fleet of official vendor
CLIs (**Claude Code, Codex, Muse Code, Antigravity**) on your existing
subscriptions — plus direct-API native sessions when you want them — into one
daemon, one SQLite transcript store, one TUI/SSH/phone/MCP surface. Marlin is
the first tool open in the morning; the separate vendor CLIs under a terminal
mux are what it replaces, and a feature is justified when it deletes a reason
to open one of them — not because the last door felt good. A section of this
document that reads like a second product is a bug in the document.

## 1. Process model

One binary with subcommands:

- `marlin daemon` — **marlind**. Owns all state: sessions, agent loops, SQLite,
  provider connections, tool execution, MCP clients, hooks. Runs until killed.
  Autostarted on first `marlin` invocation if not running (flock + pidfile).
  Autostart is a handshake, not a timer: the client spawns
  `marlin daemon --ready-stdout` and waits on the one byte the daemon writes
  right after `listen()` — patient while its child is visibly still starting
  (MCP discovery runs in parallel but still completes before the socket
  opens), failing fast if the child dies.
- `marlin` (default: attach) — the TUI client. Connects to the daemon socket,
  speaks the wire protocol, renders. Zero agent logic. Multiple clients can
  attach simultaneously, to the same or different sessions.
  In a mixed-host window the TUI keeps an App per host, each with its own
  socket or SSH transport, reader queue, reconnect state and session IDs.
  One event loop routes terminal input to the focused host and drains all
  readers. Workspace files hold selections and scroll offsets locally.
  On focus changes the foreground client atomically saves the session ID
  and optional shell identity or web selection under `$XDG_STATE_HOME/marlin/focus`.
  Each local socket or SSH destination has its own file. Handle-free attach
  requests just the saved row and the known IDs for handle disambiguation.
  A stale or out-of-project selection falls back to the full catalog before
  choosing another session or creating one. Explicit handles and named
  workspace selections take priority. Over SSH a new TUI sends the lookup
  with an optional `tui_attach` request immediately after `hello`. The
  daemon authenticates the greeting first. For a unique live match it
  replies with metadata and `subscribed_sid`, then sends the bounded
  transcript, prompt history and catalog watch on the same connection.
  Without that acknowledgement the client subscribes after selection as
  usual. Local launches check the project directory before subscribing.
  On remote reconnect the client already knows the session and requests
  replay and the watch alongside `hello`. It catches up in order when
  input is pending. If the requested replay no longer matches the focused
  view when the connection arrives, the client opens a fresh connection.
  Daemons remain responsible for tab order within each host and for drafts,
  transcripts and shell processes.
- `marlin run "task"` — headless one-shot: create session, run to completion,
  print result, exit nonzero on failure. Doubles as the eval harness.
- `marlin ls / inspect <handle> / attach <handle> / archive <handle> /
  unarchive <handle> / kill <handle>` — thin protocol clients for scripting.
  `inspect` is the supported read-only investigation surface: it combines the
  session catalog, bounded block replay, latest plan, live status, and local
  diagnostics without exposing SQLite schema details. `marlin attach [handle]
  --session-file <path>` atomically writes the selected session's complete
  stable handle, plus a newline, once selection or creation succeeds and before
  the TUI starts. The path belongs to the client host, including remote attach.

### Guest-first control plane (and native sessions)

Marlin is a **guest-first session multiplexer and control plane** with a
built-in native agent. In daily use, most sessions host official vendor CLIs
as **guests**; Marlin's **native** loop remains available for direct API keys,
local endpoints, and deterministic fake-provider testing.

**Guest** (`claudecode/`, `codex/`, `muse/`, `agy/`): first-class sessions
hosted by Marlin where an official vendor binary owns inference, tools, and
private context:
- **Claude Code** runs through `claude -p` (bidirectional stream-json, kept across `/reboot`, live mid-turn steering).
- **Codex** runs through the `codex app-server` JSONL protocol under `codex login` (kept across `/reboot`, live steering, account-scoped model discovery).
- **Muse Code** runs through `muse serve` (MSP JSON-RPC on stdio under `muse login`), with background-workflow tracking and native approval/picker bridging (`:ask-me`, `:unrestricted`, `:read-only`).
- **Antigravity** runs through `agy acp` (Agent Client Protocol JSON-RPC 2.0 on stdio), kept across `/reboot`, with session resume (`sessions.agy_session_id`), config-option model/thinking selection, cached model discovery (`kv agy_models`), and bridged Marlin MCP tools.

**Native** (`openrouter/`, `anthropic/`, `vercel/`, `litellm/`, `local/`):
Marlin owns the turn end to end. §4–§7 apply in full — context assembly,
Marlin's built-in tools, Seatbelt/Landlock sandboxing, daemon MCP tools,
`plan_update`, and L0/L1/L2 compaction. The native loop also powers the
deterministic fake-provider e2e suite (`zig build e2e`).

Guest authentication errors are terminal and actionable: Claude result errors,
explicit authentication envelopes, and stderr failures, plus Codex RPC and stream
errors (including HTTP 401), produce a durable login-required note and an error
status. The TUI shows `LOGIN REQUIRED`; the note names `claude auth login`,
`codex login`, `muse login`, or (for ACP's "authentication required" from agy) signing in
through `agy`, and specifies the daemon host. These failures bypass automatic
continuation and Claude's session-identity retry. Detection uses vendor failure
signals, not local credential-file presence or assistant prose. It does not poll
credentials or predict expiry while a session is idle.

**The Guest Contract.** Leaning into guest mode means giving every guest the
full Marlin control plane through shared daemon primitives — without scraping
terminals or reimplementing a vendor harness's internals. Every guest adapter
sits behind `src/daemon/guest/` and implements this explicit contract:

1. **Structured process boundary:** spawn the official binary over its
   structured protocol (`claude -p`, `codex app-server`, `muse serve`,
   `agy acp`), never terminal scraping.
2. **Durable block truth + live deltas:** map structured events into Marlin's
   append-only SQLite blocks and ephemeral live channels (streaming text,
   thinking, tool activity). Oversized lines (up to 64 MiB) are assembled
   intact (`guest/shared.zig` `takeEventLine`). When resuming a saved thread
   for a prompt or `/compact`, Marlin requests `excludeTurns = true`. Codex
   retains its thread context and Marlin renders its own block log. The
   resume response stays small even when the full transcript exceeds the
   line limit. Only an explicit missing-rollout error for the requested ID
   lets Marlin replace the thread. Other errors preserve the saved ID.
3. **Resilience & control:** interrupt, pause/resume, kept turns across
   `/reboot` (`keeper.zig` / `kept.zig`), runtime ceilings (`/runtime`),
   `/effort`, `/compact` (where the vendor supports it), and live mid-turn
   steering or queueing.
4. **Bridged UX & inter-session tools:** route vendor permission requests and
   questions onto Marlin's approval bar and phone UI, and expose Marlin's
   control-plane tools (`ask_user`, `show_image`, `sessions`, `read_session`,
   `message_session`, `wait_for_session`, and read-only `task`/`task_batch`
   for root sessions) via the `marlin` MCP bridge (`cc_approve`).
5. **Unified visibility:** project running status, subagents/background jobs,
   context gauge, and cost reporting (`marlin diagnostics --cost`) into the
   same TUI, CLI, web, and `/mcp` views.
6. **Hard boundary on vendor internals:** Marlin does not reach inside a guest
   subprocess's private tool execution, wrap redundant Seatbelt around a
   vendor's own bash sandbox, or maintain guest-specific UI silos. Native-only
   session toggles (`/sandbox`, session `/network`) refuse cleanly on guest
   sessions (`err{guest}`) rather than silently no-oping.

Marlin also supplies a small communication instruction through Claude's
`--append-system-prompt` and Codex's `developerInstructions` on thread start
and resume. It requests occasional one- or two-sentence updates about findings,
decisions, and next steps, without narrating each tool call or repeating idle
status. Native sessions follow the same communication style. The vendor still
owns the agent loop and decides what thinking/summary text it exposes; Marlin
does not generate substitute reasoning when none is provided.

Both guests also receive the `marlin` stdio MCP `ask_user` tool, backed by
`marlin cc_approve --sid <session>`. Shared instructions direct decisions and
clarifications to this picker instead of the unconnected native Codex question
interfaces. Codex's per-process MCP configuration exposes only `ask_user` and
the tools for other sessions (below), passes
the daemon socket environment explicitly, requires successful initialization,
and allows a seven-day human wait, matching Claude's bridge timeout. Thread
start and resume both receive these instructions. Selected options and free-text
answers travel through the same daemon question state, including reconnect replay.

When Marlin installs its Codex bridge, a marked, empty approval form for
that bridge's `ask_user` goes straight to the picker. The user still answers
or dismisses the question. Other tools and servers use the session's guest
approval policy for each marked, empty tool confirmation.
Other MCP forms and URL prompts receive a cancellation. A failed call with a
null result shows the error message in the transcript.

Agents reach each other across sessions, whatever model each runs, through
four daemon-executed tools (`daemon/tools/sessions.zig`): `sessions` lists
the others, `read_session` returns one's recent transcript, `message_session`
delivers a message (an idle session starts a turn on it, a busy one reads it
between steps, marked with the sender's handle and title), and
`wait_for_session` parks the caller until that session's turn ends and
returns its last reply. Native turns reach them through `RunOpts.on_agent_tool`;
guests through the same `cc_approve` bridge (`agent_tool` /
`agent_tool_result`). They are never behind the approval gate. A chain of agent
messages stops after 20 hops (a human message starts it over), two sessions
may not wait on each other, and an interrupt releases a waiting caller. So
does input reaching the caller (the user's, or another session's message):
parked, it would hold that input until the other turn ended. A
turn's hop count is that of what started it (`Session.agent_hops`); a message
steered into a running turn is remembered per sender
(`Session.agent_hops_from`), so only a message back to that sender continues
its chain. Two running sessions answering each other are still bounded; a
cycle of three running sessions is not. Plan mode and read-only children may
read but not message.

A turn another session started is that session's business, so it stays out of
the user's way. With ctrl+t off, the TUI folds it into one row
(`layout.zig appendAgentTurn`): the sender, how its message starts, whom this
session messaged back, and "working" while it runs. The web companion does the
same (`webui.html agentTurn`). If the user types into that turn, it is not
folded, because the user's own words never hide. The message that starts such
a turn also asks the agent to end it with one short line for the user rather
than repeating what it sent (`sessions.brief_close`, `[ui]
brief_agent_replies`, `/config brief`, on by default). A message steered into
a busy session lands in a turn the user started and keeps the plain wording.

The same tools serve assistants outside Marlin through its MCP server
(`client/mcp_server.zig`, `POST /mcp` on the web companion, bearer tokens with
`read`/`act` scopes from `mobile/mcp_tokens.zig`). They arrive as
`agent_tool` with sid 0 and the token's name as `caller`, and get three more
(`daemon/attention.zig`): `attention`, the log of moments a session needed
its user, and `approve` and `answer`, which resolve a waiting prompt exactly
as the approval bar and picker do. The log is written where the phone is
pinged (`needsUser`: an approval or question parked, a turn ended) and where a
pending prompt is cleared (`clearPendingApproval`, so every way a prompt ends
is logged as `resolved`), stored in the `attention` table with a growing seq,
and announced to `attention_watch` connections; the companion turns each
announcement into `notifications/resources/updated` on open
`subscriptions/listen` streams.

Nothing else. Semantic rendering of unknown tools is a TUI fact, not a
guest-tool catalogue. Images stay durable in Marlin and are not smuggled
into the binary. `/compact`, `/sandbox`, session `/network`, and Marlin
tool dispatch are native-only; a guest session that receives them must
refuse at the protocol, not start a turn and fail with an internal name.
`/effort` is the exception that still applies: Marlin forwards it to the guest
when that guest/model supports the selected value. For named Codex models
the picker uses the ordered effort levels in the daemon's model catalog.
Typing `/effort ultra` before opening the picker also requests the catalog.
The selection applies only if the same session and model are still active
when the reply arrives. `auto` leaves the choice to the provider.

`/new` is native. Guest is opt-in. `/model` **may cross the wall** on a
live session: that is a regime change for the *next* turn, not a new
thread. Harness verbs follow the current regime (`/compact` starts
working after guest→native; it must refuse while the session is guest).
The durable agent field updates with the model string.

The real hazard is **context continuity**, not mixing logs:

- **guest→native:** Marlin's loop already derives the next request from
  the block log. Guest tool names become history; that is fine.
- **native→guest:** the vendor agent does not read Marlin's store. `/model
  claudecode/…`, `/model codex/…`, `/model muse/…`, or `/model agy/…` starts a **native** handover turn before the regime
  flips: the current model writes a visible briefing (streamed into the
  transcript, persisted as a `[handover]` system_note). The TUI shows
  "switching to a guest model, generating handover summary…". On
  completion (or failure — the switch is not blocked) the session
  becomes guest; the guest's first prompt is that briefing plus the
  user's next message. Empty native logs skip the LLM. The briefing is
  validated before it is stored (`context.handoverDefect`): tool-call
  markup, missing `## Goal`/`## Next` sections, or a stub means the model
  tried to keep working instead of writing the document (deepseek-v4.1-flash
  did exactly this, emitting its inline `｜DSML｜` tool markup). One retry
  names the defect; a second miss stores the "started without a briefing"
  note so the guest gets the user's text clean. Separately, the OpenRouter
  stream accumulator lifts complete inline DSML invokes into real tool
  calls (`provider/dsml.zig`) so a native turn executes them instead of
  showing the leak as prose.
- **guest→different guest:** refused directly. Switch through a native model
  so the native handover turn can bridge the two private context stores.

**Architectural boundaries (enforced in code):**

- Backend routing is explicit (`native` dialect or named guest), rather than
  pretending a guest is a wire dialect. `SessionKind` stays hierarchy (`root` /
  `task_child` / `review_child`); agent is orthogonal.
- Protocol reject: native-only session toggles (`/sandbox`, session `/network`)
  refuse cleanly on guest sessions (`err{guest}`). `/effort`, `/runtime`, and
  `/compact` forward to the guest when its protocol supports them. `/mcp` stays
  daemon-global. `/model` crossing native→guest runs the visible native handover
  turn, then flips the model.
- Picker and status name the regime: guest models keep their place in
  the list, prefixed `(guest)`. Status switches to the selected target as soon
  as `/model` is accepted, including while a native→guest handover is still
  running. Guest status shows `◇ {name}`, displays the guest's context
  gauge when reported, and omits native-only sandbox/DNS glyphs. When Claude
  Code's structured rate-limit event reports overage use, the context slot
  shows `(using api credits)` and records each transition as a system note.
- Permission bridge (`marlin cc_approve`) is mux: fail-closed to *ask*,
  never a shell parser, never applied to native `read_file`. Auto-allow
  of CC `Read` (including paths outside the workspace) is CC's policy,
  documented as such, not Marlin protected-path enforcement.
- Root guest sessions with the `marlin` MCP bridge (`claudecode/`, `codex/`,
  `agy/`) may spawn read-only `task` / `task_batch` children and run `/review`
  councils through `marlin cc_approve` (auto-allowed in `ccAutoAllow` since
  children are read-only by construction). Child bridges pass `--no-tasks`
  and the daemon rejects `parent.kind != .root`, keeping nesting at one level.
  Keep guest extensions on shared control-plane primitives rather than
  vendor-only product silos.
- Guest models as council/task *children* are allowed (SHIPPED): the
  bridge enforces read-only for any non-root guest session —
  `permissions.ccReadOnlyAllow` grants reads/searches and DENIES
  everything else outright (never asks: a background child must not park
  surprise prompts), checked before approval mode so neither yolo nor
  /permissions can hand a reviewer write access. The deny carries a
  policy message so the model reads it as policy, not a human's no.
- Type-system: `Dialect` is wire (`openrouter` | `openai_compatible` |
  `anthropic`); `provider.Backend` is `native(Dialect) | guest(Guest)`.
  The guest runtimes live in `src/daemon/guest/{claude_code_turn,
  codex_turn,muse_turn,agy_turn,shared}.zig` and borrow only the block
  appender, turn options, phase/steer helpers, and approval resolution from
  `loop.zig` — the wall is a file boundary the compiler enforces.

### Session identity at the human boundary

SQLite and the wire protocol keep sortable `u64` session ids. User-facing
surfaces do not expose those unwieldy numbers: they derive a stable,
domain-separated SHA-256 handle and normally show its first eight lowercase
hex characters. Commands accept any case-insensitive unique prefix of at least
four characters (`marlin attach 63df`); resolution includes archived sessions,
never silently picks an ambiguous match, and listings extend beyond eight
characters if a collision requires it. Exact decimal ids remain accepted for
backward compatibility, but new scripts should consume the handle from
`marlin ls`.

### Remote access: two modes, one blessed

**One marlind per USER (not per machine).** The daemon owns every session
for that user on that box; `$XDG_RUNTIME_DIR/marlin/daemon.sock` (0600,
per-user by construction) encodes this. Two users on one machine = two
daemons, mutually invisible. Autostart/flock logic stays inside the user's
runtime dir, never system-wide. Clients — local or remote — are ephemeral
views: nothing lives in a client but a render cache and a draft input box.

**Discovery (LAN).** The daemon advertises `_marlin._tcp` over Bonjour
through the system responder (mDNSResponder via dns_sd on macOS; Avahi is
the Linux follow-up): instance = `user@host` (one marlind per user, and
mDNSResponder keeps a second identical registration from the same host off
the wire, so two users' daemons must differ by name), target = its `.local`
host, TXT = marlin version, ssh user, live session count (rewritten
in place as sessions come and go). `marlin discover [--wait S]` browses for
up to two seconds, resolves each instance and prints the
`--remote user@host.local` target; attaching is still ssh, so discovery is
visibility, not access. The system responder is deliberate: it shares port
5353 with the OS, survives name conflicts and interface changes, and lets
Bonjour Sleep Proxy keep a sleeping laptop's record alive and wake it on
connect. `[discovery] enabled = false` or `MARLIN_DISCOVERY=0` turns
advertising off; e2e daemons run with it off. Code: `core/discovery.zig`
(TXT codec, table, dns_sd backend), `client/discover.zig`.

**Mode B — protocol over ssh (SHIPPED; the primary remote path).**

Decision (2026-08): Mode B is the herdr/tmux replacement. The end state is
the remote-named invocation as the ONLY terminal tool in the daily drive —
full mux (tabs, approvals, drafts), local clipboard and image paste,
OSC 52 — with ssh as a dumb pipe underneath. No new transport protocol,
ever. The web client is the companion for phones and terminal-less
machines. Loopback stays tokenless (Host/Origin-checked); beyond it, an
HTTPS reverse proxy you already run fronts the port (`[web] listen`,
`hosts`, `proxy`) and phones pair once with a short code from /web
(docs/MOBILE.md). Marlin grows no TLS, only that one pairing cookie.

A local `marlin` client speaks the wire protocol to a remote daemon, ssh
carrying NDJSON instead of terminal frames. `--remote <host>` routes the
whole invocation, so every subcommand works remotely:

```
marlin --remote work             # TUI attached to the work box's daemon
marlin --remote work ls
marlin --remote work run "task"
marlin --remote work web         # browser UI served locally, remote daemon
```

Transport is `ssh <host> sh -lc '<find marlin>; exec "$m" _pipe'`: an
internal stdio↔daemon.sock bridge on the remote (readiness-probed, with
daemon autostart), spawned per connection as a child of the local client.
The remote marlin is `~/.local/bin/marlin` when it exists (where install.sh
and `make install` put it), else the login shell's `marlin`
(`attach.remote_lookup`). The login PATH alone is not enough: `sh -l`
reads no zsh or bash rc file, so on macOS it misses ~/.local/bin and finds
any other install first, such as a stale Homebrew one. That once made every
remote `/reboot` restart the stale binary's daemon and every remote `!rb`
refuse to build. Initial SSH connections inherit stderr and the client's foreground
process group, so first-connect host-key prompts and passphrase prompts can
read `/dev/tty`, while failures such as `command not found` remain visible.
Dispatch puts the host in
MARLIN_REMOTE, which `attach.connect` reads — so the TUI, its reconnects,
headless commands, and the web bridge all inherit remote support from the
one connect path. Marlin keeps NO host registry: `<host>` goes to ssh
verbatim, and ssh config owns naming, keys, agent, and jump hosts. A shell
alias covers the daily case (`alias mw='marlin --remote work'`). mosh
remains a Mode A transport only — it carries terminal frames, not stdio.

The pipe uses a dedicated SSH connection (`-T -S none`), with
`ServerAliveInterval=5`, `ServerAliveCountMax=3`, and `ConnectTimeout=10`.
These command-line settings override SSH config so a stalled connection is
normally detected in about 15 seconds, including when SSH config otherwise
reuses a master connection. The TUI retries remote transport failures without
an attempt limit, spacing attempts by 1.5, 3, 6, then at most 10 seconds.
Quitting cancels the handshake or backoff. Local daemon recovery retains its
three-attempt limit; protocol/daemon errors do not retry indefinitely.

While disconnected, a persistent status says `offline — reconnecting…`;
Enter preserves the draft rather than sending it. Background reconnects use
`BatchMode=yes` and suppress SSH stderr to avoid prompts and errors overwriting
the TUI. They require noninteractive authentication (a usable key/agent or
equivalent); password-only users must reconnect manually. Initial connections
still allow prompts. SSH cannot migrate an existing TCP connection across an
address change: recovery opens a fresh pipe and reloads durable session state.
This does not improve packet-loss latency on a live TCP connection, and an
unacknowledged command is not automatically resent.

The TUI repaints on remote disconnect and reconnect because the first SSH
process can write diagnostics directly to the terminal. At the live edge it
loads a bounded tail. When reading older output or waiting for a pending
input to be acknowledged, it replays forward from the last applied sequence
in bounded pages. Recovering a long gap can take more round trips, but the
reader keeps the same transcript window.

`marlin` must be installed on the remote, in ~/.local/bin or on the login
shell's PATH (the connect error says how to test). Source-built installations
get scoped self-hosting rebuilds: bare `!rb` rebuilds the side hosting the
attached daemon (remotely, the checkout of the executable the daemon's hello
reports, so another install on the remote PATH cannot shadow it),
`!rb client` (or `!rbc`) rebuilds only the local client, and `!rb both` builds both before
restarting anything. Each build is gated on the running executable resolving to
`<checkout>/zig-out/bin/marlin` with Marlin checkout markers; install.sh and
Homebrew binaries refuse with package-manager guidance rather than guessing an
update mechanism. A remote client needs no local provider key — providers live
with the daemon — so first-run onboarding is skipped when MARLIN_REMOTE is set.

Why primary: replay resynchronizes durable session state after a
dropped connection. Typing/scroll/selection are
local-latency; only submits and steers cross the wire. The client runs
where the clipboard lives, so image paste works (the ssh-clipboard
limitation in §image/asset paste applies only to Mode A) and kitty
graphics / OSC 52 / OSC color queries negotiate with the user's actual
terminal.

Version skew is the tax: laptop client vs work daemon from different
builds. The proto_version handshake already rejects mismatches cleanly;
recovery should be one gesture — on mismatch, offer to copy the daemon's
binary down (or the client's up): single static binary makes the fix a
one-liner. Path semantics: tool output paths are daemon-side; any "open
file" gesture must know it's remote (scp-on-demand or just don't).

**Mode A — ssh as terminal transport (SHIPPED; alternative remote path).**
`ssh -t box marlin` /
`mosh box -- marlin`: the TUI runs next to the daemon, the local terminal
just displays cells. Zero setup, works from machines that don't have
marlin installed at all (or via scp-and-run: the binary travels
trivially). Costs: every keystroke/scroll round-trips, no local clipboard
integration. Use when Mode B is degraded (skew you can't fix right now,
weird networks) or when you're already shelled in.

```
ssh box                 # then: marlin            (attach over unix socket)
ssh -t box marlin       # one hop
mosh box -- marlin      # roaming
```

The daemon listens on a **unix socket** (`$XDG_RUNTIME_DIR/marlin/daemon.sock`,
mode 0600) — that is the only listener; the TCP listener with token auth is
(v2) design that does not exist. The daemon owns a companion child process: a
localhost-first HTTP/SSE/WebSocket bridge in front of the daemon socket
(`src/client/web.zig`), off by default (`/web enable`, `[web] enabled = true`,
or `MARLIN_WEB=1` turns it on). Direct loopback stays tokenless (Host/Origin-checked,
rejecting forwarded proxy headers, with interactive shells still requiring a
paired device); external access through a reverse proxy requires one-time phone
pairing, and `POST /mcp` requires scoped bearer tokens (`docs/MOBILE.md`,
`docs/CONFIGURATION.md`).
The companion starts and stops with the daemon. `/web` opens its operational
tab (bounded access log, pairing controls, and address); `marlin web` prints
its status.

### Self-hosting reboot (`/reboot`)

Marlin is developed from inside marlin, so daemon+client must re-exec onto a
freshly built binary without losing where you were. Design premise: **a
reboot is a voluntary, coordinated crash** — it exercises exactly the
crash-resilience path (store is truth, clients replay with from_seq). If
`/reboot` and `kill -9` + restart don't converge to the same restored state,
the reboot is lying about the crash story; e2e test both and diff.

Sequence:

1. **Binary selection.** `/reboot` restarts the attached daemon and re-execs
   the current client without building. `!rb` (the `/reboot --build` alias)
   rebuilds the side hosting the attached daemon; under Mode B the build runs
   through SSH on the remote. `!rb client` (or `!rbc`) rebuilds/re-execs only
   the local client and leaves a remote daemon running. `!rb both` builds both candidates
   before rebooting the attached daemon, which is the protocol-change path.
   Source builds require the running executable to resolve to
   `<checkout>/zig-out/bin/marlin` and the checkout markers `.git`, `build.zig`,
   `build.zig.zon`, and `src/main.zig`; package installations refuse. Every
   candidate is sanity-exec'd (`version`) before any daemon exits.
2. **Suspend.** Current clients negotiate `hello_ok.pause_resume` and request
   `reboot{suspend_sessions:true}`. Active root sessions and their child work
   pause; the daemon persists which roots should resume after startup. Native
   turns finish the current model/tool round, then stop at the next round
   boundary. Guests are interrupted and later resume their vendor conversation;
   this does not freeze shell processes or preserve an in-flight network stream.
   `--force` interrupts native tools too instead of waiting for the round.
   Pending questions/approvals are dismissed without granting permission; the
   continuation explicitly tells the agent to ask again. Sessions that naturally
   finish before suspension do not start another turn after reboot.

   `/pause [all] [--force]` and `/resume [all]` expose the same lifecycle without
   rebooting. Manual pauses survive restart and are never promoted to automatic
   resumes by a later reboot. New input is rejected while pausing/paused with its
   draft preserved. `pausing`/`paused` appear in the status line and session list;
   paused tabs use `‖`. A child is paused through its root; interrupted child
   results release the parent's tool wait, and the parent resumes from its saved
   transcript rather than resurrecting an in-memory child rendezvous.

   Additive `session_pauses`, `paused_inputs`, and `pause_media_refs` tables hold
   intent, queued input, and temporary attachment pins. The dispatcher snapshots
   steering under its queue mutex in the same transaction as pause intent, before
   setting the pause flag. After the worker stops, each saved input moves into a
   durable steer block and loses its temporary pin in one transaction. Startup
   performs the same drain, so crashes cannot duplicate queued messages or lose
   screenshots; GC also preserves attachments referenced by paused sessions.
   Automatic restart intent is consumed before spawning its continuation. Failed
   starts remain manually resumable and do not form a restart retry loop.

   Reboot still has a 120-second client deadline. If its requester disconnects
   before quiescence, shutdown is cancelled and automatic-resume flags become
   manual pauses. The sessions finish pausing and remain available for `/resume`.
   Older clients retain the legacy protocol default: wait for whole turns, refuse
   parked approvals, or interrupt with `force:true`, without automatic resume.
3. **Daemon exit.** Persist, stop accepting clients, unlink the public socket,
   then ACK and exit. Removing the socket before the ACK makes the client-side
   exec a clean handoff rather than a race with a dying listener. For a local
   reboot, the re-exec'd client autostarts the daemon. For a remote source
   rebuild, the held SSH helper starts the validated remote candidate after the
   ACK; the re-exec'd local client then reconnects normally. Connection setup
   also retries transient EOF/reset errors during `hello`, so it remains
   compatible with an older daemon that ACKs before releasing its socket.
4. **Client re-exec.** Client writes a small lossy UI snapshot (focused
   session, split layout, input draft) to JSON and exec()s the selected local
   binary. It autostarts a local daemon when needed or reconnects to the remote
   one, reattaches with from_seq replay, and restores the snapshot. Snapshot
   fails to parse across versions → default layout, same session: annoyance,
   not data loss.
5. **Version skew.** On boot the daemon runs store migrations before
   accepting clients; the handshake rejects mismatched proto_version so
   old-client/new-daemon is a clean error, never a crash.

### Graceful handover

Current clients restart through a handover instead (`reboot{handover}`,
`src/daemon/handover.zig`): no client sees the daemon go away, and the old
process exits only once the new one has every client.

1. **Build** (optional, `build`): the daemon rebuilds its own checkout on a
   worker, for a phone or a `--remote` terminal (`!rb`) that has nothing of
   its own to rebuild. The requesting terminal stays open and is moved across
   like every other client; only a local `!rb` (or `!rb client`/`both`),
   which rebuilds the terminal's own binary, still exits and re-execs.
2. **Pause**: running roots pause with restart intent, exactly as above,
   except kept guest turns, which detach (below).
3. **Freeze**: the accept loop stops polling the listening socket, shell
   readers stop (unread output stays in the PTY), and client requests get
   err{restarting}. The predecessor writes nothing to the store from here.
4. **Start**: the predecessor spawns its own executable with the listening
   socket, the instance lock (the same open file, so it never lapses) and
   each shell's PTY master inherited, plus a socketpair as control channel.
   The first line on it is the state (fd numbers, shell geometry, commands,
   and each mirror's libghostty snapshot). The successor opens and migrates
   the store, rebuilds the shell mirrors from their snapshots, reads the
   PTYs, and reports `ready`. Any failure before that (`failed`, or the
   channel closing) resumes everything in the predecessor as if nothing
   happened, and handover watchers hear why.
5. **Move**: on `ready` each `handover_watch` client gets
   `daemon_handover{token}`; then every connection is closed. Clients
   reconnect through their usual path (the listener never closed, so nothing
   is refused), resubscribe, reattach their shells, and send
   `handover_arrived{token}`, which the successor reports back. The web
   companion drains — forwards what its streams were sent, then exits — and
   the successor starts its own on the freed port; the page reconnects with
   its token.
6. **Exit**: once every token has arrived, or `[reboot] handover_wait`
   (default 60 s) passes, the predecessor releases its copies of the PTYs
   without hanging up, leaves the socket file and the store alone, and exits.
   The successor resumes the paused sessions.

Shells are not the successor's children: their exit is noticed but its status
is unknown (`shell_exited` without code or signal), never reported as 0. A
successor that fails after migrating the store leaves the predecessor running
on the migrated schema; migrations are additive, so this is the same position
as running an older build against a newer store.

#### Kept guest turns

A Claude Code, Codex or Antigravity turn is not paused by a handover: its guest runs on
and the successor follows it. Each invocation runs under a keeper
(`marlin _keep`, `src/daemon/guest/keeper.zig`): a small process in a
session of its own that starts the guest and journals its stdout, stderr and
stdin under `<state>/g/<id>/`, with its socket at `/tmp/marlin-<uid>/k-<id>`
(a short path, as Unix sockets need; the folder is the user's alone). The
daemon reads the stdout journal as a stream (`kept.zig`), woken by the
keeper's one-byte notes, and writes stdin through the socket.

At a handover the predecessor detaches each running kept turn at a line
boundary, writing `detach.json` (how far it read, how many messages the guest
was sent) and the session's queued steering (`q-<sid>.json`), and leaves the
guest running. Any daemon that starts (the successor, or the predecessor
after a failed start) follows every handed-over turn: it replays the journal
from the start through the same decoding, persisting, announcing and writing
nothing, up to the recorded offset, then carries on live. Codex's follow-up
turns and agy's follow-up prompts are inferred from the journal going on. Bridged calls from the guest
(`wait_for_session`, `ask_user`, permission prompts) are asked again of the
successor when the predecessor drops or refuses them (`cc_approve.zig`).

Not kept: Muse, `/compact` turns, guests whose keeper cannot start (they run
as before, as the daemon's children), and a Codex turn waiting on the user's
approval, which is paused as before. A kept guest whose daemon crashed is
stopped by the next daemon (only a handover leaves a turn to follow).
Shutdown cancels kept turns like any other.

What survives: everything durable (sessions, block logs, blobs, approvals,
config) — by construction, since store ≠ context. What's rebuilt: in-flight
turns (resumable; kept guest turns keep running), MCP server processes (spawn-on-use), UI state
(best-effort snapshot).

### Concurrency model

One dispatcher thread owns session lifecycle; every other thread produces
events into a mutex-protected MPSC queue that the dispatcher applies,
persists, and fans out. Producers: one thread per running agent turn (99%
blocked on network/subprocess), TWO per client connection (reader and
writer — `stopClientIo` depends on exactly that pair), the accept loop, a
shutdown watcher, and per-activity workers (compaction, handover, catalog
fetch, OTLP export, hooks, MCP watchdogs, guest subprocess watcher/drain,
tool and task-batch workers). The normative, kept-current inventory is the
header comment of `src/daemon/daemon.zig`; this paragraph is the summary.
Zig's std.Thread + a small MPSC queue; no async runtime.

The original "no shared mutable session state across threads" rule was
deliberately relaxed to ship mid-turn features (steering, live /permissions,
context gauges). The REAL protocol — normative copy in the `daemon.zig`
header, which is where it must be kept current:

- **Store is shared.** The single sqlite connection is opened FULLMUTEX
  (serialized); turn threads append blocks while the dispatcher answers
  queries.
- **Loaded sessions are a working set.** SQLite owns the durable catalog. An
  idle session is unloaded after its last subscriber leaves; running sessions
  unload after completion, and completed task children always unload. Successful
  one-shot children are also archived after their result reaches the parent, so
  they leave default navigation without losing their durable transcript. Failed
  or interrupted children remain visible and actionable. Opening an archived
  child explicitly rehydrates its small live state lazily.
- **Catalog snapshots establish authority; mutations are incremental.** A
  session watcher receives one initial list. Current clients then consume
  `session_upsert`/`session_remove`, so create/archive/model/config changes do
  not rescan the durable catalog; legacy watchers retain refreshed snapshots.
  Running/approval/idle transitions fan out compact `status{sid,state}` events.
- **Session identity/config is dispatcher-owned.** Turn threads snapshot
  those fields inside `startTurn` (still on the dispatcher thread); protocol
  mutations of them are rejected with `err{busy}` while a turn runs, which
  is what makes the snapshot sound.
- **A running turn may touch exactly the listed shared fields**, each with a
  stated discipline: atomics (`cancel`, `approval_mode_live`, `guest_max_runtime_live`,
  `context_used`), the internally-synchronized approval `gate`, the
  `steer_queue` plus `steer_accepting` under `steer_mutex`, and `prune_frontier` (turn-thread
  exclusive while running). `TurnJob.session` is a live pointer, not a copy;
  a new turn-visible field must be added to that list with its discipline.
  Phase callbacks enqueue updates; the dispatcher owns phase changes and
  prevents progress from overriding a parked question or approval.

## 2. Data model: the block log

The atom of marlin is the **block**. A session is an append-only sequence of
blocks. Blocks are immutable once written; every feature (rendering, scrollback,
copy, compaction, resume, search) is a view over the block log.

```zig
const BlockKind = enum {
    user_msg,        // user input text
    assistant_msg,   // final assistant text for a turn
    reasoning,       // thinking/reasoning content (if provider surfaces it)
    tool_call,       // id, name, arguments (as sent to tool)
    tool_result,     // id, status, inline_body (capped), full_body_ref
    approval,        // request + resolution (granted/denied/timeout, by whom)
    steer,           // mid-turn user follow-up text
    plan,            // immutable execution-plan revision; newest wins
    compaction,      // summary text + range of blocks it replaces in context
    system_note,     // model switch, error, session config change
};
```

Key decisions:

- **`tool_result` stores full output out-of-band.** `inline_body` is the capped
  head+tail actually eligible for model context; `full_body_ref` points to a
  content-addressed blob in SQLite. `!co` and
  scrollback read the full blob; context assembly reads `inline_body`. The cap
  happens at capture time for the *inline* copy only — the full output is never
  lost. (Hermes pattern.)
- **`compaction` is a block, not an edit.** It records "blocks [a..b] are
  represented by this summary in context from now on." History is untouched.
- **`plan` is durable state, not assistant prose.** `plan_update` appends a new
  revision; assembly retains the newest unfinished revision across compaction,
  and bounded replay restores it separately from scrollback depth. A terminal
  completed revision becomes a closed transcript table immediately. The daemon
  times only observed `in_progress` work; a direct `pending` → `completed` jump
  is accepted but remains untimed rather than inventing a duration.
- **Synthetic `user_msg` blocks are model context, not user authorship.** File
  windows rehydrated after compaction carry `synthetic=true`; clients collapse
  them to a filename note and exclude them from input history. The default is
  false so logs and clients from before the marker remain compatible.
- **Turn grouping**: blocks carry `turn_id` so the UI can collapse/expand a
  whole turn (user msg → reasoning → N tool roundtrips → assistant msg).
- **Long root turns checkpoint; they do not give up.** `max_rounds` bounds one
  worker-thread segment. When a root reaches it, the daemon immediately starts
  a synthetic continuation against the durable transcript and keeps the
  session running. Task children retain a hard round budget so fan-out remains
  bounded and returns partial work to its parent.
- **A blank provider response is not a final answer.** When a native provider
  returns neither visible text nor tool calls, the loop retries once with an
  ephemeral continuation instruction. A second blank response becomes a
  durable, visible turn error; Marlin never appends an empty `assistant_msg`.
  Content-filtered blanks fail immediately.

### Storage: SQLite, one DB

`~/.local/state/marlin/marlin.db` (WAL mode). Tables:

```
sessions(id, title, created_at, cwd, model, effort, provider, status,
         pinned_context, config_json, parent_sid, kind, parent_block_id,
         max_rounds, tab_order)
permission_changes(id, session_id, at_ms, model, old_mode, new_mode, last_seq, approval_id, call_id, tool)
blocks(id, session_id, turn_id, seq, kind, ts, body_json, covers_to_seq)
blobs(hash, bytes, created_at, tombstone)  -- full tool outputs, content-addressed
blob_refs(hash, block_id)                  -- refcounting for GC
kv(key, value)                          -- daemon metadata, schema version
```

WAL gives crash safety without JSONL tail repair, while indexes support range
replay, session hierarchy, archive traversal, and blob references without
rebuilding side indexes at startup. A JSONL store would be easier to inspect
and remove the C compile, but those features would require sidecars, migration
machinery, checkpoints, and locking of their own. The block-log abstraction
still keeps the choice isolated: nothing outside `store.zig` knows SQL.

The shared connection is opened in SQLite serialized/FULLMUTEX mode. Ordinary
blocks cost one insert; an oversized tool result writes its content-addressed
blob, durable block, and blob reference in one `BEGIN IMMEDIATE` transaction,
so it is both one WAL commit and crash-atomic. The `(session_id, seq)` unique
constraint supplies the block-range index; migrations remove the historical
duplicate index rather than paying twice on every append.
The append/status/usage, context-load, and telemetry-write statements are
retained and reset under the same connection mutex, avoiding hot-path
prepare/finalize churn without allowing two turn threads to interleave bindings
on one statement. Context loading materializes its one-row compaction-frontier
and latest-plan CTEs before the indexed block scan; the frontier is also stored
as an ordinary column rather than extracted from JSON on every turn. Leaving
the frontier as a co-routine caused SQLite to recompute it per candidate row
and turned large compacted sessions into a roughly 50-second pre-provider
stall. Dedicated indexes cover block kind, turn-specific reads, session
hierarchy, recent authored input, and recent telemetry. Ctrl+R and arrow history use a bounded current-session scan, keeping
prompts isolated between sessions without a database-wide expression sort.

Local, test, and official release builds default to `-Dembedded-sqlite=true`
and compile the vendored SQLite amalgamation into the binary with
`SQLITE_ENABLE_FTS5` (`-Dembedded-sqlite=false` links the platform library).

### Durable transcript search

Insert-mode Ctrl+R runs an inline reverse-i-search in the composer with
client-side fuzzy matching over a bounded newest-first corpus from the daemon:
typing refines, repeated Ctrl+R walks older matches, Enter accepts, and Esc
restores the untouched draft. Normal-mode `/` searches the
current transcript; `/search <query>` and the headless `marlin search`
equivalent search across sessions. Transcript results carry the session,
sequence, timestamp, kind, location, and highlighted snippet. Selecting one
requests a bounded replay centered on that sequence, catches forward to the
live edge without a subscription gap, positions the viewport, and highlights
the matching block. Normal-mode `n`/`N` advances through the retained result
set without re-running the query.

Schema v15 persists each session’s approval mode, including full-access grants
and revocations. Unloaded session listings use this durable value. Migration
preserves grants in existing pause checkpoints; sessions without a recorded
grant retain default approvals. The additive `permission_changes` table is
created on open. The dispatcher records the previous mode, new mode, model,
transcript position and pending approval identifiers atomically before
updating the live gate. See [permission history](PERMISSIONS.md#permission-history).

Composer Up/Down history restores the latest 200 authored prompts for that
session separately from the transcript page (with a 2 MiB text budget). Steering
and slash-skill display text are included; synthetic continuations are excluded.
Replies carry the session id so switching tabs cannot mix up their histories.
Transcript-window eviction no longer clears composer history.

Schema v14 adds a nullable per-session `guest_max_runtime_ms` override (null
inherits config, zero disables the deadline). Schema v13 adds content-free local preparation telemetry, a materialized
compaction frontier column, and the indexes that keep recent-input, hierarchy,
turn-specific, context-metadata, and diagnostics reads bounded as durable
history grows. Schema v8 persists per-session Plan mode. Schema v7 projects
visible text into `search_docs` in the same transaction as the append-only
block. User/assistant
text, reasoning, steers, plans, bounded
tool arguments/results, compaction summaries, and notes are searchable;
synthetic rehydration, approvals, binary data, base64, and uncapped blob bodies
are not. Existing databases backfill once. At startup Marlin capability-checks
FTS5 by creating the external-content index; system SQLite builds without it
use a bounded `search_docs` scan instead.

### Growth & trimming

Text blocks are cheap (~1GB/yr worst case); **blobs and images are the
growers**. The FTS index adds another copy of searchable text. The append-only
invariant protects *causal block structure*, not every 400KB build log
forever — same insight as L1 pruning, applied to disk: blob bodies are
regenerable/low-value with age; block structure is not.

**Day-one schema commitments** (cost nothing now, painful to retrofit):

- `PRAGMA auto_vacuum = INCREMENTAL` set at DB creation — cannot be enabled
  retroactively without a full vacuum rewrite.
- Blobs carry `created_at` + `tombstone`; refs live in `blob_refs` so
  orphan detection is a join, not a scan of block bodies.

**Trimming implementation and remaining design:**

- **Session lifecycle: archive → delete.** Archive is implemented: `/archive`,
  Delete/Ctrl+D on a `/sessions` row, and `marlin archive <session>` hide a
  durable session hierarchy from default navigation while retaining its complete
  log. Successful one-shot task children auto-archive; failures and interruptions
  stay visible. `marlin ls --all` and `marlin unarchive <session>` provide
  recovery. Permanent
  `marlin rm <session>` remains future work; it will delete blocks + decrement
  blob refs.
  Optional retention config (`delete_archived_after = "180d"`, off by default)
  remains future work. Explicit or policy-driven, never silent.
- **Blob demotion is explicit.** `marlin gc` safely sweeps orphan blobs. Adding
  `--expire-days N` also truncates older full bodies to tombstones, but only
  when every reference is also older than the horizon and none of their
  sessions is running or awaiting approval. Every
  block and ref remains resolvable — scrollback never breaks, and `!co` says
  "expired or missing" instead of returning empty data. There is no silent
  default retention horizon.
- The GC transaction is: orphan sweep → optional expired-body demotion →
  `PRAGMA incremental_vacuum` → WAL checkpoint; it reports logical bytes
  reclaimed. Future search indexing adds its optimize step here. Optional
  idle-time auto-GC remains future work.
- DB size in `marlin ls` / dump-state remains future work; it does not belong
  in the status bar because it is never a mid-turn decision.

## 3. Wire protocol (client ⇄ daemon)

Newline-delimited JSON over the socket. Length-prefixed binary is a premature
optimization; NDJSON is debuggable with `nc` + `jq` and fast enough for
terminal-rate traffic.

The transport has a real boundary rather than buffer-shaped accidents: one
record is at most 32 MiB, dynamically assembled through small reader scratch
buffers. Outbound encoding enforces the same cap. Each client outbox is capped
at 64 MiB; crossing it disconnects that stale client so durable blocks can be
replayed instead of consuming unbounded daemon memory. Client teardown shuts
down both socket directions before joining its owned reader/writer threads.
An accepted socket must finish the version handshake within two seconds. An
advisory instance lock serializes startup before either process can remove the
socket; reboot releases it only after retiring the old listener.

**The message catalog lives in `docs/PROTOCOL.md` (semantics) and
`src/core/proto.zig` (types) — those are the source of truth**, and the wire
shape is std.json's tagged-union form `{"<type>":{...payload}}`, not the
`{"t": ...}` sketch this section originally carried. Highlights, using the
real names: `session_create`/`session_list`/`session_kill`, `sub {sid,
from_seq, tail_limit?, before_seq?, replay_done?}`, `input` (message or steer), `approve`, `interrupt`,
`session_compact`, and `blob_get {hash}` for full tool output (`!co`); daemon
→ client is `blk`, `delta`/`reasoning_delta`/`stream_status` (ephemeral),
`status`, `approval_request`, `session_meta`, `err`. There is no
`copy.query` and no `blocks.get` — copy is content-addressed blob fetch, and
scrollback beyond client memory replays from the durable log.

Inputs carry an additive client request id. The daemon echoes it in exactly one
terminal `ok`/`err`, including internal failures, so optimistic UI is a
reconciled protocol state rather than a guess: acceptance waits for the
durable block, while rejection removes only that echo and restores its prior
session state.

Two stream disciplines worth locking in now:

- **Deltas are ephemeral; blocks are truth.** Clients render deltas for
  liveness, then replace the streaming region with the finalized block. Raw
  reasoning finalizes `reasoning_delta`; tool-round commentary finalizes
  `delta`. Clients clear that channel at every finalized block rather than
  comparing accumulated text, so residue cannot join adjacent provider rounds.
  Live and replayed reasoning blocks share the same render conversion so
  progress messages keep their Markdown styling and wrapping after reattach.
  A client that attaches mid-turn gets replayed blocks + current partial delta
  buffer. This makes reconnect/multi-client trivial.
- **Bounded attach + paged `from_seq` resume.** Clients remember the last block seq
  they've seen per session and replay only the gap when revisiting a cached
  view. A cold TUI attach asks for the newest 96 blocks. When the live
  turn starts before that window, `replay_done` carries its opening user
  message separately for pinning. It also reports whether more history
  exists and carries the latest plan revision. Reaching the loaded top asks
  for another 96 blocks with `before_seq=oldest_seq`, buffers them off-screen,
  then prepends the page atomically. Attach and scrollback work are therefore
  bounded without weakening the block log as source of truth. Revisiting a
  cached view replays up to 96 missed blocks, then reloads the newest window
  if the gap is larger. With pending input it pages through the entire gap to
  reconcile deliveries. Live delivery begins at the durable frontier.

## 4. Agent loop

This section is the **native** turn. Guest sessions do not run it; they
delegate to the official `claude` binary (Guest-first control plane, §1) and only
persist the resulting blocks.

Per running native turn, in its own thread:

```
assemble context (see §6)
loop:
    stream POST to provider (SSE)
      → emit coalesced text/reasoning delta events as text arrives
      → collect tool_calls (may be several)
    if no tool_calls: persist assistant_msg; drain steering; only finish after
      atomically closing an empty steer queue, otherwise request another round
    persist the complete assistant tool_call batch
    resolve approval gates (§7) — may block on client response
    execute each maximal consecutive parallel_safe group concurrently;
      serialize unsafe/mutating calls as ordering barriers
    persist tool_results in original provider-call order
    check steer queue: if user typed mid-turn, inject steer block
      as a user-role message before next request   [zag's pattern]
    loop
```

- **Parallel tool execution**: `.parallel_safe` is enforced by the scheduler.
  Consecutive safe calls overlap in chunks of at most eight workers; mutations
  and unknown tools remain ordering barriers. Calls and results are each
  persisted as contiguous ordered groups, matching the provider transcript
  even when completion order differs.
- **Cancellation**: interrupt sets an atomic flag; HTTP, MCP, search, and file
  tools observe it before/after blocking operations and during their own
  loops. A kernel filesystem syscall itself cannot be forcibly unwound; all
  user-space work and external processes remain bounded. Every tool subprocess owns a process group, so
  interrupt/timeout sends SIGTERM → grace → SIGKILL to the complete
  pipeline and its descendants, then reaps the direct child. The half-finished
  turn is finalized as an interrupted `system_note` + whatever blocks completed
  (the log stays consistent). Forced kills first snapshot live descendants
  via `ps`, so processes that left the group via setpgid (`timeout(1)` is
  the canonical case) are terminated individually instead of orphaning.
  The turn thread also publishes a coarse atomic phase. Current clients opt
  into `interrupt_result`, so the first interrupt confirms what is being
  cancelled and repeated interrupts report the same phase plus elapsed time;
  legacy clients retain the plain `ok` reply. Arbitrary native turn threads
  are never killed unsafely—true hard isolation would require subprocess turns.
- **bash wall-clock limit**: commands are killed after `timeout_seconds`
  (default 600, max 3600 — the model raises it for long builds). Timeout is
  a Result, not an error: everything captured before the deadline reaches
  the model with a note naming the limit, so a timed-out build is
  debuggable instead of a blank failure.
- **Foreground shell execution**: native bash has no background-job API,
  persistent shell sessions, or later completion notifications. The system
  prompt and tool description direct models to one-shot commands or bounded
  foreground polling, and prohibit persistent watchers and detached work.
  Persistent dev servers/watchers belong in a user-managed terminal. This is
  model guidance, not a shell-syntax enforcement layer; guest agents use their
  vendor harness's tools and instructions.
- **Guest runtime limit**: `[guest] max_runtime` defaults to `"4h"` and accepts
  `s`/`m`/`h` durations or `"off"`. `/runtime [duration|off|default]` queries or
  persists a session override and atomically updates the running Claude Code or
  Codex watcher. It measures elapsed time from invocation start minus user waits;
  changing the allowance does not reset the clock. Disabled deadlines retain
  cancellation and process-group cleanup. Native provider/bash limits are separate.
- **Graceful SIGTERM/SIGINT**: a self-pipe watcher thread turns the signal
  into the ordinary `.shutdown` dispatcher event — socket removed, store
  closed — the same path `/quit` and reboot use. (SIGHUP stays ignored so
  the daemon survives its spawning terminal.)
- **Transport failures**: a turn that dies mid-stream discards the partial
  assistant text because deltas were never truth, then persists a concise
  failure note. Automatic retry/backoff remains future work; Marlin does not
  currently conceal an ambiguous provider failure behind silent retries.
- **Malformed tool JSON**: lenient repair pass (strip trailing commas/garbage,
  balance braces, unescape common damage) before failing; on failure, feed the
  parse error back to the model as the tool result — models self-correct.

## 5. Providers

Native sessions: one internal chat representation (blocks → messages),
**two wire dialects**. Guest sessions are not a third dialect — they are
the Guest-first control plane contract in §1.

```
provider/
  openai_compat.zig   // OpenRouter, OpenAI, DeepSeek, Groq, local llama.cpp, ...
  anthropic.zig       // Messages API (SHIPPED): anthropic/<model> via
                      // ANTHROPIC_API_KEY. x-api-key auth, role-merged
                      // content blocks, native cache_control on the
                      // assembler's breakpoints, content-block SSE decode
                      // into the shared accumulator. Not yet: extended
                      // thinking (requires persisting signed thinking blocks
                      // for tool-round replay; effort is ignored on the
                      // direct dialect until then — it works via OpenRouter).
  claude_code.zig     // GUEST ADAPTER, not a wire dialect. claudecode/<model>
                      // sessions spawn the official `claude` binary; see §1.
                      // The approval bar is mux UX: `marlin cc_approve --sid N`
                      // (stdio MCP `--permission-prompt-tool`) forwards their
                      // prompts as cc_approval. Workspace-scoped calls may
                      // auto-allow (CC's read-only/auto-inside analogue);
                      // everything else parks as a normal approval_request.
                      // Auto/yolo guest sessions map to
                      // --dangerously-skip-permissions.
  codex.zig           // GUEST ADAPTER for codex/<model>. App-server JSONL
                      // uses the existing ChatGPT login; its durable thread
                      // id maps to the Marlin session. Items and approvals
                      // project onto ordinary blocks and the shared gate.
  registry.zig        // model string → native dialect+endpoint+key, or guest
```

- OpenRouter is the default registry entry and the `/new` default.
- `base_url` + `api_key_env` in `[providers.<name>]` adds arbitrary
  OpenAI-compatible endpoints without another wire dialect. The secret stays
  in the named environment variable; `"NONE"` explicitly selects keyless
  auth. Credential names must match the daemon's secret-name policy so tool
  subprocess stripping and capture-time redaction cannot drift. `vercel/` and
  `litellm/` are built-in presets, while the same table can override their
  defaults or the `openrouter` / `anthropic` / `local` routes.
- `local/testing` is the deterministic developer model. It defaults to the
  bundled fake provider on `127.0.0.1:5757`, requires no key, and still crosses
  the real OpenAI-compatible HTTP/SSE boundary. E2E uses a private dynamic-port
  override; `zig build fake-model` provides the zero-config manual endpoint.
- Every OpenRouter request carries the Marlin session's stable `session_id`.
  OpenRouter therefore keeps a session on the same provider/cache and groups
  its generations in Activity. `[providers.openrouter] sort` defaults to
  `"throughput"` (`"latency"`, `"price"`, or `null` are supported).
- Native agent turns also have stable trace ids. When OTLP export is enabled,
  OpenRouter receives that trace id plus the Marlin provider span as
  `parent_span_id`, so Broadcast can join its generation beneath the local
  trace instead of creating an unrelated one.
- Ordinary OpenRouter turns also advertise the `openrouter:web_search` server
  tool using the existing OpenRouter credential and briefly describes its use
  in the system prompt. OpenRouter executes searches inside the provider
  request; Marlin caps them at five results per search and fifteen total results
  in one search-bearing request, decodes usage, and preserves annotation-only
  source URLs in the durable assistant message. A usage count or returned
  citation spends that turn's search budget, so later local-tool rounds stop
  advertising the tool or its prompt guidance. Compaction and non-OpenRouter
  routes do not advertise the tool; known URLs remain available through
  `fetch`.

### No single point of failure

Four distinct failure layers, four distinct answers:

1. **Aggregator outage** (OpenRouter: one auth endpoint, one billing
   account, one proxy — every model gone at once). Mitigation: 2-3 DIRECT
   provider entries alongside it. Pure config, zero code — xAI, DeepSeek,
   Z.ai, Mistral, OpenAI, Gemini's compat endpoint are all
   `base_url + api_key_env` in the openai_compat dialect. The council
   models (sol / fable / grok / glm) all have direct endpoints: councils
   survive an OpenRouter outage on config alone.
2. **Model-family outage** (Anthropic having a bad day). Mitigated by
   holding keys for ≥2 families; the anthropic dialect (already planned
   for cache_control) doubles as the direct line to the most-used family.
3. **Account failure** (credits, revoked key, tier limits). Only a second
   billing path fixes this — direct keys are that path, not a second
   protocol.
4. **No internet.** `local/` and the keyless configured-provider path cover
   llama.cpp, vLLM, Ollama, and LiteLLM without leaving the OpenAI-compatible
   dialect.

**Failover policy** (design — no failover path exists in `provider/` yet;
today a persistent provider failure fails the turn visibly):

```toml
[model]
default   = "openrouter/anthropic/claude-sonnet-4-5"
fallbacks = ["anthropic/claude-sonnet-4-5", "xai/grok-4.6"]
```

On persistent provider failure (5xx/429 surviving retry-with-backoff, auth
errors), advance down the list. A failover is a VISIBLE system_note block
("openrouter failed (503×3) → anthropic direct") — it changes cost,
caching, and possibly behavior, so it belongs in the causal log; never
silent. Not sticky: next session starts at default. Mid-turn failover is
safe by construction — deltas are ephemeral, so discard the partial buffer
and re-request the same assembled context against the fallback.

**Don't build:** Gemini-native, Bedrock (SigV4), Vertex dialects — heavy
auth for platforms not in use. The two-dialect rule holds for *native*
sessions. Guest is not a dialect; do not add a third native wire, and any new
guest adapter must speak a structured protocol (never terminal scraping) and
earn its keep in daily use under the Guest Contract in §1.

**Accounting footnote:** OpenRouter reports $ directly; direct providers
report only tokens. The status-bar `$` needs a small local price table
for direct routes (or degrades to tokens-only) — don't let it lie.
The `/model` catalog does not need that table: it merges OpenRouter's published
models with the installed Codex app-server's account-scoped `model/list`
response. OpenRouter rates are shown directly; guest and unpublished rates
remain unknown. Catalog discovery runs off the dispatcher thread and degrades
to configured favorites when neither source is available.

- **Usage accounting is provider-reported**: every response's `usage` field is
  stored on the session (`session.meta` event carries it to clients). Token
  estimates for un-sent deltas use bytes/4 — good enough because true usage
  resyncs every turn. No tokenizers in the binary.
- OpenRouter requests set explicit `cache_control` breakpoints on the stable
  system prompt, the last stable message before the live environment, and a
  completed tool batch for Claude/Gemini/Qwen families. Models with automatic
  caching use the same append-only prefix without extra parameters. Returned
  cached/write/reasoning token counts and generation/provider ids are decoded
  into SQLite turn/round/tool telemetry. `/diagnostics` is the deterministic
  local view. With `OTEL_EXPORTER_OTLP_ENDPOINT` (or its traces-specific
  variant), a separate persistent-connection worker drains completed traces
  from a durable outbox; `/otel set <endpoint>|off|status` can atomically replace
  that process-local exporter over the existing socket/SSH transport. Header
  entry is masked and neither persisted nor echoed. Export failures never affect
  turns. Mirador or another OTLP collector provides the cross-session view.
  The custom `marlin.turn` INTERNAL root carries no `gen_ai.*` attributes;
  GenAI CLIENT spans represent provider rounds, and INTERNAL execute-tool spans
  are parented to the round that requested them. Telemetry excludes prompts,
  completions, tool definitions, tool arguments, and tool output.
- HTTP uses a daemon-owned `std.http.Client` pool shared by provider requests,
  bounded fetches, catalogs, and network blocklists. It retains reusable
  connections across rounds while the transport remains isolated behind one
  interface. DNS/connection establishment, response-header latency, stream
  idleness, and absolute wall time have separate deadlines; a connected model
  may take up to two minutes to return headers without being mistaken for a
  ten-second connection failure. The watchdog can shut down its live socket;
  it does not consume a second threaded-I/O slot or wait for a discarded
  request to return. On Darwin, uncached DNS resolution
  is preflighted in a deadline-bound helper process because libc
  `getaddrinfo` itself is not cancellable; the resolved numeric address is
  handed to the actual connection while the original hostname remains the TLS
  SNI/certificate identity. Pre-header liveness is emitted immediately and
  refreshed while the provider is pending, so the TUI distinguishes that
  phase from an unexplained spinner. A 30-minute wall deadline cannot be
  extended by chatty bytes, and decoded assistant/reasoning/tool fields are
  capped at 4 MiB so a broken stream cannot grow the turn heap indefinitely;
  crossing a cap closes the socket and persists a visible turn failure. The
  layer's failure vocabulary is a typed `http.Error`
  (Cancelled / HttpTimeout / InvalidRequest / ConnectFailed / ReadFailed /
  UnsupportedEncoding / ConsumerAborted / ConcurrencyUnavailable / OutOfMemory).
  Transport failures also retain a bounded stage, hostname, and underlying
  cause—DNS helper, TCP connect, TLS setup, request write, response head, or
  response body—so the durable failure note is diagnostic without a debug log.
  Claude Code guest errors use its structured result plus captured stderr when
  available; a bare guest `ConnectFailed` is labeled as missing upstream detail
  rather than presented as a native transport diagnosis.

## 6. Context assembly & compaction

Context for each request is **derived** from the block log at turn start:

```
[system prompt]  (base + turn-local skills catalog + pinned context)
[compaction summaries, oldest first]      // from compaction blocks
[stable blocks before this turn]
[current environment]                     // volatile; inserted late
[newest user/steer + subsequent tool rounds]
```

The cascade (in order; each layer only fires if the previous wasn't enough):

- **L0 — capture caps (always on).** Inline tool bodies capped (default 8k
  chars head+tail w/ elision marker + "full output: !c / blob ref"). Nothing
  bulky ever enters the assembly path raw.
- **L1 — mechanical pruning (no LLM).** When assembled size > soft threshold:
  walk tool_result blocks oldest-first, replacing inline bodies with a one-line
  stub ("[output elided — re-run or read <path>]"), *protecting* the most
  recent ~40k tokens of tool output. Never touches user/assistant text
  (irregenerable). Constants stolen from OpenCode: PROTECT=40k, MIN_RECLAIM=20k.
  NOTE: pruning changes assembled context → it is a cache break. Fire it
  rarely (hysteresis: prune down to well below threshold, then strict
  append-only again), never per-turn.
- **L2 — summarization compaction (LLM).** Trigger: headroom accounting —
  compact when `context_limit - used < output_headroom + compaction_headroom`
  (defaults: 16k + 8k), checked at turn boundaries; effective trigger lands
  around 80–85% on big-window models. Also manual: `/compact [instructions]`.
  Mechanics:
    1. Move both range edges to complete `turn_id` boundaries, then summarize
       blocks [start..cut] with the concise structured contract: accomplished /
       in-progress / continuation-critical files / next steps / durable user
       constraints. A parallel tool-call batch can therefore never be split
       from its results; automatic compaction additionally preserves the active
       newest turn. Cheap model configurable (`compaction_model`).
    2. Append `compaction` block; context assembly now emits summary + tail.
    3. **Rehydrate**: re-inject head+tail of the N most recently *written*
       files (from tool_call history) as synthetic model-visible context plus
       a continuation note. Clients show only `context compacted` and
       the rehydrated filenames, never the summary or file contents.
       (Claude Code's insight: summary-only compaction is amnesia.)
  Assembly also drops an unmatched `tool_result`: it is invalid without its
  assistant `tool_call`, and this makes sessions damaged by the old block-count
  cut recover on their next request. A dangling call takes the converse repair
  path and receives a synthetic interrupted result.
  Don't compact tiny sessions (< min_blocks); don't compact twice in a row
  without progress between.
- **L3 — subagents (M6a active).** `task` spawns a durable child through the
  dispatcher with its own context, optional model/effort, read-only tools, and
  a round budget; only its structured final result enters the parent as a
  tool_result. A full registry model id is accepted directly. A provider-native
  id such as `openai/gpt-5.2` inherits the parent's outer gateway, so a parent
  on `openrouter/anthropic/claude-sonnet-4.5` resolves it as
  `openrouter/openai/gpt-5.2`. Child sessions are ordinary sessions (visible in
  `marlin ls` and attachable) and the multiplexer groups them beneath the parent.
  `task_batch` launches two to eight through the same dispatcher-owned path,
  waits concurrently, and returns results in input order. Child profiles still
  forbid recursive delegation.

Cache discipline, stated once: between L1/L2 events the stable prefix is
strictly append-only. Volatile date/git-branch/sandbox state is inserted immediately
before the newest user/steer input, so it cannot invalidate cached prior
history. L1/L2 are the only deliberate stable-prefix breaks; both are rare and
logged as `system_note` blocks so cost anomalies are explainable.

The turn thread loads its context working set once into one arena: every
compaction record needed to resolve nested summaries plus blocks after the
greatest compacted seq. Superseded rows remain durable but are not parsed into
the turn heap. The thread extends that slice after every persisted block, so
provider tool rounds never re-read/re-parse SQLite history.

## 7. Tools & safety

Built-in (pi-minimalist, ~7):

```
bash        (mutating, approval-gated by default)
read_file   (parallel_safe)
write_file  (mutating)
edit        (string-replace w/ fuzzy fallback; mutating)
grep        (rg → system grep → native walker; parallel_safe)
glob        (parallel_safe)
fetch       (HTTP GET → markdown-ish text; parallel_safe)
task        (durable read-only child; M6a)
task_batch  (2–8 durable read-only children; ordered result)
```

**grep engine policy.** Prefer `rg` when on PATH: best engine, native
.gitignore/hidden/binary filtering, and the `path:line:content` shape models
were trained on. If it is absent, GNU/BSD `grep` supplies an optimized regex
engine on supported Unix targets with explicit bulky-directory/socket
excludes. A platform-grep traversal error falls through to the file-only Zig
walker. That last path treats plain patterns as direct substring searches and
uses zig-regex only when syntax requires it, avoiding the former per-line
regex cliff. A pattern the engine cannot compile degrades to a literal with an
explicit note. Rejected: bundling an `rg` sidecar; Marlin remains one binary.

**Permission and approval system** (full contract: `docs/PERMISSIONS.md`):

- Every execution flows through the existing approval gate. The shipped
  legacy policy remains per-tool `auto | ask | deny` until capability mode is
  enabled: read-only tools auto, mutating tools ask.
- Capability mode asks for a typed operation and concrete scope, not a command
  prefix. Decisions are deny, allow once, or allow for this session. Owner commands
  also save canonical project write roots across sessions (PERMISSIONS.md);
  vendor guests use their supported filesystem sandbox settings. There is
  intentionally no `git *` allowlist: commands sharing a prefix do not share a
  risk boundary.
- `--yolo` skips legacy convenience prompts; it does not bypass protected
  paths, secret-environment isolation, or kernel sandbox boundaries.
- An `ask` arms its gate before emitting `approval.request`, so a fast answer
  cannot race the pending id. The complete live request is retained and sent
  to subscribed and session-watch clients on reconnect; first decision wins.
  Timeout defaults to none — the turn parks in `awaiting_approval`, exactly the
  state the session picker, actionable status summary, and phone surface.
- bash sandboxing (M3.5, stolen from zag): Seatbelt profile on macOS and a
  Landlock ruleset on Linux (both SHIPPED, both canary-verified at daemon
  start by the same probe: inside write succeeds, sibling write fails,
  protected reads fail, signals work). The Linux wrapper is
  `marlin landlock_exec`, which applies the ruleset to itself and execs
  bash. Landlock has no deny rules, so "read everything except protected
  roots" is a computed cover allowlist (landlock.zig `coverPlan`); the
  documented cost is that entries created under a partially-granted
  ancestor (typically $HOME) during one call are unreadable until the next
  call. seccomp remains unimplemented and unplanned absent a specific
  syscall threat model. On kernels/containers without Landlock the backend
  reports unavailable and execution falls back to legacy ask-gating —
  never claimed, never half-enforced. `marlin sandbox_probe` runs the
  startup canary standalone for diagnostics.
  The profile allows `signal (target same-sandbox)` — SBPL's `signal` is a
  distinct operation `process*` does NOT cover, and without it `kill`/`timeout`
  inside the sandbox get EPERM and hang (the canary has a leg for this).

**Secrets** (threat: prompt injection or buggy tool logic exfiltrates
credentials; hazard multiplier: the append-only store makes any leaked
secret IMMORTAL):

- **The daemon is the credential boundary.** Provider keys live in daemon
  memory only. Tool subprocesses get a scrubbed environment: every env var
  the daemon consumed as a secret is stripped at the single spawn site,
  plus a configurable deny pattern list (`*_API_KEY`, `*_TOKEN`,
  `*_SECRET`, `AWS_*`). `bash: env` must never print a provider key into
  a tool_result.
- **Redact at capture time (L0), before appendBlock.** Blocks are
  immutable, so redaction after persistence is impossible by design. Two
  layers: (a) known-value scrub (SHIPPED: `permissions.collectSecrets` +
  `redactSecrets`, applied in the loop before hashing/capping/blobbing,
  native and guest tool results alike) — the daemon greps tool output for
  the literal bytes of every secret it loaded and replaces with
  `[REDACTED:<name>]`; exact match, zero false positives; (b) pattern
  scrub for secret-shaped strings (sk-*, AKIA*, PEM blocks, JWTs),
  configurable since build logs hit false positives **(not yet
  implemented)**. Redaction runs before persistence AND context assembly:
  the model never sees the bytes, so injection cannot make it repeat
  them. (Same principle as 1Password-for-Claude's zero-exposure
  framework: the agent may USE a credential, it never HOLDS it in
  context.)
- **Config holds no plaintext.** `api_key_env` (existing) or
  `api_key_cmd = "op read op://..."` — run at daemon start and /reboot,
  cached in memory. op/pass/security(1) become the vault; marlin never
  writes a key to disk.
- **Protected paths enforced, not requested.** (SHIPPED) read_file/grep
  on `.env*`, `*_rsa`, `*.pem`, `~/.aws/credentials` etc. return
  refusal-as-data, symlink-aware; grep additionally filters matches from
  protected files inside ordinary trees — policy in the tool layer, not
  a plea in the system prompt. The `/allow` override is the designed
  escape hatch **(not yet implemented; M3.5 capability grants)**.
- **(v2 door) Credential brokering:** daemon as forward proxy injecting
  auth headers for allowlisted hosts, so agent-written code calling
  external APIs never holds tokens (Agent Vault pattern). Needs TLS
  interception + CA management; wrong cost/benefit for v1, right shape
  for the daemon if it ever matters.

**Extension tools — process boundaries only:**

- **MCP client** (v1): stdio and Streamable HTTP (2026-07-28, with a
  2025-11-25 session fallback) are shipped. Remote servers authorize with
  OAuth per the MCP spec (`tools/mcp_oauth.zig`: protected-resource and
  authorization-server discovery, dynamic client registration, PKCE, RFC 9207
  issuer check); `/mcp login` runs the flow on a thread with a loopback
  callback listener (`mcp_login.zig`), and a pasted callback URL is replayed
  into that listener. Config lists servers;
  their tools appear in the registry with provider-safe names
  (`mcp__playwright__click`). Approval policy applies identically. The client
  speaks the current stateless protocol and falls back to the deployed legacy
  initialize lifecycle. One absolute deadline spans lock acquisition, stdin
  write, and response matching; unrelated stdout cannot extend it. Turn
  cancellation kills the server's process group so one wedged call cannot
  serialize every session behind an uncancellable server mutex. A stdio
  server's stdout is read by its own thread for as long as it runs, so a
  `notifications/tools/list_changed` between calls is heard at once; HTTP
  servers announce it on a held `subscriptions/listen` stream (or a 2025-11-25
  GET stream), reopened with backoff. A change queues a daemon event, and
  `refreshMcpWhenIdle` re-lists that server (`Server.relist`, same process)
  once no turn runs, since running turns borrow the tool storage it replaces. Discovery is isolated
  per server: a broken process becomes visible health data and contributes no
  tools without preventing daemon startup. `/mcp` and `marlin mcp` list,
  add, remove, restart, and atomically reload daemon-owned configuration while
  sessions are quiescent. Failed registry rebuilds retain the old live registry
  and roll back generated config edits. MCP `readOnlyHint` annotations classify
  individual tools; exact `readonly_tools` and `mutating_tools` config overrides
  take precedence over the server default. Returned PNG/JPEG/GIF/WebP content
  is bounded, signature-checked, persisted in the blob store with the
  tool_result, rendered as media metadata, and mapped to provider-native image
  blocks on the following round.
- **Exec tools**: a config entry maps name+JSON-schema → executable; marlin
  passes args as JSON on stdin, stdout is the result. A shell script is a tool.
- **Hooks**: `on_session_done`, `on_approval_needed`, `on_error`, `on_turn_done`
  → run script with JSON event on stdin. This is the notification story
  (ntfy/Telegram/say) without a gateway in the core.

**Skills** use the [Agent Skills format](https://agentskills.io/specification).
The daemon indexes configured user roots (default: `$XDG_CONFIG_HOME/marlin/skills`
or `~/.config/marlin/skills`, then `~/.agents/skills`). Native turns build an
immutable catalog for their session cwd: `.marlin/skills` first, then
`.agents/skills`, then user skills and namespaced installed plugin skills. The first occurrence of a name wins;
collisions are logged. Project discovery runs per turn, so cwd changes and
project edits cannot contaminate another session's catalog. User catalogs are
refreshed with the extension runtime (`/mcp reload`). No ancestor walk occurs.

Discovery follows symlinked directories, deduplicates canonical directory
paths, skips `.git`/`node_modules`/`__pycache__`, and is bounded by six nested
levels, 2,000 directories, and 10,000 directory entries. A directory containing
`SKILL.md` is a bundle boundary: its resource files are not scanned for skills.
Legacy flat Markdown skills are accepted only directly in a configured/root
skills directory (excluding `README.md`). Files are capped at 1 MiB and YAML
frontmatter at 64 KiB. Vendored LibYAML parses scalars and nested mappings;
no constructors are executed. Unusable metadata is skipped with a diagnostic;
name/directory mismatches are tolerated with a warning for interoperability.

The native system prompt includes only names/descriptions. A read-only `skill`
tool, registered only when the turn has skills, accepts a name enum from that
catalog and returns the instructions, original metadata, source path, and base
directory. Optional fields are retained, including experimental `allowed-tools`,
which does not modify approval policy. Bundled resources are accessed on demand
through normal file/shell tools. The catalog tells the model to reactivate a
skill if its instructions have been removed by compaction.

Explicit `/name [arguments]` sends structured skill metadata on `input`; the
daemon resolves it with the same cwd/user precedence before starting a turn or
accepting a steer. Unknown names produce correlated input errors without a
provider call. `$ARGUMENTS`, `$ARGUMENTS[N]`, and `$N` are substituted once
(zero-based positional arguments, with quoting); otherwise arguments are
appended. Model-driven activation leaves body variables intact. No template
shell commands are executed. Full rendered text is persisted as model input;
optional `display_text` retains the original slash invocation for TUI rendering
and history, including after replay. Guest adapters receive explicitly invoked
skills through their normal input path; guest automatic discovery remains the
guest harness's responsibility. Client-specific execution frontmatter is not
interpreted.

The TUI opts into `session_skills` snapshots on subscription. The daemon uses
that session's same project/user/plugin catalog and sends only names and
descriptions. Attach, cwd changes, successful plugin operations, and extension
reload refresh subscribed clients. The per-view cache powers slash-prefix
completion without filesystem or network work on keystrokes. Built-ins retain
precedence; skill selection inserts the name plus a space for arguments and
requires a subsequent Enter to invoke. Cached entries only apply to their
reported cwd, including when switching sessions or attaching over SSH.

**Plugins** (`daemon/plugins.zig`) import Claude marketplace catalogs
using `.claude-plugin/marketplace.json`. Only relative in-repository plugin
sources, the default `skills/` layout, and MCP servers (`.mcp.json` or
`mcpServers`, see `plugin_mcp.zig`) are accepted. Semantic manifest fields
for unsupported components, conventional hooks/agents/commands/LSP files,
and paths or symlinks escaping the plugin boundary are rejected. No plugin
installation scripts run. Git operations use existing credentials, disable
terminal prompting and hooks, and have a 60-second cancellation-aware timeout.

`/plugin` and `marlin plugin` send the same daemon request. A single worker
serializes commands without blocking the dispatcher; shutdown cancels and joins
it before draining events. The worker alone writes `plugins/registry.json`,
using atomic replacement after validating the prospective snapshot. Marketplace
updates clone to a new snapshot and validate every installed plugin before
publishing any change. Failed operations preserve the previous registry.

Each native turn or slash invocation reads the committed installed-plugin list
while building its private skill index. Installed names are prefixed with the
plugin name; a second marketplace cannot install that same namespace. The
extension runtime itself is not mutated and MCP processes are not restarted.
Old snapshots remain on disk across update/uninstall so active turns and stored
resource references stay valid. Cache garbage collection and background update
polling are deliberately absent. Guest activation is explicit through Marlin's
slash-command path; automatic guest catalogs remain owned by the guest harness.

Native turns load the first nonempty readable `MARLIN.md`, `AGENTS.md`, or
`AGENT.md` in the session cwd before provider context assembly. Files are read
each turn so edits and working-directory changes apply to the next request.

## 8. TUI client

libvaxis. Modal, vim-flavored, herdr-lookalike layout:

### UX principles (taste decisions, decided early — Aug 2026)

Learned from daily-driving Claude Code, Codex CLI, and Hermes (the first two
get these right; Hermes is the counter-example):

- **Full-screen alt-screen TUI, always.** Cell-grid rendering, never
  line-by-line append to the scrollback. Line-oriented output is the root
  cause of janky buffering; owning the whole screen is why Claude Code's
  "fullscreen" mode feels solid. (libvaxis gives us this for free — treat it
  as a commitment, not an implementation detail.)
- **Status bar is signal-only.** Model, context %, cost, session state —
  things that change a decision *right now*. No session-duration counters, no
  feature-toggle indicators, no diagnostic chrome. Every candidate status item
  answers "would I act on this mid-turn?" or it stays out.
- **Plan mode is collaboration state, not the todo list.** Shift+Tab toggles
  persistent per-session Plan mode; `/plan [task]`, `/plan off`, and `/plan
  clear` provide explicit entry, exit, and stale-todo recovery. Native turns
  advertise only reads, search/fetch, and read-only child tasks—no bash,
  writes, mutating extensions, or `plan_update`. Guest turns use Claude Code's
  `--permission-mode plan`. A finalized proposal offers Implement, Revise,
  Stay, and Dismiss; Implement atomically leaves Plan mode and starts a
  synthetic implementation turn, which creates the durable execution todo.
- **Todo/plan list pinned above the input** while work remains (**shipped**):
  `plan_update` appends immutable revisions to the block log; the daemon
  restores the latest unfinished revision independently of bounded replay and
  injects unfinished work after compaction. The current step is highlighted
  and done items are checked. Always visible without scrolling — "where is it
  in the plan" must never require leaving the live region. Once every item is
  checked, the closed table moves into transcript output with total active time;
  the assistant's final response follows as the human-readable recap.
- **Progress chrome is a capped stack of live strips.** The region between
  session view and input holds one-line strips: the todo strip, a review
  fan-out row (`sol ✓ · grok … · glm ✓`), later background-task rows. Rules
  that keep it from becoming a dashboard: (1) each strip has a collapsed
  one-glyph form (`▸ wire store (3/7)`, `review 3/4 ✓`); only the most
  recently changed (or focused) strip renders expanded. (2) Hard cap ~3
  strips; overflow demotes to a status-bar segment. (3) **Attach before
  stacking**: if a long-running activity corresponds to a plan step, its
  progress renders inline on that todo line
  (`▸ adversarial review  sol ✓ grok … glm ✓`) instead of spawning its own
  strip — the common case stays at exactly one strip. A strip must be live
  (recently changed, potentially actionable) to hold vertical space. Durable
  unfinished plans remain visible after a turn, but their active row shows a
  paused mark and frozen active-time duration whenever the session is idle;
  only a running turn may animate it.
- **Liveness via text shimmer.** While a turn runs, the working indicator is
  an animated gradient/shimmer on the status word (the Claude/Codex rainbow
  effect), not spinner characters and not log lines. Cheap in a cell grid:
  cycle fg color across the word per frame.
- **Optimism must reconcile.** Submitted messages/steers render immediately,
  with a wire request id. Steering uses a prompt card marked `↪`, distinct
  from a new turn's `❯`, italic regular-weight text, and a `Queued` label
  until the durable delivery arrives. Pending entries survive transcript replacement on tab switches
  and reconnects, history trimming, and view-cache eviction. Delivery
  reconciles one matching input after its submission frontier, removes the
  queue label, and places it in durable transcript order. A matching daemon error removes precisely
  that echo and restores the pre-submit state; generic errors cannot strand a
  false running indicator. Remote transport failures use the reconnect flow
  described above.
- **Git status** shows the branch beside cwd when available. Ahead/behind
  counts are hidden by `show_git_divergence` in `src/client/tui.zig`; their
  existing computation and colored rendering remain available for restoring
  the display with that switch.
- **Diffs render like a diff tool, not like raw patch output.** Gutter
  `+`/`-`, restrained full-row green/red surfaces, and language-aware syntax
  foregrounds keep the change shape obvious without washing out the code.
  Hunk headers retain the enclosing declaration/function context produced by
  the edit tool. Lives in the block renderer next to markdown.zig; edit-tool
  results render as diffs by default.
- **No invented theme format — a semantic role map onto ANSI-16.** Every
  rendered element gets a role (`diff.add`, `diff.del`, `todo.active`,
  `status.cost`, `block.border`, `md.heading`, shimmer endpoints…), each
  resolving to an ANSI palette index by default. Marlin decides
  relationships (dim/bright/accent); the user's terminal theme supplies the
  pigments — so marlin renders natively in any iTerm2/Ghostty scheme, light
  or dark, locally or over ssh, with zero config. Layered on top:
  per-role TOML overrides (ANSI name or truecolor), and optional whole-map
  swap via **base16/base24 scheme files** (the de-facto standard; a base16 →
  role-map converter is ~50 lines — do not parse .itermcolors plists).
  Effects needing interpolation (shimmer gradient, dimmed diff variants)
  query the terminal's actual RGB for the relevant slots via OSC 4/10/11 at
  startup and derive from those — gradients match the user's theme instead
  of a hardcoded rainbow. The current client retains ANSI-16 plus default
  foreground/background reports and derives the live Working shimmer from
  the latter; terminals that do not reply keep the compiled fallback ramp.

**Terminal-owned state follows client focus.** The client emits OSC 2 and OSC
7 for the focused session's title and cwd, OSC 9;4 for aggregate running or
approval state, OSC 22 for interactive pointer shape, and OSC 99 for hidden or
unfocused turn/approval notifications. This remains a client responsibility:
the daemon supplies session lifecycle facts but cannot know terminal focus or
which future pane owns focus. Remote attaches omit OSC 7 until the protocol can
name the daemon host, rather than mislabeling a remote cwd as a local file URI.
Clean exit restores the attach process cwd and clears title/progress state.

**Permanent tabs; no persistent sidebar.** Every unarchived root session has a
tab in a one-row strip that remains visible even when only one session exists.
Tabs are clickable and begin with their dimmed 1-based position, matching
Alt/Option+1..9 navigation. Alt/Option+Left/Right moves through the visible tab
order from normal mode or an empty composer; in insert mode with a draft the
same keys are the composer's word motions, as they were before tabs claimed
them. Normal-mode `>`/`<` and Right/Left cycle tabs too. `gt`/`gT`
(with optional count) retains MRU session navigation. The terminal tab/window title
tracks the focused session's cwd basename and adds the working spinner while that
session is running, so both status and project follow in-app tab switches. Agent
tabs show the cwd basename unless `/rename` set an explicit title. The daemon
includes the stored `title_locked` flag in session lists and updates so the
client can distinguish explicit names from prompt-derived session titles.
Child activity rolls up to the root. Labeled tabs reserve a status cell
even while idle so a state change leaves each click target in place.
The strip caps the longest labels first,
removes padding as space tightens and keeps a clickable activity marker per
tab down to one column each. Only then does overflow follow the focused tab.
`/sessions` remains the fuzzy complete hierarchy picker showing title,
workspace, recency, and state. `/council` opens a filtered council list, while
`/council <name>` inspects the durable roster. Contextual command completion
offers council actions and configured names for both `/council` and `/review`.
Council create/edit reuses the model
catalog as a filtered multi-select: Enter toggles seats, `Done` saves atomically
through the daemon, and Esc discards the draft. The status bar uses the tab host mark and
shortens each parent directory to its first grapheme (`⌂:~/W/marlin`).
Hover exposes the daemon hostname and full working directory. Background
activity uses the tab symbols. Clicking `●` opens the live tree and `!` jumps
to the first counted session awaiting approval.

A TUI opts into `guest_quota` on `session_watch`. The dispatcher caches the
latest account snapshot per guest backend in memory and sends it to new
watchers. Codex supplies `account/rateLimits/updated`. Claude Code 2.1.337
accepted a per-invocation status line but never invoked it under `-p`, even
though the same settings ran in an interactive terminal. Instead, the first
regular root Claude turn with an interested client starts a bounded, separate
stream-JSON `/usage` query. It uses the scrubbed guest environment, disables
hooks, tools, MCP and session persistence, and only reads the structured
`usage_report`. No timer starts a process. A subsequent turn may refresh
after five minutes or a reported reset. A failed query also waits five
minutes before another turn can retry.
Model-scoped rows never replace an account-wide weekly meter.

The strip and pane status lines share one tab list per frame. Each pane
shows the tab type, host mark, number, name and activity marker, even if
the strip has compressed its titles. Tab cycling skips occupied panes.
Numbered jumps and strip clicks keep focus in place if the tab is already
in another pane. Clicking an approval still opens the pending request.

**Ctrl+S is one work tree, not a session picker plus a process inspector.**
Session-watch clients receive complete live activity snapshots for every
session, including ones whose transcript is not subscribed. Durable sessions,
native task children, guest agents, tools, and processes share one flattened
parent-before-child surface and one j/k cursor. Selecting live work keeps the
whole tree visible and opens its kind, age, stable harness id, parent id, and
unabridged task/command detail below it. Orphans and malformed cycles stay
visible rather than falling out of the tree. Standalone `marlin top` renders
and navigates the same model. Enter on ephemeral work switches to its owning
session; archive and kill remain session operations. Claude/Codex-owned
children are operational nodes because the guest harness owns their transcript
lifecycle.

```
┌ 1 api-fix ● │ 2 crypto-review ! ────────────────────┐
├─ main: api-fix ● ───────────────────────────────────┤
│ blocks rendered as cards:                           │
│ user / assistant md / collapsed tools               │
│ [streaming region at bottom]                        │
├─ todo (when present) ───────────────────────────────┤
│ ✓ parse args   ▸ wire store   · tui                  │
├─ input ─────────────────────────────────────────────┤
│ > _                                                  │
└─ status: model · ctx% · $ · state · 1 approval ─────┘
```

- **Modes**: insert (typing → input box), normal (vim motions: j/k scroll,
  gg top, `gt`/`gT` with count for recent-session cycling, J join lines and
  a/A/I enter insert mode in the composer, a bare Esc returns to insert
  (with a count/operator pending it cancels that instead and stays),
  `:` opens the command menu,
  Ctrl+W for pane commands in normal mode or at an empty prompt,
  Ctrl+D at an empty insert prompt with no attachments or `/archive [children]`
  for archiving (Ctrl+D stays page-down in normal/copy mode), `/sessions` for
  arbitrary attach, v visual-select,
  y yank).
- **[Split panes](USING.md#split-panes)**. A client workspace owns the tree
  in `client/panes.zig`. A leaf names a host and a distinct session or
  standalone shell. One tab strip serves all panes. A host retains its
  connection and subscribes to each visible session. Live secondary views
  stay in the session map, protected from cache eviction. `pane_ui.Scope`
  selects a secondary view for a synchronous dispatch or paint, restoring
  the focused view before the event loop continues. The local shell
  connection routes output by shell ID and open replies by request ID.
  Only the focused pane owns keyboard input and the terminal cursor.
  One animation clock advances the spinners of all visible sessions.
  Named workspaces and the clean-exit layout store preorder geometry,
  ratios, focus and shell identity. Restore requires the same creation
  timestamp for a local shell. `show_pane` sends an ephemeral reference to
  clients watching the caller, without starting work or transferring input.
- **Prompt wrapping**: editable input and submitted prompt cards share
  word-aware, display-cell-aware wrapping. Explicit newlines and source
  whitespace are preserved; only words wider than a row are split, at
  grapheme boundaries. Up/Down navigation follows the same display rows.
- **Scrollback**: virtual list over the block log. While following the bottom
  of a running turn, the initiating user prompt scrolls normally until it
  reaches the top, then stays there above the growing live tail. Queued
  inputs follow the same rule below the active prompt. Each appears where
  the client first saw it, including partway through a streamed reply.
  Queue refreshes preserve this position. Delivery replaces the transient
  card with the recorded input at the point the agent received it. Scrolling
  up restores ordinary contiguous scrollback. While reading above the bottom,
  the first visible row stays fixed as live output/activity rows grow or shrink,
  including when composer or plan height changes the available viewport.
  At the client history-window limit, new output stays in the daemon's log
  instead of evicting text under the reader; scrolling down pages forward and
  `G` reloads the latest tail.
  The client keeps the active prompt separately if it leaves the 384-block
  window. The pinned card is a display duplicate, so selection and copy
  continue to address the durable transcript rows. Hovering transcript
  output—including tool calls,
  results, folded summaries, and status messages—shows local
  `YYYY-MM-DD HH:mm:ss TZ` at the far right of the composer’s first text row.
  Narrow terminals omit the date first, then the timezone if necessary. The
  badge has an opaque background matching the composer and one cell of
  horizontal padding, and is painted last so menus or other content cannot
  obscure it. The transcript uses its full
  width. Cached rows retain their source timestamp, including pinned prompt
  copies. Folded summaries use the latest completion time; live rows use
  their operation or phase start, and local notes use their creation time.
  Mouse leave, keyboard input, and dragging dismiss the timestamp. Selection
  is ours (mouse mode on): drag selects logical text within/across blocks; double-click = word, triple = block.
  Copy → OSC 52 (works through ssh/mosh); shift+drag falls through to the
  terminal for native selection as escape hatch. The active turn's durable
  layout is cached until blocks/state/width change. During a running turn the
  daemon publishes its coarse operational phase (`starting`, `context`,
  `provider`, `tool`, `child`, `compaction`, `finishing`) as ephemeral additive
  status metadata. The dispatcher applies phase updates only while a session
  is running. Guest progress arriving after an approval or question parks
  the session cannot emit a spurious running status and dismiss its selector;
  answering or cancelling the request controls that lifecycle transition.
  The live activity row names that work and shows total plus current-phase
  elapsed time. Guests often stay in the provider phase throughout a turn.
  During that phase the TUI shows total time and, between calls, time since
  the last tool result in the current turn. A blank line separates live thinking/activity indicators from
  the preceding output, including guest tool activity rows.
  Live reasoning shows the latest three word-wrapped lines in the default
  view; Ctrl+T shows the full stream. Completed guest thinking/summaries have
  a three-line preview, with full text in the expanded transcript. Native raw
  thinking stays folded; deliberate progress commentary remains visible.
  Live and completed reasoning commentary uses the same foreground
  priority as final assistant prose; its dot rail, not grey text, distinguishes it.
  In the default view, later commentary or the final answer suppresses earlier
  same-turn narration that repeats substantially the same words; Ctrl+T retains
  the complete durable transcript, including full saved reasoning without the
  collapsed view's 280-byte preview cap. Expansion is remembered per session
  for the life of the client, independently of the eight-view transcript cache.
  Guest sessions (`Transcript.guest`) render
  between-tool prose as ordinary
  assistant text (full length, no dot rail), and their tool calls show as a
  one-line `⚙` trail instead of folding into "Ran N commands"; successful
  result bodies stay hidden except authored diffs, failures always show.
  Shell previews unwrap a single quoted script and fold leading directory,
  environment and shell option setup such as `set -euo pipefail` when work
  follows. Positional arguments, redirects and standalone option commands
  stay visible. Compact rows lead with the Git subcommand after literal
  `git -c key=value` options. Multiline shell previews excerpt up to three
  commands. A complex trailing command keeps the Bash label alongside
  any earlier recognized file operations.
  Setup followed by a plain `|| exit 1` or `|| return` guard folds only when
  another command follows. Other fallback commands remain visible.
  Mixed local/remote calls lead with SSH. When a remote shell reads its
  script from a here-document, the preview excerpts up to three command
  lines after setup and helper definitions. A live row can use its matching
  recorded call when the activity snapshot clips the body. Input to a
  non-shell command remains data. Database excerpts are literal hints
  from command text. They make no claim about execution or success. Repeated
  shell calls fold only when their original commands match. Ctrl+T wraps the
  full recorded command, including setup and multiline scripts. Compact
  previews never feed command execution or the approval prompt.
  Edit rows include available filenames and green/red `+added -removed`
  counts, including guest diffs without a native intro line. Codex paths are
  read from its `changes` list; the adapter retains per-file headers and turns
  add/delete contents into unified diff rows. Tool-call IDs pair parallel
  results with their correct calls in both live and replayed transcripts.
  Sleep rows show their requested duration without expanding the transcript
  (for example `250ms`, `1.5s`, `45s`, `1m`, or `1m30s`).
  Provider byte/quiet telemetry and exact persisted tool calls
  refine the phase without adding durable transcript chatter. Active provider
  traffic shows a green up arrow; three quiet seconds change it to a red down
  arrow. When the active call is Bash, its command preview uses the same
  semantic shell highlighting as the durable tool row. Bash previews in the
  TUI and web companion use dark grey for assignments and soft blue for
  paths, variable references and numbers.
  Provisional assistant text wraps append-only and receives full Markdown treatment when
  its block finalizes. Inline links render as their label with HTTP(S) or
  file destinations attached as OSC 8 metadata. Relative file links resolve
  against the session directory when known. File links preserve line targets
  like `:325`, `#L987` and `#L10-L14`. Spinner/token frames therefore
  do not re-layout the accumulated turn. Inactive full
  session views are an eight-entry MRU cache; evicted views reopen from a
  bounded durable tail instead of accumulating for the lifetime of the TUI.
- **Copy commands**: `!c` last tool result (full blob via `blob_get`, not
  the inline cap; the notice names the source tool since folding may hide
  it). The `!c msg`/`!c code`/`!c all` variants and the `!y`/`!p` daemon-side
  register are future work.
- **Command namespace**: `/` = session & harness commands (`/sessions`,
  `/model`, `/cwd`, `/compact`, `/new`, `/archive`, `/animate`, `/screensaver`); `!` =
  terse frequent actions. A client-owned effect union (`client/effects.zig`)
  exposes one reset/tick/resize/draw contract over two backends declared in
  `core/visual_effect.zig`. Cell effects paint the grid: Matrix rain, dancing
  sine strings, a forward starfield, and demoscene plasma. Pixel effects
  (`client/pixel_effects.zig`) render an RGB framebuffer and ship it over
  Kitty graphics: a self-playing Tetris (`client/tetris.zig`) presented as a
  full-viewport neon arcade cabinet with beveled blocks, ghost landing, next
  piece, score, lines, level, scanlines, and a cell fallback. Its deterministic
  seven-bag game spawns each piece centered and unrotated, searches the bounded
  reachable movement graph, scores reachable landings by lines, height, holes,
  and roughness, then visibly executes rotations, shifts, descents, and late
  slides beneath overhangs;
  tunnel, metaballs, horizon, a 24-second `demo` sequence, a floating `orb`
  (`client/orb.zig`) whose first transmitted frame rasterizes the already-drawn
  Vaxis cell grid into a dimmed two-pass box-blurred backdrop and whose later
  frames reuse that snapshot beneath a 60 FPS thinking orb: a sphere of a few
  thousand tiny additive particles (a hashed random shell, a sparse interior
  mist, and a drifting halo) turning about the vertical so the surface
  moves right, the pole nodding inside a ~15° cone on slow periods, dense and bright at
  the limb where the projection stacks them, breathing and shimmering, with
  a slow body-fixed relief (crossed sine bands, a few percent of radius)
  that lifts and brightens some regions so the shell has texture; a box-blurred
  bloom of the light layer is added back over the sharp particles, and each
  frame is a pure function of (frame, seed), and a `daybreak` landscape (`client/daybreak.zig`, after Jani Ylikangas'
  js1k 2019 entry: composed in the original's 1900×900 canvas units and
  scaled per axis, rasterized with coverage anti-aliasing — the original's
  faint ranges are sub-pixel fillRect widths, which coverage reproduces.
  Its two static moods, bat and lightning are replaced by the real sun: the
  TUI locates the machine from its time zone — zone name from `TZ`, the
  `/etc/localtime` link or `/etc/timezone`; coordinates from the zone
  database's own `zone1970.tab`/`zone.tab`, else an area latitude plus a
  longitude from the UTC offset; `MARLIN_DAYBREAK_LATLON` overrides — and
  feeds the scene a `Sky` from the NOAA solar position algorithm for the
  current instant (a trailing hour or `cycle` on `/screensaver daybreak`,
  or `MARLIN_DAYBREAK_HOUR`, pins or sweeps today's hours instead).
  The scene keys everything on the sine of the sun's altitude: a sky
  palette of seven keyframes, the sun placed by azimuth (the viewer faces
  the equator; a tanh keeps the path in frame) and the moon as the
  anti-sun, both with radial glows, stars and mist fading in with the dark,
  drifting soft clouds tinted from the horizon color, tree grays darkening
  at night, and the sky mirrored and dimmed below the waterline as water),
  and a self-playing Pac-Man (`client/pacman.zig`, rules and wall-bounce
  ghosts after feiss' js1k 2019 entry, with a score-valued objective planner
  and maze-distance danger fields replacing the cursor keys; added over the
  original, after the arcade: four corner
  energizers that frighten the ghosts for thirty steps — Pac-Man hunts them,
  an eaten ghost walks home as eyes and comes back out — arcade scoring with
  the 200/400/800/1600 ghost run and the level's fruit appearing twice a
  board below the house, a "1UP" / "HIGH SCORE" header drawn with a 5×7
  pixel font and a footer of spare lives and level fruit, "READY!" before
  each life, and "GAME OVER" before a fresh game; the HUD takes two tile
  rows above the board and one below). Its maze is generated per board to fit the window's
  aspect, arcade style: a mirrored half-map of 3×3-tile cells whose 2×2 wall
  blocks are merged into small tetromino-like pieces; corridors are exactly
  the seams between different pieces, which makes dead ends impossible by
  construction (three closed seams around a lattice node force the fourth
  closed too); pieces on the center line may join their mirror; a ghost
  house with a ghosts-only door sits in the middle; the house row's edge
  tiles wrap as tunnels; a BFS soundness check retries a bad draw. `Game`
  is the board, `renderBackground` draws the static maze once per generation
  as an anti-aliased outline band following the wall shape (the arcade look,
  rounded outer corners from a rectangle-distance field), `renderPixels`
  adds dots and anti-aliased sprites gliding between tiles, and a cell
  `Engine` draws the same board with glyphs where graphics are missing.
  Demoscene framebuffers are 160–320 px wide with the window's pixel aspect
  (from the winsize report); the maze uses up to 16 px per tile, letterboxed
  to the window's aspect (height ≤ 720, width ≤ 1600). Transport: the main
  loop calls `transmit` before `draw`; each shipped frame is one Kitty
  `a=T` transmit-and-display under a fixed per-kind image id and placement
  id `p=1` (the protocol replaces a placement with the same image id and
  placement id; without one every display adds another, and a 60 fps game
  piled up thousands the terminal drew each frame until it stuttered),
  placed over the whole window with
  `c=,r=` so the terminal scales it, `q=2` so it stays quiet, `o=z` zlib
  when smaller, 4 KiB chunks — the probe's transport, which has survived
  every stress run. vaxis is kept out of graphics (the TUI clears
  `caps.kitty_graphics` after the capability query): its render deleted all
  placements and re-placed the image on every redraw, so game ticks and held
  keys re-placed an unretransmitted image ~60×/s, the one traffic shape the
  surviving probe stream never had and the leading suspect for Ghostty
  1.3.1 dying under marlin alone — confirmed 2026-09-07: with the churn
  gone, two minutes of a 60 fps game (~4 MiB/s) and a 14 MiB/s raw
  stress run both left the terminal flat. A wire budget of 10 MB/s
  (`pixel_effects.wire_budget_bytes_per_second`; `MARLIN_WIRE_BUDGET`
  overrides it, 0 for none) is a courtesy cap that lets every effect ship at
  its base rate — Pac-Man 30 fps, daybreak (720×405 at most) 10 fps, orb
  (the same envelope) every 60 Hz tick, and the demoscene scenes
  (320 px wide) at 30 fps — and still
  reins in a runaway scene.
  Placements use the default z-index (above text) because terminals disagree
  on where negative z sits relative to an explicit cell background.
  Capability comes from `vx.caps.kitty_graphics`; without it Tetris and Pac-Man
  run their cell renderers and the other pixel kinds start as their `fallback()`
  cell sibling, each with a notice, and a transmit failure mid-run degrades the
  same way. Pixel kinds are `fullScreenOnly`: a transient `/animate` of those
  runs opaque. The usage strings for
  `/animate` and `/screensaver` choices are generated from the kind list.
  `/animate <effect>` renders a finite 30 FPS burst through blank cells,
  preserving UI glyphs; `/screensaver [effect]` runs the same engine
  continuously as an opaque full-viewport overlay. Tetris is manual-only:
  `/screensaver tetris` and `/animate tetris` work, while `/config screensaver`
  and config-file validation reject it. Bare `/screensaver`, automatic
  activation, and normal-mode `gs` use `[ui] screensaver_effect` (default
  `"matrix"`). `gs` switches to insert mode before
  entering the saver; `Ctrl+Backspace` starts the orb from any mode (it needs
  the Kitty keyboard protocol to be told apart from Ctrl+H). A key or paste dismisses it and is consumed; mouse events
  are ignored and do not reset inactivity. `[ui] screensaver_after = "10m"`
  enables per-client inactivity activation; absent or `"off"` disables it.
  Daemon/provider activity does not count as user activity.
  Directory suggestions for `/cwd` and `/cd` are requested from the daemon,
  using the session cwd and the daemon's HOME. The TUI never scans its local
  filesystem for these completions. Replies are cached for the current input;
  Tab and arrow navigation can wait for a reply, while edits, session changes,
  and cwd changes invalidate stale replies. This works across remote transports.
  `/cwd <path>` changes the focused session's durable working directory while
  idle. `~` and `~/…` resolve against the daemon user's home; other relative
  paths resolve against the session's current cwd. The daemon requires an
  existing directory, canonicalizes it, and broadcasts the new value. Native
  turns and guest turns use that value on their next start/resume.
  Bare `!` opens a persistent local shell tab. `! <command>` runs one
  command through the same local daemon. The client associates the command
  with its originating session and omits it from the standalone tabs across
  connected hosts. Explicit shell splits keep their own pane. Both use the session directory
  locally or the TUI's launch directory over `--remote`. The TUI draws
  the conversation above the occupied terminal rows without changing the
  PTY size or the session's reading position. Full-screen programs and
  shells with scrollback use the full grid.
  `!!` and `!! <command>` use the session daemon and record a transcript.

  The [local tab client](../src/client/local_shell.zig) probes the Unix
  socket off the UI thread, starting a daemon only on explicit open.
  A separate connection watches the standalone catalog and attaches to
  the visible shell. The session subscription stays live. Messages from
  both connections share the bounded reader queue with distinct tags so
  overlapping shell IDs cannot route input or output to the other host.
  Standalone shells use session ID zero, participate in graceful daemon
  handover and bypass the SQLite transcript and recovery paths.

  `!rb` rebuilds the attached daemon side, `!rb client` rebuilds only the local client
  (or `!rbc`) rebuilds only the local client, `!rb both` rebuilds both, and `!c` copies the
  last output.
  Plain text + `Enter` starts a turn when idle and queues steering
  while an agent turn is active; a leading space sends text that begins
  with `/` or `!` verbatim (`!cmd` and `! cmd` are both shell escapes). `Esc` enters Vim normal mode; `Ctrl+C`
  interrupts the active turn. Native-only harness verbs (`/compact`,
  `/sandbox`, session `/network`) must refuse on a guest session rather
  than no-op or fail internally (Guest-first control plane, §1). `/effort` is
  forwarded as `claude -p --effort`. `/model` may cross the wall; the next
  turn runs the new regime.
- Tool blocks render collapsed by default (name + one-line summary + status),
  expand on demand. Approvals render as inline prompt cards.

### Idle session recaps

Idle recaps: the TUI requests a recap after three minutes without transcript
changes or user input following turn completion. A bounded daemon worker makes
one tool-free summarization request, using the compaction model or a native
session/default model. For a failed turn, Marlin skips the model and
reports the failure with the latest request from that turn when available.
Earlier answers and partial results are excluded. Recaps are cached by
session and transcript sequence (up to 64 entries per daemon lifetime),
kept outside the block log and model context, and discarded if work
resumes before the result arrives. Provider
failure or unavailable native credentials falls back to a labeled last-exchange
excerpt. Recaps appear as local transcript notes and remain in scrollback when
the next turn starts. Escape retains its normal Vim behavior. Old daemons
do not advertise the `session_recaps` handshake capability, so new clients do
not request recaps from them. Background sessions are checked when focused;
closed clients do not schedule recap requests.

### Image / asset paste

**Status: image input shipped.** Bracketed paste is text-only, so complex
assets are grabbed out-of-band:

- **Capture (client).** Ctrl+V reads PNG data from NSPasteboard on macOS and
  `wl-paste`/`xclip` on Linux. `/attach <path>` and `marlin run --image <path>`
  accept PNG, JPEG, GIF, and WebP. Each staged TUI image inserts a compact
  `[image #N]` placeholder at the cursor; intact placeholders are display-only
  and are stripped from message text at submission. Capture happens in the
  client, never the daemon, preserving the correct clipboard boundary for a
  future remote transport.
- **Wire + store.** An input carries bounded base64 upload records. The daemon
  verifies MIME signatures and writes bytes to the existing content-addressed
  blob store; `user_msg.attachments` and `steer.attachments` carry only metadata and blob hashes.
  Replay therefore never inflates with base64.
  Images can accompany mid-turn steering, including while an approval is
  parked. Sending moves the image into the queue and frees the composer for
  further input. Steering blocks retain blob references atomically on persistence.
- **Context assembly.** OpenAI/OpenRouter and Anthropic requests map active
  attachments to native image content blocks. L1 removes old image bodies
  from active provider context while the durable blob remains available. The
  Claude Code and Codex routes materialize images as files on the daemon host
  and include their paths in the guest input, for new turns and live steering.
- **Tool images.** The MCP bridge includes the SHA-256 of the bytes it
  returned in the trailing text of a `show_image` result. Codex can clip
  the base64 inside a text block. For a successful Marlin `show_image`
  call with that truncation marker, the daemon can reread the original
  argument using the same protected-path, format and size checks. It stores
  the recovered blob only on an exact digest match. An intact image needs
  no reread. Explicit repeats get separate placements sharing one cached
  image. Ordinary reads of an already displayed attachment stay folded.
- **Rendering.** User cards show a durable `▣ name · mime · size` attachment
  row. On terminals with Kitty graphics, the transcript reserves whole cells
  and sends only the dimension that limits the image, or neither at native
  size. The terminal preserves the aspect ratio even when the last row is
  partly filled. Scrolling maps cell boundaries back to source pixels at
  that scale. The full-screen viewer uses the same sizing rules.
- **Known limitation (by design):** clipboard-image paste requires the
  client to run where the clipboard lives. Under `ssh box → marlin` the
  client is remote and the local clipboard image cannot reach it (no
  terminal protocol carries it); use attach-by-path, or the (v2) web/TCP
  client which makes the local machine the client again. Not a bug.

## 9. Config

`~/.config/marlin/config.toml` (focused TOML decoder; no YAML dependency).
When absent, Marlin atomically creates a sparse starter file selecting the
security-only `hagezi-tif-mini` network feed. Existing files are never rewritten:

```toml
[daemon]
socket = "default"            # or a path; "tcp:0.0.0.0:7777" enables token auth

[model]
default = "openrouter/anthropic/claude-sonnet-4-5"
compaction = "openrouter/google/gemini-2.5-flash"

[providers.openrouter]
api_key_env = "OPENROUTER_API_KEY"
sort = "throughput"           # throughput (default), latency, price, or null

[providers.local]             # any OpenAI-compatible endpoint
base_url = "http://localhost:8080/v1"
api_key_env = "NONE"

[providers.vercel]            # optional overrides for the built-in preset
api_key_env = "AI_GATEWAY_API_KEY"

[providers.litellm]           # defaults to http://127.0.0.1:4000/v1
api_key_env = "NONE"

[providers.requesty]          # any other OpenAI-compatible router
base_url = "https://router.requesty.ai/v1"
api_key_env = "REQUESTY_API_KEY"

[context]
output_headroom = 16000
compaction_headroom = 8000
inline_tool_cap = 8000

[theme]
# Default: no theme — semantic roles map to ANSI-16 and the terminal's own
# scheme colors everything. Both keys optional.
# scheme = "~/.config/marlin/themes/gruvbox.yaml"   # base16/base24 file
# [theme.roles]                                     # per-role overrides
# diff.add = "green"          # ANSI name…
# todo.active = "#e5c07b"     # …or truecolor

[approval]
default_mutating = "ask"

[permissions]
enabled = true                # canary-gated; legacy ask fallback when unavailable
# protected_paths = ["~/.config/acme/credentials"]

[network]
# Allow-by-default, managed network tools only. Values are comma-separated.
blocklists = "hagezi-tif-mini"
allow = "false-positive.example"
deny = "local-deny.example"

[[tools.exec]]
name = "deploy_status"
cmd = ["~/.config/marlin/tools/deploy-status.sh", "--json"]
description = "Report deploy status"
schema = '{"type":"object","properties":{}}'
mutating = false
parallel_safe = true
timeout_ms = 10000

[[mcp]]
name = "playwright"
cmd = ["npx", "@playwright/mcp"]
mutating = true                 # conservative default for every server tool
readonly_tools = ["snapshot"]  # exact remote tool-name overrides
mutating_tools = ["click"]     # wins over annotation/default

[skills]
directories = ["~/.config/marlin/skills", "~/.agents/skills"]

[hooks]
on_approval_needed = "~/.config/marlin/hooks/notify.sh"
on_session_done = "~/.config/marlin/hooks/notify.sh"
```

## 10. Dependencies (deliberate, few)

| Dep | Why | Risk hedge |
|---|---|---|
| std.http | HTTPS/SSE and bounded fetches through one daemon-owned pool | transport stays behind one interface |
| SQLite (C) | durable block/session/blob store and FTS5 transcript search | system-linked locally, embedded in releases |
| libvaxis (Zig) | TUI: input, mouse, OSC52, unicode width | active, Ghostty-adjacent |
| focused internal TOML decoder | config | only supported Marlin shapes; no runtime dep |
| std.json | strict parse + our lenient-repair layer on top | — |

Everything else: std. No async framework or custom allocator. Runtime-owned
objects use libc's process-wide allocator because their ownership deliberately
crosses threads; turn/block parsing uses arenas because blocks are write-once.
This avoids stranding small allocations in the ReleaseFast SMP allocator's
per-thread free lists when dispatcher allocations are freed by socket writers.

## 11. Testing strategy (from day one, zag-inspired)

- **Protocol golden tests**: recorded NDJSON daemon⇄client transcripts replayed
  against the daemon.
- **Provider fixture tests**: recorded SSE streams (happy path, mid-stream
  drop, malformed tool JSON, 429s) replayed into the dialect parsers. No
  network in unit tests.
- **Headless e2e**: `marlin run` against a scripted fake provider binary
  (speaks OpenAI wire format over localhost) exercising the full daemon path:
  tools, approvals (auto), compaction trigger, resume.
- **The eval escape hatch**: `marlin run --provider real` smoke suite, run
  manually/CI-nightly, never in the inner loop.
```
