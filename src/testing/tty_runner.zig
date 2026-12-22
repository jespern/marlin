//! Real-TTY end-to-end test runner: drives the actual `marlin` binary inside
//! real POSIX PTYs rendered through `libghostty-vt` against `marlin-fakeprov`.
//!
//! Invoked by `zig build tty-test` (supports `--filter <substr>`).
//! Each scenario gets an isolated temp workspace, config, state dir, daemon,
//! and fake provider, and prints a framed terminal dump on any failure.

const std = @import("std");
const Io = std.Io;

/// Suppress benign libghostty-vt probe warnings (e.g. vaxis's 1x1 Kitty
/// graphics capability probe) so scenario output stays crisp and scannable.
pub const std_options: std.Options = .{ .log_level = .err };
const harness = @import("tty_harness.zig");
const Sandbox = harness.Sandbox;
const PtyTerm = harness.PtyTerm;
const Key = harness.Key;
const Mods = harness.Mods;
const default_cols = harness.default_cols;
const default_rows = harness.default_rows;
const default_timeout_ms = harness.default_timeout_ms;

const Context = struct {
    gpa: std.mem.Allocator,
    io: Io,
    marlin_bin: []const u8,
    fakeprov_bin: []const u8,
};

const Scenario = struct {
    name: []const u8,
    func: *const fn (*const Context) anyerror!void,
};

const scenarios = [_]Scenario{
    .{ .name = "01_fresh_onboarding_and_prompt", .func = scenarioFreshOnboardingAndPrompt },
    .{ .name = "02_attach_no_phantom_session", .func = scenarioAttachNoPhantomSession },
    .{ .name = "03_multiline_and_large_paste", .func = scenarioMultilineAndLargePaste },
    .{ .name = "04_tool_roundtrip_and_transcript_toggle", .func = scenarioToolRoundtripAndTranscriptToggle },
    .{ .name = "05_tool_approval_approve_and_deny", .func = scenarioToolApprovalApproveAndDeny },
    .{ .name = "06_midturn_steer_edit_and_ctrl_c_interrupt", .func = scenarioMidturnSteerEditAndInterrupt },
    .{ .name = "07_tabs_navigation_rename_and_detach_reattach", .func = scenarioTabsNavigationAndReattach },
    .{ .name = "08_pinned_prompt_resize_vim_scroll_and_search", .func = scenarioPinnedPromptResizeScrollSearch },
    .{ .name = "09_live_shell_tab", .func = scenarioLiveShellTab },
    .{ .name = "10_history_recall_fuzzy_search_and_commands", .func = scenarioHistoryRecallAndCommands },
    .{ .name = "11_local_shell_tabs", .func = scenarioLocalShellTabs },
    .{ .name = "12_remote_local_shells", .func = scenarioRemoteLocalShells },
    .{ .name = "13_driver_profile", .func = scenarioDriverProfile },
    .{ .name = "14_meditation", .func = scenarioMeditation },
    .{ .name = "15_panes", .func = scenarioPanes },
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--ssh-test")) {
        try @import("ssh_sleep.zig").run(init, args[2..]);
        return 0;
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--daily")) {
        try @import("daily.zig").run(init, args[2..]);
        return 0;
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--frames")) {
        try @import("frames.zig").run(init, args[2..]);
        return 0;
    }
    if (args.len < 3) {
        print(io, "usage: tty-runner <marlin-bin> <fakeprov-bin> [--filter <substr>]\n", .{});
        return 2;
    }
    var filter: ?[]const u8 = null;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--filter") and i + 1 < args.len) {
            i += 1;
            filter = args[i];
        }
    }

    const marlin_bin = try Io.Dir.cwd().realPathFileAlloc(io, args[1], arena);
    const fakeprov_bin = try Io.Dir.cwd().realPathFileAlloc(io, args[2], arena);
    const ctx = Context{
        .gpa = gpa,
        .io = io,
        .marlin_bin = marlin_bin,
        .fakeprov_bin = fakeprov_bin,
    };

    var passed: usize = 0;
    var failed: usize = 0;
    var skipped: usize = 0;
    for (scenarios) |sc| {
        if (filter) |needle| {
            if (std.mem.indexOf(u8, sc.name, needle) == null) {
                skipped += 1;
                continue;
            }
        }
        const started_ns = Io.Timestamp.now(io, .awake).nanoseconds;
        print(io, "tty  {s} ... ", .{sc.name});
        if (sc.func(&ctx)) |_| {
            const ms: i64 = @intCast(@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds - started_ns, std.time.ns_per_ms));
            print(io, "PASS ({d}ms)\n", .{ms});
            passed += 1;
        } else |err| {
            const ms: i64 = @intCast(@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds - started_ns, std.time.ns_per_ms));
            print(io, "FAIL ({t}, {d}ms)\n", .{ err, ms });
            failed += 1;
        }
    }
    print(io, "\ntty-test summary: {d} passed, {d} failed, {d} skipped\n", .{ passed, failed, skipped });
    return if (failed == 0) 0 else 1;
}

fn print(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    var w = Io.File.stderr().writer(io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
}

pub fn detachCleanly(term: *PtyTerm) !void {
    const screen = try term.screenText(term.gpa);
    defer term.gpa.free(screen);
    // In normal mode the composer gutter shows ` :` (Esc would return to insert);
    // in insert mode it shows ` ❯`, so send Esc first to enter normal mode.
    if (std.mem.indexOf(u8, screen, "\n :") == null) {
        try term.sendKey(.escape, .{});
    }
    try term.sendText("q");
    const status = try term.waitForExit(default_timeout_ms);
    if (status.code != 0) return error.UnexpectedExitCode;
}

fn countSessions(sb: *Sandbox) !usize {
    const res = try sb.runMarlin(&.{"ls"});
    defer res.deinit(sb.gpa);
    if (res.term != .exited or res.term.exited != 0) return error.LsFailed;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, res.stdout, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len > 0) count += 1;
    }
    return count;
}

// ---------------------------------------------------------------- scenarios --

/// 1. Fresh zero-config startup: lands directly in a live session (no blocking
/// setup modal), renders bootstrap guidance, accepts `/model local/testing`
/// and a real prompt, streams the reply, and detaches cleanly.
fn scenarioFreshOnboardingAndPrompt(ctx: *const Context) !void {
    const json =
        \\{
        \\  "steps": [
        \\    {
        \\      "expect_contains": ["hello from fresh user"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"welcome aboard \"}}]}",
        \\        "{\"choices\":[{\"delta\":{\"content\":\"from fake provider\"}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5}}",
        \\        "[DONE]"
        \\      ]
        \\    }
        \\  ]
        \\}
    ;
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "01", .{
        .scenario_json = json,
        .seed_local_model = false,
    });
    defer sb.deinit();

    const term = try sb.spawnMarlin(&.{}, default_cols, default_rows);
    defer term.destroy();

    try term.waitForAltScreen(true, default_timeout_ms);
    // In-session bootstrap welcomes the user without a blocking modal.
    try term.waitForText("marlin", default_timeout_ms);
    try term.sendText("/model local/testing");
    try term.sendKey(.enter, .{});
    try term.waitForText("testing", default_timeout_ms);

    try term.sendText("hello from fresh user");
    try term.sendKey(.enter, .{});
    try term.waitForText("welcome aboard from fake provider", default_timeout_ms);

    try detachCleanly(term);
    try sb.prov.?.waitAndExpectSuccess(default_timeout_ms);
}

