//! Client wire-protocol dispatch for marlind. Split out of daemon.zig into
//! domain handlers operating on `*daemon.Daemon`.

const std = @import("std");
const Io = std.Io;

const daemon_mod = @import("daemon.zig");
const Daemon = daemon_mod.Daemon;
const Client = daemon_mod.Client;
const Session = daemon_mod.Session;
const Event = daemon_mod.Event;
const PluginJob = daemon_mod.PluginJob;
const daemon_version = daemon_mod.daemon_version;
const max_replay_page_bytes = daemon_mod.max_replay_page_bytes;
const plan_accept_prompt = daemon_mod.plan_accept_prompt;
const attachmentErrorMessage = daemon_mod.attachmentErrorMessage;
const elapsedSince = daemon_mod.elapsedSince;
const freeMediaRefs = daemon_mod.freeMediaRefs;
const groupedTabOrder = daemon_mod.groupedTabOrder;
const nowMs = daemon_mod.nowMs;
const resolveSessionCwd = daemon_mod.resolveSessionCwd;
const taskTitle = daemon_mod.taskTitle;
const turnTitle = daemon_mod.turnTitle;

const block = @import("../core/block.zig");
const config = @import("../core/config.zig");
const credentials = @import("../core/credentials.zig");
const ids = @import("../core/ids.zig");
const proto = @import("../core/proto.zig");
const voice = @import("../core/voice.zig");
const approval = @import("approval.zig");
const context = @import("context.zig");
const extensions = @import("extensions.zig");
const git_status = @import("git_status.zig");
const handover = @import("handover.zig");
const mcp = @import("tools/mcp.zig");
const mcp_login = @import("mcp_login.zig");
const mcp_oauth = @import("tools/mcp_oauth.zig");
const mcp_tokens = @import("../mobile/mcp_tokens.zig");
const otel = @import("otel.zig");
const pairing = @import("../mobile/pairing.zig");
const webpush = @import("../mobile/webpush.zig");
const permissions = @import("permissions.zig");
const project_permissions = @import("project_permissions.zig");
const agy = @import("provider/agy.zig");
const claude_code = @import("provider/claude_code.zig");
const codex = @import("provider/codex.zig");
const muse = @import("provider/muse.zig");
const registry = @import("provider/registry.zig");
const sandbox = @import("sandbox.zig");
const shell_host = @import("shell_host.zig");
const shell_pty = @import("shell_pty.zig");
const voice_host = @import("voice_host.zig");

pub fn handle(self: *Daemon, client: *Client, msg: proto.ClientMsg) !void {
    if (!client.said_hello and msg != .hello) {
        self.sendTo(client, .{ .err = .{ .code = "no_hello", .msg = "hello required first" } });
        return;
    }
    if (msg != .hello) switch (client.role) {
        .unauthenticated => {
            self.sendTo(client, .{ .err = .{ .code = "unauthorized", .msg = "daemon authentication required" } });
            return;
        },
        .bridge => |bound_sid| {
            const allowed = switch (msg) {
                .cc_approval => |ca| ca.sid == bound_sid,
                .cc_question => |cq| cq.sid == bound_sid,
                .agent_tool => |at| at.sid == bound_sid and bound_sid != 0,
                else => false,
            };
            if (!allowed) {
                self.sendTo(client, .{ .err = .{ .code = "forbidden", .msg = "bridge client is restricted to its own session" } });
                return;
            }
        },
        .full => {},
    };
    // Mid-handover the successor owns the store: nothing here may change.
    if (self.outgoing) |out| if (out.frozen() and msg != .hello and msg != .handover_watch) {
        self.sendTo(client, .{ .err = .{ .code = "restarting", .msg = "Marlin is restarting; try again in a moment" } });
        return;
    };
    switch (msg) {
        .driver_profile => |req| try self.startProfile(client, req),
        .web_status, .web_pair, .mcp_token_create, .mcp_token_list, .mcp_token_revoke, .web_unpair, .web_control, .presence => try handleWebAndTokens(self, client, msg),
        .shell_open, .shell_attach, .shell_theme, .shell_detach, .shell_list, .shell_input, .shell_resize, .shell_ack, .shell_close => try handleShell(self, client, msg),
        .otel_configure, .otel_enable, .otel_status, .otel_content => try handleOtel(self, client, msg),
        .session_create, .session_list, .input_history, .search, .cost_report, .diagnostics, .session_complete_cwd, .session_git_status, .session_recap, .session_watch, .session_kill, .session_archive, .session_rename, .session_move, .session_group, .session_set_cwd, .session_set_model, .session_set_effort, .session_runtime, .session_autocompact, .session_set_plan_mode, .session_set_sandbox, .session_set_approvals, .project_permissions, .session_set_network_filtering, .blob_get, .session_draft => try handleSessionCatalogAndConfig(self, client, msg),
        .sub, .unsub => try handleSubscribe(self, client, msg),
        .unqueue, .input, .approve, .question_answer, .cc_question, .cc_approval, .session_compact, .plan_clear, .plan_accept, .agent_tool, .attention_watch => try handleInputAndApprovals(self, client, msg),
        .voice_status, .voice_set, .voice_setup, .voice_setup_cancel, .voice_transcribe => try handleVoice(self, client, msg),
        .model_list, .setup_status, .setup_apply => try handleSetupAndCatalog(self, client, msg),
        .mcp_list, .council_list, .council_set, .council_remove, .plugin, .mcp_restart, .mcp_login, .mcp_logout, .mcp_add, .mcp_remove, .mcp_reload, .ui_set_tab_bar, .ui_set_bell, .ui_set_stream_pacing, .ui_set_brief_replies, .ui_set_screensaver => try handleExtensionsAndUi(self, client, msg),
        .hello, .handover_watch, .handover_arrived, .session_pause, .session_resume, .interrupt, .gc, .shutdown, .reboot => try handleLifecycle(self, client, msg),
    }
}

fn handleWebAndTokens(self: *Daemon, client: *Client, msg: proto.ClientMsg) !void {
    switch (msg) {
        .web_status => try self.sendWebStatus(client),
        .web_pair => {
            const root = pairing.stateRoot(self.gpa, self.environ) catch {
                self.sendTo(client, .{ .err = .{ .code = "web", .msg = "pairing needs HOME or XDG_STATE_HOME on the daemon host" } });
                return;
            };
            defer self.gpa.free(root);
            _ = pairing.issue(self.gpa, self.io, root, nowMs(self.io)) catch |err| {
                std.log.warn("cannot issue a pairing code: {t}", .{err});
                self.sendTo(client, .{ .err = .{ .code = "web", .msg = "could not create a pairing code" } });
                return;
            };
            try self.sendWebStatus(client);
        },
        .mcp_token_create => |t| {
            const scopes = mcp_tokens.parseScopes(t.scopes) orelse {
                self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = "scopes are read, act, or read,act" } });
                return;
            };
            const root = mcp_tokens.stateRoot(self.gpa, self.environ) catch {
                self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = "tokens need HOME or XDG_STATE_HOME on the daemon host" } });
                return;
            };
            defer self.gpa.free(root);
            const created = mcp_tokens.create(self.gpa, self.io, root, t.name, scopes, nowMs(self.io)) catch |err| {
                self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = switch (err) {
                    error.BadName => "token names are letters, digits, - _ and ., up to 64",
                    error.NameTaken => "a token already has that name; revoke it first",
                    error.TooManyTokens => "too many tokens; revoke one first",
                    else => "could not save the token",
                } } });
                return;
            };
            self.sendTo(client, .{ .mcp_token_created = .{ .id = created.id, .name = t.name, .scopes = mcp_tokens.scopesLabel(scopes), .token = &created.token } });
        },
        .mcp_token_list => try self.sendMcpTokens(client),
        .mcp_token_revoke => |t| {
            const root = mcp_tokens.stateRoot(self.gpa, self.environ) catch {
                self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = "tokens need HOME or XDG_STATE_HOME on the daemon host" } });
                return;
            };
            defer self.gpa.free(root);
            const revoked = mcp_tokens.revoke(self.gpa, self.io, root, t.which) catch {
                self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = "could not update the tokens" } });
                return;
            };
            if (!revoked) {
                self.sendTo(client, .{ .err = .{ .code = "mcp_token", .msg = "no token has that id or name" } });
                return;
            }
            // Requests re-check their token, but open listen streams
            // were admitted earlier: each re-checks on this event.
            self.forEachClient(self, struct {
                fn send(daemon: *Daemon, watcher: *Client) void {
                    if (watcher.watches_attention) daemon.sendTo(watcher, .{ .mcp_tokens_changed = .{} });
                }
            }.send);
            try self.sendMcpTokens(client);
        },
        .web_unpair => |u| {
            const root = pairing.stateRoot(self.gpa, self.environ) catch {
                self.sendTo(client, .{ .err = .{ .code = "web", .msg = "pairing needs HOME or XDG_STATE_HOME on the daemon host" } });
                return;
            };
            defer self.gpa.free(root);
            const revoked = pairing.revoke(self.gpa, self.io, root, u.id) catch |err| {
                std.log.warn("cannot revoke device {d}: {t}", .{ u.id, err });
                self.sendTo(client, .{ .err = .{ .code = "web", .msg = "could not update the paired devices" } });
                return;
            };
            if (!revoked) {
                self.sendTo(client, .{ .err = .{ .code = "web", .msg = "no paired device with that number" } });
                return;
            }
            if (webpush.stateRoot(self.gpa, self.environ)) |push_root| {
                defer self.gpa.free(push_root);
                _ = webpush.revokeDeviceSubscriptions(self.gpa, self.io, push_root, u.id) catch {};
            } else |_| {}
            // Requests re-check the cookie, but open event streams were
            // admitted earlier: each re-checks its device on this event.
            self.forEachClient(self, struct {
                fn send(daemon: *Daemon, watcher: *Client) void {
                    if (watcher.said_hello and watcher.watches_sessions) daemon.sendTo(watcher, .{ .web_devices_changed = .{} });
                }
            }.send);
            try self.sendWebStatus(client);
        },
        .web_control => |wc| {
            // The client has already persisted [web] enabled; this applies
            // it to the running daemon without a restart.
            self.cfg.web_enabled = wc.enabled;
            self.syncAdvertisedWeb();
            const service = self.web_service orelse {
                self.sendTo(client, .{ .err = .{ .code = "web", .msg = "companion unavailable in this daemon" } });
                return;
            };
            if (wc.enabled) {
                service.start() catch |err| {
                    std.log.warn("cannot start companion: {t}", .{err});
                    self.sendTo(client, .{ .err = .{ .code = "web", .msg = "could not start the web companion" } });
                    return;
                };
            } else {
                service.stop();
            }
            self.sendTo(client, .{ .ok = .{} });
        },
        .presence => |p| {
            const accepted = self.presence.update(
                self.io,
                if (p.kind == .terminal) .terminal else .phone,
                if (p.kind == .terminal) client.id else p.page_id,
                p.sid,
                p.active,
                nowMs(self.io),
            );
            if (accepted) self.sendTo(client, .{ .ok = .{} }) else self.sendTo(client, .{ .err = .{ .code = "presence", .msg = "invalid or full presence lease table" } });
        },
        else => unreachable,
    }
}

