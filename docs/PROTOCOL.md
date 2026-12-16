# marlin wire protocol

NDJSON over a unix socket. One JSON object per line, encoded as std.json's
tagged-union form: `{"<type>":{...payload}}`. Source of truth:
`src/core/proto.zig` (types) — this document records semantics.

Each complete record, including its newline, is capped at 32 MiB. Readers use
small scratch buffers plus bounded dynamic assembly, so scratch capacity is
never an accidental wire limit. Clients reject oversized outbound messages
before optimistic UI state; the daemon drains an oversized inbound record and
returns `err{line_too_long}` instead of silently dropping the connection.

proto_version: 6

## Connection lifecycle

1. Client connects to the socket (`$MARLIN_SOCKET` > `$XDG_RUNTIME_DIR/marlin/
   daemon.sock` > `~/.local/state/marlin/daemon.sock`). The daemon verifies
   peer UID (`getpeereid` / `SO_PEERCRED`) on accept.
2. First message MUST be `hello` carrying either the `0600` `<daemon.sock>.token`
   in `auth_token` (full client; `marlin _pipe` injects the remote host's token
   for `--remote`) or a per-session `MARLIN_BRIDGE_TOKEN` in `bridge_token`
   (guest approval/tool bridge scoped to its own `sid`). Anything else →
   `err{no_hello}` or `err{unauthorized}`; version mismatch → `err{version}`
   and the client should disconnect.
3. Daemon replies `hello_ok`. After that, messages flow freely both ways.
4. Disconnect is detected by EOF on either side. All client state
   (subscriptions) dies with the connection; sessions do NOT.

An accepted socket has two seconds to complete `hello`; the client shuts down
both directions and reports `DaemonHandshakeTimedOut` if a listener accepts but
never speaks. This prevents a wedged daemon from presenting a blank terminal.

Autostart: clients try to connect; on failure they spawn `marlin daemon`,
poll the socket (50ms × 100), then handshake. The daemon holds a single
instance with a non-blocking advisory lock beside the socket. Only the lock
owner may remove a stale socket and bind; crashes release ownership in the
kernel. Coordinated reboot retains both through worker teardown, then retires
them immediately before closing client connections and permitting autostart.

`hello_ok.network_configured` reports whether a blocklist or explicit deny was
requested, while `network_filtering` reports whether blocking rules actually
loaded. This lets clients distinguish an intentional opt-out from a configured
policy that failed open. Both default false when decoding an older daemon.

## Client → daemon

