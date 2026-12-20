//! Composer commands for the TUI: the `/` and `!` command table, prefix
//! completion for the command menu, and the App methods that implement each
//! command. Split out of tui.zig; everything here operates on a `*tui.App`
//! and is re-exposed there as methods so call sites read the same.

const std = @import("std");
const proto = @import("../core/proto.zig");
const config = @import("../core/config.zig");
const effects = @import("effects.zig");
const voice = @import("../core/voice.zig");
const Editor = @import("editor.zig");
const tui = @import("tui.zig");
const shell_tab = @import("shell_tab.zig");
const screenshot = @import("screenshot.zig");
const App = tui.App;
const RebuildScope = tui.RebuildScope;
const OwnedCouncil = tui.OwnedCouncil;
const shortcut_help_rows = tui.shortcut_help_rows;
const onOff = tui.onOff;
const notice_ttl_ms = App.notice_ttl_ms;

pub const ComposerCommand = struct {
    name: []const u8,
    usage: []const u8 = "",
    description: []const u8,
    accepts_args: bool = false,
    hidden: bool = false,
};

/// Visible canonical commands and terse aliases. `/q` remains accepted by
/// the dispatcher, while prefix matching completes it to `/quit`.
pub const composer_commands = [_]ComposerCommand{
    .{ .name = "/model", .usage = " [model]", .description = "switch model or open the picker", .accepts_args = true },
    .{ .name = "/setup", .description = "choose and authenticate a provider or guest agent" },
    .{ .name = "/effort", .usage = " [level]", .description = "set reasoning effort or open the picker", .accepts_args = true },
    .{ .name = "/runtime", .usage = " [duration|off|default]", .description = "show or change this session’s guest runtime limit", .accepts_args = true },
    .{ .name = "/autocompact", .usage = " [300k|off|default]", .description = "show or change when this session’s Claude Code compacts its context", .accepts_args = true },
    .{ .name = "/sandbox", .usage = " [on|off]", .description = "toggle the shell sandbox for this session", .accepts_args = true },
    .{ .name = "/permissions", .usage = " [full|default|list|allow <path>|revoke <path>|clear]", .description = "session mode and saved project write roots", .accepts_args = true },
    .{ .name = "/network", .usage = " [on|off|status]", .description = "control managed-tool domain blocking", .accepts_args = true },
    .{ .name = "/plugin", .usage = " [list|marketplace|install|uninstall]", .description = "manage plugins (skills and MCP servers) and marketplaces", .accepts_args = true },
    .{ .name = "/mcp", .usage = " [add|remove|restart|reload|login|logout|token]", .description = "inspect and manage MCP servers; login signs in to a remote one; token lets an assistant outside Marlin in", .accepts_args = true },
    .{ .name = "/council", .usage = " [<name>|new <name>|edit <name>|remove <name>]", .description = "list, inspect, or edit review councils", .accepts_args = true },
    .{ .name = "/voice", .usage = " [setup|mode|off]", .description = "dictate into the composer (offline STT, on the daemon's machine over --remote; setup on first use)", .accepts_args = true },
    .{ .name = "/review", .usage = " <council> <question>", .description = "convene a named council on a question", .accepts_args = true },
    .{ .name = "/plan", .usage = " [task|off|clear]", .description = "enter Plan mode or manage its execution todo", .accepts_args = true },
    .{ .name = "/sessions", .description = "switch sessions" },
    .{ .name = "/web", .usage = " [enable|disable|pair|unpair <n>]", .description = "companion status, phone pairing, and access log; enable/disable persists to config", .accepts_args = true },
    .{ .name = "/top", .description = "live session overview and switcher" },
    .{ .name = "/split", .usage = " [session|!|!! [command]]", .description = "split below", .accepts_args = true },
    .{ .name = "/vsplit", .usage = " [session|!|!! [command]]", .description = "split right", .accepts_args = true },
    .{ .name = "/only", .description = "keep only this pane" },
    .{ .name = "/zoom", .description = "toggle full-size pane" },
    .{ .name = "/workspace", .usage = " save|open <name>|off", .description = "save or restore host tabs and reading positions", .accepts_args = true },
    .{ .name = "/go", .usage = " [filter]", .description = "find a project, host, session, shell or command", .accepts_args = true },
    .{ .name = "/host", .usage = " <ssh-host|local>", .description = "open or focus another machine in this window", .accepts_args = true },
    .{ .name = "/search", .usage = " [--all] [query]", .description = "search across durable transcripts", .accepts_args = true },
    .{ .name = "/meditate", .description = "reflect with the meditation model and update the learned profile" },
    .{ .name = "/profile", .usage = " [show|reflect|auto|model|every|pending|review|accept|reject|why|history|undo|on|off]", .description = "show this project’s profile and manage learned preferences", .accepts_args = true },
    .{ .name = "/diagnostics", .description = "inspect recent turn, provider, and tool timing" },
    .{ .name = "/animate", .usage = " <" ++ effects.usage_list ++ ">", .description = "play a transient screen effect", .accepts_args = true },
    .{ .name = "/screensaver", .usage = " [" ++ effects.usage_list ++ "]", .description = "start a continuous full-screen effect", .accepts_args = true },
    .{ .name = "/otel", .usage = " [set <endpoint>|status|on|off]", .description = "configure OTLP export (persists across restarts)", .accepts_args = true },
    .{ .name = "/new", .description = "start a new session" },
    .{ .name = "/reset", .description = "archive idle sessions and open a fresh startup screen" },
    .{ .name = "/cwd", .usage = " <path>", .description = "change this session's working directory", .accepts_args = true },
    .{ .name = "/cd", .usage = " <path>", .description = "change working directory (alias for /cwd)", .accepts_args = true },
    .{ .name = "/rename", .usage = " <title>", .description = "rename this session", .accepts_args = true },
    .{ .name = "/move", .usage = " <pos|-1> [r|l]", .description = "move this tab to position pos (-1 = last); the tab there shifts right, or left with l", .accepts_args = true },
    .{ .name = "/group", .description = "put tabs of the same project (git repository, else directory) side by side" },
    .{ .name = "/archive", .usage = " [children]", .description = "archive this session, or its finished children", .accepts_args = true },
    .{ .name = "/attach", .usage = " <image-path>", .description = "attach a PNG, JPEG, GIF, or WebP image", .accepts_args = true },
    .{ .name = "/compact", .usage = " [focus]", .description = "compact the current context (guests compact their own; focus steers Claude Code's summary)", .accepts_args = true },
    .{ .name = "/config", .usage = " [tabbar|bell|pacing|brief on|off|screensaver <duration|effect> [effect]]", .description = "view or change UI settings (persisted)", .accepts_args = true },
    .{ .name = "/pause", .usage = " [all] [--force]", .description = "suspend active work", .accepts_args = true },
    .{ .name = "/resume", .usage = " [all]", .description = "continue paused work", .accepts_args = true },
    .{ .name = "/reboot", .usage = " [--build] [--force]", .description = "restart Marlin", .accepts_args = true },
    .{ .name = "/help", .description = "show commands and key bindings" },
    .{ .name = "/quit", .description = "leave Marlin (sessions keep running)" },
    .{ .name = "/exit", .description = "leave Marlin (sessions keep running)" },
    .{ .name = "/detach", .description = "leave Marlin (sessions keep running)" },
    .{ .name = "/shutdown", .usage = " [--force]", .description = "leave Marlin and stop its daemon (ends shells and running work)", .accepts_args = true },
    .{ .name = "!", .usage = " [command]", .description = "open a local shell tab, or run one local command", .accepts_args = true },
    .{ .name = "!!", .description = "open a shell on the session host or run one command there" },
    .{ .name = "/screenshot", .usage = " [slim]", .description = "copy the window to the clipboard as an image (Alt+S); slim: transcript only", .accepts_args = true },
    .{ .name = "!c", .usage = " [command]", .description = "copy the last reply or shell output, or run a local command and copy its output", .accepts_args = true },
    .{ .name = "!!c", .usage = " <command>", .description = "run a command on the session host and copy its output", .accepts_args = true },
    .{ .name = "!co", .description = "copy the last full tool output" },
    .{ .name = "!ss", .usage = " [slim]", .description = "copy the window to the clipboard as an image (alias for /screenshot)", .accepts_args = true },
    .{ .name = "!s", .usage = " [" ++ effects.usage_list ++ "]", .description = "start the screensaver (alias for /screensaver)", .accepts_args = true },
    .{ .name = "!rb", .usage = " [client|both]", .description = "rebuild attached Marlin, local client, or both", .accepts_args = true },
    .{ .name = "!rbc", .description = "rebuild only the local client (alias for !rb client)" },
};

pub const CommandSuggestion = struct {
    label: []const u8,
    usage: []const u8 = "",
    description: []const u8,
    replacement: []const u8,
    submit_on_enter: bool,
};

pub const OtelCommand = union(enum) {
    status,
    on,
    off,
    set: []const u8,
    content: bool,
};