fn handleShell(self: *Daemon, client: *Client, msg: proto.ClientMsg) !void {
    switch (msg) {
        .shell_open => |so| {
            const geometry: shell_host.Geometry = .{
                .cols = so.cols,
                .rows = so.rows,
                .cell_width = so.cell_width,
                .cell_height = so.cell_height,
            };
            if (client.standalone_shells) {
                if (so.sid != 0 or so.cwd == null or !std.fs.path.isAbsolute(so.cwd.?)) {
                    self.sendTo(client, .{ .err = .{ .code = "bad_shell", .msg = "a local shell needs a local directory", .request_id = so.request_id } });
                    return;
                }
                try self.startShell(client, so.request_id, 0, so.cwd.?, geometry, so.command, false, so.theme, so.capture);
                return;
            }
            if (so.command != null and self.sessionShell(so.sid) != null) {
                self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "the session already has a shell", .request_id = so.request_id } });
                return;
            }
            try self.openShell(client, so.request_id, so.sid, geometry, so.command, so.follow_size, so.capture);
            if (so.theme) |theme| if (self.sessionShell(so.sid)) |host| host.setTheme(theme);
        },
        .shell_attach => |sa| {
            const host = self.shells.get(sa.shell_id) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_shell", .msg = "that shell has exited", .request_id = sa.request_id } });
                return;
            };
            if ((host.sid == 0) != client.standalone_shells) {
                self.sendTo(client, .{ .err = .{ .code = "no_shell", .msg = "no such shell", .request_id = sa.request_id } });
                return;
            }
            if (sa.theme) |theme| host.setTheme(theme);
            try self.attachShell(client, host, sa.request_id, .{
                .cols = sa.cols,
                .rows = sa.rows,
                .cell_width = sa.cell_width,
                .cell_height = sa.cell_height,
            }, sa.follow_size);
        },
        .shell_theme => |st| if (self.viewedShell(client, st.shell_id)) |host| host.setTheme(st.theme),
        .shell_detach => |sd| if (self.shells.get(sd.shell_id)) |host| {
            host.detach(client.id);
            self.broadcastShellList();
        },
        .shell_list => |list| {
            client.standalone_shells = list.standalone;
            client.watches_shells = true;
            self.sendShellList(client);
        },
        .shell_input => |si| if (self.viewedShell(client, si.shell_id)) |host| {
            // Whoever types sets the size (tmux's `window-size latest`).
            if (host.viewer(client.id).?.geometry) |g| self.resizeShell(host, g);
            const decoder = std.base64.standard.Decoder;
            const len = decoder.calcSizeForSlice(si.data_base64) catch return;
            const bytes = try self.gpa.alloc(u8, len);
            defer self.gpa.free(bytes);
            decoder.decode(bytes, si.data_base64) catch return;
            host.write(bytes) catch {};
        },
        .shell_resize => |sr| if (self.viewedShell(client, sr.shell_id)) |host| {
            const g: shell_host.Geometry = .{ .cols = sr.cols, .rows = sr.rows, .cell_width = sr.cell_width, .cell_height = sr.cell_height };
            host.viewer(client.id).?.geometry = g;
            self.resizeShell(host, g);
        },
        .shell_ack => |sa| if (self.viewedShell(client, sa.shell_id)) |host| {
            const viewer = host.viewer(client.id).?;
            viewer.unacked -|= @intCast(@min(sa.bytes, std.math.maxInt(usize)));
            if (viewer.stale and viewer.unacked == 0) {
                viewer.stale = false;
                try self.sendShellSnapshot(client, host);
            }
        },
        .shell_close => |sc| if (self.viewedShell(client, sc.shell_id)) |host| self.closeShell(host),
        else => unreachable,
    }
}

fn handleOtel(self: *Daemon, client: *Client, msg: proto.ClientMsg) !void {
    switch (msg) {
        .otel_configure => |request| {
            defer if (request.headers.len > 0) @memset(@constCast(request.headers), 0);
            if (request.endpoint.len > 8192 or request.traces_endpoint.len > 8192 or request.headers.len > 64 * 1024) {
                self.sendTo(client, .{ .err = .{
                    .code = "otel_config",
                    .msg = "OTLP endpoint or headers exceed the configuration limit",
                } });
                return;
            }
            const turning_off = request.endpoint.len == 0 and
                request.traces_endpoint.len == 0 and request.headers.len == 0;
            if (turning_off) {
                // /otel off is a durable PAUSE: the exporter stops and
                // OTEL_SDK_DISABLED=true is persisted, but the saved
                // endpoint and token stay for /otel on to resume from.
                const previous = self.otel_exporter;
                self.otel_exporter = null;
                if (previous) |exporter| exporter.deinit();
                self.persistCredential("OTEL_SDK_DISABLED", "true");
                self.sendOtelStatus(client);
                return;
            }
            const capture_content = if (self.otel_exporter) |exporter| exporter.capturesContent() else false;
            const replacement = otel.Exporter.startConfigured(
                self.gpa,
                self.io,
                &self.store,
                self.environ,
                .{
                    .endpoint = request.endpoint,
                    .traces_endpoint = request.traces_endpoint,
                    .headers = request.headers,
                    .capture_content = capture_content,
                },
            ) catch |err| {
                std.log.warn("OTLP live configuration rejected: {t}", .{err});
                self.sendTo(client, .{ .err = .{
                    .code = "otel_config",
                    .msg = "invalid OTLP endpoint or headers; existing exporter was left unchanged",
                } });
                return;
            };
            const previous = self.otel_exporter;
            self.otel_exporter = null;
            if (previous) |exporter| exporter.deinit();
            self.otel_exporter = replacement;
            if (replacement) |exporter| exporter.activate();
            // Durable through restarts: the same env keys startup reads
            // go to the 0600 credentials file (the headers are a bearer
            // token; the rest keep them company), and any lingering
            // pause is lifted.
            self.saveOtelConfig(request.endpoint, request.traces_endpoint, request.headers);
            self.persistCredential("OTEL_EXPORTER_OTLP_ENDPOINT", request.endpoint);
            self.persistCredential("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", request.traces_endpoint);
            self.persistCredential("OTEL_EXPORTER_OTLP_HEADERS", request.headers);
            self.persistCredential("OTEL_SDK_DISABLED", "");
            self.sendOtelStatus(client);
        },
        .otel_enable => {
            if (self.otel_exporter != null) {
                self.persistCredential("OTEL_SDK_DISABLED", "");
                self.sendOtelStatus(client);
                return;
            }
            const saved = self.otel_saved;
            if (saved.endpoint.len == 0 and saved.traces_endpoint.len == 0) {
                self.sendTo(client, .{ .err = .{
                    .code = "otel_config",
                    .msg = "no saved OTLP endpoint — /otel set <endpoint> first",
                } });
                return;
            }
            const replacement = otel.Exporter.startConfigured(self.gpa, self.io, &self.store, self.environ, .{
                .endpoint = saved.endpoint,
                .traces_endpoint = saved.traces_endpoint,
                .headers = saved.headers,
                .capture_content = otel.contentCaptureRequested(
                    self.environ.get("OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT") orelse "",
                ),
            }) catch |err| {
                std.log.warn("OTLP resume rejected: {t}", .{err});
                self.sendTo(client, .{ .err = .{ .code = "otel_config", .msg = "saved OTLP configuration no longer works — /otel set again" } });
                return;
            };
            self.otel_exporter = replacement;
            if (replacement) |exporter| exporter.activate();
            self.persistCredential("OTEL_SDK_DISABLED", "");
            self.sendOtelStatus(client);
        },
        .otel_status => self.sendOtelStatus(client),
        .otel_content => |request| {
            const exporter = self.otel_exporter orelse {
                self.sendTo(client, .{ .err = .{
                    .code = "otel_config",
                    .msg = "content capture needs an active exporter — run /otel set first",
                } });
                return;
            };
            exporter.setCaptureContent(request.enabled);
            // Persisted like the endpoint: whoever owns the collector
            // decided; a restart should not silently flip it back.
            self.persistCredential(
                "OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT",
                if (request.enabled) "true" else "",
            );
            self.sendOtelStatus(client);
        },
        else => unreachable,
    }
}