/// 2. Explicit `marlin attach` must NEVER create a phantom session even when a
/// daemon is already running and invoked from a different directory; bare
/// `marlin` from a different directory creates a new session tab.
fn scenarioAttachNoPhantomSession(ctx: *const Context) !void {
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "02", .{});
    defer sb.deinit();

    const other_dir = try std.fs.path.join(ctx.gpa, &.{ sb.dir.path, "other-project" });
    defer ctx.gpa.free(other_dir);
    try Io.Dir.cwd().createDirPath(ctx.io, other_dir);

    // First bare `marlin` starts the daemon and creates session #1 in work_dir.
    const first = try sb.spawnMarlin(&.{}, default_cols, default_rows);
    defer first.destroy();
    try first.waitForAltScreen(true, default_timeout_ms);
    try first.waitForText("testing", default_timeout_ms);
    try detachCleanly(first);

    if (try countSessions(&sb) != 1) return error.ExpectedOneSession;

    // `marlin attach` from another directory reattaches to session #1 and MUST
    // NOT create a phantom session #2.
    const attached = try sb.spawnMarlinInDir(other_dir, &.{"attach"}, default_cols, default_rows);
    defer attached.destroy();
    try attached.waitForAltScreen(true, default_timeout_ms);
    try attached.waitForText("testing", default_timeout_ms);
    try detachCleanly(attached);

    if (try countSessions(&sb) != 1) return error.AttachCreatedPhantomSession;

    // Bare `marlin` from that other directory DOES create session #2.
    const second = try sb.spawnMarlinInDir(other_dir, &.{}, default_cols, default_rows);
    defer second.destroy();
    try second.waitForAltScreen(true, default_timeout_ms);
    try second.waitForText("testing", default_timeout_ms);
    try detachCleanly(second);

    if (try countSessions(&sb) != 2) return error.BareMarlinDidNotCreateSession;

    // Saved focus now points out of project. A narrow lookup must fall
    // back to the full catalog before deciding to create a third session.
    const original = try sb.spawnMarlin(&.{}, default_cols, default_rows);
    defer original.destroy();
    try original.waitForText("testing", default_timeout_ms);
    try detachCleanly(original);
    if (try countSessions(&sb) != 2) return error.AttachCreatedPhantomSession;
}

/// 3. Transcript-driven daily flow (53% multiline, 45% >400B pastes):
/// compose a multiline message with Shift+Enter plus a large bracketed paste
/// chip, submit it, and verify the fake provider receives the full expanded text.
fn scenarioMultilineAndLargePaste(ctx: *const Context) !void {
    const json =
        \\{
        \\  "steps": [
        \\    {
        \\      "expect_contains": ["line one", "line two", "PASTE_LINE_1", "PASTE_LINE_6"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"content\":\"received multiline and paste\"}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":6}}",
        \\        "[DONE]"
        \\      ]
        \\    }
        \\  ]
        \\}
    ;
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "03", .{
        .scenario_json = json,
    });
    defer sb.deinit();

    const term = try sb.spawnMarlin(&.{}, default_cols, default_rows);
    defer term.destroy();
    try term.waitForAltScreen(true, default_timeout_ms);
    try term.waitForText("testing", default_timeout_ms);

    try term.sendText("line on");
    try term.waitForText("line on", default_timeout_ms);
    try term.sendText("e");
    try term.waitForText("line one", default_timeout_ms);
    try term.sendKey(.enter, .{ .shift = true });
    try term.sendText("line two");
    try term.waitForText("line two", default_timeout_ms);
    try term.sendText("界");
    try term.waitForText("line two界", default_timeout_ms);
    try term.sendKey(.backspace, .{});
    try term.waitForAbsent("界", default_timeout_ms);
    try term.sendText(" ");
    const big_paste =
        "PASTE_LINE_1: diagnostic log payload padding to exceed chip threshold 0123456789abcdef\n" ++
        "PASTE_LINE_2: diagnostic log payload padding to exceed chip threshold 0123456789abcdef\n" ++
        "PASTE_LINE_3: diagnostic log payload padding to exceed chip threshold 0123456789abcdef\n" ++
        "PASTE_LINE_4: diagnostic log payload padding to exceed chip threshold 0123456789abcdef\n" ++
        "PASTE_LINE_5: diagnostic log payload padding to exceed chip threshold 0123456789abcdef\n" ++
        "PASTE_LINE_6: final pasted line marker";
    try term.sendPaste(big_paste);
    // Large bracketed paste turns into a compact chip in the composer.
    try term.waitForText("[paste #1: 6 lines]", default_timeout_ms);

    try term.sendKey(.enter, .{});
    try term.waitForText("received multiline and paste", default_timeout_ms);

    try detachCleanly(term);
    try sb.prov.?.waitAndExpectSuccess(default_timeout_ms);
}

/// 4. Transcript-driven daily flow (134k tool calls + 47k reasoning):
/// tool round-trip renders compactly by default, and Ctrl+T expands/collapses
/// the full tool transcript in the live TUI.
fn scenarioToolRoundtripAndTranscriptToggle(ctx: *const Context) !void {
    const json =
        \\{
        \\  "steps": [
        \\    {
        \\      "expect_contains": ["check tool output"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"content\":\"Checking the workspace now.\"}}]}",
        \\        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_tty_1\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"sample.txt\\\"}\"}}]}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":30,\"completion_tokens\":10}}",
        \\        "[DONE]"
        \\      ]
        \\    },
        \\    {
        \\      "expect_contains": ["\"tool_call_id\":\"call_tty_1\"", "SECRET_FILE_BODY_42"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"content\":\"Read complete: marker found.\"}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":60,\"completion_tokens\":8}}",
        \\        "[DONE]"
        \\      ]
        \\    }
        \\  ]
        \\}
    ;
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "04", .{
        .scenario_json = json,
    });
    defer sb.deinit();

    const sample_path = try std.fs.path.join(ctx.gpa, &.{ sb.work_dir, "sample.txt" });
    defer ctx.gpa.free(sample_path);
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = sample_path, .data = "SECRET_FILE_BODY_42\n" });

    const term = try sb.spawnMarlin(&.{}, default_cols, default_rows);
    defer term.destroy();
    try term.waitForAltScreen(true, default_timeout_ms);
    try term.waitForText("testing", default_timeout_ms);

    try term.sendText("check tool output");
    try term.sendKey(.enter, .{});
    try term.waitForText("Read complete: marker found.", default_timeout_ms);

    // Compact by default: raw file contents stay folded until Ctrl+T.
    const compact = try term.screenText(ctx.gpa);
    defer ctx.gpa.free(compact);
    if (std.mem.indexOf(u8, compact, "SECRET_FILE_BODY_42") != null) {
        term.dumpScreen("tool output should be folded before Ctrl+T");
        return error.ToolOutputNotFolded;
    }

    // Ctrl+T reveals the full tool result body, and a second Ctrl+T folds it back.
    try term.sendKey(.key_t, .{ .ctrl = true });
    try term.waitForText("SECRET_FILE_BODY_42", default_timeout_ms);
    try term.sendKey(.key_t, .{ .ctrl = true });
    try term.waitForAbsent("SECRET_FILE_BODY_42", default_timeout_ms);

    try detachCleanly(term);
    try sb.prov.?.waitAndExpectSuccess(default_timeout_ms);
}

/// 5. Transcript-driven daily flow (125 approvals across 22 sessions):
/// interactive approval card pops up for a mutating bash tool call; `y` grants
/// and executes it, `n` denies the next one.
fn scenarioToolApprovalApproveAndDeny(ctx: *const Context) !void {
    const json =
        \\{
        \\  "steps": [
        \\    {
        \\      "expect_contains": ["run approved command"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_ok\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo APPROVED_EXEC_99\\\"}\"}}]}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":25,\"completion_tokens\":8}}",
        \\        "[DONE]"
        \\      ]
        \\    },
        \\    {
        \\      "expect_contains": ["APPROVED_EXEC_99"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"content\":\"command succeeded after approval\"}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":6}}",
        \\        "[DONE]"
        \\      ]
        \\    },
        \\    {
        \\      "expect_contains": ["run denied command"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_no\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo SHOULD_NOT_RUN\\\"}\"}}]}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":25,\"completion_tokens\":8}}",
        \\        "[DONE]"
        \\      ]
        \\    },
        \\    {
        \\      "expect_contains": ["denied"],
        \\      "expect_not_contains": ["SHOULD_NOT_RUN\n"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"content\":\"understood, skipped denied command\"}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":6}}",
        \\        "[DONE]"
        \\      ]
        \\    }
        \\  ]
        \\}
    ;
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "05", .{
        .scenario_json = json,
    });
    defer sb.deinit();

    const term = try sb.spawnMarlin(&.{}, default_cols, default_rows);
    defer term.destroy();
    try term.waitForAltScreen(true, default_timeout_ms);
    try term.waitForText("testing", default_timeout_ms);

    // First turn: approve with `y`.
    try term.sendText("run approved command");
    try term.sendKey(.enter, .{});
    try term.waitForAll(&.{ "APPROVED_EXEC_99", "[y]es / [n]o" }, default_timeout_ms);
    try term.sendText("y");
    try term.waitForAll(&.{ "command succeeded after approval", "idle · local/testing" }, default_timeout_ms);

    // Second turn: deny with `n`.
    try term.sendText("run denied command");
    try term.sendKey(.enter, .{});
    try term.waitForAll(&.{ "SHOULD_NOT_RUN", "[y]es / [n]o" }, default_timeout_ms);
    try term.sendText("n");
    try term.waitForAll(&.{ "understood, skipped denied command", "idle · local/testing" }, default_timeout_ms);

    try detachCleanly(term);
    try sb.prov.?.waitAndExpectSuccess(default_timeout_ms);
}