| message | payload | reply |
|---|---|---|
| hello | proto_version, client_kind, lifecycle_events?, auth_token?, bridge_token? | hello_ok or err |
| web_status | — | web_status_result{enabled,state,url,logs}; bounded companion operational log |
| web_control | enabled | ok/err; starts or stops the companion immediately (client persists `[web] enabled`) |
| web_pair | — | web_status_result carrying a fresh 6-digit phone pairing code |
| web_unpair | id | web_status_result; forgets paired device `id` and notifies web_devices_changed so open streams close |
| presence | kind: terminal/phone, active, sid?, page_id? | ok or err |
| session_create | cwd, model, effort?, title?, approvals?, request_id?, cwd_from_sid? | session_created{sid, request_id}; request_failed echoes request_id |
| session_list | include_archived?, lookup?, brief? | session_list_result{sessions}; archived omitted by default |
| input_history | sid?, limit? | input_history_result{sid,entries}; newest authored user/steer text within sid (up to 200); sid=0 explicitly requests global history (up to 1024) |
| search | query, sid?, limit?, request_id? | search_result{query,sid,hits,request_id}. sid=0 searches all sessions on this daemon, capped at 200 results |
| driver_profile | sid, args?, ticket? | driver_profile_result, requester only. Full clients can review the host profile. Accept and reject must echo the preview ticket. |
| diagnostics | sid, turn_limit? | diagnostics_result; bounded provider/TTFT and local-preparation summary plus the latest turn waterfall |
| cost_report | since_days? (default 7) | cost_report_result; compares Marlin guest spend against standalone vendor CLI logs on the daemon host |
| session_recap | sid, seq | session_recap{sid,seq,text,generated,retry}; idle turn recap for scrollback |
| session_git_status | sid | session_git_status{sid,cwd,branch,counts?}; cached local git branch and upstream ahead/behind counts |
| model_list | — | model_list_result{models, meditation_model?, pricing?, efforts?} with merged OpenRouter and installed guest catalogs (cached ~1h), empty on total fetch failure so clients fall back to favorites |
| otel_configure | endpoint?, traces_endpoint?, headers… | reconfigures OTLP export without a restart and persists it; err on failure |
| otel_status | — | the exporter's current status (endpoint, pending outbox, last error) |
| otel_enable | — | ok/err; resumes export from the saved endpoint/headers after `/otel off` |
| otel_content | enabled | ok/err; toggles opt-in GenAI content capture on exported spans (requires an active exporter) |
| setup_status | probe_guests? | setup_status_result with the daemon host's durable default and credential readiness; probe_guests opts into guest login checks that spawn vendor CLIs |
| setup_apply | sid, model, provider_name?, base_url?, api_key_env?, credential?, replace_empty_session? | setup_result after daemon-host credential/config persistence and provider resolution; credential is never echoed |
| session_watch | incremental? | initial session_list_result, then structural catalog updates; incremental clients receive session_upsert/session_remove, legacy clients receive refreshed snapshots |
| session_kill | sid | ok (sets the turn's cancel flag, denies pending approval) |
| session_archive | sid, archived? | ok; archives/restores the session and descendants, err{busy} if archiving active work |
| session_set_model | sid, model | ok, or err{busy} mid-turn. Native→guest (`claudecode/`, `codex/`, `muse/` or `agy/`) starts a native handover turn. Guest→other guest does the same after the daemon puts a native author on the session (the configured default, else the first native favorite); err{guest_switch} only when nothing native is configured. |
| session_set_effort | sid, effort | ok, or err{busy} mid-turn |
| session_complete_cwd | sid, typed, request_id | session_cwd_completions{sid, cwd, typed, request_id, matches}; directory arguments resolved on the daemon host, including its HOME; replies are requested only |
| session_set_cwd | sid, cwd | ok, or err{busy} mid-turn / err{bad_cwd}; relative paths resolve against the current session cwd, and the canonical existing directory is persisted and broadcast as session_upsert |
| session_rename | sid, title | ok; title normalized like auto-titles (first line, trimmed, capped) and broadcast as session_upsert |
| session_move | sid, before_sid? | ok; puts root tab `sid` just before root `before_sid` (last when null), renumbers every open root's `tab_order` 1..N and broadcasts each as session_upsert; err{no_session} unless both are open roots |
| session_group | — | ok; puts open roots of one group side by side (group = the git repository the cwd is in, shared by all its worktrees, else the cwd itself); each group takes its leftmost tab's place and keeps its tabs' order; renumbers and broadcasts like session_move |
| session_set_approvals | sid, approvals ("default" \| "auto") | persists per session before ok and publishes refreshed session metadata; applies to the RUNNING turn too — granting full access resolves a parked prompt immediately |
| project_permissions | sid, action ("show" \| "allow" \| "revoke" \| "clear", default "show"), path (default "") | owner-only root-session command; replies project_permissions_result{sid, project, write_roots}; canonical directory grants persist per checkout and apply to subsequent turns without changing session approval mode; protected roots/ancestors are refused |
| session_draft | sid, text | no reply; keeps the session's unsent composer text in the store ("" clears it) so it outlives the client. The TUI sends it when a tab is parked, before it exits (detach, quit, reboot, `!`), and as "" on submit |
| voice_status / voice_setup {engine,mode} / voice_setup_cancel / voice_set {enabled?,mode?} / voice_transcribe {request_id,audio_base64} | dictation for a `--remote` client (gated on hello_ok.voice): the daemon's machine holds the engine, model, and [voice]; the client only records. voice_status and voice_set reply voice_status_result; voice_setup streams voice_setup_progress then voice_setup_result; voice_transcribe replies voice_transcript (one clip at a time; a second gets err) |
| session_runtime | sid, value? (duration, "off", or "default") | session_runtime_result{sid,max_runtime_ms,uses_default}; omit value to query; persists per session and updates running guest deadlines |
| session_autocompact | sid, value? (tokens, "off", or "default") | session_autocompact_result{sid,tokens,uses_default}; omit value to query; per-session Claude Code auto-compact threshold |
| session_set_plan_mode | sid, enabled | ok, or err{busy} mid-turn; persists collaboration mode with the session |
| session_set_sandbox | sid, enabled | ok, or err when busy/unavailable, err{guest} on guest sessions |
| session_set_network_filtering | sid, enabled | ok, or err when busy/no policy loaded, err{guest} on guest sessions |
| sub | sid, from_seq, tail_limit?, before_seq?, around_seq?, replay_limit?, replay_done?, skill_catalog? | replayed blk×N, optional replay_done marker, then status once live; skill_catalog opts the connection into session_skills snapshots for subscribed sessions |
| unsub | sid | ok |
| blob_get | hash | blob_result{hash, bytes}; the uncapped tool output behind a truncated inline body (`!co`) |
| input | sid, text, request_id?, attachments? | ok/err echoing request_id; uploads bounded image media and starts a turn (idle), or queues a text-only steer while an agent turn is accepting them (running/awaiting approval); newly started root turns update the session title from the prompt's normalized first line, except generic follow-ups such as `commit it` preserve an existing title; steers and child turns do not retitle; compact, handover, and the atomic finishing edge return `err{not_steerable}` |
| unqueue | sid, id, request_id? | ok/err echoing request_id; takes one entry (by its `queued` id) out of the session's queue, live or held by a pause, before a turn takes it. `err{not_queued}` when it is already gone (delivered, or taken back by another client). Every subscriber then gets the shorter `queued` |
| council_list | — | council_list_result with every configured [[council]] roster |
| council_set | name, models[] | council_list_result after atomically persisting the (new or replaced) [[council]] table to config.toml |
| council_remove | name | council_list_result after atomically removing the table; err{council} when unknown |
| plan_clear | sid, request_id? | plan_clear_result{sid,cleared,request_id}; idempotently completes the latest unfinished durable execution plan |
| plan_accept | sid, request_id? | ok/err; leaves Plan mode and starts a synthetic implementation turn from the latest proposal |
| plugin | command{action, argument}, optional sid/cwd | plugin_result{ok, message}; async daemon worker; actions list, marketplace_add/update/remove, install, uninstall; sid resolves the session cwd, otherwise cwd resolves relative local Git sources |
| mcp_list | — | mcp_list_result with per-server readiness, tool count, and discovery error |
| mcp_add | name, cmd[] or url | mcp_list_result after atomically persisting config and rebuilding extensions; err{busy} while any turn is live |
| mcp_remove | name | mcp_list_result after atomically persisting config and rebuilding extensions; err{busy} while any turn is live |
| mcp_login | name, callback? | initiates or completes OAuth sign-in for a remote Streamable HTTP MCP server; posts sign-in URL/result via mcp_note |
| mcp_logout | name | clears saved OAuth tokens for `name` and updates server status |
| ui_set_tab_bar | enabled | ui_config_result{tab_bar, bell, stream_pacing, brief_replies, screensaver_after_ms, screensaver_effect} after daemon-serialized atomic persistence to config.toml |
| ui_set_bell | enabled | ui_config_result with all UI preferences; `[ui] bell` — BEL on a non-focused approval |
| ui_set_stream_pacing | enabled | ui_config_result with all UI preferences; `[ui] stream_pacing` — reveal a streaming reply row by row at 60 fps (default off: finished lines show at once) |
| ui_set_brief_replies | enabled | ui_config_result with all UI preferences; `[ui] brief_agent_replies` — a message that starts a turn in another session asks it to end with one short line for the user (default on) |
| ui_set_screensaver | after_ms, effect? | ui_config_result with all UI preferences; whole seconds only, persisted as canonical `Ns`, `Nm`, or `Nh` plus `screensaver_effect`; zero means `off`, and an omitted additive effect defaults to `matrix` |
| mcp_restart | name | mcp_list_result after rediscovery; failure is reported as server health, not daemon failure |
| mcp_reload | — | mcp_list_result after atomic registry replacement; old registry survives invalid config/build failure |
| mcp_token_create | name, scopes ("read", "act", "read,act") | mcp_token_created{id, name, scopes, token}, the only time the token is sent; err{mcp_token} for a bad or taken name |
| mcp_token_list | — | mcp_token_list_result{tokens[]{id, name, scopes, created_ms}} |
| mcp_token_revoke | which (id or name) | mcp_token_list_result; attention watchers get mcp_tokens_changed so open MCP listen streams re-check their token |
| agent_tool | request_id, sid, caller?, name, args_json | agent_tool_result; a session's agent (sid) through the `cc_approve` bridge, or with sid 0 an assistant outside Marlin named `caller` (the MCP server), which also gets `attention`, `approve`, and `answer` |
| attention_watch | — | no reply; then attention{seq} each time the attention log grows |
| approve | sid, approval_id, decision | ok (first decision wins; stale ids ignored) |
| question_answer | sid, question_id, answer | ok; resolves a parked question_request (empty answer dismisses) |
| cc_approval | sid, tool, args_json | cc_approval_result — immediately when policy auto-allows/denies (read-only guest children deny writes outright), otherwise after a human answers the parked approval_request; sent by the `marlin cc_approve` bridge |
| cc_question | sid, question, options_json | cc_question_result{sid,answer?}; forwarded by `marlin cc_approve` to park a guest `ask_user` prompt on Marlin's picker |
| session_compact | sid | ok; runs L2 compaction on a turn-like lifecycle (running → idle), err{busy} mid-turn, err{guest} on guest sessions |
| interrupt | sid, report? | ok, or interrupt_result with phase/elapsed diagnostics when report=true (cooperative cancel; also denies a pending approval) |
| session_pause | sid?, all?, force? | persist pause intent for an active root and its children; ok acknowledges the request, status.pause advances from pausing to paused after workers stop |
| session_resume | sid?, all? | resume manually paused roots; idempotent for already idle sessions, err{busy} while an addressed session is still pausing |
| reboot | force?, suspend_sessions?, handover?, build? | with suspend_sessions=true, checkpoint active roots for automatic continuation after restart; otherwise retain legacy whole-turn drain/forced interrupt. Acknowledge, finish teardown, retire listener/lock, then close — EOF is the requester's cue to re-exec. With handover=true (hello_ok.handover): ok at once, then a graceful handover (ARCHITECTURE.md §Graceful handover); this connection closes when the successor accepts on the socket, or gets err{handover} if it never got that far. build=true rebuilds the daemon's checkout first |
| handover_watch | — | no reply; this connection is moved across a graceful handover: it receives daemon_notice and daemon_handover{token}, then is closed |
| handover_arrived | token | no reply; sent to the successor after resubscribing. The predecessor exits once every token it handed out has arrived (or `[reboot] handover_wait` passes) |
| shutdown | — | optional daemon_stopping notice, ok, then clean teardown and connection close |
| gc | expire_before_ms? | gc_result (orphan blobs, expired blobs, bytes reclaimed, pruned_telemetry_turns); holds the store's connection mutex across its transaction |
| shell_open | request_id?, sid?, cwd?, cols, rows, cell_width?, cell_height?, theme?, command?, follow_size?, capture? | shell_opened then shell_snapshot; starts or attaches to the session shell (`hello_ok.remote_shell`). Standalone connections open a fresh shell with `sid` zero and an absolute `cwd` |
| shell_attach | request_id?, shell_id, cols, rows, cell_width?, cell_height?, theme?, follow_size? | shell_opened then shell_snapshot; attaches to a running shell; `follow_size` tracks the shell's current size until this viewer types |
| shell_theme | shell_id, theme | no reply; updates the shell's default terminal palette (OSC 4/10/11 replies) |
| shell_detach | shell_id | ok; stops viewing while leaving the shell running |
| shell_list | standalone? | watch the session shell catalog by default. With `hello_ok.standalone_shells`, `standalone=true` selects the independent local shell catalog for listing, opening and attaching on this connection |
| shell_input | shell_id, data_base64 | no reply; forwards keystrokes/pastes to the PTY (attached viewers only) |
| shell_resize | shell_id, cols, rows, cell_width?, cell_height? | no reply; resizes the PTY and notifies `follow_size` viewers via shell_resized |
| shell_ack | shell_id, bytes | no reply; flow-control ack for consumed shell_output bytes |
| shell_close | shell_id | ok; hangs up the shell for all viewers |

`session_create.approvals`: `"default"` (mutating tools ask) or `"auto"`
(everything auto-approved — what `marlin run` uses; `--ask` opts back in).

With `effort` set to `"auto"`, the provider chooses its default. Codex models
can advertise their own effort names, including `ultra` and `persistent`.
Marlin stores the selected name as a string, including across reattach.
When levels are unavailable the picker offers `auto`, `none`, `minimal`, `low`,
`medium`, `high`, `xhigh`, and `max`. Support varies by model. Claude Code
maps the value to `claude -p --effort` (with `none`/`minimal` becoming `low`).
Codex sends it as the app-server turn effort. Antigravity sets it as agy's
thinking level when the model offers one (`none`/`minimal` becoming `low`,
`max` becoming `xhigh`). `auto` omits the guest override.

Guest vs native is a session regime (ARCHITECTURE.md), not a `SessionKind`.
`kind` remains hierarchy (`root`, `task_child`, `review_child`). The guest
adapters persist Claude Code stream-json, Codex app-server items, or ACP
session updates from agy as ordinary
blocks. Guest approvals are multiplexer UX, not Marlin tool dispatch.

`sub.from_seq`: 0 = live-only. N ≥ 1 = replay stored blocks with seq ≥ N
first, then live. Clients that reconnect pass last_seen_seq + 1.

`sub.tail_limit`: when non-zero, replay only the newest N stored blocks in
ascending transcript order (the daemon caps N at 512). With `before_seq=N`,
the window is additionally restricted to blocks with seq < N. This keeps both
initial attach and backwards scrollback independent of session length: Marlin
requests 96 blocks at a time and atomically prepends another page when the
user reaches the loaded top. Every bounded replay ends with
`replay_done{oldest_seq,newest_seq,has_older,turn_prompt?,plan_items,plan_pinned}`.
When the newest page starts partway through a running turn, `turn_prompt`
can carry its opening user block for display. It does not count toward the
page or change either cursor. Clients can ignore it when reading scrollback.
`plan_items` carries the latest durable plan revision independently of the
bounded block window. `plan_pinned=false` means the plan is complete and belongs
in transcript history instead of being restored above the input.

`sub.around_seq`: with `tail_limit`, requests a bounded window centered on a
durable match. It cannot be combined with `from_seq` or `before_seq`. A centered
page reports both `has_older` and `has_newer`; clients page forward from
`newest_seq+1` before the daemon makes the connection live, preserving the same
gap-free handoff as reconnect replay.

`sub.replay_limit`: when non-zero with `from_seq`, replay at most 512 blocks
forward and return `replay_done{...,has_newer,forward:true}`. If `has_newer` is
true the client requests the next page from `newest_seq+1`. The daemon does not
make that connection live until the final page: because replay and fan-out share
the dispatcher, the final durable query → subscription handoff is gap-free.
Forward and tail pages also target a 4 MiB encoded-byte budget (one exceptional
record may consume a page alone), so a handful of large pastes cannot overflow
the bounded client outbox.

`sub.replay_done`: requests the same terminal marker for a normal from-seq
replay. It defaults false so a new daemon never sends an unknown union tag to
an older client. Older daemons ignore the additive request fields; the client
still gets a correct, possibly unbounded replay.

`input.request_id` is an additive client-generated correlation id. For every
non-zero id the daemon sends exactly one terminal `ok` or `err` carrying the
same id, including load/allocation/start failures that previously escaped as
dispatcher logs. This lets a client optimistically render immediately, then
remove only the rejected echo and restore its prior state. Zero is the legacy
untracked value; all three fields default to zero when talking to older peers.
Inputs within 4 KiB of the 32 MiB record ceiling are rejected with
`input_too_large`: the persisted block envelope is slightly larger than the
command envelope, and every accepted message must remain replayable.

`blk.reasoning.commentary` defaults to false. True marks the model's
deliberate mid-turn narration (content emitted alongside tool calls), which
clients keep visible; false is the raw provider reasoning stream, which
clients fold out of the default transcript (some models draft entire replies
inside it). Blocks persisted before the field decode as raw reasoning.

`blk.user_msg.synthetic` defaults to false. When true, the text is internal
model context rehydrated after compaction: clients render a compact note and
must not treat it as user-authored input or add it to command history. For
compatibility, clients should recognize the legacy
`[rehydrated after compaction]` prefix as synthetic too. `compaction.summary`
is likewise model context; transcript UIs render only a compaction marker.

`session_archive.archived` defaults to true. Archiving is durable and
non-destructive: blocks and blobs remain available, but archived sessions are
read-only and omitted from ordinary list/watch snapshots. Send `archived:false`
to restore the hierarchy. Parent archive/restore operations include all
descendants.

`otel_configure {endpoint,traces_endpoint,headers}` atomically replaces the
process-local exporter. Empty endpoints disable export. Values are intentionally
non-durable and should be sent only over the same-user Unix socket or SSH pipe;
the TUI collects headers in a masked prompt outside command history and the
transcript. Responses expose only the enabled bits. `otel_status` reads them
without changing configuration. `otel_content {enabled}` toggles opt-in GenAI
content capture on the active exporter (error when none is configured); the
flag is read at export time, so it covers everything still in the outbox.

## Daemon → client

| message | when |
|---|---|
| daemon_stopping | deliberate shutdown, only for clients that opted into lifecycle_events |
| daemon_handover {token} | to handover watchers: this daemon is being replaced; the connection closes next. Reconnect, resubscribe, then send handover_arrived with the token |
| daemon_notice {text, err} | to handover watchers: a restart's progress (`restarting Marlin…`) or why it was abandoned (err=true) |
| hello_ok | handshake; pause_resume advertises durable suspend/resume support (default false), hostname identifies the daemon host (default empty), handover that reboot.handover and handover_watch are served (default false) |
| session_created | reply to session_create |
| session_list_result | reply to session_list |
| input_history_result {sid,entries} | reply to input_history; each entry carries sid, seq, timestamp, and full authored text for client-side fuzzy matching |
| draft {sid,text} | after `sub`'s status, only when the session has a kept draft (see session_draft); the TUI fills an empty composer and ignores a late copy of a draft the user cleared. The cached view remembers the last cleared draft by fingerprint until a different draft replaces it or the view is evicted. Identical text recreated elsewhere can therefore be suppressed during that period. |
| queued {sid,items} | the session's whole input queue, oldest first, each `{id, input}`: steers waiting for the running turn, then input a pause holds until /resume. Sent after `sub`'s status when non-empty, and to every subscriber after each change (an empty list clears it). When a turn takes an entry, its durable steer block comes first, then the shorter queue. Clients show the queue from this, not from their own sends, so every device agrees |
| voice_status_result {enabled,engine,mode,host,ffmpeg,engines} / voice_setup_progress {done,total} / voice_setup_result {ok,msg} / voice_transcript {request_id,text,err} | replies to the voice_* requests above; progress arrives as the model downloads, one message per percent |
| search_result {query,sid,hits,request_id?} | echoes the request ID for matching delayed replies. Each hit carries session/block identity, kind, location, timestamp, and an FTS-highlighted snippet |
| meditation_status | Host-wide running state for authenticated full clients receiving lifecycle events. Background completion can report updated or failed. The hello reply includes meditating for reattachment. |
| driver_profile_result | sid, text and optional 32-byte review ticket covering the Git base and proposed snapshot. Local display only. |
| diagnostics_result | reply to diagnostics; aggregate provider/TTFT, measured local-preparation, and legacy pre-provider percentiles/outliers; latest provider/tool waterfall includes setup, context-load/SQLite-wait rows/bytes/VM steps, assembly, and body serialization; contains no prompt or tool content |
| cost_report_result | reply to cost_report; per-model guest usage/cache/cost breakdown plus costliest Marlin Claude Code sessions |
| session_recap {sid,seq,text,generated,retry} | reply to session_recap |
| session_git_status {sid,cwd,branch,counts?} | reply to session_git_status |
| session_autocompact_result {sid,tokens,uses_default} | reply to session_autocompact |
| web_devices_changed | broadcast to companion listeners when a phone is unpaired so open streams close immediately |
| mcp_note {name,text,err?} | progress/URL/error note during `mcp_login` OAuth flow |
| gc_result | reply to `gc` with orphan/expired counts, reclaimed bytes, and pruned telemetry turns |
| otel_status_result {enabled,content} | reply to `otel_status`, `otel_configure`, or `otel_content`; never includes endpoint headers |
| session_upsert {session} | one added/restored/changed catalog row for an incremental session watcher |
| session_skills {sid,cwd,skills:[{name,description}]} | completion catalog on subscription, cwd changes, successful plugin operations, and extension reload; only for clients opting in via sub.skill_catalog |
| session_remove {sid} | one archived catalog row removed from an incremental session watcher |
| blk {sid, b} | a block was persisted (replay AND live fan-out) |
| delta {sid, turn_id, text} | streaming assistant text (ephemeral) |
| reasoning_delta {sid, turn_id, text} | provider reasoning stream (ephemeral, rendered separately from assistant text) |
| stream_status {sid, bytes, quiet_ms} | stream liveness while receiving from the provider: cumulative body bytes this round + ms since the last visible delta; throttled to ~1/s (ephemeral) |
| replay_done {sid, oldest_seq, newest_seq, has_older, has_newer, forward, turn_prompt?, plan_items, plan_pinned} | requested replay page finished; bounded clients page backward with `has_older` or forward with `has_newer`; the final page restores the latest plan only while it remains pinned |
| status {sid, state, phase?, turn_ms?, phase_ms?, usage_credits?, guest_pid?} | session state change: idle/running/awaiting_approval/err/done; active-turn elapsed fields let reconnecting clients restore stable total/current-phase timers; `guest_pid` is the guest server process serving the session (Muse Code's `muse serve`), 0 once it exits; absent fields mean no update |
| approval_request {sid, approval_id, call_id, tool, args_json} | a mutating tool call parked on the gate; answer with `approve` |
| question_request {sid, question_id, question, options} | an interactive `ask_user` question parked on the question gate; answer with `question_answer` |
| cc_question_result {sid, answer?} | reply to `cc_question` (null when dismissed) |
| session_meta {sid, tokens_in, tokens_out, context_used, context_limit} | after each turn; ALWAYS sent before the closing status. context_* feed the status-bar gauge (0 = unmeasured) |
| model_list_result {models, meditation_model, pricing, efforts} | The host’s selected meditation model is optional for older daemons. `pricing` optionally supplies input/output USD per million tokens and a tiered-rate flag keyed by model id |
| setup_status_result | reply to `setup_status`; reports setup completion, default model/effort, native credential presence, and guest install/login state on the daemon host |
| setup_result {model,session_updated} | reply to `setup_apply`; confirms the durable default and whether a fresh empty placeholder session was updated directly |
| interrupt_result {sid, active, already_requested, request_count, pending_ms, phase_ms, phase} | opt-in cancellation acknowledgement; reports the current starting/context/provider/approval/tool/child/compaction/finishing phase and its age; repeated interrupts also report elapsed cancellation time |
| ok {request_id?} | generic ack; non-zero for a correlated input reply |
| err {code, msg, request_id?} | bad_msg, no_hello, unauthorized, version, no_session, busy, archived, bad_approval, approval_pending, reboot_pending, handover, restarting (a request reached a daemon mid-handover), line_too_long, response_too_large; non-zero for a correlated input rejection |
| shell_opened {shell_id, request_id?, command?} | reply to `shell_open` / `shell_attach` |
| shell_snapshot {shell_id, data_base64} | full libghostty-vt terminal snapshot sent on attach or catch-up |
| shell_output {shell_id, data_base64} | live PTY output chunk; acknowledge with `shell_ack` |
| shell_signal {sid, shell_id, kind, title, body, progress, percent?} | BEL, OSC 9/777 notification, or OSC 9;4 progress from any running shell (sent to session watchers) |
| shell_resized {shell_id, cols, rows} | geometry update sent to `follow_size` viewers when another viewer resizes the shell |
| shell_exited {shell_id, code?, signal?, output?} | shell process terminated (code and signal are null when inherited across a handover) |
| shell_list_result {shells} | reply to `shell_list` and push updates when shells open, exit, change titles or directories, or start or finish foreground commands |

Shell list entries and session summaries carry an optional `shell_running`
boolean for foreground command activity. A missing or null value means
unknown. This is independent of the agent's `running` flag. The daemon
uses OSC 133 command boundaries, falling back to PTY job control when
the shell does not report commands. One-shot commands stay active until exit.

Each entry in `session_list_result.sessions` includes `sid`, `title`, `title_locked`, `cwd`,
`model`, `effort`, persisted `status`, `created_at`, whether the session is
currently `running`, and the effective `sandboxed` and `network_filtering`
states. `title_locked` is true for explicit renames and defaults to false for
older daemons. Session upserts carry the same flag. M6 hierarchy fields are
`parent_sid` (null for roots), `kind` (`root`,
`task_child`, or reserved `review_child`), `parent_block_id`, and `max_rounds`.
`guest_pid` is the guest server process serving the session right now (Muse
Code's `muse serve`), 0 when none runs. `tab_order` is a root's place in the
tab strip once moved (session_move); 0 means never moved, and such roots
follow the placed ones by `created_at`.
`archived` is true only in inclusive list results. Older clients may ignore
these fields; older entries decode as active roots.

`model_list_result.models` remains the compatibility source of registry-form
model ids. `pricing` is additive and may be empty: clients must treat a
missing rate as unknown, never as free. OpenRouter's per-token catalog rates
are normalized to USD per million tokens by the daemon.

The optional `efforts` array pairs each `model` id with its ordered `levels`.
The daemon takes Codex levels from `model/list` and fills gaps from
`models_cache.json`. It ignores duplicates, `auto` and malformed tokens.
Effort names fit in 32 bytes and contain ASCII letters, digits, hyphens or
underscores. The client adds `auto` first. Missing or empty levels keep the
fallback choices available to clients of older daemons.

`sid` remains the durable numeric protocol identity. Clients derive the
human-facing session handle from it (domain-separated SHA-256, eight hex
characters unless collision extension is needed) and resolve unique prefixes
locally against an inclusive session list; the daemon protocol itself does not
trade readability for a second identity or a storage migration.

## Approval flow (M2)

1. Turn thread hits a mutating tool call in an `approvals="default"` session.
2. The turn thread arms the gate, then `approval_request` fans out to ALL
   subscribed clients and session-watch clients; session status flips to
   `awaiting_approval`. The turn thread then parks. Arming before publication
   means an immediate answer cannot be lost.
3. Any client answers with `approve{approval_id, granted|denied}`. First
   decision wins; later/stale answers get `ok` but are ignored.
4. An `approval` block is persisted with the decision; status returns to
   `running`; execution continues (granted) or the tool result is a denial
   error the model sees (denied).
5. `interrupt`/`session_kill`/daemon shutdown deny the pending gate so the
   turn never hangs. No timeout otherwise — parked is a feature (phone hook
   in M5 surfaces it).
6. The daemon retains the complete live request until resolution. `sub`
   replays it for a focused reconnect and `session_watch` replays background
   requests, so `awaiting_approval` always has an actionable card.

## Ordering guarantees

- Per session, `blk` messages arrive in seq order (single dispatcher thread).
- `delta`s are interleaved between `blk`s but carry no ordering promise
  beyond arrival order; they are presentation sugar. Blocks are truth.
- End of turn is: `session_meta` then `status{idle|err}`. Clients treating
  status as end-of-turn will already have the usage numbers.
- A correlated `input` receives one `ok` or `err` with its request id. Session
  status and durable blocks may precede the `ok`; `err` means no turn/steer was
  accepted for that request.
- An acknowledged steer is polled both between rounds and after a tool-free
  provider response. The turn atomically closes steering only while the queue
  is empty, so input cannot disappear into the final-poll/turn-done edge.
- `guest_activity` is a complete ephemeral work-tree snapshot despite its
  compatibility name. It fans to both the focused subscriber and global
  `session_watch` clients; an empty snapshot clears that session. A new
  watcher receives the current non-empty snapshots after its session list.
- Replay (`sub` with from_seq ≥ 1 or tail_limit > 0) and its requested marker
  complete before any live message for that session reaches the client. A
  partial forward page is not subscribed at all; the final page and live
  registration are one serialized dispatcher operation.

## Slow clients

Each memory-backed client outbox is capped at 64 MiB (two maximum records). If
a client stops reading and crosses the cap, the daemon shuts down its socket
and releases the queue; reconnect replays durable blocks with `from_seq`.
Blocks are therefore never silently dropped while daemon memory remains
bounded. Teardown calls `shutdown(2)` before joining both the writer and reader
threads, so a kernel-blocked write cannot wedge daemon shutdown or leave the
socket owned by a zombie process.

## Testing

- Unit round-trips: src/core/proto.zig tests.
- Live behavior: e2e scenarios drive `marlin run` (a real protocol client)
  against the daemon with the fake provider behind it.
- TODO (from docs/TESTING.md M1 rules): scripted protocol-client mode in the
  e2e runner for golden transcripts (multi-client fan-out, replay, steer).

### Daemon identity and stop confirmation

`hello_ok` optionally includes `daemon_pid` (u64), `daemon_exe` (string), and
`daemon_started_at_ms` (i64), in addition to `daemon_exe_mtime_ms`. Missing
fields default to zero/empty for older daemons. Identity comes from the daemon
serving the connection, including over SSH.

Shutdown/reboot `ok` acknowledges acceptance. Current clients also wait for
EOF on that connection before declaring retirement; EOF without an ACK is
uncertain and fails. A timeout fails visibly without claiming that the pending
request completed. A pending reboot is cancelled if its requesting client
disconnects before quiescence; any reboot suspension intents become manual pauses.
`status.pause` and `SessionInfo.pause` are additive `none`/`pausing`/`paused` fields
(default `none`), preserving the existing SessionState enum for older clients. The daemon flushes the shutdown ACK before
closing client sockets. Clients may opt in with
`hello.lifecycle_events = true` (default false).
After receiving the ACK, a stop client half-closes its command direction. This
leaves daemon output readable and lets the remote `_pipe` stdin pump terminate,
so SSH can carry the daemon-side EOF back without a circular wait.
The daemon sends `daemon_stopping:{}` before deliberate shutdown, including
SIGTERM, only to opted-in clients. The TUI exits instead of entering its
crash-reconnect/autostart path. Reboot does not send this notice: other attached
TUIs should reconnect to the replacement. Old clients receive no unknown tag
and may still autostart after shutdown; upgrade/detach them before stopping.

## Companion presence

`presence` is additive in protocol 6. Terminal leases use the socket client id
and are removed on disconnect; phone leases use a per-page nonzero `page_id`
because HTTP commands have short-lived daemon connections. Active leases last
30 seconds and clients renew every 10 seconds. `active:false` releases the
lease immediately. The table holds at most 128 leases; exhausted capacity
returns `err{presence}` rather than displacing live leases.

Any active terminal suppresses phone pushes globally. A visible phone session
suppresses pushes for that session. The TUI reports activity while focused and
within two minutes of interaction (including focus-in); quiet reading past
that threshold counts as idle. The dispatcher filters completion/failure and
approval events; the optional worker checks presence again before delivery.
Suppressed events are not queued for later. See [MOBILE.md](MOBILE.md).

`sub.prompt_history_limit` (default 0) opts into an `input_history_result` for
that session independently of the replay window, capped at 200 prompts and
2 MiB of text. Replies include `sid` (default 0 for older daemons); clients
route delayed replies to that session rather than whichever tab is active.

### Session lookup and shell output

- For `/search --all`, the TUI fans out one `search` per connected host.
  Each daemon echoes the supplied `request_id`. When talking to older
  daemons that omit it, the TUI also checks the query and session scope.
- With `include_archived`, `session_list.lookup` requests one matching row
  plus `known_ids` for global handle uniqueness. Ambiguity returns the full
  catalog. `brief` requests just the fields printed by `ls`. Both hints
  default off and clients also accept full results from older daemons.
- `setup_status_result.home` is the daemon's home. A remote client needs an
  absolute value before creating its first session.
- `hello_ok.shell_capture` advertises standalone commands and optional
  `shell_open.capture`. Only the opening viewer receives the plain text in
  `shell_exited.output`. Clipboard intent stays client-side. A remote shell
  still writes the normal transcript. Standalone shells have no session.
