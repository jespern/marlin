//! Push-to-talk / toggle voice dictation UI and background workers for the
//! Marlin TUI (local and `--remote` daemon-side). Split out of tui.zig;
//! operates on `*tui.App` and is re-exposed on `App`.

const std = @import("std");
const Io = std.Io;
const vaxis = @import("vaxis");
const tui = @import("tui.zig");
const App = tui.App;
const Event = tui.Event;
const VoiceEvent = tui.VoiceEvent;
const config = @import("../core/config.zig");
const proto = @import("../core/proto.zig");
const voice = @import("../core/voice.zig");
const mic = @import("mic.zig");
const render = @import("render.zig");
const nowWallMs = render.nowWallMs;

pub const voice_engines = [_]voice.Engine{ .whisper_turbo, .whisper_base, .parakeet };
pub const voice_engine_items = [_][]const u8{
    voice.Engine.whisper_turbo.label(),
    voice.Engine.whisper_base.label(),
    voice.Engine.parakeet.label(),
};
pub const voice_mode_items = [_][]const u8{
    "push-to-talk · hold ctrl+space, release to transcribe",
    "toggle · press ctrl+space to start, press again to stop",
};

/// Transcription worker: waits out the recorder, runs the STT engine, and
/// posts the cleaned transcript (or a failure) back to the event loop.
const VoiceJob = struct {
    gpa: std.mem.Allocator,
    io: Io,
    loop: *vaxis.Loop(Event),
    recorder: ?std.process.Child,
    /// Native capture's audio (gpa-owned), written to wav_path first.
    pcm: ?[]u8 = null,
    wav_path: []u8,
    setup: voice.Setup,
    /// `--remote`: hand the recording back for the daemon's machine to
    /// transcribe instead of transcribing here.
    remote: bool = false,

    fn run(job: *VoiceJob) void {
        defer job.gpa.destroy(job);
        defer job.gpa.free(job.wav_path);
        job.transcribe() catch |err| {
            Io.Dir.cwd().deleteFile(job.io, job.wav_path) catch {};
            job.loop.postEvent(.{ .voice = .{ .stt_failed = @errorName(err) } }) catch {};
        };
    }

    fn transcribe(job: *VoiceJob) !void {
        if (job.recorder) |*recorder| _ = recorder.wait(job.io) catch {};
        if (job.pcm) |pcm| {
            defer job.gpa.free(pcm);
            job.pcm = null;
            try mic.writeWav(job.io, job.wav_path, pcm);
        }
        if (job.remote) {
            // 16 kHz mono wav is 32 KB a second: minutes fit the protocol.
            const audio = try Io.Dir.cwd().readFileAlloc(job.io, job.wav_path, job.gpa, .limited(proto.max_line_bytes / 2));
            Io.Dir.cwd().deleteFile(job.io, job.wav_path) catch {};
            job.loop.postEvent(.{ .voice = .{ .clip = audio } }) catch job.gpa.free(audio);
            return;
        }
        const out_dir = std.fs.path.dirname(job.wav_path) orelse ".";
        var arena_state = std.heap.ArenaAllocator.init(job.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const argv = try voice.sttArgv(arena, job.setup, job.wav_path, out_dir);
        const result = try std.process.run(arena, job.io, .{
            .argv = argv,
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(64 * 1024),
        });
        var text: []const u8 = result.stdout;
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
            // parakeet writes a sidecar txt instead of using stdout.
            const stem = std.fs.path.stem(job.wav_path);
            const sidecar = try std.fs.path.join(arena, &.{ out_dir, try std.fmt.allocPrint(arena, "{s}.txt", .{stem}) });
            text = Io.Dir.cwd().readFileAlloc(job.io, sidecar, arena, .limited(1 << 20)) catch "";
            Io.Dir.cwd().deleteFile(job.io, sidecar) catch {};
        }
        Io.Dir.cwd().deleteFile(job.io, job.wav_path) catch {};
        const exited_ok = result.term == .exited and result.term.exited == 0;
        const cleaned = try voice.cleanTranscript(job.gpa, text);
        if (!exited_ok and cleaned.len == 0) {
            job.gpa.free(cleaned);
            return error.TranscriberFailed;
        }
        job.loop.postEvent(.{ .voice = .{ .transcript = cleaned } }) catch job.gpa.free(cleaned);
    }
};