/// 6. Transcript-driven daily flow (2,925 steers across 63 sessions):
/// exercises all queued-message behaviors live in a real PTY:
/// - inline below the active prompt with shortcut hint, dissipates on delivery
/// - Ctrl+X cancels without filling the composer
/// - Up pulls back to edit without duplicate
/// - switching tabs while a queued steer completes never ghost-reappears
/// - Ctrl+Enter interrupts an active turn and immediately starts the next turn
/// - Ctrl+C cleanly interrupts a running turn
fn scenarioMidturnSteerEditAndInterrupt(ctx: *const Context) !void {
    const json =
        \\{
        \\  "steps": [
        \\    {
        \\      "expect_contains": ["start long work"],
        \\      "gate": "turn1",
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_s1\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"note.txt\\\"}\"}}]}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":20,\"completion_tokens\":8}}",
        \\        "[DONE]"
        \\      ]
        \\    },
        \\    {
        \\      "expect_contains": ["edited steer message"],
        \\      "expect_not_contains": ["initial draft steer", "drop me with ctrl-x"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"content\":\"steered turn finished\"}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":50,\"completion_tokens\":6}}",
        \\        "[DONE]"
        \\      ]
        \\    },
        \\    {
        \\      "expect_contains": ["slow turn to preempt"],
        \\      "gate": "turn2",
        \\      "expect_disconnect": true
        \\    },
        \\    {
        \\      "expect_contains": ["urgent preempt message"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"content\":\"urgent reply landed\"}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":30,\"completion_tokens\":5}}",
        \\        "[DONE]"
        \\      ]
        \\    },
        \\    {
        \\      "expect_contains": ["cancelable turn"],
        \\      "gate": "turn3",
        \\      "expect_disconnect": true
        \\    }
        \\  ]
        \\}
    ;
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "06", .{
        .scenario_json = json,
    });
    defer sb.deinit();

    const note_path = try std.fs.path.join(ctx.gpa, &.{ sb.work_dir, "note.txt" });
    defer ctx.gpa.free(note_path);
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = note_path, .data = "hello note\n" });

    const term = try sb.spawnMarlin(&.{}, default_cols, default_rows);
    defer term.destroy();
    try term.waitForAltScreen(true, default_timeout_ms);
    try term.waitForText("testing", default_timeout_ms);

    // Start gated turn 1.
    try term.sendText("start long work");
    try term.sendKey(.enter, .{});
    try sb.waitForGateReady("turn1", default_timeout_ms);

    // Queue a message, verify it follows the prompt, and cancel via Ctrl+X.
    try term.sendText("drop me with ctrl-x");
    try term.sendKey(.enter, .{});
    try term.waitForAll(&.{ "Queued", "drop me with ctrl-x", "Ctrl+X cancel" }, default_timeout_ms);
    const screen = try term.screenText(ctx.gpa);
    defer ctx.gpa.free(screen);
    const prompt = std.mem.indexOf(u8, screen, "start long work") orelse return error.MissingPrompt;
    const queued = std.mem.indexOf(u8, screen, "Queued") orelse return error.MissingQueued;
    if (queued <= prompt) return error.PrematurelyPinnedQueue;
    _ = try countSessions(&sb);
    try term.sendKey(.key_x, .{ .ctrl = true });
    try term.waitForAbsent("drop me with ctrl-x", default_timeout_ms);
    try term.waitForAbsent("Queued", default_timeout_ms);
    // Cancel must leave the composer empty (unlike Up which restores it for edit).
    const composer_row = try term.rowText(ctx.gpa, default_rows - 3);
    defer ctx.gpa.free(composer_row);
    if (!std.mem.eql(u8, composer_row, " ❯")) {
        term.dumpScreen("Ctrl+X cancel should leave composer empty");
        return error.CancelPopulatedComposer;
    }

    // Queue a steer, press Up in empty composer to edit it, and re-submit.
    try term.sendText("initial draft steer");
    try term.sendKey(.enter, .{});
    try term.waitForAll(&.{ "Queued", "initial draft steer" }, default_timeout_ms);
    _ = try countSessions(&sb);
    try term.sendKey(.arrow_up, .{});
    try term.waitForAbsent("Queued", default_timeout_ms);
    try term.sendKey(.key_u, .{ .ctrl = true });
    try term.sendText("edited steer message");
    try term.sendKey(.enter, .{});
    try term.waitForAll(&.{ "Queued", "edited steer message" }, default_timeout_ms);

    // Switch away to tab 2, let turn 1 consume the steer and finish, then switch
    // back to tab 1: the delivered steer must NOT ghost-reappear as Queued.
    try term.sendKey(.key_n, .{ .ctrl = true });
    try term.waitForAbsent("edited steer message", default_timeout_ms);
    try sb.releaseGate("turn1");
    try term.sendKey(.digit_1, .{ .alt = true });
    try term.waitForAll(&.{ "steered turn finished", "idle · local/testing" }, default_timeout_ms);
    try term.waitForAbsent("Queued", default_timeout_ms);

    // Start gated turn 2 and send an immediate message via Ctrl+Enter.
    try term.sendText("slow turn to preempt");
    try term.sendKey(.enter, .{});
    try sb.waitForGateReady("turn2", default_timeout_ms);
    try term.sendText("urgent preempt message");
    try term.sendKey(.enter, .{ .ctrl = true });
    try term.waitForText("Sending now", default_timeout_ms);
    try sb.releaseGate("turn2");
    try term.waitForAll(&.{ "urgent reply landed", "idle · local/testing" }, default_timeout_ms);

    // Start gated turn 3 and interrupt with Ctrl+C.
    try term.sendText("cancelable turn");
    try term.sendKey(.enter, .{});
    try sb.waitForGateReady("turn3", default_timeout_ms);
    // The provider is blocked. Only animation ticks can advance the spinner
    // in pane 1 while the new, idle pane has keyboard focus.
    try windowKey(term, "s");
    try term.waitForAll(&.{ "│❯ 1 work ●", "▌❯ 3 work ·" }, default_timeout_ms);
    try term.waitForText("⠙", default_timeout_ms);
    try term.waitForText("⠹", default_timeout_ms);
    try windowKey(term, "c");
    try term.waitForAbsent("▌❯ 3", default_timeout_ms);
    try term.sendKey(.key_c, .{ .ctrl = true });
    try term.waitForText("interrupted", default_timeout_ms);
    try sb.releaseGate("turn3");
    try sb.prov.?.waitAndExpectSuccess(default_timeout_ms);

    try detachCleanly(term);
}