pub fn parseOtelCommand(action_arg: ?[]const u8, rest_arg: []const u8) ?OtelCommand {
    const action = action_arg orelse "status";
    const rest = std.mem.trim(u8, rest_arg, " \t\r\n");
    if (std.mem.eql(u8, action, "status") and rest.len == 0) return .status;
    if (std.mem.eql(u8, action, "on") and rest.len == 0) return .on;
    if (std.mem.eql(u8, action, "off") and rest.len == 0) return .off;
    if (std.mem.eql(u8, action, "set") and rest.len > 0 and
        std.mem.indexOfAny(u8, rest, " \t\r\n") == null)
        return .{ .set = rest };
    if (std.mem.eql(u8, action, "content")) {
        if (std.mem.eql(u8, rest, "on")) return .{ .content = true };
        if (std.mem.eql(u8, rest, "off")) return .{ .content = false };
    }
    return null;
}

pub fn commandQuery(editor: *const Editor) ?[]const u8 {
    const text = editor.text.items;
    if (text.len == 0 or (text[0] != '/' and text[0] != '!')) return null;
    if (std.mem.indexOfAny(u8, text, "\r\n") != null) return null;
    if (std.mem.indexOfAny(u8, text, " \t")) |space| {
        const head = text[0..space];
        if (!std.mem.eql(u8, head, "/council") and
            !std.mem.eql(u8, head, "/review") and
            !std.mem.eql(u8, head, "/plan") and
            !std.mem.eql(u8, head, "/runtime") and
            !std.mem.eql(u8, head, "/autocompact") and
            !std.mem.eql(u8, head, "/animate") and
            !std.mem.eql(u8, head, "/screensaver") and
            !std.mem.eql(u8, head, "/otel") and
            !isCwdCommand(head) and
            !std.mem.eql(u8, head, "!rb")) return null;
        const rest = std.mem.trimStart(u8, text[space..], " \t");
        // /cwd consumes the whole tail, including spaces in directory names.
        // Keep cursor motion as editing; completion operates at the path's end.
        if (isCwdCommand(head)) return if (editor.cursor == text.len) text else null;
        // One argument is the rule.
        if (std.mem.indexOfAny(u8, rest, " \t") != null) return null;
    }
    return text;
}

pub fn isCwdCommand(head: []const u8) bool {
    return std.mem.eql(u8, head, "/cwd") or std.mem.eql(u8, head, "/cd");
}

pub fn cwdCommand(editor: *const Editor) ?[]const u8 {
    const query = commandQuery(editor) orelse return null;
    const space = std.mem.indexOfAny(u8, query, " \t") orelse return null;
    const head = query[0..space];
    return if (isCwdCommand(head)) head else null;
}

pub fn cwdArgument(editor: *const Editor) ?[]const u8 {
    const head = cwdCommand(editor) orelse return null;
    return std.mem.trimStart(u8, editor.text.items[head.len..], " \t");
}

pub fn commandSuggestions(app: *const App, arena: std.mem.Allocator) ![]const CommandSuggestion {
    const query = commandQuery(&app.view.editor) orelse return &.{};
    var out: std.ArrayList(CommandSuggestion) = .empty;
    if (std.mem.startsWith(u8, query, "/autocompact ") or std.mem.startsWith(u8, query, "/autocompact\t")) {
        const rest = std.mem.trimStart(u8, query["/autocompact".len..], " \t");
        const choices = [_]struct { value: []const u8, description: []const u8 }{
            .{ .value = "200k", .description = "compact early: cheapest requests, least kept verbatim" },
            .{ .value = "500k", .description = "compact at half of a 1M-token window" },
            .{ .value = "off", .description = "let Claude Code compact when its window is nearly full" },
            .{ .value = "default", .description = "use the configured threshold" },
        };
        for (choices) |choice| {
            if (!std.mem.startsWith(u8, choice.value, rest)) continue;
            const replacement = try std.fmt.allocPrint(arena, "/autocompact {s}", .{choice.value});
            try out.append(arena, .{ .label = replacement, .description = choice.description, .replacement = replacement, .submit_on_enter = true });
        }
        return out.items;
    }
    if (std.mem.startsWith(u8, query, "/runtime ") or std.mem.startsWith(u8, query, "/runtime\t")) {
        const rest = std.mem.trimStart(u8, query["/runtime".len..], " \t");
        const choices = [_]struct { value: []const u8, description: []const u8 }{
            .{ .value = "off", .description = "disable the guest deadline for this session" },
            .{ .value = "12h", .description = "allow twelve hours of guest runtime" },
            .{ .value = "default", .description = "use the configured guest runtime limit" },
        };
        for (choices) |choice| {
            if (!std.mem.startsWith(u8, choice.value, rest)) continue;
            const replacement = try std.fmt.allocPrint(arena, "/runtime {s}", .{choice.value});
            try out.append(arena, .{ .label = replacement, .description = choice.description, .replacement = replacement, .submit_on_enter = true });
        }
        return out.items;
    }

    if (query.len > "/council".len and
        std.mem.eql(u8, query[0.."/council".len], "/council") and
        (query["/council".len] == ' ' or query["/council".len] == '\t'))
    {
        const rest = std.mem.trimStart(u8, query["/council".len..], " \t");
        const actions = [_]struct { name: []const u8, description: []const u8 }{
            .{ .name = "new", .description = "create a council" },
            .{ .name = "edit", .description = "edit a council roster" },
            .{ .name = "remove", .description = "remove a council" },
        };
        for (actions) |action| {
            if (rest.len <= action.name.len and std.ascii.eqlIgnoreCase(rest, action.name[0..rest.len])) {
                const replacement = try std.fmt.allocPrint(arena, "/council {s} ", .{action.name});
                try out.append(arena, .{
                    .label = try std.fmt.allocPrint(arena, "/council {s}", .{action.name}),
                    .description = action.description,
                    .replacement = replacement,
                    .submit_on_enter = false,
                });
            }
        }
        for (app.councils.items) |council| {
            if (rest.len <= council.name.len and std.ascii.eqlIgnoreCase(rest, council.name[0..rest.len])) {
                const replacement = try std.fmt.allocPrint(arena, "/council {s}", .{council.name});
                try out.append(arena, .{
                    .label = replacement,
                    .description = try std.fmt.allocPrint(arena, "show council · {d} models", .{council.models.items.len}),
                    .replacement = replacement,
                    .submit_on_enter = true,
                });
            }
        }
        return out.items;
    }
    if (query.len > "/review".len and
        std.mem.eql(u8, query[0.."/review".len], "/review") and
        (query["/review".len] == ' ' or query["/review".len] == '\t'))
    {
        const rest = std.mem.trimStart(u8, query["/review".len..], " \t");
        for (app.councils.items) |council| {
            if (rest.len <= council.name.len and std.ascii.eqlIgnoreCase(rest, council.name[0..rest.len])) {
                const replacement = try std.fmt.allocPrint(arena, "/review {s} ", .{council.name});
                try out.append(arena, .{
                    .label = try std.fmt.allocPrint(arena, "/review {s}", .{council.name}),
                    .description = try std.fmt.allocPrint(arena, "review with council · {d} models", .{council.models.items.len}),
                    .replacement = replacement,
                    .submit_on_enter = false,
                });
            }
        }
        return out.items;
    }
    if (query.len > "/otel".len and
        std.mem.eql(u8, query[0.."/otel".len], "/otel") and
        (query["/otel".len] == ' ' or query["/otel".len] == '\t'))
    {
        const rest = std.mem.trimStart(u8, query["/otel".len..], " \t");
        const actions = [_]struct { name: []const u8, description: []const u8, submit: bool }{
            .{ .name = "set", .description = "set endpoint, then enter masked headers (persisted)", .submit = false },
            .{ .name = "status", .description = "show live OTLP exporter state", .submit = true },
            .{ .name = "on", .description = "resume export from the saved endpoint", .submit = true },
            .{ .name = "off", .description = "pause export (endpoint and headers stay saved)", .submit = true },
        };
        for (actions) |action| {
            if (rest.len <= action.name.len and std.ascii.eqlIgnoreCase(rest, action.name[0..rest.len])) {
                const replacement = try std.fmt.allocPrint(arena, "/otel {s}{s}", .{ action.name, if (action.submit) "" else " " });
                try out.append(arena, .{
                    .label = try std.fmt.allocPrint(arena, "/otel {s}", .{action.name}),
                    .description = action.description,
                    .replacement = replacement,
                    .submit_on_enter = action.submit,
                });
            }
        }
        return out.items;
    }
    if (cwdArgument(&app.view.editor) != null) {
        const head = cwdCommand(&app.view.editor).?;
        for (app.cwdCompletionMatches()) |arg| {
            const replacement = try std.fmt.allocPrint(arena, "{s} {s}", .{ head, arg });
            try out.append(arena, .{
                .label = replacement,
                .description = "directory",
                .replacement = replacement,
                .submit_on_enter = false,
            });
        }
        return out.items;
    }
    if (query.len > "!rb".len and
        std.mem.eql(u8, query[0.."!rb".len], "!rb") and
        (query["!rb".len] == ' ' or query["!rb".len] == '\t'))
    {
        const rest = std.mem.trimStart(u8, query["!rb".len..], " \t");
        const actions = [_]struct { name: []const u8, description: []const u8 }{
            .{ .name = "client", .description = "rebuild only the local client" },
            .{ .name = "both", .description = "rebuild the local client and attached Marlin" },
        };
        for (actions) |action| {
            if (rest.len <= action.name.len and std.ascii.eqlIgnoreCase(rest, action.name[0..rest.len])) {
                const replacement = try std.fmt.allocPrint(arena, "!rb {s}", .{action.name});
                try out.append(arena, .{
                    .label = replacement,
                    .description = action.description,
                    .replacement = replacement,
                    .submit_on_enter = true,
                });
            }
        }
        return out.items;
    }
    if (query.len > "/animate".len and
        std.mem.eql(u8, query[0.."/animate".len], "/animate") and
        (query["/animate".len] == ' ' or query["/animate".len] == '\t'))
    {
        const rest = std.mem.trimStart(u8, query["/animate".len..], " \t");
        for (effects.kinds) |kind| {
            if (kind.hidden()) continue;
            const name = kind.name();
            if (rest.len <= name.len and std.ascii.eqlIgnoreCase(rest, name[0..rest.len])) {
                const replacement = try std.fmt.allocPrint(arena, "/animate {s}", .{name});
                try out.append(arena, .{
                    .label = replacement,
                    .description = kind.description(),
                    .replacement = replacement,
                    .submit_on_enter = true,
                });
            }
        }
        return out.items;
    }
    if (query.len > "/screensaver".len and
        std.mem.eql(u8, query[0.."/screensaver".len], "/screensaver") and
        (query["/screensaver".len] == ' ' or query["/screensaver".len] == '\t'))
    {
        const rest = std.mem.trimStart(u8, query["/screensaver".len..], " \t");
        for (effects.kinds) |kind| {
            if (kind.hidden()) continue;
            const name = kind.name();
            if (rest.len <= name.len and std.ascii.eqlIgnoreCase(rest, name[0..rest.len])) {
                const replacement = try std.fmt.allocPrint(arena, "/screensaver {s}", .{name});
                try out.append(arena, .{
                    .label = replacement,
                    .description = kind.description(),
                    .replacement = replacement,
                    .submit_on_enter = true,
                });
            }
        }
        return out.items;
    }
    if (query.len > "/plan".len and
        std.mem.eql(u8, query[0.."/plan".len], "/plan") and
        (query["/plan".len] == ' ' or query["/plan".len] == '\t'))
    {
        const rest = std.mem.trimStart(u8, query["/plan".len..], " \t");
        const actions = [_]struct { name: []const u8, description: []const u8 }{
            .{ .name = "off", .description = "leave Plan mode" },
            .{ .name = "clear", .description = "clear the durable execution todo" },
        };
        for (actions) |action| {
            if (rest.len <= action.name.len and std.ascii.eqlIgnoreCase(rest, action.name[0..rest.len])) {
                const replacement = try std.fmt.allocPrint(arena, "/plan {s}", .{action.name});
                try out.append(arena, .{
                    .label = replacement,
                    .description = action.description,
                    .replacement = replacement,
                    .submit_on_enter = true,
                });
            }
        }
        return out.items;
    }
    for (composer_commands) |command| {
        if (command.hidden and query.len <= 1) continue;
        if (query.len <= command.name.len and std.ascii.eqlIgnoreCase(query, command.name[0..query.len])) {
            try out.append(arena, .{
                .label = command.name,
                .usage = command.usage,
                .description = command.description,
                .replacement = command.name,
                .submit_on_enter = true,
            });
        }
    }
    if (query[0] == '/' and std.mem.eql(u8, app.view.cwd.items, app.view.skills_cwd)) {
        for (app.view.skills) |skill| {
            const name = try std.fmt.allocPrint(arena, "/{s}", .{skill.name});
            if (skillInvocation(name) == null) continue;
            if (query.len > name.len or !std.ascii.eqlIgnoreCase(query, name[0..query.len])) continue;
            const description = try arena.dupe(u8, skill.description);
            for (description) |*c| if (std.ascii.isWhitespace(c.*)) {
                c.* = ' ';
            };
            try out.append(arena, .{
                .label = name,
                .description = description,
                .replacement = try std.fmt.allocPrint(arena, "{s} ", .{name}),
                .submit_on_enter = false,
            });
        }
    }
    return out.items;
}