fn handleSessionCatalogAndConfig(self: *Daemon, client: *Client, msg: proto.ClientMsg) !void {
    switch (msg) {
        .session_create => |sc| {
            const sid = ids.next(self.io);
            const session = try self.gpa.create(Session);
            errdefer self.gpa.destroy(session);
            const model = try self.gpa.dupe(u8, sc.model);
            errdefer self.gpa.free(model);
            var shell_dir_buf: [shell_pty.max_path]u8 = undefined;
            const requested_cwd = self.shellDir(sc.cwd_from_sid, &shell_dir_buf) orelse sc.cwd;
            const cwd = try self.gpa.dupe(u8, requested_cwd);
            errdefer self.gpa.free(cwd);
            session.* = .{
                .id = sid,
                .model = model,
                .effort = sc.effort,
                .cwd = cwd,
                .approval_mode = approval.Mode.parse(sc.approvals),
                .sandbox_enabled = self.cfg.permissions_enabled,
                .network_filtering_enabled = self.network.isActive(),
            };
            session.approval_mode_live.store(@backingInt(session.approval_mode), .release);
            // Reserve every fallible in-memory resource before committing
            // the durable row. After createSession succeeds, publishing to
            // the map cannot fail and no ghost session can be left behind.
            try self.sessions.ensureUnusedCapacity(self.gpa, 1);
            try self.store.createSessionWithApprovals(sid, nowMs(self.io), requested_cwd, sc.model, sc.effort, session.approval_mode);
            self.sessions.putAssumeCapacityNoClobber(sid, session);
            self.sendTo(client, .{ .session_created = .{ .sid = sid, .request_id = sc.request_id } });
            self.broadcastSessionUpsert(sid);
        },
        .session_list => |sl| {
            if (sl.include_archived and sl.brief) return self.sendBriefSessions(client);
            if (sl.include_archived) if (sl.lookup) |query| return self.sendSessionLookup(client, query);
            try self.sendSessionList(client, sl.include_archived);
        },
        .input_history => |request| {
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const entries = if (request.sid != 0)
                try self.store.recentSessionInputs(arena_state.allocator(), request.sid, @min(request.limit, 200))
            else
                try self.store.recentInputs(arena_state.allocator(), 0, @min(request.limit, 1024));
            self.sendTo(client, .{ .input_history_result = .{ .entries = entries, .sid = request.sid } });
        },
        .search => |request| {
            if (request.query.len > 4096) {
                self.sendTo(client, .{ .err = .{ .code = "bad_search", .msg = "search query is too long" } });
                return;
            }
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const hits = try self.store.search(
                arena_state.allocator(),
                request.query,
                request.sid,
                @min(request.limit, 200),
            );
            self.sendTo(client, .{ .search_result = .{
                .request_id = request.request_id,
                .query = request.query,
                .sid = request.sid,
                .hits = hits,
            } });
        },
        .cost_report => |request| self.startCostReport(client, request.since_days),
        .diagnostics => |request| {
            _ = (try self.getOrLoadSession(request.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const report = try self.store.diagnostics(
                arena_state.allocator(),
                request.sid,
                request.turn_limit,
                nowMs(self.io),
                self.otel_exporter != null,
            );
            self.sendTo(client, .{ .diagnostics_result = report });
        },
        .session_complete_cwd => |request| {
            const session = (try self.getOrLoadSession(request.sid)) orelse return;
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const directories = try @import("../core/path_complete.zig").directories(a, self.io, session.cwd, self.environ.get("HOME"), request.typed);
            const matches = try a.alloc([]const u8, directories.len);
            for (directories, matches) |directory, *arg| arg.* = directory.arg;
            self.sendTo(client, .{ .session_cwd_completions = .{
                .sid = request.sid,
                .cwd = session.cwd,
                .typed = request.typed,
                .request_id = request.request_id,
                .matches = matches,
            } });
        },
        .session_git_status => |request| try self.requestGitStatus(client, request.sid),
        .session_recap => |request| try self.requestRecap(client, request.sid, request.seq),
        .session_watch => |sw| {
            client.watches_sessions = true;
            client.watches_session_deltas = sw.incremental;
            client.watches_quota = sw.guest_quota;
            if (sw.guest_quota) {
                for (self.quotas.values) |entry| {
                    if (entry) |quota| self.sendTo(client, .{ .guest_quota = quota });
                }
            }
            try self.sendSessionList(client, false);
            self.sendPendingApprovals(client);
            var sessions = self.sessions.valueIterator();
            while (sessions.next()) |session| {
                session.*.guest_activity_mutex.lockUncancelable(self.io);
                if (session.*.guest_activity.len > 0) {
                    self.sendTo(client, .{ .guest_activity = .{
                        .sid = session.*.id,
                        .items = session.*.guest_activity,
                    } });
                }
                session.*.guest_activity_mutex.unlock(self.io);
            }
        },
        .session_kill => |sk| {
            // A shell session's shell ends with it (its transcript kept).
            if (self.sessionShell(sk.sid)) |host| self.closeShell(host);
            _ = self.cancelSessionTree(sk.sid);
            self.requestSessionTreeEviction(sk.sid);
            self.sendTo(client, .{ .ok = .{} });
        },
        .session_archive => |sa| {
            _ = (try self.getOrLoadSession(sa.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (sa.archived) if (self.sessionShell(sa.sid)) |host| self.closeShell(host);
            if (sa.archived and self.sessionTreeBusy(sa.sid)) {
                self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot archive a running session tree" } });
                return;
            }
            self.store.setSessionTreeArchived(sa.sid, if (sa.archived) nowMs(self.io) else null) catch {
                self.sendTo(client, .{ .err = .{ .code = "store", .msg = "could not update session archive state" } });
                return;
            };
            self.markLoadedSessionTreeArchived(sa.sid, sa.archived);
            if (sa.archived) self.requestSessionTreeEviction(sa.sid);
            self.sendTo(client, .{ .ok = .{} });
            self.broadcastSessionTree(sa.sid, sa.archived);
        },
        .session_rename => |sr| {
            const session = (try self.getOrLoadSession(sr.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (self.rejectArchivedSession(client, session)) return;
            // Same normalization as auto-generated task titles: first
            // line, trimmed, UTF-8-safe length cap. A title never affects
            // the running turn, so no busy check.
            const title = taskTitle(sr.title);
            if (title.len == 0) {
                self.sendTo(client, .{ .err = .{ .code = "bad_title", .msg = "title cannot be empty" } });
                return;
            }
            self.store.renameSession(sr.sid, title) catch {
                self.sendTo(client, .{ .err = .{ .code = "store", .msg = "could not update session title" } });
                return;
            };
            session.title_state = .user;
            self.sendTo(client, .{ .ok = .{} });
            self.broadcastSessionUpsert(sr.sid);
        },
        .session_move => |sm| {
            const order = self.store.moveRootTab(sm.sid, sm.before_sid) catch |err| {
                self.sendTo(client, if (err == error.NotFound)
                    .{ .err = .{ .code = "no_session", .msg = "only open root sessions have tabs" } }
                else
                    .{ .err = .{ .code = "store", .msg = "could not move tab" } });
                return;
            };
            defer self.gpa.free(order);
            self.sendTo(client, .{ .ok = .{} });
            self.broadcastTabOrder(order);
        },
        .session_group => {
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const tabs = self.store.listRootTabs() catch {
                self.sendTo(client, .{ .err = .{ .code = "store", .msg = "could not group tabs" } });
                return;
            };
            defer self.store.freeRootTabs(tabs);
            const sids = try arena.alloc(u64, tabs.len);
            const keys = try arena.alloc([]const u8, tabs.len);
            for (tabs, sids, keys) |tab, *id, *key| {
                id.* = tab.id;
                key.* = git_status.repositoryKey(arena, self.io, tab.cwd) orelse tab.cwd;
            }
            const order = try groupedTabOrder(arena, sids, keys);
            self.store.setRootTabOrder(order) catch {
                self.sendTo(client, .{ .err = .{ .code = "store", .msg = "could not group tabs" } });
                return;
            };
            self.sendTo(client, .{ .ok = .{} });
            self.broadcastTabOrder(order);
        },
        .session_set_cwd => |sc| {
            const session = (try self.getOrLoadSession(sc.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (self.rejectArchivedSession(client, session)) return;
            if (session.state == .running or session.state == .awaiting_approval) {
                self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot change working directory mid-turn" } });
                return;
            }
            const new_cwd = resolveSessionCwd(self.gpa, self.io, session.cwd, sc.cwd, self.environ.get("HOME")) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    self.sendTo(client, .{ .err = .{ .code = "bad_cwd", .msg = "working directory must be an existing directory" } });
                    return;
                },
            };
            const changed = !std.mem.eql(u8, session.cwd, new_cwd);
            const cwd_note = if (changed)
                try std.fmt.allocPrint(self.gpa, "{s}{s} → {s}", .{ block.cwd_switch_prefix, session.cwd, new_cwd })
            else
                null;
            defer if (cwd_note) |note| self.gpa.free(note);
            self.store.setSessionCwd(sc.sid, new_cwd) catch {
                self.gpa.free(new_cwd);
                self.sendTo(client, .{ .err = .{ .code = "store", .msg = "could not update working directory" } });
                return;
            };
            self.gpa.free(session.cwd);
            session.cwd = new_cwd;
            if (cwd_note) |note| self.appendSessionNote(sc.sid, note);
            self.sendTo(client, .{ .ok = .{} });
            self.broadcastSessionUpsert(sc.sid);
            self.publishSkillCatalog(sc.sid, null);
        },
        .session_set_model => |sm| {
            const session = (try self.getOrLoadSession(sm.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (self.rejectArchivedSession(client, session)) return;
            if (session.state == .running or session.state == .awaiting_approval) {
                self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot switch model mid-turn" } });
                return;
            }
            const current_guest = proto.guestBackend(session.model);
            const requested_guest = proto.guestBackend(sm.model);
            const needs_handover = if (requested_guest != null and
                (current_guest == null or current_guest.? != requested_guest.?))
                try self.sessionNeedsHandover(sm.sid)
            else
                false;
            if (needs_handover and current_guest != null and requested_guest != null and current_guest.? != requested_guest.?) {
                // Guest → guest: a native model authors the handover
                // briefing from the durable transcript, then turn_done
                // applies the new guest — the native → guest path, with
                // the author put in place first. The old guest's own
                // context never carries over (it can't); the briefing is
                // what does.
                const author = self.handoverAuthorModel() orelse {
                    self.sendTo(client, .{ .err = .{
                        .code = "guest_switch",
                        .msg = "no native model is configured to write the handover between guest agents; set [model] default to a native model",
                    } });
                    return;
                };
                const author_model = try self.gpa.dupe(u8, author);
                errdefer self.gpa.free(author_model);
                try self.store.setSessionModel(sm.sid, author);
                self.gpa.free(session.model);
                session.model = author_model;
            }
            const new_model = try self.gpa.dupe(u8, sm.model);
            errdefer self.gpa.free(new_model);
            if (needs_handover and !proto.isGuestModel(session.model) and proto.isGuestModel(sm.model)) {
                // Keep the native model on the session until the handover
                // turn finishes; the dispatcher applies pending_guest_model
                // on turn_done. The native model writes a visible briefing.
                if (session.pending_guest_model) |old| self.gpa.free(old);
                session.pending_guest_model = new_model;
                self.startHandover(session, sm.model) catch |err| {
                    session.pending_guest_model = null;
                    self.gpa.free(new_model);
                    if (err == error.SessionBusy) {
                        self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot switch model mid-turn" } });
                        return;
                    }
                    self.sendTo(client, .{ .err = .{ .code = "internal", .msg = "could not start handover" } });
                    return;
                };
                self.sendTo(client, .{ .ok = .{} });
                return;
            }
            // A durable scrollback note before the swap: it survives
            // replay, shows on every client, and tells the next model what
            // changed under it. Guest handovers write their own briefing;
            // this is the ordinary same-lane switch.
            if (!std.mem.eql(u8, session.model, sm.model)) {
                var note_buf: [256]u8 = undefined;
                const note = std.fmt.bufPrint(&note_buf, "≡ model switched: {s} → {s}", .{
                    Daemon.modelDisplayName(session.model),
                    Daemon.modelDisplayName(sm.model),
                }) catch "≡ model switched";
                self.appendSessionNote(sm.sid, note);
            }
            try self.store.setSessionModel(sm.sid, sm.model);
            self.gpa.free(session.model);
            session.model = new_model;
            session.usage_credits.store(false, .release);
            session.forgetContext();
            self.store.setSessionContext(sm.sid, session.storedContext()) catch {};
            self.sendTo(client, .{ .ok = .{} });
            self.broadcastSessionUpsert(sm.sid);
        },
        .session_set_effort => |se| {
            const session = (try self.getOrLoadSession(se.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (self.rejectArchivedSession(client, session)) return;
            if (session.state == .running or session.state == .awaiting_approval) {
                self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot switch effort mid-turn" } });
                return;
            }
            try self.store.setSessionEffort(se.sid, se.effort);
            session.effort = se.effort;
            self.sendTo(client, .{ .ok = .{} });
            self.broadcastSessionUpsert(se.sid);
        },
        .session_runtime => |request| {
            const session = (try self.getOrLoadSession(request.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (request.value) |value| {
                if (self.rejectArchivedSession(client, session)) return;
                const runtime: ?u64 = if (std.mem.eql(u8, value, "default")) null else config.parseDurationMs(value) catch {
                    self.sendTo(client, .{ .err = .{ .code = "runtime", .msg = "usage: /runtime [12h|off|default] (durations use s, m, or h)" } });
                    return;
                };
                try self.store.setSessionGuestRuntime(request.sid, runtime);
                session.guest_max_runtime_live.store(runtime orelse std.math.maxInt(u64), .release);
            }
            const value = session.guest_max_runtime_live.load(.acquire);
            const uses_default = value == std.math.maxInt(u64);
            self.sendTo(client, .{ .session_runtime_result = .{
                .sid = request.sid,
                .max_runtime_ms = if (uses_default) self.cfg.guest_max_runtime_ms else value,
                .uses_default = uses_default,
            } });
        },
        .session_autocompact => |request| {
            const session = (try self.getOrLoadSession(request.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (request.value) |value| {
                if (self.rejectArchivedSession(client, session)) return;
                const tokens: ?u64 = if (std.mem.eql(u8, value, "default")) null else config.parseTokenCount(value) catch {
                    self.sendTo(client, .{ .err = .{ .code = "autocompact", .msg = "usage: /autocompact [300k|off|default] (at least 20k tokens)" } });
                    return;
                };
                try self.store.setSessionGuestAutocompact(request.sid, tokens);
                session.guest_autocompact_live.store(tokens orelse std.math.maxInt(u64), .release);
            }
            const value = session.guest_autocompact_live.load(.acquire);
            const uses_default = value == std.math.maxInt(u64);
            self.sendTo(client, .{ .session_autocompact_result = .{
                .sid = request.sid,
                .tokens = if (uses_default) self.cfg.guest_autocompact_tokens else value,
                .uses_default = uses_default,
            } });
        },
        .session_set_plan_mode => |sp| {
            const session = (try self.getOrLoadSession(sp.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (self.rejectArchivedSession(client, session)) return;
            if (session.state == .running or session.state == .awaiting_approval) {
                self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot change plan mode mid-turn" } });
                return;
            }
            try self.store.setSessionPlanMode(sp.sid, sp.enabled);
            session.plan_mode = sp.enabled;
            self.sendTo(client, .{ .ok = .{} });
            self.broadcastSessionUpsert(sp.sid);
        },
        .session_set_sandbox => |ss| {
            const session = (try self.getOrLoadSession(ss.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (self.rejectArchivedSession(client, session)) return;
            if (proto.isGuestModel(session.model)) {
                self.sendTo(client, .{ .err = .{
                    .code = "guest",
                    .msg = "sandbox is Marlin's kernel profile; guest agents use their own permissions",
                } });
                return;
            }
            if (session.state == .running or session.state == .awaiting_approval) {
                self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot toggle sandbox mid-turn" } });
                return;
            }
            if (ss.enabled and self.sandbox_backend == .unavailable) {
                self.sendTo(client, .{ .err = .{
                    .code = "sandbox_unavailable",
                    .msg = "platform sandbox not verified on this daemon; per-call approvals retained",
                } });
                return;
            }
            session.sandbox_enabled = ss.enabled;
            self.sendTo(client, .{ .ok = .{} });
            self.broadcastSessionUpsert(ss.sid);
        },
        .session_set_approvals => |sa| {
            const session = (try self.getOrLoadSession(sa.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            // Applies to the RUNNING turn too: the loop reads the live
            // mirror per call, and granting full access while a call is
            // parked on the gate resolves that prompt immediately —
            // /permissions full is most wanted exactly then.
            const mode = approval.Mode.parse(sa.approvals);
            try self.store.setSessionApprovals(sa.sid, mode, nowMs(self.io), session.pending_approval_line);
            session.approval_mode = mode;
            session.approval_mode_live.store(@backingInt(mode), .release);
            if (mode == .auto) {
                if (session.gate.isPending(self.io)) |pending| {
                    _ = session.gate.resolve(self.io, pending, .approved);
                }
            }
            self.sendTo(client, .{ .ok = .{} });
            self.broadcastSessionUpsert(sa.sid);
        },
        .project_permissions => |request| {
            const session = (try self.getOrLoadSession(request.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (session.kind != .root) {
                self.sendTo(client, .{ .err = .{ .code = "read_only", .msg = "project permissions belong to a root session" } });
                return;
            }
            var memory = std.heap.ArenaAllocator.init(self.gpa);
            defer memory.deinit();
            const arena = memory.allocator();
            const project = project_permissions.projectRoot(arena, self.io, session.cwd) catch {
                self.sendTo(client, .{ .err = .{ .code = "cwd_unavailable", .msg = "project directory unavailable" } });
                return;
            };
            const saved = if (request.action == .show)
                (project_permissions.read(arena, &self.store, project) catch {
                    self.sendTo(client, .{ .err = .{ .code = "permissions_invalid", .msg = "saved project permissions are invalid; clear them before retrying" } });
                    return;
                }) orelse project_permissions.Profile{}
            else if (request.action == .clear) blk: {
                try self.store.setProjectPermissions(project, null);
                break :blk project_permissions.Profile{};
            } else blk: {
                const protected = self.protected_roots orelse {
                    self.sendTo(client, .{ .err = .{ .code = "permissions_unavailable", .msg = "protected credential roots could not be resolved" } });
                    return;
                };
                const requested = if (std.mem.eql(u8, request.path, "~") or std.mem.startsWith(u8, request.path, "~/"))
                    try std.fmt.allocPrint(arena, "{s}{s}", .{ self.environ.get("HOME") orelse "", request.path[1..] })
                else
                    request.path;
                const action: project_permissions.Action = switch (request.action) {
                    .allow => .allow,
                    .revoke => .revoke,
                    .clear => .clear,
                    .show => unreachable,
                };
                break :blk project_permissions.update(arena, self.io, &self.store, session.cwd, action, requested, protected) catch |err| {
                    self.sendTo(client, .{ .err = .{ .code = "permission_path_refused", .msg = switch (err) {
                        error.ProtectedPath => "path includes protected credentials; grant a specific project or cache directory",
                        error.FileNotFound, error.NotDir => "grant an existing directory; create the intended location first",
                        error.ProjectPermissionPathChanged => "permission path changed while checking it; retry after inspecting the symlink",
                        else => "project permissions could not be saved; inspect or clear the existing grants",
                    } } });
                    return;
                };
            };
            self.sendTo(client, .{ .project_permissions_result = .{ .sid = request.sid, .project = project, .write_roots = saved.write_roots } });
        },
        .session_set_network_filtering => |sn| {
            const session = (try self.getOrLoadSession(sn.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (self.rejectArchivedSession(client, session)) return;
            if (proto.isGuestModel(session.model)) {
                self.sendTo(client, .{ .err = .{
                    .code = "guest",
                    .msg = "dnsblock is Marlin's; guest-agent network access is not filtered here",
                } });
                return;
            }
            if (session.state == .running or session.state == .awaiting_approval) {
                self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot toggle network filtering mid-turn" } });
                return;
            }
            if (sn.enabled and !self.network.isActive()) {
                self.sendTo(client, .{ .err = .{
                    .code = "network_filter_unavailable",
                    .msg = if (config.networkPolicyConfigured(self.cfg))
                        "network policy is configured but no blocking rules loaded; reboot after connectivity returns"
                    else
                        "no network blocklist or explicit deny rules configured; update config and reboot",
                } });
                return;
            }
            session.network_filtering_enabled = sn.enabled;
            self.sendTo(client, .{ .ok = .{} });
            self.broadcastSessionUpsert(sn.sid);
        },
        .blob_get => |bg| {
            const bytes = self.store.getBlob(bg.hash) catch |err| {
                self.sendTo(client, .{ .err = .{
                    .code = "blob",
                    .msg = if (err == error.NotFound) "full tool output expired or missing" else "could not read full tool output",
                } });
                return;
            };
            defer self.gpa.free(bytes);
            self.sendTo(client, .{ .blob_result = .{ .hash = bg.hash, .bytes = bytes } });
        },
        .session_draft => |d| self.store.setSessionDraft(d.sid, d.text) catch |err|
            std.log.warn("could not keep the draft of session {d}: {t}", .{ d.sid, err }),
        else => unreachable,
    }
}

fn handleSubscribe(self: *Daemon, client: *Client, msg: proto.ClientMsg) !void {
    switch (msg) {
        .sub => |s| {
            if (s.tail_limit > 0 and s.replay_limit > 0) {
                self.sendTo(client, .{ .err = .{
                    .code = "bad_replay",
                    .msg = "tail_limit and replay_limit are mutually exclusive",
                } });
                return;
            }
            if (s.around_seq > 0 and (s.tail_limit == 0 or s.before_seq > 0 or s.from_seq > 0)) {
                self.sendTo(client, .{ .err = .{
                    .code = "bad_replay",
                    .msg = "around_seq requires tail_limit and cannot be combined with replay bounds",
                } });
                return;
            }
            const bounded_forward = s.from_seq > 0 and s.replay_limit > 0;
            const centered = s.around_seq > 0;
            var caught_up = true;
            // Replay either a bounded newest/older window, a bounded
            // forward page, or the compatibility from_seq range.
            if (s.from_seq > 0 or s.tail_limit > 0) {
                var replay_arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer replay_arena_state.deinit();
                var replay: std.ArrayList(block.Block) = .empty;
                var send_start: usize = 0;
                var send_count: usize = 0;
                var page_has_older = false;
                var page_has_newer = false;
                if (s.tail_limit > 0) {
                    if (centered) {
                        const page_limit = @min(s.tail_limit, 512);
                        const older_limit = @max(@as(u32, 1), page_limit / 2);
                        page_has_older = try self.store.loadTailPageInto(
                            replay_arena_state.allocator(),
                            &replay,
                            s.sid,
                            s.around_seq +| 1,
                            older_limit,
                            max_replay_page_bytes / 2,
                        );
                        page_has_newer = try self.store.loadForwardPageInto(
                            replay_arena_state.allocator(),
                            &replay,
                            s.sid,
                            s.around_seq +| 1,
                            page_limit - older_limit,
                            max_replay_page_bytes / 2,
                        );
                    } else {
                        page_has_older = try self.store.loadTailPageInto(
                            replay_arena_state.allocator(),
                            &replay,
                            s.sid,
                            s.before_seq,
                            @min(s.tail_limit, 512),
                            max_replay_page_bytes,
                        );
                    }
                } else if (bounded_forward) {
                    const page_limit = @min(s.replay_limit, 512);
                    const has_more = try self.store.loadForwardPageInto(
                        replay_arena_state.allocator(),
                        &replay,
                        s.sid,
                        s.from_seq,
                        page_limit,
                        max_replay_page_bytes,
                    );
                    send_count = replay.items.len;
                    caught_up = !has_more;
                } else {
                    try self.store.loadBlocksInto(replay_arena_state.allocator(), &replay, s.sid, s.from_seq, 1_000_000);
                }
                if (centered) {
                    send_count = replay.items.len;
                    caught_up = !page_has_newer;
                } else if (s.tail_limit > 0) {
                    // Keep a newest suffix when the row window exceeds
                    // the byte budget; backwards pagination can fetch the
                    // omitted prefix later without losing the live edge.
                    var selected_bytes: usize = 0;
                    send_start = replay.items.len;
                    while (send_start > 0) {
                        const candidate = replay.items[send_start - 1];
                        const line = try proto.encode(self.gpa, proto.DaemonMsg{ .blk = .{ .sid = s.sid, .b = candidate } });
                        defer self.gpa.free(line);
                        if (send_count > 0 and line.len > max_replay_page_bytes -| selected_bytes) break;
                        selected_bytes +|= line.len;
                        send_start -= 1;
                        send_count += 1;
                    }
                } else if (bounded_forward) {
                    var selected_bytes: usize = 0;
                    var byte_count: usize = 0;
                    while (byte_count < send_count) : (byte_count += 1) {
                        const candidate = replay.items[byte_count];
                        const line = try proto.encode(self.gpa, proto.DaemonMsg{ .blk = .{ .sid = s.sid, .b = candidate } });
                        defer self.gpa.free(line);
                        if (byte_count > 0 and line.len > max_replay_page_bytes -| selected_bytes) {
                            send_count = byte_count;
                            caught_up = false;
                            break;
                        }
                        selected_bytes +|= line.len;
                    }
                } else {
                    // Compatibility clients have no paging marker, so
                    // truncating here would silently create a transcript
                    // gap. Current clients use bounded forward replay.
                    send_count = replay.items.len;
                }
                const sent = replay.items[send_start .. send_start + send_count];
                for (sent) |replayed| {
                    self.sendTo(client, .{ .blk = .{ .sid = s.sid, .b = replayed } });
                }
                if (s.tail_limit > 0 or s.replay_done or bounded_forward) {
                    const replay_has_newer = (bounded_forward and !caught_up) or (centered and page_has_newer);
                    const latest_plan = if (!replay_has_newer)
                        try self.store.loadLatestPlan(replay_arena_state.allocator(), s.sid)
                    else
                        null;
                    const state = if (self.sessions.get(s.sid)) |session| session.state else .idle;
                    const turn_prompt = if (s.tail_limit > 0 and s.before_seq == 0 and !replay_has_newer and
                        (state == .running or state == .awaiting_approval) and sent.len > 0 and
                        sent[0].seq > 1 and sent[0].turn_id == sent[sent.len - 1].turn_id and
                        (sent[0].body != .user_msg or sent[0].body.user_msg.synthetic))
                        try self.store.loadTurnPrompt(replay_arena_state.allocator(), s.sid, sent[0].turn_id)
                    else
                        null;
                    self.sendTo(client, .{ .replay_done = .{
                        .turn_prompt = turn_prompt,
                        .sid = s.sid,
                        .oldest_seq = if (send_count > 0) sent[0].seq else 0,
                        .newest_seq = if (send_count > 0) sent[send_count - 1].seq else 0,
                        .has_older = s.tail_limit > 0 and
                            (page_has_older or (send_count > 0 and sent[0].seq > 1)),
                        .has_newer = replay_has_newer,
                        .forward = bounded_forward,
                        .plan_items = if (latest_plan) |plan| plan.items else &.{},
                        .plan_pinned = if (latest_plan) |plan| plan.pinned else false,
                    } });
                }
            }
            if (s.prompt_history_limit > 0) {
                var history_arena = std.heap.ArenaAllocator.init(self.gpa);
                defer history_arena.deinit();
                const entries = try self.store.recentSessionInputs(history_arena.allocator(), s.sid, @min(s.prompt_history_limit, 200));
                var history_bytes: usize = 0;
                var history_count: usize = 0;
                for (entries) |entry| {
                    if (entry.text.len > 2 * 1024 * 1024 -| history_bytes) break;
                    history_bytes += entry.text.len;
                    history_count += 1;
                }
                self.sendTo(client, .{ .input_history_result = .{ .entries = entries[0..history_count], .sid = s.sid } });
            }
            if ((bounded_forward and !caught_up) or (centered and !caught_up)) {
                // Do not fan live blocks into a partially replayed client:
                // a later seq would advance its de-dup cursor past the
                // next durable page. The final page atomically transitions
                // to live because this dispatcher serializes both paths.
                for (client.subs.items, 0..) |sid, i| {
                    if (sid == s.sid) {
                        _ = client.subs.swapRemove(i);
                        break;
                    }
                }
                return;
            }
            const new_subscription = !client.subscribed(s.sid);
            const new_skill_catalog = s.skill_catalog and !client.skill_catalog;
            if (s.skill_catalog) client.skill_catalog = true;
            if (new_subscription) try client.subs.append(self.gpa, s.sid);
            if (client.skill_catalog and (new_subscription or new_skill_catalog)) self.publishSkillCatalog(s.sid, client);
            const session = try self.getOrLoadSession(s.sid);
            const state: proto.SessionState = if (session) |ses| blk: {
                // A subscriber returned: the release-when-unwatched
                // eviction reason is gone; do not tear this session down
                // at turn_done under a watching client. Kill/archive
                // eviction stays (those sessions are archived).
                if (!ses.archived) ses.evict_when_idle = false;
                if (ses.pending_approval_line) |line| self.sendLine(client, line);
                ses.guest_activity_mutex.lockUncancelable(self.io);
                if (ses.guest_activity.len > 0) self.sendTo(client, .{ .guest_activity = .{
                    .sid = s.sid,
                    .items = ses.guest_activity,
                } });
                ses.guest_activity_mutex.unlock(self.io);
                break :blk ses.state;
            } else .idle;
            // The gauge before status, as at turn end: a reattached
            // client otherwise shows nothing until the next turn ends.
            if (session != null) self.sendTo(client, self.sessionMeta(s.sid, 0, 0));
            const status_now = nowMs(self.io);
            self.sendTo(client, .{ .status = .{
                .sid = s.sid,
                .state = state,
                .pause = if (session) |ses| Daemon.sessionPauseState(ses) else .none,
                .phase = if (session) |ses| if (state == .running or state == .awaiting_approval)
                    @fromBackingInt(@intCast(ses.phase.load(.acquire)))
                else
                    null else null,
                .turn_ms = if (session) |ses| if (state == .running or state == .awaiting_approval)
                    elapsedSince(ses.turn_started_at_ms.load(.acquire), status_now)
                else
                    null else null,
                .phase_ms = if (session) |ses| if (state == .running or state == .awaiting_approval)
                    elapsedSince(ses.phase_started_at_ms.load(.acquire), status_now)
                else
                    null else null,
                .usage_credits = if (session) |ses| ses.usage_credits.load(.acquire) else false,
                .guest_pid = if (session) |ses| ses.guest_pid.load(.acquire) else 0,
            } });
            // Mid-stream: the text so far, whole, or the client would
            // start it at whatever chunk came next ("est" for "Test").
            if (session) |ses| if (state == .running or state == .awaiting_approval) {
                if (ses.live_reasoning.items.len > 0)
                    self.sendTo(client, .{ .reasoning_delta = .{ .sid = s.sid, .turn_id = 0, .text = ses.live_reasoning.items, .replace = true } });
                if (ses.live_text.items.len > 0)
                    self.sendTo(client, .{ .delta = .{ .sid = s.sid, .turn_id = 0, .text = ses.live_text.items, .replace = true } });
            };
            const draft = self.store.getSessionDraft(s.sid) catch "";
            defer if (draft.len > 0) self.gpa.free(draft);
            if (draft.len > 0) self.sendTo(client, .{ .draft = .{ .sid = s.sid, .text = draft } });
            if (session) |ses| if (self.queuedLine(ses, false)) |line| {
                defer self.gpa.free(line);
                self.sendLine(client, line);
            };
        },
        .unsub => |u| {
            for (client.subs.items, 0..) |sid, i| {
                if (sid == u.sid) {
                    _ = client.subs.swapRemove(i);
                    break;
                }
            }
            self.sendTo(client, .{ .ok = .{} });
            self.releaseSessionIfUnused(u.sid);
        },
        else => unreachable,
    }
}

fn handleInputAndApprovals(self: *Daemon, client: *Client, msg: proto.ClientMsg) !void {
    switch (msg) {
        .unqueue => |uq| {
            const session = (self.getOrLoadSession(uq.sid) catch null) orelse {
                self.sendInputError(client, uq.request_id, "no_session", "unknown session");
                return;
            };
            var taken: ?proto.QueuedInput = null;
            session.steer_mutex.lockUncancelable(self.io);
            for (session.steer_queue.items, 0..) |queued, i| if (queued.id == uq.id) {
                taken = session.steer_queue.orderedRemove(i);
                break;
            };
            const sent = for (session.steer_sent.items) |queued| {
                if (queued.id == uq.id) break true;
            } else false;
            const queue_empty = session.steer_queue.items.len == 0 and session.steer_sent.items.len == 0;
            session.steer_mutex.unlock(self.io);
            if (queue_empty) session.interrupt_then_continue = false;
            if (sent) {
                self.sendInputError(client, uq.request_id, "not_queued", "already sent: the agent reads it at its next step");
                return;
            }
            if (taken) |queued| queued.input.deinit(self.gpa);
            const removed = taken != null or (self.store.deletePausedInput(uq.sid, uq.id) catch false);
            if (!removed) {
                self.sendInputError(client, uq.request_id, "not_queued", "already sent");
                return;
            }
            self.sendTo(client, .{ .ok = .{ .request_id = uq.request_id } });
            self.publishQueue(session);
        },
        .input => |inp| {
            const session = (self.getOrLoadSession(inp.sid) catch {
                self.sendInputError(client, inp.request_id, "store", "could not load session");
                return;
            }) orelse {
                self.sendInputError(client, inp.request_id, "no_session", "unknown session");
                return;
            };
            if (session.pause_requested.load(.acquire) or self.pending_reboot != null) {
                self.sendInputError(client, inp.request_id, "paused", "session is pausing or paused; use /resume before sending input");
                return;
            }
            if (self.sessionShell(inp.sid) != null) {
                self.sendInputError(client, inp.request_id, "shell", "this session is a shell; exit it (Ctrl+D) to talk to the agent");
                return;
            }
            if (session.archived) {
                self.sendInputError(
                    client,
                    inp.request_id,
                    "archived",
                    "unarchive the session before modifying it",
                );
                return;
            }
            var invocation_index = if (inp.skill != null)
                self.extensions.skill_index.forProject(self.io, session.cwd) catch {
                    self.sendInputError(client, inp.request_id, "skill", "could not discover skills for this working directory");
                    return;
                }
            else
                null;
            defer if (invocation_index) |*index| index.deinit();
            const expanded = if (inp.skill) |skill|
                invocation_index.?.renderInvocation(self.gpa, skill.name, skill.arguments) catch |err| {
                    const skill_error = switch (err) {
                        error.UnknownSkill => "unknown skill; install it in .agents/skills or a configured skills directory (reload user skills with /mcp reload)",
                        else => "could not render skill instructions",
                    };
                    self.sendInputError(client, inp.request_id, "skill", skill_error);
                    return;
                }
            else
                null;
            defer if (expanded) |text| self.gpa.free(text);
            const input_text = expanded orelse inp.text;
            const display_text: ?[]const u8 = if (expanded != null) inp.text else null;
            if (session.state == .running or session.state == .awaiting_approval) {
                if (inp.immediate and input_text.len == 0 and inp.attachments.len == 0) {
                    session.steer_mutex.lockUncancelable(self.io);
                    const has_queued = session.steer_queue.items.len > 0 or session.steer_sent.items.len > 0;
                    session.steer_mutex.unlock(self.io);
                    if (!has_queued) {
                        self.sendInputError(client, inp.request_id, "not_queued", "nothing queued to send now");
                        return;
                    }
                    session.interrupt_then_continue = true;
                    _ = self.cancelSessionTree(session.id);
                    self.sendTo(client, .{ .ok = .{ .request_id = inp.request_id } });
                    return;
                }
                // Approval is a parked phase of the same turn. Input stays
                // a steer for that turn; it must never create a competitor.
                const owned = self.prepareSteerInput(session.model, input_text, display_text, inp.attachments) catch |err| {
                    self.sendInputError(client, inp.request_id, "attachment", attachmentErrorMessage(err));
                    return;
                };
                session.steer_mutex.lockUncancelable(self.io);
                if (!session.steer_accepting and !inp.immediate) {
                    session.steer_mutex.unlock(self.io);
                    owned.deinit(self.gpa);
                    self.sendInputError(
                        client,
                        inp.request_id,
                        "not_steerable",
                        "the active operation is finishing or cannot be steered; message was not sent",
                    );
                    return;
                }
                const entry: proto.QueuedInput = .{ .id = ids.next(self.io), .input = owned };
                const append_res = if (inp.immediate)
                    session.steer_queue.insert(self.gpa, 0, entry)
                else
                    session.steer_queue.append(self.gpa, entry);
                append_res catch {
                    session.steer_mutex.unlock(self.io);
                    owned.deinit(self.gpa);
                    self.sendInputError(client, inp.request_id, "internal", "could not queue input");
                    return;
                };
                session.steer_mutex.unlock(self.io);
                // A human spoke: any agent message chain starts over.
                session.startAgentChain(0);
                if (inp.immediate) {
                    session.interrupt_then_continue = true;
                    _ = self.cancelSessionTree(session.id);
                }
                self.sendTo(client, .{ .ok = .{ .request_id = inp.request_id } });
                self.publishQueue(session);
                self.releaseWaitsForInput(session.id, "the user");
                return;
            }
            if (inp.immediate and input_text.len == 0 and inp.attachments.len == 0) {
                self.sendInputError(client, inp.request_id, "not_queued", "nothing queued to send now");
                return;
            }
            session.startAgentChain(0);
            const attachments = self.prepareAttachments(inp.attachments) catch |err| {
                self.sendInputError(client, inp.request_id, "attachment", attachmentErrorMessage(err));
                return;
            };
            defer freeMediaRefs(self.gpa, attachments);
            self.startInputTurn(session, input_text, attachments, false, display_text) catch |err| {
                if (err == error.SessionBusy) {
                    self.sendInputError(client, inp.request_id, "busy", "session already has an active turn");
                    return;
                }
                self.sendInputError(client, inp.request_id, "internal", "could not start turn");
                return;
            };
            // The session picker describes the latest substantive task. Generic
            // follow-ups, steers and /rename titles preserve it; child
            // titles stay fixed to the prompt that created the child.
            if (turnTitle(session.kind, session.title_state, inp.text)) |title| {
                if (self.store.setSessionTitle(inp.sid, title)) |_| {
                    session.title_state = .auto;
                    self.broadcastSessionUpsert(inp.sid);
                } else |_| {}
            }
            self.sendTo(client, .{ .ok = .{ .request_id = inp.request_id } });
        },
        .approve => |a| {
            const session = self.sessions.get(a.sid) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            const id = std.fmt.parseInt(u64, a.approval_id, 10) catch {
                self.sendTo(client, .{ .err = .{ .code = "bad_approval", .msg = "bad approval id" } });
                return;
            };
            const verdict: approval.Verdict = switch (a.decision) {
                .granted => .approved,
                .denied => .denied,
            };
            self.answerApproval(session, id, verdict);
            self.sendTo(client, .{ .ok = .{} });
        },
        .question_answer => |qa| {
            const session = self.sessions.get(qa.sid) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            const id = std.fmt.parseInt(u64, qa.question_id, 10) catch {
                self.sendTo(client, .{ .err = .{ .code = "bad_question", .msg = "bad question id" } });
                return;
            };
            const answer = std.mem.trim(u8, qa.answer, " \t\r\n");
            if (answer.len == 0 or answer.len > 8192) {
                self.sendTo(client, .{ .err = .{ .code = "bad_question", .msg = "answers are 1..8192 bytes" } });
                return;
            }
            try self.answerQuestion(session, id, answer);
            self.sendTo(client, .{ .ok = .{} });
        },
        .cc_question => |cq| {
            const session = self.sessions.get(cq.sid) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            // Background children have nobody to ask; refuse rather than
            // park a prompt no one will see.
            if (session.kind != .root) {
                self.sendTo(client, .{ .cc_question_result = .{ .sid = cq.sid, .answer = null } });
                return;
            }
            if (session.pause_requested.load(.acquire) or session.cancel.load(.acquire) or session.cc_question_pending != null or cq.question.len == 0 or cq.question.len > 4096) {
                self.sendTo(client, .{ .cc_question_result = .{ .sid = cq.sid, .answer = null } });
                return;
            }
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            const options = Daemon.parseQuestionOptions(arena_state.allocator(), cq.options_json) orelse {
                self.sendTo(client, .{ .cc_question_result = .{ .sid = cq.sid, .answer = null } });
                return;
            };
            const question_id = ids.next(self.io);
            var id_buf: [24]u8 = undefined;
            const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{question_id}) catch unreachable;
            const line = try proto.encode(self.gpa, proto.DaemonMsg{ .question_request = .{
                .sid = cq.sid,
                .question_id = id_str,
                .question = cq.question,
                .options = options,
            } });
            if (session.cc_question_pending == null) session.park_clock.begin(self.io, nowMs(self.io));
            session.cc_question_pending = .{ .approval_id = question_id, .client_id = client.id };
            if (session.pending_approval_line) |old| self.gpa.free(old);
            session.pending_approval_line = line;
            session.phase_started_at_ms.store(nowMs(self.io), .release);
            session.phase.store(@backingInt(proto.TurnPhase.approval), .release);
            session.state = .awaiting_approval;
            self.store.setSessionStatus(cq.sid, "awaiting_approval") catch {};
            self.refusePendingRebootForApproval();
            self.fanOutActionableLine(cq.sid, line);
            self.broadcastStatus(cq.sid, .awaiting_approval);
            self.needsUser(cq.sid, true, null);
            // No reply yet: cc_question_result is sent when a client
            // answers (or the bridge/turn goes away).
        },
        .cc_approval => |ca| {
            const session = self.sessions.get(ca.sid) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (session.pause_requested.load(.acquire) or session.cancel.load(.acquire)) {
                self.sendTo(client, .{ .cc_approval_result = .{ .sid = ca.sid, .decision = .denied, .message = "session suspended; request approval again after resume" } });
                return;
            }
            // Guest CHILDREN (council reviewers) are read-only by bridge
            // enforcement — checked before any mode, so neither yolo nor
            // /permissions can hand a reviewer write access. Mutations
            // are denied outright, never parked: a background child must
            // not raise surprise prompts mid-council.
            if (session.kind != .root) {
                const allowed = permissions.ccReadOnlyAllowArgs(self.gpa, self.io, session.cwd, ca.tool, ca.args_json);
                self.sendTo(client, .{ .cc_approval_result = .{
                    .sid = ca.sid,
                    .decision = if (allowed) .granted else .denied,
                    .message = if (allowed) null else "read-only reviewer: this child session may read and search non-protected files, never edit or run commands — answer from what you can read",
                } });
                return;
            }
            // Plan mode denies edits, shell commands, and inter-session writes;
            // allows non-protected reads/searches, ExitPlanMode, ask_user, and
            // read-only child research tasks.
            if (session.plan_mode) {
                const allowed = permissions.ccPlanModeAllow(self.gpa, self.io, session.cwd, ca.tool, ca.args_json);
                self.sendTo(client, .{ .cc_approval_result = .{
                    .sid = ca.sid,
                    .decision = if (allowed) .granted else .denied,
                    .message = if (allowed) null else "plan mode: read-only until the user approves the plan",
                } });
                return;
            }
            // Policy first: auto sessions and workspace-scoped calls are
            // answered instantly (docs/PERMISSIONS.md auto-inside).
            const mode: approval.Mode = @fromBackingInt(@intCast(session.approval_mode_live.load(.acquire)));
            if (mode == .auto or
                permissions.ccAutoAllow(self.gpa, self.io, session.cwd, ca.tool, ca.args_json))
            {
                self.sendTo(client, .{ .cc_approval_result = .{ .sid = ca.sid, .decision = .granted } });
                return;
            }
            if (std.mem.eql(u8, ca.tool, "Edit") or std.mem.eql(u8, ca.tool, "Write") or std.mem.eql(u8, ca.tool, "MultiEdit") or std.mem.eql(u8, ca.tool, "NotebookEdit")) {
                var memory = std.heap.ArenaAllocator.init(self.gpa);
                defer memory.deinit();
                const arena = memory.allocator();
                const saved = project_permissions.load(arena, self.io, &self.store, session.cwd) catch null;
                if (saved != null) {
                    if (permissions.ccEditTargetPath(arena, ca.tool, ca.args_json)) |path| {
                        if (!permissions.isProtectedRealPath(arena, self.io, session.cwd, path) and
                            project_permissions.allowsPath(arena, self.io, saved.?.write_roots, session.cwd, path))
                        {
                            self.sendTo(client, .{ .cc_approval_result = .{ .sid = ca.sid, .decision = .granted } });
                            return;
                        }
                    }
                }
            }
            if (session.cc_pending != null) {
                // The bridge serializes prompts; a second concurrent
                // asker is a protocol violation, not a queue.
                self.sendTo(client, .{ .cc_approval_result = .{ .sid = ca.sid, .decision = .denied } });
                return;
            }
            // Park it on the approval bar exactly like a native ask:
            // same approval_request wire, same awaiting state, answered
            // by the same approve message (see resolveCcPending).
            const approval_id = ids.next(self.io);
            var id_buf: [24]u8 = undefined;
            const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{approval_id}) catch unreachable;
            const line = try proto.encode(self.gpa, proto.DaemonMsg{ .approval_request = .{
                .sid = ca.sid,
                .approval_id = id_str,
                .call_id = "cc",
                .tool = ca.tool,
                .args_json = ca.args_json,
            } });
            if (session.cc_pending == null) session.park_clock.begin(self.io, nowMs(self.io));
            session.cc_pending = .{ .approval_id = approval_id, .client_id = client.id };
            if (session.pending_approval_line) |old| self.gpa.free(old);
            session.pending_approval_line = line;
            session.phase_started_at_ms.store(nowMs(self.io), .release);
            session.phase.store(@backingInt(proto.TurnPhase.approval), .release);
            session.state = .awaiting_approval;
            self.store.setSessionStatus(ca.sid, "awaiting_approval") catch {};
            self.refusePendingRebootForApproval();
            self.fanOutActionableLine(ca.sid, line);
            self.broadcastStatus(ca.sid, .awaiting_approval);
            self.needsUser(ca.sid, true, null);
            // Deliberately no reply yet: cc_approval_result is sent when
            // a client answers (or the bridge/turn goes away).
        },
        .session_compact => |sc| {
            const session = (try self.getOrLoadSession(sc.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (self.rejectArchivedSession(client, session)) return;
            if (session.state == .running or session.state == .awaiting_approval) {
                self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot compact mid-turn" } });
                return;
            }
            if (proto.isGuestModel(session.model)) {
                if (session.turn_thread) |t| {
                    t.join();
                    session.turn_thread = null;
                }
                self.startGuestCompact(session, sc.instructions) catch |err| {
                    self.sendTo(client, .{ .err = .{
                        .code = if (err == error.SessionPaused) "paused" else "busy",
                        .msg = if (err == error.SessionPaused) "session is paused; /resume before compacting" else "cannot compact mid-turn",
                    } });
                    return;
                };
                self.sendTo(client, .{ .ok = .{} });
                return;
            }
            if (session.turn_thread) |t| {
                t.join();
                session.turn_thread = null;
            }
            if (session.pause_requested.load(.acquire)) return error.SessionPaused;
            const job = try self.gpa.create(Daemon.TurnJob);
            errdefer self.gpa.destroy(job);
            const cwd = try self.gpa.dupe(u8, session.cwd);
            errdefer self.gpa.free(cwd);
            const model = try self.gpa.dupe(u8, session.model);
            errdefer self.gpa.free(model);
            const text = try self.gpa.dupe(u8, "");
            errdefer self.gpa.free(text);
            job.* = .{
                .daemon = self,
                .sid = session.id,
                .cwd = cwd,
                .model = model,
                .effort = session.effort,
                .text = text,
                .attachments = &.{},
                .sandbox_enabled = session.sandbox_enabled,
                .network_filtering_enabled = session.network_filtering_enabled,
                .kind = session.kind,
                .max_rounds = session.max_rounds,
                .approval_mode = session.approval_mode,
                .plan_mode = false,
                .cancel = &session.cancel,
                .session = session,
            };
            session.steer_mutex.lockUncancelable(self.io);
            session.steer_accepting = false;
            session.steer_mutex.unlock(self.io);
            const started_at = nowMs(self.io);
            job.started_at_ms = started_at;
            session.turn_started_at_ms.store(started_at, .release);
            session.phase_started_at_ms.store(started_at, .release);
            session.phase.store(@backingInt(proto.TurnPhase.starting), .release);
            session.state = .running;
            const thread = std.Thread.spawn(.{}, Daemon.compactMain, .{job}) catch |err| {
                session.state = .idle;
                session.turn_thread = null;
                session.phase_started_at_ms.store(nowMs(self.io), .release);
                session.phase.store(@backingInt(proto.TurnPhase.idle), .release);
                return err;
            };
            session.turn_thread = thread;
            self.store.setSessionStatus(session.id, "running") catch {};
            self.broadcastStatus(session.id, .running);
            self.sendTo(client, .{ .ok = .{} });
        },
        .plan_clear => |request| {
            const session = (try self.getOrLoadSession(request.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session", .request_id = request.request_id } });
                return;
            };
            if (self.rejectArchivedSession(client, session)) return;
            if (session.state == .running or session.state == .awaiting_approval) {
                self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot clear a plan mid-turn", .request_id = request.request_id } });
                return;
            }
            self.sendTo(client, .{ .plan_clear_result = .{
                .sid = request.sid,
                .cleared = try self.clearLatestPlan(request.sid),
                .request_id = request.request_id,
            } });
        },
        .plan_accept => |request| {
            const session = (try self.getOrLoadSession(request.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session", .request_id = request.request_id } });
                return;
            };
            if (self.rejectArchivedSession(client, session)) return;
            if (!session.plan_mode) {
                self.sendTo(client, .{ .err = .{ .code = "not_plan_mode", .msg = "session is not in Plan mode", .request_id = request.request_id } });
                return;
            }
            if (session.state == .running or session.state == .awaiting_approval) {
                self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "cannot accept a plan mid-turn", .request_id = request.request_id } });
                return;
            }
            try self.store.setSessionPlanMode(request.sid, false);
            session.plan_mode = false;
            self.broadcastSessionUpsert(request.sid);
            self.startTurnWithOptions(session, plan_accept_prompt, &.{}, true) catch |err| {
                try self.store.setSessionPlanMode(request.sid, true);
                session.plan_mode = true;
                self.broadcastSessionUpsert(request.sid);
                if (err == error.SessionBusy) {
                    self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "session already has an active turn", .request_id = request.request_id } });
                    return;
                }
                return err;
            };
            self.sendTo(client, .{ .ok = .{ .request_id = request.request_id } });
        },
        .agent_tool => |at| self.agentTool(at.sid, at.caller, at.name, at.args_json, .{ .client = .{ .client_id = client.id, .request_id = at.request_id } }),
        .attention_watch => client.watches_attention = true,
        else => unreachable,
    }
}

fn handleVoice(self: *Daemon, client: *Client, msg: proto.ClientMsg) !void {
    switch (msg) {
        .voice_status => self.sendVoiceStatus(client),
        .voice_set => |vs| {
            voice_host.set(self.gpa, self.io, self.environ, vs.enabled, vs.mode) catch |err| {
                self.sendTo(client, .{ .err = .{ .code = "voice", .msg = if (err == error.NotSetUp) "voice isn't set up on the daemon's machine: /voice setup" else "could not change [voice] on the daemon's machine" } });
                return;
            };
            self.sendVoiceStatus(client);
        },
        .voice_setup => |vs| self.startVoiceSetup(client, vs.engine, vs.mode),
        .voice_setup_cancel => if (self.voice_setup_job) |job| job.progress.cancel.store(true, .release),
        .voice_transcribe => |vt| self.startVoiceTranscribe(client, vt.request_id, vt.audio_base64),
        else => unreachable,
    }
}

fn handleSetupAndCatalog(self: *Daemon, client: *Client, msg: proto.ClientMsg) !void {
    switch (msg) {
        .model_list => |request| {
            // Fresh cache → answer immediately, unless the user asked for
            // a refresh.
            if (!request.refresh and self.catalog.items.len > 0 and nowMs(self.io) - self.catalog_fetched_at < Daemon.catalog_ttl_ms) {
                self.sendCatalog(client);
                return;
            }
            // Stale/empty → queue this client for the in-flight or newly
            // started fetch so every waiter receives the full catalog when
            // catalog_ready lands instead of getting a partial reply early.
            if (!self.addCatalogWaiter(client.id)) {
                self.sendCatalog(client);
                return;
            }
            if (self.catalog_fetching) return;
            self.catalog_fetching = true;
            self.catalog_cancel.store(false, .release);
            self.catalog_thread = std.Thread.spawn(.{}, Daemon.catalogFetchMain, .{self}) catch {
                self.catalog_fetching = false;
                self.flushCatalogWaiters(null);
                return;
            };
        },
        .setup_status => |request| self.sendSetupStatus(client, request.probe_guests),
        .setup_apply => |request| {
            if (self.anySessionBusy()) {
                self.sendTo(client, .{ .err = .{
                    .code = "busy",
                    .msg = "wait for running turns before changing provider setup",
                } });
                return;
            }
            if (request.model.len == 0 or request.model.len > 512 or
                request.provider_name.len > 64 or request.base_url.len > 2048 or
                request.api_key_env.len > 128 or request.credential.len > 64 * 1024)
            {
                self.sendTo(client, .{ .err = .{ .code = "setup", .msg = "provider setup contains an invalid field" } });
                return;
            }
            const session = (try self.getOrLoadSession(request.sid)) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_session", .msg = "unknown session" } });
                return;
            };
            if (self.rejectArchivedSession(client, session)) return;

            if (proto.guestBackend(request.model)) |backend| {
                const available = switch (backend) {
                    .claude_code => self.claudeCodeAuthenticated(),
                    .codex => self.codexAuthenticated(),
                    .muse => self.museAuthenticated(),
                    // agy has no status command and keeps its sign-in in
                    // the keychain; a turn without one says so itself.
                    .agy => self.agyAvailable(),
                };
                if (!available) {
                    self.sendTo(client, .{ .err = .{
                        .code = "guest_unavailable",
                        .msg = "that guest agent is not installed or authenticated on the daemon host",
                    } });
                    return;
                }
            }
            if (request.credential.len > 0) {
                if (!credentials.allowedKey(request.api_key_env) or request.api_key_env.len == 0) {
                    self.sendTo(client, .{ .err = .{
                        .code = "credential_name",
                        .msg = "credential name is outside Marlin's protected secret policy",
                    } });
                    return;
                }
                credentials.store(
                    self.gpa,
                    self.io,
                    self.environ,
                    request.api_key_env,
                    request.credential,
                ) catch {
                    self.sendTo(client, .{ .err = .{ .code = "credentials", .msg = "could not save credentials on the daemon host" } });
                    return;
                };
                // A real process environment value retains precedence.
                if (self.environ.get(request.api_key_env) == null or self.environ.get(request.api_key_env).?.len == 0) {
                    try self.environ.put(
                        try self.environ.allocator.dupe(u8, request.api_key_env),
                        try self.environ.allocator.dupe(u8, request.credential),
                    );
                }
            }

            const previous = config.readRawAlloc(self.gpa, self.io, self.environ) catch {
                self.sendTo(client, .{ .err = .{ .code = "config", .msg = "could not read config.toml" } });
                return;
            };
            defer self.gpa.free(previous);
            config.setProviderSetup(
                self.gpa,
                self.io,
                self.environ,
                request.model,
                request.provider_name,
                request.base_url,
                request.api_key_env,
            ) catch |err| {
                std.log.warn("could not persist provider setup: {t}", .{err});
                self.sendTo(client, .{ .err = .{ .code = "config", .msg = "provider setup is invalid or could not be saved" } });
                return;
            };
            self.reloadExtensions() catch |err| {
                std.log.warn("config reload after provider setup failed: {t}", .{err});
                config.replaceRaw(self.gpa, self.io, self.environ, previous) catch |restore_err| {
                    std.log.err("provider setup config rollback failed: {t}", .{restore_err});
                };
                self.sendTo(client, .{ .err = .{ .code = "config", .msg = "provider setup could not be activated; config change was rolled back" } });
                return;
            };

            // Resolve structurally against the newly loaded config and
            // credential map. Guest binaries and login state were checked
            // above; native network credentials are exercised on first use.
            const probe = registry.resolve(self.gpa, self.environ, self.cfg, request.model) catch |err| {
                std.log.warn("provider setup resolve failed: {t}", .{err});
                config.replaceRaw(self.gpa, self.io, self.environ, previous) catch |restore_err| {
                    std.log.err("provider setup rollback after resolve failure failed: {t}", .{restore_err});
                };
                self.reloadExtensions() catch |reload_err| {
                    std.log.err("provider setup runtime rollback failed: {t}", .{reload_err});
                };
                self.sendTo(client, .{ .err = .{ .code = "provider", .msg = "the selected model is not usable with this setup" } });
                return;
            };
            probe.deinit(self.gpa);

            var session_updated = false;
            if (request.replace_empty_session and session.state == .idle and
                !(self.store.sessionHasBlocks(session.id) catch true))
            {
                try self.store.setSessionModel(session.id, request.model);
                const owned = try self.gpa.dupe(u8, request.model);
                self.gpa.free(session.model);
                session.model = owned;
                session.usage_credits.store(false, .release);
                session_updated = true;
                self.broadcastSessionUpsert(session.id);
            }
            self.refreshSecrets();
            self.sendTo(client, .{ .setup_result = .{
                .model = request.model,
                .session_updated = session_updated,
            } });
        },
        else => unreachable,
    }
}

fn handleExtensionsAndUi(self: *Daemon, client: *Client, msg: proto.ClientMsg) !void {
    switch (msg) {
        .mcp_list => self.sendMcpStatus(client),
        .council_list => try self.sendCouncilList(client),
        .council_set => |cs| {
            config.setCouncil(self.gpa, self.io, self.environ, cs.name, cs.models) catch |err| {
                self.sendTo(client, .{ .err = .{ .code = "council", .msg = switch (err) {
                    error.CouncilMissingModels => "a council needs at least one model",
                    error.CouncilBadModel => "models must be registry-form ids (provider/model)",
                    error.InvalidExtensionName => "council names are letters, digits, - and _",
                    else => "could not persist council to config.toml",
                } } });
                return;
            };
            try self.sendCouncilList(client);
        },
        .council_remove => |cr| {
            config.removeCouncil(self.gpa, self.io, self.environ, cr.name) catch |err| {
                self.sendTo(client, .{ .err = .{ .code = "council", .msg = switch (err) {
                    error.UnknownCouncil => "no council by that name",
                    else => "could not update config.toml",
                } } });
                return;
            };
            try self.sendCouncilList(client);
        },
        .plugin => |request| {
            if (self.plugin_thread != null) {
                self.sendTo(client, .{ .plugin_result = .{ .ok = false, .message = "Another plugin command is still running." } });
                return;
            }
            const cwd = if (request.sid) |sid| blk: {
                const session = (try self.getOrLoadSession(sid)) orelse {
                    self.sendTo(client, .{ .plugin_result = .{ .ok = false, .message = "Unknown session." } });
                    return;
                };
                break :blk session.cwd;
            } else request.cwd;
            const job = try self.gpa.create(PluginJob);
            errdefer self.gpa.destroy(job);
            const argument = try self.gpa.dupe(u8, request.command.argument);
            errdefer self.gpa.free(argument);
            const owned_cwd = try self.gpa.dupe(u8, cwd);
            errdefer self.gpa.free(owned_cwd);
            job.* = .{ .daemon = self, .client_id = client.id, .command = .{ .action = request.command.action, .argument = argument }, .cwd = owned_cwd };
            self.plugin_thread = try std.Thread.spawn(.{}, Daemon.pluginMain, .{job});
        },
        .mcp_restart => |request| {
            if (self.anySessionBusy()) {
                self.sendTo(client, .{ .err = .{
                    .code = "busy",
                    .msg = "wait for running turns before restarting an MCP server",
                } });
                return;
            }
            _ = self.extensions.restartMcp(request.name) catch |err| {
                self.sendTo(client, .{ .err = .{
                    .code = if (err == error.UnknownMcpServer) "no_mcp_server" else "mcp_restart",
                    .msg = if (err == error.UnknownMcpServer) "unknown MCP server" else "could not rebuild MCP tools",
                } });
                return;
            };
            self.sendMcpStatus(client);
        },
        .mcp_login => |request| {
            if (request.callback) |callback| {
                const job = self.pendingLogin(request.name) orelse {
                    self.sendTo(client, .{ .mcp_note = .{ .ok = false, .message = "No login in progress for that server; run /mcp login <name> first." } });
                    return;
                };
                job.deliver(callback) catch {
                    self.sendTo(client, .{ .mcp_note = .{ .ok = false, .message = "That does not look like the sign-in redirect URL (it should contain ?code=…&state=…)." } });
                    return;
                };
                job.paste_client_id = client.id;
                if (client.id != job.client_id)
                    self.sendTo(client, .{ .mcp_note = .{ .ok = true, .message = "Finishing sign-in…", .done = false } });
                return;
            }
            const server = self.extensions.mcpServer(request.name) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_mcp_server", .msg = "unknown MCP server" } });
                return;
            };
            if (!server.isRemote()) {
                self.sendTo(client, .{ .err = .{ .code = "mcp_login", .msg = "only remote (url) MCP servers sign in" } });
                return;
            }
            if (self.pendingLogin(request.name)) |previous| previous.cancel();
            const auth_path = try mcp_oauth.storePath(self.gpa, self.environ);
            defer self.gpa.free(auth_path);
            try self.mcp_logins.ensureUnusedCapacity(self.gpa, 1);
            const job = mcp_login.start(self.gpa, self.io, self.environ, client.id, request.name, server.url.?, server.lastChallenge() orelse "", auth_path, .{
                .ctx = self,
                .func = Daemon.mcpLoginNotify,
            }) catch |err| {
                const text = try std.fmt.allocPrint(self.gpa, "could not start login: {t}", .{err});
                defer self.gpa.free(text);
                self.sendTo(client, .{ .mcp_note = .{ .ok = false, .message = text } });
                return;
            };
            self.mcp_logins.appendAssumeCapacity(job);
            self.sendTo(client, .{ .mcp_note = .{ .ok = true, .message = "Finding where to sign in…", .done = false } });
        },
        .mcp_logout => |request| {
            const server = self.extensions.mcpServer(request.name) orelse {
                self.sendTo(client, .{ .err = .{ .code = "no_mcp_server", .msg = "unknown MCP server" } });
                return;
            };
            if (self.pendingLogin(request.name)) |job| job.cancel();
            const auth_path = try mcp_oauth.storePath(self.gpa, self.environ);
            defer self.gpa.free(auth_path);
            mcp_oauth.save(self.gpa, self.io, auth_path, request.name, null) catch |err| {
                const text = try std.fmt.allocPrint(self.gpa, "could not remove stored credentials: {t}", .{err});
                defer self.gpa.free(text);
                self.sendTo(client, .{ .mcp_note = .{ .ok = false, .message = text } });
                return;
            };
            if (server.isRemote() and !self.anySessionBusy()) _ = self.extensions.restartMcp(request.name) catch false;
            const text = try std.fmt.allocPrint(self.gpa, "Signed out of {s}; its tokens were deleted here (the server may still list the grant until you revoke it there)", .{request.name});
            defer self.gpa.free(text);
            self.sendTo(client, .{ .mcp_note = .{ .ok = true, .message = text } });
            self.sendMcpStatus(client);
        },
        .mcp_add => |request| {
            if (self.anySessionBusy()) {
                self.sendTo(client, .{ .err = .{
                    .code = "busy",
                    .msg = "wait for running turns before adding an MCP server",
                } });
                return;
            }
            if (request.cmd.len == 0) {
                self.sendTo(client, .{ .err = .{ .code = "mcp_command", .msg = "MCP command cannot be empty" } });
                return;
            }
            const previous = config.readRawAlloc(self.gpa, self.io, self.environ) catch |err| {
                std.log.warn("could not snapshot MCP config: {t}", .{err});
                self.sendTo(client, .{ .err = .{ .code = "config", .msg = "could not read config.toml" } });
                return;
            };
            defer self.gpa.free(previous);
            config.addMcpServer(self.gpa, self.io, self.environ, request.name, request.cmd) catch |err| {
                self.sendTo(client, .{ .err = .{
                    .code = if (err == error.DuplicateMcpServer) "mcp_exists" else "config",
                    .msg = if (err == error.DuplicateMcpServer) "an MCP server with that name already exists" else "could not add MCP server to config.toml",
                } });
                return;
            };
            self.reloadExtensions() catch |err| {
                std.log.warn("extension reload after MCP add failed: {t}", .{err});
                config.replaceRaw(self.gpa, self.io, self.environ, previous) catch |restore_err| {
                    std.log.err("MCP config rollback failed: {t}", .{restore_err});
                };
                self.sendTo(client, .{ .err = .{ .code = "extensions", .msg = "could not rebuild extensions; config change was rolled back" } });
                return;
            };
            self.sendMcpStatus(client);
        },
        .mcp_remove => |request| {
            if (self.anySessionBusy()) {
                self.sendTo(client, .{ .err = .{
                    .code = "busy",
                    .msg = "wait for running turns before removing an MCP server",
                } });
                return;
            }
            const previous = config.readRawAlloc(self.gpa, self.io, self.environ) catch |err| {
                std.log.warn("could not snapshot MCP config: {t}", .{err});
                self.sendTo(client, .{ .err = .{ .code = "config", .msg = "could not read config.toml" } });
                return;
            };
            defer self.gpa.free(previous);
            config.removeMcpServer(self.gpa, self.io, self.environ, request.name) catch |err| {
                self.sendTo(client, .{ .err = .{
                    .code = if (err == error.UnknownMcpServer) "no_mcp_server" else "config",
                    .msg = if (err == error.UnknownMcpServer) "unknown MCP server" else "could not remove MCP server from config.toml",
                } });
                return;
            };
            self.reloadExtensions() catch |err| {
                std.log.warn("extension reload after MCP removal failed: {t}", .{err});
                config.replaceRaw(self.gpa, self.io, self.environ, previous) catch |restore_err| {
                    std.log.err("MCP config rollback failed: {t}", .{restore_err});
                };
                self.sendTo(client, .{ .err = .{ .code = "extensions", .msg = "could not rebuild extensions; config change was rolled back" } });
                return;
            };
            self.sendMcpStatus(client);
        },
        .mcp_reload => {
            if (self.anySessionBusy()) {
                self.sendTo(client, .{ .err = .{
                    .code = "busy",
                    .msg = "wait for running turns before reloading extensions",
                } });
                return;
            }
            self.reloadExtensions() catch |err| {
                std.log.warn("extension config reload failed: {t}", .{err});
                self.sendTo(client, .{ .err = .{
                    .code = "extensions",
                    .msg = "config or extensions are invalid; existing MCP servers were left unchanged",
                } });
                return;
            };
            self.sendMcpStatus(client);
        },
        .ui_set_tab_bar => |request| {
            config.setUiFlag(self.gpa, self.io, self.environ, "tab_bar", request.enabled) catch |err| {
                std.log.warn("could not persist tab-bar preference: {t}", .{err});
                self.sendTo(client, .{ .err = .{
                    .code = "config",
                    .msg = "could not save tab-bar preference to config.toml",
                } });
                return;
            };
            self.cfg.ui_tab_bar = request.enabled;
            self.sendUiConfig(client);
        },
        .ui_set_bell => |request| {
            config.setUiFlag(self.gpa, self.io, self.environ, "bell", request.enabled) catch |err| {
                std.log.warn("could not persist bell preference: {t}", .{err});
                self.sendTo(client, .{ .err = .{
                    .code = "config",
                    .msg = "could not save bell preference to config.toml",
                } });
                return;
            };
            self.cfg.ui_bell = request.enabled;
            self.sendUiConfig(client);
        },
        .ui_set_stream_pacing => |request| {
            config.setUiFlag(self.gpa, self.io, self.environ, "stream_pacing", request.enabled) catch |err| {
                std.log.warn("could not persist stream-pacing preference: {t}", .{err});
                self.sendTo(client, .{ .err = .{
                    .code = "config",
                    .msg = "could not save stream-pacing preference to config.toml",
                } });
                return;
            };
            self.cfg.ui_stream_pacing = request.enabled;
            self.sendUiConfig(client);
        },
        .ui_set_brief_replies => |request| {
            config.setUiFlag(self.gpa, self.io, self.environ, "brief_agent_replies", request.enabled) catch |err| {
                std.log.warn("could not persist brief-replies preference: {t}", .{err});
                self.sendTo(client, .{ .err = .{
                    .code = "config",
                    .msg = "could not save brief-replies preference to config.toml",
                } });
                return;
            };
            self.cfg.ui_brief_agent_replies = request.enabled;
            self.sendUiConfig(client);
        },
        .ui_set_screensaver => |request| {
            var duration_buf: [32]u8 = undefined;
            const duration = config.formatDuration(&duration_buf, request.after_ms) catch {
                self.sendTo(client, .{ .err = .{
                    .code = "config",
                    .msg = "screensaver timeout must be zero or whole seconds",
                } });
                return;
            };
            config.setUiScreensaver(self.gpa, self.io, self.environ, duration, request.effect) catch |err| {
                std.log.warn("could not persist screensaver preference: {t}", .{err});
                self.sendTo(client, .{ .err = .{
                    .code = "config",
                    .msg = "could not save screensaver preference to config.toml",
                } });
                return;
            };
            self.cfg.ui_screensaver_after_ms = request.after_ms;
            self.cfg.ui_screensaver_effect = config.canonicalScreensaverEffect(request.effect) catch unreachable;
            self.sendUiConfig(client);
        },
        else => unreachable,
    }
}

fn handleLifecycle(self: *Daemon, client: *Client, msg: proto.ClientMsg) !void {
    switch (msg) {
        .hello => |h| {
            if (h.proto_version != proto.proto_version) {
                self.sendTo(client, .{ .err = .{ .code = "version", .msg = "protocol version mismatch" } });
                return;
            }
            if (self.has_daemon_token and client.role == .unauthenticated) {
                var authed = false;
                if (h.auth_token) |tok| {
                    if (tok.len == self.daemon_token.len and
                        std.crypto.timing_safe.eql([64]u8, self.daemon_token, tok[0..64].*))
                    {
                        client.role = .full;
                        authed = true;
                    }
                }
                if (!authed) if (h.bridge_token) |btok| {
                    if (btok.len == 64) {
                        var matched_sid: ?u64 = null;
                        var it = self.sessions.iterator();
                        while (it.next()) |entry| {
                            const s = entry.value_ptr.*;
                            if (!s.has_bridge_token) continue;
                            if (std.crypto.timing_safe.eql([64]u8, s.bridge_token, btok[0..64].*)) {
                                matched_sid = entry.key_ptr.*;
                            }
                        }
                        if (matched_sid) |sid| {
                            client.role = .{ .bridge = sid };
                            authed = true;
                        }
                    }
                };
                if (!authed) {
                    self.sendTo(client, .{ .err = .{ .code = "unauthorized", .msg = "daemon authentication required" } });
                    return;
                }
            }
            client.said_hello = true;
            client.lifecycle_events = h.lifecycle_events;
            var host_buf: [256]u8 = @splat(0);
            const hostname = Daemon.hostName(&host_buf);
            self.sendTo(client, .{ .hello_ok = .{
                .proto_version = proto.proto_version,
                .daemon_version = daemon_version,
                .hostname = hostname,
                .pause_resume = true,
                .sandbox_available = self.sandbox_backend != .unavailable,
                .session_recaps = true,
                .meditating = self.meditating,
                .git_status = true,
                .network_filtering = self.network.isActive(),
                .network_configured = config.networkPolicyConfigured(self.cfg),
                .otel_enabled = self.otel_exporter != null,
                .otel_content = if (self.otel_exporter) |exporter| exporter.capturesContent() else false,
                .network_feed_count = self.network.feedCount(),
                .network_rule_count = self.network.ruleCount(),
                .daemon_exe_mtime_ms = self.exe_mtime_ms,
                .daemon_pid = @intCast(std.c.getpid()),
                .daemon_exe = self.marlin_exe orelse "",
                .daemon_started_at_ms = self.started_at_ms,
                .remote_shell = true,
                .standalone_shells = true,
                .shell_capture = true,
                .voice = true,
                .handover = self.marlin_exe != null,
            } });
        },
        .handover_watch => client.watches_handover = true,
        .handover_arrived => |ha| self.reportArrival(ha.token),
        .session_pause => |request| {
            if (request.all) {
                try self.pauseActiveSessions(false, request.force);
            } else {
                const session = (try self.getOrLoadSession(request.sid)) orelse return error.NotFound;
                if (session.kind != .root) {
                    self.sendTo(client, .{ .err = .{ .code = "child_session", .msg = "pause the parent session to suspend its child work" } });
                    return;
                }
                try self.pauseSessionTree(session, false, request.force);
            }
            self.sendTo(client, .{ .ok = .{} });
        },
        .session_resume => |request| {
            if (self.pending_reboot != null) {
                self.sendTo(client, .{ .err = .{ .code = "reboot_pending", .msg = "wait for reboot before resuming" } });
                return;
            }
            if (request.all) {
                try self.resumePausedSessions(false);
            } else {
                const session = (try self.getOrLoadSession(request.sid)) orelse return error.NotFound;
                if (session.state == .running or session.state == .awaiting_approval) {
                    self.sendTo(client, .{ .err = .{ .code = "busy", .msg = "session is still pausing; wait for paused before resuming" } });
                    return;
                }
                try self.resumeSession(session);
            }
            self.sendTo(client, .{ .ok = .{} });
        },
        .interrupt => |i| {
            const result = self.cancelSessionTree(i.sid);
            if (i.report)
                self.sendTo(client, .{ .interrupt_result = result })
            else
                self.sendTo(client, .{ .ok = .{} });
        },
        .gc => |g| {
            // Store maintenance on the dispatcher: gc is an explicit,
            // rare operator action and the store is dispatcher-owned;
            // briefly pausing fan-out beats a second sqlite connection.
            const now_ms = daemon_mod.nowMs(self.io);
            const ms_per_day: i64 = 24 * 60 * 60 * 1000;
            const report = self.store.gcWithOptions(.{
                .expire_before_ms = if (g.expire_before_ms > 0) g.expire_before_ms else null,
                .telemetry_before_ms = if (self.cfg.storage_telemetry_retention_days > 0)
                    now_ms - @as(i64, self.cfg.storage_telemetry_retention_days) * ms_per_day
                else
                    null,
                .skip_unexported_telemetry = self.otel_exporter != null,
            }) catch {
                self.sendTo(client, .{ .err = .{ .code = "store", .msg = "gc maintenance failed" } });
                return;
            };
            self.last_auto_gc_ms = now_ms;
            self.store.kvSetInt("last_auto_gc_ms", now_ms) catch {};
            self.sendTo(client, .{ .gc_result = .{
                .bytes_reclaimed = report.bytes_reclaimed,
                .orphan_blobs = report.orphan_blobs,
                .expired_blobs = report.expired_blobs,
                .pruned_telemetry_turns = report.pruned_telemetry_turns,
            } });
        },
        .shutdown => {
            self.notifyShutdownClients();
            if (self.sendToTracked(client, .{ .ok = .{} })) |ack_seq| {
                if (!self.waitForClientFlush(client, ack_seq, 2_000))
                    std.log.warn("shutdown ACK did not flush to client {d}", .{client.id});
            }
            // Same sequence as Event.shutdown (the SIGTERM path): freeze
            // the producer boundary FIRST, so a turn finishing after
            // /quit cannot leak payloads into an open queue whose deinit
            // does not free interiors — then flip running and nudge the
            // accept loop with a dummy same-process connection.
            self.events.close(self.io);
            self.running.store(false, .release);
            self.nudgeAcceptLoop();
        },
        .reboot => |r| {
            if (r.handover) return self.requestHandover(client, r.force, r.build);
            // A reboot is a voluntary, coordinated crash (ARCHITECTURE.md
            // §self-hosting reboot). Quiesce: by default wait for running
            // turns to finish; force interrupts them (blocks are truth,
            // partial deltas are discardable).
            if (self.pending_reboot != null or self.outgoing != null) {
                self.sendTo(client, .{ .err = .{
                    .code = "reboot_pending",
                    .msg = "another client already requested reboot",
                } });
                return;
            }
            if (!r.force and !r.suspend_sessions and self.hasPendingApproval()) {
                self.sendTo(client, .{ .err = .{
                    .code = "approval_pending",
                    .msg = "cannot reboot while approval is pending; answer it, interrupt it, or use --force",
                } });
                return;
            }
            self.pending_reboot = client.id;
            self.reboot_suspend = r.suspend_sessions;
            if (r.suspend_sessions) {
                self.pauseActiveSessions(true, r.force) catch |err| {
                    self.pending_reboot = null;
                    self.reboot_suspend = false;
                    try self.store.disarmRestartPauses();
                    return err;
                };
            } else if (r.force) {
                var sit = self.sessions.valueIterator();
                while (sit.next()) |sp| {
                    const session = sp.*;
                    if (session.state == .running or session.state == .awaiting_approval) {
                        session.cancel.store(true, .release);
                        session.gate.denyPending(self.io);
                        session.question_gate.dismissPending(self.io);
                        if (session.cc_pending) |pending|
                            self.resolveCcPending(session, pending.approval_id, .denied);
                        if (session.cc_question_pending) |pending|
                            self.resolveCcQuestion(session, pending.approval_id, null);
                    }
                }
            }
            self.maybeFinishReboot();
        },
        else => unreachable,
    }
}