/// 7. Transcript-driven daily flow (271 sessions, heavy multi-tab):
/// create tabs with Ctrl+N, rename with /rename, switch with Opt+1/Opt+2 and
/// Opt+←/→, open Ctrl+S session tree, detach with Esc q, and reattach in a
/// fresh PTY preserving all tabs and transcript history.
fn scenarioTabsNavigationAndReattach(ctx: *const Context) !void {
    const json =
        \\{
        \\  "steps": [
        \\    {
        \\      "expect_contains": ["prompt in tab one"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"content\":\"reply-for-tab-one\"}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4}}",
        \\        "[DONE]"
        \\      ]
        \\    },
        \\    {
        \\      "expect_contains": ["prompt in tab two"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"content\":\"reply-for-tab-two\"}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4}}",
        \\        "[DONE]"
        \\      ]
        \\    }
        \\  ]
        \\}
    ;
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "07", .{
        .scenario_json = json,
    });
    defer sb.deinit();

    {
        const term = try sb.spawnMarlin(&.{}, default_cols, default_rows);
        defer term.destroy();
        try term.waitForAltScreen(true, default_timeout_ms);
        try term.waitForText("testing", default_timeout_ms);

        try term.sendText("prompt in tab one");
        try term.sendKey(.enter, .{});
        try term.waitForText("reply-for-tab-one", default_timeout_ms);

        // Ctrl+N opens tab 2.
        try term.sendKey(.key_n, .{ .ctrl = true });
        try term.waitForAbsent("reply-for-tab-one", default_timeout_ms);

        try term.sendText("/rename alpha-work");
        try term.sendKey(.enter, .{});
        try term.waitForRowContains(0, "alpha-work", default_timeout_ms);

        try term.sendText("prompt in tab two");
        try term.sendKey(.enter, .{});
        try term.waitForText("reply-for-tab-two", default_timeout_ms);

        // Opt+1 jumps back to tab 1; Opt+Right cycles to tab 2.
        try term.sendKey(.digit_1, .{ .alt = true });
        try term.waitForText("reply-for-tab-one", default_timeout_ms);
        try term.sendKey(.arrow_right, .{ .alt = true });
        try term.waitForText("reply-for-tab-two", default_timeout_ms);

        // Ctrl+S opens the live session tree overlay; Esc closes it.
        try term.sendKey(.key_s, .{ .ctrl = true });
        try term.waitForText("alpha-work", default_timeout_ms);
        try term.sendKey(.escape, .{});
        try term.waitForText("reply-for-tab-two", default_timeout_ms);

        // A non-newest selection distinguishes restored focus from creation order.
        try term.sendKey(.digit_1, .{ .alt = true });
        try term.waitForText("reply-for-tab-one", default_timeout_ms);
        try detachCleanly(term);
    }

    // Reattach in a brand-new PTY: both tabs and transcripts survive intact.
    {
        const reattached = try sb.spawnMarlin(&.{"attach"}, default_cols, default_rows);
        defer reattached.destroy();
        try reattached.waitForAltScreen(true, default_timeout_ms);
        try reattached.waitForRowContains(0, "alpha-work", default_timeout_ms);
        try reattached.waitForText("reply-for-tab-one", default_timeout_ms);
        try reattached.sendKey(.digit_2, .{ .alt = true });
        try reattached.waitForText("reply-for-tab-two", default_timeout_ms);
        try reattached.sendKey(.digit_1, .{ .alt = true });
        try reattached.waitForText("reply-for-tab-one", default_timeout_ms);
        try detachCleanly(reattached);
    }
    {
        const bare = try sb.spawnMarlin(&.{}, default_cols, default_rows);
        defer bare.destroy();
        try bare.waitForText("reply-for-tab-one", default_timeout_ms);
        try detachCleanly(bare);
    }

    try sb.prov.?.waitAndExpectSuccess(default_timeout_ms);
}

/// 8. Day-to-day long output, real SIGWINCH resize, vim normal-mode scrolling
/// (`gg`/`G`), cross-turn durable transcript search (`/`), and `?` help.
fn scenarioPinnedPromptResizeScrollSearch(ctx: *const Context) !void {
    // Turn 1 plants a unique marker in an earlier block; turn 2 streams 38 lines
    // so turn 1 scrolls completely off screen.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(ctx.gpa);
    var n: usize = 1;
    while (n <= 38) : (n += 1) {
        try body.print(ctx.gpa, "response body line {d:0>2} with text\\\\n", .{n});
    }
    try body.appendSlice(ctx.gpa, "BOTTOM_ANCHOR_MARKER");

    const json = try std.fmt.allocPrint(ctx.gpa,
        \\{{
        \\  "steps": [
        \\    {{
        \\      "expect_contains": ["plant top anchor"],
        \\      "sse": [
        \\        "{{\"choices\":[{{\"delta\":{{\"content\":\"TOP_ANCHOR_MARKER\"}}}}]}}",
        \\        "{{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":10,\"completion_tokens\":4}}}}",
        \\        "[DONE]"
        \\      ]
        \\    }},
        \\    {{
        \\      "expect_contains": ["PINNED_PROMPT_QUERY"],
        \\      "sse": [
        \\        "{{\"choices\":[{{\"delta\":{{\"content\":\"{s}\"}}}}]}}",
        \\        "{{\"choices\":[{{\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":15,\"completion_tokens\":120}}}}",
        \\        "[DONE]"
        \\      ]
        \\    }}
        \\  ]
        \\}}
    , .{body.items});
    defer ctx.gpa.free(json);

    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "08", .{
        .scenario_json = json,
    });
    defer sb.deinit();

    const term = try sb.spawnMarlin(&.{}, default_cols, default_rows);
    defer term.destroy();
    try term.waitForAltScreen(true, default_timeout_ms);
    try term.waitForText("testing", default_timeout_ms);

    try term.sendText("plant top anchor");
    try term.sendKey(.enter, .{});
    try term.waitForAll(&.{ "TOP_ANCHOR_MARKER", "idle · local/testing" }, default_timeout_ms);

    try term.sendText("PINNED_PROMPT_QUERY");
    try term.sendKey(.enter, .{});
    try term.waitForAll(&.{ "BOTTOM_ANCHOR_MARKER", "idle · local/testing" }, default_timeout_ms);
    try term.waitForAbsent("TOP_ANCHOR_MARKER", default_timeout_ms);

    // Resize mid-session (real TIOCSWINSZ / SIGWINCH) and confirm clean reflow.
    try term.resize(64, 20);
    try term.waitForText("BOTTOM_ANCHOR_MARKER", default_timeout_ms);
    try term.resize(default_cols, default_rows);
    try term.waitForText("BOTTOM_ANCHOR_MARKER", default_timeout_ms);

    // Normal mode: `gg` scrolls to top, `G` jumps back to bottom (returning to insert mode).
    try term.sendKey(.escape, .{});
    try term.sendText("gg");
    try term.waitForText("TOP_ANCHOR_MARKER", default_timeout_ms);
    try term.sendText("G");
    try term.waitForText("BOTTOM_ANCHOR_MARKER", default_timeout_ms);
    try term.waitForAbsent("TOP_ANCHOR_MARKER", default_timeout_ms);

    // Return to normal mode, open `/` search, wait for `session matches`, and jump.
    try term.sendKey(.escape, .{});
    try term.sendText("/");
    try term.waitForText("search this session", default_timeout_ms);
    try term.sendText("TOP_ANCHOR_MARKER");
    try term.sendKey(.enter, .{});
    try term.waitForText("session matches", default_timeout_ms);
    try term.sendKey(.enter, .{});
    try term.waitForAbsent("session matches", default_timeout_ms);
    try term.waitForText("TOP_ANCHOR_MARKER", default_timeout_ms);

    // Shortcut help `?` opens from normal mode and `Esc` dismisses.
    try term.sendText("?");
    try term.waitForText("NORMAL MODE · shortcuts", default_timeout_ms);
    try term.sendKey(.escape, .{});
    try term.waitForAbsent("NORMAL MODE · shortcuts", default_timeout_ms);

    try detachCleanly(term);
    try sb.prov.?.waitAndExpectSuccess(default_timeout_ms);
}