pub fn completeSuggestion(editor: *Editor, suggestion: CommandSuggestion, tab: bool) void {
    editor.clear();
    editor.insertSlice(suggestion.replacement);
    if (tab and suggestion.submit_on_enter) {
        for (composer_commands) |command| {
            if (std.mem.eql(u8, suggestion.replacement, command.name) and command.accepts_args) {
                editor.insertSlice(" ");
                break;
            }
        }
    }
}

/// Expand `/review <council> <question>` into the parent agent's turn input:
/// the named roster plus the council procedure, so invocation costs the user
/// one line. Caller frees.
pub fn buildReviewPrompt(gpa: std.mem.Allocator, council: *const OwnedCouncil, question: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "Convene the review council \"{s}\". Reviewers, in order:\n", .{council.name});
    for (council.models.items) |model| try out.print(gpa, "- {s}\n", .{model});
    try out.appendSlice(gpa,
        \\
        \\Load the `council` skill and follow its procedure with exactly this
        \\roster. If the skill is unavailable: write ONE self-contained review
        \\prompt (paths the read-only reviewers can open; paste diff hunks for
        \\anything uncommitted; require verdict, findings with file:line, and
        \\confidence), fan it out with Marlin's task_batch tool
        \\(mcp__marlin__task_batch on the marlin MCP server when running as a
        \\guest) in calls of at most eight tasks each — one task per reviewer,
        \\identical prompt, the model ids above, and Marlin's task tool
        \\(mcp__marlin__task) for a final one-reviewer remainder, max_rounds
        \\12 — then consolidate: agreements and disagreements attributed by
        \\model, false positives, and your recommendation. Report reviewers
        \\that fail.
        \\
        \\Question for the council:
    );
    try out.append(gpa, ' ');
    try out.appendSlice(gpa, question);
    return out.toOwnedSlice(gpa);
}

/// Composer text is a command when it starts with `/` or `!` — unless the
/// user typed a leading space, which means "send this verbatim" (the shell's
/// own history convention). That is the escape hatch for messages such as
/// `/usr/local/lib/foo.so is missing` or `!important`.
pub fn isCommandInput(text: []const u8) bool {
    if (text.len > 0 and (text[0] == ' ' or text[0] == '\t')) return false;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return trimmed.len > 0 and (trimmed[0] == '/' or trimmed[0] == '!');
}

/// Only single-bang shell escapes operate independently of the session daemon.
pub fn isLocalShellInput(text: []const u8) bool {
    if (!isCommandInput(text)) return false;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    const head = words.next() orelse return false;
    if (std.mem.eql(u8, head, "/split") or std.mem.eql(u8, head, "/vsplit")) {
        const arg = words.next() orelse return false;
        return arg[0] == '!' and !std.mem.startsWith(u8, arg, "!!");
    }
    if (head[0] != '!' or std.mem.startsWith(u8, head, "!!")) return false;
    if (head.len == 1 or std.mem.eql(u8, head, "!c")) return true;
    for (composer_commands) |command| if (std.mem.eql(u8, head, command.name)) return false;
    return true;
}

pub const SkillInvocation = struct { name: []const u8, arguments: []const u8 };

/// An unclaimed slash name is an explicit request to the active agent.
/// Built-ins win collisions; paths and punctuation are not skill names.
pub fn skillInvocation(text: []const u8) ?SkillInvocation {
    if (text.len < 2 or text[0] != '/') return null;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    const head = words.next() orelse return null;
    if (std.mem.eql(u8, head, "/q") or std.mem.eql(u8, head, "/lain") or std.mem.eql(u8, head, "/wired")) return null;
    for (composer_commands) |command| if (std.mem.eql(u8, head, command.name)) return null;
    const name = head[1..];
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0])) return null;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != ':' and c != '.') return null;
    return .{ .name = name, .arguments = std.mem.trimStart(u8, words.rest(), " \t\r\n") };
}

/// Leaving the client; sessions keep running in the daemon.
pub fn isQuitCommand(head: []const u8) bool {
    for ([_][]const u8{ "/quit", "/q", "/exit", "/detach" }) |name| {
        if (std.mem.eql(u8, head, name)) return true;
    }
    return false;
}