/// Fire-and-forget page-cache prewarm, spawned when recording starts so
/// the model is hot by the time the user stops talking.
const VoicePrewarmJob = struct {
    gpa: std.mem.Allocator,
    io: Io,
    path: []u8,

    fn run(job: *VoicePrewarmJob) void {
        voice.prewarmModel(job.gpa, job.io, job.path);
        job.gpa.free(job.path);
        job.gpa.destroy(job);
    }
};

/// Model download worker for /voice setup.
const VoiceDownloadJob = struct {
    gpa: std.mem.Allocator,
    io: Io,
    loop: *vaxis.Loop(Event),
    url: []const u8,
    dest: []u8,
    progress: *voice.DownloadProgress,

    fn run(job: *VoiceDownloadJob) void {
        defer job.gpa.destroy(job);
        voice.download(job.gpa, job.io, job.url, job.dest, job.progress) catch |err| {
            job.loop.postEvent(.{ .voice = .{ .download_failed = @errorName(err) } }) catch {};
            return;
        };
        job.loop.postEvent(.{ .voice = .download_done }) catch {};
    }
};

/// Everything /voice owns at runtime. Dormant (all defaults) until either
/// config enables it at startup or /voice setup finishes.
pub const VoiceRt = struct {
    enabled: bool = false,
    setup: ?voice.Setup = null, // strings gpa-owned
    ffmpeg: ?[]u8 = null,
    phase: enum { idle, recording, transcribing } = .idle,
    recorder: ?std.process.Child = null,
    /// macOS: the in-process recorder.
    mic: ?*mic.Recorder = null,
    /// Audio is arriving (native capture reports it; ffmpeg cannot).
    listening: bool = false,
    wav_path: ?[]u8 = null,
    /// Terminal reports key releases (kitty): push-to-talk possible.
    kitty_release: bool = false,
    // -- wizard state (live only during /voice setup) --
    wiz_engine: ?voice.Engine = null,
    wiz_mode: ?voice.Mode = null,
    wiz_stt_bin: ?[]u8 = null,
    wiz_model_dest: ?[]u8 = null,
    download: ?*voice.DownloadProgress = null,
    download_thread: ?std.Thread = null,
    rate_bytes: u64 = 0,
    rate_at_ms: i64 = 0,
    rate_bps: u64 = 0,
    /// Last page-cache prewarm; refreshed at most once a minute.
    prewarm_at_ms: i64 = 0,
    /// When the live capture began — drives the status bar's elapsed counter.
    record_started_ms: i64 = 0,
    /// The session dictation started in: its transcript goes to that draft,
    /// even if another tab is focused when it lands.
    target_sid: u64 = 0,
    // -- `--remote`: the daemon's machine sets up and transcribes --
    remote_host: std.ArrayList(u8) = .empty,
    remote_available: std.EnumArray(voice.Engine, bool) = .initFill(false),
    remote_ffmpeg: bool = false,
    /// What the next voice_status_result answers.
    remote_pending: enum { silent, announce, setup, ready } = .silent,
    /// A setup (model download) runs on the daemon's machine.
    remote_setup_running: bool = false,
    /// The clip being transcribed there.
    remote_request: u64 = 0,

    pub fn freeSetup(self: *VoiceRt, gpa: std.mem.Allocator) void {
        if (self.setup) |st| {
            gpa.free(st.model_path);
            gpa.free(st.stt_bin);
        }
        self.setup = null;
    }

    pub fn deinit(self: *VoiceRt, gpa: std.mem.Allocator) void {
        self.freeSetup(gpa);
        self.remote_host.deinit(gpa);
        if (self.mic) |recorder| {
            recorder.abort();
            gpa.destroy(recorder);
        }
        if (self.ffmpeg) |f| gpa.free(f);
        if (self.wav_path) |w| gpa.free(w);
        if (self.wiz_stt_bin) |b| gpa.free(b);
        if (self.wiz_model_dest) |d| gpa.free(d);
        if (self.download) |pr| {
            pr.cancel.store(true, .release);
            if (self.download_thread) |t| t.join();
            gpa.destroy(pr);
        }
    }
};

