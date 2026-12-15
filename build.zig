const std = @import("std");
const Translator = @import("translate_c").Translator;

/// marlin build graph.
///
/// Artifacts:
///   marlin           the agent harness (daemon | attach | run | ls | ...);
///                    the ONLY artifact the default install produces
///   marlin-fakeprov  scripted OpenAI-compat server for e2e tests
///   e2e-runner       orchestrates fakeprov + marlin per scenario
///
/// Steps:
///   zig build            install marlin (and nothing else)
///   zig build test       unit + fixture tests
///   zig build e2e        end-to-end: real binary vs fake provider
///   zig build fake-model run local/testing's deterministic fake server
///   zig build smoke      live tests against real OpenRouter (needs key)
const sqlite_flags = &.{
    "-std=c99",
    "-DSQLITE_THREADSAFE=1",
    "-DSQLITE_DEFAULT_MEMSTATUS=0",
    "-DSQLITE_DQS=0",
    "-DSQLITE_OMIT_DEPRECATED",
    "-DSQLITE_OMIT_LOAD_EXTENSION",
    "-DSQLITE_USE_URI",
    "-DSQLITE_ENABLE_FTS5",
};

/// The daemon's scoped idle-sleep assertion (src/daemon/power.zig) calls
/// IOKit/CoreFoundation directly; other platforms compile it as a no-op and
/// link nothing extra.
fn configurePower(module: *std.Build.Module, b: *std.Build, target: std.Build.ResolvedTarget, macos_sdk: ?[]const u8) void {
    if (target.result.os.tag != .macos) return;
    if (macos_sdk) |sdk| {
        const frameworks = b.pathJoin(&.{ sdk, "System/Library/Frameworks" });
        module.addSystemFrameworkPath(.{ .cwd_relative = frameworks });
        // CoreFoundation's stub names /usr/lib/libobjc.A.dylib; without a
        // sysroot, the linker finds it only through the SDK's usr/lib.
        module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
    }
    module.linkFramework("IOKit", .{});
    module.linkFramework("CoreFoundation", .{});
}

/// Ghostty's font metrics, OpenType table readers, and sprite font (box
/// drawing, blocks, underlines, cursors), so screenshots draw them exactly
/// as Ghostty does. The files come unmodified from the pinned Ghostty
/// source; they import their neighbours by relative path, so they are laid
/// out in a generated tree beside small stand-ins for the rest of Ghostty
/// (src/client/ghostty_font/).
fn ghosttyFont(b: *std.Build, ghostty: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const tree = b.addWriteFiles();
    const from_ghostty = [_][]const u8{
        "lib/compat/reader.zig",
        "unicode/lut.zig",
        "font/Metrics.zig",
        "font/Glyph.zig",
        "font/nerd_font_attributes.zig",
        "font/nerd_font_tables.zig",
        "font/opentype/sfnt.zig",
        "font/opentype/head.zig",
        "font/opentype/hhea.zig",
        "font/opentype/os2.zig",
        "font/opentype/post.zig",
        "font/sprite.zig",
        "font/sprite/canvas.zig",
        "font/sprite/draw/common.zig",
        "font/sprite/draw/block.zig",
        "font/sprite/draw/box.zig",
        "font/sprite/draw/braille.zig",
        "font/sprite/draw/branch.zig",
        "font/sprite/draw/geometric_shapes.zig",
        "font/sprite/draw/powerline.zig",
        "font/sprite/draw/special.zig",
        "font/sprite/draw/symbols_for_legacy_computing.zig",
        "font/sprite/draw/symbols_for_legacy_computing_supplement.zig",
        "font/sprite/draw/octants.txt",
    };
    for (from_ghostty) |rel| _ = tree.addCopyFile(ghostty.path(b.fmt("src/{s}", .{rel})), rel);
    const stand_ins = [_][2][]const u8{
        .{ "root.zig", "root.zig" },
        .{ "quirks.zig", "quirks.zig" },
        .{ "global.zig", "global.zig" },
        .{ "font_main.zig", "font/main.zig" },
        .{ "sprite_face.zig", "font/sprite/Face.zig" },
        .{ "unused.zig", "config.zig" },
        .{ "unused.zig", "datastruct/comparison.zig" },
        .{ "unused.zig", "font/embedded.zig" },
    };
    for (stand_ins) |pair| _ = tree.addCopyFile(b.path(b.fmt("src/client/ghostty_font/{s}", .{pair[0]})), pair[1]);
    const z2d = b.dependency("z2d", .{ .target = target, .optimize = optimize });
    return b.createModule(.{
        .root_source_file = tree.getDirectory().path(b, "root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "z2d", .module = z2d.module("z2d") },
            // The Unicode tables vaxis and libghostty-vt already share; they
            // carry Ghostty's `is_symbol` property.
            .{ .name = "uucode", .module = ghostty.module("ghostty-vt").import_table.get("uucode").? },
        },
    });
}