pub fn runCommand(self: *App, cmd: []const u8) void {
    var it = std.mem.tokenizeAny(u8, cmd, " \t\r\n");
    const head = it.next() orelse return;

    if (isQuitCommand(head)) {
        self.should_quit = true;
    } else if (std.mem.eql(u8, head, "/screenshot") or std.mem.eql(u8, head, "!ss")) {
        const arg = it.next();
        if (arg) |mode| if (!std.mem.eql(u8, mode, "slim")) return self.setNotice("usage: {s} [slim]", .{head});
        screenshot.request(self, if (arg != null) .slim else .full);
    } else if (std.mem.eql(u8, head, "/shutdown")) {
        const force = if (it.next()) |arg| std.mem.eql(u8, arg, "--force") else false;
        if (!force) {
            var busy: usize = 0;
            var shells: usize = if (self.remote_transport) 0 else self.local.catalog.len;
            for (self.sessions.items) |s| {
                if (s.state == .running or s.state == .awaiting_approval) busy += 1;
                if (s.shell_id != 0) shells += 1;
            }
            if (busy + shells > 0) {
                self.setNotice("{d} running session(s), {d} shell(s) would end — /shutdown --force to stop anyway", .{ busy, shells });
                return;
            }
        }
        self.stop_daemon = true;
        self.should_quit = true;
    } else if (std.mem.eql(u8, head, "/setup")) {
        self.requestSetup(false);
    } else if (std.mem.eql(u8, head, "/model")) {
        const m = it.rest();
        if (m.len == 0) {
            self.openPicker(.model);
            // Always ask the daemon for the current catalog (its remote list
            // is cached for 1h, while local/guest models like agy_models are
            // rebuilt fresh on each request).
            self.requestModelCatalog();
            return;
        }
        self.applyModel(m);
    } else if (std.mem.eql(u8, head, "/effort")) {
        const value = it.rest();
        if (value.len == 0) {
            self.pending_effort = null;
            self.openPicker(.effort);
            if (proto.guestBackend(self.view.model.items) == .codex and !self.catalog_loading)
                self.requestModelCatalog();
            return;
        }
        self.requestEffort(value);
    } else if (std.mem.eql(u8, head, "/profile") or std.mem.eql(u8, head, "/meditate")) {
        const shortcut = std.mem.eql(u8, head, "/meditate");
        if (!shortcut and std.mem.eql(u8, std.mem.trim(u8, it.rest(), " \t"), "model")) {
            self.openPicker(.meditation_model);
            self.requestModelCatalog();
            return;
        }
        if (shortcut and it.rest().len != 0) return self.setNotice("usage: /meditate", .{});
        self.conn.send(.{ .driver_profile = .{ .sid = self.view.sid, .args = if (shortcut) "reflect" else it.rest(), .ticket = self.view.profile_ticket } }) catch {
            self.setNotice("could not request profile", .{});
        };
    } else if (std.mem.eql(u8, head, "/split") or std.mem.eql(u8, head, "/vsplit")) {
        @import("pane_ui.zig").split(self, if (head[1] == 'v') .columns else .rows, it.rest()) catch |e| self.setNotice("split failed ({t})", .{e});
    } else if (std.mem.eql(u8, head, "/only") or std.mem.eql(u8, head, "/zoom")) {
        @import("pane_ui.zig").key(self, .{ .codepoint = head[1] });
    } else if (std.mem.eql(u8, head, "/workspace")) {
        const usage = "usage: /workspace save <name>, open <name> or off";
        const action = it.next() orelse return self.setNotice(usage, .{});
        const name = it.next() orelse "";
        if (it.next() != null or (std.mem.eql(u8, action, "off") != (name.len == 0))) return self.setNotice(usage, .{});
        const h = self.host orelse return;
        h.workspace.saved.command(self, action, name) catch |err| self.setNotice("workspace error ({t})", .{err});
    } else if (std.mem.eql(u8, head, "/go")) {
        self.navigator.open(self, it.rest()) catch self.setNotice("could not open navigator", .{});
    } else if (std.mem.eql(u8, head, "/host")) {
        const destination = it.next() orelse return self.setNotice("usage: /host <ssh-host|local>", .{});
        if (it.next() != null) return self.setNotice("usage: /host <ssh-host|local>", .{});
        const h = self.host orelse return;
        h.workspace.add(self, destination, true) catch |err| self.setNotice("could not connect ({t})", .{err});
    } else if (std.mem.eql(u8, head, "/search")) {
        var query = std.mem.trim(u8, it.rest(), " \t\r\n");
        self.openSearchPrompt(0);
        if (std.mem.eql(u8, query, "--all") or std.mem.startsWith(u8, query, "--all ")) {
            self.search.all_hosts = true;
            query = std.mem.trimStart(u8, query[5..], " \t");
        }
        if (query.len > 0) {
            self.picker_filter.appendSlice(self.gpa, query) catch {
                self.picker = null;
                self.setNotice("could not start search", .{});
                return;
            };
            self.submitSearch();
        }
    } else if (std.mem.eql(u8, head, "/runtime")) {
        const value = std.mem.trim(u8, it.rest(), " \t\r\n");
        if (value.len > 0 and !std.mem.eql(u8, value, "default")) {
            _ = config.parseDurationMs(value) catch {
                self.setNotice("usage: /runtime [12h|off|default] (durations use s, m, or h)", .{});
                return;
            };
        }
        self.conn.send(.{ .session_runtime = .{ .sid = self.view.sid, .value = if (value.len == 0) null else value } }) catch {
            self.setNotice("could not send runtime command", .{});
        };
    } else if (std.mem.eql(u8, head, "/autocompact")) {
        const value = std.mem.trim(u8, it.rest(), " \t\r\n");
        if (value.len > 0 and !std.mem.eql(u8, value, "default")) {
            _ = config.parseTokenCount(value) catch {
                self.setNotice("usage: /autocompact [300k|off|default] (at least 20k tokens)", .{});
                return;
            };
        }
        self.conn.send(.{ .session_autocompact = .{ .sid = self.view.sid, .value = if (value.len == 0) null else value } }) catch {
            self.setNotice("could not send autocompact command", .{});
        };
    } else if (std.mem.eql(u8, head, "/permissions")) {
        self.setPermissions(it.rest());
    } else if (std.mem.eql(u8, head, "/sandbox")) {
        self.toggleSandbox(it.rest());
    } else if (std.mem.eql(u8, head, "/network")) {
        self.networkCommand(it.rest());
    } else if (std.mem.eql(u8, head, "/mcp")) {
        const action = it.next();
        if (action == null) {
            self.conn.send(.{ .mcp_list = .{} }) catch {
                self.setNotice("could not request MCP status", .{});
            };
        } else if (std.mem.eql(u8, action.?, "restart")) {
            const name = it.next() orelse {
                self.setNotice("usage: /mcp restart <name>", .{});
                return;
            };
            if (it.next() != null) {
                self.setNotice("usage: /mcp restart <name>", .{});
                return;
            }
            self.conn.send(.{ .mcp_restart = .{ .name = name } }) catch {
                self.setNotice("could not restart MCP server", .{});
            };
        } else if (std.mem.eql(u8, action.?, "add")) {
            const name = it.next() orelse {
                self.setNotice("usage: /mcp add <name> <command> [args...]", .{});
                return;
            };
            var command: std.ArrayList([]const u8) = .empty;
            defer command.deinit(self.gpa);
            while (it.next()) |arg| command.append(self.gpa, arg) catch {
                self.setNotice("could not allocate MCP command", .{});
                return;
            };
            if (command.items.len == 0) {
                self.setNotice("usage: /mcp add <name> <command> [args...]", .{});
                return;
            }
            self.conn.send(.{ .mcp_add = .{ .name = name, .cmd = command.items } }) catch {
                self.setNotice("could not add MCP server", .{});
            };
        } else if (std.mem.eql(u8, action.?, "remove")) {
            const name = it.next() orelse {
                self.setNotice("usage: /mcp remove <name>", .{});
                return;
            };
            if (it.next() != null) {
                self.setNotice("usage: /mcp remove <name>", .{});
                return;
            }
            self.conn.send(.{ .mcp_remove = .{ .name = name } }) catch {
                self.setNotice("could not remove MCP server", .{});
            };
        } else if (std.mem.eql(u8, action.?, "login")) {
            const name = it.next() orelse {
                self.setNotice("usage: /mcp login <name> [callback-url]", .{});
                return;
            };
            const callback = it.next();
            if (it.next() != null) {
                self.setNotice("usage: /mcp login <name> [callback-url]", .{});
                return;
            }
            self.conn.send(.{ .mcp_login = .{ .name = name, .callback = callback } }) catch {
                self.setNotice("could not start MCP login", .{});
            };
        } else if (std.mem.eql(u8, action.?, "logout")) {
            const name = it.next() orelse {
                self.setNotice("usage: /mcp logout <name>", .{});
                return;
            };
            if (it.next() != null) {
                self.setNotice("usage: /mcp logout <name>", .{});
                return;
            }
            self.conn.send(.{ .mcp_logout = .{ .name = name } }) catch {
                self.setNotice("could not sign out of MCP server", .{});
            };
        } else if (std.mem.eql(u8, action.?, "reload") and it.next() == null) {
            self.conn.send(.{ .mcp_reload = .{} }) catch {
                self.setNotice("could not reload MCP config", .{});
            };
        } else if (std.mem.eql(u8, action.?, "token")) {
            self.mcpTokenCommand(&it);
        } else {
            self.setNotice("usage: /mcp [add <name> <command or https-url>|remove <name>|restart <name>|reload|login <name> [callback-url]|logout <name>|token]", .{});
        }
    } else if (std.mem.eql(u8, head, "/plugin")) {
        const plugin_command = @import("../core/plugin_command.zig");
        var args: [3][]const u8 = undefined;
        var count: usize = 0;
        while (it.next()) |arg| {
            if (count == args.len) {
                self.setNotice("usage: {s}", .{plugin_command.usage});
                return;
            }
            args[count] = arg;
            count += 1;
        }
        const command = plugin_command.parse(args[0..count]) orelse {
            self.setNotice("usage: {s}", .{plugin_command.usage});
            return;
        };
        self.conn.send(.{ .plugin = .{ .sid = self.view.sid, .command = command } }) catch {
            self.setNotice("could not send plugin command", .{});
            return;
        };
        self.setNotice("working on plugin command…", .{});
    } else if (std.mem.eql(u8, head, "/council")) {
        const action = it.next();
        if (action == null or std.mem.eql(u8, action.?, "list")) {
            if (self.councils.items.len > 0)
                self.openCouncilList()
            else
                self.council_list_pending = true;
            self.conn.send(.{ .council_list = .{} }) catch {
                self.council_list_pending = false;
                self.setNotice("could not request councils", .{});
            };
        } else if (std.mem.eql(u8, action.?, "new") or std.mem.eql(u8, action.?, "edit")) {
            const name = it.next() orelse {
                self.setNotice("usage: /council {s} <name>", .{action.?});
                return;
            };
            if (it.next() != null) {
                self.setNotice("usage: /council {s} <name>", .{action.?});
                return;
            }
            if (std.mem.eql(u8, action.?, "new") and self.councilByName(name) != null) {
                self.setNotice("council '{s}' already exists — use /council edit {s}", .{ name, name });
                return;
            }
            self.openCouncilPicker(name);
        } else if (std.mem.eql(u8, action.?, "set") or std.mem.eql(u8, action.?, "add")) {
            const name = it.next() orelse {
                self.setNotice("usage: /council set <name> <model...>", .{});
                return;
            };
            var models: std.ArrayList([]const u8) = .empty;
            defer models.deinit(self.gpa);
            while (it.next()) |model| models.append(self.gpa, model) catch return;
            if (models.items.len == 0) {
                self.setNotice("usage: /council set <name> <model...>", .{});
                return;
            }
            self.council_notice_pending = true;
            self.conn.send(.{ .council_set = .{ .name = name, .models = models.items } }) catch {
                self.setNotice("could not save council", .{});
            };
        } else if (std.mem.eql(u8, action.?, "remove") or std.mem.eql(u8, action.?, "delete")) {
            const name = it.next() orelse {
                self.setNotice("usage: /council remove <name>", .{});
                return;
            };
            self.council_notice_pending = true;
            self.conn.send(.{ .council_remove = .{ .name = name } }) catch {
                self.setNotice("could not remove council", .{});
            };
        } else if (it.next() == null) {
            self.showCouncilDetail(action.?);
        } else {
            self.setNotice("usage: /council [<name>|new <name>|edit <name>|remove <name>]", .{});
        }
    } else if (std.mem.eql(u8, head, "/plan")) {
        const arg = std.mem.trim(u8, it.rest(), " \t");
        if (std.mem.eql(u8, arg, "clear")) {
            if (self.view.state == .running or self.view.state == .awaiting_approval) {
                self.setNotice("cannot clear a plan mid-turn", .{});
                return;
            }
            self.conn.send(.{ .plan_clear = .{ .sid = self.view.sid } }) catch {
                self.setNotice("could not clear plan", .{});
            };
        } else if (std.mem.eql(u8, arg, "off")) {
            _ = self.setPlanMode(false);
        } else if (arg.len == 0) {
            _ = self.setPlanMode(true);
        } else if (self.setPlanMode(true)) {
            self.submitInput(arg);
        }
    } else if (std.mem.eql(u8, head, "/review")) {
        const name = it.next() orelse {
            self.setNotice("usage: /review <council> <question>", .{});
            return;
        };
        const question = std.mem.trim(u8, it.rest(), " \t");
        if (question.len == 0) {
            self.setNotice("usage: /review <council> <question>", .{});
            return;
        }
        const council = self.councilByName(name) orelse {
            if (self.councils.items.len == 0)
                self.setNotice("no councils configured — /council new <name>", .{})
            else
                self.setNotice("unknown council '{s}' — /council lists them", .{name});
            return;
        };
        if (proto.guestBackend(self.view.model.items) == .muse) {
            self.setNotice("councils are not available in Muse sessions yet (no marlin MCP bridge)", .{});
            return;
        }
        const expanded = buildReviewPrompt(self.gpa, council, question) catch {
            self.setNotice("could not compose review prompt", .{});
            return;
        };
        defer self.gpa.free(expanded);
        self.submitInput(expanded);
    } else if (std.mem.eql(u8, head, "/voice")) {
        const action = it.next();
        // Over --remote the daemon's machine holds voice (voice_host.zig).
        if (self.voiceOnDaemon()) {
            if (action == null) {
                if (self.voice_rt.enabled) self.requestRemoteVoice(.announce) else self.startVoiceSetup();
            } else if (std.mem.eql(u8, action.?, "setup")) {
                self.startVoiceSetup();
            } else if (std.mem.eql(u8, action.?, "off") or std.mem.eql(u8, action.?, "on")) {
                const on = std.mem.eql(u8, action.?, "on");
                self.voice_rt.remote_pending = if (on) .announce else .silent;
                self.conn.send(.{ .voice_set = .{ .enabled = on } }) catch return self.setNotice("voice: could not reach the daemon", .{});
                if (!on) self.setNotice("voice off on {s} — /voice on turns it back on", .{self.remoteVoiceHost()});
            } else if (std.mem.eql(u8, action.?, "mode")) {
                const which = it.next() orelse return self.setNotice("usage: /voice mode ptt|toggle", .{});
                self.voice_rt.remote_pending = .announce;
                self.conn.send(.{ .voice_set = .{ .mode = if (std.mem.eql(u8, which, "toggle")) "toggle" else "ptt" } }) catch
                    return self.setNotice("voice: could not reach the daemon", .{});
            } else {
                self.setNotice("usage: /voice [setup|mode ptt|toggle|off|on]", .{});
            }
            return;
        }
        if (action == null) {
            if (!self.voice_rt.enabled) self.startVoiceSetup() else self.voiceStatusNotice();
        } else if (std.mem.eql(u8, action.?, "setup")) {
            self.startVoiceSetup();
        } else if (std.mem.eql(u8, action.?, "off")) {
            if (self.voice_rt.setup) |st| {
                const environ = self.environ orelse return;
                config.setVoice(self.gpa, self.io, environ, false, st.engine.configName(), if (st.mode == .toggle) "toggle" else "ptt", st.model_path, st.stt_bin) catch {};
            }
            self.voice_rt.enabled = false;
            self.setNotice("voice off — /voice turns it back on", .{});
        } else if (std.mem.eql(u8, action.?, "on")) {
            if (self.voice_rt.setup) |st| {
                const environ = self.environ orelse return;
                config.setVoice(self.gpa, self.io, environ, true, st.engine.configName(), if (st.mode == .toggle) "toggle" else "ptt", st.model_path, st.stt_bin) catch {};
                self.voice_rt.enabled = true;
                self.voiceStatusNotice();
            } else self.startVoiceSetup();
        } else if (std.mem.eql(u8, action.?, "mode")) {
            const which = it.next() orelse {
                self.setNotice("usage: /voice mode ptt|toggle", .{});
                return;
            };
            const mode: voice.Mode = if (std.mem.eql(u8, which, "toggle")) .toggle else .ptt;
            if (self.voice_rt.setup) |*st| {
                st.mode = mode;
                const environ = self.environ orelse return;
                config.setVoice(self.gpa, self.io, environ, self.voice_rt.enabled, st.engine.configName(), if (mode == .toggle) "toggle" else "ptt", st.model_path, st.stt_bin) catch {};
                self.voiceStatusNotice();
            } else self.setNotice("voice is not set up — /voice setup first", .{});
        } else {
            self.setNotice("usage: /voice [setup|mode ptt|toggle|off|on]", .{});
        }
    } else if (std.mem.eql(u8, head, "/sessions")) {
        self.openPicker(.session);
    } else if (std.mem.eql(u8, head, "/web")) {
        const arg = std.mem.trim(u8, it.rest(), " \t");
        if (arg.len == 0) {
            self.openWeb();
        } else if (std.mem.eql(u8, arg, "enable") or std.mem.eql(u8, arg, "disable")) {
            const enabled = std.mem.eql(u8, arg, "enable");
            // Durable first (config.toml), then live (the daemon starts or
            // stops the companion now, no restart needed).
            if (self.environ) |environ| {
                config.setWebEnabled(self.gpa, self.io, environ, enabled) catch {
                    self.setNotice("could not update config.toml", .{});
                    return;
                };
            }
            self.conn.send(.{ .web_control = .{ .enabled = enabled } }) catch {
                self.setNotice("saved to config; daemon unreachable — applies on restart", .{});
                return;
            };
            if (enabled)
                self.setNotice("web companion enabled and saved — /web for status", .{})
            else
                self.setNotice("web companion disabled and saved", .{});
        } else if (std.mem.eql(u8, arg, "pair")) {
            self.pairPhone();
        } else if (std.mem.startsWith(u8, arg, "unpair")) {
            const id = std.fmt.parseInt(u32, std.mem.trim(u8, arg["unpair".len..], " \t#"), 10) catch {
                self.setNotice("usage: /web unpair <n> — numbers are listed in /web", .{});
                return;
            };
            if (!self.web_view) self.openWeb();
            self.conn.send(.{ .web_unpair = .{ .id = id } }) catch self.setNotice("cannot reach the daemon", .{});
        } else {
            self.setNotice("usage: /web [enable|disable|pair|unpair <n>]", .{});
        }
    } else if (std.mem.eql(u8, head, "/top")) {
        self.openTop();
    } else if (std.mem.eql(u8, head, "/new")) {
        self.newSession() catch {
            self.setNotice("could not create session", .{});
        };
    } else if (std.mem.eql(u8, head, "/reset")) {
        if (it.next() != null) {
            self.setNotice("usage: /reset", .{});
            return;
        }
        self.resetSessions();
    } else if (isCwdCommand(head)) {
        const cwd = std.mem.trim(u8, it.rest(), " \t");
        if (cwd.len == 0) {
            self.setNotice("usage: {s} <path>", .{head});
            return;
        }
        self.applyCwd(cwd);
    } else if (std.mem.eql(u8, head, "/rename")) {
        const title = std.mem.trim(u8, it.rest(), " \t");
        if (title.len == 0) {
            self.setNotice("usage: /rename <title>", .{});
            return;
        }
        self.conn.send(.{ .session_rename = .{ .sid = self.view.sid, .title = title } }) catch {
            self.setNotice("could not rename session", .{});
            return;
        };
        self.setNotice("renamed to {s}", .{title});
    } else if (std.mem.eql(u8, head, "/move")) {
        self.moveTab(it.next(), it.next(), it.next() != null);
    } else if (std.mem.eql(u8, head, "/group")) {
        if (it.next() != null) {
            self.setNotice("usage: /group", .{});
            return;
        }
        self.conn.send(.{ .session_group = .{} }) catch {
            self.setNotice("could not group tabs", .{});
            return;
        };
        self.setNotice("tabs grouped by project", .{});
    } else if (std.mem.eql(u8, head, "/archive")) {
        const arg = it.rest();
        if (arg.len == 0) {
            self.archiveCurrentSession();
        } else if (std.mem.eql(u8, arg, "children")) {
            self.archiveFinishedChildren();
        } else {
            self.setNotice("usage: /archive [children]", .{});
        }
    } else if (std.mem.eql(u8, head, "/attach")) {
        self.attachPath(it.rest());
    } else if (std.mem.eql(u8, head, "!")) {
        self.shellEscape(it.rest());
    } else if (std.mem.eql(u8, head, "!c")) {
        const command = std.mem.trim(u8, it.rest(), " \t");
        if (command.len == 0) self.copyLastReply() else self.local.run(self, command, true);
    } else if (std.mem.eql(u8, head, "!!c")) {
        const command = std.mem.trim(u8, it.rest(), " \t");
        if (command.len == 0) return self.setNotice("usage: !!c <command>", .{});
        shell_tab.openCommand(self, command, true);
    } else if (std.mem.eql(u8, head, "!co")) {
        self.copyLastToolOutput();
    } else if (std.mem.eql(u8, head, "/pause") or std.mem.eql(u8, head, "/resume")) {
        if (!self.pause_supported) {
            self.setNotice("pause/resume needs an updated daemon; rebuild both client and daemon", .{});
            return;
        }
        const pause = std.mem.eql(u8, head, "/pause");
        var all = false;
        var force = false;
        while (it.next()) |arg| {
            if (std.mem.eql(u8, arg, "all")) all = true else if (pause and std.mem.eql(u8, arg, "--force")) force = true else {
                self.setNotice("usage: /pause [all] [--force] or /resume [all]", .{});
                return;
            }
        }
        const sid = self.rootSessionId(self.view.sid);
        const msg: proto.ClientMsg = if (pause)
            .{ .session_pause = .{ .sid = sid, .all = all, .force = force } }
        else
            .{ .session_resume = .{ .sid = sid, .all = all } };
        self.conn.send(msg) catch {
            self.setNotice("could not send {s} request", .{head});
            return;
        };
        self.setNotice("{s} requested", .{if (pause) @as([]const u8, "pause") else "resume"});
    } else if (std.mem.eql(u8, head, "/reboot") or std.mem.eql(u8, head, "!rb") or std.mem.eql(u8, head, "!rbc")) {
        var rebuild: RebuildScope = if (std.mem.eql(u8, head, "!rbc"))
            .client
        else if (std.mem.eql(u8, head, "!rb"))
            .attached
        else
            .none;
        var force = false;
        while (it.next()) |arg| {
            if (std.mem.eql(u8, arg, "--force")) {
                force = true;
            } else if (!std.mem.eql(u8, head, "!rbc") and std.mem.eql(u8, arg, "--build")) {
                rebuild = .attached;
            } else if (std.mem.eql(u8, head, "!rb") and std.mem.eql(u8, arg, "client")) {
                rebuild = .client;
            } else if (std.mem.eql(u8, head, "!rb") and std.mem.eql(u8, arg, "both")) {
                rebuild = .both;
            } else {
                if (std.mem.eql(u8, head, "!rb"))
                    self.setNotice("usage: !rb [client|both] [--force]", .{})
                else if (std.mem.eql(u8, head, "!rbc"))
                    self.setNotice("usage: !rbc [--force]", .{})
                else
                    self.setNotice("usage: /reboot [--build] [--force]", .{});
                return;
            }
        }
        if (self.view.state == .awaiting_approval and !self.pause_supported and !force and rebuild != .client) {
            self.setNotice("approval pending — answer it, interrupt, or /reboot --force", .{});
            return;
        }
        if (self.view.state == .running and rebuild != .client) {
            self.setNotice("{s}", .{if (self.pause_supported) @as([]const u8, "reboot will suspend active work and resume it afterward") else "turn running — /reboot waits for it (interrupt first if you want force)"});
        }
        // A daemon that hands over moves this client across like any other,
        // so it stays open, unless its own binary is being rebuilt: a remote
        // daemon rebuilds its checkout itself; a local !rb rebuilds this
        // client too, which only a re-exec picks up.
        const remote_build = rebuild == .attached and self.remote_transport;
        if (self.conn.handover and (rebuild == .none or remote_build)) {
            self.conn.send(.{ .reboot = .{ .force = force, .suspend_sessions = true, .handover = true, .build = remote_build } }) catch {
                self.setNotice("could not send {s}", .{head});
                return;
            };
            self.setNotice("{s}", .{if (remote_build) @as([]const u8, "building Marlin…") else "restarting Marlin…"});
            return;
        }
        self.reboot_request = .{ .requested = true, .rebuild = rebuild, .force = force };
        self.should_quit = true;
    } else if (std.mem.eql(u8, head, "/compact")) {
        if (self.view.state == .running or self.view.state == .awaiting_approval) {
            self.setNotice("cannot compact mid-turn", .{});
            return;
        }
        const focus = std.mem.trim(u8, it.rest(), " \t");
        self.conn.send(.{ .session_compact = .{ .sid = self.view.sid, .instructions = focus } }) catch return;
        // Only Claude Code's /compact takes focus instructions.
        const takes_focus = proto.guestBackend(self.view.model.items) == .claude_code;
        if (focus.len > 0 and !takes_focus)
            self.setNotice("compacting… (focus instructions are only for Claude Code sessions)", .{})
        else
            self.setNotice("compacting…", .{});
    } else if (std.mem.eql(u8, head, "/diagnostics")) {
        if (it.next() != null) {
            self.setNotice("usage: /diagnostics", .{});
            return;
        }
        self.conn.send(.{ .diagnostics = .{ .sid = self.view.sid } }) catch {
            self.setNotice("could not request diagnostics", .{});
        };
    } else if (std.mem.eql(u8, head, "/animate")) {
        const name = it.next() orelse {
            self.setNotice("usage: /animate <" ++ effects.usage_list ++ ">", .{});
            return;
        };
        const kind = effects.Kind.parse(name) orelse {
            self.setNotice("unknown effect {s}", .{name});
            return;
        };
        const sky_arg = it.next();
        if (it.next() != null) {
            self.setNotice("usage: /animate <" ++ effects.usage_list ++ "> [hour|cycle]", .{});
            return;
        }
        if (!self.applySkyArg(kind, sky_arg)) return;
        self.startUiAnimation(kind);
    } else if (std.mem.eql(u8, head, "/screensaver") or std.mem.eql(u8, head, "!s")) {
        const selected = it.next();
        const kind = if (selected) |name| effects.Kind.parse(name) orelse {
            self.setNotice("unknown effect {s}", .{name});
            return;
        } else self.screensaver_kind;
        const sky_arg = it.next();
        if (it.next() != null) {
            self.setNotice("usage: /screensaver [" ++ effects.usage_list ++ "] [hour|cycle]", .{});
            return;
        }
        if (!self.applySkyArg(kind, sky_arg)) return;
        self.startScreensaver(kind);
    } else if (std.mem.eql(u8, head, "/lain") or std.mem.eql(u8, head, "/wired")) {
        self.startScreensaver(.wired);
    } else if (std.mem.eql(u8, head, "/otel")) {
        self.otelCommand(it.next(), it.rest());
    } else if (std.mem.eql(u8, head, "/config")) {
        const setting = it.next();
        const value = it.next();
        const extra = it.next();
        if (it.next() != null) {
            self.setNotice("too many /config arguments", .{});
            return;
        }
        self.configCommand(setting, value, extra);
    } else if (std.mem.eql(u8, head, "/help")) {
        // The status bar is one row; the catalog is not. Open the help
        // panel scrolled to its generated COMMANDS section instead.
        self.shortcut_help = true;
        self.help_scroll = shortcut_help_rows.len;
    } else if (std.mem.startsWith(u8, head, "!!")) {
        shell_tab.open(self, std.mem.trim(u8, cmd[2..], " \t"));
    } else if (head.len > 1 and head[0] == '!') {
        // `!ls -la` — every shell and vim accept the bang glued to the
        // command. The exact `!c`/`!co`/`!rb`/`!rbc` shortcuts matched above.
        self.shellEscape(cmd[1..]);
    } else if (skillInvocation(cmd) != null) {
        self.submitInput(cmd);
    } else {
        self.setNotice("unknown command {s} (try /help)", .{head});
    }
}