/// Resolve [voice] config into a runnable runtime, silently: a broken
/// or absent setup leaves voice dormant with zero noise — dependencies
/// are only ever mentioned inside /voice itself.
pub fn initVoiceFromConfig(self: *App) void {
    const cfg = self.cfg;
    if (!cfg.voice_enabled) return;
    const engine = voice.Engine.parse(cfg.voice_engine) orelse return;
    if (cfg.voice_stt_bin.len == 0) return;
    const environ = self.environ orelse return;
    // macOS records natively; elsewhere ffmpeg is the microphone.
    const ffmpeg = voice.findBinary(self.gpa, self.io, environ, &.{"ffmpeg"}) catch null;
    if (ffmpeg == null and !mic.native) return;
    const model = self.gpa.dupe(u8, cfg.voice_model) catch {
        if (ffmpeg) |f| self.gpa.free(f);
        return;
    };
    const bin = self.gpa.dupe(u8, cfg.voice_stt_bin) catch {
        if (ffmpeg) |f| self.gpa.free(f);
        self.gpa.free(model);
        return;
    };
    self.voice_rt.ffmpeg = ffmpeg;
    self.voice_rt.setup = .{
        .engine = engine,
        .mode = if (std.mem.eql(u8, cfg.voice_mode, "toggle")) .toggle else .ptt,
        .model_path = model,
        .stt_bin = bin,
    };
    self.voice_rt.enabled = true;
}

/// Over --remote the daemon's machine holds dictation, when its daemon
/// knows how. An older one leaves this client doing voice itself, from
/// its own [voice], as before remote voice existed: never silently off.
pub fn voiceOnDaemon(self: *const App) bool {
    return self.remote_transport and self.conn.remote_voice;
}

pub fn voiceStatusNotice(self: *App) void {
    const rt = &self.voice_rt;
    if (!rt.enabled or rt.setup == null) {
        if (self.voiceOnDaemon())
            self.setNotice("voice is not set up on {s} — /voice setup walks through it", .{self.remoteVoiceHost()})
        else
            self.setNotice("voice is not set up — /voice setup walks through it (local, offline)", .{});
        return;
    }
    const st = rt.setup.?;
    self.setNotice("voice · {s}{s}{s} · {s} · ctrl+space{s} · /voice [setup|mode ptt|toggle|off]", .{
        st.engine.configName(),
        if (self.voiceOnDaemon()) @as([]const u8, " on ") else "",
        if (self.voiceOnDaemon()) self.remoteVoiceHost() else "",
        if (st.mode == .ptt) "push-to-talk" else "toggle",
        if (st.mode == .ptt and !rt.kitty_release) " (terminal lacks key-release: acting as toggle)" else "",
    });
}

pub fn startVoiceSetup(self: *App) void {
    const environ = self.environ orelse return;
    // The only place dependencies are ever mentioned. macOS records
    // natively, so only other platforms need ffmpeg for the microphone.
    const ffmpeg = voice.findBinary(self.gpa, self.io, environ, &.{"ffmpeg"}) catch null;
    if (ffmpeg == null and !mic.native) {
        self.setNotice("voice needs ffmpeg for the microphone — install it (e.g. `apt install ffmpeg`), then /voice setup again", .{});
        return;
    }
    if (self.voice_rt.ffmpeg) |old| self.gpa.free(old);
    self.voice_rt.ffmpeg = ffmpeg;
    self.voice_rt.wiz_engine = null;
    self.voice_rt.wiz_mode = null;
    // Over --remote the engines are the daemon's machine's: ask first.
    if (self.voiceOnDaemon()) return self.requestRemoteVoice(.setup);
    self.openPicker(.voice_engine);
}

/// Over `--remote` the daemon's machine has the session, the phone, and
/// the engine: it sets voice up and transcribes (daemon/voice_host.zig).
/// This machine only records.
pub fn remoteVoiceHost(self: *const App) []const u8 {
    return if (self.voice_rt.remote_host.items.len > 0) self.voice_rt.remote_host.items else "the daemon's machine";
}

