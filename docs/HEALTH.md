# Marlin daily-driver health

Start with the first open item. Keep the measurements below dated. When closing
an item, record the change, regression test and verification here. For speed
work, keep the old numbers and add the new ones from the same workload.

## Engineering backlog

| Rank | Open work | How to tell it is done |
|---|---|---|
| 1 | Longer guest and SSH runs | Measure repeated guest turns on one store and real network interruptions. Current fixtures use isolated stores and an SSH stand-in. |
| 2 | Linux memory and terminal latency | Compare allocators on longer runs. Review the first Linux terminal report alongside catalog timing. |
| 3 | Attach latency under load | Repeat the [attach measurements](#attaching-to-a-populated-daemon) on a controlled host. Trace slow launches through the PTY and first render. |

## Typing latency on 2026-12-16

The [client](../src/client/tui.zig) sorts root indices when the session
catalog changes. It keeps one machine word per catalog row plus spare
capacity per host. Focus and activity still update every frame. When only
activity markers fit, [drawing](../src/client/draw.zig) skips Unicode title
measurement and writes each marker directly into its cell. [Tests](../src/client/tui_test.zig)
cover wide labels, changing activity, moves without renames, removal and
mouse targets.

Client time in microseconds on the M5, from dequeue of a printable key
through the final terminal flush. Both builds used temporary timestamps
with Zig's awake clock. Each column gives median / p95 across 1,000 keys.

| Root tabs | c89e619 | With cached order and direct markers |
|---:|---:|---:|
| 2 | 61.6 / 63.8 | 61.9 / 63.6 |
| 250 | 106.0 / 111.1 | 64.6 / 66.5 |
| 1,000 | 226.1 / 443.9 | 72.1 / 74.7 |

Use the [benchmark fixture](../scripts/bench_frames.py) with 10,000 blocks
in each of two tabs, a 120×36 local PTY and the first tab active. Wait for
both the catalog and transcript, type `keyprobe`, then alternate `z` and
Backspace, waiting for the correct cursor position and synchronized output
end after each key. Discard 20 warmups and measure 500 insertions per run.
Run the baseline, the change twice, then the baseline again. Host load
varied, especially in the 1,000-tab baseline where the two p95s were 232
and 611 µs. Treat this as a local diagnostic. The [terminal benchmark](TESTING.md#terminal-performance)
also includes input delivery, PTY transit, Ghostty parsing and checking the
screen for the expected text.

### Typing immediately after a tab switch

The [standard benchmark](../src/testing/frames.zig) switches tabs before
each key sample. In a separate trace, one incoming message could occupy
the UI thread for about 310 µs while switching. Include keys handled
inside `pumpDaemonLines` when tracing this case. Timing only the outer
event loop misses some of the slowest keys.

Returning to a cached tab used to request the latest 200 prompts again.
Once a session-scoped reply has populated the editor, forward replay
already supplies new prompts. Use that path on a cached tab at the live
edge. Keep fetching history on first load, on an incomplete cache, on
tail reload after a gap and on explicit history search.

Local 250-tab p95 from sending `z` to finding `keyprobez` in Ghostty's
screen, 50 samples per run in the same order as above. With only the
tab drawing changes (`d15d505`), the two runs took 537 and 797 µs.
With history reuse they took 156 and 122 µs. A separate run during other
builds reached 1.00 ms with reuse. These are load-sensitive measurements.
The stripped executable stayed at 9,853,272 bytes.

With both changes, a repeat of the steady typing probe over 1,000
insertions per tab count measured 65, 67 and 75 µs at p95 for 2, 250 and
1,000 tabs respectively. Two 50-sample traces immediately after switching
among 250 tabs measured 107 and 95 µs at p95 from key dispatch to flush.
Neither trace saw a daemon message processed during those key frames.

### Incremental composition and cached tab navigation on 2026-12-16

For an ordinary edit with unchanged composer height, the [renderer](../src/client/draw.zig)
borrows only the editor rows from the current and previous Vaxis cell
grids. Vaxis positions the cursor relative to its last position for this
update. The terminal stays on the alternate screen. A full frame follows
when wrapping changes height, a menu opens or closes, an overlay is active,
or the same event drains daemon messages. This preserves application
updates and keeps screenshot capture on a complete frame.

Numbered shortcuts use the catalog's sorted root indices. Each host
contributes its displayed roots or one placeholder, then local shells
follow. Switching to a cached session still resubscribes for missed work.
Skill and Git replies use ordinary cell comparison. Forcing a complete
repaint on receipt of either can turn a tab change into a full screen of
redundant terminal writes.

[Unit coverage](../src/client/tui_test.zig) compares the grid and cursor
against a fresh full render after Unicode edits and covers tab order
across hosts. The [terminal test](../src/testing/tty_runner.zig) waits
for visible edits on the first and second lines and checks deletion of
a wide character before pasting.

Two paired rounds measured key handling through output flush with
temporary monotonic timestamps in safe builds. Each round ran bd449e0,
the candidate twice and bd449e0 again at 120×36 with 10,000 blocks in
each of two warm tabs. After 20 warmups per run, pool 1,000 insertions
or 500 alternating Alt+2 and Alt+1 switches per build. Each cell below
gives the median and p95 in µs. Both rounds ran under variable host load.

| Action | bd449e0 round 1 | Candidate round 1 | bd449e0 round 2 | Candidate round 2 |
|---|---:|---:|---:|---:|
| Insert, 250 tabs | 104 / 362 | 8 / 40 | 118 / 390 | 10 / 30 |
| Switch, 250 tabs | 281 / 1,059 | 76 / 147 | 485 / 4,865 | 201 / 1,211 |
| Insert, 1,000 tabs | 104 / 406 | 5 / 33 | 149 / 361 | 7 / 20 |
| Switch, 1,000 tabs | 1,167 / 3,964 | 85 / 216 | 1,114 / 3,626 | 84 / 257 |

The uninstrumented binary grew by 16,416 bytes to 9,869,688 bytes.
A separate 50-sample [terminal run](TESTING.md#terminal-performance)
at 250 tabs included PTY transport and emulation. Local typing measured
0.08 ms median and 1.75 ms p95. Tab switching measured 0.68 ms median
and 4.39 ms p95. A concurrent build competed for CPU. Local attach
and pipe tab and page p95 exceeded their targets. Repeat on a quiet
host before publishing terminal numbers. Verification passed 1,274
unit tests with one skip, 63 end-to-end scenarios and 14 terminal scenarios.

### SSH attach and reconnect on 2026-12-16

A remote TUI can now get its saved or explicitly requested tab, bounded
transcript and catalog in one application round trip. The existing
[frame benchmark](TESTING.md#terminal-performance) exercises this with
`zig build bench -- --resume --roots 1000 --samples 20 --rtt-ms 40`.
Authentication, retries and SSH keepalive settings are unchanged. An
archived tab, ambiguous handle or older daemon still needs client-side
selection or a separate subscription.

A separate local experiment put the system OpenSSH client between the
PTY and a disposable Go SSH peer using ephemeral Ed25519 keys. The peer
ran only the tested binary's `_pipe`. A relay delayed the encrypted
stream by 20 ms each way, including during login. Each build had two
runs of eight fresh SSH sessions after warmup, reversing build order for
the second pair. The terminal was 120×36 with 1,000 roots and 10,000
blocks in each of two tabs. These are per-run p50 values in milliseconds,
using the frame benchmark's nearest-rank convention.

| Endpoint | 96397d4 | With combined attach and on-demand frameworks |
|---|---:|---:|
| Saved transcript visible | 480, 486 | 431, 432 |
| Ctrl+S shows the right tab count | 483, 497 | 436, 436 |

The remaining time includes SSH negotiation, authentication, process
startup and terminal work. These small samples include host scheduling
noise and exclude Wi-Fi and remote shell startup. A separate forced
disconnect through a local pipe preserved a draft across reconnect
and two tab switches with both updated peers and both combinations
of an updated peer with 96397d4.

## Binary size and memory on 2026-12-16

The homepage uses the installed arm64 executables on an Apple M5 running
macOS 27.2.1 and a stripped local build of Marlin at `e780bd6` with
Zig 0.17.1. Measure the executable itself in bytes, following symlinks,
and divide by 1,048,576 for MiB. Ratios use the original byte counts.

| CLI | Build | Bytes |
|---|---|---:|
| Marlin | e780bd6 | 9,853,272 |
| OpenCode | 1.18.33 | 144,800,738 |
| agy | 1.5.25 | 262,077,584 |
| Codex | 0.177.3 | 286,956,688 |
| Claude Code | 2.1.347 | 325,017,088 |

For memory, use the [frame benchmark](../scripts/bench_frames.py) fixture
with 250 tabs and 10,000 blocks in each of two tabs. Enable the web
companion on loopback with push off. Attach to the first tab in a 120×36
PTY and sample when its final message appears. The last three rows below
come from a separate snapshot of two live Codex turns on the same machine.
Each range shows the two observed values per process.

| Process | Resident size (KiB) | Physical footprint (KiB) |
|---|---:|---:|
| Daemon | 16,432 | 9,137 |
| Terminal client | 13,056 | 6,833 |
| Web companion | 7,392 | 2,480 |
| Keeper | 4,368–4,848 | 2,352 |
| Approval bridge | 4,224–5,056 | 2,208–2,224 |
| Codex | 108,352–128,304 | 105,105–116,513 |

Read `ri_resident_size` and `ri_phys_footprint` together with
`proc_pid_rusage(RUSAGE_INFO_V0)`. RSS can count shared pages multiple
times. Footprint tracks the charge to each process and can include
compressed memory. Both vary with system load. In one keeper,
`vmmap -summary` showed 368 KiB of dirty or swapped stack pages across
five threads, 464 KiB of allocator metadata and 336 KiB of page tables.
At this baseline, the three 64 KiB buffers in
[keeper.zig](../src/daemon/guest/keeper.zig) were part of those stacks. The keeper journals guest traffic to disk.

The host was busy. Two 50-sample runs gave 90.75 and 106.83 ms local
attach p95, and 0.51 and 9.84 ms warm tab switch p95. Keep the dated
15 December latency results on the homepage. Repeat startup comparisons
on a quiet machine with equivalent first-screen conditions before publishing.

Run `node scripts/test-site-footprint.cjs` with the [browser test
setup](MOBILE.md#verification) to check that the homepage tables open
by default and fit narrow viewports.

### Keeper sizing experiment on 2026-12-16

A stripped standalone macOS arm64 test executable for [keeper.zig](../src/daemon/guest/keeper.zig)
was 273,688 bytes with Zig 0.17.1 in safe mode and the libc allocator. It
used the same journal, pipes, threads, guest launch and socket code. Its
entry point passed the arguments directly to `keeper.run`. Neither the
installer nor the production daemon uses this executable.

Run each variant twice with a temporary home, an empty journal directory
and `/bin/cat` as guest. Wait for readiness, connect to the socket, read
the PID, write a line, then sample the keeper on its data notification.
Close guest stdin through the socket and wait for exit. The two samples
gave the following ranges in KiB.

| Executable | Resident size | Physical footprint |
|---|---:|---:|
| Existing Marlin running `_keep` | 6,720–6,752 | 2,368–2,400 |
| Standalone keeper | 2,208–2,224 | 1,568–1,584 |

The physical saving was about 0.8 MiB per process in this small workload.
RSS includes shared code pages. A separate executable would need trusted
discovery, packaging and compatible upgrades. Measure actual guests and
multiple keepers together before changing distribution.

### Keeper in the main binary on 2026-12-16

The daemon continues to invoke `marlin _keep`. It enters the keeper
before terminal initialization and credential loading. The daemon
already supplies the guest environment. On macOS, linking the standalone
probe against the five frameworks increased its physical footprint
by 512 KiB. [Framework loading](../src/core/framework.zig) now happens
once at first use of power management, dictation or screenshot rendering.
This moves some startup cost to the first use of each feature and moves
symbol checks to runtime. The macOS tests resolve all three sets of APIs.

The three worker buffers still accept 64 KiB reads. They use demand-paged
memory with a 4 KiB stack fallback if a mapping fails. Commands contained
in a single read borrow the received slice. A fragmented line uses
temporary pages. Once the guest has received the line, storage larger
than one read is released. Repeated large commands can require fresh
mappings. Journal contents, guest launch and handover are unchanged.

Run eight concurrent keepers per build with the same isolated homes
and `/bin/cat` procedure above. Sample after a short line, then after a
2 MiB line per guest. Wait for output notifications, check the exact
input and output journals and sample again before closing stdin.
Values are median physical footprint per keeper in KiB. The standalone
column uses the original standalone probe.

| Workload | 96397d4 | Single binary | Standalone |
|---|---:|---:|---:|
| Short line | 2,384 | 1,616 | 1,584 |
| After a 2 MiB line | 6,192 | 1,664 | 5,400 |

The short-line saving was 768 KiB per process. The gap to the standalone
probe was 32 KiB. After the burst, the old keeper retained its largest
command allocation. The new one returned within 48 KiB of the short-line
measurement. Real guest traffic and environments will vary. The stripped
arm64 binary with both changes measured 9,857,896 bytes, down 11,792 bytes
from 96397d4.

## Terminal measurements on 2026-12-15

Run the [frame benchmark](TESTING.md#terminal-performance) to repeat these
measurements. The reference machine was an Apple M5 on macOS 27.2.1 with
Zig 0.17.1 in safe mode. The terminal was 120×36. The first two roots
held 10,000 blocks each. Every run used isolated synthetic state.

### Attaching to a populated daemon

The old client asked for the whole catalog to find a saved tab, then
received the active catalog again with the session watch. It also hashed
each known ID once per catalog row when rebuilding labels. At 1,000 roots
that was a million hashes. Snapshot labels now share the work tree's
temporary prefix table, including hidden IDs. The memory cost scales with
known IDs. The change leaves the stripped binary at 9,820,440 bytes.

A saved tab now gets the same single-row lookup as an explicit handle.
If the row is archived or belongs to the wrong project, the client can pay
an extra lookup for the complete list. In a trace through the 40 ms relay,
the old SSH client waited for hello, lookup and replay in sequence. The
new client sent hello and the lookup together, then subscribed after both
replies. This saves one round trip with the existing protocol.

Run `zig build bench -- --resume --roots 1000 --samples 20 --rtt-ms 40`.
The table pools two runs per build, 40 launches per route. The first
pair ran the baseline first and the second reversed the order. The
baseline was `b6ae0b0` with the updated probe. Each cell shows **median /
p95 milliseconds**. The first endpoint is the requested transcript tail.
The second includes pressing Ctrl+S and waiting for the correct session
count. Remote runs include a local pipe and a simulated 40 ms round trip.
They exclude real SSH login and Wi-Fi.

| Saved tab, 1,000 roots | Before | After |
|---|---:|---:|
| Local transcript | 16.57 / 72.13 | 17.68 / 53.73 |
| Local full list | 73.75 / 158.06 | 27.11 / 76.02 |
| Remote transcript | 237.90 / 506.56 | 155.78 / 331.18 |
| Remote full list | 273.23 / 825.33 | 163.77 / 338.74 |

Local first paint varied with load. Both pairs improved median list
readiness and median delayed attach. The slowest delayed attach after
the change still took 698 ms. Some runs overlapped builds or tests.
The results describe a shared machine and do not isolate CPU load.

With explicit handles and no added delay, two 30-sample runs at 1,000
roots gave local list medians of 89.16 and 95.55 ms before, 46.41 and
23.25 ms after. Local transcript p95 was 87.96 and 111.23 ms before,
151.41 and 33.05 ms after. The 100 ms goal remains open under load.
A separate diagnostic using a disposable PTY and local socket relay
saw median connection at 7.52 ms, hello reply at 7.66 ms, lookup result
at 7.93 ms and transcript bytes at 9.64 ms over 50 launches on the new
build. This measures raw output, excludes terminal emulation and did
not reproduce the slowest launches.

The default `zig build bench -- --check` passed all targets at 250 roots
with 50 samples. Local p95 in milliseconds was 41.81 to the transcript,
43.03 to the full list, 0.76 for typing, 0.66 for a warm tab switch,
0.36 for paging, 0.34 for the navigator, 0.46 for Ctrl+S and 0.60 for
search. Client and daemon RSS were 13.1 and 13.2 MiB respectively.

### Opening the live work tree

Before the change, Ctrl+S ordered the rows twice, searched for descendants
even in flat catalogs and hashed every known ID for every visible session.
With 32 visible rows and 1,000 known IDs, this took up to 32,000 hashes
per redraw. The client now orders once, skips descendant scans for flat
catalogs and computes handle prefixes once per frame. The temporary prefix
table uses space proportional to the number of known IDs. It includes
hidden sessions when checking uniqueness. Both binaries were 9,820,440 bytes.

Each cell gives **median / p95 milliseconds** for Ctrl+S at 1,000 roots.
The same probe ran 50 samples per operation and route on each binary.
The first pair ran the base (`a99e044`) first. The second reversed the order.

| Route | Base, pair 1 | Optimized, pair 1 | Base, pair 2 | Optimized, pair 2 |
|---|---:|---:|---:|---:|
| Local | 6.81 / 29.96 | 0.66 / 0.92 | 5.65 / 6.30 | 0.65 / 1.18 |
| Local pipe | 5.87 / 6.58 | 0.64 / 1.02 | 10.33 / 153.56 | 1.31 / 13.39 |

Load varied substantially. The local median improvement repeated. Attach
latency remained noisy. Local p95 was 71.91 and 112.40 ms after the
change, missing the 100 ms goal in the second run. The pipe also saw
a 1.27 s attach and 15.77 ms p95 tab switches in one run. Treat those
as observations to investigate. The experiment cannot assign their cause.

### Cached work over a delayed connection

`zig build bench -- --samples 20 --rtt-ms 40` on the optimized build used
250 roots. These p95s include the local terminal emulator and, for the
pipe, a synthetic 40 ms round trip. Real SSH and Wi-Fi were outside the
measurement.

| Route | Attach | Key | Warm tab | Page | Navigator | Ctrl+S | Search |
|---|---:|---:|---:|---:|---:|---:|---:|
| Local (ms) | 19.30 | 0.26 | 0.49 | 0.39 | 0.39 | 0.33 | 0.68 |
| Delayed pipe (ms) | 193.55 | 0.18 | 0.67 | 0.40 | 0.45 | 0.43 | 46.75 |

The delayed client used 13.6 MiB RSS, the daemon 13.5 MiB. During the
following 1.01 s they consumed 0.61 and 0.04 ms CPU respectively. These
are single samples. Use the soak for growth and longer idle windows to
check background work.

## Completed on 2026-12-12

### Catalog and recovery

The 1,000-root listing benchmark on macOS (50 samples) measured
62.63 ms median and 68.17 ms p95 before this round. Computing handle
prefixes in bulk and fetching pause state in SQL took that to 11.71 ms
and 19.35 ms. Asking for only the fields printed by the CLI reached
8.24 ms and 11.93 ms. See [the benchmark](TESTING.md#additional-daily-driver-checks).
Explicit attach can now request a single matching row. Global uniqueness
still includes archived IDs. These timings are for listing only.

CI runs the web and Swift suites, plus guest handovers and live approval
fuzzing. The [convergence check](TESTING.md#reboot-and-crash-recovery)
now isolates inherited credentials and compares durable session state too.
Delayed HTTP fixtures reproduce an iOS history response crossing sessions
and a failed send replacing a new draft. Both are guarded by revisions.

### Mixed-host terminal

The final macOS build repeated the same 1,000-root comparison against
the starting binary. Across 50 warm listings the median fell from 70.57 ms
to 9.26 ms and p95 from 83.11 ms to 13.85 ms. The safe binary grew from
9,557,736 to 9,639,832 bytes. Each connected host keeps its own session
state and reader queue. Measure memory with real projects before claiming
a per-host footprint.

The twelfth real-terminal scenario checks clipboard routing, live shells,
host switching, search and restoring the selected host on restart. It
caught a redraw between shell exit and the session update that could
swallow the next command. The client now clears the stale shell ID on exit.
The final run passed all 12 terminal scenarios and 63 end-to-end scenarios,
1,209 Zig tests with one skip, 37 web tests and 22 Swift tests. Recovery
converged after reboot and forced exit. Two guest fixture cycles and ten
live fuzz cases starting at seed 365 also passed.

### iOS session and approval flows

The [Swift client](../ios/MarlinCore/Sources/MarlinCore/SessionStore.swift)
now reads the session catalog, selects newly created sessions, and follows
removals and status changes. New sessions inherit the current directory and
model when available. With no selection, the directory falls back to the
host's home or `/tmp` and the model field is empty.

Replies use the daemon's approval or question ID. Tool-call IDs match
transcript entries. Approve and Deny are the two supported decisions.
The unsupported Always button is gone. Full Access remains a session
setting. Failed replies keep the prompt and typed answer available.

[Swift](../ios/MarlinCore/Tests/MarlinCoreTests/WireTests.swift) and
[Zig](../src/core/proto_test.zig) check both directions using 15 daemon
events and 11 client actions. The tests cover the
[original failures](#client-compatibility), concurrent taps, retry after
a daemon error, large session IDs and unknown events. Run both suites
from the repository root with `swift test --package-path ios/MarlinCore`
and `zig build test`.

On macOS, 21 Swift tests passed and the iOS simulator target built.
A separate loopback check used MarlinCore, a fresh daemon, the web bridge
and the scripted provider. The client listed a seeded session, created
and selected a second one, then handled an approval and question twice.
First the store replied, then a second client replied. Both runs returned
to idle with no remaining prompts. Archiving restored the first session.
Physical device pairing, LAN access and visual layout remain unverified.

### Tab rendering

[Tab layout](../src/client/draw.zig) now computes focus and activity once
per frame. Flat catalogs need no parent index. With children, the
[client](../src/client/tui.zig) indexes session IDs and propagates only
stronger activity and newly gained focus up the tree. Each row can change
a bounded number of times, even for cyclic input. Tab order includes a
unique ID tie-break, so it can use an unstable sort. Alt+number stops
counting predecessors once a candidate cannot match.

The [terminal workload](#session-count-and-drawing) was repeated against
`ff05659` and the change on macOS, with 10,000 blocks in each populated
root. Wait for both the transcript marker and the second tab before sending
keys. Values are median / p95 milliseconds over 100 keys per operation.
RSS is the attached client's resident memory after paging in MiB.

| Roots | Switch before | Switch after | Page before | Page after | Client RSS before / after |
|---:|---:|---:|---:|---:|---:|
| 2 | 0.45 / 0.77 | 0.28 / 0.49 | 0.15 / 0.25 | 0.13 / 0.16 | 11.88 / 11.88 |
| 250 | 5.26 / 5.71 | 0.40 / 0.42 | 2.86 / 3.05 | 0.17 / 0.17 | 12.62 / 12.72 |
| 1,000 | 263.24 / 394.48 | 0.91 / 0.93 | 129.72 / 269.17 | 0.26 / 0.27 | 13.73 / 14.06 |

The stripped safe binary grew by 16,416 bytes to 9,541,320 bytes.
[Tests](../src/client/tui_test.zig) cover nested focus, priority, unread
completions, paused tabs, missing parents, cycles, ordering and clipping.
The separate listing slowdown remains open.

**[History buffer reuse](#bounded-history-buffer-experiment)** saves 7.0–8.6
MiB of median idle memory for long native conversations on macOS. The
daemon keeps at most one spare array, capped at 16,384 slots. Linux
keeps its existing allocation strategy following the comparison below.

**[Daemon shutdown](#daemon-shutdown)** now drains waiting requests before
joining workers and defers freeing the list until all sessions have been
destroyed. The [shutdown regression](../src/testing/scenarios/61_shutdown.json)
and [lifecycle fuzzing](TESTING.md#daemon-shutdown-and-lifecycle-fuzzing)
both reproduced the crash on `fe2bd03` (seed 3). The regression passed in
debug and safe builds after the fix. All 62 e2e scenarios passed, along
with the real-terminal and convergence suites. The stripped safe binary
remained 9,524,904 bytes on this host.

The final runner passed seeds 1–2,000 and 100 more starting at
`17831191062893847687` on macOS. Those 2,100 cases exercised 67,200
randomized operations and 2,100 daemon restarts. They check the session
catalog and shutdown behavior.

**[Live turns and shell handovers](TESTING.md#live-turns-and-shell-handovers)**
now have a seeded runner and a [fixed scenario](../src/testing/scenarios/62_live_turn.json).
The runner checks queued and withdrawn input, approval replay and conflicting
replies, the tool's effect on disk, a shell across daemon handover and the
successor's transcript. The handover starts once the turn is idle. Each
fuzz case uses a fresh daemon. The soak below reuses the same workspace.

Two parallel runs stalled while waiting for the first text. The fake
provider allowed two listeners to bind the same port, which could send a
request to the wrong fixture. The fixed scenario reproduced the duplicate
bind on the old provider. Automated runs now use exclusive OS-assigned
ports. Unrelated stream updates no longer extend the wait for text.

After the fix, concurrent batches passed **1,000 live cases** on macOS
(seeds 1–900 and 100 starting at `17791540034281658640`). This included
both stalled seeds, 365 and `17791540034281658671`. The 250-case batches
each took about 73 seconds under concurrent load. All 63 e2e scenarios,
10 real-terminal tests, the convergence check and a 100-case lifecycle
rerun passed. The unit and fixture suite passed 1,204 tests with one skip.

### Working-day soak

[Run the soak](TESTING.md#working-day-soak) to repeat the native turn,
steering, approval and shell checks with one conversation and one shell tab.
The default uses 100 cycles with a handover every ten. CI runs six
cycles per history mode on macOS and Linux, handing over every two cycles.

**Descriptor leak reproduced.** Before the fix, 32 consecutive handovers
took the descriptor count from 16 to 47. `lsof` showed one more
`/dev/null` per handover. Zig 0.17.1 caches that file for ignored standard
streams and opens it without close-on-exec. Each new daemon inherited the
previous copies and opened another. The CI case failed on cycle four,
at the second handover, with the original daemon.

[The successor](../src/daemon/daemon.zig) now marks descriptors above
standard error close-on-exec before starting workers. Each handover still
passes the control channel, listener, lock and PTYs explicitly.
The sweep uses `/dev/fd` on macOS and `/proc/self/fd` on Linux. If the
directory is unavailable, the daemon logs a warning and continues with
its existing per-handle safeguards. The stripped safe macOS binary remained
9,524,904 bytes.

**Verification on macOS, 2026-12-12.** Three concurrent runs used seeds
starting at 1. Across 2,100 cycles and 140 handovers, every tracked shell
and predecessor exited. No daemon had a child at a completed checkpoint.
Timings include the whole cycle and the resource sample.

| Cycles | Handovers | Observed descriptors | Resident memory | Median / p95 cycle |
|---|---|---|---|---|
| 1,000 | None | 17 throughout | 12.4 to 38.9 MiB | 101 / 115 ms |
| 1,000 | Every 25 cycles | 17 initially, 18 after the first handover, 15 from the second onward | 10.9–11.1 MiB immediately after handover, up to 33.4 MiB between handovers | 101 / 116 ms ordinary, 139 / 148 ms with handover |
| 100 | Every cycle | 18 after the first handover, then 15 | 10.8–11.0 MiB | 128 / 138 ms |

The uninterrupted daemon reached 18.3 MiB at 100 turns, 29.8 MiB at 500
and 38.9 MiB at 1,000. The transcript grew on every turn.

### Fixed and growing conversation history

On 2026-12-12, two more pairs of local macOS runs used the same seeded
inputs, shell activity and approval decisions within each pair. Each run
kept a single daemon for 1,000 cycles. To repeat, use
`zig build soak -- 1000 1001 1 fixed` and
`zig build soak -- 1000 1001 1 growing`, then change the seed to 1001.
The runner now reads first-round context counters after replay. Memory
values below are daemon resident memory in MiB.

| Seeds | History | Turn 1 | Turn 250 | Turn 500 | Turn 1,000 | Median of last 100 | Prior blocks at turn 1,000 |
|---|---|---:|---:|---:|---:|---:|---:|
| 1–1,000 | fixed | 13.0 | 17.5 | 17.8 | 16.9 | 16.9 | 0 |
| 1–1,000 | growing | 12.8 | 25.6 | 32.1 | 38.5 | 38.3 | 12,071 |
| 1,001–2,000 | fixed | 12.7 | 17.2 | 17.2 | 17.2 | 17.2 | 0 |
| 1,001–2,000 | growing | 12.7 | 26.8 | 31.4 | 38.0 | 37.9 | 11,961 |

All 4,000 checkpoints had 17 descriptors and zero remaining direct
children. Every fixed-history turn loaded zero prior blocks and bytes.
Both modes wrote durable logs and reused the shell tab. Fixed mode also
archived each completed conversation and created a new one for the next
turn. Its memory levelled off despite the growing archive.

### Context memory profile

On 2026-12-12, the growing conversation left roughly 20 MiB more resident
on macOS, while both modes returned to 6.4–6.6 MiB of live heap after
cleanup. Most of the temporary allocation happened during history loading.

| First seed and history | Before load | After load | Messages assembled | Body encoded | Both arenas freed | Idle RSS |
|---|---:|---:|---:|---:|---:|---:|
| 1 fixed | 6.1 | 6.1 | 6.1 | 6.2 | 6.6 | 17.9 |
| 1 growing | 5.8 | 21.8 | 26.1 | 26.1 | 6.4 | 39.4 |
| 1 growing, preallocated | 5.8 | 12.4 | 16.8 | 16.8 | 6.4 | 96.2 |
| 1001 fixed | 6.1 | 6.1 | 6.1 | 6.2 | 6.6 | 18.5 |
| 1001 growing | 6.1 | 22.0 | 26.4 | 26.4 | 6.6 | 38.4 |
| 1001 growing, preallocated | 5.8 | 12.4 | 16.7 | 16.7 | 6.4 | 89.3 |

Values are MiB at turn 1,000. Temporary probes in [runTurn](../src/daemon/loop.zig)
read live heap bytes across all malloc zones with `malloc_zone_statistics`.
The assembly and encoding samples cover the first request. The final column
is the soak runner's resident memory sample after replay and shell exit.
Repeat the paired runs above with 1,001 cycles and a handover interval of
1,002. On the extra turn, `malloc_zone_pressure_relief(null, 0)` reported
zero bytes released in all six runs. Only the idle sample is available in
the ordinary soak. The probes and allocation experiment stayed in a
disposable build. We discarded a separate estimate of arena usage from
internal offsets because it sometimes exceeded the reported capacity.

In a separate seed-1 pair, each daemon paused just after freeing both
arenas on turn 1,000 for a `vmmap -summary` snapshot. Both showed 6.6 MiB
allocated. Empty small and large malloc regions still had 13.2 MiB
resident with growing history versus 64 KiB with fixed history. This
directly accounts for much of the 20.4 MiB gap in that pair. The map
does not assign every remaining page to a specific allocation.

On turn 1,000 starting at seed 1, the [loader](../src/daemon/store.zig) read 1,070,021 bytes of
JSON across 12,071 rows. Each decoded block occupies 152 bytes before
variable-length data. The array grew to 14,048 slots (2.04 MiB). Its
previous buffers totalled another 4.06 MiB. Row data and the array share a
turn arena, so replacing an array after allocating the next row leaves the
previous buffer in the arena until cleanup. The history arena reached
15.9 MiB of capacity. The first request of that turn contained 10,076 messages and
609,103 encoded bytes.

Preallocating the last sequence number plus 32 slots avoided array growth
on these uncompacted histories. Both variants loaded identical row and
byte counts on every turn. Preallocation saved about 9 MiB of live heap
during loading but more than doubled idle RSS. Around turn 970 in the
pair starting at seed 1001, `vmmap -summary` showed 43.4 MiB resident in empty large
malloc regions with preallocation and 384 KiB with ordinary growth.

### Bounded history buffer experiment

In nine 1,000-turn macOS runs on 2026-12-12, reusing one block array
per daemon cut median idle RSS by 7.0–8.6 MiB on long conversations.
Full-cycle latency varied too much to claim a speedup.

The baseline allocated the array and decoded bodies in the same turn
arena. **Separate** moved only the array to the general allocator, freeing
old arrays immediately and the last one at turn end. **Reuse** kept one
empty array with at most 16,384 slots (2.38 MiB on arm64). A mutex
protected checkout and return. Overlapping turns could allocate their own
arrays without waiting for the first turn to finish. The daemon kept the
larger eligible array. All variants freed the bodies at turn end.

| First seed | Growing history | Idle RSS (MiB) | Live heap at request / cleanup (MiB) | Load (ms) | Cycle median / p95 (ms) |
|---|---|---:|---:|---:|---:|
| 1 | Baseline | 37.2 | 26.4 / 6.6 | 7.53 | 106 / 118 |
| 1 | Separate | 33.7 | 14.6 / 6.6 | 7.18 | 105 / 119 |
| 1 | Reuse | 30.2 | 14.1 / 8.4 | 7.14 | 106 / 122 |
| 1001 | Baseline | 38.9 | 26.4 / 6.6 | 8.03 | 113 / 123 |
| 1001 | Separate | 34.1 | 13.8 / 6.4 | 7.58 | 111 / 125 |
| 1001 | Reuse | 30.3 | 14.2 / 9.1 | 7.30 | 111 / 122 |

Use the [paired soak](#fixed-and-growing-conversation-history) without
handovers. Run all three variants concurrently per seed. The table covers
turns 901–1,000. Values are medians except for the nearest-rank p95.
Temporary probes timed the loader using the awake clock and sampled
malloc bytes in use after encoding the first request and after turn
cleanup. These samples can miss short-lived peaks. The ordinary soak
reports idle RSS and cycle time. Within each group, row and byte counts
matched on every cycle. All 9,000 checkpoints had 16 descriptors and
zero direct children. With fixed history starting at seed 1, the three
idle medians were 18.0, 18.1 and 17.6 MiB. Cycle medians were 96–97 ms.

**Trade-offs.** Separating the array accounts for most of the reduction
during requests. Reuse saved a further 3.5–3.8 MiB of idle RSS but kept
about 2 MiB more heap allocated. In a separate store test, compaction
reduced the next load to two rows and the spare still held 14,048 slots
(2.04 MiB). Growing from 14,048 to 14,049 rows took capacity to 21,074
slots, so the daemon discarded that array on return. The cap limits
retained space, never the number of rows a turn can load.

Moving the array makes old slices unsafe after an append. The prototype
reacquired the original prefix before rehydration and pruning. A loopback
test forced growth in two overlapping sessions, one compacting and the
other pruning. It checked the resulting summary, retained tail, prune
frontier and separation between sessions.

With the probes removed, 1,203 tests passed and one was skipped. All 63
end-to-end scenarios passed, as did a ten-cycle soak with two handovers.
The stripped safe binary remained 9,524,904 bytes.

[The native loop](../src/daemon/loop.zig) now uses the single spare
on macOS. Message bodies still expire with the turn. The
[regression tests](../src/daemon/loop_test.zig) cover overlapping
sessions, array growth during compaction and pruning, and the cap on
retained slots. Guest sessions keep their own context handling.

### Linux history buffer comparison

On 2026-12-12 the same change increased idle RSS in both Linux runs.
Use the growing-history commands above with seeds 1 and 1001. These
runs compared the original arena and the reuse prototype side by side
in isolated arm64 Linux containers using static musl builds and embedded
SQLite. Values cover the last 100 of 1,000 cycles per daemon.

| First seed | Median idle MiB, arena | Median idle MiB, reuse | Cycle median / p95 ms, arena | Cycle median / p95 ms, reuse |
|---|---:|---:|---:|---:|
| 1 | 56.2 | 64.1 | 83.5 / 102 | 84 / 102 |
| 1001 | 82.3 | 85.9 | 85 / 98 | 84 / 99 |

All 4,000 checkpoints had 16 descriptors and zero remaining children.
Context row and byte counts matched at every paired checkpoint. The two
seeds produced quite different absolute memory levels, so compare
within each pair. The results do not establish behavior on glibc.

Linux initially failed the first shell check. Reading the task's
`children` file with the allocating reader returned an empty slice while
a direct read returned the shell PID. The [soak runner](../src/testing/soak.zig)
now reads both child lists and process status into bounded buffers.
The final Linux build passed both six-cycle handover checks used in CI.
The stripped safe Linux binary grew by 2,432 bytes to 9,273,392 bytes.
The final macOS build stayed at 9,524,904 bytes.

## Baseline on 2026-12-12

Revision `fe2bd03` on an Apple M5, macOS 27.2.1, arm64, Zig 0.17.1, Swift
6.4.2 and Node 22.22.2. The stripped native build with `-Doptimize=safe`
and `-Dembedded-sqlite=true` weighed 9,524,904 bytes (9.08 MiB). All workload
data was synthetic. Each run used private home, configuration, state, temp
and socket paths. No installed daemon, existing transcripts or paid model
calls were involved.

### Daemon shutdown

**Reproduced after the success reply.** Start a child process with
`marlin daemon --ready-stdout`, wait for its ready byte and complete the authenticated
hello. Create one idle `local/testing` session via `session_create`. Without
subscribing to it, send `shutdown`, read the acknowledgement and wait for
the child. Both safe and debug builds aborted with SIGABRT after reporting a
segmentation fault. An empty safe daemon exited 0. SIGTERM also reproduced
the crash with a loaded session.

The debug stack identified the lifetime error. In
[daemon.zig](../src/daemon/daemon.zig), `shutdownCleanup` drains and
deinitializes `agent_waits` at lines 5674–5675. It later calls
`destroySession` at line 5768, which calls `resolveAgentWaits` at line 3000.
That function reads the deinitialized list in
[agent_tools.zig](../src/daemon/agent_tools.zig) at lines 325–326.
Keep the list valid through the last consumer while still waking parked
tasks before joining turn threads.

The failed shutdown left the socket path behind. The database passed
`PRAGMA quick_check` and the next daemon listed the same session ID. This
probe did not exercise an in-flight turn. The
[e2e cleanup check](../src/testing/e2e_runner.zig) at lines 710–733 checks
that the process group disappears. A crash satisfies that check too.

### Client compatibility

Passed messages from [Zig's encoder](../src/core/proto.zig) directly to
[MarlinCore's decoder](../ios/MarlinCore/Sources/MarlinCore/Protocol.swift)
and sent Swift-encoded actions back through Zig's `ClientMsg` decoder.
[The web bridge](../src/client/web.zig) forwards event names unchanged
and validates actions with the same decoder. These were codec checks on
macOS. Device pairing, networking and SwiftUI rendering remain untested.

| Flow | Observed result |
|---|---|
| Session list and lifecycle | Swift returned `unknown` for `session_list_result`, `session_created`, `session_remove`, `status` and `session_recap`. The initial list is under `session_list_result.sessions`. Swift expects `sessions.list`. |
| Prompts | Swift returned `unknown` for `approval_request` and `question_request`. It expects `approval_req` and `question_req`. |
| Replies | Zig rejected Swift's `call_id` in place of `approval_id` or `question_id`. The [approval card](../ios/MarlinApp/Views/ApprovalCardView.swift) sends `once`, `always` or `deny`. Zig accepts `granted` or `denied`. The web encoder's approval and question replies decoded successfully. |
| Create and permissions | Zig rejected a create request with a directory and no model, and a permissions change with `mode` instead of `approvals`. Creation with both directory and model decoded. |
| Optional parameters | Zig accepted a compact request but lost its focus text (`instructions`). The Swift runtime and autocompact encoders also produced unset `value` fields after Zig decoding. Test the decoded values as well as acceptance. |
| Controls | Swift recognized a text delta, replay completion and an empty queue. Zig decoded plain input, unqueue and interrupt. |

These were the baseline results. See [iOS session and approval flows](#ios-session-and-approval-flows)
for the changes and verification.

### Session count and drawing

Fresh daemon startup to its ready byte took **24.33 ms median, 27.41 ms
at the 95th percentile** over 50 fresh state directories with warm OS caches.
Discovery and network blocklists were disabled, with no external extensions.

Each timing cell below is **median / 95th percentile in milliseconds**.
The last column shows resident memory in MiB for **daemon / terminal client**
after the switches and pages, while still attached.

| Open roots | Blocks per populated root | `marlin ls` | Attach | Switch tab | Page up/down | Memory |
|---:|---:|---:|---:|---:|---:|---:|
| 2 | 100 | 5.30 / 7.69 | 18.73 / 25.29 | 0.38 / 0.50 | 0.14 / 0.15 | 11.2 / 11.9 |
| 2 | 10,000 | 4.61 / 5.15 | 21.58 / 25.67 | 0.41 / 0.94 | 0.14 / 0.16 | 11.4 / 11.9 |
| 50 | 10,000 | 5.35 / 6.75 | 22.70 / 27.21 | 0.43 / 0.76 | 0.17 / 0.18 | 11.5 / 12.1 |
| 250 | 10,000 | 9.86 / 10.70 | 25.09 / 31.91 | 5.18 / 6.16 | 2.48 / 2.55 | 13.0 / 12.5 |
| 1,000 | 10,000 | 61.33 / 65.02 | 31.33 / 37.69 | 253.03 / 263.87 | 126.83 / 258.16 | 15.8 / 14.0 |

**How to repeat the comparison**

1. Initialize an isolated database, shut down, and seed idle root rows with
   explicit tab order and a common working directory. Populate only the
   first two with alternating short user and assistant text blocks, one
   pair per turn, each with a unique visible marker. Leave the rest empty.
2. Start a fresh daemon for each row. Use a local 120×36 pseudo-terminal
   with xterm colors and an immediate device-attributes reply. Measure
   process start through exit for `ls`. For `attach <handle>`, stop at the
   end of the first frame containing the latest block in the requested tab.
   The catalog may still be loading then.
3. Use 50 listings and 50 attaches per row. In the last client alternate
   Alt+2 and Alt+1 for 100 switches, then Page Up and Page Down for 100
   pages. Time from writing each key to the end of the frame with the
   expected transcript marker. Exclude one warm-up per operation or pair.
   Use nearest-rank percentiles. Read resident memory with `ps` at the
   end. These are local frame delivery times and short-run memory samples.
   Neither terminal pixel rendering nor long-run memory growth was measured.

Paging near the tail stayed cheap even at 10,000 stored blocks. The
[terminal](../src/client/tui.zig) initially requests 96 blocks and keeps a
384-block window. The expensive dimension was the number of open roots.

In a separate one-second macOS sample of the debug client paging at 250
roots, 168 of 226 samples inside `drawTabBar` were in `sessionSummary`
under `tabActivity`. [layoutTabBar](../src/client/draw.zig) computes activity
for every root before clipping the strip. Each root scans every session,
and `sessionBelongsToTree` searches the list again for each nonmatch.
Even without children, that was cubic work per redraw. See the
[follow-up measurements](#tab-rendering).
The cause of the separate `ls` slowdown remains unprofiled.

### Verification

| Check | Result at the baseline revision |
|---|---|
| `zig build fmt-check` | Passed |
| `zig build test` | 1,204 passed, one skipped |
| `zig build e2e` | All 61 scenarios passed |
| `zig build tty-test` | Passed the unfiltered 10-scenario suite |
| `zig build web-test` | 37 passed |
| `swift test --package-path ios/MarlinCore` | 17 passed |
| `zig build converge` | Failed authentication with the inherited bridge token. Passed with `env -u MARLIN_BRIDGE_TOKEN zig build converge`. |

The [convergence script](../src/testing/reboot_convergence.sh) inherits
the parent environment. [attach.zig](../src/client/attach.zig) prefers a
bridge token over the private test daemon's socket token. Isolate the test
environment at the runner boundary. The successful run compared persisted
block sequences, kinds and bodies on one scripted reboot and crash path.
It gives no assurance about clean process exit or all other durable state.

Linux, live vendors, multi-day runs, WAN latency and a physical iOS device
remain outside this baseline. The [CI workflow](../.github/workflows/ci.yml)
does not currently invoke the Swift or web suites.