/// `/config` — durable UI preferences serialized by the daemon.
pub fn configCommand(self: *App, setting: ?[]const u8, value: ?[]const u8, extra: ?[]const u8) void {
    const name = setting orelse {
        var duration_buf: [32]u8 = undefined;
        self.setNotice("config · tabbar {s} · bell {s} · pacing {s} · brief {s} · screensaver {s} {s}", .{
            onOff(self.show_tab_bar),
            onOff(self.bell_enabled),
            onOff(self.stream_pacing),
            onOff(self.brief_replies),
            config.formatDuration(&duration_buf, self.screensaver_timeout_ms) catch "invalid",
            self.screensaver_kind.name(),
        });
        return;
    };
    if (std.mem.eql(u8, name, "screensaver")) {
        const raw = value orelse {
            self.setNotice("usage: /config screensaver <30s|10m|1h|off|effect> [effect]", .{});
            return;
        };
        var after_ms = self.screensaver_timeout_ms;
        var kind = self.screensaver_kind;
        if (effects.Kind.parse(raw)) |parsed| {
            if (extra != null) {
                self.setNotice("usage: /config screensaver <duration|effect> [effect]", .{});
                return;
            }
            if (!parsed.configurable()) {
                self.setNotice("{s} is manual-only; use /screensaver {s}", .{ parsed.name(), parsed.name() });
                return;
            }
            kind = parsed;
        } else {
            after_ms = config.parseDurationMs(raw) catch {
                self.setNotice("usage: /config screensaver <30s|10m|1h|off> [" ++ effects.configurable_usage_list ++ "]", .{});
                return;
            };
            if (extra) |effect_name| {
                kind = effects.Kind.parse(effect_name) orelse {
                    self.setNotice("unknown effect {s}", .{effect_name});
                    return;
                };
                if (!kind.configurable()) {
                    self.setNotice("{s} is manual-only; use /screensaver {s}", .{ kind.name(), kind.name() });
                    return;
                }
            }
        }
        const previous_timeout = self.screensaver_timeout_ms;
        const previous_kind = self.screensaver_kind;
        self.screensaver_timeout_ms = after_ms;
        self.screensaver_kind = kind;
        self.recordUserActivity();
        self.syncAnimationTicker();
        self.conn.send(.{ .ui_set_screensaver = .{
            .after_ms = after_ms,
            .effect = kind.name(),
        } }) catch |err| {
            self.screensaver_timeout_ms = previous_timeout;
            self.screensaver_kind = previous_kind;
            self.recordUserActivity();
            self.syncAnimationTicker();
            self.setNotice("screensaver setting not saved: {t}", .{err});
            return;
        };
        var duration_buf: [32]u8 = undefined;
        self.setNotice("screensaver {s} {s} (saving…)", .{
            config.formatDuration(&duration_buf, after_ms) catch "invalid",
            kind.name(),
        });
        return;
    }

    const Flag = enum { tabbar, bell, pacing, brief };
    const flag = std.meta.stringToEnum(Flag, name) orelse {
        self.setNotice("usage: /config <tabbar|bell|pacing|brief> [on|off] or /config screensaver <duration|effect> [effect]", .{});
        return;
    };
    const current = switch (flag) {
        .tabbar => self.show_tab_bar,
        .bell => self.bell_enabled,
        .pacing => self.stream_pacing,
        .brief => self.brief_replies,
    };
    const enable = if (value) |v| blk: {
        if (std.mem.eql(u8, v, "on") or std.mem.eql(u8, v, "true")) break :blk true;
        if (std.mem.eql(u8, v, "off") or std.mem.eql(u8, v, "false")) break :blk false;
        self.setNotice("usage: /config <tabbar|bell|pacing|brief> [on|off]", .{});
        return;
    } else !current;
    const msg: proto.ClientMsg = switch (flag) {
        .tabbar => msg: {
            self.show_tab_bar = enable;
            self.refresh_requested = true;
            break :msg .{ .ui_set_tab_bar = .{ .enabled = enable } };
        },
        .bell => msg: {
            self.bell_enabled = enable;
            break :msg .{ .ui_set_bell = .{ .enabled = enable } };
        },
        .pacing => msg: {
            self.setStreamPacing(enable);
            break :msg .{ .ui_set_stream_pacing = .{ .enabled = enable } };
        },
        .brief => msg: {
            self.brief_replies = enable;
            break :msg .{ .ui_set_brief_replies = .{ .enabled = enable } };
        },
    };
    self.conn.send(msg) catch |err| {
        self.setNotice("{s} {s} (not saved: {t})", .{ name, onOff(enable), err });
        return;
    };
    self.setNotice("{s} {s} (saving…)", .{ name, onOff(enable) });
}