/// Ask the daemon's machine what voice it has; `pending` says what the
/// answer is for (silent: just learn whether dictation works).
pub fn requestRemoteVoice(self: *App, pending: @FieldType(VoiceRt, "remote_pending")) void {
    if (!self.conn.remote_voice) {
        if (pending != .silent) self.setNotice("voice: the daemon on the other machine predates remote voice — !rb it, then /voice setup", .{});
        return;
    }
    self.voice_rt.remote_pending = pending;
    self.conn.send(.{ .voice_status = .{} }) catch self.setNotice("voice: could not reach the daemon", .{});
}

pub fn applyRemoteVoiceStatus(self: *App, status: proto.VoiceStatus) void {
    const rt = &self.voice_rt;
    rt.remote_host.clearRetainingCapacity();
    rt.remote_host.appendSlice(self.gpa, status.host) catch {};
    rt.remote_ffmpeg = status.ffmpeg;
    rt.remote_available = .initFill(false);
    for (status.engines) |info| if (voice.Engine.parse(info.name)) |engine| rt.remote_available.set(engine, info.available);
    rt.freeSetup(self.gpa);
    rt.enabled = false;
    if (status.enabled) if (voice.Engine.parse(status.engine)) |engine| {
        const model = self.gpa.dupe(u8, "") catch return;
        const bin = self.gpa.dupe(u8, "") catch return;
        rt.setup = .{ .engine = engine, .mode = if (std.mem.eql(u8, status.mode, "toggle")) .toggle else .ptt, .model_path = model, .stt_bin = bin };
        rt.enabled = true;
        if (rt.ffmpeg == null) if (self.environ) |environ| {
            rt.ffmpeg = voice.findBinary(self.gpa, self.io, environ, &.{"ffmpeg"}) catch null;
        };
    };
    const pending = rt.remote_pending;
    rt.remote_pending = .silent;
    switch (pending) {
        .silent => {},
        .announce => self.voiceStatusNotice(),
        .setup => self.openPicker(.voice_engine),
        .ready => self.setNotice("voice ready on {s} · {s} ctrl+space to dictate into the composer", .{
            self.remoteVoiceHost(),
            if (rt.setup != null and rt.setup.?.mode == .ptt and rt.kitty_release) @as([]const u8, "hold") else "press",
        }),
    }
}

pub fn remoteVoiceProgress(self: *App, done: u64, total: u64) void {
    var bar: [24]u8 = undefined;
    const filled = if (total > 0) @min(bar.len, done * bar.len / total) else 0;
    for (0..bar.len) |i| bar[i] = if (i < filled) '#' else '-';
    if (total > 0)
        self.setNotice("voice model on {s}  [{s}] {d}% · {d}/{d} MB · esc cancels", .{ self.remoteVoiceHost(), bar[0..], done * 100 / total, done >> 20, total >> 20 })
    else
        self.setNotice("voice model on {s}  [{s}] {d} MB · esc cancels", .{ self.remoteVoiceHost(), bar[0..], done >> 20 });
}

pub fn remoteVoiceSetupDone(self: *App, ok: bool, msg: []const u8) void {
    self.voice_rt.remote_setup_running = false;
    self.voice_rt.wiz_engine = null;
    self.voice_rt.wiz_mode = null;
    if (ok) self.requestRemoteVoice(.ready) else self.setNotice("voice: {s}", .{msg});
}

/// The daemon's machine transcribed the clip sent for `request_id`.
pub fn remoteVoiceTranscript(self: *App, request_id: u64, text: []const u8, err: []const u8) void {
    const rt = &self.voice_rt;
    if (rt.phase != .transcribing or request_id != rt.remote_request) return;
    rt.phase = .idle;
    self.syncAnimationTicker();
    if (err.len > 0) return self.setNotice("voice: {s}", .{err});
    self.insertVoiceTranscript(text);
}