/// Screenshots draw text with CoreText in the font Ghostty uses. Its
/// default, JetBrains Mono, is fetched on first use, not linked in.
fn configureScreenshot(module: *std.Build.Module, target: std.Build.ResolvedTarget, font: *std.Build.Module) void {
    module.addImport("ghostty_font", font);
    if (target.result.os.tag != .macos) return;
    module.linkFramework("CoreText", .{});
    module.linkFramework("CoreGraphics", .{});
    // Dictation records in-process (client/mic.zig).
    module.linkFramework("AudioToolbox", .{});
}

/// A stripped build cannot print stack traces (Zig turns them off without
/// debug info), so the unwind tables every module would emit are dead
/// weight, about 0.4 MB. Crashes still report their panic message.
fn dropUnwindTables(b: *std.Build, root: *std.Build.Module) void {
    var seen: std.array_hash_map.Auto(*std.Build.Module, void) = .empty;
    seen.put(b.allocator, root, {}) catch @panic("OOM");
    var i: usize = 0;
    while (i < seen.count()) : (i += 1) {
        const module = seen.keys()[i];
        module.unwind_tables = .none;
        for (module.import_table.values()) |import| seen.put(b.allocator, import, {}) catch @panic("OOM");
    }
}

/// C bindings, translated at build time (`@cImport` is gone in 0.17).
const CBindings = struct {
    sqlite3: *std.Build.Module,
    yaml: *std.Build.Module,

    fn init(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, embedded_sqlite: bool) CBindings {
        const translate_c = b.dependency("translate_c", .{});
        const sqlite3: Translator = .init(translate_c, .{
            .name = "sqlite3_c",
            .c_source_file = b.path("src/daemon/c/sqlite3.h"),
            .target = target,
            .optimize = optimize,
        });
        if (embedded_sqlite) sqlite3.addIncludePath(b.path("vendor/sqlite"));
        const yaml: Translator = .init(translate_c, .{
            .name = "yaml_c",
            .c_source_file = b.path("src/daemon/c/yaml.h"),
            .target = target,
            .optimize = optimize,
        });
        yaml.addIncludePath(b.path("vendor/libyaml"));
        return .{ .sqlite3 = sqlite3.mod, .yaml = yaml.mod };
    }

    fn addTo(self: CBindings, module: *std.Build.Module) void {
        module.addImport("sqlite3_c", self.sqlite3);
        module.addImport("yaml_c", self.yaml);
    }
};

fn configureSqlite(module: *std.Build.Module, b: *std.Build, embedded: bool) void {
    module.link_libc = true;
    if (embedded) {
        module.addIncludePath(b.path("vendor/sqlite"));
        module.addCSourceFile(.{
            .file = b.path("vendor/sqlite/sqlite3.c"),
            .flags = sqlite_flags,
        });
    } else {
        // macOS ships libsqlite3 in its SDK, so pkg-config adds nothing
        // there, and an old glib pkg-config aborts on `--list-all` when any
        // installed .pc file lacks a field, which fails the whole build.
        const macos = if (module.resolved_target) |target| target.result.os.tag == .macos else false;
        module.linkSystemLibrary("sqlite3", .{ .use_pkg_config = if (macos) .no else .yes });
    }
}