/// 9. Transcript-driven daily flow (43 shell transcripts across 14 sessions):
/// run a one-shot `!! <cmd>` and an interactive `!!` shell inside the real TUI,
/// verify live PTY output renders and `Ctrl+D` returns cleanly to the session.
fn scenarioLiveShellTab(ctx: *const Context) !void {
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "09", .{});
    defer sb.deinit();

    const term = try sb.spawnMarlin(&.{}, default_cols, default_rows);
    defer term.destroy();
    try term.waitForAltScreen(true, default_timeout_ms);
    try term.waitForText("testing", default_timeout_ms);

    // One-shot shell command `!! echo ...` runs and returns to the agent tab.
    try term.sendText("!! echo MARLIN_ONESHOT_SHELL_OK");
    try term.sendKey(.enter, .{});
    try term.waitForAll(&.{ "MARLIN_ONESHOT_SHELL_OK", "exited 0", "testing" }, default_timeout_ms);

    // Interactive shell `!!` opens, runs a command, and exits on Ctrl+D.
    try term.sendText("!!");
    try term.sendKey(.enter, .{});
    try term.waitForRowContains(0, "$ 1 ", default_timeout_ms);
    try term.sendText("echo MARLIN_INTERACTIVE_$((3+4))\r");
    try term.waitForText("MARLIN_INTERACTIVE_7", default_timeout_ms);
    // An external foreground job with no output. /bin/sh has no OSC 133.
    try term.waitForAbsent("●", default_timeout_ms);
    try term.sendText("cat\r");
    try term.waitForRowContains(0, "●", default_timeout_ms);
    try term.sendKey(.key_c, .{ .ctrl = true });
    try term.waitForAbsent("●", default_timeout_ms);
    try term.sendKey(.key_d, .{ .ctrl = true });
    // Returned to the normal agent composer (shows model name in status bar).
    try term.waitForText("testing", default_timeout_ms);

    try detachCleanly(term);
}

/// 10. Day-to-day history recall (`Up`), fuzzy history search (`Ctrl+R`),
/// `/help`, `/cwd`, `/model` picker, and empty-composer shortcuts.
fn scenarioHistoryRecallAndCommands(ctx: *const Context) !void {
    const json =
        \\{
        \\  "steps": [
        \\    {
        \\      "expect_contains": ["first unique alpha prompt"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"content\":\"ack-alpha\"}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}",
        \\        "[DONE]"
        \\      ]
        \\    },
        \\    {
        \\      "expect_contains": ["second beta prompt"],
        \\      "sse": [
        \\        "{\"choices\":[{\"delta\":{\"content\":\"ack-beta\"}}]}",
        \\        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}",
        \\        "[DONE]"
        \\      ]
        \\    }
        \\  ]
        \\}
    ;
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "10", .{
        .scenario_json = json,
    });
    defer sb.deinit();

    const term = try sb.spawnMarlin(&.{}, default_cols, default_rows);
    defer term.destroy();
    try term.waitForAltScreen(true, default_timeout_ms);
    try term.waitForText("testing", default_timeout_ms);

    try term.sendText("first unique alpha prompt");
    try term.sendKey(.enter, .{});
    try term.waitForAll(&.{ "ack-alpha", "idle · local/testing" }, default_timeout_ms);

    try term.sendText("second beta prompt");
    try term.sendKey(.enter, .{});
    try term.waitForAll(&.{ "ack-beta", "idle · local/testing" }, default_timeout_ms);

    // Up recalls the newest prompt; Ctrl+U clears the composer.
    try term.sendKey(.arrow_up, .{});
    try term.waitForText("second beta prompt", default_timeout_ms);
    try term.sendKey(.key_u, .{ .ctrl = true });

    // Ctrl+R fuzzy history search finds the first prompt and populates composer.
    try term.sendKey(.key_r, .{ .ctrl = true });
    try term.sendText("alpha");
    try term.waitForText("first unique alpha prompt", default_timeout_ms);
    try term.sendKey(.enter, .{});
    try term.sendKey(.key_u, .{ .ctrl = true });

    // `/model` picker opens and Esc closes it cleanly.
    try term.sendText("/model");
    try term.sendKey(.enter, .{});
    try term.waitForText("local/testing", default_timeout_ms);
    try term.sendKey(.escape, .{});

    // `/help` opens shortcut help and Esc closes it.
    try term.sendText("/help");
    try term.sendKey(.enter, .{});
    try term.waitForText("NORMAL MODE · shortcuts", default_timeout_ms);
    try term.sendKey(.escape, .{});
    try term.waitForAbsent("NORMAL MODE · shortcuts", default_timeout_ms);

    // Ctrl+D archives the new session and returns to the previous tab.
    try term.sendKey(.key_n, .{ .ctrl = true });
    try term.waitForAbsent("ack-beta", default_timeout_ms);
    try term.sendKey(.key_d, .{ .ctrl = true });
    try term.waitForText("ack-beta", default_timeout_ms);

    // Without Esc, Ctrl+W must keep this conversation and offer a split.
    try term.sendKey(.key_w, .{ .ctrl = true });
    try term.waitForAll(&.{ "ack-beta", "v right · s below" }, default_timeout_ms);
    try term.sendText("v");
    try term.waitForAll(&.{ "ack-beta", "▌" }, default_timeout_ms);

    try detachCleanly(term);
    try sb.prov.?.waitAndExpectSuccess(default_timeout_ms);
}

fn scenarioLocalShellTabs(ctx: *const Context) !void {
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "11", .{});
    defer sb.deinit();
    {
        const term = try sb.spawnMarlin(&.{}, default_cols, default_rows);
        defer term.destroy();
        try term.waitForText("testing", default_timeout_ms);
        try term.sendText("!! echo BEFORE_LOCAL_SHELL\r");
        try term.waitForAll(&.{ "BEFORE_LOCAL_SHELL", "exited 0", "local/testing" }, default_timeout_ms);
        try term.sendText("! echo LOCAL_ONESHOT\r");
        try term.waitForAll(&.{ "BEFORE_LOCAL_SHELL", "LOCAL_ONESHOT", "press Enter to return" }, default_timeout_ms);
        try term.sendKey(.enter, .{});
        try term.waitForText("local/testing", default_timeout_ms);
        try term.waitForAbsent("LOCAL_ONESHOT", default_timeout_ms);
        try term.sendText("!\r");
        try term.waitForText("local shell", default_timeout_ms);
        try term.sendText("kept=eleven; echo FIRST-$kept\r");
        try term.waitForAll(&.{ "BEFORE_LOCAL_SHELL", "FIRST-eleven", "local shell" }, default_timeout_ms);
        try term.waitForAbsent("●", default_timeout_ms);
        try term.sendText("cat\r");
        try term.waitForRowContains(0, "●", default_timeout_ms);
        try term.sendKey(.digit_1, .{ .alt = true });
        try term.waitForText("testing", default_timeout_ms);
        try term.waitForRowContains(0, "●", default_timeout_ms);
        try term.sendKey(.digit_2, .{ .alt = true });
        try term.waitForText("FIRST-eleven", default_timeout_ms);
        try term.sendKey(.key_d, .{ .ctrl = true });
        try term.waitForAbsent("●", default_timeout_ms);
        try term.sendKey(.digit_1, .{ .alt = true });
        try term.waitForText("testing", default_timeout_ms);
        // Keep the command alive long enough to observe its tab identity.
        const makefile = try std.fs.path.join(ctx.gpa, &.{ sb.work_dir, "Makefile" });
        defer ctx.gpa.free(makefile);
        try Io.Dir.cwd().writeFile(ctx.io, .{
            .sub_path = makefile,
            .data = "install:\n\t@echo INSTALL_READY; read answer; echo FINISHED-$$answer\n",
        });
        try term.sendText("! make install\r");
        try term.waitForAll(&.{ "BEFORE_LOCAL_SHELL", "INSTALL_READY" }, default_timeout_ms);
        try term.waitForRowContains(0, "❯ 1 work ●", default_timeout_ms);
        try term.waitForAbsent("$ ⌂3 ", default_timeout_ms);
        try term.sendKey(.arrow_right, .{ .alt = true });
        try term.waitForText("FIRST-eleven", default_timeout_ms);
        try term.waitForAbsent("INSTALL_READY", default_timeout_ms);
        try term.sendKey(.arrow_left, .{ .alt = true });
        try term.waitForText("INSTALL_READY", default_timeout_ms);
        try term.sendText("done\r");
        try term.waitForAll(&.{ "FINISHED-done", "press Enter to return" }, default_timeout_ms);
        try term.sendKey(.enter, .{});
        try term.waitForText("local/testing", default_timeout_ms);
        try term.sendText("!\r");
        try term.waitForRowContains(0, "$ ⌂3 ", default_timeout_ms);
        try term.sendText("echo SECOND-${kept:-empty}\r");
        try term.waitForText("SECOND-empty", default_timeout_ms);
        try term.sendKey(.arrow_left, .{ .alt = true });
        try term.waitForText("FIRST-eleven", default_timeout_ms);
        try term.sendKey(.key_b, .{ .ctrl = true });
        try term.sendText("q");
        if ((try term.waitForExit(default_timeout_ms)).code != 0) return error.UnexpectedExitCode;
    }
    try std.testing.expectEqual(@as(usize, 1), try countSessions(&sb));
    const term = try sb.spawnMarlin(&.{"attach"}, default_cols, default_rows);
    defer term.destroy();
    try term.waitForRowContains(0, "$ ⌂3 ", default_timeout_ms);
    try term.waitForAll(&.{ "BEFORE_LOCAL_SHELL", "FIRST-eleven" }, default_timeout_ms);
    try term.sendText("echo RESTORED-$kept\r");
    try term.waitForText("RESTORED-eleven", default_timeout_ms);
    try term.sendKey(.key_d, .{ .ctrl = true });
    try term.waitForAbsent("$ ⌂3 ", default_timeout_ms);
    try term.waitForText("testing", default_timeout_ms);
    try term.sendKey(.arrow_left, .{ .alt = true });
    try term.waitForText("SECOND-empty", default_timeout_ms);
    try term.sendKey(.key_d, .{ .ctrl = true });
    try term.waitForAbsent("$ ⌂2 ", default_timeout_ms);
    try term.waitForText("testing", default_timeout_ms);
    try term.waitForAbsent("eleven", default_timeout_ms);
    try detachCleanly(term);
}