/// A transcript goes to the draft of the session dictation started in,
/// also when another tab is focused by the time it lands.
pub fn insertVoiceTranscript(self: *App, text: []const u8) void {
    if (text.len == 0) {
        self.setNotice("voice: heard nothing", .{});
        return;
    }
    const target = self.voice_rt.target_sid;
    if (target != 0 and target != self.view.sid) if (self.saved_views.get(target)) |view| {
        if (!view.editor.isEmpty()) view.editor.insertSlice(" ");
        view.editor.insertSlice(text);
        self.setNotice("voice: {d} chars added to the draft of the tab you dictated in", .{text.len});
        return;
    };
    if (!self.view.editor.isEmpty()) self.view.editor.insertSlice(" ");
    self.view.editor.insertSlice(text);
    self.mode = .insert;
    self.setNotice("voice: {d} chars — review, then enter", .{text.len});
}

pub fn voiceWizardEngineChosen(self: *App, item: []const u8) void {
    const environ = self.environ orelse return;
    var chosen: ?voice.Engine = null;
    for (voice_engine_items, 0..) |label, i| {
        if (std.mem.eql(u8, label, item)) chosen = voice_engines[i];
    }
    const engine = chosen orelse return;
    if (self.remote_transport) {
        const host = self.remoteVoiceHost();
        if (!self.voice_rt.remote_ffmpeg)
            return self.setNotice("voice needs ffmpeg on {s} to read the clips — `brew install ffmpeg` there, then /voice setup again", .{host});
        if (!self.voice_rt.remote_available.get(engine))
            return self.setNotice("voice: {s} needs `{s}` on {s} — install it there, then /voice setup again", .{ engine.configName(), engine.installHint(), host });
        self.voice_rt.wiz_engine = engine;
        self.openPicker(.voice_mode);
        return;
    }
    const bin = (voice.findBinary(self.gpa, self.io, environ, engine.binaryCandidates()) catch null) orelse {
        self.setNotice("voice: {s} needs `{s}` — install it, then /voice setup again", .{
            engine.configName(), engine.installHint(),
        });
        return;
    };
    if (self.voice_rt.wiz_stt_bin) |old| self.gpa.free(old);
    self.voice_rt.wiz_stt_bin = bin;
    self.voice_rt.wiz_engine = engine;
    self.openPicker(.voice_mode);
}

pub fn voiceWizardModeChosen(self: *App, item: []const u8) void {
    const rt = &self.voice_rt;
    const engine = rt.wiz_engine orelse return;
    rt.wiz_mode = if (std.mem.startsWith(u8, item, "toggle")) .toggle else .ptt;
    if (rt.wiz_mode == .ptt and !rt.kitty_release)
        self.setNotice("this terminal doesn't report key releases — ctrl+space will act as a toggle here", .{});
    if (self.remote_transport) {
        self.conn.send(.{ .voice_setup = .{ .engine = engine.configName(), .mode = if (rt.wiz_mode == .toggle) "toggle" else "ptt" } }) catch
            return self.setNotice("voice: could not reach the daemon", .{});
        rt.remote_setup_running = true;
        self.setNotice("voice: setting up {s} on {s}…", .{ engine.configName(), self.remoteVoiceHost() });
        return;
    }

    if (engine.modelUrl() == null) {
        self.finishVoiceSetup("");
        return;
    }
    const environ = self.environ orelse return;
    const dir = voice.modelsDir(self.gpa, environ) catch return;
    defer self.gpa.free(dir);
    const dest = std.fs.path.join(self.gpa, &.{ dir, engine.modelFileName().? }) catch return;
    if (Io.Dir.cwd().statFile(self.io, dest, .{})) |_| {
        defer self.gpa.free(dest);
        self.finishVoiceSetup(dest);
        return;
    } else |_| {}

    // Model download with live progress (rendered from voiceTick).
    const progress = self.gpa.create(voice.DownloadProgress) catch {
        self.gpa.free(dest);
        return;
    };
    progress.* = .{};
    const job = self.gpa.create(VoiceDownloadJob) catch {
        self.gpa.destroy(progress);
        self.gpa.free(dest);
        return;
    };
    job.* = .{
        .gpa = self.gpa,
        .io = self.io,
        .loop = self.loop orelse return,
        .url = engine.modelUrl().?,
        .dest = dest,
        .progress = progress,
    };
    if (rt.wiz_model_dest) |old| self.gpa.free(old);
    rt.wiz_model_dest = self.gpa.dupe(u8, dest) catch null;
    rt.download = progress;
    rt.rate_bytes = 0;
    rt.rate_at_ms = 0;
    rt.rate_bps = 0;
    rt.download_thread = std.Thread.spawn(.{}, VoiceDownloadJob.run, .{job}) catch {
        self.gpa.destroy(progress);
        rt.download = null;
        self.setNotice("voice: could not start the model download", .{});
        return;
    };
    self.syncAnimationTicker();
    self.setNotice("voice: downloading {s}…", .{engine.modelFileName().?});
}