// A real YAML parser for portable Agent Skills frontmatter. Vendored so
// release builds and cross compilation do not depend on a system libyaml.
fn configureYaml(module: *std.Build.Module, b: *std.Build) void {
    module.link_libc = true;
    module.addIncludePath(b.path("vendor/libyaml"));
    module.addCSourceFiles(.{
        .root = b.path("vendor/libyaml"),
        .files = &.{ "api.c", "reader.c", "scanner.c", "parser.c", "loader.c" },
        .flags = &.{ "-std=c99", "-D_POSIX_C_SOURCE=200809L", "-DYAML_DECLARE_STATIC", "-DYAML_VERSION_STRING=\"0.2.7\"", "-DYAML_VERSION_MAJOR=0", "-DYAML_VERSION_MINOR=2", "-DYAML_VERSION_PATCH=7" },
    });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // The installed binary is the daily driver: default it to ReleaseSafe
    // with vendored SQLite and stripped debug info so a plain `zig build`
    // matches official release builds (optimized, with runtime safety checks,
    // and never silently replaced by a 5-10x slower Debug build). Deliberately
    // NOT standardOptimizeOption with preferred_optimize_mode: that replaces
    // -Doptimize with -Drelease and still defaults to Debug, which broke
    // `marlin reboot --build`'s explicit -Doptimize flag. Unit tests keep their
    // own Debug module below for fast compile iteration.
    const optimize = b.option(std.lang.Optimize, "optimize", "Prioritize performance, safety, or binary size") orelse .safe;
    const release_version = b.option([]const u8, "version", "Marlin version embedded in the binary");
    // Release binaries carry no debug info: it held build-cache paths whose hashes depend
    // on the build machine's CPU (a dependency builds a code generator for the host), so
    // two builds of the same tag on different x86 runners differed in those paths alone.
    // Stripped, a release rebuilds byte for byte, and is smaller.
    const strip = b.option(bool, "strip", "Omit debug info (default: on unless Debug)") orelse (optimize != .debug);
    const embedded_sqlite = b.option(
        bool,
        "embedded-sqlite",
        "Compile vendored SQLite into Marlin (default: true; pass false for system libsqlite3)",
    ) orelse true;
    // `zig build --sysroot` is gone in 0.17; release builds name the SDK
    // whose frameworks the power assertion links against.
    const macos_sdk = b.option([]const u8, "macos-sdk", "macOS SDK path for framework lookup (release builds)");

    const asset_store = b.createModule(.{ .root_source_file = b.path("src/asset_store.zig"), .target = target });
    const asset_store_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/asset_store.zig"), .target = target, .optimize = .debug }) });
    const asset_store_run = b.addRunArtifact(asset_store_tests);
    b.step("asset-store-test", "Test shared asset verification and caching").dependOn(&asset_store_run.step);
    // ---- source formatting ----
    const format = b.addFmt(.{ .paths = &.{ b.path("src"), b.path("build.zig") } });
    const format_step = b.step("fmt", "Format Zig source");
    format_step.dependOn(&format.step);

    const format_check = b.addFmt(.{
        .paths = &.{ b.path("src"), b.path("build.zig") },
        .check = true,
    });
    const format_check_step = b.step("fmt-check", "Check Zig source formatting");
    format_check_step.dependOn(&format_check.step);

    // ---- marlin ----
    // Terminal emulation for shell sessions (`!!`).
    const ghostty = b.dependency("ghostty", .{ .target = target, .optimize = optimize });
    // vaxis and libghostty-vt share one uucode package, and a file may belong
    // to only one module, so vaxis uses libghostty's uucode module (whose
    // table config is built for this pairing) instead of making its own.
    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize, .external_uucode = true });
    vaxis.module("vaxis").addImport("uucode", ghostty.module("ghostty-vt").import_table.get("uucode").?);
    const regex = b.dependency("regex", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{
        .name = "marlin",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "vaxis", .module = vaxis.module("vaxis") },
                .{ .name = "regex", .module = regex.module("regex") },
                .{ .name = "ghostty-vt", .module = ghostty.module("ghostty-vt") },
            },
        }),
    });
    exe.root_module.addImport("asset_store", asset_store);
    // PNG decoding for Kitty images in shells: the decoder libghostty-vt
    // already carries, not a second image library.
    const wuffs = ghostty.module("ghostty-vt").import_table.get("wuffs").?;
    exe.root_module.addImport("wuffs", wuffs);
    const c_bindings: CBindings = .init(b, target, optimize, embedded_sqlite);
    c_bindings.addTo(exe.root_module);
    configureSqlite(exe.root_module, b, embedded_sqlite);
    configureYaml(exe.root_module, b);
    configurePower(exe.root_module, b, target, macos_sdk);
    // Built for size: screenshots draw it once per capture, and fast mode
    // unrolls Ghostty's comptime sprite tables into ~85 KB more code.
    const ghostty_font = ghosttyFont(b, ghostty, target, if (optimize == .debug) .debug else .small);
    configureScreenshot(exe.root_module, target, ghostty_font);
    const build_options = buildOptions(b, release_version);
    exe.root_module.addImport("build_options", build_options);
    if (strip) dropUnwindTables(b, exe.root_module);
    b.installArtifact(exe);

    const run_step = b.step("run", "Build and run marlin");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    // ---- unit tests ----
    // Dedicated Debug module: safety checks stay on and test compiles stay
    // fast regardless of the install optimize mode.
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = .debug,
        .imports = &.{
            .{ .name = "vaxis", .module = vaxis.module("vaxis") },
            .{ .name = "regex", .module = regex.module("regex") },
            .{ .name = "ghostty-vt", .module = ghostty.module("ghostty-vt") },
        },
    });
    test_module.addImport("asset_store", asset_store);
    test_module.addImport("wuffs", wuffs);
    CBindings.init(b, target, .debug, embedded_sqlite).addTo(test_module);
    configureSqlite(test_module, b, embedded_sqlite);
    configureYaml(test_module, b);
    configurePower(test_module, b, target, macos_sdk);
    configureScreenshot(test_module, target, ghosttyFont(b, ghostty, target, .debug));
    // The default font screenshots download, from Ghostty's own pin, so
    // tests need no network and can check the download digests.
    if (b.lazyDependency("jetbrains_mono", .{})) |jetbrains_mono| {
        test_module.addAnonymousImport("jetbrains_mono_variable", .{ .root_source_file = jetbrains_mono.path("fonts/variable/JetBrainsMono[wght].ttf") });
        test_module.addAnonymousImport("jetbrains_mono_variable_italic", .{ .root_source_file = jetbrains_mono.path("fonts/variable/JetBrainsMono-Italic[wght].ttf") });
    }
    // Ghostty's own reference renderings of its box-drawing sprites, which
    // screenshots must reproduce exactly.
    for ([_][]const u8{ "18x36+4", "12x24+3", "11x21+2", "9x17+1" }) |size| {
        test_module.addAnonymousImport(b.fmt("sprite_reference_{s}", .{size}), .{
            .root_source_file = ghostty.path(b.fmt("src/font/sprite/testdata/U+2500...U+25FF-{s}.png", .{size})),
        });
    }
    // PNGs with alpha, a palette, and 16-bit channels for the shell PNG
    // decoder.
    for ([_][2][]const u8{
        .{ "png_sample_rgba", "images/gnome/16.png" },
        .{ "png_sample_palette", "images/Ghostty.icon/Assets/gloss.png" },
        .{ "png_sample_gray_alpha", "macos/Assets.xcassets/Custom Icon/CustomIconGhost.imageset/ghosty.png" },
        .{ "png_sample_rgba16", "images/icons/icon_256@2x.png" },
    }) |sample| {
        test_module.addAnonymousImport(sample[0], .{ .root_source_file = ghostty.path(sample[1]) });
    }
    test_module.addImport("build_options", build_options);
    const exe_tests = b.addTest(.{ .root_module = test_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run unit + fixture tests");
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&asset_store_run.step);

    // ---- web UI tests (zero-dependency Node built-in test runner) ----
    const web_test_cmd = b.addSystemCommand(&.{
        "node",
        "--test",
        "src/client/webui/test/protocol.test.js",
        "src/client/webui/test/markdown.test.js",
        "src/client/webui/test/shell_format.test.js",
        "src/client/webui/test/sgr.test.js",
        "src/client/webui/test/storage.test.js",
        "src/client/webui/test/dom_integration.test.js",
    });
    web_test_cmd.has_side_effects = true;
    const web_test_step = b.step("web-test", "Run web UI unit and DOM integration tests");
    web_test_step.dependOn(&web_test_cmd.step);

    // ---- fake provider ----
    const fakeprov = b.addExecutable(.{
        .name = "marlin-fakeprov",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/fake_provider_main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const fake_model_cmd = b.addRunArtifact(fakeprov);
    fake_model_cmd.addArgs(&.{ "--port", "5757", "--repeat-last", "--default-scenario" });
    fake_model_cmd.addFileArg(b.path("src/testing/fixtures/local_testing.json"));
    fake_model_cmd.addPassthruArgs();
    fake_model_cmd.has_side_effects = true;
    const fake_model_step = b.step("fake-model", "Run the scripted local/testing model on 127.0.0.1:5757");
    fake_model_step.dependOn(&fake_model_cmd.step);

    // ---- e2e ----
    const process_io_module = b.createModule(.{
        .root_source_file = b.path("src/daemon/process_io.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const proto_module = b.createModule(.{
        .root_source_file = b.path("src/core/proto.zig"),
        .target = target,
        .optimize = optimize,
    });
    const e2e_runner = b.addExecutable(.{
        .name = "e2e-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/e2e_runner.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "process_io", .module = process_io_module },
                .{ .name = "proto", .module = proto_module },
            },
        }),
    });

    const e2e_cmd = b.addRunArtifact(e2e_runner);
    e2e_cmd.addArtifactArg(exe);
    e2e_cmd.addArtifactArg(fakeprov);
    e2e_cmd.addDirectoryArg(b.path("src/testing/scenarios"));
    // e2e spawns subprocesses and binds ports; never cache its result.
    e2e_cmd.has_side_effects = true;
    const e2e_step = b.step("e2e", "Run end-to-end scenarios (real binary, fake provider)");
    e2e_step.dependOn(&e2e_cmd.step);

    const fuzz_cmd = b.addRunArtifact(e2e_runner);
    fuzz_cmd.addArtifactArg(exe);
    fuzz_cmd.addArg("--fuzz");
    fuzz_cmd.addPassthruArgs();
    fuzz_cmd.has_side_effects = true;
    b.step("fuzz", "Randomized session lifecycle and recovery checks (optional seed and case count)").dependOn(&fuzz_cmd.step);

    for ([_]struct { name: []const u8, description: []const u8 }{
        .{ .name = "fuzz-live", .description = "Randomized turns, steering, approvals and shell handovers (optional seed and case count)" },
        .{ .name = "soak-guests", .description = "Repeat guest handovers and SSH recovery in isolated stores (cycles)" },
        .{ .name = "soak", .description = "Repeat turns on one store and measure resources (cycles, handover interval, seed, growing|fixed)" },
    }) |mode| {
        const cmd = b.addRunArtifact(e2e_runner);
        cmd.addArtifactArg(exe);
        cmd.addArtifactArg(fakeprov);
        cmd.addDirectoryArg(b.path("src/testing/scenarios"));
        cmd.addArg(b.fmt("--{s}", .{mode.name}));
        cmd.addPassthruArgs();
        cmd.has_side_effects = true;
        b.step(mode.name, mode.description).dependOn(&cmd.step);
    }

    // ---- real-TTY end-to-end tests (real binary inside real POSIX PTY + libghostty-vt) ----
    const shell_pty_module = b.createModule(.{
        .root_source_file = b.path("src/daemon/shell_pty.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const tty_runner = b.addExecutable(.{
        .name = "tty-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/tty_runner.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "ghostty-vt", .module = ghostty.module("ghostty-vt") },
                .{ .name = "shell_pty", .module = shell_pty_module },
                .{ .name = "process_io", .module = process_io_module },
            },
        }),
    });
    const tty_cmd = b.addRunArtifact(tty_runner);
    tty_cmd.addArtifactArg(exe);
    tty_cmd.addArtifactArg(fakeprov);
    tty_cmd.addPassthruArgs();
    tty_cmd.has_side_effects = true;
    const tty_step = b.step("tty-test", "Run real-TTY TUI end-to-end scenarios (POSIX PTY + libghostty-vt)");
    tty_step.dependOn(&tty_cmd.step);

    const frames = b.addSystemCommand(&.{"python3"});
    frames.addFileArg(b.path("scripts/bench_frames.py"));
    frames.addArtifactArg(tty_runner);
    frames.addArtifactArg(exe);
    frames.addPassthruArgs();
    frames.has_side_effects = true;
    b.step("bench", "Measure visible terminal latency and resources against a disposable daemon").dependOn(&frames.step);

    // ---- reboot convergence (reboot vs kill-9 must restore identical state) ----
    const conv_cmd = b.addSystemCommand(&.{"src/testing/reboot_convergence.sh"});
    conv_cmd.addArtifactArg(exe);
    conv_cmd.addArtifactArg(fakeprov);
    conv_cmd.addFileArg(b.path("src/testing/scenarios/09_reboot_resume.json"));
    conv_cmd.has_side_effects = true;
    const conv_step = b.step("converge", "Verify reboot vs kill-9 restore identical state");
    conv_step.dependOn(&conv_cmd.step);

    // ---- live smoke (real OpenRouter; needs OPENROUTER_API_KEY) ----
    const smoke = b.addExecutable(.{
        .name = "smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/testing/smoke.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const smoke_cmd = b.addRunArtifact(smoke);
    smoke_cmd.addArtifactArg(exe);
    smoke_cmd.has_side_effects = true;
    const smoke_step = b.step("smoke", "Live smoke tests against OpenRouter (costs ~$0.01)");
    smoke_step.dependOn(&smoke_cmd.step);
}

/// `build_options.version` is -Dversion for releases. Any other build names
/// its commit, so two machines (or a client and its --remote daemon) can tell
/// whether they run the same code: 0.0.0-dev+<commit>, -dirty when tracked
/// files differ from it. git runs on every build rather than when build.zig
/// is configured, so the stamp follows commits and edits; marlin recompiles
/// only when the stamp changes. Outside a git checkout it stays 0.0.0-dev.
fn buildOptions(b: *std.Build, release_version: ?[]const u8) *std.Build.Module {
    const options = b.addOptions();
    options.addOption([]const u8, "release_version", release_version orelse "");
    const module = b.createModule(.{ .root_source_file = b.path("src/build_options.zig") });
    module.addOptions("release", options);
    const in_checkout = if (b.root.access(b.graph.io, ".git", .{})) true else |_| false;
    const commit = if (release_version == null and in_checkout) commit: {
        const git = b.addSystemCommand(&.{ "git", "describe", "--always", "--dirty", "--abbrev=7", "--exclude=*" });
        git.setCwd(b.path("."));
        git.has_side_effects = true;
        break :commit git.captureStdOut(.{});
    } else b.addWriteFiles().add("commit", "");
    module.addAnonymousImport("commit", .{ .root_source_file = commit });
    return module;
}