const mcp_token_usage = "usage: /mcp token [new <name> [read|act|read,act]|revoke <id or name>]";

/// Tokens for Marlin's own MCP server (client/mcp_server.zig).
pub fn mcpTokenCommand(self: *App, it: anytype) void {
    const action = it.next() orelse "list";
    const sent = if (std.mem.eql(u8, action, "list") and it.next() == null)
        self.conn.send(.{ .mcp_token_list = .{} })
    else if (std.mem.eql(u8, action, "new")) blk: {
        const name = it.next() orelse {
            self.setNotice(mcp_token_usage, .{});
            return;
        };
        const scopes = it.next() orelse "read";
        if (it.next() != null) {
            self.setNotice(mcp_token_usage, .{});
            return;
        }
        break :blk self.conn.send(.{ .mcp_token_create = .{ .name = name, .scopes = scopes } });
    } else if (std.mem.eql(u8, action, "revoke")) blk: {
        const which = it.next() orelse {
            self.setNotice(mcp_token_usage, .{});
            return;
        };
        if (it.next() != null) {
            self.setNotice(mcp_token_usage, .{});
            return;
        }
        break :blk self.conn.send(.{ .mcp_token_revoke = .{ .which = which } });
    } else {
        self.setNotice(mcp_token_usage, .{});
        return;
    };
    sent catch self.setNotice("could not reach the daemon", .{});
}