/// Route the SSH child to a second isolated daemon. Both daemons allocate
/// their first shell ID, so a connection mixup would type into the wrong PTY.
fn scenarioRemoteLocalShells(ctx: *const Context) !void {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var remote = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "12-server", .{});
    defer remote.deinit();
    var local = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "12-client", .{});
    defer local.deinit();
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = try std.fs.path.join(a, &.{ remote.work_dir, "where" }), .data = "SESSION_HOST\n" });
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = try std.fs.path.join(a, &.{ local.work_dir, "where" }), .data = "LOCAL_HOST\n" });
    try local.env.put("TEST_HOME", remote.work_dir);
    try local.env.put("TEST_SOCKET", remote.env.get("MARLIN_SOCKET").?);
    try local.env.put("TEST_STATE", remote.env.get("XDG_STATE_HOME").?);
    try local.env.put("TEST_MARLIN", ctx.marlin_bin);
    try local.env.put("PATH", try std.fmt.allocPrint(a, "{s}:/usr/bin:/bin", .{local.work_dir}));
    try Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fs.path.join(a, &.{ local.work_dir, "ssh" }),
        .flags = .{ .permissions = .fromMode(0o700) },
        .data =
        \\#!/bin/sh
        \\unset MARLIN_REMOTE
        \\HOME="$TEST_HOME" MARLIN_SOCKET="$TEST_SOCKET" XDG_STATE_HOME="$TEST_STATE" exec "$TEST_MARLIN" _pipe
        \\
        ,
    });
    const term = try local.spawnMarlin(&.{ "--remote", "victory" }, default_cols, default_rows);
    defer term.destroy();
    try term.waitForText("testing", default_timeout_ms);
    try term.sendText("!exit 7\r");
    try term.waitForText("exit 7 · press Enter", default_timeout_ms);
    try term.sendText("\r");
    try term.waitForText("testing", default_timeout_ms);
    try term.sendText("!cat where\r");
    try term.waitForAll(&.{ "LOCAL_HOST", "press Enter to return" }, default_timeout_ms);
    try term.sendText("\r");
    try term.waitForText("testing", default_timeout_ms);
    try term.expectClipboard("!c cat where\r", "LOCAL_HOST");
    try term.expectClipboard("!!c cat where\r", "SESSION_HOST");
    try term.sendText("!!\r");
    try term.waitForAbsent("testing", default_timeout_ms);
    try term.sendText("echo LIVE_$(cat where)\r");
    try term.waitForText("LIVE_SESSION_HOST", default_timeout_ms);
    try term.sendKey(.key_b, .{ .ctrl = true });
    try term.sendText("l");
    try term.waitForRowContains(0, "$ ⌂2 ", default_timeout_ms);
    try term.sendText("cat where\r");
    try term.waitForText("LOCAL_HOST", default_timeout_ms);
    try term.sendKey(.digit_1, .{ .alt = true });
    try term.waitForText("SESSION_HOST", default_timeout_ms);
    try term.waitForAbsent("LOCAL_HOST", default_timeout_ms);
    try term.sendKey(.key_d, .{ .ctrl = true });
    try term.waitForText("testing", default_timeout_ms);
    try term.sendKey(.digit_2, .{ .alt = true });
    // A PTY read can stop between the new body and the old status row.
    // Observe both sides of the switch before typing into the composer.
    try term.waitForAll(&.{ "LOCAL_HOST", "local shell" }, default_timeout_ms);
    try term.sendKey(.key_d, .{ .ctrl = true });
    try term.waitForAbsent("$ ⌂2 ", default_timeout_ms);
    try term.waitForText("local/testing", default_timeout_ms);
    try term.sendText("/host local");
    try term.waitForText("/host local", default_timeout_ms);
    try term.sendKey(.enter, .{});
    try term.waitForRowContains(0, "❯ v1 work", default_timeout_ms);
    try term.waitForRowContains(0, "❯ ⌂2 work", default_timeout_ms);
    try term.waitForAbsent("SESSION_HOST", default_timeout_ms);
    try term.expectClipboard("!!c cat where\r", "LOCAL_HOST");
    try term.waitForText("LOCAL_HOST", default_timeout_ms);
    try term.sendKey(.digit_1, .{ .alt = true });
    try term.waitForText("SESSION_HOST", default_timeout_ms);
    try term.waitForAbsent("LOCAL_HOST", default_timeout_ms);
    try term.sendText("/go local\r");
    try term.waitForText("host · local", default_timeout_ms);
    try term.sendKey(.enter, .{});
    try term.waitForText("LOCAL_HOST", default_timeout_ms);
    try term.sendText("/search --all SESSION_HOST\r");
    try term.waitForText("search results", default_timeout_ms);
    try term.sendKey(.enter, .{});
    try term.waitForText("SESSION_HOST", default_timeout_ms);
    try term.waitForAbsent("LOCAL_HOST", default_timeout_ms);
    try term.sendText("/workspace save demo\r");
    try term.waitForText("saved workspace demo", default_timeout_ms);
    try term.sendKey(.digit_2, .{ .alt = true });
    try term.waitForText("LOCAL_HOST", default_timeout_ms);
    try detachCleanly(term);

    const again = try local.spawnMarlin(&.{ "--remote", "victory" }, default_cols, default_rows);
    defer again.destroy();
    try again.waitForText("SESSION_HOST", default_timeout_ms);
    try again.sendText("/workspace open demo\r");
    try again.waitForRowContains(0, "❯ ⌂2 work", default_timeout_ms);
    try again.waitForText("LOCAL_HOST", default_timeout_ms);
    try again.sendKey(.digit_1, .{ .alt = true });
    try again.waitForText("SESSION_HOST", default_timeout_ms);
    try again.sendText("/rename remote-build\r");
    try again.waitForRowContains(0, "remote-build", default_timeout_ms);
    try again.sendKey(.digit_2, .{ .alt = true });
    try again.waitForText("LOCAL_HOST", default_timeout_ms);
    try again.sendText("/vsplit remote-build\r");
    try again.waitForAll(&.{ "LOCAL_HOST", "SESSION_HOST", "▌" }, default_timeout_ms);
    try again.sendText("!! echo REMOTE_SIDE_$((3+5))\r");
    // Earlier commands also say "exited 0". Until this one exits, its shell
    // still owns the keyboard.
    try again.waitForAll(&.{ "LOCAL_HOST", "REMOTE_SIDE_8", "REMOTE_SIDE_$((3+5)) · exited 0" }, default_timeout_ms);
    // Alt+2 would leave focus here because that tab already has a pane.
    try again.sendKey(.key_w, .{ .ctrl = true });
    try again.sendKey(.arrow_left, .{});
    try again.waitForText("▌❯ ⌂2 work", default_timeout_ms);
    try again.sendText("/only\r");
    try again.waitForAbsent("REMOTE_SIDE_8", default_timeout_ms);
    try again.waitForText("LOCAL_HOST", default_timeout_ms);
    try detachCleanly(again);
}

