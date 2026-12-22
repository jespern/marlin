//! Daemon-to-client message dispatch for the Marlin TUI. Split out of tui.zig;
//! operates on `*tui.App` and is re-exposed as `App.handleDaemonLine`.

const std = @import("std");
const tui = @import("tui.zig");
const App = tui.App;
const proto = @import("../core/proto.zig");
const config = @import("../core/config.zig");
const guest_auth = @import("../core/guest.zig");
const commands = @import("commands.zig");
const effects = @import("effects.zig");
const Editor = @import("editor.zig");
const layout_mod = @import("layout.zig");
const render = @import("render.zig");
const session_view = @import("session_view.zig");
const shell_tab = @import("shell_tab.zig");
const nowWallMs = render.nowWallMs;
const hasUnfinishedPlan = tui.hasUnfinishedPlan;
const deinitPlan = tui.deinitPlan;
const initial_replay_blocks = tui.initial_replay_blocks;
const onOff = tui.onOff;
const show_git_divergence = tui.show_git_divergence;
const validCatalogRate = tui.validCatalogRate;
const handleKey = tui.handleKey;

pub fn handle(self: *App, line: []u8) void {
    defer self.gpa.free(line);
    var arena_state = std.heap.ArenaAllocator.init(self.gpa);
    defer arena_state.deinit();
    const msg = proto.decode(proto.DaemonMsg, arena_state.allocator(), line) catch return;

    const scope = @import("pane_ui.zig").route(self, msg);
    defer if (scope) |s| s.leave();
    switch (msg) {
        .show_pane => |p| @import("pane_ui.zig").showRequested(self, p.sid, p.target_sid) catch self.setNotice("could not show session", .{}),
        .shell_opened => |m| shell_tab.opened(self, m),
        .shell_snapshot => |m| shell_tab.snapshot(self, m),
        .shell_output => |m| shell_tab.output(self, m),
        .shell_exited => |m| shell_tab.exited(self, m),
        .shell_signal => |signal| self.shellSignal(signal),
        .shell_list_result => {},
        .daemon_handover => |dh| {
            // The connection closes next; reconnecting quietly is the
            // whole point, and the token proves this client arrived.
            const n = @min(dh.token.len, self.handover_token.len);
            @memcpy(self.handover_token[0..n], dh.token[0..n]);
            self.handover_token_len = n;
            self.setNotice("restarting Marlin…", .{});
        },
        .daemon_notice => |dn| self.setNotice("{s}", .{dn.text}),
        .daemon_stopping => {
            // Deliberate shutdown must not enter the crash-reconnect path,
            // which would immediately autostart a replacement daemon.
            self.should_quit = true;
        },
        .blk => |b| {
            const view = self.liveView(b.sid) orelse return;
            const is_older_page_block = view.history_before_seq > 0 and b.b.seq < view.history_before_seq;
            const is_replacement_or_newer_page_block = view.history_after_seq > 0 or view.history_tail_reload;
            if (view.history_loading and (is_older_page_block or is_replacement_or_newer_page_block)) {
                self.bufferOlderBlock(b.b);
                return;
            }
            // Keep the bounded reading window intact instead of evicting
            // its first blocks underneath the reader. Existing forward
            // paging and G can catch up with the durable tail later.
            // This also applies during forward reconnect replay. A pending
            // echo still needs to see its matching durable delivery.
            if (view.scroll_up > 0 and view.blocks.items.len >= tui.history_window_blocks and
                b.b.seq > view.last_seq and (!view.history_loading or
                (view.history_before_seq == 0 and !tui.hasPendingInput(view.blocks.items))))
            {
                view.history_has_newer = true;
                view.releaseStreamingBuffers(self.gpa);
            }
            // While an old window is visible, live durable blocks advance
            // the known frontier without being spliced across the gap.
            if (view.history_has_newer and b.b.seq > view.last_seq) {
                view.last_seq = b.b.seq;
                view.recap.changed(b.b.ts);
                return;
            }
            if (b.b.seq <= view.last_seq) return;
            if (view.oldest_seq == 0) {
                view.oldest_seq = b.b.seq;
                // Compatibility with an older daemon that ignores the
                // tail request and performs a full replay without a
                // replay_done marker.
                if (b.b.seq == 1) {
                    view.history_complete = true;
                    if (view.history_before_seq == 0) view.history_loading = false;
                }
            }
            view.last_seq = b.b.seq;
            view.recap.changed(b.b.ts);
            self.applyBlock(b.b);
        },
        .replay_done => |replay| {
            const view = self.liveView(replay.sid) orelse return;
            defer if (view == &self.view) self.restorePosition();
            if (!replay.has_newer) {
                if (replay.turn_prompt) |prompt| {
                    if (prompt.session_id == view.sid and prompt.seq < replay.oldest_seq)
                        view.setOutsidePrompt(self.gpa, layout_mod.allocDurableRenderBlock(self.gpa, prompt) catch null);
                }
                if (replay.plan_pinned and hasUnfinishedPlan(replay.plan_items)) {
                    self.setPlan(replay.plan_items);
                } else {
                    deinitPlan(self.gpa, &view.plan);
                }
            }
            if (view.history_tail_reload) {
                self.finishReplacementHistoryPage(
                    replay.oldest_seq,
                    replay.newest_seq,
                    replay.has_older,
                    replay.has_newer,
                    self.search.target_seq,
                );
                return;
            }
            if (view.history_after_seq > 0 and replay.forward) {
                const anchor = view.history_after_seq -| 1;
                self.finishNewerHistoryPage(replay.oldest_seq, replay.newest_seq, replay.has_newer, anchor);
                return;
            }
            if (!replay.forward and replay.has_newer and replay.newest_seq > 0) {
                if (replay.oldest_seq > 0) view.oldest_seq = replay.oldest_seq;
                view.history_complete = !replay.has_older;
                self.conn.send(.{ .sub = .{
                    .skill_catalog = true,
                    .prompt_history_limit = Editor.max_history_entries,
                    .sid = view.sid,
                    .from_seq = replay.newest_seq +| 1,
                    .replay_limit = initial_replay_blocks,
                } }) catch self.setNotice("could not continue session replay", .{});
                return;
            }
            if (view.history_catch_up and replay.forward) {
                view.history_catch_up = false;
                if (replay.has_newer) {
                    self.requestTailReload();
                    return;
                }
            }
            if (replay.forward) {
                if (!view.history_has_newer) self.trimHistoryWindow(true);
                if (replay.has_newer and replay.newest_seq > 0) {
                    self.conn.send(.{ .sub = .{
                        .skill_catalog = true,
                        .prompt_history_limit = Editor.max_history_entries,
                        .sid = view.sid,
                        .from_seq = replay.newest_seq +| 1,
                        .replay_limit = initial_replay_blocks,
                    } }) catch self.setNotice("could not continue session replay", .{});
                } else {
                    view.history_loading = false;
                }
                return;
            }
            if (view.history_before_seq > 0) {
                self.finishOlderHistoryPage(replay.oldest_seq, replay.has_older);
                return;
            }
            if (replay.oldest_seq > 0) view.oldest_seq = replay.oldest_seq;
            view.history_complete = !replay.has_older;
            view.history_loading = false;
            view.history_before_seq = 0;
            view.history_after_seq = 0;
            view.history_tail_reload = false;
            view.history_has_newer = replay.has_newer;
            if (view.scroll_up > 0) view.scroll_up = std.math.maxInt(usize);
        },
        .delta => |d| {
            const view = self.liveView(d.sid) orelse return;
            if (view.history_has_newer) return;
            // Subscribed mid-stream: the daemon sends all of it so far.
            if (d.replace) {
                view.delta.clearRetainingCapacity();
                view.stream_layout_cache.reset(self.gpa);
            }
            view.delta.appendSlice(self.gpa, d.text) catch {};
            if (view == &self.view and self.stream_pacing) self.stream_pacing_active.store(true, .release);
        },
        .reasoning_delta => |d| {
            const view = self.liveView(d.sid) orelse return;
            if (view.history_has_newer) return;
            if (d.replace) view.reasoning_delta.clearRetainingCapacity();
            view.reasoning_delta.appendSlice(self.gpa, d.text) catch {};
        },
        .stream_status => |ss| {
            const view = self.liveView(ss.sid) orelse return;
            view.stream_bytes = ss.bytes;
            view.stream_quiet_ms = ss.quiet_ms;
            view.stream_status_at_ms = nowWallMs(self.io);
        },
        .guest_activity => |activity| {
            self.replaceCatalogGuestActivity(activity.sid, activity.items) catch {};
            if (self.liveView(activity.sid)) |view|
                view.replaceGuestActivity(self.gpa, activity.items) catch {};
        },
        .guest_quota => |quota| self.quotas.set(quota.backend, quota),
        .status => |s| {
            const status_now = nowWallMs(self.io);
            const prior_state = if (self.sessionSummary(s.sid)) |summary|
                summary.state
            else if (self.liveView(s.sid)) |view|
                view.state
            else
                null;
            if (s.pause == .none) self.updateCompletionUnread(s.sid, prior_state, s.state);
            if (self.liveView(s.sid) orelse self.saved_views.get(s.sid)) |recap_view| {
                if (s.state == .running or s.state == .awaiting_approval or
                    prior_state == .running or prior_state == .awaiting_approval)
                    recap_view.recap.changed(status_now);
            }
            self.updateSessionSummaryState(s.sid, s.state);
            for (self.sessions.items) |*summary| {
                if (summary.sid == s.sid) summary.pause = s.pause;
            }
            if (s.pause == .none and prior_state == .running and s.state != .running and
                (s.sid != self.view.sid or !self.terminal_focused))
            {
                if (s.state == .err)
                    self.queueTerminalNotification(s.sid, s.err_text orelse "Turn failed")
                else if (s.state == .idle or s.state == .done)
                    self.queueTerminalNotification(s.sid, "Turn finished");
            }
            const view = self.liveView(s.sid) orelse {
                if (self.saved_views.get(s.sid)) |saved| {
                    saved.state = s.state;
                    saved.pause = s.pause;
                    if (s.state != .err) saved.login_required = false;
                    if (s.err_text) |text| saved.login_required = guest_auth.loginRequiredBackend(text) != null;
                    if (s.usage_credits) |active| saved.usage_credits = active;
                    if (s.guest_pid) |pid| saved.guest_pid = pid;
                    if (s.turn_ms) |elapsed| saved.turn_started_ms = status_now - @as(i64, @intCast(elapsed));
                    if (s.phase) |phase| {
                        if (saved.turn_phase != phase) {
                            saved.phase_started_ms = if (s.phase_ms) |elapsed|
                                status_now - @as(i64, @intCast(elapsed))
                            else
                                status_now;
                            if (phase == .provider) {
                                saved.stream_bytes = 0;
                                saved.stream_quiet_ms = 0;
                                saved.stream_status_at_ms = 0;
                            }
                        } else if (s.phase_ms) |elapsed| {
                            saved.phase_started_ms = status_now - @as(i64, @intCast(elapsed));
                        }
                        saved.turn_phase = phase;
                    }
                    if (s.state == .idle or s.state == .err or s.state == .done) {
                        saved.setOutsidePrompt(self.gpa, null);
                        saved.turn_phase = .idle;
                        saved.phase_started_ms = 0;
                        saved.stream_bytes = 0;
                        saved.stream_quiet_ms = 0;
                        saved.stream_status_at_ms = 0;
                        saved.replaceGuestActivity(self.gpa, &.{}) catch {};
                        saved.releaseStreamingBuffers(self.gpa);
                    }
                }
                return;
            };
            // Old daemons ignore tail_limit/replay_done and finish their
            // full replay with status. Recognize that safe fallback.
            if (view.history_loading and view.history_before_seq == 0 and view.oldest_seq <= 1) {
                view.history_complete = true;
                view.history_loading = false;
            }
            if (s.state == .running and view.state != .running and view.state != .awaiting_approval) {
                self.clearCompletedPlan();
                view.spinner_frame = 0;
                view.turn_started_ms = if (s.turn_ms) |elapsed|
                    status_now - @as(i64, @intCast(elapsed))
                else
                    status_now;
                view.turn_phase = .starting;
                view.phase_started_ms = view.turn_started_ms;
            } else if (s.turn_ms) |elapsed| {
                view.turn_started_ms = status_now - @as(i64, @intCast(elapsed));
            }
            if (s.phase) |phase| {
                if (view.turn_phase != phase) {
                    view.phase_started_ms = if (s.phase_ms) |elapsed|
                        status_now - @as(i64, @intCast(elapsed))
                    else
                        status_now;
                    if (phase == .provider) {
                        view.stream_bytes = 0;
                        view.stream_quiet_ms = 0;
                        view.stream_status_at_ms = 0;
                    }
                } else if (s.phase_ms) |elapsed| {
                    view.phase_started_ms = status_now - @as(i64, @intCast(elapsed));
                }
                view.turn_phase = phase;
            }
            if (s.state != .running and s.state != .awaiting_approval) {
                view.stream_status_at_ms = 0;
                view.turn_phase = .idle;
                view.phase_started_ms = 0;
                view.replaceGuestActivity(self.gpa, &.{}) catch {};
                if (s.pause == .none) view.clearConfirmedQueued(self.gpa);
            }
            view.state = s.state;
            view.pause = s.pause;
            if (s.state != .err) view.login_required = false;
            if (s.err_text) |text| view.login_required = guest_auth.loginRequiredBackend(text) != null;
            if (s.usage_credits) |active| view.usage_credits = active;
            if (s.guest_pid) |pid| view.guest_pid = pid;
            self.syncAnimationTicker();
            if (s.state != .awaiting_approval) {
                view.pending = null;
                view.question = null;
            }
            if (s.state == .idle or s.state == .err or s.state == .done) {
                view.setOutsidePrompt(self.gpa, null);
                self.releaseStreamingBuffers();
            }
            // An error state never arrives bare: show its reason in the
            // notice slot (the transcript note holds the durable copy).
            if (s.state == .err) if (s.err_text) |text| if (text.len > 0)
                self.setNotice("{s}", .{text});
        },
        .question_request => |qr| {
            // Backgrounded sessions need no stash: focusing one replays
            // its pending line and this handler runs again.
            const view = self.liveView(qr.sid) orelse return;
            var q = session_view.PendingQuestion{};
            q.id_len = @min(qr.question_id.len, q.id_buf.len);
            @memcpy(q.id_buf[0..q.id_len], qr.question_id[0..q.id_len]);
            q.question_len = @min(qr.question.len, q.question_buf.len);
            @memcpy(q.question_buf[0..q.question_len], qr.question[0..q.question_len]);
            q.options_count = @min(qr.options.len, q.options_buf.len);
            for (qr.options[0..q.options_count], 0..) |option, i| {
                q.option_lens[i] = @min(option.len, q.options_buf[i].len);
                @memcpy(q.options_buf[i][0..q.option_lens[i]], option[0..q.option_lens[i]]);
            }
            view.question = q;
            view.pending = null;
            if (!self.terminal_focused)
                self.queueTerminalNotification(qr.sid, "Question waiting");
            self.refresh_requested = true;
        },
        .approval_request => |ar| {
            var p = session_view.PendingApproval{};
            p.id_len = @min(ar.approval_id.len, p.id_buf.len);
            @memcpy(p.id_buf[0..p.id_len], ar.approval_id[0..p.id_len]);
            p.tool_len = @min(ar.tool.len, p.tool_buf.len);
            @memcpy(p.tool_buf[0..p.tool_len], ar.tool[0..p.tool_len]);
            const cwd = if (self.liveView(ar.sid)) |view| view.cwd.items else if (self.sessionSummary(ar.sid)) |s| s.cwd else "";
            p.setPreview(arena_state.allocator(), ar.args_json, cwd);
            if (self.liveView(ar.sid)) |view| {
                view.pending = p;
                if (!self.terminal_focused)
                    self.queueTerminalNotification(ar.sid, "Approval needed");
            } else {
                self.background_approvals.put(self.gpa, ar.sid, p) catch {};
                // The one out-of-band signal: you are looking elsewhere
                // and a session needs a human. Everything else stays quiet.
                if (self.bell_enabled) self.bell_pending = true;
                self.queueTerminalNotification(ar.sid, "Approval needed");
            }
        },
        .session_autocompact_result => |result| {
            if (result.sid != self.view.sid) return;
            var tokens_buf: [24]u8 = undefined;
            const tokens = config.formatTokenCount(&tokens_buf, result.tokens) catch return;
            const source: []const u8 = if (result.uses_default) "default" else "this session";
            if (result.tokens == 0)
                self.setNotice("autocompact: off ({s}) — Claude Code compacts when its window is nearly full", .{source})
            else
                self.setNotice("autocompact: {s} tokens ({s}) — Claude Code compacts its context there, from its next turn", .{ tokens, source });
        },
        .session_runtime_result => |result| {
            if (result.sid != self.view.sid) return;
            var duration_buf: [32]u8 = undefined;
            const duration = config.formatDuration(&duration_buf, result.max_runtime_ms) catch return;
            self.setNotice("guest runtime: {s} ({s}) — measured from invocation start, excluding user waits", .{ duration, if (result.uses_default) @as([]const u8, "default") else "session override" });
        },
        .project_permissions_result => |result| {
            if (result.sid != self.view.sid) return;
            const roots = std.mem.join(self.gpa, ", ", result.write_roots) catch return;
            defer self.gpa.free(roots);
            self.setNotice("saved project write roots: {s} — next turn; full access remains separate", .{if (roots.len == 0) "none" else roots});
        },
        .session_created => |sc| self.handleSessionCreated(sc.sid, sc.request_id),
        .session_list_result => |sl| {
            self.catalog_ready = true;
            self.replaceSessionSummaries(sl.sessions);
        },
        .input_history_result => |history| {
            const view = if (history.sid == 0 or history.sid == self.view.sid) &self.view else self.saved_views.get(history.sid) orelse return;
            // The daemon sends newest-first. Push oldest-first so the
            // editor's recency ordering and duplicate collapse agree.
            var i = history.entries.len;
            while (i > 0) {
                i -= 1;
                if (history.entries[i].sid == view.sid) view.editor.pushHistory(history.entries[i].text);
            }
            if (history.sid != 0) view.prompt_history_loaded = true;
            if (view == &self.view and self.history_search.active) self.refreshHistorySearch(true);
        },
        .draft => |d| self.restoreDraft(d.sid, d.text),
        .queued => |q| self.applyQueued(q.sid, q.items),
        .voice_status_result => |status| self.applyRemoteVoiceStatus(status),
        .voice_setup_progress => |p| self.remoteVoiceProgress(p.done, p.total),
        .voice_setup_result => |r| self.remoteVoiceSetupDone(r.ok, r.msg),
        .voice_transcript => |t| self.remoteVoiceTranscript(t.request_id, t.text, t.err),
        .search_result => |result| self.replaceSearchHits(result),
        .meditation_status => |status| {
            self.meditating = status.running;
            if (status.updated) self.setNotice("Meditation updated /profile · /profile undo", .{});
            if (status.failed) self.setNotice("Meditation paused · see /profile", .{});
            self.syncAnimationTicker();
            self.refresh_requested = true;
        },
        .driver_profile_result => |report| {
            if (report.sid != self.view.sid) return;
            self.view.profile_ticket = report.ticket;
            self.pushBlock(.system_note, report.text, "profile", .ok);
        },
        .diagnostics_result => |report| {
            if (self.liveView(report.sid) == null) return;
            const rendered = tui.formatDiagnostics(self.gpa, report) catch {
                self.setNotice("could not render diagnostics", .{});
                return;
            };
            defer self.gpa.free(rendered);
            self.pushBlock(.system_note, rendered, "diagnostics", .ok);
        },
        .otel_status_result => |status| {
            self.conn.otel_enabled = status.enabled;
            self.conn.otel_content = status.content;
            self.refresh_requested = true;
            self.setNotice(
                "OTLP {s}{s}",
                .{
                    if (status.enabled) @as([]const u8, "enabled") else "disabled",
                    if (status.content) @as([]const u8, " · content capture ON") else "",
                },
            );
        },
        // Daemon messages already trigger a draw. Catalog and branch replies
        // change ordinary cells and must not force a full terminal repaint.
        .session_skills => |result| {
            const view = self.liveView(result.sid) orelse self.saved_views.get(result.sid) orelse return;
            view.replaceSkills(self.gpa, result.cwd, result.skills) catch return;
            if (result.sid == self.view.sid) self.command_selection = 0;
        },
        .session_cwd_completions => |result| {
            if (result.request_id != self.cwd_completion_request or result.sid != self.view.sid or
                !std.mem.eql(u8, result.cwd, self.view.cwd.items) or
                self.cwd_completion_key != self.cwdMenuKey() or
                !std.mem.eql(u8, result.typed, commands.cwdArgument(&self.view.editor) orelse return)) return;
            if (self.cwd_completion_arena) |*arena| arena.deinit();
            self.cwd_completion_arena = .init(self.gpa);
            self.cwd_completion_matches = &.{};
            const owned = proto.decode(proto.DaemonMsg, self.cwd_completion_arena.?.allocator(), line) catch return;
            self.cwd_completion_matches = owned.session_cwd_completions.matches;
            self.cwd_completion_ready = true;
            const waiting_key = self.cwd_completion_waiting_key;
            self.cwd_completion_waiting_key = null;
            if (waiting_key) |key| handleKey(self, key) catch {};
        },
        .session_git_status => |result| {
            if (result.sid != self.view.sid or !std.mem.eql(u8, result.cwd, self.view.cwd.items)) return;
            self.git_next_poll_ms = nowWallMs(self.io) + 5_000;
            self.git_label.clearRetainingCapacity();
            if (result.branch.len > 0) {
                self.git_label.appendSlice(self.gpa, result.branch) catch {};
                if (show_git_divergence) {
                    if (result.counts) |counts| self.git_label.print(self.gpa, " ↑{d} ↓{d}", .{ counts.ahead, counts.behind }) catch {};
                }
            }
        },
        .session_recap => |result| {
            const view = self.liveView(result.sid) orelse self.saved_views.get(result.sid) orelse return;
            if (view.state == .running or view.state == .awaiting_approval) return;
            if (view.recap.accept(view.last_seq, result.seq, result.retry, nowWallMs(self.io)))
                view.appendRecap(self.gpa, result.seq, result.text, result.generated) catch {};
        },
        .session_upsert => |su| self.upsertSessionSummary(su.session),
        .session_remove => |sr| {
            self.replaceCatalogGuestActivity(sr.sid, &.{}) catch {};
            self.removeSessionSummary(sr.sid);
        },
        .interrupt_result => |result| {
            if (self.liveView(result.sid) == null) return;
            if (!result.active) {
                self.setNotice("nothing to interrupt", .{});
            } else if (result.already_requested) {
                var since_buf: [layout_mod.duration_buf_len]u8 = undefined;
                self.setNotice("still cancelling · {s} · {s}", .{
                    @tagName(result.phase),
                    layout_mod.formatSeconds(&since_buf, result.pending_ms / 1000),
                });
            } else {
                var phase_buf: [layout_mod.duration_buf_len]u8 = undefined;
                self.setNotice("cancelling · {s} for {s}", .{
                    @tagName(result.phase),
                    layout_mod.formatSeconds(&phase_buf, result.phase_ms / 1000),
                });
            }
        },
        .blob_result => |blob| self.blobArrived(blob.hash, blob.bytes),
        .model_list_result => |ml| {
            self.model_rows = null;
            const track_picker = self.picker != null and self.picker_kind.usesCatalog();
            var picker_arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer picker_arena_state.deinit();
            const picker_arena = picker_arena_state.allocator();
            var highlighted: ?[]const u8 = null;
            if (track_picker) {
                const idx = self.picker.?;
                if (self.pickerItems(picker_arena)) |items| {
                    if (idx < items.len) highlighted = picker_arena.dupe(u8, items[idx]) catch null;
                } else |_| {}
                if (self.picker_kind == .effort and idx == 0 and self.picker_filter.items.len == 0 and self.catalog.items.len == 0)
                    highlighted = self.view.effort.name();
                // Follow the saved selection until the user moves or filters.
                if (self.picker_kind == .meditation_model and self.picker_filter.items.len == 0 and ml.meditation_model.len > 0 and
                    ((idx == 0 and self.meditation_model.items.len == 0) or std.mem.eql(u8, highlighted orelse "", self.meditation_model.items)))
                    highlighted = ml.meditation_model;
            }
            self.meditation_model.clearRetainingCapacity();
            self.meditation_model.appendSlice(self.gpa, ml.meditation_model) catch {};
            for (self.catalog.items) |old| self.gpa.free(old);
            self.catalog.clearRetainingCapacity();
            for (self.catalog_pricing.items) |old| self.gpa.free(old.model);
            self.catalog_pricing.clearRetainingCapacity();
            self.replaceEfforts(ml.efforts) catch self.setNotice("could not load effort levels", .{});
            for (ml.models) |m| {
                const copy = self.gpa.dupe(u8, m) catch continue;
                self.catalog.append(self.gpa, copy) catch self.gpa.free(copy);
            }
            for (ml.pricing) |pricing| {
                const model = self.gpa.dupe(u8, pricing.model) catch continue;
                self.catalog_pricing.append(self.gpa, .{
                    .model = model,
                    .input_per_million = validCatalogRate(pricing.input_per_million),
                    .output_per_million = validCatalogRate(pricing.output_per_million),
                    .tiered = pricing.tiered,
                }) catch self.gpa.free(model);
            }

            if (track_picker) {
                if (self.pickerItems(picker_arena)) |items| {
                    if (items.len == 0) {
                        self.picker = 0;
                    } else if (highlighted) |wanted| {
                        var matched: ?usize = null;
                        for (items, 0..) |item, i| {
                            if (std.mem.eql(u8, item, wanted)) {
                                matched = i;
                                break;
                            }
                        }
                        self.picker = matched orelse @min(self.picker.?, items.len - 1);
                    } else {
                        self.picker = @min(self.picker.?, items.len - 1);
                    }
                } else |_| {}
            }
            self.catalog_loading = false;
            self.finishEffortRequest();
            self.syncAnimationTicker();
        },
        .setup_status_result => |status| self.applySetupStatus(status),
        .setup_result => |result| self.applySetupResult(result),
        .plugin_result => |result| {
            self.pushBlock(.system_note, result.message, "plugins", if (result.ok) .ok else .err);
            self.setNotice("{s}", .{if (result.ok) "plugin command completed" else "plugin command failed — see transcript"});
        },
        .mcp_list_result => |result| self.showMcpStatus(result.servers),
        .mcp_token_created => |created| self.showMcpTokenCreated(created),
        .mcp_token_list_result => |result| self.showMcpTokens(result.tokens),
        .mcp_note => |note| {
            self.pushBlock(.system_note, note.message, "mcp", if (note.ok) .ok else .err);
            self.setNotice("{s}", .{if (!note.ok) "MCP login failed — see transcript" else if (note.done) "MCP · see transcript" else "MCP · waiting for sign-in"});
        },
        .ui_config_result => |result| {
            self.show_tab_bar = result.tab_bar;
            self.bell_enabled = result.bell;
            self.setStreamPacing(result.stream_pacing);
            self.brief_replies = result.brief_replies;
            self.screensaver_timeout_ms = result.screensaver_after_ms;
            self.screensaver_kind = effects.Kind.parse(result.screensaver_effect) orelse .matrix;
            self.refresh_requested = true;
            var duration_buf: [32]u8 = undefined;
            self.setNotice("saved · tabbar {s} · bell {s} · pacing {s} · brief {s} · screensaver {s} {s}", .{
                onOff(result.tab_bar),
                onOff(result.bell),
                onOff(result.stream_pacing),
                onOff(result.brief_replies),
                config.formatDuration(&duration_buf, result.screensaver_after_ms) catch "invalid",
                self.screensaver_kind.name(),
            });
        },
        .council_list_result => |result| self.applyCouncils(result.councils),
        .plan_clear_result => |result| {
            const view = self.liveView(result.sid) orelse return;
            if (result.cleared) {
                deinitPlan(self.gpa, &view.plan);
                view.layout_epoch +%= 1;
                self.setNotice("execution plan cleared", .{});
            } else {
                self.setNotice("no unfinished execution plan", .{});
            }
        },
        .session_meta => |m| {
            const view = self.liveView(m.sid) orelse return;
            view.tokens_in = m.tokens_in;
            view.tokens_out = m.tokens_out;
            // The daemon's figures are authoritative; a zero limit (a
            // guest that has not reported its window) clears the gauge.
            view.context_used = m.context_used;
            view.context_limit = m.context_limit;
        },
        .err => |e| {
            if (shell_tab.failed(self, e.request_id, e.code, e.msg)) return;
            if (e.request_id != 0 and e.request_id == self.unqueue_pending.request_id) {
                self.unqueue_pending = .{};
                self.setNotice("{s}", .{e.msg});
                return;
            }
            // A missing blob answers the oldest request; an image just
            // stays a label.
            if (std.mem.eql(u8, e.code, "blob") and self.blob_requests.items.len > 0) {
                if (self.blob_requests.orderedRemove(0)) |hash| {
                    self.images.fail(hash);
                    return;
                }
            }
            self.rejectInput(e.request_id);
            self.setup.status_pending = false;
            if (self.setup.apply_pending) {
                self.setup.apply_pending = false;
                self.beginSetup(self.setup.required);
            }
            if (self.awaiting_new_session and e.request_id != 0 and e.request_id == self.pending_new_session_request_id) {
                self.cancelPaneRequest();
                self.awaiting_new_session = false;
                self.reset_after_new_session = false;
                self.pending_new_session_request_id = 0;
                self.pending_new_cwd.clearRetainingCapacity();
            }
            if (self.view.history_loading and std.mem.eql(u8, e.code, "request_failed")) {
                self.clearHistoryBackfill();
                self.view.history_loading = false;
                self.view.history_before_seq = 0;
                self.view.history_after_seq = 0;
                self.view.history_tail_reload = false;
                self.view.history_catch_up = false;
                self.view.history_page_failed = false;
            }
            if (self.catalog_loading and std.mem.eql(u8, e.code, "catalog")) {
                self.catalog_loading = false;
                self.syncAnimationTicker();
            }
            self.setNotice("daemon error {s}: {s}", .{ e.code, e.msg });
        },
        .web_status_result => |status| {
            self.web_available = status.enabled;
            if (self.saved_web) {
                self.saved_web = false;
                self.web_view = status.enabled;
            }
            self.web_text.clearRetainingCapacity();
            tui.writeWebStatus(&self.web_text, self.gpa, status, render.nowWallMs(self.io)) catch {};
        },
        .ok => |ok| if (ok.request_id != 0 and ok.request_id == self.unqueue_pending.request_id)
            self.tookBackQueued()
        else
            self.acknowledgeInput(ok.request_id),
        else => {},
    }
}