pub fn finishVoiceSetup(self: *App, model_path: []const u8) void {
    const rt = &self.voice_rt;
    const engine = rt.wiz_engine orelse return;
    const mode = rt.wiz_mode orelse .ptt;
    const environ = self.environ orelse return;
    const bin = rt.wiz_stt_bin orelse return;

    config.setVoice(
        self.gpa,
        self.io,
        environ,
        true,
        engine.configName(),
        if (mode == .toggle) "toggle" else "ptt",
        model_path,
        bin,
    ) catch {
        self.setNotice("voice: could not persist [voice] to config.toml", .{});
        return;
    };

    rt.freeSetup(self.gpa);
    const model = self.gpa.dupe(u8, model_path) catch return;
    const bin_copy = self.gpa.dupe(u8, bin) catch {
        self.gpa.free(model);
        return;
    };
    rt.setup = .{ .engine = engine, .mode = mode, .model_path = model, .stt_bin = bin_copy };
    rt.enabled = true;
    rt.wiz_engine = null;
    rt.wiz_mode = null;
    self.setNotice("voice ready · {s} ctrl+space to dictate into the composer", .{
        if (mode == .ptt and rt.kitty_release) "hold" else "press",
    });
}

/// Download progress → status notice, driven by animation ticks. A
/// dedicated modal would be prettier; the status line is honest and
/// already everywhere.
pub fn voiceTick(self: *App) void {
    const rt = &self.voice_rt;
    const progress = rt.download orelse return;
    const done = progress.done.load(.acquire);
    const total = progress.total.load(.acquire);
    const now = nowWallMs(self.io);
    if (rt.rate_at_ms == 0) {
        rt.rate_at_ms = now;
        rt.rate_bytes = done;
    } else if (now - rt.rate_at_ms >= 1000) {
        rt.rate_bps = (done -| rt.rate_bytes) * 1000 / @as(u64, @intCast(now - rt.rate_at_ms));
        rt.rate_at_ms = now;
        rt.rate_bytes = done;
    }
    var bar: [24]u8 = undefined;
    const cells = bar.len;
    const filled = if (total > 0) @min(cells, done * cells / total) else 0;
    for (0..cells) |i| bar[i] = if (i < filled) '#' else '-';
    if (total > 0) {
        self.setNotice("voice model  [{s}] {d}% · {d}/{d} MB · {d:.1} MB/s · esc cancels", .{
            bar[0..],                                                 done * 100 / total, done >> 20, total >> 20,
            @as(f64, @floatFromInt(rt.rate_bps)) / (1024.0 * 1024.0),
        });
    } else {
        self.setNotice("voice model  [{s}] {d} MB · esc cancels", .{ bar[0..], done >> 20 });
    }
}

pub fn voiceDownloadFinished(self: *App, failure: ?[]const u8) void {
    const rt = &self.voice_rt;
    if (rt.download_thread) |t| t.join();
    rt.download_thread = null;
    if (rt.download) |pr| self.gpa.destroy(pr);
    rt.download = null;
    self.syncAnimationTicker();
    if (failure) |name| {
        self.setNotice("voice: model download failed ({s}) — /voice setup resumes it", .{name});
        return;
    }
    const dest = rt.wiz_model_dest orelse return;
    self.finishVoiceSetup(dest);
}

pub fn voiceCancelDownload(self: *App) void {
    const rt = &self.voice_rt;
    if (rt.remote_setup_running) {
        self.conn.send(.{ .voice_setup_cancel = .{} }) catch {};
        return;
    }
    const progress = rt.download orelse return;
    progress.cancel.store(true, .release);
    // The worker notices and posts download_failed(Cancelled); the .part
    // file stays for the next /voice setup to resume.
}