/// Approval must cross the actual TUI/daemon boundary before the rule
/// appears in the next provider request. No extra inference on reflection.
fn scenarioDriverProfile(ctx: *const Context) !void {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const rule = "Always run the fixture tests.";
    const response = try std.json.Stringify.valueAlloc(a, .{
        .choices = .{.{ .delta = .{ .role = "assistant", .content = "Fixture response" }, .finish_reason = "stop" }},
        .usage = .{ .prompt_tokens = 10, .completion_tokens = 5 },
    }, .{});
    const json = try std.json.Stringify.valueAlloc(a, .{ .steps = .{
        .{ .expect_contains = .{rule}, .sse = .{ response, "[DONE]" } },
        .{ .expect_contains = .{ "Learned preferences", "## project: work", "- " ++ rule, "next request" }, .sse = .{ response, "[DONE]" } },
    } }, .{});
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "13", .{ .scenario_json = json });
    defer sb.deinit();
    const term = try sb.spawnMarlin(&.{}, default_cols, default_rows);
    defer term.destroy();
    try term.waitForAltScreen(true, default_timeout_ms);
    try term.waitForText("testing", default_timeout_ms);
    try term.sendText(rule ++ "\r");
    try term.waitForText("Fixture response", default_timeout_ms);
    try term.sendText("/profile review\r");
    try term.waitForText("/profile reject", default_timeout_ms);
    try term.sendText("/profile accept\r");
    try term.waitForText("Accepted.", default_timeout_ms);
    try term.sendText("/profile show\r");
    try term.waitForAll(&.{ "Handwritten preferences", "Learned preferences", rule }, default_timeout_ms);
    try term.sendText("next request\r");
    try sb.prov.?.waitAndExpectSuccess(default_timeout_ms);
    try detachCleanly(term);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

/// A real daemon and terminal, with an isolated fake Claude executable.
fn scenarioMeditation(ctx: *const Context) !void {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const rule = "Always keep answers short.";
    const response = try std.json.Stringify.valueAlloc(a, .{
        .choices = .{.{ .delta = .{ .role = "assistant", .content = "Read request" }, .finish_reason = "stop" }},
        .usage = .{ .prompt_tokens = 10, .completion_tokens = 5 },
    }, .{});
    const native_rule = "Always give an example.";
    const native_answer = try std.json.Stringify.valueAlloc(a, .{ .choices = .{.{ .rule = "Include a concrete example when explaining a new concept.", .evidence = .{0} }} }, .{});
    const native_turn = try std.json.Stringify.valueAlloc(a, .{
        .choices = .{.{ .delta = .{ .role = "assistant", .content = "Example request received" }, .finish_reason = "stop" }},
    }, .{});
    const native_response = try std.json.Stringify.valueAlloc(a, .{
        .choices = .{.{ .delta = .{ .role = "assistant", .content = native_answer }, .finish_reason = "stop" }},
    }, .{});
    const json = try std.json.Stringify.valueAlloc(a, .{ .steps = .{
        .{ .expect_contains = .{rule}, .sse = .{ response, "[DONE]" } },
        .{ .expect_contains = .{ "Keep replies brief and direct.", "I prefer more detail." }, .sse = .{ response, "[DONE]" } },
        .{ .expect_contains = .{native_rule}, .sse = .{ native_turn, "[DONE]" } },
        .{ .expect_contains = .{ "Identify durable preferences", native_rule }, .sse = .{ native_response, "[DONE]" } },
    } }, .{});
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "14", .{ .scenario_json = json });
    defer sb.deinit();
    const home = sb.env.get("HOME").?;
    // Hold each guest response until the PTY has rendered the animation.
    // Open both ends so the frame may arrive before the guest starts.
    const path = try std.fs.path.joinZ(a, &.{ home, "release" });
    if (mkfifo(path.ptr, 0o600) != 0) return error.CreateMeditationGate;
    const gate = std.c.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    if (gate < 0) return error.OpenMeditationGate;
    defer _ = std.c.close(gate);
    const bin = try std.fs.path.join(a, &.{ home, "fake-claude" });
    try sb.env.put("MARLIN_CLAUDE_CODE_BIN", bin);
    try sb.env.put("USER", "meditation-user");
    for (0..2) |i| {
        const brief = "Keep replies brief and direct.";
        const decision = try std.json.Stringify.valueAlloc(a, .{ .choices = .{.{
            .rule = if (i == 0) brief else "Explain important reasoning and implementation details.",
            .replaces = if (i == 0) @as(?[]const u8, null) else brief,
            .evidence = .{0},
        }} }, .{});
        try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/decision-{d}", .{ home, i }), .data = try std.json.Stringify.valueAlloc(a, .{ .is_error = false, .result = decision }, .{}) });
    }
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = bin, .flags = .{ .permissions = .fromMode(0o700) }, .data =
        \\#!/bin/sh
        \\set -eu
        \\test "$USER" = meditation-user || exit 4
        \\test "$1" = -p && test "$2" = --model && test "$3" = claude-opus-5-5 || exit 1
        \\test "$6" = --no-session-persistence && test "$7" = --tools && test -z "$8" && test "$9" = --strict-mcp-config || exit 2
        \\batch=$(cat)
        \\case "$batch" in
        \\  *"Always keep answers short."*) n=0 ;;
        \\  *"Keep replies brief and direct."*"I prefer more detail."*) n=1 ;;
        \\  *) exit 3 ;;
        \\esac
        \\IFS= read -r _ < "$HOME/release"
        \\cat "$HOME/decision-$n"
        \\
    });
    const term = try sb.spawnMarlin(&.{}, default_cols, default_rows);
    defer term.destroy();
    try term.waitForAltScreen(true, default_timeout_ms);
    try term.waitForText("marlin", default_timeout_ms);
    try term.sendText("/model local/testing\r");
    try term.waitForText("testing", default_timeout_ms);
    try term.sendText(rule ++ "\r");
    try term.waitForText("Read request", default_timeout_ms);
    try term.sendText("/meditate\r");
    try term.waitForText("zZ", default_timeout_ms);
    if (std.c.write(gate, "go\n", 3) != 3) return error.ReleaseMeditation;
    try term.waitForText("Keep replies brief and direct.", default_timeout_ms);
    try term.sendText("/profile reflect\r");
    try term.waitForText("No new messages", default_timeout_ms);
    try term.sendText("/profile every 1 24\r");
    try term.waitForText("Meditate after 1", default_timeout_ms);
    // Unset auto must be enabled without an opt-in command.
    try term.sendText("I prefer more detail.\r");
    try term.waitForText("zZ", default_timeout_ms);
    if (std.c.write(gate, "go\n", 3) != 3) return error.ReleaseMeditation;
    try term.waitForText("Meditation updated", default_timeout_ms);
    try term.sendText("/profile\r");
    try term.waitForText("Explain important reasoning", default_timeout_ms);
    try term.sendText("/profile undo\r");
    try term.waitForText("Undid the last preference", default_timeout_ms);
    // Switch the worker from a guest to the sandbox's native provider.
    try term.sendText("/profile auto off\r");
    try term.waitForText("Automatic meditation off", default_timeout_ms);
    try term.sendText("/profile model local/testing\r");
    try term.waitForText("Meditation model · local/testing", default_timeout_ms);
    try term.sendText(native_rule ++ "\r");
    try term.waitForText("Example request received", default_timeout_ms);
    try term.sendText("/meditate\r");
    try sb.prov.?.waitAndExpectSuccess(default_timeout_ms);
    try term.waitForText("Include a concrete example", default_timeout_ms);
    try detachCleanly(term);
}