/// A new token is shown in a note of this view only: the daemon keeps
/// just its hash, and nothing else ever shows it again.
pub fn showMcpTokenCreated(self: *App, created: anytype) void {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(self.gpa);
    text.print(self.gpa, "MCP token {d} \"{s}\" ({s}), shown once:\n\n{s}\n\nUse it as `Authorization: Bearer <token>` on the companion's /mcp.", .{ created.id, created.name, created.scopes, created.token }) catch return;
    self.pushBlock(.system_note, text.items, "mcp", .ok);
    self.setNotice("MCP token \"{s}\" made · copy it from the transcript", .{created.name});
}

pub fn showMcpTokens(self: *App, tokens: []const proto.McpTokenInfo) void {
    self.notice.clearRetainingCapacity();
    self.armNoticeExpiry(2 * notice_ttl_ms); // a list the user asked to read
    if (tokens.len == 0) {
        self.notice.appendSlice(self.gpa, "MCP tokens · none (/mcp token new <name>)") catch {};
        return;
    }
    self.notice.appendSlice(self.gpa, "MCP tokens · ") catch return;
    for (tokens, 0..) |token, i| {
        if (i > 0) self.notice.appendSlice(self.gpa, " · ") catch return;
        self.notice.print(self.gpa, "{d} {s} {s}", .{ token.id, token.name, token.scopes }) catch return;
    }
}