pub fn startVoiceRecording(self: *App) void {
    const rt = &self.voice_rt;
    if (rt.phase != .idle or !rt.enabled) return;
    const setup = rt.setup orelse return;
    _ = setup;
    if (!mic.native and rt.ffmpeg == null) {
        self.setNotice("voice needs ffmpeg on this machine for the microphone", .{});
        return;
    }
    rt.target_sid = self.view.sid;
    var nonce: [4]u8 = undefined;
    self.io.random(&nonce);
    const tmp = (self.environ orelse return).get("TMPDIR") orelse "/tmp";
    const wav = std.fmt.allocPrint(self.gpa, "{s}/marlin-voice-{x}.wav", .{
        std.mem.trimEnd(u8, tmp, "/"), std.mem.readInt(u32, &nonce, .little),
    }) catch return;
    if (mic.native) {
        const recorder = self.gpa.create(mic.Recorder) catch {
            self.gpa.free(wav);
            return;
        };
        recorder.* = .{ .gpa = self.gpa, .io = self.io };
        const notify: ?mic.OnListening = if (self.loop) |loop| .{ .ctx = loop, .func = postVoiceListening } else null;
        recorder.start(notify) catch {
            self.gpa.destroy(recorder);
            self.gpa.free(wav);
            self.setNotice("voice: could not open the microphone (permission for this terminal?)", .{});
            return;
        };
        rt.mic = recorder;
        rt.listening = false;
    } else {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const argv = voice.recordArgv(arena_state.allocator(), rt.ffmpeg.?, wav) catch {
            self.gpa.free(wav);
            return;
        };
        const child = std.process.spawn(self.io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = 0,
        }) catch {
            self.gpa.free(wav);
            self.setNotice("voice: could not start recording (microphone permission?)", .{});
            return;
        };
        rt.recorder = child;
        // ffmpeg gives no signal when capture begins.
        rt.listening = true;
    }
    rt.wav_path = wav;
    rt.phase = .recording;
    rt.record_started_ms = nowWallMs(self.io);
    // Keep ticks flowing so the status bar's elapsed counter is live.
    self.syncAnimationTicker();
    self.prewarmVoiceModel();
    if (rt.listening) voiceListeningNotice(self) else self.setNotice("○ opening mic…", .{});
}

fn voiceListeningNotice(self: *App) void {
    const rt = &self.voice_rt;
    self.setNotice("● recording — {s}", .{if (rt.setup.?.mode == .ptt and rt.kitty_release) "release to transcribe" else "ctrl+space to stop"});
}

/// From the audio thread: the first audio arrived.
fn postVoiceListening(ctx: *anyopaque) void {
    const loop: *vaxis.Loop(Event) = @ptrCast(@alignCast(ctx));
    loop.postEvent(.{ .voice = .listening }) catch {};
}

/// While the user is talking, pull the model through the page cache so
/// the transcriber starts hot. Rate-limited: a cached re-read is cheap
/// but not free, and one warm pass a minute keeps residency fresh.
pub fn prewarmVoiceModel(self: *App) void {
    const rt = &self.voice_rt;
    const setup = rt.setup orelse return;
    if (setup.model_path.len == 0) return;
    const now = nowWallMs(self.io);
    if (rt.prewarm_at_ms != 0 and now - rt.prewarm_at_ms < 60_000) return;
    rt.prewarm_at_ms = now;
    const job = self.gpa.create(VoicePrewarmJob) catch return;
    const path = self.gpa.dupe(u8, setup.model_path) catch {
        self.gpa.destroy(job);
        return;
    };
    job.* = .{ .gpa = self.gpa, .io = self.io, .path = path };
    const thread = std.Thread.spawn(.{}, VoicePrewarmJob.run, .{job}) catch {
        self.gpa.free(path);
        self.gpa.destroy(job);
        return;
    };
    thread.detach();
}