fn windowKey(term: *PtyTerm, key: []const u8) !void {
    try term.sendKey(.key_w, .{ .ctrl = true });
    try term.sendText(key);
}

fn scenarioPanes(ctx: *const Context) !void {
    var sb = try Sandbox.create(ctx.gpa, ctx.io, ctx.marlin_bin, ctx.fakeprov_bin, "15", .{});
    defer sb.deinit();
    const term = try sb.spawnMarlin(&.{}, 141, 40);
    defer term.destroy();
    try term.waitForText("testing", default_timeout_ms);
    try term.sendText("left-draft");
    try term.sendKey(.escape, .{});
    try windowKey(term, "v");
    try term.waitForAll(&.{ "left-draft", "▌" }, default_timeout_ms);
    try term.sendText("right-draft");
    try term.waitForAll(&.{ "left-draft", "right-draft" }, default_timeout_ms);
    try term.sendKey(.escape, .{});
    try windowKey(term, "h");
    // With both tabs on screen, cycling must leave the left pane focused.
    try term.sendKey(.arrow_right, .{});
    try windowKey(term, "z");
    try term.waitForAbsent("right-draft", default_timeout_ms);
    try term.waitForText("left-draft", default_timeout_ms);
    // Zoom makes focus observable. The draft in each pane must survive.
    try term.sendKey(.key_w, .{ .ctrl = true });
    try term.sendKey(.arrow_right, .{});
    try term.waitForText("right-draft", default_timeout_ms);
    try term.waitForAbsent("left-draft", default_timeout_ms);
    try term.sendKey(.key_w, .{ .ctrl = true });
    try term.sendKey(.arrow_left, .{});
    try term.waitForText("left-draft", default_timeout_ms);
    try term.waitForAbsent("right-draft", default_timeout_ms);
    try windowKey(term, "z");
    try term.waitForText("right-draft", default_timeout_ms);
    try term.resize(38, 18);
    try term.waitForAbsent("right-draft", default_timeout_ms);
    try term.resize(141, 40);
    try term.waitForAll(&.{ "left-draft", "right-draft" }, default_timeout_ms);
    try windowKey(term, "l");
    try term.sendText("A");
    try term.sendKey(.key_u, .{ .ctrl = true });
    try term.sendText("/split !! echo REMOTE_$((6*7))\r");
    try term.waitForAll(&.{ "left-draft", "REMOTE_42", "exited 0" }, default_timeout_ms);
    try term.sendText("! echo INLINE_$((5+6)); read answer; echo END-$answer\r");
    try term.waitForAll(&.{ "left-draft", "REMOTE_42", "INLINE_11", "▌❯ 3 " }, default_timeout_ms);
    try term.waitForAbsent("$ ⌂4 ", default_timeout_ms);
    try term.sendKey(.key_b, .{ .ctrl = true });
    try term.sendText("wk");
    try term.waitForText("▌❯ 2 ", default_timeout_ms);
    try term.waitForAll(&.{ "REMOTE_42", "INLINE_11" }, default_timeout_ms);
    try windowKey(term, "j");
    try term.waitForText("▌❯ 3 ", default_timeout_ms);
    try term.sendText("yes\r");
    try term.waitForAll(&.{ "END-yes", "press Enter to return" }, default_timeout_ms);
    try term.sendKey(.enter, .{});
    try term.waitForAbsent("INLINE_11", default_timeout_ms);
    try term.sendText("/split !\r");
    try term.waitForText("local shell", default_timeout_ms);
    try term.sendText("echo LOCAL_$((2+3))\r");
    try term.waitForAll(&.{ "left-draft", "REMOTE_42", "LOCAL_5" }, default_timeout_ms);
    try term.sendKey(.key_b, .{ .ctrl = true });
    try term.sendText("wz");
    try term.waitForAbsent("REMOTE_42", default_timeout_ms);
    try term.waitForText("LOCAL_5", default_timeout_ms);
    // Leave a live shell via its prefix, then return from an empty prompt.
    try term.sendKey(.key_b, .{ .ctrl = true });
    try term.sendText("w");
    try term.sendKey(.arrow_up, .{});
    try term.waitForText("REMOTE_42", default_timeout_ms);
    try term.waitForAbsent("LOCAL_5", default_timeout_ms);
    // Tab 3 above tab 4. A direct jump must not pull focus into the shell.
    try term.sendKey(.digit_4, .{ .alt = true });
    try term.waitForText("tab already in another pane", default_timeout_ms);
    try term.waitForText("REMOTE_42", default_timeout_ms);
    // Close the pane above 3 so tab 2 becomes available.
    try windowKey(term, "k");
    try term.waitForText("▌❯ 2 work ·", default_timeout_ms);
    try windowKey(term, "c");
    try term.waitForText("▌❯ 3 work ·", default_timeout_ms);
    // Wrap in both directions, skipping the shell (4) and the left pane (1).
    try term.sendKey(.arrow_right, .{ .alt = true });
    try term.waitForText("▌❯ 2 work ·", default_timeout_ms);
    try term.waitForAbsent("REMOTE_42", default_timeout_ms);
    try term.sendKey(.arrow_left, .{ .alt = true });
    try term.waitForText("REMOTE_42", default_timeout_ms);
    try term.waitForText("▌❯ 3 work ·", default_timeout_ms);
    try term.sendKey(.key_w, .{ .ctrl = true });
    try term.sendKey(.arrow_down, .{});
    try term.waitForText("LOCAL_5", default_timeout_ms);
    try term.waitForText("▌$ ⌂4 ", default_timeout_ms);
    try term.sendKey(.digit_3, .{ .alt = true });
    try term.waitForText("tab already in another pane", default_timeout_ms);
    try term.waitForText("LOCAL_5", default_timeout_ms);
    try term.waitForAbsent("REMOTE_42", default_timeout_ms);
    try term.sendKey(.key_b, .{ .ctrl = true });
    try term.sendText("wz");
    try term.waitForText("REMOTE_42", default_timeout_ms);
    try term.sendKey(.key_b, .{ .ctrl = true });
    try term.sendText("wc");
    try term.waitForAbsent("LOCAL_5", default_timeout_ms);
    try term.waitForAll(&.{ "left-draft", "REMOTE_42" }, default_timeout_ms);
    try term.sendKey(.digit_4, .{ .alt = true });
    try term.waitForText("LOCAL_5", default_timeout_ms);
    try term.sendKey(.digit_3, .{ .alt = true });
    try term.waitForText("REMOTE_42", default_timeout_ms);
    try term.sendText("/workspace save panes\r");
    try term.waitForText("saved workspace panes", default_timeout_ms);
    try term.sendText("/only\r");
    try term.waitForAbsent("left-draft", default_timeout_ms);
    try term.waitForText("REMOTE_42", default_timeout_ms);
    try term.sendKey(.digit_1, .{ .alt = true });
    try term.waitForText("left-draft", default_timeout_ms);
    try term.sendKey(.digit_3, .{ .alt = true });
    try term.waitForText("REMOTE_42", default_timeout_ms);
    try term.sendText("/workspace open panes\r");
    try term.waitForAll(&.{ "REMOTE_42", "left-draft", "▌" }, default_timeout_ms);
    try detachCleanly(term);
    const again = try sb.spawnMarlin(&.{}, 141, 40);
    defer again.destroy();
    try again.waitForAll(&.{ "REMOTE_42", "left-draft", "▌" }, default_timeout_ms);
    try detachCleanly(again);
}