pub fn showMcpStatus(self: *App, servers: []const proto.McpServerInfo) void {
    self.notice.clearRetainingCapacity();
    self.armNoticeExpiry(2 * notice_ttl_ms); // a list the user asked to read
    if (servers.len == 0) {
        self.notice.appendSlice(self.gpa, "MCP · no servers configured") catch {};
        return;
    }
    self.notice.appendSlice(self.gpa, "MCP · ") catch return;
    for (servers, 0..) |server, i| {
        if (i > 0) self.notice.appendSlice(self.gpa, " · ") catch return;
        if (server.ready) {
            self.notice.print(self.gpa, "{s} ✓ {d} tools", .{ server.name, server.tool_count }) catch return;
        } else {
            const message = server.error_message orelse "unavailable";
            self.notice.print(self.gpa, "{s} ✗ {s}", .{ server.name, message[0..@min(message.len, 96)] }) catch return;
        }
    }
}

pub fn otelCommand(self: *App, action_arg: ?[]const u8, rest_arg: []const u8) void {
    const parsed = parseOtelCommand(action_arg, rest_arg) orelse {
        self.setNotice("usage: /otel [status|on|off|set <endpoint>|content on|content off]", .{});
        return;
    };
    switch (parsed) {
        .status => self.conn.send(.{ .otel_status = .{} }) catch {
            self.setNotice("could not request OTLP status", .{});
        },
        .on => self.conn.send(.{ .otel_enable = .{} }) catch {
            self.setNotice("could not resume OTLP export", .{});
        },
        .off => self.conn.send(.{ .otel_configure = .{} }) catch {
            self.setNotice("could not pause OTLP export", .{});
        },
        .content => |enabled| self.conn.send(.{ .otel_content = .{ .enabled = enabled } }) catch {
            self.setNotice("could not toggle OTLP content capture", .{});
        },
        .set => |endpoint| {
            self.otel_endpoint.clearRetainingCapacity();
            self.otel_endpoint.appendSlice(self.gpa, endpoint) catch {
                self.setNotice("could not start OTLP setup", .{});
                return;
            };
            self.view.editor.clear();
            self.otel_header_prompt = true;
            self.mode = .insert;
            self.setNotice("enter OTLP headers: name=value[,name=value] · Enter applies · Esc cancels", .{});
        },
    }
}

pub fn submitOtelHeaders(self: *App, headers: []const u8) void {
    if (!self.otel_header_prompt) return;
    self.otel_header_prompt = false;
    defer self.otel_endpoint.clearRetainingCapacity();
    self.conn.sendSensitive(.{ .otel_configure = .{
        .endpoint = self.otel_endpoint.items,
        .headers = headers,
    } }) catch {
        self.setNotice("could not configure OTLP export", .{});
        return;
    };
    self.setNotice("configuring OTLP export…", .{});
}

pub fn cancelOtelSetup(self: *App) void {
    self.view.editor.clearSensitive();
    self.otel_endpoint.clearRetainingCapacity();
    self.otel_header_prompt = false;
    self.setNotice("OTLP setup cancelled", .{});
}

pub fn networkCommand(self: *App, arg: []const u8) void {
    if (proto.isGuestModel(self.view.model.items)) {
        self.setNotice("dnsblock is Marlin's; guest-agent networking is not filtered here", .{});
        return;
    }
    if (arg.len == 0 or std.mem.eql(u8, arg, "status")) {
        if (!self.conn.network_filtering) {
            if (self.conn.network_configured) {
                self.setNotice("network filter unavailable — configured rules failed to load; networking is fail-open", .{});
            } else {
                self.setNotice("network filter off — no blocklist or deny rules configured", .{});
            }
            return;
        }
        const state = if (self.currentNetworkFiltering()) "on" else "off";
        self.setNotice("network filter {s} — {d} rules from {d} feeds; fetch enforced · shell literals screened", .{
            state,
            self.conn.network_rule_count,
            self.conn.network_feed_count,
        });
        return;
    }
    if (self.view.state == .running or self.view.state == .awaiting_approval) {
        self.setNotice("cannot toggle network filtering mid-turn", .{});
        return;
    }
    const target = if (std.mem.eql(u8, arg, "on"))
        true
    else if (std.mem.eql(u8, arg, "off"))
        false
    else {
        self.setNotice("usage: /network [on|off|status]", .{});
        return;
    };
    if (target and !self.conn.network_filtering) {
        if (self.conn.network_configured) {
            self.setNotice("network filter unavailable — configured rules failed to load; reboot after connectivity returns", .{});
        } else {
            self.setNotice("network filter off — add [network] blocklists or deny rules, then reboot", .{});
        }
        return;
    }
    self.conn.send(.{ .session_set_network_filtering = .{ .sid = self.view.sid, .enabled = target } }) catch return;
    self.setNotice("network filter {s} for this session", .{if (target) @as([]const u8, "on") else "off"});
}

/// Session mode changes apply immediately; saved project roots apply to
/// subsequent turns and do not change the session's approval mode.
pub fn setPermissions(self: *App, arg: []const u8) void {
    if (std.mem.eql(u8, arg, "list") or std.mem.eql(u8, arg, "clear") or
        std.mem.startsWith(u8, arg, "allow ") or std.mem.startsWith(u8, arg, "revoke "))
    {
        const action: proto.ProjectPermissionAction =
            if (std.mem.eql(u8, arg, "list")) .show else if (std.mem.eql(u8, arg, "clear")) .clear else if (std.mem.startsWith(u8, arg, "allow ")) .allow else .revoke;
        const raw_path = if (action == .allow or action == .revoke)
            std.mem.trim(u8, arg[if (action == .allow) @as(usize, 6) else 7..], " \t")
        else
            "";
        const path = if (raw_path.len >= 2 and (raw_path[0] == '\'' or raw_path[0] == '"') and raw_path[raw_path.len - 1] == raw_path[0]) raw_path[1 .. raw_path.len - 1] else raw_path;
        self.conn.send(.{ .project_permissions = .{ .sid = self.view.sid, .action = action, .path = path } }) catch return;
        return;
    }
    const full = if (std.mem.eql(u8, arg, "full"))
        true
    else if (std.mem.eql(u8, arg, "default"))
        false
    else if (arg.len == 0)
        !self.view.permissions_full
    else {
        self.setNotice("usage: /permissions [full|default|list|allow <path>|revoke <path>|clear]", .{});
        return;
    };
    const mode: []const u8 = if (full) "auto" else "default";
    self.conn.send(.{ .session_set_approvals = .{ .sid = self.view.sid, .approvals = mode } }) catch return;
    self.view.permissions_full = full;
    if (full) {
        self.setNotice("permissions: FULL ACCESS — nothing will ask for approval", .{});
    } else {
        self.setNotice("permissions: default — boundary-crossing tools ask again", .{});
    }
}

pub fn toggleSandbox(self: *App, arg: []const u8) void {
    if (proto.isGuestModel(self.view.model.items)) {
        self.setNotice("sandbox is Marlin's; guest agents use their own permissions", .{});
        return;
    }
    if (self.view.state == .running or self.view.state == .awaiting_approval) {
        self.setNotice("cannot toggle sandbox mid-turn", .{});
        return;
    }
    const target = if (arg.len == 0)
        !self.currentSandboxed()
    else if (std.mem.eql(u8, arg, "on"))
        true
    else if (std.mem.eql(u8, arg, "off"))
        false
    else {
        self.setNotice("usage: /sandbox [on|off]", .{});
        return;
    };
    if (target and !self.conn.sandbox_available) {
        self.setNotice("sandbox unavailable on this platform — per-call approvals retained", .{});
        return;
    }
    self.conn.send(.{ .session_set_sandbox = .{ .sid = self.view.sid, .enabled = target } }) catch return;
    if (target) {
        self.setNotice("sandbox on — workspace shell runs without prompts", .{});
    } else {
        self.setNotice("sandbox off — every shell call asks again", .{});
    }
}