pub fn stopVoiceRecording(self: *App) void {
    const rt = &self.voice_rt;
    if (rt.phase != .recording) return;
    const setup = rt.setup orelse return;
    // SIGINT lets ffmpeg finalize the wav header.
    if (rt.recorder) |recorder| {
        if (recorder.id) |pid| std.posix.kill(pid, std.posix.SIG.INT) catch {};
    }
    var pcm: ?[]u8 = null;
    if (rt.mic) |recorder| {
        pcm = recorder.stop() catch null;
        self.gpa.destroy(recorder);
        rt.mic = null;
    }
    const job = self.gpa.create(VoiceJob) catch return;
    job.* = .{
        .gpa = self.gpa,
        .io = self.io,
        .loop = self.loop orelse return,
        .recorder = rt.recorder,
        .pcm = pcm,
        .wav_path = rt.wav_path.?,
        .setup = setup,
        .remote = self.voiceOnDaemon(),
    };
    rt.recorder = null;
    rt.wav_path = null;
    rt.phase = .transcribing;
    self.setNotice("… transcribing", .{});
    const thread = std.Thread.spawn(.{}, VoiceJob.run, .{job}) catch {
        self.gpa.destroy(job);
        rt.phase = .idle;
        self.syncAnimationTicker();
        return;
    };
    thread.detach();
}

pub fn abortVoiceRecording(self: *App) void {
    const rt = &self.voice_rt;
    if (rt.phase != .recording) return;
    if (rt.recorder) |*recorder| {
        recorder.kill(self.io);
        _ = recorder.wait(self.io) catch {};
    }
    rt.recorder = null;
    if (rt.mic) |recorder| {
        recorder.abort();
        self.gpa.destroy(recorder);
        rt.mic = null;
    }
    if (rt.wav_path) |wav| {
        Io.Dir.cwd().deleteFile(self.io, wav) catch {};
        self.gpa.free(wav);
    }
    rt.wav_path = null;
    rt.phase = .idle;
    self.syncAnimationTicker();
    self.setNotice("voice: recording discarded", .{});
}

pub fn handleVoiceEvent(self: *App, ev: VoiceEvent) void {
    switch (ev) {
        .transcript => |text| {
            defer self.gpa.free(text);
            self.voice_rt.phase = .idle;
            self.syncAnimationTicker();
            self.insertVoiceTranscript(text);
        },
        .clip => |audio| {
            defer self.gpa.free(audio);
            const rt = &self.voice_rt;
            const encoder = std.base64.standard.Encoder;
            const encoded = self.gpa.alloc(u8, encoder.calcSize(audio.len)) catch {
                rt.phase = .idle;
                self.syncAnimationTicker();
                return;
            };
            defer self.gpa.free(encoded);
            rt.remote_request +%= 1;
            self.conn.send(.{ .voice_transcribe = .{ .request_id = rt.remote_request, .audio_base64 = encoder.encode(encoded, audio) } }) catch |err| {
                rt.phase = .idle;
                self.syncAnimationTicker();
                self.setNotice("voice: {s}", .{if (err == error.ProtocolLineTooLong) @as([]const u8, "that recording is too long to send") else "could not send the recording to the daemon"});
                return;
            };
            self.setNotice("… transcribing on {s}", .{self.remoteVoiceHost()});
        },
        .stt_failed => |name| {
            self.voice_rt.phase = .idle;
            self.syncAnimationTicker();
            self.setNotice("voice: transcription failed ({s})", .{name});
        },
        .listening => {
            const rt = &self.voice_rt;
            if (rt.phase != .recording or rt.listening) return;
            rt.listening = true;
            // The clock starts when speech is captured, not at the press.
            rt.record_started_ms = nowWallMs(self.io);
            voiceListeningNotice(self);
        },
        .download_done => self.voiceDownloadFinished(null),
        .download_failed => |name| self.voiceDownloadFinished(name),
    }
}

/// The ctrl+space press in either mode. Returns true when consumed.
pub fn handleVoiceKey(self: *App) bool {
    const rt = &self.voice_rt;
    if (!rt.enabled or rt.setup == null) return false;
    switch (rt.phase) {
        .transcribing => return true, // swallow until the verdict lands
        .recording => {
            // Toggle stop; under PTT this is the repeat/no-release path.
            if (rt.setup.?.mode == .toggle or !rt.kitty_release) self.stopVoiceRecording();
            return true;
        },
        .idle => {
            self.startVoiceRecording();
            return true;
        },
    }
}
