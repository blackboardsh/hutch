const std = @import("std");
const builtin = @import("builtin");
const ElectrobunTarget = @import("electrobun_target.zig").Target;
const file_locks = @import("file_locks.zig");
const managed_store = @import("managed_store.zig");
const store_locks = @import("store_locks.zig");
const version_selector = @import("version_selector.zig");
const electrobun_artifacts = @import("electrobun_artifacts.zig");
const dmg_layout = @import("dmg_layout.zig");
const electrobun_devkit = @import("electrobun_devkit.zig");
const sidecars = @import("electrobun_sidecars.zig");
const launch_associations = @import("electrobun_launch_associations.zig");
const electrobun_templates = @import("electrobun_templates.zig");
const project_state = @import("project_state.zig");
const release_store = @import("release_store.zig");
const terminal_ui = @import("terminal_ui.zig");
const toolchain_store = @import("toolchain_store.zig");
const windows_icon = @import("windows_icon.zig");
const windows_signing = @import("windows_signing.zig");
const runtime_resolver = @import("runtime_resolver.zig");
const config_runtime = @import("config_runtime.zig");
const hutch_release = @import("version.zig");
const asset_glob = @import("package_manager/support/artifacts/glob.zig");

const load_config_template = @embedFile("electrobun_cli/load_config_helper.js");
const run_hook_template = @embedFile("electrobun_cli/run_hook_helper.js");
const build_helper_template = @embedFile("electrobun_cli/build_helper.js");

const MainProcess = enum {
    spark,
    hop,
    bun,
    cottontail,
    zig,
    rust,
    go,
    odin,
};

const BuildEnvironment = enum {
    dev,
    canary,
    stable,
};

const MainProcessInspectorMode = enum {
    inspect,
    inspect_wait,
    inspect_brk,
};

const MainProcessInspector = struct {
    mode: MainProcessInspectorMode,
    address: ?[]const u8 = null,
};

const InspectorSelection = union(enum) {
    unspecified,
    disabled,
    enabled: MainProcessInspector,
};

const BuiltAppLaunchCommand = struct {
    argv: [1][]const u8,
    bun_inspect: ?[]const u8,
    force_console: bool,
};

const build_lock_environment_variable = "HUTCH_ELECTROBUN_BUILD_LOCK";
const init_handoff_environment_variable = "HUTCH_ELECTROBUN_INIT_HANDOFF";
const bundled_uninstall_manager_file_name = "uninstall";
const launcher_metadata_limit = 10 * 1024;

const ManagedRootLease = struct {
    root: []const u8,
    lease: ?store_locks.ObjectLease,
};

const Context = struct {
    init: std.process.Init,
    io: std.Io,
    allocator: std.mem.Allocator,
    environ_map: *std.process.Environ.Map,
    self_exe_path: []const u8,
    cottontail_home: []const u8 = "",
    cottontail_binary: []const u8 = "",
    helper_runtime: ?runtime_resolver.Selected = null,
    project_root: []const u8,
    electrobun_version: ?[]const u8 = null,
    target: ElectrobunTarget = .{},
    build_lock_key: ?[]const u8 = null,
    managed_root_leases: ?*std.ArrayList(ManagedRootLease) = null,
    cached_managed_devkit: ?*?electrobun_devkit.Resolution = null,
    automatic_prune_completed: ?*bool = null,

    fn writeStdout(self: *const Context, comptime fmt: []const u8, args: anytype) void {
        // Zig's build test runner reserves stdout for its --listen protocol.
        if (builtin.is_test) return self.writeStderr(fmt, args);
        var buffer: [2048]u8 = undefined;
        // Standard streams share their OS offset with the parent and children.
        // A positional writer would overwrite redirected build logs from zero.
        var writer = std.Io.File.stdout().writerStreaming(self.io, &buffer);
        const stdout = &writer.interface;
        stdout.print(fmt, args) catch {};
        stdout.flush() catch {};
    }

    fn writeStderr(self: *const Context, comptime fmt: []const u8, args: anytype) void {
        var buffer: [2048]u8 = undefined;
        var writer = std.Io.File.stderr().writerStreaming(self.io, &buffer);
        const stderr = &writer.interface;
        stderr.print(fmt, args) catch {};
        stderr.flush() catch {};
    }
};

const CommandContext = struct {
    helpers: []const sidecars.Plan = &.{},
    raw_json: []const u8,
    root: std.json.Value,
    build_env: BuildEnvironment,
};

const AppBundlePaths = struct {
    build_root: []const u8,
    bundle_root: []const u8,
    exec_dir: []const u8,
    resources_dir: []const u8,
    frameworks_dir: ?[]const u8,
    app_code_dir: []const u8,
};

const BuildReadLease = struct {
    file: std.Io.File,

    fn close(self: BuildReadLease, ctx: *const Context) void {
        self.file.close(ctx.io);
    }
};

const RunningBuiltApp = struct {
    child: std.process.Child,
    lease: BuildReadLease,
};

const PlatformPaths = struct {
    shared_dist_dir: []const u8,
    electrobun_version: []const u8,
    devkit: ?electrobun_devkit.Resolution,
    projection: ?electrobun_devkit.Projection,
    launcher: []const u8,
    main_js: []const u8,
    preload_full_js: []const u8,
    preload_sandboxed_js: []const u8,
    core_lib: []const u8,
    native_wrapper: []const u8,
    native_wrapper_cef: []const u8,
    libasar: []const u8,
    process_helper: []const u8,
    cef_dir: []const u8,
    wgpu_lib: []const u8,
    wgpu_auxiliary_libraries: []const []const u8,
    extractor: []const u8,
    headless_installer: ?[]const u8 = null,
    bsdiff: []const u8,
    bspatch: []const u8,
    zig_zstd: []const u8,
    host_devkit: ?electrobun_devkit.Resolution = null,
    build_bsdiff: ?[]const u8 = null,
    build_zig_zstd: ?[]const u8 = null,

    fn bsdiffTool(self: PlatformPaths) []const u8 {
        return self.build_bsdiff orelse self.bsdiff;
    }

    fn zstdTool(self: PlatformPaths) []const u8 {
        return self.build_zig_zstd orelse self.zig_zstd;
    }
};

const BundledRuntimeProvenance = struct {
    electrobun_version: []const u8,
    bun_runtime_version: []const u8,
    supports_sidecar_owner: bool = false,
    /// The app-runtime Cottontail pinned by Electrobun, or "local" when the
    /// explicit local-runtime override is enabled. This is separate from the
    /// Cottontail paired with Hutch for build-time work.
    cottontail_runtime_version: ?[]const u8 = null,
    cottontail_local_override: ?LocalCottontailProvenance = null,
};

const LocalCottontailProvenance = struct {
    executable: []const u8,
    sourceExecutableSha256: []const u8,
};

const ReleaseState = struct {
    bundle: AppBundlePaths,
    hash: []const u8,
    tar_integrity: ReleaseTarIntegrity,
    compressed_tar_path: []const u8,
    patch_path: ?[]const u8,
    flatpak_payload_path: ?[]const u8,
    headless_installer_path: ?[]const u8 = null,
};

const ReleaseTarIntegrity = struct {
    sha256: [64]u8,
    size: u64,
};

const FlatpakManifestOptions = struct {
    app_id: []const u8,
    channel: []const u8,
    architecture: []const u8,
    runtime: []const u8,
    runtime_version: []const u8,
    sdk: []const u8,
    payload_path: []const u8,
    desktop_path: []const u8,
    has_icon: bool,
    finish_args: []const []const u8,
};

const FlatpakOutputOptions = struct {
    announce: bool = true,
};

const default_flatpak_finish_args = [_][]const u8{
    "--share=ipc",
    "--share=network",
    "--socket=wayland",
    "--socket=fallback-x11",
    "--socket=pulseaudio",
    "--device=dri",
};

pub fn forceLink() void {}

pub fn run(
    init: std.process.Init,
    args: []const [:0]const u8,
    helper_runtime: runtime_resolver.Selected,
    electrobun_version: ?[]const u8,
) !u8 {
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writerStreaming(init.io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    if (args.len == 0 or isHelpFlag(args[0])) {
        try printHelp(stdout);
        try stdout.flush();
        managed_store.pruneAutomatic(init, init.arena.allocator());
        return 0;
    }

    const self_exe_path = try std.process.executablePathAlloc(init.io, init.arena.allocator());
    const project_root = try std.Io.Dir.cwd().realPathFileAlloc(init.io, ".", init.arena.allocator());

    var managed_root_leases: std.ArrayList(ManagedRootLease) = .empty;
    defer {
        for (managed_root_leases.items) |managed| {
            if (managed.lease) |lease| lease.close(init.io);
        }
        managed_root_leases.deinit(init.arena.allocator());
    }
    var cached_managed_devkit: ?electrobun_devkit.Resolution = null;
    var automatic_prune_completed = false;

    const ctx = Context{
        .init = init,
        .io = init.io,
        .allocator = init.arena.allocator(),
        .environ_map = init.environ_map,
        .self_exe_path = self_exe_path,
        .cottontail_home = if (helper_runtime.kind == .cottontail) helper_runtime.root orelse "" else "",
        .cottontail_binary = if (helper_runtime.kind == .cottontail) helper_runtime.executable else "",
        .helper_runtime = helper_runtime,
        .project_root = project_root,
        .electrobun_version = electrobun_version,
        .target = try parseBuildTarget(args[1..]),
        .managed_root_leases = &managed_root_leases,
        .cached_managed_devkit = &cached_managed_devkit,
        .automatic_prune_completed = &automatic_prune_completed,
    };
    defer cleanupCliTempDir(&ctx);

    const command = args[0];
    if (!ctx.target.isNative() and (std.mem.eql(u8, command, "test") or std.mem.eql(u8, command, "run") or std.mem.eql(u8, command, "dev") or std.mem.eql(u8, command, "init"))) {
        ctx.writeStderr("hutch electrobun: --arch only selects a build target; test/run/dev/init require the native architecture\n", .{});
        return error.CrossArchitectureExecutionUnsupported;
    }

    if (std.mem.eql(u8, command, "upload") or std.mem.eql(u8, command, "deploy") or std.mem.eql(u8, command, "publish")) {
        return runManagedCommand(&ctx, command, args[1..]) catch |err| {
            ctx.writeStderr("hutch electrobun {s}: {s}\n", .{ command, @errorName(err) });
            return 1;
        };
    }

    if (std.mem.eql(u8, command, "config")) {
        const config = try loadConfigAfterProductDevkit(&ctx, try parseBuildEnvironment(args[1..]));
        pruneAutomaticOnce(&ctx);
        ctx.writeStdout("{s}\n", .{config.raw_json});
        return 0;
    }

    if (std.mem.eql(u8, command, "init")) {
        const exit_code = runInit(&ctx, args[1..]) catch |err| {
            switch (err) {
                // `runInit` already emits actionable version guidance for
                // these catalog compatibility failures.
                error.TemplateRequiresNewerHutch,
                error.IncompatibleTemplateCottontail,
                error.TemplateToolchainHandoffFailed,
                => {},
                else => ctx.writeStderr("hutch electrobun init: {s}\n", .{@errorName(err)}),
            }
            return 1;
        };
        pruneAutomaticOnce(&ctx);
        return exit_code;
    }

    if (std.mem.eql(u8, command, "sync") or std.mem.eql(u8, command, "prepare")) {
        const config = try loadConfigForPreparedOperation(&ctx, try parseBuildEnvironment(args[1..]));
        try prepareProjectWithBuildLock(&ctx, config);
        ctx.writeStdout("electrobun {s} complete: {s}/.hutch/devkit\n", .{ command, ctx.project_root });
        return 0;
    }

    if (std.mem.eql(u8, command, "build")) {
        const config = try loadConfigForPreparedOperation(&ctx, try parseBuildEnvironment(args[1..]));
        try runBuild(&ctx, config);
        return 0;
    }

    if (std.mem.eql(u8, command, "test")) {
        const env = testBuildEnvironment(args[1..]) catch {
            ctx.writeStderr("Usage: hutch electrobun test <spec.ts> [--env=dev|canary|stable]\n", .{});
            return 1;
        };
        return testBuiltApp(&ctx, try loadConfigForPreparedOperation(&ctx, env), args[1]);
    }

    if (std.mem.eql(u8, command, "run")) {
        const config = try loadConfigForPreparedOperation(&ctx, try parseBuildEnvironment(args[1..]));
        const inspector = resolveMainProcessInspectorForRun(&ctx, config.root, args[1..]) catch return 1;
        try runBuiltApp(&ctx, config, inspector);
        return 0;
    }

    if (std.mem.eql(u8, command, "dev")) {
        if (hasFlag(args[1..], "--watch")) {
            const config = try loadConfigForPreparedOperation(&ctx, try parseBuildEnvironment(args[1..]));
            const inspector = resolveMainProcessInspectorForRun(&ctx, config.root, args[1..]) catch return 1;
            try runDevWatch(&ctx, config, inspector);
            return 0;
        }

        const config = try loadConfigForPreparedOperation(&ctx, try parseBuildEnvironment(args[1..]));
        const inspector = resolveMainProcessInspectorForRun(&ctx, config.root, args[1..]) catch return 1;
        try buildAndRunBuiltApp(&ctx, config, inspector);
        return 0;
    }

    try stderr.print("hutch electrobun: unknown command: {s}\n", .{command});
    try printHelp(stderr);
    try stderr.flush();
    pruneAutomaticOnce(&ctx);
    return 1;
}

fn pruneAutomaticOnce(ctx: *const Context) void {
    if (ctx.automatic_prune_completed) |completed| {
        if (completed.*) return;
        completed.* = true;
    }
    managed_store.pruneAutomatic(ctx.init, ctx.allocator);
}

fn printHelp(writer: anytype) !void {
    try writer.writeAll(
        \\hutch electrobun
        \\Electrobun app build commands orchestrated by Hutch.
        \\
        \\Usage:
        \\  hutch electrobun init [project-name] [--template=name] [--beta] [--skip-install]
        \\  hutch electrobun update
        \\  hutch electrobun config [--env=dev|canary|stable] [--arch=arm64|x64]
        \\  hutch electrobun sync [--env=dev|canary|stable] [--arch=arm64|x64]
        \\  hutch electrobun prepare [--env=dev|canary|stable] [--arch=arm64|x64]
        \\  hutch electrobun build [--env=dev|canary|stable] [--arch=arm64|x64]
        \\  hutch electrobun test <spec.ts> [--env=dev|canary|stable]
        \\  hutch electrobun upload [--release=<id>] [--app=<id>] [--artifacts=<dir>] [--dry-run]
        \\  hutch electrobun publish --release=<channel-version> [--audience=prerelease|public] [--app=<id>] [--dry-run]
        \\  hutch electrobun run [--env=dev|canary|stable] [--inspect[=address]|--inspect-wait[=address]|--inspect-brk[=address]]
        \\  hutch electrobun dev [--env=dev|canary|stable] [--watch] [--inspect[=address]|--inspect-wait[=address]|--inspect-brk[=address]]
        \\
        \\Notes:
        \\  - --arch selects a same-OS target; cross-architecture app builds support Spark, Zig, Bun, and pinned Cottontail main processes.
        \\  - Build tools always run on the host; config and hooks receive ELECTROBUN_ARCH and ELECTROBUN_HOST_ARCH.
        \\  - update rewrites the nearest parent hutch.config.ts to the latest stable exact version, then runs sync.
        \\  - upload discovers release artifacts and stages them in Electrobun Managed Deploys; deploy is an alias.
        \\  - publish validates accumulated uploads; --audience=prerelease selects registered prerelease installs, public publishes to all installs (default).
        \\  - upload and publish use native Hutch, ELECTROBUN_API_KEY or --api-key, and public app defaults saved during build.
        \\  - prepare reuses an existing valid projection for a floating direct-Hutch project; sync advances it to the active channel.
        \\  - configs, hooks, and bundling default to Bun; HUTCH_RUNTIME=cottontail opts into experimental Cottontail.
        \\  - init follows the active channel (normally stable for hutch, beta for hutch-canary). See init --help.
        \\  - init requires network access; release metadata and template archives are never retained.
        \\  - DASH_RELEASE_OFFLINE prevents all Hutch-managed network access for installed projects.
        \\  - init runs the template's configured install task when present; pass --skip-install to suppress it.
        \\  - Main-process inspection supports Bun and Cottontail only.
        \\  - ELECTROBUN_INSPECT accepts an inspector flag (for example --inspect-wait=9229) or an address.
        \\  - runtime.mainProcessInspector accepts { mode: "inspect" | "inspect-wait" | "inspect-brk", address?: string }.
        \\  - CLI options override ELECTROBUN_INSPECT, which overrides runtime.mainProcessInspector; --no-inspect disables both.
        \\
    );
}

fn runManagedCommand(ctx: *const Context, command: []const u8, args: []const [:0]const u8) !u8 {
    return @import("electrobun_managed.zig").run(ctx.init, command, args);
}

fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
}

fn hasFlag(args: []const [:0]const u8, flag: []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, flag)) return true;
    }
    return false;
}

fn parseBuildTarget(args: []const [:0]const u8) !ElectrobunTarget {
    var target = ElectrobunTarget.native();
    var selected = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        const value = if (std.mem.startsWith(u8, arg, "--arch="))
            arg["--arch=".len..]
        else if (std.mem.eql(u8, arg, "--arch")) blk: {
            index += 1;
            if (index == args.len) return error.InvalidElectrobunTargetArchitecture;
            break :blk args[index];
        } else continue;
        if (selected) return error.DuplicateElectrobunTargetArchitecture;
        target = try ElectrobunTarget.parse(value);
        selected = true;
    }
    return target;
}

fn validateBuildTarget(ctx: *const Context, root: std.json.Value) !void {
    if (ctx.target.isNative()) return;
    const main_process = try getMainProcess(root);
    if (main_process != .zig and main_process != .bun and main_process != .cottontail and main_process != .spark and main_process != .hop) {
        ctx.writeStderr("hutch electrobun: cross-architecture builds currently support Spark, Zig, Bun, and pinned Cottontail main processes; other main processes need target toolchain support\n", .{});
        return error.UnsupportedCrossArchitectureMainProcess;
    }
    if (flatpakEnabled(root)) {
        ctx.writeStderr("hutch electrobun: cross-architecture Flatpak builds are not supported\n", .{});
        return error.UnsupportedCrossArchitectureFlatpak;
    }
}

test "cross architecture CLI selection is explicit and rejects ambiguous targets" {
    try std.testing.expect((try parseBuildTarget(&.{})).isNative());
    try std.testing.expectEqualStrings("x64", (try parseBuildTarget(&.{"--arch=x64"})).archName());
    try std.testing.expectEqualStrings("arm64", (try parseBuildTarget(&.{ "--env=canary", "--arch", "arm64" })).archName());
    try std.testing.expectError(error.InvalidElectrobunTargetArchitecture, parseBuildTarget(&.{"--arch"}));
    try std.testing.expectError(error.InvalidElectrobunTargetArchitecture, parseBuildTarget(&.{"--arch=x86"}));
    try std.testing.expectError(error.DuplicateElectrobunTargetArchitecture, parseBuildTarget(&.{ "--arch=x64", "--arch=arm64" }));
}

fn parseBuildEnvironment(args: []const [:0]const u8) !BuildEnvironment {
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--env=")) {
            const value = arg["--env=".len..];
            if (std.mem.eql(u8, value, "dev")) return .dev;
            if (std.mem.eql(u8, value, "canary")) return .canary;
            if (std.mem.eql(u8, value, "stable")) return .stable;
            return error.InvalidBuildEnvironment;
        }
    }

    return .dev;
}

test "stable is the canonical release build environment" {
    const args = [_][:0]const u8{"--env=stable"};
    try std.testing.expectEqual(BuildEnvironment.stable, try parseBuildEnvironment(&args));

    const dev_args = [_][:0]const u8{"--env=dev"};
    try std.testing.expectEqual(BuildEnvironment.dev, try parseBuildEnvironment(&dev_args));

    try std.testing.expectEqual(BuildEnvironment.dev, try parseBuildEnvironment(&.{}));

    const removed_alias = [_][:0]const u8{"--env=production"};
    try std.testing.expectError(error.InvalidBuildEnvironment, parseBuildEnvironment(&removed_alias));
}

fn inspectorModeFromName(name: []const u8) ?MainProcessInspectorMode {
    if (std.mem.eql(u8, name, "inspect")) return .inspect;
    if (std.mem.eql(u8, name, "inspect-wait")) return .inspect_wait;
    if (std.mem.eql(u8, name, "inspect-brk")) return .inspect_brk;
    return null;
}

fn inspectorFromFlag(value: []const u8) ?MainProcessInspector {
    const names = [_][]const u8{ "--inspect", "--inspect-wait", "--inspect-brk" };
    inline for (names) |name| {
        if (std.mem.eql(u8, value, name)) {
            return .{ .mode = inspectorModeFromName(name[2..]).? };
        }
        if (value.len > name.len and value[name.len] == '=' and std.mem.startsWith(u8, value, name)) {
            const address = std.mem.trim(u8, value[name.len + 1 ..], " \r\n\t");
            return .{
                .mode = inspectorModeFromName(name[2..]).?,
                .address = if (address.len == 0) null else address,
            };
        }
    }
    return null;
}

fn inspectorSelectionFromCli(args: []const [:0]const u8) !InspectorSelection {
    var selected: InspectorSelection = .unspecified;
    for (args) |arg_z| {
        const arg: []const u8 = arg_z;
        const next: ?InspectorSelection = if (std.mem.eql(u8, arg, "--no-inspect"))
            .disabled
        else if (inspectorFromFlag(arg)) |inspector|
            .{ .enabled = inspector }
        else
            null;

        if (next) |selection| {
            switch (selected) {
                .unspecified => selected = selection,
                else => return error.ConflictingInspectorOptions,
            }
        }
    }
    return selected;
}

fn inspectorSelectionFromEnvironment(environ_map: *const std.process.Environ.Map) InspectorSelection {
    const raw = environ_map.get("ELECTROBUN_INSPECT") orelse return .unspecified;
    const value = std.mem.trim(u8, raw, " \r\n\t");
    if (value.len == 0 or
        std.mem.eql(u8, value, "0") or
        std.ascii.eqlIgnoreCase(value, "false") or
        std.ascii.eqlIgnoreCase(value, "off"))
    {
        return .disabled;
    }
    if (std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true")) {
        return .{ .enabled = .{ .mode = .inspect } };
    }
    if (inspectorFromFlag(value)) |inspector| return .{ .enabled = inspector };
    return .{ .enabled = .{ .mode = .inspect, .address = value } };
}

fn inspectorSelectionFromConfig(root: std.json.Value) !InspectorSelection {
    const runtime = getObjectField(root, "runtime") orelse return .unspecified;
    const value = runtime.get("mainProcessInspector") orelse return .unspecified;
    switch (value) {
        .bool => |enabled| return if (enabled)
            .{ .enabled = .{ .mode = .inspect } }
        else
            .disabled,
        .string => |raw| {
            const text = std.mem.trim(u8, raw, " \r\n\t");
            if (text.len == 0) return .disabled;
            if (inspectorFromFlag(text)) |inspector| return .{ .enabled = inspector };
            return .{ .enabled = .{ .mode = .inspect, .address = text } };
        },
        .object => |object| {
            const mode_name = getStringFieldFromObject(object, "mode") orelse "inspect";
            const mode = inspectorModeFromName(mode_name) orelse return error.InvalidInspectorMode;
            var address: ?[]const u8 = null;
            if (getStringFieldFromObject(object, "address")) |raw| {
                const text = std.mem.trim(u8, raw, " \r\n\t");
                if (text.len > 0) address = text;
            }
            return .{ .enabled = .{ .mode = mode, .address = address } };
        },
        else => return error.InvalidInspectorConfig,
    }
}

fn resolvedInspectorSelection(
    root: std.json.Value,
    args: []const [:0]const u8,
    environ_map: *const std.process.Environ.Map,
) !?MainProcessInspector {
    const selections = [_]InspectorSelection{
        try inspectorSelectionFromCli(args),
        inspectorSelectionFromEnvironment(environ_map),
        try inspectorSelectionFromConfig(root),
    };
    for (selections) |selection| switch (selection) {
        .unspecified => {},
        .disabled => return null,
        .enabled => |inspector| return inspector,
    };
    return null;
}

fn mainProcessSupportsInspector(main_process: MainProcess) bool {
    return main_process == .bun or main_process == .cottontail;
}

fn resolveMainProcessInspectorForRun(
    ctx: *const Context,
    root: std.json.Value,
    args: []const [:0]const u8,
) !?MainProcessInspector {
    const inspector = resolvedInspectorSelection(root, args, ctx.environ_map) catch |err| {
        ctx.writeStderr("hutch electrobun: invalid main-process inspector configuration: {s}\n", .{@errorName(err)});
        return err;
    };
    const main_process = try getMainProcess(root);
    if (inspector != null and try bunAotEnabled(root)) {
        ctx.writeStderr("hutch electrobun: Bun AOT builds omit the inspector. Use --no-inspect or disable build.bun.aot to debug the main process.\n", .{});
        return error.UnsupportedMainProcessInspector;
    }
    if (inspector != null and !mainProcessSupportsInspector(main_process)) {
        ctx.writeStderr(
            "hutch electrobun: main-process inspection is supported for Bun and Cottontail, not {s}\n",
            .{mainProcessName(main_process)},
        );
        return error.UnsupportedMainProcessInspector;
    }
    return inspector;
}

fn inspectorEnvironmentValue(
    allocator: std.mem.Allocator,
    inspector: MainProcessInspector,
) ![]const u8 {
    const address = inspector.address orelse "127.0.0.1:6499";
    return switch (inspector.mode) {
        .inspect => try allocator.dupe(u8, address),
        .inspect_wait => try std.fmt.allocPrint(allocator, "{s}?wait=1", .{address}),
        .inspect_brk => try std.fmt.allocPrint(allocator, "{s}?break=1", .{address}),
    };
}

fn buildBuiltAppLaunchCommand(
    allocator: std.mem.Allocator,
    main_process: MainProcess,
    launcher_path: []const u8,
    inspector: ?MainProcessInspector,
) !BuiltAppLaunchCommand {
    if (inspector != null and !mainProcessSupportsInspector(main_process)) {
        return error.UnsupportedMainProcessInspector;
    }
    return .{
        .argv = .{launcher_path},
        .bun_inspect = if (inspector) |configured|
            try inspectorEnvironmentValue(allocator, configured)
        else
            null,
        .force_console = inspector != null,
    };
}

fn environmentFlagEnabled(environ_map: *const std.process.Environ.Map, name: []const u8) bool {
    const value = environ_map.get(name) orelse return false;
    return std.mem.eql(u8, value, "1") or
        std.ascii.eqlIgnoreCase(value, "true") or
        std.ascii.eqlIgnoreCase(value, "yes");
}

fn resolvePathForCwd(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) {
        return try allocator.dupe(u8, path);
    }
    return try std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator);
}

fn pathExists(io: std.Io, absolute_path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io, absolute_path, .{}) catch return false;
    return true;
}

fn loadConfig(ctx: *const Context, build_env: BuildEnvironment) !CommandContext {
    const runtime = try resolveHelperRuntime(ctx);
    defer runtime.close(ctx.io);
    const tmp_dir = try ensureCliTempDir(ctx);
    const config_source_path = findConfigPath(ctx);
    const empty_config_path = try std.fs.path.join(ctx.allocator, &.{ tmp_dir, "electrobun-config.empty.mjs" });
    const wrapper_path = try std.fs.path.join(ctx.allocator, &.{ tmp_dir, "electrobun-config.loader.mjs" });

    const config_module_path = config_source_path orelse blk: {
        try std.Io.Dir.cwd().writeFile(ctx.io, .{
            .sub_path = empty_config_path,
            .data = "export default {};\n",
        });
        break :blk empty_config_path;
    };

    const config_module_literal = try jsonStringLiteral(ctx, config_module_path);

    const helper_source = try std.mem.replaceOwned(
        u8,
        ctx.allocator,
        load_config_template,
        "__MODULE_NAME__",
        config_module_literal,
    );

    var env_map = std.process.Environ.Map.init(ctx.allocator);
    defer env_map.deinit();
    try inheritCurrentEnvironmentFromContext(ctx, &env_map);
    try env_map.put("ELECTROBUN_BUILD_ENV", buildEnvironmentName(build_env));
    try env_map.put("ELECTROBUN_OS", osName());
    try env_map.put("ELECTROBUN_ARCH", ctx.target.archName());
    try env_map.put("ELECTROBUN_HOST_ARCH", archName());

    const env_arg = try std.fmt.allocPrint(ctx.allocator, "--env={s}", .{buildEnvironmentName(build_env)});
    var arguments: std.ArrayList([]const u8) = .empty;
    defer arguments.deinit(ctx.allocator);
    var child_environment = if (runtime.kind == .bun)
        try config_runtime.environment(ctx.allocator, &env_map)
    else
        try env_map.clone(ctx.allocator);
    defer child_environment.deinit();

    const source = if (runtime.kind == .bun) source: {
        const bunfig_path = try std.fs.path.join(ctx.allocator, &.{ tmp_dir, "electrobun-config.bunfig.toml" });
        try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = bunfig_path, .data = "" });
        try arguments.appendSlice(ctx.allocator, try config_runtime.bunArguments(ctx.allocator, runtime.executable, wrapper_path, bunfig_path));
        const restore_environment = try config_runtime.restorationSource(ctx.allocator, &env_map);
        // Restore the caller's environment after Bun startup, before the
        // dynamic config import. Expose only the public config argv.
        break :source try std.fmt.allocPrint(
            ctx.allocator,
            "process.argv = [process.argv[0], {s}, {s}];\n" ++
                "if (Array.isArray(process.execArgv)) process.execArgv.splice(0);\n{s}{s}",
            .{ config_module_literal, try jsonStringLiteral(ctx, env_arg), restore_environment, helper_source },
        );
    } else source: {
        try arguments.appendSlice(ctx.allocator, &.{ runtime.executable, wrapper_path });
        break :source helper_source;
    };
    try arguments.append(ctx.allocator, env_arg);
    {
        const loader_permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else @fromBackingInt(@intCast(0o600));
        const loader_file = try std.Io.Dir.cwd().createFile(ctx.io, wrapper_path, .{ .truncate = true, .permissions = loader_permissions });
        defer loader_file.close(ctx.io);
        if (comptime builtin.os.tag != .windows) {
            // Reused loader files must also become private before restored runtime
            // options from the caller's environment are written into them.
            try loader_file.setPermissions(ctx.io, loader_permissions);
        }
        try loader_file.writeStreamingAll(ctx.io, source);
    }

    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = arguments.items,
        .cwd = .{ .path = tmp_dir },
        .environ_map = &child_environment,
        .create_no_window = true,
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);

    if (termExitCode(result.term) != 0) {
        if (result.stderr.len > 0) ctx.writeStderr("{s}", .{result.stderr});
        return error.ConfigLoadFailed;
    }

    const trimmed = std.mem.trim(u8, result.stdout, " \r\n\t");
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, trimmed, .{});
    if (parsed == .object and parsed.object.get("electrobun") != null) {
        ctx.writeStderr(
            "hutch electrobun: electrobun.version belongs in hutch.config.ts; remove electrobun from electrobun.config.ts\n",
            .{},
        );
        return error.ElectrobunProductConfigMovedToHutch;
    }
    validateRemovedBunVersionConfig(parsed) catch |err| {
        ctx.writeStderr(
            "hutch electrobun: build.bunVersion and build.bunnyBun were removed in v2; delete them because hutch.config.ts pins the exact Electrobun devkit and Bun runtime\n",
            .{},
        );
        return err;
    };
    const main_process = getMainProcess(parsed) catch |err| {
        ctx.writeStderr(
            "hutch electrobun: build.mainProcess must be bun, cottontail, spark, zig, rust, go, or odin\n",
            .{},
        );
        return err;
    };
    _ = bunAotEnabled(parsed) catch |err| {
        ctx.writeStderr("hutch electrobun: build.bun.aot must be a boolean. Enable it only for a Bun main process without external packages.\n", .{});
        return err;
    };
    _ = sparkTreeshakeEnabled(parsed) catch |err| {
        ctx.writeStderr("hutch electrobun: build.spark.treeshake must be a boolean. Enable it only for a Spark main process.\n", .{});
        return err;
    };

    if (main_process == .spark or main_process == .hop) {
        _ = sparkOptimization(parsed, main_process) catch |err| {
            ctx.writeStderr("hutch electrobun: build.{s}.optimize must be releaseSmall or releaseFast\n", .{mainProcessName(main_process)});
            return err;
        };
    }

    return .{
        .raw_json = try ctx.allocator.dupe(u8, trimmed),
        .helpers = try resolveSidecars(ctx, parsed),
        .root = parsed,
        .build_env = build_env,
    };
}

fn resolveSidecars(ctx: *const Context, root: std.json.Value) ![]const sidecars.Plan {
    const build = getObjectField(root, "build") orelse return &.{};
    return sidecars.resolve(ctx.allocator, ctx.target, build.get("sidecars")) catch |err| {
        ctx.writeStderr("hutch electrobun: invalid build.sidecars declaration for {s}-{s}: {t}\n", .{ ctx.target.osName(), ctx.target.archName(), err });
        return err;
    };
}

fn loadConfigAfterProductDevkit(ctx: *const Context, build_env: BuildEnvironment) !CommandContext {
    const build_lock = try acquireProjectBuildLock(ctx);
    defer build_lock.close(ctx.io);
    var locked_ctx = projectBuildLockContext(ctx);
    // Keep the core release attached from resolution through devkit loading,
    // projection, and the configuration process that consumes the projection.
    const graph_lock = try managed_store.acquireUsageLock(locked_ctx.init, locked_ctx.allocator);
    defer graph_lock.close(ctx.io);
    _ = try resolveProductPlatformPaths(&locked_ctx);
    return loadConfig(&locked_ctx, build_env);
}

fn loadConfigForPreparedOperation(ctx: *const Context, build_env: BuildEnvironment) !CommandContext {
    // The operation immediately revalidates and, when necessary, refreshes
    // the projection while holding the project build lock. A same-version
    // projection is already sufficient to evaluate application configuration;
    // avoiding an eager refresh here keeps a queued build from replacing the
    // SDK beneath the currently active build.
    if (projectedDevkitMatchesProductVersion(ctx)) return loadConfig(ctx, build_env);
    return loadConfigAfterProductDevkit(ctx, build_env);
}

fn projectedDevkitMatchesProductVersion(ctx: *const Context) bool {
    const expected_version = ctx.electrobun_version orelse return false;
    const metadata_path = std.fs.path.join(
        ctx.allocator,
        &.{ ctx.project_root, ".hutch", "devkit", "projection.json" },
    ) catch return false;
    const source = std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        metadata_path,
        ctx.allocator,
        .limited(128 * 1024),
    ) catch return false;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, source, .{
        .duplicate_field_behavior = .@"error",
    }) catch return false;
    const product = getObjectField(parsed, "product") orelse return false;
    const version = getStringFieldFromObject(product, "version") orelse return false;
    const target = getObjectField(parsed, "target") orelse return false;
    const target_arch = getStringFieldFromObject(target, "arch") orelse return false;
    return std.mem.eql(u8, version, expected_version) and std.mem.eql(u8, target_arch, ctx.target.archName());
}

fn prepareProject(ctx: *const Context, config: CommandContext) !void {
    const helper_runtime = try resolveHelperRuntime(ctx);
    defer helper_runtime.close(ctx.io);
    const main_process = try getMainProcess(config.root);
    var needs_cottontail = main_process == .cottontail;
    for (config.helpers) |helper| {
        if (helper.runtime == .cottontail) needs_cottontail = true;
        if (helper.runtime != .binary) try validateBuildTarget(ctx, helper.config);
    }
    const local_cottontail = if (needs_cottontail)
        try configuredBundledCottontailOverride(ctx, config.build_env)
    else
        null;
    if (main_process == .zig) {
        try validateProjectZigConfig(ctx, config.root);
        _ = try requireProjectZigBuildFile(ctx);
    }

    // Release resolution acquires the managed-store graph internally. Resolve
    // a devkit-pinned app-runtime Cottontail before taking the graph lock used
    // to publish the complete project dependency snapshot, and retain its
    // object lease across that gap. The selected helper runtime remains a
    // separate dependency below. Explicit local-runtime builds do not resolve
    // or register the published app runtime they will not bundle.
    var bundled_cottontail: ?BundledCottontail = null;
    var pinned_cottontail = false;
    if (needs_cottontail and local_cottontail == null) {
        const pinned_cottontail_version = blk: {
            const product_graph = try managed_store.acquireUsageLock(ctx.init, ctx.allocator);
            defer product_graph.close(ctx.io);
            const paths = try getPlatformPathsUnderGraph(ctx, config.root);
            const devkit = paths.devkit orelse return error.ElectrobunDevkitNotResolved;
            break :blk devkit.toolchains.cottontail;
        };
        if (pinned_cottontail_version) |pinned| {
            bundled_cottontail = try resolvePinnedBundledCottontailBinary(ctx, pinned);
            pinned_cottontail = true;
        } else {
            try requireNativeCottontailFallback(ctx);
            const runtime = try resolveCottontailRuntime(ctx);
            bundled_cottontail = .{ .executable = runtime.executable, .lease = runtime.lease };
        }
    }
    defer if (bundled_cottontail) |bundled| {
        if (bundled.lease) |lease| lease.close(ctx.io);
    };

    const graph_lock = try managed_store.acquireUsageLock(ctx.init, ctx.allocator);
    defer graph_lock.close(ctx.io);

    // Do not reuse paths observed before the graph-lock gap above. Revalidate
    // the devkit and platform artifacts under the lock that commits their
    // reachability snapshot.
    const platform_paths = try getPlatformPathsUnderGraph(ctx, config.root);
    if (try bunAotEnabled(config.root)) {
        const kit = platform_paths.devkit orelse return error.ElectrobunDevkitNotResolved;
        try validateBunAotToolchain(ctx, config.root, kit);
    }
    var objects: std.ArrayList(managed_store.ManagedObject) = .empty;
    if (platform_paths.devkit) |devkit| {
        const managed = try managed_store.managedElectrobunObjects(
            ctx.init,
            ctx.allocator,
            devkit.root,
            devkit.version,
            devkit.source_manifest_sha256,
            bundleUsesCef(config.root),
        );
        for (managed) |object| {
            if (object) |value| try objects.append(ctx.allocator, value);
        }
    }
    if (platform_paths.host_devkit) |host_devkit| {
        const managed = try managed_store.managedElectrobunObjects(
            ctx.init,
            ctx.allocator,
            host_devkit.root,
            host_devkit.version,
            host_devkit.source_manifest_sha256,
            false,
        );
        for (managed) |object| {
            if (object) |value| try appendManagedObjectIfDistinct(ctx.allocator, &objects, value);
        }
    }
    if (try managed_store.managedReleaseObject(
        ctx.init,
        ctx.allocator,
        .hutch,
        ctx.self_exe_path,
    )) |object| try objects.append(ctx.allocator, object);
    switch (helper_runtime.kind) {
        .bun => if (try managed_store.managedToolchainObject(ctx.init, ctx.allocator, .bun, .{
            .binary = helper_runtime.executable,
            .root = helper_runtime.root,
            .version = helper_runtime.version orelse return error.MissingBunRuntimeVersion,
            .system = helper_runtime.local,
        })) |object| try appendManagedObjectIfDistinct(ctx.allocator, &objects, object),
        .cottontail => if (try managed_store.managedReleaseObject(
            ctx.init,
            ctx.allocator,
            .cottontail,
            helper_runtime.root orelse helper_runtime.executable,
        )) |object| try appendManagedObjectIfDistinct(ctx.allocator, &objects, object),
    }
    try appendRuntimeDependencies(ctx, &objects, platform_paths, config.root, bundled_cottontail, pinned_cottontail);
    for (config.helpers) |helper| {
        if (helper.runtime != .binary) try appendRuntimeDependencies(ctx, &objects, platform_paths, helper.config, bundled_cottontail, pinned_cottontail);
    }
    try managed_store.registerPreparedProject(ctx.init, ctx.allocator, ctx.project_root, objects.items);
}

fn appendRuntimeDependencies(ctx: *const Context, objects: *std.ArrayList(managed_store.ManagedObject), platform_paths: PlatformPaths, root: std.json.Value, bundled_cottontail: ?BundledCottontail, pinned_cottontail: bool) !void {
    const main_process = try getMainProcess(root);
    switch (main_process) {
        .spark, .hop => if (try sparkOptimization(root, main_process) == .releaseFast) {
            // Older devkits do not have an AOT runner. Diagnose that before
            // resolving a host toolchain that they cannot use.
            _ = try sparkCompilerPaths(ctx, root, platform_paths, .releaseFast);
            try appendManagedToolchain(ctx, objects, .zig, try resolveBuildToolchainUnderGraph(ctx, root, platform_paths, .zig));
        },
        .zig => try appendManagedToolchain(ctx, objects, .zig, try resolveBuildToolchainUnderGraph(ctx, root, platform_paths, .zig)),
        .rust => try appendManagedToolchain(ctx, objects, .rust, try resolveBuildToolchainUnderGraph(ctx, root, platform_paths, .rust)),
        .go => {
            try appendManagedToolchain(ctx, objects, .go, try resolveBuildToolchainUnderGraph(ctx, root, platform_paths, .go));
            if (builtin.os.tag == .windows) {
                try appendManagedToolchain(ctx, objects, .zig, try resolveBuildToolchainUnderGraph(ctx, root, platform_paths, .zig));
            }
        },
        .odin => try appendManagedToolchain(ctx, objects, .odin, try resolveBuildToolchainUnderGraph(ctx, root, platform_paths, .odin)),
        .bun => {
            const devkit = platform_paths.devkit orelse return error.ElectrobunDevkitNotResolved;
            // Historical schema-1 devkits carry their exact Bun executable
            // inside the already-registered Electrobun core object.
            if (devkit.runtime.bun == null) {
                try appendManagedToolchain(ctx, objects, .bun, try resolveBundledBunToolchainUnderGraph(ctx, root, platform_paths));
            }
        },
        .cottontail => if (bundled_cottontail) |bundled| {
            const object = try managed_store.managedReleaseObject(
                ctx.init,
                ctx.allocator,
                .cottontail,
                bundled.executable,
            );
            if (object) |managed| {
                try appendManagedObjectIfDistinct(ctx.allocator, objects, managed);
            } else if (pinned_cottontail) {
                return error.BundledCottontailManagedObjectMissing;
            }
        },
    }
}

fn appendManagedObjectIfDistinct(
    allocator: std.mem.Allocator,
    objects: *std.ArrayList(managed_store.ManagedObject),
    object: managed_store.ManagedObject,
) !void {
    for (objects.items) |existing| {
        if (std.mem.eql(u8, existing.relative_root, object.relative_root)) return;
    }
    try objects.append(allocator, object);
}

fn prepareProjectWithBuildLock(ctx: *const Context, config: CommandContext) !void {
    const build_lock = try acquireProjectBuildLock(ctx);
    defer build_lock.close(ctx.io);
    try prepareProjectForCommand(ctx, config);
}

fn prepareProjectForCommand(ctx: *const Context, config: CommandContext) !void {
    try prepareProject(ctx, config);
    pruneAutomaticOnce(ctx);
}

fn appendManagedToolchain(
    ctx: *const Context,
    objects: *std.ArrayList(managed_store.ManagedObject),
    kind: toolchain_store.Kind,
    leased: toolchain_store.LeasedResolution,
) !void {
    defer leased.close(ctx.io);
    if (try managed_store.managedToolchainObject(ctx.init, ctx.allocator, kind, leased.resolution)) |object| {
        try appendManagedObjectIfDistinct(ctx.allocator, objects, object);
    }
}

fn openProjectBuildLocks(
    ctx: *const Context,
    options: std.Io.Dir.OpenOptions,
) !std.Io.Dir {
    var state = try project_state.open(ctx.io, ctx.project_root, .create, .{});
    defer state.close(ctx.io);
    return project_state.openChild(ctx.io, state, "locks", .create, options);
}

fn acquireProjectBuildLock(ctx: *const Context) !std.Io.File {
    if (ctx.environ_map.get(build_lock_environment_variable)) |owner| {
        if (owner.len == 0) return error.InvalidElectrobunBuildLockMarker;
        ctx.writeStderr(
            "hutch electrobun: a hook cannot recursively build or run Electrobun while a project build lock is held\n",
            .{},
        );
        return error.RecursiveElectrobunBuild;
    }

    var locks = try openProjectBuildLocks(ctx, .{});
    defer locks.close(ctx.io);

    // Create the persistent lock inode once with O_EXCL. In particular, this
    // avoids Darwin's documented create-without-O_EXCL race. Never unlink the
    // inode: all Hutch processes must coordinate on this exact file.
    const initializer: ?std.Io.File = locks.createFile(ctx.io, "electrobun-build.lock", .{
        .read = true,
        .truncate = false,
        .exclusive = true,
    }) catch |err| switch (err) {
        error.PathAlreadyExists => null,
        else => return err,
    };
    if (initializer) |file| file.close(ctx.io);

    return file_locks.openNonblocking(
        ctx.io,
        locks,
        "electrobun-build.lock",
        .read_write,
        .exclusive,
    ) catch |err| switch (err) {
        error.WouldBlock => {
            // Never wait for the project lock while retaining a managed object
            // lease. A cold peer can hold this lock while taking the same
            // object's exclusive publication lock, so the reverse order would
            // deadlock. Preparation after the wait revalidates and re-leases
            // the invalidated devkit before using it again.
            suspendManagedRootLeasesBeforeProjectBuildLockWait(ctx);
            ctx.writeStdout("[electrobun] Waiting for the project build lock...\n", .{});
            return file_locks.openBlocking(
                ctx.io,
                locks,
                "electrobun-build.lock",
                .read_write,
                .exclusive,
            );
        },
        else => return err,
    };
}

fn suspendManagedRootLeasesBeforeProjectBuildLockWait(ctx: *const Context) void {
    const managed_leases = ctx.managed_root_leases orelse return;
    var suspended = false;
    for (managed_leases.items) |*managed| {
        if (managed.lease) |lease| {
            lease.close(ctx.io);
            managed.lease = null;
            suspended = true;
        }
    }
    if (suspended) {
        if (ctx.cached_managed_devkit) |cached| cached.* = null;
    }
}

fn projectBuildLockContext(ctx: *const Context) Context {
    var locked = ctx.*;
    locked.build_lock_key = ctx.project_root;
    return locked;
}

fn openProjectBuildReaders(
    ctx: *const Context,
    mode: project_state.OpenMode,
    options: std.Io.Dir.OpenOptions,
) !std.Io.Dir {
    var locks = try openProjectBuildLocks(ctx, .{});
    defer locks.close(ctx.io);
    return project_state.openChild(ctx.io, locks, "electrobun-readers", mode, options);
}

// The caller must hold the project build lock while publishing a reader. This
// makes the transition from a completed build to a live app gap-free without
// depending on platform-specific advisory-lock conversion semantics.
fn acquireProjectBuildReadLease(ctx: *const Context) !BuildReadLease {
    var readers = try openProjectBuildReaders(ctx, .create, .{});
    defer readers.close(ctx.io);

    for (0..32) |_| {
        var random: [12]u8 = undefined;
        ctx.io.random(&random);
        const suffix = std.fmt.bytesToHex(random, .lower);
        const lease_name = try std.fmt.allocPrint(ctx.allocator, "{s}.lease", .{suffix});
        const file = readers.createFile(ctx.io, lease_name, .{
            .read = true,
            .truncate = false,
            .exclusive = true,
            .lock = .exclusive,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return .{ .file = file };
    }
    return error.BuildReadLeaseNameCollision;
}

// The caller holds the project build lock, so no new readers can appear while
// this drains live apps. An unlocked lease belongs to a crashed supervisor and
// is removed before the destructive build begins.
fn waitForProjectBuildReaders(ctx: *const Context) !void {
    var readers = openProjectBuildReaders(ctx, .existing, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer readers.close(ctx.io);

    var leases: std.ArrayList(?[]const u8) = .empty;
    {
        var iterator = readers.iterate();
        while (try iterator.next(ctx.io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".lease")) continue;
            if (entry.kind != .file and entry.kind != .unknown) return error.InvalidBuildReadLease;
            try leases.append(ctx.allocator, try ctx.allocator.dupe(u8, entry.name));
        }
    }

    // Only the writer mutates the lease namespace, and only after closing the
    // iterator. Readers merely release their OS lock, leaving a tombstone for
    // this stable snapshot to collect under the gate.
    var remaining = leases.items.len;
    var announced = false;
    while (remaining > 0) {
        var active = false;
        for (leases.items) |*lease| {
            const lease_name = lease.* orelse continue;
            const stale = file_locks.openNonblocking(
                ctx.io,
                readers,
                lease_name,
                .read_write,
                .exclusive,
            ) catch |err| switch (err) {
                error.WouldBlock => {
                    active = true;
                    continue;
                },
                error.FileNotFound => {
                    lease.* = null;
                    remaining -= 1;
                    continue;
                },
                else => return err,
            };
            stale.close(ctx.io);
            readers.deleteFile(ctx.io, lease_name) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
            lease.* = null;
            remaining -= 1;
        }
        if (!active) continue;
        if (!announced) {
            ctx.writeStdout("[electrobun] Waiting for the project build lock...\n", .{});
            announced = true;
        }
        std.Io.sleep(ctx.io, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
    }
}

fn validateBuildLockIsolation(ctx: *const Context, config: CommandContext) !void {
    const state_root = try std.fs.path.resolve(ctx.allocator, &.{ ctx.project_root, ".hutch" });
    const build_root = try std.fs.path.resolve(ctx.allocator, &.{try buildOutputRoot(ctx, config)});
    const artifact_root = try std.fs.path.resolve(ctx.allocator, &.{try artifactOutputRoot(ctx, config.root)});
    if (projectPathsOverlap(state_root, build_root) or projectPathsOverlap(state_root, artifact_root)) {
        ctx.writeStderr(
            "hutch electrobun: buildFolder and artifactFolder must not overlap the reserved .hutch state directory\n",
            .{},
        );
        return error.BuildOutputOverlapsHutchState;
    }
}

fn projectPathsOverlap(left: []const u8, right: []const u8) bool {
    return projectPathContains(left, right) or projectPathContains(right, left);
}

fn projectPathContains(parent: []const u8, child: []const u8) bool {
    if (parent.len > child.len or !projectPathsEqual(parent, child[0..parent.len])) return false;
    return parent.len == child.len or std.fs.path.isSep(child[parent.len]);
}

fn projectPathsEqual(left: []const u8, right: []const u8) bool {
    return if (builtin.os.tag == .windows or builtin.os.tag == .macos)
        std.ascii.eqlIgnoreCase(left, right)
    else
        std.mem.eql(u8, left, right);
}

fn runBuild(ctx: *const Context, config: CommandContext) !void {
    try validateBuildTarget(ctx, config.root);
    try validateOutputConfiguration(ctx, config);
    try validateBuildLockIsolation(ctx, config);
    const build_lock = try acquireProjectBuildLock(ctx);
    defer build_lock.close(ctx.io);
    try prepareProjectForCommand(ctx, config);
    try waitForProjectBuildReaders(ctx);

    var locked_ctx = projectBuildLockContext(ctx);
    try runBuildUnlocked(&locked_ctx, config);
}

fn runBuildUnlocked(ctx: *const Context, config: CommandContext) !void {
    // Validate the installed release settings before removing a usable build.
    const distribution = distributionTarget(config) catch |err| {
        if (err == error.PortableConflictsWithFlatpak)
            ctx.writeStderr("hutch electrobun: build.linux.packageTarget \"portable\" and Flatpak require separate builds. Disable build.linux.flatpak.enabled or remove packageTarget.\n", .{});
        return err;
    };
    _ = try releaseFeedName(config.root);
    _ = try releaseUpdateProxy(config.root);
    if (try windowsSigningConfig(ctx, config)) |signing| {
        windows_signing.preflight(windowsSigningRuntime(ctx), signing) catch |err| {
            ctx.writeStderr("hutch electrobun: Windows signing prerequisites failed: {t}. Install Windows SDK SignTool or set ELECTROBUN_WINDOWS_SIGNTOOL; Azure also needs ELECTROBUN_WINDOWS_SIGNING_DLIB.\n", .{err});
            return err;
        };
    }
    const build_root = try buildOutputRoot(ctx, config);
    try recreateDirWithin(ctx, ctx.project_root, build_root);

    try runHook(ctx, config, "preBuild", null);

    const main_process = try getMainProcess(config.root);
    switch (main_process) {
        .bun, .cottontail, .spark, .hop, .zig, .rust, .go, .odin => try buildBundledElectrobunApp(ctx, config),
    }

    if (config.build_env == .dev) {
        if (builtin.os.tag == .linux and flatpakEnabled(config.root)) {
            const bundle = try appBundlePaths(ctx, config);
            const payload_path = try stageFlatpakPayload(ctx, bundle, try getPlatformPaths(ctx, config.root));
            defer deleteTreeWithin(ctx, bundle.build_root, payload_path) catch {};
            try writeFlatpakOutput(ctx, config, payload_path, .{});
        }
        try runHook(ctx, config, "postPackage", null);
        if (builtin.os.tag == .macos and (main_process == .spark or main_process == .hop)) {
            // The launcher's standalone linker signature cannot seal the app's
            // Info.plist or resources. Seal the final dev bundle after hooks.
            const bundle = try appBundlePaths(ctx, config);
            try sealLocalMacApp(ctx, bundle.bundle_root);
        }
        ctx.writeStdout("electrobun build complete: {s}\n", .{build_root});
        return;
    }

    if (distribution) |target| {
        try packageExternal(ctx, config, target);
        try runHook(ctx, config, "postPackage", null);
        return;
    }

    // Expanded output is the payload itself. Let postWrap finish that tree
    // before its hash, signature and update archive are finalized.
    const expanded = try expandedMacosBundle(config.root);
    if (expanded) try runPostWrapHook(ctx, config, try appBundlePaths(ctx, config));
    const release_state = try prepareRelease(ctx, config);
    if (!expanded) try runPostWrapHook(ctx, config, release_state.bundle);
    try finishRelease(ctx, config, release_state);
    try runHook(ctx, config, "postPackage", null);

    ctx.writeStdout("electrobun build complete: {s}\n", .{build_root});
}

fn runPostWrapHook(ctx: *const Context, config: CommandContext, bundle: AppBundlePaths) !void {
    var wrapper_env = std.process.Environ.Map.init(ctx.allocator);
    defer wrapper_env.deinit();
    try wrapper_env.put("ELECTROBUN_WRAPPER_BUNDLE_PATH", bundle.bundle_root);
    try runHook(ctx, config, "postWrap", &wrapper_env);
}

const PackageTarget = enum { portable, msix, pkg };

fn packageTarget(root: std.json.Value, os: std.Target.Os.Tag) !?PackageTarget {
    const build = getObjectField(root, "build") orelse return null;
    const platform = getObjectFieldFromObject(build, switch (os) {
        .windows => "win",
        .macos => "mac",
        .linux => "linux",
        else => return null,
    }) orelse return null;
    const value = platform.get("packageTarget") orelse return null;
    if (value != .string) return error.InvalidPackageTarget;
    const target = std.meta.stringToEnum(PackageTarget, value.string) orelse return error.InvalidPackageTarget;
    if (target == .pkg and os != .macos) return error.InvalidPackageTarget;
    if (target == .msix and os != .windows) return error.InvalidPackageTarget;
    return target;
}

fn distributionTarget(config: CommandContext) !?PackageTarget {
    if (config.build_env == .dev) return null;
    const target = try packageTarget(config.root, builtin.os.tag);
    if (target == .portable and builtin.os.tag == .linux and flatpakEnabled(config.root)) return error.PortableConflictsWithFlatpak;
    return target;
}

fn packageUpdateAuthority(target: PackageTarget) []const u8 {
    return if (target == .portable) "none" else "external";
}

test "alternative package targets are explicit and platform-specific" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "portable", "msix", "pkg", "unknown" }) |name| {
        const json = try std.fmt.allocPrint(a, "{{\"build\":{{\"win\":{{\"packageTarget\":\"{s}\"}},\"mac\":{{\"packageTarget\":\"{s}\"}},\"linux\":{{\"packageTarget\":\"{s}\"}}}}}}", .{ name, name, name });
        const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
        if (std.mem.eql(u8, name, "portable") or std.mem.eql(u8, name, "msix")) {
            try std.testing.expectEqualStrings(name, @tagName((try packageTarget(root, .windows)).?));
        } else try std.testing.expectError(error.InvalidPackageTarget, packageTarget(root, .windows));
        if (std.mem.eql(u8, name, "portable") or std.mem.eql(u8, name, "pkg")) {
            try std.testing.expectEqualStrings(name, @tagName((try packageTarget(root, .macos)).?));
        } else try std.testing.expectError(error.InvalidPackageTarget, packageTarget(root, .macos));
        if (std.mem.eql(u8, name, "portable")) {
            try std.testing.expectEqual(PackageTarget.portable, (try packageTarget(root, .linux)).?);
        } else try std.testing.expectError(error.InvalidPackageTarget, packageTarget(root, .linux));
        try std.testing.expect(try distributionTarget(.{ .root = root, .raw_json = json, .build_env = .dev }) == null);
    }
}

test "portable scenes ignore the installed release feed and dev builds ignore packageTarget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"build":{"spark":{"treeshake":true,"managedUpdateControls":true},
        \\"mac":{"packageTarget":"portable"},"linux":{"packageTarget":"portable"},
        \\"win":{"packageTarget":"portable"}},"release":{"managed":{"appId":"example"}}}
    ;
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{});
    var config = CommandContext{ .root = root, .raw_json = json, .build_env = .canary };
    try std.testing.expectEqual(PackageTarget.portable, (try distributionTarget(config)).?);
    try std.testing.expect(try sparkSceneConflict(config) == null);
    config.build_env = .dev;
    try std.testing.expect(try distributionTarget(config) == null);
    try std.testing.expectEqualStrings("managed release updates", (try sparkSceneConflict(config)).?);
}

test "a portable Linux release cannot silently discard an enabled Flatpak build" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"build":{"linux":{"packageTarget":"portable","flatpak":{"enabled":true}}}}
    ;
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{});
    try std.testing.expectError(error.PortableConflictsWithFlatpak, distributionTarget(.{ .root = root, .raw_json = json, .build_env = .canary }));
}

fn packageInput(ctx: *const Context, platform: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const input = getStringFieldFromObject(platform, key) orelse return error.MissingPackageInput;
    if (input.len == 0) return error.MissingPackageInput;
    const path = try absoluteProjectPath(ctx, input);
    const stat = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return error.MissingPackageInput;
    const assets = std.mem.eql(u8, key, "msixAssets");
    if ((assets and stat.kind != .directory) or (!assets and stat.kind != .file)) return error.InvalidPackageInput;
    return std.Io.Dir.cwd().realPathFileAlloc(ctx.io, path, ctx.allocator);
}

// These targets own their entire distribution. Never generate a managed
// installer, self-update feed or patch for an externally installed app.
fn packageExternal(ctx: *const Context, config: CommandContext, target: PackageTarget) !void {
    const platform = platformBuildObject(config.root).?;
    const bundle = try appBundlePaths(ctx, config);
    const app = try artifactAppFileName(ctx, config);
    const a = ctx.allocator;
    switch (target) {
        .portable => if (builtin.os.tag == .windows) {
            const filename = try std.mem.concat(a, u8, &.{ app, ".exe" });
            try copyPathWithin(ctx, bundle.bundle_root, try std.fs.path.join(a, &.{ bundle.exec_dir, launcherFileName() }), try safeOutputJoin(ctx, bundle.bundle_root, filename));
        },
        .msix => {
            try copyPathWithin(ctx, bundle.bundle_root, try packageInput(ctx, platform, "msixManifest"), try safeOutputJoin(ctx, bundle.bundle_root, "AppxManifest.xml"));
            const assets = try packageInput(ctx, platform, "msixAssets");
            const root = try std.Io.Dir.cwd().realPathFileAlloc(ctx.io, bundle.bundle_root, a);
            if (outputPathsEqual(root, assets) or outputPathHasParent(root, assets) or outputPathHasParent(assets, root)) return error.InvalidPackageInput;
            try copyPathWithin(ctx, bundle.bundle_root, assets, try safeOutputJoin(ctx, bundle.bundle_root, "Assets"));
        },
        .pkg => {
            const entitlements = getObjectFieldFromObject(platform, "entitlements") orelse return error.MissingAppSandbox;
            if (!getBoolFieldFromObject(entitlements, "com.apple.security.app-sandbox")) return error.MissingAppSandbox;
            try copyPathWithin(ctx, bundle.bundle_root, try packageInput(ctx, platform, "provisioningProfile"), try safeOutputJoin(ctx, bundle.bundle_root, "Contents/embedded.provisionprofile"));
        },
    }
    try runPostWrapHook(ctx, config, bundle);
    const hash = try hashBundle(ctx, bundle.bundle_root, &.{ @tagName(target), app, try getAppIdentifier(ctx, config), try getAppVersion(ctx, config.root) });
    try writeVersionMetadata(ctx, config, bundle, hash);

    const artifacts = try artifactOutputRoot(ctx, config.root);
    try recreateDirWithin(ctx, ctx.project_root, artifacts);
    const filename = try std.fmt.allocPrint(a, "{s}-{s}{s}", .{ try installerPlatformPrefix(ctx, config), app, switch (target) {
        .portable => if (builtin.os.tag == .macos)
            (if (shouldCreateDmg(config)) "-portable.dmg" else "-portable.app")
        else
            "-portable",
        .msix => ".msix",
        .pkg => ".pkg",
    } });
    const output = try safeOutputJoin(ctx, artifacts, filename);
    switch (target) {
        .portable => switch (builtin.os.tag) {
            .macos => {
                if (shouldCodesign(config)) {
                    try signMacReleaseApp(ctx, config, bundle.bundle_root);
                } else if (try getMainProcess(config.root) == .spark) {
                    // Locally runnable without a developer identity. This does
                    // not replace Developer ID signing for public distribution.
                    try sealLocalMacApp(ctx, bundle.bundle_root);
                }
                if (shouldCreateDmg(config)) {
                    const dmg = try createReleaseDmg(ctx, config, bundle);
                    try copyPathWithin(ctx, artifacts, dmg, output);
                } else {
                    // Preserve signed nested frameworks and symlinks.
                    try runReleaseCommand(ctx, &.{ "/usr/bin/ditto", bundle.bundle_root, output }, ctx.project_root, null);
                }
            },
            .linux => {
                try copyPathWithin(ctx, artifacts, bundle.bundle_root, output);
                // A relative link keeps the folder relocatable. Create it
                // after staging so the copy cannot duplicate the launcher.
                const link = try safeOutputJoin(ctx, output, "AppRun");
                try std.Io.Dir.cwd().symLink(ctx.io, "bin/launcher", link, .{});
            },
            .windows => {
                if (try windowsSigningConfig(ctx, config)) |identity| try windows_signing.signBundle(windowsSigningRuntime(ctx), identity, bundle.build_root, bundle.bundle_root);
                try copyPathWithin(ctx, artifacts, bundle.bundle_root, output);
            },
            else => return error.InvalidPackageTarget,
        },
        .msix => {
            const signing = try windowsSigningConfig(ctx, config);
            if (signing) |identity| try windows_signing.signBundle(windowsSigningRuntime(ctx), identity, bundle.build_root, bundle.bundle_root);
            // Partner Center signs Store submissions. Configured local
            // signatures must match Identity Publisher in AppxManifest.
            const tool = ctx.environ_map.get("ELECTROBUN_MAKEAPPX") orelse "makeappx.exe";
            try runReleaseCommand(ctx, &.{ tool, "pack", "/d", bundle.bundle_root, "/p", output, "/o" }, ctx.project_root, null);
            if (signing) |identity| try windows_signing.signFile(windowsSigningRuntime(ctx), identity, bundle.build_root, output);
        },
        .pkg => {
            const app_identity = ctx.environ_map.get("ELECTROBUN_DEVELOPER_ID") orelse return error.MissingDeveloperId;
            if (app_identity.len == 0 or std.mem.eql(u8, app_identity, "-")) return error.MissingDeveloperId;
            const identity = ctx.environ_map.get("ELECTROBUN_INSTALLER_ID") orelse return error.MissingInstallerIdentity;
            if (identity.len == 0 or std.mem.eql(u8, identity, "-")) return error.MissingInstallerIdentity;
            try codesignBundle(ctx, config, bundle.bundle_root, try writeEntitlementsFile(ctx, config));
            try runReleaseCommand(ctx, &.{ "/usr/bin/productbuild", "--component", bundle.bundle_root, "/Applications", "--sign", identity, output }, ctx.project_root, null);
            try runReleaseCommand(ctx, &.{ "/usr/sbin/pkgutil", "--check-signature", output }, ctx.project_root, null);
        },
    }
    ctx.writeStdout("created {s} distribution: {s}\n", .{ @tagName(target), output });
}

fn expandedMacosBundle(root: std.json.Value) !bool {
    const build = getObjectField(root, "build") orelse return false;
    const mac = build.get("mac") orelse return false;
    if (mac != .object) return error.InvalidMacosBundleMode;
    const mode = mac.object.get("bundleMode") orelse return false;
    if (mode != .string) return error.InvalidMacosBundleMode;
    if (std.mem.eql(u8, mode.string, "self-extracting")) return false;
    if (std.mem.eql(u8, mode.string, "expanded")) return builtin.os.tag == .macos;
    return error.InvalidMacosBundleMode;
}

test "macOS release bundle mode preserves the default and rejects invalid layouts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{ "{}", "{\"build\":{\"mac\":{}}}", "{\"build\":{\"mac\":{\"bundleMode\":\"self-extracting\"}}}" }) |json| {
        const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        try std.testing.expect(!try expandedMacosBundle(root));
    }
    const expanded = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"mac":{"bundleMode":"expanded"}}}
    , .{});
    try std.testing.expectEqual(builtin.os.tag == .macos, try expandedMacosBundle(expanded));
    for ([_][]const u8{ "false", "null", "\"zip\"" }) |value| {
        const json = try std.fmt.allocPrint(allocator, "{{\"build\":{{\"mac\":{{\"bundleMode\":{s}}}}}}}", .{value});
        const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        try std.testing.expectError(error.InvalidMacosBundleMode, expandedMacosBundle(root));
    }
}

const max_release_download_bytes = 2 * 1024 * 1024 * 1024;

const BundleHashEntry = struct {
    relative_path: []const u8,
    kind: std.Io.File.Kind,

    fn lessThan(_: void, lhs: BundleHashEntry, rhs: BundleHashEntry) bool {
        return std.mem.order(u8, lhs.relative_path, rhs.relative_path) == .lt;
    }
};

fn releaseBundleHash(ctx: *const Context, config: CommandContext, bundle_root: []const u8, app_file_name: []const u8) ![]const u8 {
    const semantic_fields = [_][]const u8{
        try getAppIdentifier(ctx, config),
        try getAppName(ctx, config.root),
        try getAppVersion(ctx, config.root),
        buildEnvironmentName(config.build_env),
        try releaseBaseUrl(ctx, config.root),
        osName(),
        ctx.target.archName(),
        app_file_name,
    };
    // version.json is written after hashing. Include its opt-in routing
    // settings without changing hashes for apps using the original defaults.
    const feed = try releaseFeedName(config.root);
    const proxy = try releaseUpdateProxy(config.root);
    if (feed == null and proxy == null) return hashBundle(ctx, bundle_root, &semantic_fields);
    const extended = semantic_fields ++ [_][]const u8{ feed orelse "", proxy orelse "" };
    return hashBundle(ctx, bundle_root, &extended);
}

fn prepareRelease(ctx: *const Context, config: CommandContext) !ReleaseState {
    // Fail before packaging a payload if an opted-in installer has no valid
    // public download endpoint or has non-object application settings.
    if (try headlessInstallerConfig(config.root) != null) _ = try headlessInstallerMetadataJson(ctx, config);
    _ = try installerShowsProgress(config.root);
    const platform_paths = try getPlatformPaths(ctx, config.root);
    const bundle = try appBundlePaths(ctx, config);
    const app_file_name = try artifactAppFileName(ctx, config);
    const hash = try releaseBundleHash(ctx, config, bundle.bundle_root, app_file_name);
    try writeVersionMetadata(ctx, config, bundle, hash);
    const flatpak_payload_path = if (builtin.os.tag == .linux and flatpakEnabled(config.root))
        try stageFlatpakPayload(ctx, bundle, platform_paths)
    else
        null;

    try signMacReleaseApp(ctx, config, bundle.bundle_root);

    if (try windowsSigningConfig(ctx, config)) |signing| {
        try windows_signing.signBundle(windowsSigningRuntime(ctx), signing, bundle.build_root, bundle.bundle_root);
    }

    const tar_name = if (builtin.os.tag == .macos)
        try std.mem.concat(ctx.allocator, u8, &.{ app_file_name, ".app.tar" })
    else
        try std.mem.concat(ctx.allocator, u8, &.{ app_file_name, ".tar" });
    const tar_path = try std.fs.path.join(ctx.allocator, &.{ bundle.build_root, tar_name });
    try createBundleTar(ctx, bundle.bundle_root, tar_path);
    // This is the exact signed/stapled archive used by bsdiff, including its
    // headers and padding. It differs from the semantic bundle version hash.
    const tar_integrity = try releaseTarIntegrity(ctx.io, tar_path);

    const patch_path = try generateDeltaPatch(ctx, config, platform_paths, tar_path);
    const compressed_tar_path = try std.mem.concat(ctx.allocator, u8, &.{ tar_path, ".zst" });
    try compressTar(ctx, platform_paths.zstdTool(), tar_path, compressed_tar_path);
    std.Io.Dir.cwd().deleteFile(ctx.io, tar_path) catch {};

    try createOuterWrapper(ctx, config, bundle, platform_paths, hash, compressed_tar_path);

    return .{
        .bundle = bundle,
        .hash = hash,
        .tar_integrity = tar_integrity,
        .compressed_tar_path = compressed_tar_path,
        .patch_path = patch_path,
        .flatpak_payload_path = flatpak_payload_path,
    };
}

fn releaseTarIntegrity(io: std.Io, path: []const u8) !ReleaseTarIntegrity {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidReleaseArchive;
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var size: u64 = 0;
    while (true) {
        const count = try file.readPositionalAll(io, &buffer, size);
        if (count == 0) break;
        digest.update(buffer[0..count]);
        size = try std.math.add(u64, size, count);
    }
    return .{ .sha256 = std.fmt.bytesToHex(digest.finalResult(), .lower), .size = size };
}

fn artifactAppFileName(ctx: *const Context, config: CommandContext) ![]const u8 {
    const app_name = try getAppName(ctx, config.root);
    const sanitized = try removeAsciiSpaces(ctx.allocator, app_name);
    const result = try switch (config.build_env) {
        .stable => sanitized,
        .canary => std.mem.concat(ctx.allocator, u8, &.{ sanitized, "-canary" }),
        .dev => std.mem.concat(ctx.allocator, u8, &.{ sanitized, "-dev" }),
    };
    try validateSafeOutputSegment(result);
    return result;
}

fn removeAsciiSpaces(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try output.ensureTotalCapacity(allocator, value.len);
    for (value) |byte| {
        if (byte != ' ') output.appendAssumeCapacity(byte);
    }
    return output.toOwnedSlice(allocator);
}

fn releaseFeedName(root: std.json.Value) !?[]const u8 {
    const release = getObjectField(root, "release") orelse return null;
    const value = release.get("feedName") orelse return null;
    // Managed upload and activation key each platform to one canonical
    // manifest and checksum. A variant feed needs a self-hosted directory.
    if (releaseManagedConfig(root) != null) return error.ReleaseFeedNameRequiresSelfHosting;
    if (value != .string or value.string.len == 0 or value.string.len > 32) return error.InvalidReleaseFeedName;
    for (value.string) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return error.InvalidReleaseFeedName;
    return value.string;
}

fn releaseUpdateProxy(root: std.json.Value) !?[]const u8 {
    const release = getObjectField(root, "release") orelse return null;
    const value = release.get("updateProxy") orelse return null;
    if (value != .string or value.string.len > 512) return error.InvalidUpdateProxy;
    const uri = std.Uri.parse(std.mem.trimEnd(u8, value.string, "/")) catch return error.InvalidUpdateProxy;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") or uri.user != null or uri.password != null or uri.query != null or
        uri.fragment != null or !uri.path.isEmpty() or uri.port == 0) return error.InvalidUpdateProxy;
    var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    _ = std.Io.net.HostName.fromUri(uri, &host_buffer) catch return error.InvalidUpdateProxy;
    return value.string;
}

fn releasePlatformPrefix(ctx: *const Context, config: CommandContext) ![]const u8 {
    const prefix = try std.fmt.allocPrint(ctx.allocator, "{s}-{s}-{s}", .{
        buildEnvironmentName(config.build_env),
        osName(),
        ctx.target.archName(),
    });
    const feed = try releaseFeedName(config.root) orelse return prefix;
    return std.mem.concat(ctx.allocator, u8, &.{ prefix, "-feed_", feed });
}

fn installerPlatformPrefix(ctx: *const Context, config: CommandContext) ![]const u8 {
    if (config.build_env == .stable and try releaseFeedName(config.root) == null) {
        return std.fmt.allocPrint(ctx.allocator, "{s}-{s}", .{ osName(), ctx.target.archName() });
    }
    return releasePlatformPrefix(ctx, config);
}

fn managedApiBaseUrl(ctx: *const Context, settings: std.json.ObjectMap) ![]const u8 {
    const raw = getStringFieldFromObject(settings, "apiUrl") orelse "https://api.electrobun.dev";
    const base = std.mem.trimEnd(u8, raw, "/");
    const uri = std.Uri.parse(base) catch return error.InvalidManagedApiUrl;
    const host = uri.host orelse return error.InvalidManagedApiUrl;
    const host_name = try std.ascii.allocLowerString(ctx.allocator, switch (host) {
        .raw, .percent_encoded => |value| value,
    });
    if (host_name.len == 0) return error.InvalidManagedApiUrl;
    const secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    const local = std.mem.eql(u8, host_name, "localhost") or std.mem.eql(u8, host_name, "127.0.0.1") or std.mem.eql(u8, host_name, "[::1]");
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or
        (!secure and !(local and std.ascii.eqlIgnoreCase(uri.scheme, "http")))) return error.InvalidManagedApiUrl;
    const path = switch (uri.path) {
        .raw, .percent_encoded => |value| value,
    };
    if (path.len != 0 and !std.mem.eql(u8, path, "/v1/electrobun")) return error.InvalidManagedApiUrl;
    const scheme: []const u8 = if (secure) "https" else "http";
    if (uri.port) |port| {
        if (port != @as(u16, if (secure) 443 else 80))
            return std.fmt.allocPrint(ctx.allocator, "{s}://{s}:{d}/v1/electrobun", .{ scheme, host_name, port });
    }
    return std.fmt.allocPrint(ctx.allocator, "{s}://{s}/v1/electrobun", .{ scheme, host_name });
}

fn managedAppId(settings: std.json.ObjectMap) ![]const u8 {
    const app_id = getStringFieldFromObject(settings, "appId") orelse return error.InvalidManagedAppId;
    if (app_id.len == 0 or app_id.len > 128 or !std.ascii.isAlphanumeric(app_id[0])) return error.InvalidManagedAppId;
    for (app_id) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidManagedAppId;
    return app_id;
}

fn releaseManagedConfig(root: std.json.Value) ?std.json.ObjectMap {
    const release = getObjectField(root, "release") orelse return null;
    return getObjectFieldFromObject(release, "managed");
}

fn releaseUpdateAuthority(root: std.json.Value) ![]const u8 {
    const release = getObjectField(root, "release") orelse return "direct";
    const authority = getStringFieldFromObject(release, "updateAuthority") orelse "direct";
    for ([_][]const u8{ "direct", "external", "none" }) |valid| {
        if (std.mem.eql(u8, authority, valid)) return authority;
    }
    return error.InvalidUpdateAuthority;
}

fn managedPublicMetadata(ctx: *const Context, settings: std.json.ObjectMap) !std.json.Value {
    var result: std.json.ObjectMap = .empty;
    try result.put(ctx.allocator, "appId", .{ .string = try managedAppId(settings) });
    try result.put(ctx.allocator, "apiUrl", .{ .string = try managedApiBaseUrl(ctx, settings) });
    return .{ .object = result };
}

/// A managed release may use a verified custom origin for installed-app traffic.
/// The deployment API remains independent, so upload credentials never follow it.
fn managedCustomBaseUrl(ctx: *const Context, root: std.json.Value) !?[]const u8 {
    if (releaseManagedConfig(root) == null) return null;
    const release = getObjectField(root, "release").?;
    const value = release.get("baseUrl") orelse return null;
    if (value != .string or value.string.len == 0) return error.InvalidManagedBaseUrl;
    const uri = std.Uri.parse(value.string) catch return error.InvalidManagedBaseUrl;
    const host = uri.host orelse return error.InvalidManagedBaseUrl;
    const host_name = try std.ascii.allocLowerString(ctx.allocator, switch (host) {
        .raw, .percent_encoded => |name| name,
    });
    if (host_name.len == 0) return error.InvalidManagedBaseUrl;
    const local = std.mem.eql(u8, host_name, "localhost") or std.mem.eql(u8, host_name, "127.0.0.1") or std.mem.eql(u8, host_name, "[::1]");
    if (!local) for (host_name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '.') return error.InvalidManagedBaseUrl;
    };
    const secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or
        (!secure and !(local and std.ascii.eqlIgnoreCase(uri.scheme, "http")))) return error.InvalidManagedBaseUrl;
    const path = switch (uri.path) {
        .raw, .percent_encoded => |part| part,
    };
    if (path.len != 0 and !std.mem.eql(u8, path, "/")) return error.InvalidManagedBaseUrl;
    const scheme: []const u8 = if (secure) "https" else "http";
    if (uri.port) |port| {
        if (secure and port != 443) return error.InvalidManagedBaseUrl;
        if (port != @as(u16, if (secure) 443 else 80))
            return try std.fmt.allocPrint(ctx.allocator, "{s}://{s}:{d}", .{ scheme, host_name, port });
    }
    return try std.fmt.allocPrint(ctx.allocator, "{s}://{s}", .{ scheme, host_name });
}

fn managedVersionMetadata(ctx: *const Context, root: std.json.Value) !std.json.Value {
    var metadata = try managedPublicMetadata(ctx, releaseManagedConfig(root).?);
    if (try managedCustomBaseUrl(ctx, root)) |base| try metadata.object.put(ctx.allocator, "baseUrl", .{ .string = base });
    return metadata;
}

fn releaseBaseUrl(ctx: *const Context, root: std.json.Value) ![]const u8 {
    if (!std.mem.eql(u8, try releaseUpdateAuthority(root), "direct")) return "";
    if (releaseManagedConfig(root)) |managed| {
        const app_id = try managedAppId(managed);
        if (try managedCustomBaseUrl(ctx, root)) |base| return base;
        return std.fmt.allocPrint(ctx.allocator, "{s}/apps/{s}/updates", .{ try managedApiBaseUrl(ctx, managed), app_id });
    }
    const release = getObjectField(root, "release") orelse return "";
    return getStringFieldFromObject(release, "baseUrl") orelse "";
}

fn releaseGeneratesPatch(root: std.json.Value) bool {
    const release = getObjectField(root, "release") orelse return true;
    const value = release.get("generatePatch") orelse return true;
    return value != .bool or value.bool;
}

fn installerShowsProgress(root: std.json.Value) !bool {
    const release = getObjectField(root, "release") orelse return true;
    const installer = release.get("installer") orelse return true;
    if (installer != .object) return error.InvalidInstallerConfig;
    const progress = installer.object.get("showProgress") orelse return true;
    if (progress != .bool) return error.InvalidInstallerConfig;
    return progress.bool;
}

test "installer progress defaults on and rejects ambiguous opt-outs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{ "{}", "{\"release\":{}}", "{\"release\":{\"installer\":{}}}", "{\"release\":{\"installer\":{\"showProgress\":true}}}" }) |json| {
        const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        try std.testing.expect(try installerShowsProgress(root));
    }
    const hidden = try std.json.parseFromSliceLeaky(std.json.Value, allocator, "{\"release\":{\"installer\":{\"showProgress\":false}}}", .{});
    try std.testing.expect(!try installerShowsProgress(hidden));
    for ([_][]const u8{ "false", "null", "\"false\"", "{\"showProgress\":\"false\"}", "{\"showProgress\":0}" }) |value| {
        const json = try std.fmt.allocPrint(allocator, "{{\"release\":{{\"installer\":{s}}}}}", .{value});
        const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        try std.testing.expectError(error.InvalidInstallerConfig, installerShowsProgress(root));
    }
}

fn headlessInstallerConfig(root: std.json.Value) !?std.json.ObjectMap {
    const release = getObjectField(root, "release") orelse return null;
    const value = release.get("headlessInstaller") orelse return null;
    if (value != .object) return error.InvalidHeadlessInstallerConfig;
    const enabled = value.object.get("enabled") orelse return error.InvalidHeadlessInstallerConfig;
    if (enabled != .bool) return error.InvalidHeadlessInstallerConfig;
    if (value.object.get("defaults")) |defaults| {
        if (defaults != .object) return error.InvalidHeadlessInstallerDefaults;
    }
    return if (enabled.bool) value.object else null;
}

fn validateHeadlessInstallerBaseUrl(base_url: []const u8) !void {
    const uri = std.Uri.parse(base_url) catch return error.InvalidHeadlessInstallerBaseUrl;
    const host = uri.host orelse return error.InvalidHeadlessInstallerBaseUrl;
    const host_name = switch (host) {
        .raw, .percent_encoded => |value| value,
    };
    for (base_url) |byte| if (byte < 0x21 or byte == 0x7f or byte == '\\') return error.InvalidHeadlessInstallerBaseUrl;
    if (host_name.len == 0 or std.mem.indexOfScalar(u8, host_name, '%') != null or uri.port == 0 or
        uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or
        (!std.ascii.eqlIgnoreCase(uri.scheme, "https") and !std.ascii.eqlIgnoreCase(uri.scheme, "http")))
        return error.InvalidHeadlessInstallerBaseUrl;
}

fn headlessInstallerMetadataJson(ctx: *const Context, config: CommandContext) ![]const u8 {
    const settings = (try headlessInstallerConfig(config.root)) orelse return error.HeadlessInstallerNotEnabled;
    const base_url = try releaseBaseUrl(ctx, config.root);
    try validateHeadlessInstallerBaseUrl(base_url);
    var object: std.json.ObjectMap = .empty;
    try object.put(ctx.allocator, "schemaVersion", .{ .integer = 1 });
    try object.put(ctx.allocator, "identifier", .{ .string = try getAppIdentifier(ctx, config) });
    try object.put(ctx.allocator, "name", .{ .string = try getAppName(ctx, config.root) });
    try object.put(ctx.allocator, "channel", .{ .string = buildEnvironmentName(config.build_env) });
    try object.put(ctx.allocator, "baseUrl", .{ .string = base_url });
    if (try releaseFeedName(config.root)) |feed| try object.put(ctx.allocator, "feedName", .{ .string = feed });
    if (try releaseUpdateProxy(config.root)) |proxy| try object.put(ctx.allocator, "updateProxy", .{ .string = proxy });
    try object.put(ctx.allocator, "platform", .{ .string = osName() });
    try object.put(ctx.allocator, "arch", .{ .string = ctx.target.archName() });
    try object.put(ctx.allocator, "defaults", settings.get("defaults") orelse .{ .object = .empty });
    const json = try std.json.Stringify.valueAlloc(ctx.allocator, std.json.Value{ .object = object }, .{});
    if (json.len > 1024 * 1024) return error.HeadlessInstallerConfigTooLarge;
    return json;
}

test "managed release metadata keeps Insights independent from update authority" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{
        .init = undefined,
        .io = std.testing.io,
        .allocator = allocator,
        .environ_map = &environment,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = "",
    };
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"mainProcess":"zig"},"release":{"managed":{"appId":"app_123","apiUrl":"https://api.example.test/v1/electrobun/","apiKey":"must-not-be-bundled"}},"insights":{"appId":"insights_123","apiUrl":"https://insights.example.test","apiKey":"must-not-be-bundled"}}
    , .{});
    try std.testing.expectEqualStrings("https://api.example.test/v1/electrobun/apps/app_123/updates", try releaseBaseUrl(&ctx, root));
    const managed = try managedPublicMetadata(&ctx, releaseManagedConfig(root).?);
    try std.testing.expect(managed.object.get("apiKey") == null);
    try std.testing.expectEqualStrings("https://api.example.test/v1/electrobun", getStringField(managed, "apiUrl").?);

    const config = CommandContext{ .raw_json = "", .root = root, .build_env = .dev };
    const json = try bundledRuntimeMetadataJson(&ctx, config, .{ .electrobun_version = "2.0.0", .bun_runtime_version = "1.3.0" });
    const metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
    try std.testing.expectEqualStrings("direct", getStringField(metadata, "updateAuthority").?);
    const insights = metadata.object.get("insights").?;
    try std.testing.expectEqualStrings("insights_123", getStringField(insights, "appId").?);
    try std.testing.expect(insights.object.get("enabled") == null);
    try std.testing.expect(insights.object.get("apiKey") == null);

    const external = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"mainProcess":"zig"},"release":{"baseUrl":"https://static.example.test","updateAuthority":"external"},"insights":{"appId":"insights_123","enabled":true}}
    , .{});
    try std.testing.expectEqualStrings("", try releaseBaseUrl(&ctx, external));
    const external_json = try bundledRuntimeMetadataJson(&ctx, .{ .raw_json = "", .root = external, .build_env = .stable }, .{ .electrobun_version = "2.0.0", .bun_runtime_version = "1.3.0" });
    const external_metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, external_json, .{});
    try std.testing.expectEqualStrings("external", getStringField(external_metadata, "updateAuthority").?);
    try std.testing.expect(external_metadata.object.get("insights").?.object.get("enabled").?.bool);
    const static = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"release":{"baseUrl":"https://static.example.test/"}}
    , .{});
    try std.testing.expectEqualStrings("https://static.example.test/", try releaseBaseUrl(&ctx, static));
}

test "headless installer metadata preserves app-owned settings and release identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{
        .init = undefined,
        .io = std.testing.io,
        .allocator = allocator,
        .environ_map = &environment,
        .self_exe_path = "",
        .project_root = "",
    };
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"app":{"name":"Cloud App","identifier":"dev.example.cloud","version":"1.0.0"},
        \\ "release":{"baseUrl":"https://releases.example.test/apps/cloud/", "headlessInstaller":{
        \\   "enabled":true,"defaults":{"startup":{"openWindow":false},"count":2,"items":[null,"value",true]}}}}
    , .{});
    const metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, try headlessInstallerMetadataJson(&ctx, .{
        .root = root,
        .raw_json = "",
        .build_env = .canary,
    }), .{});
    try std.testing.expectEqualStrings("dev.example.cloud", metadata.object.get("identifier").?.string);
    try std.testing.expectEqualStrings("Cloud App", metadata.object.get("name").?.string);
    try std.testing.expectEqualStrings("canary", metadata.object.get("channel").?.string);
    try std.testing.expectEqualStrings(osName(), metadata.object.get("platform").?.string);
    try std.testing.expectEqualStrings(ctx.target.archName(), metadata.object.get("arch").?.string);
    try std.testing.expectEqual(@as(i64, 1), metadata.object.get("schemaVersion").?.integer);
    try std.testing.expect(!metadata.object.get("defaults").?.object.get("startup").?.object.get("openWindow").?.bool);
    try std.testing.expectEqual(@as(usize, 3), metadata.object.get("defaults").?.object.get("items").?.array.items.len);
    try std.testing.expect(metadata.object.get("version") == null);
    try std.testing.expect(metadata.object.get("hash") == null);
}

test "headless installer configuration requires an explicit HTTP or HTTPS origin without credentials" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{ "{}", "{\"release\":{}}", "{\"release\":{\"headlessInstaller\":{\"enabled\":false}}}" }) |json| {
        const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        try std.testing.expect(try headlessInstallerConfig(root) == null);
    }
    for ([_][]const u8{ "true", "{}", "{\"enabled\":\"yes\"}" }) |value| {
        const json = try std.fmt.allocPrint(allocator, "{{\"release\":{{\"headlessInstaller\":{s}}}}}", .{value});
        const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        try std.testing.expectError(error.InvalidHeadlessInstallerConfig, headlessInstallerConfig(root));
    }
    const array_defaults = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"release":{"headlessInstaller":{"enabled":true,"defaults":[]}}}
    , .{});
    try std.testing.expectError(error.InvalidHeadlessInstallerDefaults, headlessInstallerConfig(array_defaults));
    for ([_][]const u8{
        "",                                        "http://releases.test:0",       "https://secret@releases.example.test", "https://releases.example.test?secret=key",
        "https://releases.example.test/#fragment", "file:///tmp/releases",         "http://user@localhost:8000",
    }) |url| try std.testing.expectError(error.InvalidHeadlessInstallerBaseUrl, validateHeadlessInstallerBaseUrl(url));
    for ([_][]const u8{ "https://releases.example.test/app/", "http://releases.example.test", "http://localhost:8000", "http://127.0.0.1:8000", "http://[::1]:8000" }) |url|
        try validateHeadlessInstallerBaseUrl(url);
}

test "managed apps derive canary install identities while static identities remain unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const project_root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &environment,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = project_root,
    };
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"app":{"name":"Example App","identifier":"dev.example.app","version":"1.2.3"},"build":{},"release":{"managed":{"appId":"app_123"}}}
    , .{});
    const canary = CommandContext{ .raw_json = "", .root = root, .build_env = .canary };
    const stable = CommandContext{ .raw_json = "", .root = root, .build_env = .stable };
    try std.testing.expectEqualStrings("dev.example.app", try getAppIdentifier(&ctx, stable));
    try std.testing.expectEqualStrings("ExampleApp-canary", try artifactAppFileName(&ctx, canary));
    try std.testing.expectEqualStrings("https://api.electrobun.dev/v1/electrobun/apps/app_123/updates", try releaseBaseUrl(&ctx, root));

    const bundle = try appBundlePaths(&ctx, canary);
    try std.Io.Dir.cwd().createDirPath(io, bundle.resources_dir);
    try writeVersionMetadata(&ctx, canary, bundle, "buildhash");
    const metadata_bytes = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(allocator, &.{ bundle.resources_dir, "version.json" }), allocator, .limited(64 * 1024));
    const metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, metadata_bytes, .{});
    try std.testing.expectEqualStrings("dev.example.app.canary", getStringField(metadata, "identifier").?);
    try std.testing.expectEqualStrings("https://api.electrobun.dev/v1/electrobun/apps/app_123/updates", getStringField(metadata, "baseUrl").?);
    try std.testing.expect(metadata.object.get("releaseId") == null);
    const extractor = try std.json.parseFromSliceLeaky(std.json.Value, allocator, try extractorMetadataJson(&ctx, canary, "buildhash"), .{});
    try std.testing.expectEqualStrings("dev.example.app.canary", getStringField(extractor, "identifier").?);
    try std.testing.expect(std.mem.find(u8, try infoPlistContents(&ctx, canary), "<string>dev.example.app.canary</string>") != null);

    const static_root = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"app":{"name":"Example App","identifier":"dev.example.legacy","version":"1.2.3"},"release":{"baseUrl":"https://static.example.test"}}
    , .{});
    try std.testing.expectEqualStrings("dev.example.legacy", try getAppIdentifier(&ctx, .{ .raw_json = "", .root = static_root, .build_env = .canary }));
    // A base identifier that happens to end in .canary is still a base identity.
    root.object.getPtr("app").?.object.getPtr("identifier").?.* = .{ .string = "dev.example.canary" };
    try std.testing.expectEqualStrings("dev.example.canary.canary", try getAppIdentifier(&ctx, canary));
}

test "managed custom origins keep installed traffic separate from deployment credentials" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = std.testing.io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .cottontail_home = "", .cottontail_binary = "", .project_root = "" };
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"mainProcess":"zig"},"release":{"managed":{"appId":"app_123"},"baseUrl":"https://Updates.Example.test:443/"},"insights":{"appId":"app_123"}}
    , .{});
    try std.testing.expectEqualStrings("https://updates.example.test", try releaseBaseUrl(&ctx, root));
    const version = try managedVersionMetadata(&ctx, root);
    try std.testing.expectEqualStrings("app_123", getStringField(version, "appId").?);
    try std.testing.expectEqualStrings("https://updates.example.test", getStringField(version, "baseUrl").?);
    try std.testing.expectEqualStrings("https://api.electrobun.dev/v1/electrobun", getStringField(version, "apiUrl").?);
    const defaults = try managedPublicMetadata(&ctx, releaseManagedConfig(root).?);
    try std.testing.expect(defaults.object.get("baseUrl") == null);
    try std.testing.expectEqualStrings("https://api.electrobun.dev/v1/electrobun", getStringField(defaults, "apiUrl").?);
    const config = CommandContext{ .raw_json = "", .root = root, .build_env = .stable };
    const provenance = BundledRuntimeProvenance{ .electrobun_version = "2.0.0", .bun_runtime_version = "1.3.0" };
    const build = try std.json.parseFromSliceLeaky(std.json.Value, allocator, try bundledRuntimeMetadataJson(&ctx, config, provenance), .{});
    try std.testing.expectEqualStrings("https://updates.example.test", getStringField(build.object.get("insights").?, "apiUrl").?);
    try std.testing.expect(build.object.get("insights").?.object.get("enabled") == null);

    try root.object.getPtr("insights").?.object.put(allocator, "apiUrl", .{ .string = "https://analytics.example.test" });
    const overridden = try std.json.parseFromSliceLeaky(std.json.Value, allocator, try bundledRuntimeMetadataJson(&ctx, config, provenance), .{});
    try std.testing.expectEqualStrings("https://analytics.example.test/v1/electrobun", getStringField(overridden.object.get("insights").?, "apiUrl").?);
    _ = root.object.getPtr("insights").?.object.swapRemove("apiUrl");
    try root.object.getPtr("insights").?.object.put(allocator, "appId", .{ .string = "different_app" });
    const separate = try std.json.parseFromSliceLeaky(std.json.Value, allocator, try bundledRuntimeMetadataJson(&ctx, config, provenance), .{});
    try std.testing.expectEqualStrings("https://api.electrobun.dev/v1/electrobun", getStringField(separate.object.get("insights").?, "apiUrl").?);
    // A self-hosted artifact URL must never become an Insights endpoint.
    _ = root.object.getPtr("release").?.object.swapRemove("managed");
    const self_hosted = try std.json.parseFromSliceLeaky(std.json.Value, allocator, try bundledRuntimeMetadataJson(&ctx, config, provenance), .{});
    try std.testing.expectEqualStrings("https://api.electrobun.dev/v1/electrobun", getStringField(self_hosted.object.get("insights").?, "apiUrl").?);
    try std.testing.expectEqualStrings("https://Updates.Example.test:443/", try releaseBaseUrl(&ctx, root));
}

test "managed custom origins reject folder paths and ambiguous URLs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = std.testing.io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .cottontail_home = "", .cottontail_binary = "", .project_root = "" };
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"release":{"managed":{"appId":"app_123"},"baseUrl":"https://updates.example.test"}}
    , .{});
    for ([_][]const u8{ "", "http://updates.example.test", "https://key@updates.example.test", "https://updates.example.test?token=secret", "https://updates.example.test?", "https://updates.example.test#fragment", "https://updates.example.test#", "https://updates.example.test/folder", "https://updates.example.test//", "https://updates.example.test:8443", "https://updates.example.test/%2f", "https://updates.example.test%2fother" }) |base| {
        try root.object.getPtr("release").?.object.put(allocator, "baseUrl", .{ .string = base });
        try std.testing.expectError(error.InvalidManagedBaseUrl, releaseBaseUrl(&ctx, root));
    }
    try root.object.getPtr("release").?.object.put(allocator, "baseUrl", .{ .string = "http://127.0.0.1:8765/" });
    try std.testing.expectEqualStrings("http://127.0.0.1:8765", try releaseBaseUrl(&ctx, root));
    try root.object.getPtr("release").?.object.getPtr("managed").?.object.put(allocator, "appId", .{ .string = "../other-app" });
    try std.testing.expectError(error.InvalidManagedAppId, releaseBaseUrl(&ctx, root));
}

test "managed release configuration rejects credential URLs and invalid app identifiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{
        .init = undefined,
        .io = std.testing.io,
        .allocator = allocator,
        .environ_map = &environment,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = "",
    };
    for ([_][]const u8{
        "https://key@api.example.test",
        "https://api.example.test?key=secret",
        "http://api.example.test",
        "https://api.example.test/arbitrary/path",
    }) |url| {
        var settings: std.json.ObjectMap = .empty;
        try settings.put(allocator, "apiUrl", .{ .string = url });
        try std.testing.expectError(error.InvalidManagedApiUrl, managedApiBaseUrl(&ctx, settings));
    }
    var settings: std.json.ObjectMap = .empty;
    try settings.put(allocator, "appId", .{ .string = "../other-app" });
    try std.testing.expectError(error.InvalidManagedAppId, managedAppId(settings));
}

fn platformConfigBool(root: std.json.Value, field: []const u8, default: bool) bool {
    const platform = platformBuildObject(root) orelse return default;
    const value = platform.get(field) orelse return default;
    return if (value == .bool) value.bool else default;
}

fn shouldCodesign(config: CommandContext) bool {
    return builtin.os.tag == .macos and
        config.build_env != .dev and
        platformConfigBool(config.root, "codesign", false);
}

fn windowsSigningRuntime(ctx: *const Context) windows_signing.Runtime {
    return .{ .allocator = ctx.allocator, .io = ctx.io, .environ = ctx.environ_map, .project_root = ctx.project_root };
}

fn windowsSigningConfig(ctx: *const Context, config: CommandContext) !?windows_signing.Config {
    return windows_signing.parse(config.root, builtin.os.tag == .windows and config.build_env != .dev) catch |err| {
        ctx.writeStderr("hutch electrobun: build.win.codesign requires a valid build.win.signing provider (certificateStore with a 40-digit certificateThumbprint, or azure with endpoint/accountName/certificateProfileName).\n", .{});
        return err;
    };
}

fn shouldNotarize(ctx: *const Context, config: CommandContext) bool {
    return shouldCodesign(config) and
        platformConfigBool(config.root, "notarize", false) and
        !environmentFlagEnabled(ctx.environ_map, "ELECTROBUN_SKIP_NOTARIZATION");
}

fn shouldCreateDmg(config: CommandContext) bool {
    return builtin.os.tag == .macos and platformConfigBool(config.root, "createDmg", true);
}

fn hashBundle(
    ctx: *const Context,
    bundle_root: []const u8,
    semantic_fields: []const []const u8,
) ![]const u8 {
    var entries: std.ArrayList(BundleHashEntry) = .empty;
    var dir = try std.Io.Dir.openDirAbsolute(ctx.io, bundle_root, .{ .iterate = true });
    defer dir.close(ctx.io);
    var walker = try dir.walk(ctx.allocator);
    defer walker.deinit();

    while (try walker.next(ctx.io)) |entry| {
        const kind = if (entry.kind == .unknown)
            (try dir.statFile(ctx.io, entry.path, .{ .follow_symlinks = false })).kind
        else
            entry.kind;
        switch (kind) {
            .file, .directory, .sym_link => {},
            else => return error.UnsupportedBundleEntry,
        }
        try entries.append(ctx.allocator, .{
            .relative_path = try ctx.allocator.dupe(u8, entry.path),
            .kind = kind,
        });
    }
    std.mem.sort(BundleHashEntry, entries.items, {}, BundleHashEntry.lessThan);

    // Update hashes are durable release identities. A non-cryptographic
    // streaming hash can converge after a long common suffix, causing two
    // different bundles to look identical to installed clients. Hash an
    // unambiguous path/size/content stream with SHA-256, then retain the
    // established <=13-character base36 contract by taking 64 digest bits.
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var reader_buffer: [64 * 1024]u8 = undefined;
    var content_buffer: [64 * 1024]u8 = undefined;
    var length_buffer: [8]u8 = undefined;
    hasher.update("electrobun.bundle.sha256.v1");
    for (semantic_fields) |field| {
        std.mem.writeInt(u64, &length_buffer, @intCast(field.len), .big);
        hasher.update(&length_buffer);
        hasher.update(field);
    }
    for (entries.items) |entry| {
        std.mem.writeInt(u64, &length_buffer, @intCast(entry.relative_path.len), .big);
        hasher.update(&length_buffer);
        hasher.update(entry.relative_path);
        const kind_tag: u8 = switch (entry.kind) {
            .file => 1,
            .directory => 2,
            .sym_link => 3,
            else => unreachable,
        };
        hasher.update(&.{kind_tag});
        const stat = try dir.statFile(ctx.io, entry.relative_path, .{ .follow_symlinks = false });
        const executable_mode: u16 = if (comptime std.Io.File.Permissions.has_executable_bit)
            @intCast(stat.permissions.toMode() & 0o111)
        else
            0;
        var mode_buffer: [2]u8 = undefined;
        std.mem.writeInt(u16, &mode_buffer, executable_mode, .big);
        hasher.update(&mode_buffer);

        switch (entry.kind) {
            .file => {
                std.mem.writeInt(u64, &length_buffer, stat.size, .big);
                hasher.update(&length_buffer);
                const file = try dir.openFile(ctx.io, entry.relative_path, .{});
                defer file.close(ctx.io);
                var reader = file.reader(ctx.io, &reader_buffer);
                while (true) {
                    const count = try reader.interface.readSliceShort(&content_buffer);
                    if (count == 0) break;
                    hasher.update(content_buffer[0..count]);
                }
            },
            .sym_link => {
                var target_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const target_length = try dir.readLink(ctx.io, entry.relative_path, &target_buffer);
                std.mem.writeInt(u64, &length_buffer, @intCast(target_length), .big);
                hasher.update(&length_buffer);
                hasher.update(target_buffer[0..target_length]);
            },
            .directory => {
                std.mem.writeInt(u64, &length_buffer, 0, .big);
                hasher.update(&length_buffer);
            },
            else => unreachable,
        }
    }

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return formatBase36(ctx.allocator, std.mem.readInt(u64, digest[0..8], .big));
}

fn formatBase36(allocator: std.mem.Allocator, input: u64) ![]const u8 {
    const digits = "0123456789abcdefghijklmnopqrstuvwxyz";
    var reversed: [13]u8 = undefined;
    var value = input;
    var length: usize = 0;
    while (value > 0) : (value /= 36) {
        reversed[length] = digits[@intCast(value % 36)];
        length += 1;
    }
    if (length == 0) {
        reversed[0] = '0';
        length = 1;
    }

    const output = try allocator.alloc(u8, length);
    for (0..length) |index| {
        output[index] = reversed[length - index - 1];
    }
    return output;
}

fn writeVersionMetadata(
    ctx: *const Context,
    config: CommandContext,
    bundle: AppBundlePaths,
    hash: []const u8,
) !void {
    var object: std.json.ObjectMap = .empty;
    try object.put(ctx.allocator, "version", .{ .string = try getAppVersion(ctx, config.root) });
    try object.put(ctx.allocator, "hash", .{ .string = hash });
    try object.put(ctx.allocator, "channel", .{ .string = buildEnvironmentName(config.build_env) });
    if (try packageTarget(config.root, builtin.os.tag)) |target| {
        try object.put(ctx.allocator, "packageTarget", .{ .string = @tagName(target) });
        try object.put(ctx.allocator, "baseUrl", .{ .string = "" });
        try object.put(ctx.allocator, "updateAuthority", .{ .string = packageUpdateAuthority(target) });
    } else {
        try object.put(ctx.allocator, "baseUrl", .{ .string = try releaseBaseUrl(ctx, config.root) });
        if (try releaseFeedName(config.root)) |feed| try object.put(ctx.allocator, "feedName", .{ .string = feed });
        if (try releaseUpdateProxy(config.root)) |proxy| try object.put(ctx.allocator, "updateProxy", .{ .string = proxy });
        try object.put(ctx.allocator, "updateAuthority", .{ .string = try releaseUpdateAuthority(config.root) });
        if (releaseManagedConfig(config.root) != null) try object.put(ctx.allocator, "managed", try managedVersionMetadata(ctx, config.root));
    }
    try object.put(ctx.allocator, "name", .{ .string = try artifactAppFileName(ctx, config) });
    // `name` is the channel-qualified filesystem artifact name retained for
    // updater compatibility. Native update integration needs the developer's
    // original display name so shortcuts and uninstall UI do not inherit that
    // sanitized filename during a v1-layout migration.
    try object.put(ctx.allocator, "displayName", .{ .string = try getAppName(ctx, config.root) });
    try object.put(ctx.allocator, "identifier", .{ .string = try getAppIdentifier(ctx, config) });
    const json = try std.json.Stringify.valueAlloc(
        ctx.allocator,
        std.json.Value{ .object = object },
        .{},
    );
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "version.json" }),
        .data = json,
    });
}

fn writeExtractorMetadata(
    ctx: *const Context,
    config: CommandContext,
    hash: []const u8,
    output_path: []const u8,
) !void {
    // Keep adjacent macOS/Windows metadata and embedded Linux metadata on
    // the same serializer, including optional presentation settings.
    const json = try extractorMetadataJson(ctx, config, hash);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = output_path, .data = json });
}

fn createBundleTar(ctx: *const Context, bundle_root: []const u8, tar_path: []const u8) !void {
    const parent = std.fs.path.dirname(bundle_root) orelse return error.InvalidBundlePath;
    const name = std.fs.path.basename(bundle_root);
    var env_map = std.process.Environ.Map.init(ctx.allocator);
    defer env_map.deinit();
    try inheritCurrentEnvironmentFromContext(ctx, &env_map);
    try env_map.put("COPYFILE_DISABLE", "1");
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.allocator);
    const tar_binary = try toolchain_store.systemTarBinary(ctx.environ_map, ctx.allocator);
    try appendBundleTarArgs(ctx.allocator, &argv, builtin.os.tag, tar_binary, tar_path, parent, name);
    try runReleaseCommand(
        ctx,
        argv.items,
        if (builtin.os.tag == .windows) parent else ctx.project_root,
        &env_map,
    );
}

fn appendBundleTarArgs(
    allocator: std.mem.Allocator,
    argv: *std.ArrayList([]const u8),
    os_tag: std.Target.Os.Tag,
    tar_binary: []const u8,
    tar_path: []const u8,
    parent: []const u8,
    name: []const u8,
) !void {
    try argv.append(allocator, tar_binary);
    if (os_tag == .windows) {
        // Some versions of System32 tar.exe replace Unicode in argv with '?'.
        // Pass the build directory through CreateProcessW's working directory
        // and address the bundle and its sibling archive by leaf name only.
        const archive_parent = std.fs.path.dirnameWindows(tar_path) orelse return error.InvalidBundlePath;
        if (!std.ascii.eqlIgnoreCase(archive_parent, parent)) return error.InvalidBundlePath;
        return argv.appendSlice(allocator, &.{ "-cf", std.fs.path.basenameWindows(tar_path), "--", name });
    }
    // COPYFILE_DISABLE prevents AppleDouble sidecars, while --no-xattrs also
    // prevents binary macOS extended attributes from entering PAX records.
    if (os_tag == .macos) try argv.append(allocator, "--no-xattrs");
    // GNU tar defaults to GNU long-name records, which installed Electrobun
    // updaters cannot extract. USTAR stores split directory prefixes instead;
    // GNU tar fails packaging if a path cannot be represented safely.
    if (os_tag == .linux) try argv.append(allocator, "--format=ustar");
    try argv.appendSlice(allocator, &.{ "-cf", tar_path, "-C", parent, name });
}

test "bundle tar uses USTAR on Linux and excludes extended attributes on macOS" {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);

    try appendBundleTarArgs(
        std.testing.allocator,
        &argv,
        .macos,
        "tar",
        "/tmp/bundle.tar",
        "/tmp",
        "Example.app",
    );
    const macos_expected = [_][]const u8{
        "tar",
        "--no-xattrs",
        "-cf",
        "/tmp/bundle.tar",
        "-C",
        "/tmp",
        "Example.app",
    };
    try std.testing.expectEqual(macos_expected.len, argv.items.len);
    for (macos_expected, argv.items) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }

    argv.clearRetainingCapacity();
    try appendBundleTarArgs(
        std.testing.allocator,
        &argv,
        .linux,
        "tar",
        "/tmp/bundle.tar",
        "/tmp",
        "example",
    );
    const linux_expected = [_][]const u8{
        "tar",
        "--format=ustar",
        "-cf",
        "/tmp/bundle.tar",
        "-C",
        "/tmp",
        "example",
    };
    try std.testing.expectEqual(linux_expected.len, argv.items.len);
    for (linux_expected, argv.items) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }

    argv.clearRetainingCapacity();
    try appendBundleTarArgs(
        std.testing.allocator,
        &argv,
        .windows,
        "C:\\Windows\\System32\\tar.exe",
        "D:\\Bun AOT 雪\\build\\bundle.tar",
        "D:\\Bun AOT 雪\\build",
        "example",
    );
    const windows_expected = [_][]const u8{
        "C:\\Windows\\System32\\tar.exe",
        "-cf",
        "bundle.tar",
        "--",
        "example",
    };
    try std.testing.expectEqual(windows_expected.len, argv.items.len);
    for (windows_expected, argv.items) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
    // A different archive directory must never silently redirect the output.
    argv.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidBundlePath, appendBundleTarArgs(
        std.testing.allocator,
        &argv,
        .windows,
        "C:\\Windows\\System32\\tar.exe",
        "D:\\other\\bundle.tar",
        "D:\\Bun AOT 雪\\build",
        "example",
    ));
}

test "Windows bundle tar packages an app under a Unicode project directory" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try tmp.dir.createDirPath(io, "Bun AOT 雪/build/Example-canary/Resources");
    try tmp.dir.writeFile(io, .{
        .sub_path = "Bun AOT 雪/build/Example-canary/Resources/asset.txt",
        .data = "packaged 雪",
    });
    const project = try tmp.dir.realPathFileAlloc(io, "Bun AOT 雪", a);
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = a,
        .environ_map = &env,
        .self_exe_path = "",
        .project_root = project,
    };
    const bundle = try std.fs.path.join(a, &.{ project, "build", "Example-canary" });
    const output = try std.fs.path.join(a, &.{ project, "build", "Example-canary.tar" });
    try createBundleTar(&ctx, bundle, output);

    const archive = try std.Io.Dir.cwd().readFileAlloc(io, output, a, .limited(1024 * 1024));
    var reader: std.Io.Reader = .fixed(archive);
    try tmp.dir.createDirPath(io, "extracted");
    var extracted = try tmp.dir.openDir(io, "extracted", .{});
    defer extracted.close(io);
    try std.tar.extract(io, extracted, &reader, .{});
    const data = try extracted.readFileAlloc(io, "Example-canary/Resources/asset.txt", a, .limited(1024));
    try std.testing.expectEqualStrings("packaged 雪", data);
}

test "Linux bundle tar preserves long paths without unsupported extension records" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const long_path = "Dash-canary/Resources/platform-apps/dash.tsserver/resources/node_modules/typescript/lib/" ++
        "some-very-long-language-service-declaration-file-name.d.ts";
    try std.testing.expect(long_path.len > 100);
    try tmp.dir.createDirPath(io, std.fs.path.dirname(long_path).?);
    try tmp.dir.writeFile(io, .{ .sub_path = long_path, .data = "long path contents\n" });
    try tmp.dir.createDirPath(io, "Dash-canary/bin");
    {
        const launcher = try tmp.dir.createFile(io, "Dash-canary/bin/launcher", .{
            .permissions = .executable_file,
        });
        defer launcher.close(io);
        try launcher.writeStreamingAll(io, "#!/bin/sh\nexit 0\n");
    }
    try tmp.dir.symLink(io, "launcher", "Dash-canary/bin/launch-link", .{});

    var argv: std.ArrayList([]const u8) = .empty;
    const tar_path = try std.fs.path.join(allocator, &.{ root, "bundle.tar" });
    // Exercise the Linux command on both GNU tar (Linux CI) and BSD tar
    // (local macOS testing), independently of either tool's default format.
    try appendBundleTarArgs(allocator, &argv, .linux, "/usr/bin/tar", tar_path, root, "Dash-canary");
    var env_map = std.process.Environ.Map.init(allocator);
    try env_map.put("COPYFILE_DISABLE", "1");
    const result = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .environ_map = &env_map,
    });
    try std.testing.expectEqual(@as(u8, 0), termExitCode(result.term));
    const archive = try tmp.dir.readFileAlloc(io, "bundle.tar", allocator, .limited(1024 * 1024));
    var offset: usize = 0;
    var found_prefix = false;
    // Inspect raw headers: std.tar's iterator accepts GNU extensions and
    // would hide a regression that the installed extractor cannot tolerate.
    while (offset + 512 <= archive.len) {
        const header = archive[offset..][0..512];
        if (std.mem.allEqual(u8, header, 0)) break;
        try std.testing.expectEqualStrings("ustar", header[257..262]);
        try std.testing.expect(header[156] == '0' or header[156] == 0 or
            header[156] == '2' or header[156] == '5');
        if (header[345] != 0) found_prefix = true;
        const size = try std.fmt.parseInt(usize, std.mem.trim(u8, header[124..136], " \x00"), 8);
        offset += 512 + std.mem.alignForward(usize, size, 512);
    }
    try std.testing.expect(found_prefix);
    try tmp.dir.createDirPath(io, "extracted");
    var extracted = try tmp.dir.openDir(io, "extracted", .{});
    defer extracted.close(io);
    var reader: std.Io.Reader = .fixed(archive);
    try std.tar.extract(io, extracted, &reader, .{});
    try std.testing.expectEqualStrings("long path contents\n", try extracted.readFileAlloc(
        io,
        long_path,
        allocator,
        .limited(1024),
    ));
    var link_buffer: [100]u8 = undefined;
    const link_len = try extracted.readLink(io, "Dash-canary/bin/launch-link", &link_buffer);
    try std.testing.expectEqualStrings("launcher", link_buffer[0..link_len]);
    const launcher = try extracted.openFile(io, "Dash-canary/bin/launcher", .{});
    defer launcher.close(io);
    try std.testing.expect((try launcher.stat(io)).permissions.toMode() & 0o111 != 0);

    // Linux's GNU tar must stop release creation for a filename that cannot
    // fit USTAR instead of publishing truncated names or GNU extensions.
    // BSD tar's error exit behavior differs; production macOS keeps its own
    // format and is not subject to the Linux USTAR option.
    if (builtin.os.tag != .linux) return;
    const too_long = "Dash-canary/" ++ @as([101]u8, @splat('x'));
    try tmp.dir.writeFile(io, .{ .sub_path = too_long, .data = "cannot represent" });
    const rejected = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .environ_map = &env_map,
    });
    try std.testing.expect(termExitCode(rejected.term) != 0);
}

fn compressTar(
    ctx: *const Context,
    zstd_path: []const u8,
    tar_path: []const u8,
    output_path: []const u8,
) !void {
    if (!pathExists(ctx.io, zstd_path)) return error.ZstdNotFound;
    ctx.writeStdout("compressing update bundle...\n", .{});
    try runReleaseCommand(
        ctx,
        &.{ zstd_path, "compress", "-i", tar_path, "-o", output_path, "--threads", "max" },
        ctx.project_root,
        null,
    );
}

const PreviousReleasePatchSource = struct {
    hash: []const u8,
    artifact_file: []const u8,
};

fn isElectrobunReleaseHash(value: []const u8) bool {
    if (value.len == 0 or value.len > 13) return false;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'z')) return false;
    }
    return true;
}

fn encodeUrlPathSegment(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    const hex = "0123456789ABCDEF";
    var encoded: std.ArrayList(u8) = .empty;
    try encoded.ensureTotalCapacity(allocator, value.len);
    for (value) |byte| {
        const unreserved = std.ascii.isAlphanumeric(byte) or
            byte == '-' or byte == '.' or byte == '_' or byte == '~';
        if (unreserved) {
            try encoded.append(allocator, byte);
        } else {
            try encoded.appendSlice(allocator, &.{ '%', hex[byte >> 4], hex[byte & 0x0f] });
        }
    }
    return encoded.toOwnedSlice(allocator);
}

fn previousReleasePatchSource(
    previous: std.json.Value,
    expected_identifier: []const u8,
    expected_channel: []const u8,
    expected_platform: []const u8,
    expected_arch: []const u8,
    expected_artifact_file: []const u8,
) ?PreviousReleasePatchSource {
    if (previous != .object) return null;
    const object = previous.object;
    const platform = getStringFieldFromObject(object, "platform") orelse return null;
    const arch = getStringFieldFromObject(object, "arch") orelse return null;
    const hash = getStringFieldFromObject(object, "hash") orelse return null;
    if (!std.mem.eql(u8, platform, expected_platform) or
        !std.mem.eql(u8, arch, expected_arch) or
        !isElectrobunReleaseHash(hash))
    {
        return null;
    }

    if (object.get("schemaVersion")) |schema_version| {
        if (schema_version != .integer or schema_version.integer != 1) return null;
        const identifier = getStringFieldFromObject(object, "identifier") orelse return null;
        const channel = getStringFieldFromObject(object, "channel") orelse return null;
        if (!std.mem.eql(u8, identifier, expected_identifier) or
            !std.mem.eql(u8, channel, expected_channel))
        {
            return null;
        }

        const artifact = getObjectFieldFromObject(object, "artifact") orelse return null;
        const artifact_file = getStringFieldFromObject(artifact, "file") orelse return null;
        validateSafeOutputSegment(artifact_file) catch return null;
        if (!std.mem.eql(u8, artifact_file, expected_artifact_file)) return null;
        return .{ .hash = hash, .artifact_file = artifact_file };
    }

    // Electrobun 1.x manifests predate schema, identity, channel, and artifact
    // fields. Their archive name followed the same platform-prefix convention,
    // so use the locally derived safe name while retaining platform/arch checks.
    if (object.get("identifier") != null or
        object.get("channel") != null or
        object.get("artifact") != null)
    {
        return null;
    }
    return .{ .hash = hash, .artifact_file = expected_artifact_file };
}

fn cacheBustedReleaseUrl(
    allocator: std.mem.Allocator,
    base_url: []const u8,
    encoded_file: []const u8,
    cache_buster: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}?cache={s}", .{
        base_url,
        encoded_file,
        cache_buster,
    });
}

fn generateDeltaPatch(
    ctx: *const Context,
    config: CommandContext,
    platform_paths: PlatformPaths,
    current_tar_path: []const u8,
) !?[]const u8 {
    if (!releaseGeneratesPatch(config.root)) {
        ctx.writeStdout("delta patch generation disabled\n", .{});
        return null;
    }
    const base_url = std.mem.trimEnd(u8, try releaseBaseUrl(ctx, config.root), "/");
    if (base_url.len == 0) {
        ctx.writeStdout("no release.baseUrl configured; skipping delta patch\n", .{});
        return null;
    }
    if (!pathExists(ctx.io, platform_paths.bsdiffTool()) or !pathExists(ctx.io, platform_paths.zstdTool())) {
        ctx.writeStderr("hutch electrobun: bsdiff or zig-zstd missing; skipping delta patch\n", .{});
        return null;
    }

    const prefix = try releasePlatformPrefix(ctx, config);
    const compressed_name = std.fs.path.basename(try std.mem.concat(ctx.allocator, u8, &.{ current_tar_path, ".zst" }));
    const expected_archive_file = try std.mem.concat(ctx.allocator, u8, &.{ prefix, "-", compressed_name });
    var cache_random: [16]u8 = undefined;
    ctx.io.random(&cache_random);
    const cache_buster = std.fmt.bytesToHex(cache_random, .lower);
    const update_file = try std.fmt.allocPrint(ctx.allocator, "{s}-update.json", .{prefix});
    // Managed hosting exposes the same flat artifact folder as a static host.
    // Both the canonical manifest and its archive use this one configured base.
    const update_url = try cacheBustedReleaseUrl(ctx.allocator, base_url, update_file, &cache_buster);
    const update_bytes = fetchOptionalBytes(ctx, update_url, 1024 * 1024) catch |err| {
        ctx.writeStderr("hutch electrobun: could not fetch previous update metadata ({s}); skipping delta patch\n", .{@errorName(err)});
        return null;
    } orelse {
        ctx.writeStdout("no previous release found; skipping delta patch\n", .{});
        return null;
    };
    const previous = std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, update_bytes, .{}) catch {
        ctx.writeStderr("hutch electrobun: previous update metadata is invalid; skipping delta patch\n", .{});
        return null;
    };
    const previous_source = previousReleasePatchSource(
        previous,
        try getAppIdentifier(ctx, config),
        buildEnvironmentName(config.build_env),
        osName(),
        ctx.target.archName(),
        expected_archive_file,
    ) orelse {
        ctx.writeStderr("hutch electrobun: previous update metadata does not match this release; skipping delta patch\n", .{});
        return null;
    };

    const encoded_artifact_file = try encodeUrlPathSegment(ctx.allocator, previous_source.artifact_file);
    const archive_url = try cacheBustedReleaseUrl(
        ctx.allocator,
        base_url,
        encoded_artifact_file,
        &cache_buster,
    );
    const previous_archive = fetchOptionalBytes(ctx, archive_url, max_release_download_bytes) catch |err| {
        ctx.writeStderr("hutch electrobun: could not fetch previous update bundle ({s}); skipping delta patch\n", .{@errorName(err)});
        return null;
    } orelse {
        ctx.writeStdout("previous update bundle not found; skipping delta patch\n", .{});
        return null;
    };

    const previous_zstd_path = try std.fs.path.join(ctx.allocator, &.{ std.fs.path.dirname(current_tar_path).?, "prev.tar.zst" });
    const previous_tar_path = try std.fs.path.join(ctx.allocator, &.{ std.fs.path.dirname(current_tar_path).?, "prev.tar" });
    defer std.Io.Dir.cwd().deleteFile(ctx.io, previous_zstd_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(ctx.io, previous_tar_path) catch {};
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = previous_zstd_path,
        .data = previous_archive,
    });
    if (!try runReleaseCommandSuccess(
        ctx,
        &.{ platform_paths.zstdTool(), "decompress", "-i", previous_zstd_path, "-o", previous_tar_path },
        ctx.project_root,
        null,
    )) {
        ctx.writeStderr("hutch electrobun: failed to decompress previous update bundle; skipping delta patch\n", .{});
        return null;
    }

    const patch_path = try std.fs.path.join(
        ctx.allocator,
        &.{ std.fs.path.dirname(current_tar_path).?, try std.mem.concat(ctx.allocator, u8, &.{ previous_source.hash, ".patch" }) },
    );
    if (!try runReleaseCommandSuccess(
        ctx,
        &.{ platform_paths.bsdiffTool(), previous_tar_path, current_tar_path, patch_path, "--use-zstd" },
        ctx.project_root,
        null,
    )) {
        std.Io.Dir.cwd().deleteFile(ctx.io, patch_path) catch {};
        ctx.writeStderr("hutch electrobun: delta generation failed; the full update bundle will still be published\n", .{});
        return null;
    }
    return patch_path;
}

fn fetchOptionalBytes(ctx: *const Context, url: []const u8, max_bytes: usize) !?[]const u8 {
    var client: std.http.Client = .{ .allocator = ctx.allocator, .io = ctx.io };
    defer client.deinit();
    client.initDefaultProxies(ctx.allocator, ctx.environ_map) catch {};

    var output: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer output.deinit();
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &output.writer,
        .keep_alive = builtin.os.tag != .windows,
    });
    const status: u16 = @backingInt(result.status);
    if (status == 404) return null;
    if (status < 200 or status >= 300) return error.ReleaseDownloadFailed;
    if (output.written().len > max_bytes) return error.ReleaseDownloadTooLarge;
    return try output.toOwnedSlice();
}

fn getStringField(value: std.json.Value, field: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const item = value.object.get(field) orelse return null;
    return if (item == .string) item.string else null;
}

fn runReleaseCommand(
    ctx: *const Context,
    argv: []const []const u8,
    cwd: []const u8,
    environment: ?*const std.process.Environ.Map,
) !void {
    if (!try runReleaseCommandSuccess(ctx, argv, cwd, environment)) {
        ctx.writeStderr("hutch electrobun: command failed: {s}\n", .{argv[0]});
        return error.ReleaseCommandFailed;
    }
}

fn runReleaseCommandSuccess(
    ctx: *const Context,
    argv: []const []const u8,
    cwd: []const u8,
    environment: ?*const std.process.Environ.Map,
) !bool {
    if (builtin.is_test) {
        // Keep subprocess output outside the test runner's stdout protocol.
        // Capturing also avoids reopening its stderr pipe on Windows, where
        // passing that pipe as SpawnOptions.StdIo.file fails with NoDevice.
        const result = try std.process.run(ctx.allocator, ctx.io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = environment orelse ctx.environ_map,
            .create_no_window = true,
        });
        defer ctx.allocator.free(result.stdout);
        defer ctx.allocator.free(result.stderr);
        if (result.stdout.len > 0) ctx.writeStderr("{s}", .{result.stdout});
        if (result.stderr.len > 0) ctx.writeStderr("{s}", .{result.stderr});
        return termExitCode(result.term) == 0;
    }
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = environment orelse ctx.environ_map,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
        .create_no_window = true,
    });
    defer child.kill(ctx.io);
    return termExitCode(try child.wait(ctx.io)) == 0;
}

fn createOuterWrapper(
    ctx: *const Context,
    config: CommandContext,
    bundle: AppBundlePaths,
    platform_paths: PlatformPaths,
    hash: []const u8,
    compressed_tar_path: []const u8,
) !void {
    if (try expandedMacosBundle(config.root)) return;
    try recreateDirWithin(ctx, bundle.build_root, bundle.bundle_root);
    try createOutputDirWithin(ctx, bundle.bundle_root, bundle.exec_dir);
    try createOutputDirWithin(ctx, bundle.bundle_root, bundle.resources_dir);
    if (builtin.os.tag == .macos) {
        try writeInfoPlist(ctx, config, bundle);
    }

    const wrapped_archive_path = try std.fs.path.join(
        ctx.allocator,
        &.{ bundle.resources_dir, try std.mem.concat(ctx.allocator, u8, &.{ hash, ".tar.zst" }) },
    );
    try copyPath(ctx, compressed_tar_path, wrapped_archive_path);
    try copyPath(
        ctx,
        platform_paths.extractor,
        try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, launcherFileName() }),
    );
    try writeExtractorMetadata(
        ctx,
        config,
        hash,
        try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "metadata.json" }),
    );
    try installBundleAssets(ctx, config, bundle, false);
}

test "expanded macOS packaging preserves the runnable payload while default packaging wraps it" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .cottontail_home = "", .cottontail_binary = "", .project_root = root_path };
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"app":{"name":"Expanded App","identifier":"dev.example.expanded","version":"1.2.3"},"build":{"mac":{"bundleMode":"expanded"}},"release":{"installer":{"showProgress":false}}}
    , .{});
    const config = CommandContext{ .raw_json = "", .root = root, .build_env = .canary };
    const bundle = try appBundlePaths(&ctx, config);
    try std.Io.Dir.cwd().createDirPath(io, bundle.exec_dir);
    try std.Io.Dir.cwd().createDirPath(io, bundle.resources_dir);
    const launcher_path = try std.fs.path.join(allocator, &.{ bundle.exec_dir, launcherFileName() });
    const manager_path = try std.fs.path.join(allocator, &.{ bundle.resources_dir, "uninstall" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = launcher_path, .data = "REAL LAUNCHER" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manager_path, .data = "BUNDLED MANAGER" });
    const source_extractor = try std.fs.path.join(allocator, &.{ root_path, "extractor" });
    const source_archive = try std.fs.path.join(allocator, &.{ root_path, "payload.tar.zst" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = source_extractor, .data = "EXTRACTOR" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = source_archive, .data = "SIGNED PAYLOAD ARCHIVE" });
    const paths = PlatformPaths{
        .shared_dist_dir = "",
        .electrobun_version = "",
        .devkit = null,
        .projection = null,
        .launcher = "",
        .main_js = "",
        .preload_full_js = "",
        .preload_sandboxed_js = "",
        .core_lib = "",
        .native_wrapper = "",
        .native_wrapper_cef = "",
        .libasar = "",
        .process_helper = "",
        .cef_dir = "",
        .wgpu_lib = "",
        .wgpu_auxiliary_libraries = &.{},
        .extractor = source_extractor,
        .bsdiff = "",
        .bspatch = "",
        .zig_zstd = "",
    };
    const before = try hashBundle(&ctx, bundle.bundle_root, &.{});
    try createOuterWrapper(&ctx, config, bundle, paths, "payload-hash", source_archive);
    try std.testing.expectEqualStrings(before, try hashBundle(&ctx, bundle.bundle_root, &.{}));
    try std.testing.expect(pathExists(io, manager_path));
    try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ bundle.resources_dir, "metadata.json" })));
    try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ bundle.resources_dir, "payload-hash.tar.zst" })));
    // The default still replaces the payload with the extractor and embeds
    // the archive. Expanded mode never changes the standalone update archive.
    root.object.getPtr("build").?.object.getPtr("mac").?.object.getPtr("bundleMode").?.* = .{ .string = "self-extracting" };
    try createOuterWrapper(&ctx, config, bundle, paths, "payload-hash", source_archive);
    const installed_launcher = try std.Io.Dir.cwd().readFileAlloc(io, launcher_path, allocator, .limited(1024));
    try std.testing.expectEqualStrings("EXTRACTOR", installed_launcher);
    try std.testing.expect(!pathExists(io, manager_path));
    const adjacent_metadata = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(allocator, &.{ bundle.resources_dir, "metadata.json" }), allocator, .limited(4096));
    const parsed_metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, adjacent_metadata, .{});
    try std.testing.expect(!parsed_metadata.object.get("showProgress").?.bool);
    try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ bundle.resources_dir, "payload-hash.tar.zst" })));
    const archive = try std.Io.Dir.cwd().readFileAlloc(io, source_archive, allocator, .limited(1024));
    try std.testing.expectEqualStrings("SIGNED PAYLOAD ARCHIVE", archive);
}

fn macIconSource(ctx: *const Context, root: std.json.Value, icons: []const u8) !?[]const u8 {
    const source = try absoluteProjectPath(ctx, icons);
    if (!std.mem.eql(u8, icons, "icon.iconset") or pathExists(ctx.io, source)) return source;
    const process = try getMainProcess(root);
    if (process != .spark and process != .hop) return source;

    // Like copySparkResources, look beside the entrypoint. The outer release
    // wrapper has no unpacked resources, and artwork is optional in both bundles.
    const entry = try resolveMainEntrypoint(ctx, root, process);
    const png = try std.fs.path.join(ctx.allocator, &.{ dirnameOrSelf(entry), "icon.png" });
    std.Io.Dir.accessAbsolute(ctx.io, png, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return png;
}

fn hopIconSet(ctx: *const Context, png: []const u8) ![]const u8 {
    const temp = try ensureCliTempDir(ctx);
    const icons = try std.fs.path.join(ctx.allocator, &.{ temp, "Hop.iconset" });
    try createOutputDirWithin(ctx, temp, icons);
    for ([_]usize{ 16, 32, 128, 256, 512 }) |points| {
        for ([_]usize{ 1, 2 }) |scale| {
            const size = try std.fmt.allocPrint(ctx.allocator, "{d}", .{points * scale});
            const filename = try std.fmt.allocPrint(ctx.allocator, "icon_{d}x{d}{s}.png", .{ points, points, if (scale == 2) "@2x" else "" });
            const output = try std.fs.path.join(ctx.allocator, &.{ icons, filename });
            const result = try std.process.run(ctx.allocator, ctx.io, .{
                .argv = &.{ "/usr/bin/sips", "-z", size, size, png, "--out", output },
                .cwd = .{ .path = ctx.project_root },
                .environ_map = ctx.environ_map,
            });
            defer ctx.allocator.free(result.stdout);
            defer ctx.allocator.free(result.stderr);
            if (termExitCode(result.term) != 0) {
                ctx.writeStderr("hutch electrobun: could not resize {s}: {s}\n", .{ png, result.stderr });
                return error.ReleaseCommandFailed;
            }
        }
    }
    return icons;
}

fn installBundleAssets(
    ctx: *const Context,
    config: CommandContext,
    bundle: AppBundlePaths,
    embed_main_process_icon: bool,
) !void {
    switch (builtin.os.tag) {
        .macos => {
            const platform = platformBuildObject(config.root) orelse return;
            if (getStringFieldFromObject(platform, "icons")) |icons| icon: {
                const input = try macIconSource(ctx, config.root, icons) orelse break :icon;
                const source = if (std.mem.eql(u8, icons, "icon.iconset") and std.mem.endsWith(u8, input, ".png"))
                    try hopIconSet(ctx, input)
                else
                    input;
                if (!pathExists(ctx.io, source)) {
                    ctx.writeStderr("hutch electrobun: macOS icon source not found: {s}\n", .{source});
                } else {
                    const destination = try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "AppIcon.icns" });
                    if (std.mem.endsWith(u8, icons, ".icon")) {
                        const stem = std.fs.path.stem(std.fs.path.basename(icons));
                        const partial_plist = try std.fs.path.join(ctx.allocator, &.{ bundle.build_root, ".actool-partial-info.plist" });
                        try runReleaseCommand(
                            ctx,
                            &.{
                                "xcrun",
                                "actool",
                                "--compile",
                                bundle.resources_dir,
                                "--app-icon",
                                stem,
                                "--platform",
                                "macosx",
                                "--minimum-deployment-target",
                                "11.0",
                                "--output-partial-info-plist",
                                partial_plist,
                                source,
                            },
                            ctx.project_root,
                            null,
                        );
                        const generated = try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, try std.mem.concat(ctx.allocator, u8, &.{ stem, ".icns" }) });
                        if (pathExists(ctx.io, generated) and !std.mem.eql(u8, generated, destination)) {
                            std.Io.Dir.cwd().deleteFile(ctx.io, destination) catch {};
                            try std.Io.Dir.cwd().rename(generated, std.Io.Dir.cwd(), destination, ctx.io);
                        }
                    } else {
                        try runReleaseCommand(
                            ctx,
                            &.{ "iconutil", "-c", "icns", "-o", destination, source },
                            ctx.project_root,
                            null,
                        );
                    }
                }
            }
            try copyDocumentTypeIcons(ctx, config, bundle.resources_dir);
        },
        .linux => try installLinuxBundleAssets(ctx, config, bundle),
        .windows => {
            if (platformBuildObject(config.root) == null) return;
            const icon_path = try prepareWindowsIcon(ctx, config) orelse return;
            try copyPath(
                ctx,
                icon_path,
                try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "app.ico" }),
            );
            const launcher_path = try std.fs.path.join(
                ctx.allocator,
                &.{ bundle.exec_dir, launcherFileName() },
            );
            try embedWindowsIcon(ctx, launcher_path, icon_path);
            if (embed_main_process_icon) {
                const main_process_path = try std.fs.path.join(
                    ctx.allocator,
                    &.{ bundle.exec_dir, windowsMainProcessExecutableName(try getMainProcess(config.root)) },
                );
                if (!pathExists(ctx.io, main_process_path)) return error.WindowsMainProcessNotFound;
                try embedWindowsIcon(ctx, main_process_path, icon_path);
            }
        },
        else => {},
    }
}

fn installLinuxBundleAssets(ctx: *const Context, config: CommandContext, bundle: AppBundlePaths) !void {
    var icon_available = false;
    if (getObjectField(config.root, "build")) |build| {
        if (getObjectFieldFromObject(build, "linux")) |platform| {
            if (getStringFieldFromObject(platform, "icon")) |icon| {
                const source = try absoluteProjectPath(ctx, icon);
                if (!pathExists(ctx.io, source)) {
                    ctx.writeStderr("hutch electrobun: Linux icon not found: {s}\n", .{source});
                } else {
                    try copyPath(ctx, source, try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "appIcon.png" }));
                    try copyPath(ctx, source, try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "app", "icon.png" }));
                    icon_available = true;
                }
            }
        }
    }

    // No extractor will resolve Exec=launcher to an installed path.
    if (try distributionTarget(config) == .portable) return;
    const app = getObjectField(config.root, "app") orelse return error.InvalidConfig;
    const app_name = try getAppName(ctx, config.root);
    const description = getStringFieldFromObject(app, "description") orelse app_name;
    const artifact_name = try artifactAppFileName(ctx, config);
    const display_name = switch (config.build_env) {
        .stable => app_name,
        .canary => try std.fmt.allocPrint(ctx.allocator, "{s} (Canary)", .{app_name}),
        .dev => try std.fmt.allocPrint(ctx.allocator, "{s} (Development)", .{app_name}),
    };
    // Desktop files require either an absolute path or a theme icon name. The
    // extractor replaces this extensionless bundle placeholder with the final
    // absolute path after installation.
    const icon_line = if (icon_available) "Icon=appIcon\n" else "";
    const desktop = try std.fmt.allocPrint(
        ctx.allocator,
        "[Desktop Entry]\nVersion=1.0\nType=Application\nName={s}\nComment={s}\nExec=launcher\n{s}Terminal=false\nStartupWMClass={s}\nCategories=Utility;\n",
        .{ display_name, description, icon_line, artifact_name },
    );
    const desktop_name = try std.mem.concat(ctx.allocator, u8, &.{ artifact_name, ".desktop" });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fs.path.join(ctx.allocator, &.{ bundle.bundle_root, desktop_name }),
        .data = desktop,
    });
}

fn copyDocumentTypeIcons(
    ctx: *const Context,
    config: CommandContext,
    resources_dir: []const u8,
) !void {
    const app = getObjectField(config.root, "app") orelse return;
    const associations = app.get("fileAssociations") orelse return;
    if (associations != .array) return;
    for (associations.array.items) |association| {
        if (association != .object) continue;
        const icon = getStringFieldFromObject(association.object, "icon") orelse continue;
        const source = try absoluteProjectPath(ctx, icon);
        if (!pathExists(ctx.io, source)) {
            ctx.writeStderr("hutch electrobun: document icon not found: {s}\n", .{source});
            continue;
        }
        try copyPath(
            ctx,
            source,
            try std.fs.path.join(ctx.allocator, &.{ resources_dir, std.fs.path.basename(source) }),
        );
    }
}

fn writeEntitlementsFile(ctx: *const Context, config: CommandContext) ![]const u8 {
    const build_root = try buildOutputRoot(ctx, config);
    const output_path = try std.fs.path.join(ctx.allocator, &.{ build_root, "entitlements.plist" });
    const platform = platformBuildObject(config.root);
    const entitlements: std.json.ObjectMap = if (platform) |object|
        getObjectFieldFromObject(object, "entitlements") orelse std.json.ObjectMap.empty
    else
        std.json.ObjectMap.empty;
    const contents = try entitlementsPlist(ctx.allocator, entitlements);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = output_path,
        .data = contents,
    });
    return output_path;
}

fn entitlementsPlist(
    allocator: std.mem.Allocator,
    entitlements: std.json.ObjectMap,
) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(
        allocator,
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" " ++
            "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
            "<plist version=\"1.0\">\n<dict>\n",
    );

    var iterator = entitlements.iterator();
    while (iterator.next()) |entry| {
        try output.appendSlice(allocator, "    <key>");
        try appendXmlEscaped(&output, allocator, entry.key_ptr.*);
        try output.appendSlice(allocator, "</key>\n");
        try appendEntitlementValue(&output, allocator, entry.value_ptr.*, 4);
        try output.append(allocator, '\n');
    }

    try output.appendSlice(allocator, "</dict>\n</plist>\n");
    return output.toOwnedSlice(allocator);
}

fn appendEntitlementValue(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    value: std.json.Value,
    indent: usize,
) !void {
    try appendSpaces(output, allocator, indent);
    switch (value) {
        .bool => |enabled| try output.appendSlice(
            allocator,
            if (enabled) "<true/>" else "<false/>",
        ),
        .string => |string| {
            try output.appendSlice(allocator, "<string>");
            try appendXmlEscaped(output, allocator, string);
            try output.appendSlice(allocator, "</string>");
        },
        .array => |array| {
            try output.appendSlice(allocator, "<array>\n");
            for (array.items) |item| {
                if (item != .string) return error.InvalidEntitlementValue;
                try appendSpaces(output, allocator, indent + 4);
                try output.appendSlice(allocator, "<string>");
                try appendXmlEscaped(output, allocator, item.string);
                try output.appendSlice(allocator, "</string>\n");
            }
            try appendSpaces(output, allocator, indent);
            try output.appendSlice(allocator, "</array>");
        },
        else => return error.InvalidEntitlementValue,
    }
}

fn appendSpaces(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    count: usize,
) !void {
    try output.appendNTimes(allocator, ' ', count);
}

fn appendXmlEscaped(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    value: []const u8,
) !void {
    for (value) |byte| {
        try output.appendSlice(allocator, switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&apos;",
            else => &.{byte},
        });
    }
}

const SigningTarget = struct {
    path: []const u8,
    relative_path: []const u8,
    is_macho: bool = false,

    fn deepestFirst(_: void, lhs: SigningTarget, rhs: SigningTarget) bool {
        const lhs_depth = std.mem.count(u8, lhs.relative_path, "/");
        const rhs_depth = std.mem.count(u8, rhs.relative_path, "/");
        if (lhs_depth != rhs_depth) {
            return lhs_depth > rhs_depth;
        }
        return std.mem.order(u8, lhs.relative_path, rhs.relative_path) == .lt;
    }
};

// Only a staged JS engine may use a JIT. Never propagate unrelated app
// entitlements to helpers, including their companion executables.
fn isJavaScriptHelper(helpers: []const sidecars.Plan, path: []const u8) bool {
    const root = "Contents/Resources/sidecars/_runtimes/";
    if (!std.mem.startsWith(u8, path, root)) return false;
    const leaf = path[root.len..];
    for (helpers) |plan| switch (plan.runtime) {
        .bun => if (std.mem.eql(u8, leaf, "bun")) return true,
        .cottontail => {
            const prefix = "cottontail-";
            const suffix = "/cottontail";
            if (leaf.len == prefix.len + plan.name.len + suffix.len and std.mem.startsWith(u8, leaf, prefix) and
                std.mem.endsWith(u8, leaf, suffix) and std.mem.eql(u8, leaf[prefix.len..][0..plan.name.len], plan.name)) return true;
        },
        else => {},
    };
    return false;
}

fn engineEntitlements(ctx: *const Context, config: CommandContext, app_file: []const u8) !?[]const u8 {
    const platform = platformBuildObject(config.root) orelse return null;
    const app = getObjectFieldFromObject(platform, "entitlements") orelse return null;
    const key = "com.apple.security.cs.allow-jit";
    if (!getBoolFieldFromObject(app, key)) return null;
    var rights: std.json.ObjectMap = .empty;
    defer rights.deinit(ctx.allocator);
    try rights.put(ctx.allocator, key, .{ .bool = true });
    const contents = try entitlementsPlist(ctx.allocator, rights);
    defer ctx.allocator.free(contents);
    const path = try std.mem.concat(ctx.allocator, u8, &.{ app_file, ".helper.plist" });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = contents });
    return path;
}

test "only declared JavaScript engines can receive the JIT entitlement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"worker":{"mainProcess":"bun","bun":{"entrypoint":"worker.ts"}}}
    , .{});
    const plans = try sidecars.resolve(a, .{ .arch = .x86_64 }, config);
    try std.testing.expect(isJavaScriptHelper(plans, "Contents/Resources/sidecars/_runtimes/bun"));
    try std.testing.expect(!isJavaScriptHelper(plans, "Contents/Resources/sidecars/worker/bun"));
    try std.testing.expect(!isJavaScriptHelper(plans, "Contents/Resources/sidecars/_runtimes/cottontail-worker/cottontail"));
    try std.testing.expect(!isJavaScriptHelper(plans, "Contents/Resources/sidecars/_runtimes/spark"));
}

// Intel linkers can leave the runtime and libraries unsigned. They are
// nested code in Contents/MacOS and must be signed before sealing the app.
// Only touch the staged copies. Keep existing identities and entitlements
// and leave the principal executable for the final post-hook bundle seal.
fn signSparkDevRuntime(ctx: *const Context, exec_dir: []const u8) !void {
    var dir = try std.Io.Dir.openDirAbsolute(ctx.io, exec_dir, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(ctx.io);
    var probe: std.ArrayList([]const u8) = .empty;
    defer probe.deinit(ctx.allocator);
    try probe.appendSlice(ctx.allocator, &.{ "/usr/bin/codesign", "--display" });
    defer for (probe.items[2..]) |path| ctx.allocator.free(path);
    var files = dir.iterate();
    while (try files.next(ctx.io)) |entry| {
        if (entry.kind != .file or std.mem.eql(u8, entry.name, launcherFileName())) continue;
        const path = try std.fs.path.join(ctx.allocator, &.{ exec_dir, entry.name });
        errdefer ctx.allocator.free(path);
        if (try isMachOFile(ctx, path)) {
            try probe.append(ctx.allocator, path);
        } else ctx.allocator.free(path);
    }
    // One probe on normal linker-signed builds. Collect paths before
    // codesign replaces any files in the directory being enumerated.
    if (probe.items.len == 2 or try hasMacSignatures(ctx, probe.items)) return;
    for (probe.items[2..]) |path| try signUnsignedSparkFile(ctx, path);
}

fn signUnsignedSparkFile(ctx: *const Context, path: []const u8) !void {
    if (try hasMacSignatures(ctx, &.{ "/usr/bin/codesign", "--display", path })) return;
    // No --force here. A malformed existing signature must fail closed.
    try runReleaseCommand(ctx, &.{ "/usr/bin/codesign", "--sign", "-", path }, ctx.project_root, null);
}

fn hasMacSignatures(ctx: *const Context, argv: []const []const u8) !bool {
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .environ_map = ctx.environ_map,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(ctx.io);
    return termExitCode(try child.wait(ctx.io)) == 0;
}

fn codesignBundle(
    ctx: *const Context,
    config: CommandContext,
    bundle_root: []const u8,
    entitlements_path: []const u8,
) !void {
    if (builtin.os.tag != .macos) return;
    const developer_id = ctx.environ_map.get("ELECTROBUN_DEVELOPER_ID") orelse {
        ctx.writeStderr(
            "hutch electrobun: ELECTROBUN_DEVELOPER_ID is required for code signing\n",
            .{},
        );
        return error.MissingDeveloperId;
    };

    var binaries: std.ArrayList(SigningTarget) = .empty;
    defer binaries.deinit(ctx.allocator);
    var bundles: std.ArrayList(SigningTarget) = .empty;
    defer bundles.deinit(ctx.allocator);

    var root = try std.Io.Dir.openDirAbsolute(ctx.io, bundle_root, .{ .iterate = true });
    defer root.close(ctx.io);
    var walker = try root.walk(ctx.allocator);
    defer walker.deinit();

    while (try walker.next(ctx.io)) |entry| {
        const absolute_path = try std.fs.path.join(ctx.allocator, &.{ bundle_root, entry.path });
        switch (entry.kind) {
            .file => {
                const is_macho = try isMachOFile(ctx, absolute_path);
                if (!is_macho) continue;
                try binaries.append(ctx.allocator, .{
                    .path = absolute_path,
                    .relative_path = try ctx.allocator.dupe(u8, entry.path),
                    .is_macho = is_macho,
                });
            },
            .directory => {
                if (!isNestedCodeBundle(entry.path)) continue;
                try bundles.append(ctx.allocator, .{
                    .path = absolute_path,
                    .relative_path = try ctx.allocator.dupe(u8, entry.path),
                });
            },
            else => {},
        }
    }

    std.mem.sort(SigningTarget, binaries.items, {}, SigningTarget.deepestFirst);
    std.mem.sort(SigningTarget, bundles.items, {}, SigningTarget.deepestFirst);

    // codesign treats a bundle's principal executable as the entire bundle.
    // Leave it for the bundle pass, after all of its nested code is signed.
    // Canonical paths also match versioned framework executables reached via
    // the framework's root symlink against the files found by the walker.
    var bundle_executables = std.StringHashMap(void).init(ctx.allocator);
    defer bundle_executables.deinit();
    if (try signingBundleExecutable(ctx, bundle_root)) |executable| {
        try bundle_executables.put(executable, {});
    }
    for (bundles.items) |target| {
        if (try signingBundleExecutable(ctx, target.path)) |executable| {
            try bundle_executables.put(executable, {});
        }
    }

    ctx.writeStdout("code signing app bundle...\n", .{});
    // App Store child executables inherit the parent sandbox. Do not grant
    // them the application's profile-bound entitlements or sign libraries
    // with sandbox rights.
    const inherit_rights = if (try packageTarget(config.root, builtin.os.tag) == .pkg) blk: {
        var rights: std.json.ObjectMap = .empty;
        defer rights.deinit(ctx.allocator);
        try rights.put(ctx.allocator, "com.apple.security.app-sandbox", .{ .bool = true });
        try rights.put(ctx.allocator, "com.apple.security.inherit", .{ .bool = true });
        const path = try std.mem.concat(ctx.allocator, u8, &.{ entitlements_path, ".inherit.plist" });
        const contents = try entitlementsPlist(ctx.allocator, rights);
        defer ctx.allocator.free(contents);
        try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = contents });
        break :blk path;
    } else null;
    defer if (inherit_rights) |path| {
        std.Io.Dir.cwd().deleteFile(ctx.io, path) catch {};
        ctx.allocator.free(path);
    };
    var engine_rights: ?[]const u8 = null;
    defer if (engine_rights) |path| {
        std.Io.Dir.cwd().deleteFile(ctx.io, path) catch {};
        ctx.allocator.free(path);
    };
    for (binaries.items) |target| {
        if (target.is_macho) {
            const canonical = try std.Io.Dir.cwd().realPathFileAlloc(ctx.io, target.path, ctx.allocator);
            defer ctx.allocator.free(canonical);
            if (bundle_executables.contains(canonical)) continue;
        }
        try codesignPath(
            ctx,
            developer_id,
            target.path,
            if (inherit_rights != null and machOUsesEntitlements(target.relative_path)) inherit_rights else if (target.is_macho and isJavaScriptHelper(config.helpers, target.relative_path)) blk: {
                if (engine_rights == null) engine_rights = try engineEntitlements(ctx, config, entitlements_path);
                break :blk engine_rights;
            } else if (target.is_macho and machOUsesEntitlements(target.relative_path) and !isCustomSidecar(config, target.relative_path)) entitlements_path else null,
            true,
        );
    }
    for (bundles.items) |target| {
        try codesignPath(
            ctx,
            developer_id,
            target.path,
            if (std.mem.endsWith(u8, target.relative_path, ".app") and !isCustomSidecar(config, target.relative_path)) inherit_rights orelse entitlements_path else null,
            true,
        );
    }
    try codesignPath(ctx, developer_id, bundle_root, entitlements_path, true);
    try runReleaseCommand(
        ctx,
        &.{ "codesign", "--verify", "--deep", "--strict", "--verbose=2", bundle_root },
        ctx.project_root,
        null,
    );
}

fn signingBundleExecutable(ctx: *const Context, bundle_root: []const u8) !?[]const u8 {
    for ([_][]const u8{ "Contents/Info.plist", "Resources/Info.plist", "Info.plist" }) |relative_plist| {
        const plist = try std.fs.path.join(ctx.allocator, &.{ bundle_root, relative_plist });
        if (!pathExists(ctx.io, plist)) continue;
        // plutil handles both XML and binary property lists. Resource-only
        // bundles may omit CFBundleExecutable; codesign still validates the
        // complete bundle in the later container pass.
        const result = try std.process.run(ctx.allocator, ctx.io, .{
            .argv = &.{ "/usr/bin/plutil", "-extract", "CFBundleExecutable", "raw", "-expect", "string", "-o", "-", plist },
            .cwd = .{ .path = ctx.project_root },
            .environ_map = ctx.environ_map,
        });
        defer ctx.allocator.free(result.stdout);
        defer ctx.allocator.free(result.stderr);
        if (termExitCode(result.term) != 0) return null;
        const name = std.mem.trim(u8, result.stdout, "\r\n");
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\") != null) {
            return error.InvalidSigningBundleExecutable;
        }
        for ([_][]const u8{ "Contents/MacOS", "" }) |directory| {
            const executable = try std.fs.path.join(ctx.allocator, &.{ bundle_root, directory, name });
            if (!pathExists(ctx.io, executable)) continue;
            return try std.Io.Dir.cwd().realPathFileAlloc(ctx.io, executable, ctx.allocator);
        }
        return error.SigningBundleExecutableNotFound;
    }
    return null;
}

fn isNestedCodeBundle(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".app") or
        std.mem.endsWith(u8, path, ".framework") or
        std.mem.endsWith(u8, path, ".bundle") or
        std.mem.endsWith(u8, path, ".xpc") or
        std.mem.endsWith(u8, path, ".appex");
}

test "macOS signing seals nested code and Cottontail resources through update archives" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PATH", "/usr/bin:/bin:/usr/sbin:/sbin");
    try environment.put("ELECTROBUN_DEVELOPER_ID", "-");
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &environment,
        .self_exe_path = "hutch",
        .cottontail_home = root,
        .cottontail_binary = "unused",
        .project_root = root,
    };
    const Fixture = struct {
        dir: std.Io.Dir,
        ctx: *const Context,

        fn path(self: @This(), relative: []const u8) ![]const u8 {
            return std.fs.path.join(self.ctx.allocator, &.{ self.ctx.project_root, relative });
        }

        fn write(self: @This(), relative: []const u8, contents: []const u8) !void {
            if (std.fs.path.dirname(relative)) |parent| try self.dir.createDirPath(self.ctx.io, parent);
            try self.dir.writeFile(self.ctx.io, .{ .sub_path = relative, .data = contents });
        }

        fn copy(self: @This(), source: []const u8, destination: []const u8) !void {
            if (std.fs.path.dirname(destination)) |parent| try self.dir.createDirPath(self.ctx.io, parent);
            try std.Io.Dir.copyFile(self.dir, source, self.dir, destination, self.ctx.io, .{
                .permissions = .executable_file,
            });
        }

        fn plist(self: @This(), relative: []const u8, identifier: []const u8, kind: []const u8, executable: ?[]const u8) !void {
            const executable_entry = if (executable) |name|
                try std.fmt.allocPrint(self.ctx.allocator, "<key>CFBundleExecutable</key><string>{s}</string>", .{name})
            else
                "";
            try self.write(relative, try std.fmt.allocPrint(
                self.ctx.allocator,
                "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict>" ++
                    "<key>CFBundleIdentifier</key><string>dev.hutch.signing.{s}</string>" ++
                    "<key>CFBundlePackageType</key><string>{s}</string>" ++
                    "<key>CFBundleVersion</key><string>1</string>{s}</dict></plist>",
                .{ identifier, kind, executable_entry },
            ));
        }

        fn command(self: @This(), argv: []const []const u8) ![]const u8 {
            const result = try std.process.run(self.ctx.allocator, self.ctx.io, .{
                .argv = argv,
                .cwd = .{ .path = self.ctx.project_root },
                .environ_map = self.ctx.environ_map,
            });
            if (termExitCode(result.term) != 0) {
                std.debug.print("signing fixture command {s} failed:\n{s}\n{s}\n", .{ argv[0], result.stdout, result.stderr });
            }
            try std.testing.expectEqual(@as(u8, 0), termExitCode(result.term));
            return result.stdout;
        }

        fn expectUnsigned(self: @This(), relative: []const u8) !void {
            const result = try std.process.run(self.ctx.allocator, self.ctx.io, .{
                .argv = &.{ "/usr/bin/codesign", "--verify", try self.path(relative) },
                .environ_map = self.ctx.environ_map,
            });
            try std.testing.expect(termExitCode(result.term) != 0);
            try std.testing.expect(std.mem.indexOf(u8, result.stderr, "not signed at all") != null);
        }
    };
    const fixture = Fixture{ .dir = tmp.dir, .ctx = &ctx };

    // Intel Mach-O files can be signed on both Mac architectures. Suppress
    // clang's implicit ad-hoc signature so an existing signature cannot hide
    // an incorrect signing order. The fixture binaries are never executed.
    try fixture.write("main.c", "int main(void) { return 0; }\n");
    _ = try fixture.command(&.{
        "/usr/bin/clang", "-target", "x86_64-apple-macos14", "-Wl,-no_adhoc_codesign",
        "main.c",         "-o",      "unsigned-main",
    });
    try fixture.expectUnsigned("unsigned-main");
    try fixture.write("library.c", "int signing_fixture_value(void) { return 42; }\n");
    _ = try fixture.command(&.{
        "/usr/bin/clang", "-target",   "x86_64-apple-macos14", "-Wl,-no_adhoc_codesign",
        "-dynamiclib",    "library.c", "-o",                   "unsigned-library",
    });
    try fixture.expectUnsigned("unsigned-library");

    // Use real unsigned Intel artifacts even when running on Apple Silicon.
    const dev = "Spark dev 雪.app";
    const bin = dev ++ "/Contents/MacOS";
    try fixture.plist(dev ++ "/Contents/Info.plist", "dev", "APPL", "launcher");
    try fixture.copy("unsigned-main", bin ++ "/launcher");
    try fixture.copy("unsigned-main", bin ++ "/spark");
    try fixture.copy("unsigned-library", bin ++ "/libasar.dylib");
    try fixture.copy("unsigned-library", bin ++ "/presigned.dylib");
    const worker = dev ++ "/Contents/Resources/sidecars/_runtimes/spark";
    try fixture.copy("unsigned-main", worker);
    const presigned = try fixture.path(bin ++ "/presigned.dylib");
    _ = try fixture.command(&.{ "/usr/bin/codesign", "--sign", "-", "--identifier", "original.test", presigned });
    const before = try tmp.dir.readFileAlloc(io, bin ++ "/presigned.dylib", allocator, .limited(1024 * 1024));
    try signSparkDevRuntime(&ctx, try fixture.path(bin));
    try signSparkDevRuntime(&ctx, try fixture.path(bin));
    try fixture.expectUnsigned(worker);
    try signUnsignedSparkFile(&ctx, try fixture.path(worker));
    try fixture.expectUnsigned(bin ++ "/launcher");
    try fixture.expectUnsigned("unsigned-library");
    try std.testing.expectEqualSlices(u8, before, try tmp.dir.readFileAlloc(io, bin ++ "/presigned.dylib", allocator, .limited(1024 * 1024)));
    _ = try fixture.command(&.{ "/usr/bin/codesign", "--force", "--sign", "-", try fixture.path(dev) });
    _ = try fixture.command(&.{ "/usr/bin/codesign", "--verify", "--deep", "--strict", try fixture.path(dev) });
    _ = try fixture.command(&.{ "/usr/bin/codesign", "--verify", "--strict", try fixture.path(worker) });

    const app = "Signing Regression.app";
    const helper = app ++ "/Contents/Frameworks/Helper.app";
    const service = helper ++ "/Contents/XPCServices/Child.xpc";
    const framework = app ++ "/Contents/Frameworks/Fixture.framework";
    const resource_bundle = app ++ "/Contents/Resources/Assets.bundle";
    // A non-launcher principal prevents a hard-coded launcher exclusion from
    // passing. The unrelated launcher and zig-zstd have equal path lengths;
    // shorter bun also catches sorting the principal ahead of a bare sibling.
    try fixture.plist(app ++ "/Contents/Info.plist", "app", "APPL", "main");
    try fixture.plist(helper ++ "/Contents/Info.plist", "helper", "APPL", "helper-main");
    try fixture.plist(service ++ "/Contents/Info.plist", "service", "XPC!", "service-main");
    try fixture.plist(framework ++ "/Versions/A/Resources/Info.plist", "framework", "FMWK", "Fixture");
    try fixture.plist(resource_bundle ++ "/Contents/Info.plist", "assets", "BNDL", null);
    // Third-party nested bundles may ship binary plists.
    _ = try fixture.command(&.{ "/usr/bin/plutil", "-convert", "binary1", try fixture.path(helper ++ "/Contents/Info.plist") });
    for ([_][]const u8{
        app ++ "/Contents/MacOS/main",
        app ++ "/Contents/MacOS/launcher",
        app ++ "/Contents/MacOS/zig-zstd",
        app ++ "/Contents/MacOS/bun",
        helper ++ "/Contents/MacOS/helper-main",
        helper ++ "/Contents/MacOS/a",
        service ++ "/Contents/MacOS/service-main",
        service ++ "/Contents/MacOS/z",
    }) |destination| try fixture.copy("unsigned-main", destination);
    try fixture.copy("unsigned-library", framework ++ "/Versions/A/Fixture");
    try fixture.copy("unsigned-library", framework ++ "/Versions/A/Libraries/libfixture.dylib");
    try tmp.dir.symLink(io, "A", framework ++ "/Versions/Current", .{ .is_directory = true });
    try tmp.dir.symLink(io, "Versions/Current/Fixture", framework ++ "/Fixture", .{});
    try tmp.dir.symLink(io, "Versions/Current/Resources", framework ++ "/Resources", .{ .is_directory = true });
    try fixture.write(resource_bundle ++ "/Contents/Resources/data.txt", "sealed fixture resource\n");
    try fixture.write("runtime/cottontail-core/host-bootstrap.jsc", "opaque bytecode fixture\n");
    try fixture.write("runtime/cottontail-stdlib/sqlite/main.jsc", "capability bytecode fixture\n");
    try fixture.copy("unsigned-library", "runtime/cottontail-stdlib/sqlite/sqlite.dylib");
    const fixture_bundle = AppBundlePaths{
        .build_root = root,
        .bundle_root = try fixture.path(app),
        .exec_dir = try fixture.path(app ++ "/Contents/MacOS"),
        .resources_dir = try fixture.path(app ++ "/Contents/Resources"),
        .frameworks_dir = null,
        .app_code_dir = try fixture.path(app ++ "/Contents/Resources/app"),
    };
    try installCottontailRuntimeAssets(&ctx, fixture_bundle, try fixture.path("runtime"), &.{"sqlite"});
    const bytecode = app ++ "/Contents/Resources/cottontail-core/host-bootstrap.jsc";
    const capability_library = app ++ "/Contents/Resources/cottontail-stdlib/sqlite/sqlite.dylib";
    try fixture.write("entitlements.plist", "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict>" ++
        "<key>com.apple.security.cs.allow-jit</key><true/></dict></plist>");

    const config = CommandContext{
        .raw_json = "",
        .root = .null,
        .build_env = .canary,
        .helpers = try sidecars.resolve(allocator, .{ .arch = .x86_64 }, try std.json.parseFromSliceLeaky(std.json.Value, allocator,
            \\{"converter":{"binary":"unsigned-main"}}
        , .{})),
    };
    const resources = try tmp.dir.openDir(io, app ++ "/Contents/Resources", .{});
    defer resources.close(io);
    _ = try sidecars.stage(allocator, io, .{ .arch = .x86_64 }, tmp.dir, resources, config.helpers);
    const vendor = app ++ "/Contents/Resources/sidecars/converter/unsigned-main";
    try codesignBundle(&ctx, config, try fixture.path(app), try fixture.path("entitlements.plist"));
    const vendor_rights = try fixture.command(&.{ "/usr/bin/codesign", "--display", "--entitlements", "-", "--xml", try fixture.path(vendor) });
    try std.testing.expect(std.mem.indexOf(u8, vendor_rights, "allow-jit") == null);
    _ = try fixture.command(&.{ "/usr/bin/codesign", "--verify", "--deep", "--strict", try fixture.path(app) });
    for ([_][]const u8{ helper, service, framework, resource_bundle, capability_library }) |relative| {
        _ = try fixture.command(&.{ "/usr/bin/codesign", "--verify", "--strict", try fixture.path(relative) });
    }
    // Generic-file signatures live in xattrs, which release tar deliberately
    // excludes. Bytecode must be sealed as a resource, never signed separately.
    try fixture.expectUnsigned(bytecode);
    try createBundleTar(&ctx, fixture_bundle.bundle_root, try fixture.path("signed.tar"));
    try tmp.dir.createDirPath(io, "restored");
    _ = try fixture.command(&.{ "/usr/bin/tar", "-xf", "signed.tar", "-C", "restored" });
    const restored_app = "restored/" ++ app;
    _ = try fixture.command(&.{ "/usr/bin/codesign", "--verify", "--deep", "--strict", try fixture.path(restored_app) });
    for ([_][]const u8{ "cottontail-core", "cottontail-stdlib" }) |name| {
        var link_buffer: [128]u8 = undefined;
        const link = try std.fs.path.join(allocator, &.{ restored_app, "Contents/MacOS", name });
        const target_len = try tmp.dir.readLink(io, link, &link_buffer);
        try std.testing.expectEqualStrings(try std.mem.concat(allocator, u8, &.{ "../Resources/", name }), link_buffer[0..target_len]);
    }
    _ = try fixture.command(&.{ "/usr/bin/codesign", "--verify", "--strict", try fixture.path("restored/" ++ capability_library) });
    _ = try fixture.command(&.{ "/usr/bin/codesign", "--verify", "--strict", try fixture.path("restored/" ++ vendor) });
    const restored_helper = try tmp.dir.statFile(io, "restored/" ++ vendor, .{});
    try std.testing.expect(restored_helper.permissions.toMode() & 0o111 != 0);
    try fixture.write("restored/" ++ bytecode, "tampered bytecode resource\n");
    const tampered_bytecode = try std.process.run(allocator, io, .{
        .argv = &.{ "/usr/bin/codesign", "--verify", "--deep", "--strict", try fixture.path(restored_app) },
        .environ_map = &environment,
    });
    try std.testing.expect(termExitCode(tampered_bytecode.term) != 0);
    for ([_][]const u8{ app, helper, app ++ "/Contents/MacOS/bun", app ++ "/Contents/MacOS/launcher" }) |relative| {
        const entitlements = try fixture.command(&.{
            "/usr/bin/codesign", "--display", "--entitlements", "-", "--xml", try fixture.path(relative),
        });
        try std.testing.expect(std.mem.indexOf(u8, entitlements, "<key>com.apple.security.cs.allow-jit</key>") != null);
        try std.testing.expect(std.mem.indexOf(u8, entitlements, "<true/>") != null);
    }
    // Verify that nested resources are sealed by the final outer signature.
    try fixture.write(resource_bundle ++ "/Contents/Resources/data.txt", "changed after signing\n");
    const tampered = try std.process.run(allocator, io, .{
        .argv = &.{ "/usr/bin/codesign", "--verify", "--deep", "--strict", try fixture.path(app) },
        .environ_map = &environment,
    });
    try std.testing.expect(termExitCode(tampered.term) != 0);
}

// Vendor tools do not inherit app capabilities such as JIT and unsigned memory.
fn isCustomSidecar(config: CommandContext, path: []const u8) bool {
    return config.helpers.len != 0 and std.mem.startsWith(u8, path, "Contents/Resources/sidecars/");
}

fn machOUsesEntitlements(path: []const u8) bool {
    return !std.mem.endsWith(u8, path, ".dylib") and
        !std.mem.endsWith(u8, path, ".node") and
        std.mem.indexOf(u8, path, ".framework/") == null;
}

fn isMachOFile(ctx: *const Context, absolute_path: []const u8) !bool {
    const file = std.Io.Dir.openFileAbsolute(ctx.io, absolute_path, .{}) catch return false;
    defer file.close(ctx.io);
    var reader_buffer: [4]u8 = undefined;
    var magic: [4]u8 = undefined;
    var reader = file.reader(ctx.io, &reader_buffer);
    const count = reader.interface.readSliceShort(&magic) catch return false;
    if (count != magic.len) return false;

    const known_magics = [_][4]u8{
        .{ 0xfe, 0xed, 0xfa, 0xce },
        .{ 0xce, 0xfa, 0xed, 0xfe },
        .{ 0xfe, 0xed, 0xfa, 0xcf },
        .{ 0xcf, 0xfa, 0xed, 0xfe },
        .{ 0xca, 0xfe, 0xba, 0xbe },
        .{ 0xbe, 0xba, 0xfe, 0xca },
        .{ 0xca, 0xfe, 0xba, 0xbf },
        .{ 0xbf, 0xba, 0xfe, 0xca },
    };
    for (known_magics) |known| {
        if (std.mem.eql(u8, &magic, &known)) return true;
    }
    return false;
}

fn codesignPath(
    ctx: *const Context,
    developer_id: []const u8,
    path: []const u8,
    entitlements_path: ?[]const u8,
    hardened_runtime: bool,
) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.allocator);
    try argv.appendSlice(ctx.allocator, &.{
        "codesign",
        "--force",
        "--verbose",
        "--timestamp",
        "--sign",
        developer_id,
    });
    if (hardened_runtime) {
        try argv.appendSlice(ctx.allocator, &.{ "--options", "runtime" });
    }
    if (entitlements_path) |entitlements| {
        try argv.appendSlice(ctx.allocator, &.{ "--entitlements", entitlements });
    }
    try argv.append(ctx.allocator, path);
    try runReleaseCommand(ctx, argv.items, ctx.project_root, null);
}

fn codesignDmg(ctx: *const Context, dmg_path: []const u8) !void {
    if (builtin.os.tag != .macos) return;
    const developer_id = ctx.environ_map.get("ELECTROBUN_DEVELOPER_ID") orelse {
        ctx.writeStderr(
            "hutch electrobun: ELECTROBUN_DEVELOPER_ID is required for code signing\n",
            .{},
        );
        return error.MissingDeveloperId;
    };
    try codesignPath(ctx, developer_id, dmg_path, null, false);
    try runReleaseCommand(
        ctx,
        &.{ "codesign", "--verify", "--verbose=2", dmg_path },
        ctx.project_root,
        null,
    );
}

fn notarizeAndStaple(ctx: *const Context, app_or_dmg_path: []const u8) !void {
    return notarizeReleasePath(ctx, app_or_dmg_path, true);
}

fn notarizeReleasePath(ctx: *const Context, app_or_dmg_path: []const u8, staple: bool) !void {
    if (builtin.os.tag != .macos) return;

    var submission_path = app_or_dmg_path;
    var archive_path: ?[]const u8 = null;
    if (!staple or std.mem.endsWith(u8, app_or_dmg_path, ".app")) {
        const zip_path = try std.mem.concat(ctx.allocator, u8, &.{ app_or_dmg_path, ".zip" });
        std.Io.Dir.cwd().deleteFile(ctx.io, zip_path) catch {};
        try runReleaseCommand(
            ctx,
            &.{ "/usr/bin/ditto", "-c", "-k", "--keepParent", app_or_dmg_path, zip_path },
            ctx.project_root,
            null,
        );
        submission_path = zip_path;
        archive_path = zip_path;
    }
    defer if (archive_path) |path| {
        std.Io.Dir.cwd().deleteFile(ctx.io, path) catch {};
    };

    const argv = notarizationCommand(ctx.io, ctx.environ_map, submission_path) catch |err| {
        if (err == error.AppleApiKeyNotFound) {
            ctx.writeStderr(
                "hutch electrobun: ELECTROBUN_APPLEAPIKEYPATH does not exist: {s}\n",
                .{ctx.environ_map.get("ELECTROBUN_APPLEAPIKEYPATH").?},
            );
        } else {
            ctx.writeStderr(
                "hutch electrobun: notarization requires App Store Connect API key credentials " ++
                    "(ELECTROBUN_APPLEAPIISSUER, ELECTROBUN_APPLEAPIKEY, " ++
                    "ELECTROBUN_APPLEAPIKEYPATH) or Apple ID credentials " ++
                    "(ELECTROBUN_APPLEID, ELECTROBUN_APPLEIDPASS, ELECTROBUN_TEAMID)\n",
                .{},
            );
        }
        return err;
    };

    ctx.writeStdout("submitting {s} for notarization...\n", .{std.fs.path.basename(app_or_dmg_path)});
    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = &argv,
        .cwd = .{ .path = ctx.project_root },
        .environ_map = ctx.environ_map,
        .create_no_window = true,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);
    if (result.stderr.len > 0) ctx.writeStderr("{s}", .{result.stderr});
    if (termExitCode(result.term) != 0) return error.NotarizationFailed;
    if (!try notarizationAccepted(ctx.allocator, result.stdout)) {
        ctx.writeStderr("hutch electrobun: Apple rejected the notarization submission\n{s}\n", .{result.stdout});
        return error.NotarizationRejected;
    }
    // A standalone command-line executable can be submitted in a zip, but
    // stapler only supports app bundles, disk images, and installer packages.
    if (!staple) return;
    try runReleaseCommand(
        ctx,
        &.{ "xcrun", "stapler", "staple", app_or_dmg_path },
        ctx.project_root,
        null,
    );
    try runReleaseCommand(
        ctx,
        &.{ "xcrun", "stapler", "validate", app_or_dmg_path },
        ctx.project_root,
        null,
    );
}

// Keep credentials as individual argv elements, including key paths containing
// spaces. This builds a command without submitting anything to Apple.
fn notarizationCommand(
    io: std.Io,
    environment: *const std.process.Environ.Map,
    submission_path: []const u8,
) ![13][]const u8 {
    const api_issuer = environment.get("ELECTROBUN_APPLEAPIISSUER");
    const api_key_id = environment.get("ELECTROBUN_APPLEAPIKEY");
    const api_key_path = environment.get("ELECTROBUN_APPLEAPIKEYPATH");
    const apple_id = environment.get("ELECTROBUN_APPLEID");
    const apple_id_password = environment.get("ELECTROBUN_APPLEIDPASS");
    const team_id = environment.get("ELECTROBUN_TEAMID");

    const credentials: [6][]const u8 = if (api_issuer != null and api_key_id != null and api_key_path != null) blk: {
        if (!pathExists(io, api_key_path.?)) return error.AppleApiKeyNotFound;
        break :blk .{ "--key", api_key_path.?, "--key-id", api_key_id.?, "--issuer", api_issuer.? };
    } else if (apple_id != null and apple_id_password != null and team_id != null)
        .{ "--apple-id", apple_id.?, "--password", apple_id_password.?, "--team-id", team_id.? }
    else
        return error.MissingNotarizationCredentials;

    return .{ "xcrun", "notarytool", "submit" } ++ credentials ++
        .{ "--wait", "--output-format", "json", submission_path };
}

fn notarizationAccepted(allocator: std.mem.Allocator, response: []const u8) !bool {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, response, .{});
    const status = getStringField(parsed, "status") orelse return false;
    return std.ascii.eqlIgnoreCase(status, "Accepted");
}

fn sealLocalMacApp(ctx: *const Context, app: []const u8) !void {
    try runReleaseCommand(ctx, &.{ "/usr/bin/codesign", "--force", "--sign", "-", app }, ctx.project_root, null);
    try runReleaseCommand(ctx, &.{ "/usr/bin/codesign", "--verify", "--deep", "--strict", app }, ctx.project_root, null);
}

fn signMacReleaseApp(ctx: *const Context, config: CommandContext, app: []const u8) !void {
    if (!shouldCodesign(config)) return;
    try codesignBundle(ctx, config, app, try writeEntitlementsFile(ctx, config));
    if (shouldNotarize(ctx, config)) try notarizeAndStaple(ctx, app);
}

fn createReleaseDmg(ctx: *const Context, config: CommandContext, bundle: AppBundlePaths) ![]const u8 {
    const path = try createDmg(ctx, config, bundle);
    if (shouldCodesign(config)) {
        try codesignDmg(ctx, path);
        if (shouldNotarize(ctx, config)) try notarizeAndStaple(ctx, path);
    }
    return path;
}

fn finishRelease(ctx: *const Context, config: CommandContext, state: ReleaseState) !void {
    var installer_path: ?[]const u8 = null;
    switch (builtin.os.tag) {
        .macos => {
            // Expanded bundles were already signed/notarized before their
            // update archive was captured. Do not mutate that finalized app.
            if (shouldCodesign(config) and !try expandedMacosBundle(config.root)) {
                try signMacReleaseApp(ctx, config, state.bundle.bundle_root);
            }
            if (shouldCreateDmg(config)) {
                installer_path = try createReleaseDmg(ctx, config, state.bundle);
            }
        },
        .windows => {
            if (try windowsSigningConfig(ctx, config)) |signing| {
                try windows_signing.signBundle(windowsSigningRuntime(ctx), signing, state.bundle.build_root, state.bundle.bundle_root);
            }
            installer_path = try createWindowsInstaller(ctx, config, state);
        },
        .linux => installer_path = try createLinuxInstaller(ctx, config, state),
        else => {},
    }

    var final_state = state;
    if (try headlessInstallerConfig(config.root) != null) {
        final_state.headless_installer_path = try createHeadlessInstaller(ctx, config, state.bundle.build_root);
    }
    try writeReleaseArtifacts(ctx, config, final_state, installer_path);
    if (state.flatpak_payload_path) |payload_path| {
        defer deleteTreeWithin(ctx, state.bundle.build_root, payload_path) catch {};
        try writeFlatpakOutput(ctx, config, payload_path, .{});
    }
}

// hdiutil's automatic sizing can run out of space *inside* the image
// while copying a large compressed app archive, even on an empty host.
fn dmgCapacity(ctx: *const Context, staging: []const u8) ![]const u8 {
    const mib = 1024 * 1024;
    var dir = try std.Io.Dir.openDirAbsolute(ctx.io, staging, .{ .iterate = true });
    defer dir.close(ctx.io);
    var walker = try dir.walk(ctx.allocator);
    defer walker.deinit();
    var bytes: u64 = 0;
    while (try walker.next(ctx.io)) |entry| {
        // Allow block rounding and directory records. Never follow Applications.
        bytes = try std.math.add(u64, bytes, 8192);
        if (entry.kind == .file) {
            const stat = try dir.statFile(ctx.io, entry.path, .{ .follow_symlinks = false });
            bytes = try std.math.add(u64, bytes, stat.size);
        }
    }
    const payload = try std.math.divCeil(u64, bytes, mib);
    return std.fmt.allocPrint(ctx.allocator, "{d}m", .{payload + payload / 8 + 64});
}

fn createDmg(ctx: *const Context, config: CommandContext, bundle: AppBundlePaths) ![]const u8 {
    const app_file_name = try artifactAppFileName(ctx, config);
    const output_path = try std.fs.path.join(
        ctx.allocator,
        &.{ bundle.build_root, try std.mem.concat(ctx.allocator, u8, &.{ app_file_name, ".dmg" }) },
    );
    const creation_path = if (config.build_env == .stable)
        try std.fs.path.join(
            ctx.allocator,
            &.{ bundle.build_root, try std.mem.concat(ctx.allocator, u8, &.{ app_file_name, "-stable.dmg" }) },
        )
    else
        output_path;
    const staging = try std.fs.path.join(ctx.allocator, &.{ bundle.build_root, ".dmg-staging" });
    try recreateDirWithin(ctx, bundle.build_root, staging);
    defer deleteTreeWithin(ctx, bundle.build_root, staging) catch {};

    const staged_app = try std.fs.path.join(ctx.allocator, &.{ staging, std.fs.path.basename(bundle.bundle_root) });
    try runReleaseCommand(ctx, &.{ "/usr/bin/ditto", bundle.bundle_root, staged_app }, ctx.project_root, null);
    try std.Io.Dir.cwd().symLink(
        ctx.io,
        "/Applications",
        try std.fs.path.join(ctx.allocator, &.{ staging, "Applications" }),
        .{},
    );

    const volume_name = try dmgVolumeName(ctx, config);
    if (platformBuildObject(config.root)) |mac| {
        if (mac.get("dmg")) |layout| {
            dmg_layout.stage(ctx.allocator, ctx.io, layout, ctx.project_root, staging, volume_name, std.fs.path.basename(staged_app)) catch |err| {
                ctx.writeStderr("hutch electrobun: check build.mac.dmg icon positions and background (PNG or JPEG at 1x or 2x the window dimensions): {s}\n", .{@errorName(err)});
                return err;
            };
        }
    }
    std.Io.Dir.cwd().deleteFile(ctx.io, output_path) catch {};
    if (!std.mem.eql(u8, creation_path, output_path)) {
        std.Io.Dir.cwd().deleteFile(ctx.io, creation_path) catch {};
    }
    ctx.writeStdout("creating macOS disk image...\n", .{});
    var command = DmgCreationCommand{};
    try runDmgCreation(ctx, &.{ "hdiutil", "create", "-size", try dmgCapacity(ctx, staging), "-volname", volume_name, "-srcfolder", staging, "-ov", "-format", "ULFO", creation_path }, &command);
    if (!std.mem.eql(u8, creation_path, output_path)) {
        try std.Io.Dir.cwd().rename(creation_path, std.Io.Dir.cwd(), output_path, ctx.io);
    }
    return output_path;
}

const DmgCreationCommand = struct {
    fn run(_: *@This(), ctx: *const Context, argv: []const []const u8) !std.process.RunResult {
        return std.process.run(ctx.allocator, ctx.io, .{
            .argv = argv,
            .cwd = .{ .path = ctx.project_root },
            .environ_map = ctx.environ_map,
            .create_no_window = true,
            .stdout_limit = .limited(1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
        });
    }

    fn wait(_: *@This(), ctx: *const Context, milliseconds: i64) !void {
        try std.Io.sleep(ctx.io, std.Io.Duration.fromMilliseconds(milliseconds), .awake);
    }
};

fn runDmgCreation(ctx: *const Context, argv: []const []const u8, command: anytype) !void {
    // hdiutil can briefly report a busy disk-image service after a prior image
    // was detached. Only retry this specific create failure; never detach or
    // kill unrelated volumes/processes, and keep every attempt's diagnostics.
    const delays_ms = [_]i64{ 1000, 2000, 4000 };
    for (0..delays_ms.len + 1) |attempt| {
        const result = try command.run(ctx, argv);
        defer ctx.allocator.free(result.stdout);
        defer ctx.allocator.free(result.stderr);
        if (result.stdout.len > 0) ctx.writeStdout("{s}", .{result.stdout});
        if (result.stderr.len > 0) ctx.writeStderr("{s}", .{result.stderr});
        if (result.term.success()) return;
        var busy = false;
        if (result.term == .exited) {
            var lines = std.mem.splitScalar(u8, result.stderr, '\n');
            while (lines.next()) |line| {
                if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), "hdiutil: create failed - Resource busy")) {
                    busy = true;
                    break;
                }
            }
        }
        if (!busy or attempt == delays_ms.len) {
            ctx.writeStderr("hutch electrobun: hdiutil create failed after {d} attempt(s)\n", .{attempt + 1});
            return error.ReleaseCommandFailed;
        }
        ctx.writeStderr("hutch electrobun: hdiutil create reported Resource busy; retrying in {d} ms ({d}/{d})\n", .{
            delays_ms[attempt], attempt + 2, delays_ms.len + 1,
        });
        try command.wait(ctx, delays_ms[attempt]);
    }
    unreachable;
}

const DmgCreationTestCommand = struct {
    failures: usize,
    failure_stderr: []const u8 = "hdiutil: create failed - Resource busy\n",
    failure_term: std.process.Child.Term = .{ .exited = 1 },
    attempts: usize = 0,
    delays: std.ArrayList(i64) = .empty,
    forward_success: bool = false,

    fn run(self: *@This(), ctx: *const Context, argv: []const []const u8) !std.process.RunResult {
        try std.testing.expectEqualStrings("create", argv[1]);
        self.attempts += 1;
        if (self.attempts > self.failures and self.forward_success) {
            var actual = DmgCreationCommand{};
            return actual.run(ctx, argv);
        }
        return .{
            .term = if (self.attempts > self.failures) .{ .exited = 0 } else self.failure_term,
            .stdout = try ctx.allocator.dupe(u8, ""),
            .stderr = try ctx.allocator.dupe(u8, if (self.attempts > self.failures) "" else self.failure_stderr),
        };
    }

    fn wait(self: *@This(), ctx: *const Context, milliseconds: i64) !void {
        try self.delays.append(ctx.allocator, milliseconds);
    }
};

test {
    _ = dmg_layout;
}

test "dmg creation retries transient busy failures and stops immediately on success" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = std.testing.io, .allocator = std.testing.allocator, .environ_map = &environment, .self_exe_path = "", .project_root = "" };
    var command = DmgCreationTestCommand{ .failures = 2 };
    defer command.delays.deinit(ctx.allocator);
    try runDmgCreation(&ctx, &.{ "hdiutil", "create", "fixture.dmg" }, &command);
    try std.testing.expectEqual(@as(usize, 3), command.attempts);
    try std.testing.expectEqualSlices(i64, &.{ 1000, 2000 }, command.delays.items);
}

test "dmg creation exhausts bounded busy retries and retains failure" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = std.testing.io, .allocator = std.testing.allocator, .environ_map = &environment, .self_exe_path = "", .project_root = "" };
    var command = DmgCreationTestCommand{ .failures = 10 };
    defer command.delays.deinit(ctx.allocator);
    try std.testing.expectError(error.ReleaseCommandFailed, runDmgCreation(&ctx, &.{ "hdiutil", "create", "fixture.dmg" }, &command));
    try std.testing.expectEqual(@as(usize, 4), command.attempts);
    try std.testing.expectEqualSlices(i64, &.{ 1000, 2000, 4000 }, command.delays.items);
}

test "dmg creation never retries unrelated failures or abnormal termination" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = std.testing.io, .allocator = std.testing.allocator, .environ_map = &environment, .self_exe_path = "", .project_root = "" };
    for ([_]DmgCreationTestCommand{
        .{ .failures = 10, .failure_stderr = "hdiutil: create failed - No space left on device\n" },
        .{ .failures = 10, .failure_stderr = "hdiutil: could not create Resource busy.dmg - Permission denied\n" },
        .{ .failures = 10, .failure_stderr = "another error mentioned hdiutil: create failed - Resource busy\n" },
        .{ .failures = 10, .failure_term = .{ .unknown = 1 } },
    }) |scenario| {
        var command = scenario;
        defer command.delays.deinit(ctx.allocator);
        try std.testing.expectError(error.ReleaseCommandFailed, runDmgCreation(&ctx, &.{ "hdiutil", "create", "fixture.dmg" }, &command));
        try std.testing.expectEqual(@as(usize, 1), command.attempts);
        try std.testing.expectEqual(@as(usize, 0), command.delays.items.len);
    }
}

test "dmg creation signs and verifies a real image after an injected busy failure" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    try tmp.dir.createDir(io, "source", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "source/fixture.txt", .data = "DMG signing regression\n" });
    const image = try std.fs.path.join(allocator, &.{ root, "fixture.dmg" });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PATH", "/usr/bin:/bin:/usr/sbin:/sbin");
    try environment.put("ELECTROBUN_DEVELOPER_ID", "-");
    const ctx = Context{ .init = undefined, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "hutch", .project_root = root };
    var command = DmgCreationTestCommand{ .failures = 1, .forward_success = true };
    try tmp.dir.symLink(io, "/Applications", "source/Applications", .{});
    const capacity = try dmgCapacity(&ctx, try std.fs.path.join(allocator, &.{ root, "source" }));
    try std.testing.expectEqualStrings("65m", capacity);
    try runDmgCreation(&ctx, &.{ "/usr/bin/hdiutil", "create", "-size", capacity, "-volname", "Hutch DMG test", "-srcfolder", "source", "-ov", "-format", "ULFO", image }, &command);
    try std.testing.expect(command.attempts >= 2);
    try std.testing.expect(pathExists(io, image));
    try codesignDmg(&ctx, image);
    try runReleaseCommand(&ctx, &.{ "/usr/bin/codesign", "--verify", "--strict", image }, root, null);
}

fn dmgVolumeName(ctx: *const Context, config: CommandContext) ![]const u8 {
    const app_name = try getAppName(ctx, config.root);
    var sanitized: std.ArrayList(u8) = .empty;
    for (app_name) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == ' ') {
            try sanitized.append(ctx.allocator, byte);
        }
    }
    const base = try sanitized.toOwnedSlice(ctx.allocator);
    return switch (config.build_env) {
        .stable => base,
        .canary => std.mem.concat(ctx.allocator, u8, &.{ base, "-canary" }),
        .dev => std.mem.concat(ctx.allocator, u8, &.{ base, "-dev" }),
    };
}

fn createWindowsInstaller(ctx: *const Context, config: CommandContext, state: ReleaseState) ![]const u8 {
    const platform_paths = try getPlatformPaths(ctx, config.root);
    const setup_name = try windowsSetupFileName(ctx, config);
    const setup_path = try std.fs.path.join(ctx.allocator, &.{ state.bundle.build_root, setup_name });
    try copyPath(ctx, platform_paths.extractor, setup_path);

    const stem = setup_name[0 .. setup_name.len - ".exe".len];
    const metadata_name = try std.mem.concat(ctx.allocator, u8, &.{ stem, ".metadata.json" });
    const archive_name = try std.mem.concat(ctx.allocator, u8, &.{ stem, ".tar.zst" });
    const metadata_path = try std.fs.path.join(ctx.allocator, &.{ state.bundle.build_root, metadata_name });
    const archive_path = try std.fs.path.join(ctx.allocator, &.{ state.bundle.build_root, archive_name });
    try writeExtractorMetadata(ctx, config, state.hash, metadata_path);
    try copyPath(ctx, state.compressed_tar_path, archive_path);
    try embedWindowsInstallerIcon(ctx, config, setup_path);
    if (try windowsSigningConfig(ctx, config)) |signing| {
        try windows_signing.signFile(windowsSigningRuntime(ctx), signing, state.bundle.build_root, setup_path);
    }

    const staging = try std.fs.path.join(ctx.allocator, &.{ state.bundle.build_root, ".installer-zip" });
    try recreateDirWithin(ctx, state.bundle.build_root, staging);
    defer deleteTreeWithin(ctx, state.bundle.build_root, staging) catch {};
    const hidden = try std.fs.path.join(ctx.allocator, &.{ staging, ".installer" });
    try createOutputDirWithin(ctx, staging, hidden);
    try copyPath(ctx, setup_path, try std.fs.path.join(ctx.allocator, &.{ staging, setup_name }));
    try copyPath(ctx, metadata_path, try std.fs.path.join(ctx.allocator, &.{ hidden, metadata_name }));
    try copyPath(ctx, archive_path, try std.fs.path.join(ctx.allocator, &.{ hidden, archive_name }));

    const zip_name = try std.mem.concat(ctx.allocator, u8, &.{ try removeAsciiSpaces(ctx.allocator, stem), ".zip" });
    const zip_path = try std.fs.path.join(ctx.allocator, &.{ state.bundle.build_root, zip_name });
    const quoted_staging = try powershellSingleQuote(ctx.allocator, staging);
    const quoted_zip = try powershellSingleQuote(ctx.allocator, zip_path);
    const quoted_setup_name = try powershellSingleQuote(ctx.allocator, setup_name);
    const command = try std.fmt.allocPrint(
        ctx.allocator,
        "Compress-Archive -Path @((Join-Path '{s}' '{s}'), (Join-Path '{s}' '.installer')) -DestinationPath '{s}' -Force",
        .{ quoted_staging, quoted_setup_name, quoted_staging, quoted_zip },
    );
    try runReleaseCommand(
        ctx,
        &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", command },
        ctx.project_root,
        null,
    );
    return zip_path;
}

fn windowsSetupFileName(ctx: *const Context, config: CommandContext) ![]const u8 {
    const app_name = try getAppName(ctx, config.root);
    return switch (config.build_env) {
        .stable => std.mem.concat(ctx.allocator, u8, &.{ app_name, "-Setup.exe" }),
        .canary => std.mem.concat(ctx.allocator, u8, &.{ app_name, "-Setup-canary.exe" }),
        .dev => std.mem.concat(ctx.allocator, u8, &.{ app_name, "-Setup-dev.exe" }),
    };
}

fn powershellSingleQuote(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    for (value) |byte| {
        try output.append(allocator, byte);
        if (byte == '\'') try output.append(allocator, '\'');
    }
    return output.toOwnedSlice(allocator);
}

fn embedWindowsInstallerIcon(ctx: *const Context, config: CommandContext, setup_path: []const u8) !void {
    const icon_path = try prepareWindowsIcon(ctx, config) orelse return;
    try embedWindowsIcon(ctx, setup_path, icon_path);
}

fn prepareWindowsIcon(ctx: *const Context, config: CommandContext) !?[]const u8 {
    const platform = platformBuildObject(config.root) orelse return null;
    const icon = getStringFieldFromObject(platform, "icon") orelse return null;
    const source = try absoluteProjectPath(ctx, icon);
    if (!pathExists(ctx.io, source)) {
        ctx.writeStderr("hutch electrobun: Windows icon not found: {s}\n", .{source});
        return error.WindowsIconNotFound;
    }
    if (std.ascii.endsWithIgnoreCase(source, ".ico")) return source;
    if (!std.ascii.endsWithIgnoreCase(source, ".png")) {
        ctx.writeStderr(
            "hutch electrobun: Windows icons must be PNG or ICO files\n",
            .{},
        );
        return error.UnsupportedWindowsIconFormat;
    }

    const converted_path = try std.fs.path.join(
        ctx.allocator,
        &.{ try buildOutputRoot(ctx, config), ".hutch-windows-icon.ico" },
    );
    const png = try std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        source,
        ctx.allocator,
        .limited(64 * 1024 * 1024),
    );
    const ico = windows_icon.icoFromPng(ctx.allocator, png) catch |err| {
        ctx.writeStderr("hutch electrobun: invalid Windows PNG icon: {t}\n", .{err});
        return err;
    };
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = converted_path,
        .data = ico,
    });
    return converted_path;
}

fn embedWindowsIcon(ctx: *const Context, executable_path: []const u8, icon_path: []const u8) !void {
    const ico = try std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        icon_path,
        ctx.allocator,
        .limited(64 * 1024 * 1024),
    );
    windows_icon.embed(ctx.io, ctx.allocator, executable_path, ico) catch |err| {
        ctx.writeStderr("hutch electrobun: failed to embed Windows icon in {s}: {t}\n", .{ executable_path, err });
        return err;
    };
    ctx.writeStdout("embedded Windows icon in {s}\n", .{std.fs.path.basename(executable_path)});
}

fn createLinuxInstaller(ctx: *const Context, config: CommandContext, state: ReleaseState) ![]const u8 {
    const platform_paths = try getPlatformPaths(ctx, config.root);
    const app_file_name = try artifactAppFileName(ctx, config);
    const installer_name = try std.mem.concat(ctx.allocator, u8, &.{ app_file_name, "-Setup" });
    const staging = try std.fs.path.join(ctx.allocator, &.{ state.bundle.build_root, try std.mem.concat(ctx.allocator, u8, &.{ installer_name, "-staging" }) });
    try recreateDirWithin(ctx, state.bundle.build_root, staging);
    defer deleteTreeWithin(ctx, state.bundle.build_root, staging) catch {};

    const installer_path = try std.fs.path.join(ctx.allocator, &.{ staging, "installer" });
    const metadata = try extractorMetadataJson(ctx, config, state.hash);
    try concatenateLinuxInstaller(
        ctx,
        platform_paths.extractor,
        metadata,
        state.compressed_tar_path,
        installer_path,
    );

    const app_name = try getAppName(ctx, config.root);
    const readme = try std.fmt.allocPrint(
        ctx.allocator,
        "{s} Installer\n========================\n\nRun ./installer to install {s}.\n\nThe installer extracts the application to ~/.local/share/ and creates a desktop shortcut.\n",
        .{ app_name, app_name },
    );
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fs.path.join(ctx.allocator, &.{ staging, "README.txt" }),
        .data = readme,
    });

    const archive_path = try std.fs.path.join(
        ctx.allocator,
        &.{ state.bundle.build_root, try std.mem.concat(ctx.allocator, u8, &.{ installer_name, ".tar.gz" }) },
    );
    var env_map = std.process.Environ.Map.init(ctx.allocator);
    defer env_map.deinit();
    try inheritCurrentEnvironmentFromContext(ctx, &env_map);
    try env_map.put("COPYFILE_DISABLE", "1");
    const tar_binary = try toolchain_store.systemTarBinary(ctx.environ_map, ctx.allocator);
    try runReleaseCommand(ctx, &.{ tar_binary, "-czf", archive_path, "-C", staging, "." }, ctx.project_root, &env_map);
    return archive_path;
}

fn flatpakConfigObject(root: std.json.Value) ?std.json.ObjectMap {
    const build = getObjectField(root, "build") orelse return null;
    const linux = getObjectFieldFromObject(build, "linux") orelse return null;
    return getObjectFieldFromObject(linux, "flatpak");
}

fn flatpakEnabled(root: std.json.Value) bool {
    const config = flatpakConfigObject(root) orelse return false;
    return getBoolFieldFromObject(config, "enabled");
}

fn flatpakConfigString(root: std.json.Value, field: []const u8, default: []const u8) []const u8 {
    const config = flatpakConfigObject(root) orelse return default;
    return getStringFieldFromObject(config, field) orelse default;
}

fn flatpakFinishArgs(ctx: *const Context, root: std.json.Value) ![]const []const u8 {
    const config = flatpakConfigObject(root) orelse return default_flatpak_finish_args[0..];
    const value = config.get("finishArgs") orelse return default_flatpak_finish_args[0..];
    if (value != .array) return default_flatpak_finish_args[0..];

    var args: std.ArrayList([]const u8) = .empty;
    for (value.array.items) |item| {
        if (item == .string) try args.append(ctx.allocator, item.string);
    }
    return args.toOwnedSlice(ctx.allocator);
}

fn flatpakArchitectureName() ![]const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => error.UnsupportedFlatpakArchitecture,
    };
}

fn stageFlatpakPayload(ctx: *const Context, bundle: AppBundlePaths, paths: PlatformPaths) ![]const u8 {
    const payload_path = try std.fs.path.join(ctx.allocator, &.{ bundle.build_root, ".flatpak-payload" });
    if (projectPathsEqual(payload_path, bundle.bundle_root)) return error.UnsafeOutputPath;
    try recreateDirWithin(ctx, bundle.build_root, payload_path);
    try copyPath(ctx, bundle.exec_dir, try std.fs.path.join(ctx.allocator, &.{ payload_path, "bin" }));
    try copyPath(ctx, bundle.resources_dir, try std.fs.path.join(ctx.allocator, &.{ payload_path, "Resources" }));

    // postBuild can replace even the top-level helpers. Only discard untouched
    // devkit copies in Flatpak staging, never anything in the installer tree.
    const tools = [_]struct { path: []const u8, devkit: []const u8 }{
        .{ .path = "bin/bspatch", .devkit = paths.bspatch },
        .{ .path = "bin/zig-zstd", .devkit = paths.zig_zstd },
        .{ .path = "Resources/" ++ bundled_uninstall_manager_file_name, .devkit = paths.extractor },
    };
    const cwd = std.Io.Dir.cwd();
    for (tools) |tool| {
        const staged = try safeOutputJoin(ctx, payload_path, tool.path);
        const stat = cwd.statFile(ctx.io, staged, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (stat.kind != .file) continue;
        const source = cwd.statFile(ctx.io, tool.devkit, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (source.kind != .file or source.size != stat.size) continue;
        const original = try releaseTarIntegrity(ctx.io, tool.devkit);
        const candidate = try releaseTarIntegrity(ctx.io, staged);
        if (std.mem.eql(u8, &original.sha256, &candidate.sha256)) try cwd.deleteFile(ctx.io, staged);
    }
    return payload_path;
}

fn annotateFlatpakPayloadMetadata(ctx: *const Context, payload_path: []const u8) !void {
    const resources_path = try std.fs.path.join(ctx.allocator, &.{ payload_path, "Resources" });
    const version_path = try std.fs.path.join(ctx.allocator, &.{ resources_path, "version.json" });
    const build_path = try std.fs.path.join(ctx.allocator, &.{ resources_path, "build.json" });

    const files = [_]struct {
        path: []const u8,
        clear_base_url: bool,
    }{
        .{ .path = version_path, .clear_base_url = true },
        .{ .path = build_path, .clear_base_url = false },
    };

    for (files) |file| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(
            ctx.io,
            file.path,
            ctx.allocator,
            .limited(1024 * 1024),
        );
        var parsed = try std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, bytes, .{});
        if (parsed != .object) return error.InvalidFlatpakPayloadMetadata;
        if (file.clear_base_url) {
            try parsed.object.put(ctx.allocator, "baseUrl", .{ .string = "" });
            _ = parsed.object.swapRemove("feedName");
            _ = parsed.object.swapRemove("updateProxy");
        }
        _ = parsed.object.swapRemove("managedUpdateControls");
        _ = parsed.object.swapRemove("managed");
        try parsed.object.put(ctx.allocator, "updateAuthority", .{ .string = "external" });
        try parsed.object.put(ctx.allocator, "packageTarget", .{ .string = "flatpak" });
        try parsed.object.put(ctx.allocator, "packaging", .{ .string = "flatpak" });
        try parsed.object.put(ctx.allocator, "selfExtraction", .{ .bool = false });
        try parsed.object.put(ctx.allocator, "electrobunUpdater", .{ .string = "unsupported" });
        const json = try std.json.Stringify.valueAlloc(
            ctx.allocator,
            parsed,
            .{ .whitespace = .indent_2 },
        );
        try std.Io.Dir.cwd().writeFile(ctx.io, .{
            .sub_path = file.path,
            .data = try std.mem.concat(ctx.allocator, u8, &.{ json, "\n" }),
        });
    }
}

fn flatpakDesktopEntry(
    allocator: std.mem.Allocator,
    app_name: []const u8,
    description: []const u8,
    app_id: []const u8,
    wm_class: []const u8,
    has_icon: bool,
) ![]const u8 {
    const icon_line = if (has_icon)
        try std.fmt.allocPrint(allocator, "Icon={s}\n", .{app_id})
    else
        "";
    defer if (has_icon) allocator.free(icon_line);
    return std.fmt.allocPrint(
        allocator,
        "[Desktop Entry]\nVersion=1.0\nType=Application\nName={s}\nComment={s}\nExec=launcher\n{s}Terminal=false\nStartupWMClass={s}\nCategories=Utility;\n",
        .{ app_name, description, icon_line, wm_class },
    );
}

fn flatpakManifestJson(allocator: std.mem.Allocator, options: FlatpakManifestOptions) ![]const u8 {
    var finish_args = std.json.Array.init(allocator);
    for (options.finish_args) |arg| try finish_args.append(.{ .string = arg });

    var architecture = std.json.Array.init(allocator);
    try architecture.append(.{ .string = options.architecture });

    var build_commands = std.json.Array.init(allocator);
    try build_commands.append(.{ .string = "mkdir -p /app/bin /app/Resources /app/share/applications" });
    try build_commands.append(.{ .string = "cp -a payload/bin/. /app/bin/" });
    try build_commands.append(.{ .string = "cp -a payload/Resources/. /app/Resources/" });
    try build_commands.append(.{ .string = "chmod 0755 /app/bin/launcher" });
    try build_commands.append(.{ .string = try std.fmt.allocPrint(
        allocator,
        "install -Dm644 {s} /app/share/applications/{s}.desktop",
        .{ options.desktop_path, options.app_id },
    ) });
    if (options.has_icon) {
        try build_commands.append(.{ .string = try std.fmt.allocPrint(
            allocator,
            "install -Dm644 payload/Resources/appIcon.png /app/share/icons/hicolor/256x256/apps/{s}.png",
            .{options.app_id},
        ) });
    }

    var payload_source: std.json.ObjectMap = .empty;
    try payload_source.put(allocator, "type", .{ .string = "dir" });
    try payload_source.put(allocator, "path", .{ .string = options.payload_path });
    try payload_source.put(allocator, "dest", .{ .string = "payload" });
    try payload_source.put(allocator, "only-arches", .{ .array = architecture });

    var desktop_architecture = std.json.Array.init(allocator);
    try desktop_architecture.append(.{ .string = options.architecture });
    var desktop_source: std.json.ObjectMap = .empty;
    try desktop_source.put(allocator, "type", .{ .string = "file" });
    try desktop_source.put(allocator, "path", .{ .string = options.desktop_path });
    try desktop_source.put(allocator, "only-arches", .{ .array = desktop_architecture });

    var sources = std.json.Array.init(allocator);
    try sources.append(.{ .object = payload_source });
    try sources.append(.{ .object = desktop_source });

    var module: std.json.ObjectMap = .empty;
    try module.put(allocator, "name", .{ .string = "electrobun-app" });
    try module.put(allocator, "buildsystem", .{ .string = "simple" });
    try module.put(allocator, "build-commands", .{ .array = build_commands });
    try module.put(allocator, "sources", .{ .array = sources });
    var modules = std.json.Array.init(allocator);
    try modules.append(.{ .object = module });

    var electrobun_metadata: std.json.ObjectMap = .empty;
    try electrobun_metadata.put(allocator, "status", .{ .string = "mvp" });
    try electrobun_metadata.put(allocator, "channel", .{ .string = options.channel });
    try electrobun_metadata.put(allocator, "architecture", .{ .string = options.architecture });
    try electrobun_metadata.put(allocator, "self-extraction", .{ .string = "disabled-expanded-payload" });
    try electrobun_metadata.put(allocator, "built-in-updater", .{ .string = "unsupported-use-flatpak-updates" });

    var manifest: std.json.ObjectMap = .empty;
    try manifest.put(allocator, "id", .{ .string = options.app_id });
    try manifest.put(allocator, "branch", .{ .string = options.channel });
    try manifest.put(allocator, "runtime", .{ .string = options.runtime });
    try manifest.put(allocator, "runtime-version", .{ .string = options.runtime_version });
    try manifest.put(allocator, "sdk", .{ .string = options.sdk });
    try manifest.put(allocator, "command", .{ .string = "launcher" });
    try manifest.put(allocator, "finish-args", .{ .array = finish_args });
    try manifest.put(allocator, "x-electrobun", .{ .object = electrobun_metadata });
    try manifest.put(allocator, "modules", .{ .array = modules });

    return std.json.Stringify.valueAlloc(
        allocator,
        std.json.Value{ .object = manifest },
        .{ .whitespace = .indent_2 },
    );
}

fn writeFlatpakOutput(
    ctx: *const Context,
    config: CommandContext,
    staged_payload_path: []const u8,
    options: FlatpakOutputOptions,
) !void {
    const app_id = try getAppIdentifier(ctx, config);
    try validateSafeOutputSegment(app_id);
    const channel = buildEnvironmentName(config.build_env);
    const architecture = try flatpakArchitectureName();
    const output_path = flatpakConfigString(config.root, "outputPath", "flatpak");
    const artifact_root = try artifactOutputRoot(ctx, config.root);
    try createOutputDirWithin(ctx, ctx.project_root, artifact_root);
    const output_base = try safeOutputJoin(ctx, artifact_root, output_path);
    const output_name = try std.fmt.allocPrint(ctx.allocator, "{s}-{s}-{s}", .{ app_id, channel, architecture });
    try validateSafeOutputSegment(output_name);
    const output_root = try safeOutputJoin(ctx, output_base, output_name);
    try recreateDirWithin(ctx, artifact_root, output_root);

    const payload_path = try safeOutputJoin(ctx, output_root, "payload");
    try copyPathWithin(ctx, output_root, staged_payload_path, payload_path);
    try annotateFlatpakPayloadMetadata(ctx, payload_path);
    if (try bunAotEnabled(config.root)) {
        try checkBunAotMetadata(ctx, try std.fs.path.join(ctx.allocator, &.{ payload_path, "Resources" }));
    }

    const icon_path = try std.fs.path.join(ctx.allocator, &.{ payload_path, "Resources", "appIcon.png" });
    const has_icon = pathExists(ctx.io, icon_path);
    const app = getObjectField(config.root, "app") orelse return error.InvalidConfig;
    const base_app_name = try getAppName(ctx, config.root);
    const display_name = switch (config.build_env) {
        .stable => base_app_name,
        .canary => try std.fmt.allocPrint(ctx.allocator, "{s} (Canary)", .{base_app_name}),
        .dev => try std.fmt.allocPrint(ctx.allocator, "{s} (Development)", .{base_app_name}),
    };
    const description = getStringFieldFromObject(app, "description") orelse base_app_name;
    const desktop_name = try std.mem.concat(ctx.allocator, u8, &.{ app_id, ".desktop" });
    const desktop = try flatpakDesktopEntry(
        ctx.allocator,
        display_name,
        description,
        app_id,
        try artifactAppFileName(ctx, config),
        has_icon,
    );
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fs.path.join(ctx.allocator, &.{ output_root, desktop_name }),
        .data = desktop,
    });

    const manifest_name = try std.mem.concat(ctx.allocator, u8, &.{ app_id, ".json" });
    const manifest = try flatpakManifestJson(ctx.allocator, .{
        .app_id = app_id,
        .channel = channel,
        .architecture = architecture,
        .runtime = flatpakConfigString(config.root, "runtime", "org.freedesktop.Platform"),
        .runtime_version = flatpakConfigString(config.root, "runtimeVersion", "25.08"),
        .sdk = flatpakConfigString(config.root, "sdk", "org.freedesktop.Sdk"),
        .payload_path = "payload",
        .desktop_path = desktop_name,
        .has_icon = has_icon,
        .finish_args = try flatpakFinishArgs(ctx, config.root),
    });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fs.path.join(ctx.allocator, &.{ output_root, manifest_name }),
        .data = try std.mem.concat(ctx.allocator, u8, &.{ manifest, "\n" }),
    });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fs.path.join(ctx.allocator, &.{ output_root, "FLATPAK-MVP.txt" }),
        .data = "This is an opt-in Flatpak manifest and expanded Electrobun payload.\n" ++
            "The self-extracting launcher is intentionally not used inside the sandbox.\n" ++
            "Electrobun's built-in updater is unsupported; publish updates through Flatpak.\n" ++
            "Hutch generated this output but did not invoke flatpak-builder or validate a runtime.\n",
    });
    if (options.announce) {
        ctx.writeStdout(
            "Flatpak MVP output: {s} (expanded /app payload; built-in updater unsupported)\n",
            .{output_root},
        );
    }
}

fn extractorMetadataJson(ctx: *const Context, config: CommandContext, hash: []const u8) ![]const u8 {
    var object: std.json.ObjectMap = .empty;
    try object.put(ctx.allocator, "identifier", .{ .string = try getAppIdentifier(ctx, config) });
    try object.put(ctx.allocator, "name", .{ .string = try getAppName(ctx, config.root) });
    try object.put(ctx.allocator, "channel", .{ .string = buildEnvironmentName(config.build_env) });
    try object.put(ctx.allocator, "hash", .{ .string = hash });
    // Omit the default for compatibility with older strict embedded-metadata
    // parsers. Only apps opting into the new behavior require a new extractor.
    if (!try installerShowsProgress(config.root)) try object.put(ctx.allocator, "showProgress", .{ .bool = false });
    return std.json.Stringify.valueAlloc(ctx.allocator, std.json.Value{ .object = object }, .{});
}

test "installer presentation metadata preserves install identity and archive selection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = std.testing.io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .cottontail_home = "", .cottontail_binary = "", .project_root = "" };
    for ([_]bool{ true, false }) |show_progress| {
        const json = try std.fmt.allocPrint(
            allocator,
            "{{\"app\":{{\"name\":\"Example App\",\"identifier\":\"dev.example.app\"}},\"release\":{{\"installer\":{{\"showProgress\":{s}}}}}}}",
            .{if (show_progress) "true" else "false"},
        );
        const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        const config = CommandContext{ .raw_json = json, .root = root, .build_env = .canary };
        const metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, try extractorMetadataJson(&ctx, config, "same-archive"), .{});
        if (show_progress) {
            try std.testing.expect(metadata.object.get("showProgress") == null);
        } else {
            try std.testing.expect(!metadata.object.get("showProgress").?.bool);
        }
        try std.testing.expectEqualStrings("dev.example.app", getStringField(metadata, "identifier").?);
        try std.testing.expectEqualStrings("Example App", getStringField(metadata, "name").?);
        try std.testing.expectEqualStrings("canary", getStringField(metadata, "channel").?);
        try std.testing.expectEqualStrings("same-archive", getStringField(metadata, "hash").?);
    }
}

const headless_installer_slot_start = "ELECTROBUN_HEADLESS_CONFIG_V1_START";
const headless_installer_slot_end = "ELECTROBUN_HEADLESS_CONFIG_V1_END";
const headless_installer_config_capacity = 1024 * 1024;

fn headlessInstallerSlot(bytes: []const u8) !usize {
    const slot_size = headless_installer_slot_start.len + 8 + headless_installer_config_capacity + headless_installer_slot_end.len;
    var found: ?usize = null;
    var position: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, position, headless_installer_slot_start)) |offset| {
        position = offset + headless_installer_slot_start.len;
        if (bytes.len - offset < slot_size) continue;
        const end = offset + slot_size - headless_installer_slot_end.len;
        if (!std.mem.eql(u8, bytes[end..][0..headless_installer_slot_end.len], headless_installer_slot_end)) continue;
        if (found != null) return error.AmbiguousHeadlessInstallerConfigSlot;
        found = offset;
    }
    return found orelse error.HeadlessInstallerConfigSlotNotFound;
}

fn writeConfiguredHeadlessInstaller(
    ctx: *const Context,
    engine_path: []const u8,
    metadata: []const u8,
    output_path: []const u8,
) !void {
    if (metadata.len > headless_installer_config_capacity) return error.HeadlessInstallerConfigTooLarge;
    const input = try std.Io.Dir.openFileAbsolute(ctx.io, engine_path, .{ .follow_symlinks = false });
    defer input.close(ctx.io);
    if ((try input.stat(ctx.io)).kind != .file) return error.InvalidHeadlessInstallerEngine;
    var input_buffer: [64 * 1024]u8 = undefined;
    var reader = input.reader(ctx.io, &input_buffer);
    const bytes = try reader.interface.allocRemaining(ctx.allocator, .limited(128 * 1024 * 1024));
    defer ctx.allocator.free(bytes);
    const slot = try headlessInstallerSlot(bytes);
    const length_offset = slot + headless_installer_slot_start.len;
    std.mem.writeInt(u64, bytes[length_offset..][0..8], @intCast(metadata.len), .little);
    const payload_offset = length_offset + 8;
    @memset(bytes[payload_offset..][0..headless_installer_config_capacity], 0);
    @memcpy(bytes[payload_offset..][0..metadata.len], metadata);
    const output = try std.Io.Dir.createFileAbsolute(ctx.io, output_path, .{
        .permissions = .executable_file,
    });
    defer output.close(ctx.io);
    var output_buffer: [64 * 1024]u8 = undefined;
    var writer = output.writer(ctx.io, &output_buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

fn createHeadlessInstaller(ctx: *const Context, config: CommandContext, build_root: []const u8) ![]const u8 {
    const platform_paths = try getPlatformPaths(ctx, config.root);
    const engine = platform_paths.headless_installer orelse {
        ctx.writeStderr("hutch electrobun: release.headlessInstaller requires a devkit containing headless-installer; update the selected Electrobun release\n", .{});
        return error.HeadlessInstallerEngineNotFound;
    };
    return createHeadlessInstallerFromEngine(ctx, config, build_root, engine);
}

fn createHeadlessInstallerFromEngine(ctx: *const Context, config: CommandContext, build_root: []const u8, engine: []const u8) ![]const u8 {
    const filename = try std.mem.concat(ctx.allocator, u8, &.{
        try artifactAppFileName(ctx, config),
        "-Headless-Setup",
        if (builtin.os.tag == .windows) ".exe" else "",
    });
    const output_path = try std.fs.path.join(ctx.allocator, &.{ build_root, filename });
    const metadata = try headlessInstallerMetadataJson(ctx, config);
    try writeConfiguredHeadlessInstaller(ctx, engine, metadata, output_path);
    // Embedding application settings changes the signed bytes. Finalize the
    // Windows signature before this path can be copied into release artifacts.
    if (try windowsSigningConfig(ctx, config)) |signing| {
        try windows_signing.signFile(windowsSigningRuntime(ctx), signing, build_root, output_path);
    }
    if (builtin.os.tag == .macos) {
        // The reserved section preserves Mach-O load-command/file sizes.
        // Re-seal the executable after replacing its app-specific settings.
        if (shouldCodesign(config)) {
            const developer_id = ctx.environ_map.get("ELECTROBUN_DEVELOPER_ID") orelse return error.MissingDeveloperId;
            try codesignPath(ctx, developer_id, output_path, null, true);
        } else {
            try runReleaseCommand(ctx, &.{ "/usr/bin/codesign", "--force", "--sign", "-", output_path }, ctx.project_root, null);
        }
        try runReleaseCommand(ctx, &.{ "/usr/bin/codesign", "--verify", "--strict", output_path }, ctx.project_root, null);
        if (shouldNotarize(ctx, config)) try notarizeReleasePath(ctx, output_path, false);
    }
    return output_path;
}

fn concatenateLinuxInstaller(
    ctx: *const Context,
    extractor_path: []const u8,
    metadata: []const u8,
    archive_path: []const u8,
    output_path: []const u8,
) !void {
    const output = try std.Io.Dir.createFileAbsolute(ctx.io, output_path, .{
        .permissions = .executable_file,
    });
    defer output.close(ctx.io);
    var output_buffer: [64 * 1024]u8 = undefined;
    var writer = output.writer(ctx.io, &output_buffer);

    for ([_][]const u8{ extractor_path, archive_path }, 0..) |input_path, index| {
        if (index == 1) {
            try writer.interface.writeAll("ELECTROBUN_METADATA_V1");
            try writer.interface.writeAll(metadata);
            try writer.interface.writeAll("ELECTROBUN_ARCHIVE_V1");
        }
        const input = try std.Io.Dir.openFileAbsolute(ctx.io, input_path, .{});
        defer input.close(ctx.io);
        var input_buffer: [64 * 1024]u8 = undefined;
        var reader = input.reader(ctx.io, &input_buffer);
        _ = try reader.interface.streamRemaining(&writer.interface);
    }
    try writer.interface.flush();
}

fn writeReleaseArtifacts(
    ctx: *const Context,
    config: CommandContext,
    state: ReleaseState,
    installer_path: ?[]const u8,
) !void {
    const artifact_root = try artifactOutputRoot(ctx, config.root);
    try recreateDirWithin(ctx, ctx.project_root, artifact_root);
    const prefix = try releasePlatformPrefix(ctx, config);
    const installer_prefix = try installerPlatformPrefix(ctx, config);
    const compressed_artifact_name = try std.mem.concat(ctx.allocator, u8, &.{
        prefix,
        "-",
        std.fs.path.basename(state.compressed_tar_path),
    });
    // Shipped native updaters parse the legacy manifest strictly. Keep its
    // shape unchanged and bind optional archive integrity to the build hash
    // in one replaceable checksum file, without duplicating release metadata.
    const update_json = try releaseUpdateJson(
        ctx,
        try getAppIdentifier(ctx, config),
        buildEnvironmentName(config.build_env),
        try getAppVersion(ctx, config.root),
        state.hash,
        osName(),
        ctx.target.archName(),
        compressed_artifact_name,
    );
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fs.path.join(
            ctx.allocator,
            &.{ artifact_root, try std.mem.concat(ctx.allocator, u8, &.{ prefix, "-update.json" }) },
        ),
        .data = update_json,
    });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fs.path.join(
            ctx.allocator,
            &.{ artifact_root, try std.mem.concat(ctx.allocator, u8, &.{ prefix, "-checksum.json" }) },
        ),
        .data = try releaseChecksumJson(ctx, state.hash, state.tar_integrity),
    });

    const candidates = [_]?[]const u8{
        state.compressed_tar_path,
        state.patch_path,
        installer_path,
        state.headless_installer_path,
    };
    for (candidates) |candidate| {
        const source = candidate orelse continue;
        if (!pathExists(ctx.io, source)) continue;
        const destination_prefix = if ((installer_path != null and std.mem.eql(u8, source, installer_path.?)) or
            (state.headless_installer_path != null and std.mem.eql(u8, source, state.headless_installer_path.?)))
            installer_prefix
        else
            prefix;
        const destination = try std.fs.path.join(
            ctx.allocator,
            &.{ artifact_root, try std.mem.concat(ctx.allocator, u8, &.{ destination_prefix, "-", std.fs.path.basename(source) }) },
        );
        try copyPathWithin(ctx, artifact_root, source, destination);
        std.Io.Dir.cwd().deleteFile(ctx.io, source) catch {};
    }
    // Upload/publish are native commands and never evaluate this TypeScript
    // configuration. Persist only public build defaults for those later steps.
    if (releaseManagedConfig(config.root)) |managed| {
        var metadata = try managedPublicMetadata(ctx, managed);
        const configured_folder = if (getObjectField(config.root, "build")) |build|
            getStringFieldFromObject(build, "artifactFolder") orelse "artifacts"
        else
            "artifacts";
        try metadata.object.put(ctx.allocator, "artifactFolder", .{ .string = configured_folder });
        const data = try std.json.Stringify.valueAlloc(ctx.allocator, metadata, .{ .whitespace = .indent_2 });
        const hutch_dir = try std.fs.path.join(ctx.allocator, &.{ ctx.project_root, ".hutch" });
        try std.Io.Dir.cwd().createDirPath(ctx.io, hutch_dir);
        for ([_][]const u8{ hutch_dir, artifact_root }) |folder| {
            try std.Io.Dir.cwd().writeFile(ctx.io, .{
                .sub_path = try std.fs.path.join(ctx.allocator, &.{ folder, "managed-deploy.json" }),
                .data = data,
            });
        }
    } else {
        const stale_defaults = try std.fs.path.join(ctx.allocator, &.{ ctx.project_root, ".hutch", "managed-deploy.json" });
        std.Io.Dir.cwd().deleteFile(ctx.io, stale_defaults) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
}

fn releaseUpdateJson(
    ctx: *const Context,
    identifier: []const u8,
    channel: []const u8,
    version: []const u8,
    hash: []const u8,
    platform: []const u8,
    arch: []const u8,
    artifact_name: []const u8,
) ![]const u8 {
    var artifact: std.json.ObjectMap = .empty;
    try artifact.put(ctx.allocator, "file", .{ .string = artifact_name });

    var update: std.json.ObjectMap = .empty;
    try update.put(ctx.allocator, "schemaVersion", .{ .integer = 1 });
    try update.put(ctx.allocator, "identifier", .{ .string = identifier });
    try update.put(ctx.allocator, "channel", .{ .string = channel });
    try update.put(ctx.allocator, "version", .{ .string = version });
    try update.put(ctx.allocator, "hash", .{ .string = hash });
    try update.put(ctx.allocator, "platform", .{ .string = platform });
    try update.put(ctx.allocator, "arch", .{ .string = arch });
    try update.put(ctx.allocator, "artifact", .{ .object = artifact });
    return std.json.Stringify.valueAlloc(
        ctx.allocator,
        std.json.Value{ .object = update },
        .{},
    );
}

fn releaseChecksumJson(ctx: *const Context, hash: []const u8, integrity: ReleaseTarIntegrity) ![]const u8 {
    return std.json.Stringify.valueAlloc(ctx.allocator, .{
        .hash = hash,
        .tarSha256 = @as([]const u8, &integrity.sha256),
        .tarSize = std.math.cast(i64, integrity.size) orelse return error.InvalidReleaseArchiveSize,
    }, .{});
}

fn runBuiltApp(
    ctx: *const Context,
    config: CommandContext,
    inspector: ?MainProcessInspector,
) !void {
    const main_process = try getMainProcess(config.root);
    switch (main_process) {
        .bun, .cottontail, .spark, .hop, .zig, .rust, .go, .odin => {
            var running = try spawnBuiltAppWithReadLease(ctx, config, inspector);
            try waitForBuiltApp(ctx, &running);
        },
    }
}

fn buildAndRunBuiltApp(
    ctx: *const Context,
    config: CommandContext,
    inspector: ?MainProcessInspector,
) !void {
    var running = try buildAndSpawnBuiltApp(ctx, config, inspector);
    try waitForBuiltApp(ctx, &running);
}

fn buildAndSpawnBuiltApp(
    ctx: *const Context,
    config: CommandContext,
    inspector: ?MainProcessInspector,
) !RunningBuiltApp {
    try validateOutputConfiguration(ctx, config);
    try validateBuildLockIsolation(ctx, config);
    const build_lock = try acquireProjectBuildLock(ctx);
    defer build_lock.close(ctx.io);
    try prepareProjectForCommand(ctx, config);
    try waitForProjectBuildReaders(ctx);

    var locked_ctx = projectBuildLockContext(ctx);
    try runBuildUnlocked(&locked_ctx, config);

    const read_lease = try acquireProjectBuildReadLease(ctx);
    errdefer read_lease.close(ctx);
    const child = try spawnBuiltApp(ctx, config, inspector);

    return .{
        .child = child,
        .lease = read_lease,
    };
}

fn testBuildEnvironment(args: []const [:0]const u8) !BuildEnvironment {
    if (args.len < 1 or args.len > 2 or args[0].len == 0 or args[0][0] == '-' or
        (args.len == 2 and !std.mem.startsWith(u8, args[1], "--env="))) return error.InvalidTestArguments;
    return parseBuildEnvironment(args[1..]);
}

test "desktop tests require one spec and optionally a build environment" {
    try std.testing.expectEqual(BuildEnvironment.dev, try testBuildEnvironment(&.{"counter.ts"}));
    try std.testing.expectEqual(BuildEnvironment.stable, try testBuildEnvironment(&.{ "counter.ts", "--env=stable" }));
    try std.testing.expectError(error.InvalidTestArguments, testBuildEnvironment(&.{}));
    try std.testing.expectError(error.InvalidTestArguments, testBuildEnvironment(&.{"--env=dev"}));
    try std.testing.expectError(error.InvalidTestArguments, testBuildEnvironment(&.{ "counter.ts", "extra" }));
    try std.testing.expectError(error.InvalidBuildEnvironment, testBuildEnvironment(&.{ "counter.ts", "--env=invalid" }));
}

fn testBuiltApp(ctx: *const Context, config: CommandContext, spec: []const u8) !u8 {
    const runtime = try resolveHelperRuntime(ctx);
    defer runtime.close(ctx.io);
    const tmp_dir = try ensureCliTempDir(ctx);
    const loader = try std.fs.path.join(ctx.allocator, &.{ tmp_dir, "desktop-test.mjs" });
    const plan = try std.fs.path.join(ctx.allocator, &.{ tmp_dir, "desktop-test.json" });
    const source = try std.fmt.allocPrint(ctx.allocator, "import spec from {s};\nconsole.log(JSON.stringify(spec));\n", .{
        try jsonStringLiteral(ctx, try absoluteProjectPath(ctx, spec)),
    });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = loader, .data = source });
    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = &.{ runtime.executable, loader },
        .cwd = .{ .path = ctx.project_root },
        .environ_map = ctx.environ_map,
        .create_no_window = true,
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);
    if (result.stderr.len > 0) ctx.writeStderr("{s}", .{result.stderr});
    if (termExitCode(result.term) != 0) return termExitCode(result.term);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = plan, .data = result.stdout });

    const lease = try prepareBuiltAppReadLease(ctx, config);
    defer lease.close(ctx);
    const paths = try getPlatformPaths(ctx, config.root);
    const driver = try std.fs.path.join(ctx.allocator, &.{ paths.shared_dist_dir, "e2e", "e2e.py" });
    if (!pathExists(ctx.io, driver)) {
        ctx.writeStderr("Upgrade the project's Electrobun devkit to a version with desktop tests.\n", .{});
        return 1;
    }
    const bundle = try appBundlePaths(ctx, config);
    const launcher = try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, launcherFileName() });
    if (!pathExists(ctx.io, launcher)) {
        ctx.writeStderr("Build the app first with hutch electrobun build --env={s}\n", .{buildEnvironmentName(config.build_env)});
        return 1;
    }
    const python = ctx.environ_map.get("ELECTROBUN_TEST_PYTHON") orelse if (builtin.os.tag == .windows) "python" else "python3";
    var environment = try ctx.environ_map.clone(ctx.allocator);
    defer environment.deinit();
    _ = environment.swapRemove(build_lock_environment_variable);
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{ python, "-B", driver, plan, launcher },
        .cwd = .{ .path = ctx.project_root },
        .environ_map = &environment,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    defer child.kill(ctx.io);
    return termExitCode(try child.wait(ctx.io));
}

fn prepareBuiltAppReadLease(ctx: *const Context, config: CommandContext) !BuildReadLease {
    try validateOutputConfiguration(ctx, config);
    try validateBuildLockIsolation(ctx, config);
    const build_lock = try acquireProjectBuildLock(ctx);
    defer build_lock.close(ctx.io);
    try prepareProjectForCommand(ctx, config);
    return acquireProjectBuildReadLease(ctx);
}

fn spawnBuiltAppWithReadLease(
    ctx: *const Context,
    config: CommandContext,
    inspector: ?MainProcessInspector,
) !RunningBuiltApp {
    const read_lease = try prepareBuiltAppReadLease(ctx, config);
    errdefer read_lease.close(ctx);
    return .{
        .child = try spawnBuiltApp(ctx, config, inspector),
        .lease = read_lease,
    };
}

fn waitForBuiltApp(ctx: *const Context, running: *RunningBuiltApp) !void {
    // Zig's POSIX Child.wait drops the child id even when cancellation
    // interrupts waitpid. Protect the wait so ownership cannot be lost before
    // the app exits, and keep the kill defer ahead of lease release for every
    // other error path.
    const previous_cancel_protection = ctx.io.swapCancelProtection(.blocked);
    defer _ = ctx.io.swapCancelProtection(previous_cancel_protection);
    defer running.lease.close(ctx);
    defer running.child.kill(ctx.io);

    const term = try running.child.wait(ctx.io);
    if (termExitCode(term) != 0) return error.RunFailed;
}

fn processLabel(id: []const u8) []const u8 {
    inline for (.{ "Spark", "Bun", "Zig", "Rust", "Go", "Odin", "Cottontail" }) |label| {
        if (std.ascii.eqlIgnoreCase(id, label)) return label;
    }
    return id;
}

fn templateGroups(templates: []const electrobun_templates.Template, items: []terminal_ui.Item) []terminal_ui.Item {
    var count: usize = 0;
    for (templates) |template| {
        const id = template.main_process;
        for (items[0..count]) |item| {
            if (std.mem.eql(u8, item.label, id)) break;
        } else {
            items[count] = .{ .label = id };
            if (std.mem.eql(u8, id, "spark")) std.mem.swap(terminal_ui.Item, &items[0], &items[count]);
            count += 1;
        }
    }
    return items[0..count];
}

fn templateChoices(templates: []const electrobun_templates.Template, id: []const u8, items: []terminal_ui.Item, indices: []usize) usize {
    var count: usize = 0;
    for (templates, 0..) |template, index| {
        if (!std.mem.eql(u8, template.main_process, id)) continue;
        const suffix = " · Spark";
        const name = template.name;
        items[count] = .{ .label = if (std.mem.endsWith(u8, name, suffix)) name[0 .. name.len - suffix.len] else name };
        indices[count] = index;
        count += 1;
    }
    return count;
}

fn pickTemplate(ctx: *const Context, catalog: electrobun_templates.Catalog) !terminal_ui.SelectResult {
    const templates = catalog.templates;
    const groups = templateGroups(templates, try ctx.allocator.alloc(terminal_ui.Item, templates.len));
    const processes = try ctx.allocator.alloc(terminal_ui.Item, groups.len);
    for (groups, processes) |group, *item| {
        const id = group.label;
        item.* = .{ .label = processLabel(id), .detail = if (std.mem.eql(u8, id, "spark")) "AssemblyScript" else if (std.mem.eql(u8, id, "bun")) "TypeScript" else "" };
    }
    const choices = try ctx.allocator.alloc(terminal_ui.Item, templates.len);
    const indices = try ctx.allocator.alloc(usize, templates.len);
    const title = try std.fmt.allocPrint(ctx.allocator, "Choose a main process ({s})", .{catalog.channel.name()});
    while (true) {
        const group = switch (try terminal_ui.select(ctx.init, processes, title)) {
            .selected => |index| index,
            else => |result| return result,
        };
        const count = templateChoices(templates, groups[group].label, choices, indices);
        const heading = try std.fmt.allocPrint(ctx.allocator, "Choose a {s} template (Esc to go back)", .{processes[group].label});
        defer ctx.allocator.free(heading);
        switch (try terminal_ui.select(ctx.init, choices[0..count], heading)) {
            .selected => |index| return .{ .selected = indices[index] },
            .back => continue,
            else => |result| return result,
        }
    }
}

test "init groups duplicate names by main process and preserves catalog indices" {
    const templates = [_]electrobun_templates.Template{
        .{ .id = "basic", .name = "Basic", .main_process = "bun", .description = "", .archive = undefined },
        .{ .id = "spark-basic", .name = "Basic · Spark", .main_process = "spark", .description = "", .archive = undefined },
        .{ .id = "other", .name = "Other", .main_process = "bun", .description = "", .archive = undefined },
    };
    var items: [templates.len]terminal_ui.Item = undefined;
    var indices: [templates.len]usize = undefined;
    const groups = templateGroups(&templates, &items);
    try std.testing.expectEqual(2, groups.len);
    try std.testing.expectEqualStrings("spark", groups[0].label);
    try std.testing.expectEqual(1, templateChoices(&templates, "spark", &items, &indices));
    try std.testing.expectEqualStrings("Basic", items[0].label);
    try std.testing.expectEqual(1, indices[0]);
    try std.testing.expectEqual(2, templateChoices(&templates, "bun", &items, &indices));
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, indices[0..2]);
}

fn runInit(ctx: *const Context, args: []const [:0]const u8) !u8 {
    var template_name: ?[]const u8 = null;
    var project_name: ?[]const u8 = null;
    var channel = try electrobun_templates.activeChannel(ctx.environ_map);
    if (environmentFlagEnabled(ctx.environ_map, "DASH_RELEASE_OFFLINE")) {
        ctx.writeStderr(
            "hutch electrobun init: template initialization requires network access; unset DASH_RELEASE_OFFLINE\n",
            .{},
        );
        return error.ElectrobunInitRequiresNetwork;
    }
    var skip_install = false;

    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--template=")) {
            template_name = arg["--template=".len..];
        } else if (std.mem.eql(u8, arg, "--beta")) {
            channel = .beta;
        } else if (std.mem.startsWith(u8, arg, "--channel=")) {
            channel = try electrobun_templates.parseChannel(arg["--channel=".len..]);
        } else if (std.mem.eql(u8, arg, "--offline")) {
            ctx.writeStderr(
                "hutch electrobun init: template initialization requires network access; --offline is not supported\n",
                .{},
            );
            return error.ElectrobunInitRequiresNetwork;
        } else if (std.mem.eql(u8, arg, "--skip-install")) {
            skip_install = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return error.UnknownInitOption;
        } else if (!std.mem.startsWith(u8, arg, "--")) {
            if (project_name == null) {
                project_name = arg;
            } else if (template_name == null) {
                template_name = arg;
            }
        }
    }

    const catalog = try electrobun_templates.load(ctx.init, ctx.allocator, channel);
    electrobun_templates.validateToolCompatibility(
        catalog,
        hutch_release.version,
        hutch_release.paired_cottontail_version,
    ) catch |err| {
        // A channel may still publish templates from an older toolchain while
        // Hutch has advanced, and beta and stable intentionally have different
        // pairs. Resolve the catalog's exact release instead of weakening its
        // Cottontail contract or changing the user's global Hutch selection.
        if ((err == error.TemplateRequiresNewerHutch or err == error.IncompatibleTemplateCottontail) and
            !std.mem.eql(u8, catalog.hutch_version, hutch_release.version) and
            ctx.environ_map.get(init_handoff_environment_variable) == null)
        {
            return runInitWithCatalogToolchain(ctx, args, catalog) catch |handoff_error| {
                ctx.writeStderr(
                    "hutch electrobun init: could not prepare Hutch {s} required by the {s} templates: {s}\n",
                    .{ catalog.hutch_version, channel.name(), @errorName(handoff_error) },
                );
                return error.TemplateToolchainHandoffFailed;
            };
        }
        // A malformed catalog, or one that changed during handoff, must fail
        // the same validation in the child rather than bouncing between tools.
        switch (err) {
            error.TemplateRequiresNewerHutch => {
                ctx.writeStderr(
                    "hutch electrobun init: the {s} template catalog requires Hutch {s}, " ++
                        "but this executable is Hutch {s}; run `hutch upgrade` and retry\n",
                    .{ channel.name(), catalog.hutch_version, hutch_release.version },
                );
                return err;
            },
            error.IncompatibleTemplateCottontail => {
                ctx.writeStderr(
                    "hutch electrobun init: the {s} template catalog requires exactly Cottontail {s}, " ++
                        "but Hutch {s} is paired with Cottontail {s}; install a Hutch release paired " ++
                        "with Cottontail {s} (try `hutch upgrade`) and retry\n",
                    .{
                        channel.name(),
                        catalog.cottontail_version,
                        hutch_release.version,
                        hutch_release.paired_cottontail_version,
                        catalog.cottontail_version,
                    },
                );
                return err;
            },
            else => return err,
        }
    };

    if (template_name == null) {
        if (project_name) |name| {
            if (catalog.find(name) != null) template_name = name;
        }
    }

    if (template_name == null) {
        switch (try pickTemplate(ctx, catalog)) {
            .selected => |index| template_name = catalog.templates[index].id,
            .back, .cancelled => return 0,
            .unavailable => {
                ctx.writeStdout("Electrobun {s} templates ({s}):\n", .{ catalog.version, channel.name() });
                for (catalog.templates) |template| {
                    ctx.writeStdout("  {s} - {s}\n", .{ template.id, template.description });
                }
                ctx.writeStdout(
                    "\nUsage: hutch electrobun init <project-name> --template=<name> [--channel={s}]\n",
                    .{channel.name()},
                );
                return 0;
            },
        }
    }

    if (project_name == null) {
        switch (try terminal_ui.prompt(
            ctx.init,
            ctx.allocator,
            "Project name",
            template_name.?,
        )) {
            .value => |value| project_name = value,
            .cancelled => return 0,
            .unavailable => project_name = template_name,
        }
    }
    try validateProjectName(project_name.?);

    const template = catalog.find(template_name.?) orelse return error.TemplateNotFound;

    const project_dir = try std.fs.path.join(ctx.allocator, &.{ ctx.project_root, project_name.? });
    if (pathExists(ctx.io, project_dir)) return error.ProjectAlreadyExists;

    ctx.writeStdout(
        "Downloading {s} from Electrobun {s} ({s})...\n",
        .{ template.id, catalog.version, channel.name() },
    );
    try electrobun_templates.install(
        ctx.init,
        ctx.allocator,
        template,
        project_dir,
        catalog.hutch_version,
        catalog.cottontail_version,
    );
    ctx.writeStdout("Preparing the Electrobun devkit and required toolchain...\n", .{});
    try prepareInstalledProject(ctx, project_dir, false, catalog.version);
    if (!skip_install) {
        ctx.writeStdout("Running hutch.config.ts install task if configured...\n", .{});
        try runOptionalConfiguredTask(ctx, project_dir, "install");
    } else {
        ctx.writeStdout("Skipped configured install task (--skip-install).\n", .{});
    }
    ctx.writeStdout("Created Electrobun project at {s}\n", .{project_dir});
    if (!skip_install) {
        ctx.writeStdout("Next steps:\n  cd {s}\n  hutch run dev\n", .{project_name.?});
    } else {
        ctx.writeStdout(
            "Next steps:\n  cd {s}\n  hutch run --if-configured install\n  hutch run dev\n",
            .{project_name.?},
        );
    }
    return 0;
}

fn runInitWithCatalogToolchain(
    ctx: *const Context,
    args: []const [:0]const u8,
    catalog: electrobun_templates.Catalog,
) !u8 {
    const selected = try release_store.resolveLeased(
        ctx.init,
        ctx.allocator,
        .hutch,
        try version_selector.parse(catalog.hutch_version),
        .{},
    );
    defer selected.close(ctx.io);

    // Invoke the verified engine directly: a launcher would rediscover the
    // enclosing project's CLI pin and select the incompatible engine again.
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.allocator);
    try argv.appendSlice(ctx.allocator, &.{ selected.resolution.executable, "electrobun", "init" });
    for (args) |arg| try argv.append(ctx.allocator, arg);

    const launcher_path = try std.fs.path.join(ctx.allocator, &.{
        selected.resolution.root,
        "bin",
        if (builtin.os.tag == .windows) "hutch.exe" else "hutch",
    });
    var environment = try ctx.environ_map.clone(ctx.allocator);
    defer environment.deinit();
    try environment.put(init_handoff_environment_variable, catalog.hutch_version);
    try environment.put("HUTCH_LAUNCHER_PATH", launcher_path);
    try environment.put("HUTCH_LAUNCHER_VERSION", catalog.hutch_version);
    try environment.put("HUTCH_DEFAULT_CLI", catalog.hutch_version);
    try environment.put("DASH_COTTONTAIL_SELECTOR", catalog.cottontail_version);
    // The new project's pragma selects the matching pair for sync/install.
    // An inherited test/development engine override must not undo that choice.
    _ = environment.swapRemove("HUTCH_ENGINE_BINARY");
    // Explicit local Cottontail binaries remain supported developer overrides,
    // just as they are when no handoff is needed.

    ctx.writeStdout(
        "Using Hutch {s} for Electrobun {s} templates ({s})...\n",
        .{ catalog.hutch_version, catalog.version, catalog.channel.name() },
    );
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv.items,
        .cwd = .{ .path = ctx.project_root },
        .environ_map = &environment,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    // Keep the lease until the child has exited, including cancellation paths.
    const previous_cancel_protection = ctx.io.swapCancelProtection(.blocked);
    defer _ = ctx.io.swapCancelProtection(previous_cancel_protection);
    defer child.kill(ctx.io);
    return termExitCode(try child.wait(ctx.io));
}

fn runOptionalConfiguredTask(
    ctx: *const Context,
    project_dir: []const u8,
    task_name: []const u8,
) !void {
    const hutch = ctx.environ_map.get("HUTCH_LAUNCHER_PATH") orelse ctx.self_exe_path;
    var child = try std.process.spawn(ctx.io, .{
        .argv = &[_][]const u8{ hutch, "run", "--if-configured", task_name },
        .cwd = .{ .path = project_dir },
        .environ_map = ctx.environ_map,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    defer child.kill(ctx.io);
    if (termExitCode(try child.wait(ctx.io)) != 0) return error.ConfiguredInstallTaskFailed;
}

fn prepareInstalledProject(
    ctx: *const Context,
    project_dir: []const u8,
    asset_offline: bool,
    default_electrobun_version: ?[]const u8,
) !void {
    var asset_environment = try ctx.environ_map.clone(ctx.allocator);
    defer asset_environment.deinit();
    if (asset_offline) try asset_environment.put("DASH_RELEASE_OFFLINE", "1");
    // Seed an unpinned template from the catalog it installed from: the
    // initial sync records this release in the projection, so the project
    // floats from the version it shipped with rather than re-resolving a
    // possibly different channel. A pinned config still wins (default, not
    // override), and later explicit syncs advance normally.
    if (default_electrobun_version) |seeded| {
        if (ctx.environ_map.get("HUTCH_DEFAULT_ELECTROBUN") == null) {
            try asset_environment.put("HUTCH_DEFAULT_ELECTROBUN", seeded);
        }
    }
    const hutch = ctx.environ_map.get("HUTCH_LAUNCHER_PATH") orelse ctx.self_exe_path;
    var child = try std.process.spawn(ctx.io, .{
        .argv = &[_][]const u8{ hutch, "electrobun", "sync", "--env=dev" },
        .cwd = .{ .path = project_dir },
        .environ_map = &asset_environment,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    });
    defer child.kill(ctx.io);
    if (termExitCode(try child.wait(ctx.io)) != 0) return error.ProjectPreparationFailed;
}

fn validateProjectName(name: []const u8) !void {
    if (name.len == 0 or std.fs.path.isAbsolute(name)) return error.InvalidProjectName;
    var components = std.mem.splitAny(u8, name, "/\\");
    while (components.next()) |component| {
        if (component.len == 0 or
            std.mem.eql(u8, component, ".") or
            std.mem.eql(u8, component, ".."))
        {
            return error.InvalidProjectName;
        }
    }
}

// A watched app retains its build allocations and managed object leases until
// it stops. The next build starts with fresh state, including after a lock wait
// invalidated the devkit cache. Never put this state in the process arena.
const DevWatchBuild = struct {
    arena: std.heap.ArenaAllocator,
    managed_root_leases: std.ArrayList(ManagedRootLease) = .empty,
    cached_managed_devkit: ?electrobun_devkit.Resolution = null,

    fn context(self: *DevWatchBuild, parent: *const Context) Context {
        var ctx = parent.*;
        ctx.allocator = self.arena.allocator();
        ctx.init.arena = &self.arena;
        ctx.managed_root_leases = &self.managed_root_leases;
        ctx.cached_managed_devkit = &self.cached_managed_devkit;
        return ctx;
    }

    fn deinit(self: *DevWatchBuild, io: std.Io) void {
        for (self.managed_root_leases.items) |managed| {
            if (managed.lease) |lease| lease.close(io);
        }
        self.arena.deinit();
    }
};

fn runDevWatch(
    ctx: *const Context,
    config: CommandContext,
    inspector: ?MainProcessInspector,
) !void {
    // Configuration loading may already hold a devkit lease. Release it before
    // switching to build-owned leases so preparation can take exclusive locks.
    suspendManagedRootLeasesBeforeProjectBuildLockWait(ctx);
    var last_signature: ?u64 = null;

    while (true) {
        var build = DevWatchBuild{ .arena = .init(ctx.init.gpa) };
        defer build.deinit(ctx.io);
        var build_ctx = build.context(ctx);
        var running: ?RunningBuiltApp = try buildAndSpawnBuiltApp(&build_ctx, config, inspector);
        defer if (running) |*app| abandonBuiltApp(&build_ctx, app);

        if (last_signature == null) {
            last_signature = try watchSignature(ctx, config.root);
            ctx.writeStdout("[electrobun dev --watch] Watching for changes...\n", .{});
        }

        while (true) {
            std.Io.sleep(ctx.io, std.Io.Duration.fromMilliseconds(350), .awake) catch {};
            const next_signature = try watchSignature(ctx, config.root);
            if (next_signature == last_signature.?) continue;

            last_signature = next_signature;
            ctx.writeStdout("[electrobun dev --watch] Change detected, rebuilding...\n", .{});
            if (running) |*app| stopBuiltAppForRebuild(&build_ctx, app);
            running = null;
            break;
        }
    }
}

fn stopBuiltAppForRebuild(ctx: *const Context, running: *RunningBuiltApp) void {
    if (builtin.os.tag == .windows) {
        // The released Electrobun launcher does not put its runtime child in a
        // Windows Job Object, so terminating only the launcher can orphan a
        // process that still reads the bundle. Keep the read lease until the
        // launcher and app exit naturally before permitting a destructive
        // watch rebuild.
        ctx.writeStdout(
            "[electrobun dev --watch] Close the running app to rebuild safely on Windows...\n",
            .{},
        );
        const previous_cancel_protection = ctx.io.swapCancelProtection(.blocked);
        defer _ = ctx.io.swapCancelProtection(previous_cancel_protection);
        defer running.lease.close(ctx);
        defer running.child.kill(ctx.io);
        _ = running.child.wait(ctx.io) catch {};
        return;
    }

    // On POSIX the Electrobun launcher forwards termination to its runtime
    // child and waits for it before exiting.
    running.child.kill(ctx.io);
    running.lease.close(ctx);
}

fn abandonBuiltApp(ctx: *const Context, running: *RunningBuiltApp) void {
    // This path only runs while unwinding watch mode after an error. A normal
    // Windows watch rebuild uses stopBuiltAppForRebuild so it never releases
    // the lease while an orphaned runtime is still consuming the bundle.
    running.child.kill(ctx.io);
    running.lease.close(ctx);
}

fn buildCottontailApp(ctx: *const Context, config: CommandContext) !void {
    const platform_paths = try getPlatformPaths(ctx, config.root);
    const build_root = try buildOutputRoot(ctx, config);
    const app_dir = try std.fs.path.join(ctx.allocator, &.{ build_root, "app" });
    try createOutputDirWithin(ctx, build_root, app_dir);

    const main_source = try resolveMainEntrypoint(ctx, config.root, .cottontail);
    const main_output = try std.fs.path.join(ctx.allocator, &.{ app_dir, "main.js" });
    try buildMainEntrypoint(ctx, config, platform_paths, .cottontail, main_source, main_output);
    try buildViews(ctx, config, platform_paths, app_dir);
    try copyStaticAssets(ctx, config.root, app_dir);
}

fn runCottontailApp(ctx: *const Context, config: CommandContext) !void {
    const build_root = try buildOutputRoot(ctx, config);
    const app_dir = try std.fs.path.join(ctx.allocator, &.{ build_root, "app" });
    const main_script = try std.fs.path.join(ctx.allocator, &.{ app_dir, "main.js" });

    if (!pathExists(ctx.io, main_script)) {
        return error.BuiltMainNotFound;
    }

    var env_map = std.process.Environ.Map.init(ctx.allocator);
    defer env_map.deinit();

    try inheritCurrentEnvironmentFromContext(ctx, &env_map);
    try env_map.put("COTTONTAIL_ELECTROBUN_NAME", try getAppName(ctx, config.root));
    try env_map.put("COTTONTAIL_ELECTROBUN_IDENTIFIER", try getAppIdentifier(ctx, config));
    try env_map.put("COTTONTAIL_ELECTROBUN_CHANNEL", buildEnvironmentName(config.build_env));

    const platform_paths = try getPlatformPaths(ctx, config.root);
    try env_map.put("COTTONTAIL_ELECTROBUN_DIST", platform_paths.shared_dist_dir);

    const runtime = try resolveCottontailRuntime(ctx);
    defer runtime.close(ctx.io);

    var child = try std.process.spawn(ctx.io, .{
        .argv = &[_][]const u8{ runtime.executable, main_script },
        .cwd = .{ .path = app_dir },
        .environ_map = &env_map,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
        .create_no_window = true,
    });
    defer child.kill(ctx.io);

    const term = try child.wait(ctx.io);
    if (termExitCode(term) != 0) {
        return error.RunFailed;
    }
}

fn executableFileName(comptime basename: []const u8) []const u8 {
    return switch (builtin.os.tag) {
        .windows => basename ++ ".exe",
        else => basename,
    };
}

fn zigTargetName() []const u8 {
    return zigTargetNameFor(builtin.os.tag, builtin.cpu.arch);
}

fn zigTargetNameFor(os_tag: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) []const u8 {
    return switch (os_tag) {
        .windows => if (arch == .aarch64) "aarch64-windows-gnu" else "x86_64-windows-gnu",
        .linux => switch (arch) {
            // Linux main processes dynamically load Electrobun's glibc-based
            // core. An unspecified ABI lets Zig select a static libc, which
            // cannot safely load that shared-library stack.
            .aarch64 => "aarch64-linux-gnu",
            else => "x86_64-linux-gnu",
        },
        .macos => switch (arch) {
            .aarch64 => "aarch64-macos.14.0",
            else => "x86_64-macos.14.0",
        },
        else => "native",
    };
}

test "Linux Zig main target selects the GNU ABI" {
    if (builtin.os.tag == .linux) {
        try std.testing.expect(std.mem.endsWith(u8, zigTargetName(), "-linux-gnu"));
    }
}

test "macOS Zig main targets preserve the architecture and macOS 14 deployment target" {
    for ([_]std.Target.Cpu.Arch{ .aarch64, .x86_64 }) |arch| {
        const query = try std.Target.Query.parse(.{
            .arch_os_abi = zigTargetNameFor(.macos, arch),
            .cpu_features = "baseline",
        });
        try std.testing.expectEqual(arch, query.cpu_arch.?);
        try std.testing.expectEqual(.macos, query.os_tag.?);
        try std.testing.expectEqualDeep(
            std.SemanticVersion{ .major = 14, .minor = 0, .patch = 0 },
            query.os_version_min.?.semver,
        );
        try std.testing.expect(query.cpu_model == .baseline);
    }
}

fn projectZigBuildFilePath(allocator: std.mem.Allocator, project_root: []const u8) ![]const u8 {
    return std.fs.path.join(allocator, &.{ project_root, "build.zig" });
}

fn requireProjectZigBuildFile(ctx: *const Context) ![]const u8 {
    const path = try projectZigBuildFilePath(ctx.allocator, ctx.project_root);
    if (pathExists(ctx.io, path)) return path;
    ctx.writeStderr(
        "hutch electrobun: Zig projects require a project-owned build.zig at {s}; Hutch does not generate project build files\n",
        .{path},
    );
    return error.ZigBuildFileNotFound;
}

fn validateProjectZigConfig(ctx: *const Context, root: std.json.Value) !void {
    const build = getObjectField(root, "build") orelse return;
    const zig = getObjectFieldFromObject(build, "zig") orelse return;
    if (zig.get("entrypoint") == null) return;
    ctx.writeStderr(
        "hutch electrobun: build.zig.entrypoint was removed; declare the Zig source graph in the project-owned root build.zig\n",
        .{},
    );
    return error.ZigEntrypointConfigRemoved;
}

fn resolveBuildToolchain(
    ctx: *const Context,
    config_root: std.json.Value,
    platform_paths: PlatformPaths,
    kind: toolchain_store.Kind,
) !toolchain_store.LeasedResolution {
    return resolveBuildToolchainWithMode(ctx, config_root, platform_paths, kind, false, false);
}

fn resolveBuildToolchainUnderGraph(
    ctx: *const Context,
    config_root: std.json.Value,
    platform_paths: PlatformPaths,
    kind: toolchain_store.Kind,
) !toolchain_store.LeasedResolution {
    return resolveBuildToolchainWithMode(ctx, config_root, platform_paths, kind, true, false);
}

// The resolved bun binary ships inside the app bundle, so a PATH executable
// is never an acceptable source; only the managed install is.
fn resolveBundledBunToolchain(
    ctx: *const Context,
    config_root: std.json.Value,
    platform_paths: PlatformPaths,
) !toolchain_store.LeasedResolution {
    return resolveBuildToolchainWithMode(ctx, config_root, platform_paths, .bun, false, true);
}

fn resolveBundledBunToolchainUnderGraph(
    ctx: *const Context,
    config_root: std.json.Value,
    platform_paths: PlatformPaths,
) !toolchain_store.LeasedResolution {
    return resolveBuildToolchainWithMode(ctx, config_root, platform_paths, .bun, true, true);
}

fn resolveBuildToolchainWithMode(
    ctx: *const Context,
    config_root: std.json.Value,
    platform_paths: PlatformPaths,
    kind: toolchain_store.Kind,
    graph_held: bool,
    managed_only: bool,
) !toolchain_store.LeasedResolution {
    const devkit = platform_paths.devkit orelse return error.ElectrobunDevkitNotResolved;
    const default_version = switch (kind) {
        .zig => devkit.toolchains.zig,
        .rust => devkit.toolchains.rust,
        .go => devkit.toolchains.go,
        .odin => devkit.toolchains.odin,
        .bun => devkit.toolchains.bun,
    };
    const version = try configuredToolchainVersion(config_root, kind, default_version);
    return (if (managed_only)
        (if (kind == .bun)
            (if (graph_held)
                toolchain_store.resolveManagedBunForTargetUnderGraph(ctx.init, ctx.allocator, version, ctx.target)
            else
                toolchain_store.resolveManagedBunForTarget(ctx.init, ctx.allocator, version, ctx.target))
        else if (graph_held)
            toolchain_store.resolveManagedOnlyVersionUnderGraph(ctx.init, ctx.allocator, kind, version)
        else
            toolchain_store.resolveManagedOnlyVersion(ctx.init, ctx.allocator, kind, version))
    else if (graph_held)
        toolchain_store.resolveVersionUnderGraph(ctx.init, ctx.allocator, kind, version)
    else
        toolchain_store.resolveVersion(ctx.init, ctx.allocator, kind, version)) catch |err| {
        switch (err) {
            error.ToolchainNotInstalledOffline => ctx.writeStderr(
                "hutch electrobun: {s} {s} is not installed; offline mode cannot download it\n",
                .{ kind.name(), version },
            ),
            error.ToolchainDamagedOffline => ctx.writeStderr(
                "hutch electrobun: the installed {s} {s} toolchain is damaged; disable offline mode to replace it\n",
                .{ kind.name(), version },
            ),
            else => ctx.writeStderr(
                "hutch electrobun: could not resolve the {s} {s} toolchain: {s}\n",
                .{ kind.name(), version, @errorName(err) },
            ),
        }
        return err;
    };
}

fn configuredToolchainVersion(
    root: std.json.Value,
    kind: toolchain_store.Kind,
    default_version: []const u8,
) ![]const u8 {
    var version = default_version;
    if (getObjectField(root, "build")) |build| {
        if (build.get(kind.name())) |language_value| {
            if (language_value != .object) return error.InvalidConfig;
            if (language_value.object.get("version")) |version_value| {
                if (version_value != .string or version_value.string.len == 0) return error.InvalidConfig;
                version = version_value.string;
            }
        }
    }
    try toolchain_store.validateVersion(kind, version);
    return version;
}

fn appendProjectZigBuildArguments(
    allocator: std.mem.Allocator,
    argv: *std.ArrayList([]const u8),
    zig_binary: []const u8,
    build_script_path: []const u8,
    install_prefix: []const u8,
    cache_dir: []const u8,
    zig_sdk_path: ?[]const u8,
    build_env: BuildEnvironment,
    target: ElectrobunTarget,
) !void {
    try argv.append(allocator, zig_binary);
    try argv.append(allocator, "build");
    try argv.append(allocator, "install");
    try argv.append(allocator, "--build-file");
    try argv.append(allocator, build_script_path);
    try argv.append(allocator, "--prefix");
    try argv.append(allocator, install_prefix);
    try argv.append(allocator, "--cache-dir");
    try argv.append(allocator, cache_dir);
    try argv.append(allocator, try std.fmt.allocPrint(allocator, "-Dtarget={s}", .{zigTargetNameFor(builtin.os.tag, target.arch)}));
    if (builtin.os.tag == .windows or builtin.os.tag == .macos) try argv.append(allocator, "-Dcpu=baseline");
    try argv.append(allocator, if (build_env == .dev) "-Doptimize=Debug" else "-Doptimize=ReleaseSmall");
    // Standalone sidecar build scripts do not declare the host SDK option.
    if (zig_sdk_path) |path| try argv.append(allocator, try std.fmt.allocPrint(allocator, "-Delectrobun-sdk={s}", .{path}));
}

fn prepareZigBuildEnvironment(ctx: *const Context, env_map: *std.process.Environ.Map) !void {
    try inheritCurrentEnvironmentFromContext(ctx, env_map);
    for ([_][]const u8{
        "ZIG_LIB_DIR",
        "ZIG_LOCAL_CACHE_DIR",
        "ZIG_GLOBAL_CACHE_DIR",
        "ZIG_BUILD_RUNNER",
    }) |name| {
        _ = env_map.swapRemove(name);
    }
}

test "Rust toolchain overrides are exact semantic versions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const exact = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"build":{"rust":{"version":"1.88.0"}}}
    ,
        .{},
    );
    try std.testing.expectEqualStrings(
        "1.88.0",
        try configuredToolchainVersion(exact, .rust, "1.87.0"),
    );

    inline for (.{ "stable", "^1.88.0", "1.88" }) |invalid_version| {
        const source = try std.fmt.allocPrint(
            allocator,
            \\{{"build":{{"rust":{{"version":"{s}"}}}}}}
        ,
            .{invalid_version},
        );
        const invalid = try std.json.parseFromSliceLeaky(
            std.json.Value,
            allocator,
            source,
            .{},
        );
        try std.testing.expectError(
            error.InvalidToolchainVersion,
            configuredToolchainVersion(invalid, .rust, "1.87.0"),
        );
    }
}

fn openProjectZigCache(ctx: *const Context) !struct { directory: std.Io.Dir, path: []const u8 } {
    var state = try project_state.open(ctx.io, ctx.project_root, .create, .{});
    defer state.close(ctx.io);
    var caches = try project_state.openChild(ctx.io, state, "cache", .create, .{});
    defer caches.close(ctx.io);
    var zig = try project_state.openChild(ctx.io, caches, "zig", .create, .{});
    defer zig.close(ctx.io);
    const target = try std.fmt.allocPrint(ctx.allocator, "{s}-{s}", .{ osName(), ctx.target.archName() });
    const directory = try project_state.openChild(ctx.io, zig, target, .create, .{});
    errdefer directory.close(ctx.io);
    return .{
        .directory = directory,
        .path = try std.fs.path.join(ctx.allocator, &.{ ctx.project_root, ".hutch", "cache", "zig", target }),
    };
}

const NativeExecutableRole = enum { main, sidecar };

fn buildZigMainExecutable(ctx: *const Context, config: CommandContext, platform_paths: PlatformPaths, bundle: AppBundlePaths) ![]const u8 {
    return buildZigExecutable(ctx, config, platform_paths, bundle, .main);
}

// The dispatcher supplies the helper project root, its own toolchain pins
// and a fresh, name-scoped build_root. Each project installs bin/main.
fn buildZigSidecar(ctx: *const Context, config: CommandContext, platform_paths: PlatformPaths, bundle: AppBundlePaths, _: []const u8) ![]const u8 {
    return buildZigExecutable(ctx, config, platform_paths, bundle, .sidecar);
}

fn buildZigExecutable(ctx: *const Context, config: CommandContext, platform_paths: PlatformPaths, bundle: AppBundlePaths, role: NativeExecutableRole) ![]const u8 {
    const build_script_path = try requireProjectZigBuildFile(ctx);
    const zig_sdk_path: ?[]const u8 = if (role == .main) sdk: {
        const projection = platform_paths.projection orelse return error.ElectrobunDevkitNotProjected;
        if (!pathExists(ctx.io, projection.zig_entrypoint)) return error.ZigSdkNotFound;
        break :sdk projection.zig_entrypoint;
    } else null;
    if (role == .sidecar) try ensureOutputTargetWithin(ctx, ctx.project_root, build_script_path);

    const leased_zig_toolchain = try resolveBuildToolchain(ctx, config.root, platform_paths, .zig);
    defer leased_zig_toolchain.close(ctx.io);
    const zig_toolchain = leased_zig_toolchain.resolution;
    const zig_binary = zig_toolchain.binary;

    const temp_build_dir = try std.fs.path.join(ctx.allocator, &.{ bundle.build_root, ".electrobun-zig-main", try std.fmt.allocPrint(ctx.allocator, "{s}-{s}", .{ osName(), ctx.target.archName() }) });
    try createOutputDirWithin(ctx, bundle.build_root, temp_build_dir);
    const install_prefix = try std.fs.path.join(ctx.allocator, &.{ temp_build_dir, "install" });
    // runBuildUnlocked intentionally recreates build_root. Compiler caches
    // belong to project state so incremental builds survive that cleanup;
    // install output stays in the clean build tree and is always regenerated.
    const cache = try openProjectZigCache(ctx);
    defer cache.directory.close(ctx.io);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.allocator);
    try appendProjectZigBuildArguments(
        ctx.allocator,
        &argv,
        zig_binary,
        build_script_path,
        install_prefix,
        cache.path,
        zig_sdk_path,
        config.build_env,
        ctx.target,
    );

    var env_map = std.process.Environ.Map.init(ctx.allocator);
    defer env_map.deinit();
    try prepareZigBuildEnvironment(ctx, &env_map);

    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = argv.items,
        .cwd = .{ .path = ctx.project_root },
        .environ_map = &env_map,
        .create_no_window = true,
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);

    if (termExitCode(result.term) != 0) {
        if (result.stdout.len > 0) ctx.writeStdout("{s}", .{result.stdout});
        if (result.stderr.len > 0) ctx.writeStderr("{s}", .{result.stderr});
        return error.ZigBuildFailed;
    }

    const installed_binary = try std.fs.path.join(ctx.allocator, &.{ install_prefix, "bin", executableFileName("main") });
    if (!pathExists(ctx.io, installed_binary)) return error.ZigMainBinaryNotFound;
    return installed_binary;
}

fn rustTargetName() []const u8 {
    return switch (builtin.os.tag) {
        .windows => if (builtin.cpu.arch == .aarch64) "aarch64-pc-windows-msvc" else "x86_64-pc-windows-msvc",
        .linux => switch (builtin.cpu.arch) {
            .aarch64 => "aarch64-unknown-linux-gnu",
            else => "x86_64-unknown-linux-gnu",
        },
        .macos => switch (builtin.cpu.arch) {
            .aarch64 => "aarch64-apple-darwin",
            else => "x86_64-apple-darwin",
        },
        else => "unknown",
    };
}

const RustProject = struct {
    manifest: []const u8,
    binary: []const u8,
};

fn rustProject(ctx: *const Context, root: std.json.Value) !RustProject {
    const configured = try configuredRustProject(root);
    return .{
        .manifest = try absoluteProjectPath(ctx, configured.manifest),
        .binary = configured.binary,
    };
}

fn configuredRustProject(root: std.json.Value) !RustProject {
    const build = getObjectField(root, "build") orelse return error.InvalidConfig;
    const rust = if (build.get("rust")) |value| blk: {
        if (value != .object) return error.InvalidConfig;
        break :blk value.object;
    } else std.json.ObjectMap.empty;

    const manifest_value = rust.get("manifest");
    if (manifest_value) |value| {
        if (value != .string or value.string.len == 0) return error.InvalidConfig;
    }
    const binary_value = rust.get("binary");
    if (binary_value) |value| {
        if (value != .string or !validCargoBinaryName(value.string)) return error.InvalidConfig;
    }

    return .{
        .manifest = if (manifest_value) |value| value.string else "Cargo.toml",
        .binary = if (binary_value) |value| value.string else "main",
    };
}

fn validCargoBinaryName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

fn pinRustCompilerEnvironment(
    env_map: *std.process.Environ.Map,
    rustc_binary: []const u8,
) !void {
    try env_map.put("RUSTC", rustc_binary);
    // An empty wrapper value overrides both inherited environment values and
    // project Cargo config, keeping the resolved rustc as the compiler authority.
    try env_map.put("RUSTC_WRAPPER", "");
    try env_map.put("RUSTC_WORKSPACE_WRAPPER", "");
}

fn rustCargoProfile(build_env: BuildEnvironment) []const u8 {
    return if (build_env == .dev) "dev" else "release";
}

fn rustCargoOutputProfile(build_env: BuildEnvironment) []const u8 {
    return if (build_env == .dev) "debug" else "release";
}

fn rustBinaryFileName(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    if (builtin.os.tag == .windows) {
        return std.mem.concat(allocator, u8, &.{ name, ".exe" });
    }
    return name;
}

fn appendRustCargoBuildArgs(
    allocator: std.mem.Allocator,
    argv: *std.ArrayList([]const u8),
    cargo_binary: []const u8,
    manifest: []const u8,
    profile: []const u8,
    binary: []const u8,
) !void {
    try argv.appendSlice(allocator, &.{
        cargo_binary,
        "build",
        "--locked",
        "--manifest-path",
        manifest,
        "--target",
        rustTargetName(),
        "--profile",
        profile,
        "--bin",
        binary,
    });
}

fn appendRustCargoMetadataArgs(
    allocator: std.mem.Allocator,
    argv: *std.ArrayList([]const u8),
    cargo_binary: []const u8,
    manifest: []const u8,
) !void {
    try argv.appendSlice(allocator, &.{
        cargo_binary,
        "metadata",
        "--locked",
        "--format-version",
        "1",
        "--manifest-path",
        manifest,
        "--filter-platform",
        rustTargetName(),
    });
}

fn rustSdkManifestFromMetadata(metadata: std.json.Value) ![]const u8 {
    if (metadata != .object) return error.InvalidRustCargoMetadata;
    const packages = metadata.object.get("packages") orelse return error.InvalidRustCargoMetadata;
    if (packages != .array) return error.InvalidRustCargoMetadata;

    var manifest: ?[]const u8 = null;
    for (packages.array.items) |package| {
        if (package != .object) return error.InvalidRustCargoMetadata;
        const name = package.object.get("name") orelse return error.InvalidRustCargoMetadata;
        const manifest_path = package.object.get("manifest_path") orelse return error.InvalidRustCargoMetadata;
        if (name != .string or manifest_path != .string) return error.InvalidRustCargoMetadata;
        if (!std.mem.eql(u8, name.string, "electrobun")) continue;
        if (manifest != null) return error.AmbiguousRustSdkDependency;
        manifest = manifest_path.string;
    }
    return manifest orelse error.RustSdkDependencyMissing;
}

fn validateRustSdkDependency(
    ctx: *const Context,
    cargo_binary: []const u8,
    project_manifest: []const u8,
    projected_sdk_manifest: []const u8,
    env_map: *const std.process.Environ.Map,
) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.allocator);
    try appendRustCargoMetadataArgs(
        ctx.allocator,
        &argv,
        cargo_binary,
        project_manifest,
    );

    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = argv.items,
        .cwd = .{ .path = ctx.project_root },
        .environ_map = env_map,
        .create_no_window = true,
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);
    if (termExitCode(result.term) != 0) {
        if (result.stdout.len > 0) ctx.writeStdout("{s}", .{result.stdout});
        if (result.stderr.len > 0) ctx.writeStderr("{s}", .{result.stderr});
        return error.RustCargoMetadataFailed;
    }

    const metadata = std.json.parseFromSliceLeaky(
        std.json.Value,
        ctx.allocator,
        result.stdout,
        .{},
    ) catch return error.InvalidRustCargoMetadata;
    const resolved_manifest = try rustSdkManifestFromMetadata(metadata);
    const resolved_canonical = std.Io.Dir.cwd().realPathFileAlloc(
        ctx.io,
        resolved_manifest,
        ctx.allocator,
    ) catch return error.RustSdkDependencyMismatch;
    const projected_canonical = std.Io.Dir.cwd().realPathFileAlloc(
        ctx.io,
        projected_sdk_manifest,
        ctx.allocator,
    ) catch return error.RustSdkDependencyMismatch;
    if (!std.mem.eql(u8, resolved_canonical, projected_canonical)) {
        ctx.writeStderr(
            "hutch electrobun: Cargo resolved electrobun from {s}; expected projected SDK {s}\n",
            .{ resolved_canonical, projected_canonical },
        );
        return error.RustSdkDependencyMismatch;
    }
}

test "Rust main processes use an explicit locked Cargo invocation" {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);
    try appendRustCargoBuildArgs(
        std.testing.allocator,
        &argv,
        "/toolchain/bin/cargo",
        "/project/Cargo.toml",
        "release",
        "main",
    );
    const expected = [_][]const u8{
        "/toolchain/bin/cargo",
        "build",
        "--locked",
        "--manifest-path",
        "/project/Cargo.toml",
        "--target",
        rustTargetName(),
        "--profile",
        "release",
        "--bin",
        "main",
    };
    try std.testing.expectEqual(expected.len, argv.items.len);
    for (expected, argv.items) |want, actual| {
        try std.testing.expectEqualStrings(want, actual);
    }

    argv.clearRetainingCapacity();
    try appendRustCargoMetadataArgs(
        std.testing.allocator,
        &argv,
        "/toolchain/bin/cargo",
        "/project/Cargo.toml",
    );
    const expected_metadata = [_][]const u8{
        "/toolchain/bin/cargo",
        "metadata",
        "--locked",
        "--format-version",
        "1",
        "--manifest-path",
        "/project/Cargo.toml",
        "--filter-platform",
        rustTargetName(),
    };
    try std.testing.expectEqual(expected_metadata.len, argv.items.len);
    for (expected_metadata, argv.items) |want, actual| {
        try std.testing.expectEqualStrings(want, actual);
    }
}

test "Rust Cargo metadata selects exactly the projected SDK package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const exact = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"packages":[{"name":"app","manifest_path":"/project/Cargo.toml"},{"name":"electrobun","manifest_path":"/project/.hutch/devkit/rust-sdk/Cargo.toml"}]}
    ,
        .{},
    );
    try std.testing.expectEqualStrings(
        "/project/.hutch/devkit/rust-sdk/Cargo.toml",
        try rustSdkManifestFromMetadata(exact),
    );

    const missing = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"packages":[{"name":"app","manifest_path":"/project/Cargo.toml"}]}
    ,
        .{},
    );
    try std.testing.expectError(error.RustSdkDependencyMissing, rustSdkManifestFromMetadata(missing));

    const ambiguous = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"packages":[{"name":"electrobun","manifest_path":"/one/Cargo.toml"},{"name":"electrobun","manifest_path":"/two/Cargo.toml"}]}
    ,
        .{},
    );
    try std.testing.expectError(error.AmbiguousRustSdkDependency, rustSdkManifestFromMetadata(ambiguous));
}

test "Rust project Cargo defaults and overrides are config owned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const defaults = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"build":{"mainProcess":"rust"}}
    ,
        .{},
    );
    const default_project = try configuredRustProject(defaults);
    try std.testing.expectEqualStrings("Cargo.toml", default_project.manifest);
    try std.testing.expectEqualStrings("main", default_project.binary);

    const configured = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"build":{"mainProcess":"rust","rust":{"manifest":"native/Cargo.toml","binary":"desktop-main"}}}
    ,
        .{},
    );
    const project = try configuredRustProject(configured);
    try std.testing.expectEqualStrings("native/Cargo.toml", project.manifest);
    try std.testing.expectEqualStrings("desktop-main", project.binary);

    const invalid = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"build":{"mainProcess":"rust","rust":{"manifest":"","binary":"../main"}}}
    ,
        .{},
    );
    try std.testing.expectError(error.InvalidConfig, configuredRustProject(invalid));
}

test "Rust Cargo profiles map to deterministic artifact directories" {
    try std.testing.expectEqualStrings("dev", rustCargoProfile(.dev));
    try std.testing.expectEqualStrings("debug", rustCargoOutputProfile(.dev));
    try std.testing.expectEqualStrings("release", rustCargoProfile(.canary));
    try std.testing.expectEqualStrings("release", rustCargoOutputProfile(.stable));
    try std.testing.expect(validCargoBinaryName("desktop-main"));
    try std.testing.expect(validCargoBinaryName("desktop_main2"));
    try std.testing.expect(!validCargoBinaryName("."));
    try std.testing.expect(!validCargoBinaryName(".."));
    try std.testing.expect(!validCargoBinaryName("-main"));
    try std.testing.expect(!validCargoBinaryName("main.exe"));
    try std.testing.expect(!validCargoBinaryName("main:debug"));
    try std.testing.expect(!validCargoBinaryName("../main"));
    try std.testing.expect(!validCargoBinaryName("nested/main"));
}

test "Rust compiler wrappers cannot override the resolved rustc" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put("RUSTC", "/poisoned/rustc");
    try env_map.put("RUSTC_WRAPPER", "/poisoned/wrapper");
    try env_map.put("RUSTC_WORKSPACE_WRAPPER", "/poisoned/workspace-wrapper");

    try pinRustCompilerEnvironment(&env_map, "/managed/bin/rustc");

    try std.testing.expectEqualStrings("/managed/bin/rustc", env_map.get("RUSTC").?);
    try std.testing.expectEqualStrings("", env_map.get("RUSTC_WRAPPER").?);
    try std.testing.expectEqualStrings("", env_map.get("RUSTC_WORKSPACE_WRAPPER").?);
}

fn openProjectRustCache(ctx: *const Context, helper: ?[]const u8) !struct { directory: std.Io.Dir, path: []const u8 } {
    var state = try project_state.open(ctx.io, ctx.project_root, .create, .{});
    defer state.close(ctx.io);
    var caches = try project_state.openChild(ctx.io, state, "cache", .create, .{});
    defer caches.close(ctx.io);
    // Two helpers may both declare a Cargo binary called "main", even when
    // they share the same project root. Keep their target directories disjoint.
    const cache_name = if (helper) |name| try std.mem.concat(ctx.allocator, u8, &.{ "rust-", name }) else "rust";
    const directory = try project_state.openChild(ctx.io, caches, cache_name, .create, .{});
    errdefer directory.close(ctx.io);
    return .{
        .directory = directory,
        .path = try std.fs.path.join(ctx.allocator, &.{ ctx.project_root, ".hutch", "cache", cache_name }),
    };
}

fn buildRustMainExecutable(ctx: *const Context, config: CommandContext, platform_paths: PlatformPaths, _: AppBundlePaths) ![]const u8 {
    return buildRustExecutable(ctx, config, platform_paths, try rustProject(ctx, config.root), null);
}

fn buildRustSidecar(ctx: *const Context, config: CommandContext, platform_paths: PlatformPaths, _: AppBundlePaths, name: []const u8) ![]const u8 {
    const project = try configuredRustProject(config.root);
    const path = if (std.mem.startsWith(u8, project.manifest, "./")) project.manifest[2..] else project.manifest;
    try validateSafeRelativeOutputPath(path);
    const manifest = try absoluteProjectPath(ctx, path);
    const canonical = std.Io.Dir.cwd().realPathFileAlloc(ctx.io, manifest, ctx.allocator) catch return error.RustManifestNotFound;
    if (!projectPathContains(ctx.project_root, canonical)) return error.InvalidSidecarPath;
    return buildRustExecutable(ctx, config, platform_paths, .{ .manifest = manifest, .binary = project.binary }, name);
}

fn buildRustExecutable(ctx: *const Context, config: CommandContext, platform_paths: PlatformPaths, project: RustProject, helper: ?[]const u8) ![]const u8 {
    const leased_rust_toolchain = try resolveBuildToolchain(ctx, config.root, platform_paths, .rust);
    defer leased_rust_toolchain.close(ctx.io);
    const rust_toolchain = leased_rust_toolchain.resolution;
    const cargo_binary = try toolchain_store.rustCargoBinary(ctx.allocator, rust_toolchain);

    // A standalone helper need not link the desktop SDK.
    const sdk_manifest = if (helper == null) blk: {
        const projection = platform_paths.projection orelse return error.ElectrobunDevkitNotProjected;
        if (!pathExists(ctx.io, projection.rust_manifest)) return error.RustSdkManifestNotFound;
        break :blk projection.rust_manifest;
    } else null;

    if (!pathExists(ctx.io, project.manifest)) return error.RustManifestNotFound;

    // Packaging recreates build_root on every build. Keep Cargo's dependency
    // artifacts in project state, as we do for Zig's compiler cache. Cargo
    // separates target triples/profiles and invalidates changed inputs itself.
    // Avoid redundant path components: MSVC's linker still has MAX_PATH limits.
    const cache = try openProjectRustCache(ctx, helper);
    defer cache.directory.close(ctx.io);
    const cargo_target_dir = cache.path;

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.allocator);
    try appendRustCargoBuildArgs(
        ctx.allocator,
        &argv,
        cargo_binary,
        project.manifest,
        rustCargoProfile(config.build_env),
        project.binary,
    );

    var env_map = std.process.Environ.Map.init(ctx.allocator);
    defer env_map.deinit();
    try inheritCurrentEnvironmentFromContext(ctx, &env_map);
    try env_map.put("CARGO_TARGET_DIR", cargo_target_dir);
    try pinRustCompilerEnvironment(&env_map, rust_toolchain.binary);
    if (rust_toolchain.root) |toolchain_root| {
        const toolchain_bin = try std.fs.path.join(ctx.allocator, &.{ toolchain_root, "bin" });
        const path_key = if (builtin.os.tag == .windows) "Path" else "PATH";
        const existing_path = env_map.get(path_key) orelse env_map.get("PATH") orelse "";
        const rust_path = if (existing_path.len == 0)
            toolchain_bin
        else
            try std.fmt.allocPrint(
                ctx.allocator,
                "{s}{c}{s}",
                .{ toolchain_bin, std.fs.path.delimiter, existing_path },
            );
        try env_map.put(path_key, rust_path);
    }
    if (builtin.os.tag == .macos) try env_map.put("MACOSX_DEPLOYMENT_TARGET", "14.0");

    if (sdk_manifest) |expected| {
        try validateRustSdkDependency(ctx, cargo_binary, project.manifest, expected, &env_map);
    }

    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = argv.items,
        .cwd = .{ .path = ctx.project_root },
        .environ_map = &env_map,
        .create_no_window = true,
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);

    if (termExitCode(result.term) != 0) {
        if (result.stdout.len > 0) ctx.writeStdout("{s}", .{result.stdout});
        if (result.stderr.len > 0) ctx.writeStderr("{s}", .{result.stderr});
        return error.RustBuildFailed;
    }

    const rust_out_bin = try std.fs.path.join(ctx.allocator, &.{
        cargo_target_dir,
        rustTargetName(),
        rustCargoOutputProfile(config.build_env),
        try rustBinaryFileName(ctx.allocator, project.binary),
    });
    if (!pathExists(ctx.io, rust_out_bin)) return error.RustMainBinaryNotFound;
    return rust_out_bin;
}

fn buildGoMainExecutable(ctx: *const Context, config: CommandContext, platform_paths: PlatformPaths, bundle: AppBundlePaths) ![]const u8 {
    const projection = platform_paths.projection orelse return error.ElectrobunDevkitNotProjected;
    const main_package = try validateGoProject(
        ctx.io,
        ctx.allocator,
        ctx.project_root,
        config.root,
        projection.go_root,
        projection.go_manifest,
        projection.go_module,
    );
    const temp_build_dir = try std.fs.path.join(ctx.allocator, &.{ bundle.build_root, ".electrobun-go-main", try std.fmt.allocPrint(ctx.allocator, "{s}-{s}", .{ osName(), ctx.target.archName() }) });
    try recreateDirWithin(ctx, bundle.build_root, temp_build_dir);
    const output = try std.fs.path.join(ctx.allocator, &.{ temp_build_dir, executableFileName("main") });
    return buildGoExecutable(ctx, config, platform_paths, main_package, output, projection.go_root);
}

// A helper is a standalone Go module. The dispatcher supplies an isolated
// per-name build directory and a project root relative to the app project.
// No app SDK dependency, launcher, or application lifecycle is injected.
fn buildGoSidecar(ctx: *const Context, config: CommandContext, platform_paths: PlatformPaths, bundle: AppBundlePaths, name: []const u8) ![]const u8 {
    const package = try validateGoModulePackage(ctx.io, ctx.allocator, ctx.project_root, config.root);
    const file = if (builtin.os.tag == .windows) try std.mem.concat(ctx.allocator, u8, &.{ name, ".exe" }) else name;
    const output = try safeOutputJoin(ctx, bundle.build_root, file);
    return buildGoExecutable(ctx, config, platform_paths, package, output, null);
}

fn buildGoExecutable(
    ctx: *const Context,
    config: CommandContext,
    platform_paths: PlatformPaths,
    package: []const u8,
    output: []const u8,
    sdk_root: ?[]const u8,
) ![]const u8 {
    const leased_go_toolchain = try resolveBuildToolchain(ctx, config.root, platform_paths, .go);
    defer leased_go_toolchain.close(ctx.io);
    var leased_zig_toolchain: ?toolchain_store.LeasedResolution = null;
    defer if (leased_zig_toolchain) |leased| leased.close(ctx.io);
    if (builtin.os.tag == .windows) {
        leased_zig_toolchain = try resolveBuildToolchain(ctx, config.root, platform_paths, .zig);
    }
    return runGoBuild(ctx, config.build_env, package, output, sdk_root, leased_go_toolchain.resolution, if (leased_zig_toolchain) |leased| leased.resolution.binary else null);
}

fn runGoBuild(
    ctx: *const Context,
    build_env: BuildEnvironment,
    main_package: []const u8,
    go_out_bin: []const u8,
    sdk_root: ?[]const u8,
    go_toolchain: toolchain_store.Resolution,
    zig_binary: ?[]const u8,
) ![]const u8 {
    const go_binary = go_toolchain.binary;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.allocator);
    try appendGoBuildArguments(ctx.allocator, &argv, go_binary, go_out_bin, main_package, build_env);

    var env_map = std.process.Environ.Map.init(ctx.allocator);
    defer env_map.deinit();
    try inheritCurrentEnvironmentFromContext(ctx, &env_map);
    try configureGoBuildEnvironment(
        ctx.allocator,
        &env_map,
        hostGoBuildTarget(),
        go_toolchain.root,
        zig_binary,
    );
    if (sdk_root) |sdk| try validateGoSdkDependency(ctx, go_binary, &env_map, sdk);

    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = argv.items,
        .cwd = .{ .path = ctx.project_root },
        .environ_map = &env_map,
        .create_no_window = true,
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);

    if (termExitCode(result.term) != 0) {
        if (result.stdout.len > 0) ctx.writeStdout("{s}", .{result.stdout});
        if (result.stderr.len > 0) ctx.writeStderr("{s}", .{result.stderr});
        return error.GoBuildFailed;
    }

    if (!pathExists(ctx.io, go_out_bin)) return error.GoMainBinaryNotFound;
    return go_out_bin;
}

const GoBuildTarget = struct {
    os: enum { darwin, linux, windows },
    arch: enum { arm64, amd64 },
};

fn hostGoBuildTarget() GoBuildTarget {
    return .{
        .os = switch (builtin.os.tag) {
            .windows => .windows,
            .macos => .darwin,
            else => .linux,
        },
        .arch = if (builtin.cpu.arch == .aarch64) .arm64 else .amd64,
    };
}

fn configuredGoPackage(root: std.json.Value) ![]const u8 {
    const build = getObjectField(root, "build") orelse return error.InvalidConfig;
    const go_value = build.get("go") orelse return "./src/go";
    if (go_value != .object) return error.InvalidGoPackage;
    const package_value = go_value.object.get("package") orelse return "./src/go";
    if (package_value != .string) return error.InvalidGoPackage;
    const package = package_value.string;
    try validateGoPackage(package);
    return package;
}

fn validateGoPackage(package: []const u8) !void {
    if (std.mem.eql(u8, package, ".")) return;
    if (!std.mem.startsWith(u8, package, "./") or package.len == 2 or
        std.mem.indexOfScalar(u8, package, '\\') != null)
    {
        return error.InvalidGoPackage;
    }
    var segments = std.mem.splitScalar(u8, package[2..], '/');
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or
            std.mem.eql(u8, segment, "..") or std.mem.eql(u8, segment, "..."))
        {
            return error.InvalidGoPackage;
        }
    }
}

fn absoluteGoPackagePath(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    package: []const u8,
) ![]const u8 {
    try validateGoPackage(package);
    if (std.mem.eql(u8, package, ".")) return project_root;
    return std.fs.path.join(allocator, &.{ project_root, package[2..] });
}

fn validateGoProject(
    io: std.Io,
    allocator: std.mem.Allocator,
    project_root: []const u8,
    root: std.json.Value,
    sdk_root: []const u8,
    sdk_manifest: []const u8,
    sdk_module: []const u8,
) ![]const u8 {
    if (!pathExists(io, sdk_root) or !pathExists(io, sdk_manifest) or
        !std.mem.eql(u8, sdk_module, "electrobun"))
    {
        return error.GoSdkNotFound;
    }
    return validateGoModulePackage(io, allocator, project_root, root);
}

fn validateGoModulePackage(
    io: std.Io,
    allocator: std.mem.Allocator,
    project_root: []const u8,
    root: std.json.Value,
) ![]const u8 {
    const project_manifest = try std.fs.path.join(allocator, &.{ project_root, "go.mod" });
    if (!pathExists(io, project_manifest)) return error.GoModuleNotFound;

    const main_package = try configuredGoPackage(root);
    const main_package_dir = try absoluteGoPackagePath(allocator, project_root, main_package);
    const package_stat = std.Io.Dir.cwd().statFile(io, main_package_dir, .{}) catch
        return error.GoMainPackageNotFound;
    if (package_stat.kind != .directory) return error.GoMainPackageNotFound;
    return main_package;
}

fn appendGoBuildArguments(
    allocator: std.mem.Allocator,
    argv: *std.ArrayList([]const u8),
    go_binary: []const u8,
    output: []const u8,
    package: []const u8,
    build_env: BuildEnvironment,
) !void {
    try validateGoPackage(package);
    try argv.appendSlice(allocator, &.{
        go_binary,
        "build",
        "-mod=readonly",
        "-trimpath",
        "-buildvcs=false",
        "-o",
        output,
    });
    if (build_env != .dev) try argv.append(allocator, "-ldflags=-s -w");
    try argv.append(allocator, package);
}

fn quotedGoCompilerCommand(
    allocator: std.mem.Allocator,
    executable: []const u8,
    subcommand: []const u8,
) ![]const u8 {
    if (executable.len == 0 or std.mem.indexOfAny(u8, executable, "\"\r\n") != null) {
        return error.InvalidGoCompilerPath;
    }
    return std.fmt.allocPrint(allocator, "\"{s}\" {s}", .{ executable, subcommand });
}

fn configureGoBuildEnvironment(
    allocator: std.mem.Allocator,
    environment: *std.process.Environ.Map,
    target: GoBuildTarget,
    go_root: ?[]const u8,
    zig_binary: ?[]const u8,
) !void {
    const scrubbed = [_][]const u8{
        "GO111MODULE",  "GOPATH",       "GOROOT",     "GOFLAGS",                  "GOEXPERIMENT",
        "GOAMD64",      "GOARM64",      "GO386",      "GOARM",                    "GOMIPS",
        "GOMIPS64",     "GOPPC64",      "GORISCV64",  "GOWASM",                   "CGO_CFLAGS",
        "CGO_CPPFLAGS", "CGO_CXXFLAGS", "CGO_FFLAGS", "CGO_LDFLAGS",              "CC",
        "CXX",          "AR",           "PKG_CONFIG", "MACOSX_DEPLOYMENT_TARGET",
    };
    for (scrubbed) |name| _ = environment.swapRemove(name);

    try environment.put("CGO_ENABLED", "1");
    try environment.put("GOENV", "off");
    try environment.put("GOWORK", "off");
    try environment.put("GOTOOLCHAIN", "local");
    try environment.put("GOOS", @tagName(target.os));
    try environment.put("GOARCH", @tagName(target.arch));
    switch (target.arch) {
        .arm64 => try environment.put("GOARM64", "v8.0"),
        .amd64 => try environment.put("GOAMD64", "v1"),
    }
    if (go_root) |root| try environment.put("GOROOT", root);

    switch (target.os) {
        .darwin => try environment.put("MACOSX_DEPLOYMENT_TARGET", "14.0"),
        .linux => {},
        .windows => {
            const zig = zig_binary orelse return error.WindowsCgoCompilerNotFound;
            const cc = try quotedGoCompilerCommand(allocator, zig, if (target.arch == .arm64) "cc -target aarch64-windows-gnu" else "cc -target x86_64-windows-gnu");
            defer allocator.free(cc);
            const cxx = try quotedGoCompilerCommand(allocator, zig, if (target.arch == .arm64) "c++ -target aarch64-windows-gnu" else "c++ -target x86_64-windows-gnu");
            defer allocator.free(cxx);
            try environment.put("CC", cc);
            try environment.put("CXX", cxx);
        },
    }
}

fn validateGoSdkDependency(
    ctx: *const Context,
    go_binary: []const u8,
    environment: *const std.process.Environ.Map,
    expected_sdk_root: []const u8,
) !void {
    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = &.{ go_binary, "mod", "edit", "-json" },
        .cwd = .{ .path = ctx.project_root },
        .environ_map = environment,
        .create_no_window = true,
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);
    if (termExitCode(result.term) != 0) {
        if (result.stderr.len > 0) ctx.writeStderr("{s}", .{result.stderr});
        return error.InvalidGoModule;
    }
    try validateGoSdkDependencyJson(
        ctx.io,
        ctx.allocator,
        ctx.project_root,
        expected_sdk_root,
        result.stdout,
    );
}

fn validateGoSdkDependencyJson(
    io: std.Io,
    allocator: std.mem.Allocator,
    project_root: []const u8,
    expected_sdk_root: []const u8,
    source: []const u8,
) !void {
    const document = std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        source,
        .{ .duplicate_field_behavior = .@"error" },
    ) catch return error.InvalidGoModule;
    if (document != .object) return error.InvalidGoModule;

    const required_version = blk: {
        const requirements = document.object.get("Require") orelse
            return error.ElectrobunGoSdkDependencyNotFound;
        if (requirements == .null) return error.ElectrobunGoSdkDependencyNotFound;
        if (requirements != .array) return error.InvalidGoModule;
        for (requirements.array.items) |requirement| {
            if (requirement != .object) return error.InvalidGoModule;
            const path = getStringFieldFromObject(requirement.object, "Path") orelse
                return error.InvalidGoModule;
            if (!std.mem.eql(u8, path, "electrobun")) continue;
            break :blk getStringFieldFromObject(requirement.object, "Version") orelse
                return error.InvalidGoModule;
        }
        return error.ElectrobunGoSdkDependencyNotFound;
    };

    const replacements = document.object.get("Replace") orelse
        return error.ElectrobunGoSdkReplacementNotFound;
    if (replacements == .null) return error.ElectrobunGoSdkReplacementNotFound;
    if (replacements != .array) return error.InvalidGoModule;
    var replacement_path: ?[]const u8 = null;
    for (replacements.array.items) |replacement| {
        if (replacement != .object) return error.InvalidGoModule;
        const old = getObjectFieldFromObject(replacement.object, "Old") orelse
            return error.InvalidGoModule;
        const old_path = getStringFieldFromObject(old, "Path") orelse
            return error.InvalidGoModule;
        if (!std.mem.eql(u8, old_path, "electrobun")) continue;
        if (getStringFieldFromObject(old, "Version")) |old_version| {
            if (old_version.len > 0 and !std.mem.eql(u8, old_version, required_version)) continue;
        }

        const new = getObjectFieldFromObject(replacement.object, "New") orelse
            return error.InvalidGoModule;
        if (getStringFieldFromObject(new, "Version")) |new_version| {
            if (new_version.len > 0) return error.ElectrobunGoSdkReplacementNotLocal;
        }
        replacement_path = getStringFieldFromObject(new, "Path") orelse
            return error.InvalidGoModule;
        break;
    }
    const configured_path = replacement_path orelse
        return error.ElectrobunGoSdkReplacementNotFound;
    const candidate = if (std.fs.path.isAbsolute(configured_path))
        configured_path
    else
        try std.fs.path.resolve(allocator, &.{ project_root, configured_path });
    const actual = std.Io.Dir.cwd().realPathFileAlloc(io, candidate, allocator) catch
        return error.ElectrobunGoSdkReplacementNotFound;
    const expected = std.Io.Dir.cwd().realPathFileAlloc(io, expected_sdk_root, allocator) catch
        return error.GoSdkNotFound;
    const matches = if (builtin.os.tag == .windows)
        std.ascii.eqlIgnoreCase(actual, expected)
    else
        std.mem.eql(u8, actual, expected);
    if (!matches) return error.ElectrobunGoSdkReplacementMismatch;
}

test "Go sidecar selects its own module, package and toolchain without the app SDK" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const json = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"build":{"mainProcess":"go","go":{"package":"./cmd/worker","version":"1.26.10"}}}
    , .{});
    try std.testing.expectEqualStrings("1.26.10", try configuredToolchainVersion(json, .go, "1.25.0"));
    try tmp.dir.writeFile(io, .{ .sub_path = "go.mod", .data = "module app\n" });
    try tmp.dir.createDirPath(io, "Worker 名");
    const root = try tmp.dir.realPathFileAlloc(io, "Worker 名", a);
    try std.testing.expectError(error.GoModuleNotFound, validateGoModulePackage(io, a, root, json));
    try tmp.dir.writeFile(io, .{ .sub_path = "Worker 名/go.mod", .data = "module example.org/worker\ngo 1.24\n" });
    try std.testing.expectError(error.GoMainPackageNotFound, validateGoModulePackage(io, a, root, json));
    try tmp.dir.createDirPath(io, "Worker 名/cmd/worker");
    const package = try validateGoModulePackage(io, a, root, json);
    try std.testing.expectEqualStrings("./cmd/worker", package);
    try std.testing.expectError(error.InvalidGoPackage, absoluteGoPackagePath(a, root, "./../app"));

    // Opt into the real build with HUTCH_TEST_GO=/absolute/path/to/go.
    // The fixture has no network dependencies or projected Electrobun SDK.
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    const go = env.get("HUTCH_TEST_GO") orelse return;
    const zig = env.get("HUTCH_TEST_ZIG");
    const ctx = Context{ .init = undefined, .io = io, .allocator = a, .environ_map = &env, .self_exe_path = "", .project_root = root };
    try tmp.dir.writeFile(io, .{ .sub_path = "Worker 名/cmd/worker/main.go", .data =
        \\package main
        \\import ("fmt"; "os")
        \\func main() { fmt.Print(os.Args[1]) }
    });
    const file = executableFileName("indexer");
    const output = try std.fs.path.join(a, &.{ root, file });
    _ = try runGoBuild(&ctx, .stable, package, output, null, .{ .binary = go, .root = null, .version = "1.26.10", .system = true }, zig);
    const raw = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.fmt.allocPrint(a,
        \\{{"indexer":{{"root":"Worker 名","binary":"{s}"}}}}
    , .{file}), .{});
    const plans = try sidecars.resolve(a, .native(), raw);
    _ = try sidecars.stage(a, io, .native(), tmp.dir, tmp.dir, plans);
    const staged = try tmp.dir.realPathFileAlloc(io, try std.fs.path.join(a, &.{ "sidecars", "indexer", file }), a);
    const result = try std.process.run(a, io, .{ .argv = &.{ staged, "headless 子" }, .create_no_window = true });
    try std.testing.expectEqual(0, termExitCode(result.term));
    try std.testing.expectEqualStrings("headless 子", result.stdout);
}

test "Go v2 build arguments use the project module package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const default_config = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        "{\"build\":{}}",
        .{},
    );
    try std.testing.expectEqualStrings("./src/go", try configuredGoPackage(default_config));
    const invalid_config = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        "{\"build\":{\"go\":{\"package\":42}}}",
        .{},
    );
    try std.testing.expectError(error.InvalidGoPackage, configuredGoPackage(invalid_config));

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);
    try appendGoBuildArguments(
        std.testing.allocator,
        &argv,
        "/toolchains/go/bin/go",
        "/project/build/main",
        "./src/go",
        .stable,
    );
    const expected = [_][]const u8{
        "/toolchains/go/bin/go",
        "build",
        "-mod=readonly",
        "-trimpath",
        "-buildvcs=false",
        "-o",
        "/project/build/main",
        "-ldflags=-s -w",
        "./src/go",
    };
    try std.testing.expectEqual(expected.len, argv.items.len);
    for (expected, argv.items) |want, actual| {
        try std.testing.expectEqualStrings(want, actual);
    }

    for ([_][]const u8{ "src/go", "./", "./../outside", "./cmd/...", "/absolute" }) |invalid| {
        try std.testing.expectError(error.InvalidGoPackage, validateGoPackage(invalid));
    }
}

test "Go v2 build environment is deterministic and keeps system GOROOT implicit" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("PATH", "/usr/bin");
    try environment.put("GOROOT", "/stale/go");
    try environment.put("GOPATH", "/stale/gopath");
    try environment.put("GO111MODULE", "off");
    try environment.put("GOFLAGS", "-tags=machine-specific");
    try environment.put("CGO_CFLAGS", "-march=native");
    try configureGoBuildEnvironment(
        std.testing.allocator,
        &environment,
        .{ .os = .darwin, .arch = .arm64 },
        null,
        null,
    );

    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);
    try std.testing.expect(environment.get("GOROOT") == null);
    try std.testing.expect(environment.get("GOPATH") == null);
    try std.testing.expect(environment.get("GO111MODULE") == null);
    try std.testing.expect(environment.get("GOFLAGS") == null);
    try std.testing.expect(environment.get("CGO_CFLAGS") == null);
    try std.testing.expectEqualStrings("1", environment.get("CGO_ENABLED").?);
    try std.testing.expectEqualStrings("off", environment.get("GOENV").?);
    try std.testing.expectEqualStrings("off", environment.get("GOWORK").?);
    try std.testing.expectEqualStrings("local", environment.get("GOTOOLCHAIN").?);
    try std.testing.expectEqualStrings("darwin", environment.get("GOOS").?);
    try std.testing.expectEqualStrings("arm64", environment.get("GOARCH").?);
    try std.testing.expectEqualStrings("v8.0", environment.get("GOARM64").?);
    try std.testing.expectEqualStrings("14.0", environment.get("MACOSX_DEPLOYMENT_TARGET").?);
}

test "Go v2 Windows cgo compiler command quotes cached Zig paths" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try configureGoBuildEnvironment(
        std.testing.allocator,
        &environment,
        .{ .os = .windows, .arch = .amd64 },
        "C:\\Dash Cache\\go",
        "C:\\Dash Cache\\zig\\zig.exe",
    );

    try std.testing.expectEqualStrings("windows", environment.get("GOOS").?);
    try std.testing.expectEqualStrings("amd64", environment.get("GOARCH").?);
    try std.testing.expectEqualStrings("v1", environment.get("GOAMD64").?);
    try std.testing.expectEqualStrings("C:\\Dash Cache\\go", environment.get("GOROOT").?);
    try std.testing.expectEqualStrings(
        "\"C:\\Dash Cache\\zig\\zig.exe\" cc -target x86_64-windows-gnu",
        environment.get("CC").?,
    );
    try std.testing.expectEqualStrings(
        "\"C:\\Dash Cache\\zig\\zig.exe\" c++ -target x86_64-windows-gnu",
        environment.get("CXX").?,
    );
    try std.testing.expectError(
        error.InvalidGoCompilerPath,
        quotedGoCompilerCommand(std.testing.allocator, "C:\\bad\"path\\zig.exe", "cc"),
    );
}

test "Go v2 Windows ARM64 uses the target architecture with an emulated Zig compiler" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try configureGoBuildEnvironment(
        std.testing.allocator,
        &environment,
        .{ .os = .windows, .arch = .arm64 },
        null,
        "C:\\tools\\zig.exe",
    );
    try std.testing.expectEqualStrings("arm64", environment.get("GOARCH").?);
    try std.testing.expectEqualStrings("v8.0", environment.get("GOARM64").?);
    try std.testing.expect(environment.get("GOAMD64") == null);
    try std.testing.expectEqualStrings("\"C:\\tools\\zig.exe\" cc -target aarch64-windows-gnu", environment.get("CC").?);
    try std.testing.expectEqualStrings("\"C:\\tools\\zig.exe\" c++ -target aarch64-windows-gnu", environment.get("CXX").?);
}

test "Go v2 requires the project module to replace the selected SDK" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/.hutch/devkit/go-sdk");
    try tmp.dir.createDirPath(io, "project/wrong-sdk");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "project" });
    const project_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const sdk_root = try std.fs.path.join(allocator, &.{ project_root, ".hutch", "devkit", "go-sdk" });

    const valid =
        \\{
        \\  "Require": [{"Path":"electrobun","Version":"v0.0.0"}],
        \\  "Replace": [{
        \\    "Old":{"Path":"electrobun"},
        \\    "New":{"Path":"./.hutch/devkit/go-sdk"}
        \\  }]
        \\}
    ;
    try validateGoSdkDependencyJson(io, allocator, project_root, sdk_root, valid);

    const wrong =
        \\{
        \\  "Require": [{"Path":"electrobun","Version":"v0.0.0"}],
        \\  "Replace": [{
        \\    "Old":{"Path":"electrobun"},
        \\    "New":{"Path":"./wrong-sdk"}
        \\  }]
        \\}
    ;
    try std.testing.expectError(
        error.ElectrobunGoSdkReplacementMismatch,
        validateGoSdkDependencyJson(io, allocator, project_root, sdk_root, wrong),
    );

    try std.testing.expectError(
        error.ElectrobunGoSdkReplacementNotFound,
        validateGoSdkDependencyJson(
            io,
            allocator,
            project_root,
            sdk_root,
            "{\"Require\":[{\"Path\":\"electrobun\",\"Version\":\"v0.0.0\"}],\"Replace\":null}",
        ),
    );
    try std.testing.expectError(
        error.ElectrobunGoSdkDependencyNotFound,
        validateGoSdkDependencyJson(
            io,
            allocator,
            project_root,
            sdk_root,
            "{\"Require\":null,\"Replace\":null}",
        ),
    );
}

test "Go v2 project validation requires owned modules and a package directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/src/go");
    try tmp.dir.createDirPath(io, "project/.hutch/devkit/go-sdk");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/go.mod", .data = "module app\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "project/.hutch/devkit/go-sdk/go.mod", .data = "module electrobun\n" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "project" });
    const project_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const sdk_root = try std.fs.path.join(allocator, &.{ project_root, ".hutch", "devkit", "go-sdk" });
    const sdk_manifest = try std.fs.path.join(allocator, &.{ sdk_root, "go.mod" });
    const project_manifest = try std.fs.path.join(allocator, &.{ project_root, "go.mod" });
    const root = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        "{\"build\":{\"go\":{\"package\":\"./src/go\"}}}",
        .{},
    );
    try std.testing.expectEqualStrings(
        "./src/go",
        try validateGoProject(io, allocator, project_root, root, sdk_root, sdk_manifest, "electrobun"),
    );
    try std.Io.Dir.cwd().deleteFile(io, project_manifest);
    try std.testing.expectError(
        error.GoModuleNotFound,
        validateGoProject(io, allocator, project_root, root, sdk_root, sdk_manifest, "electrobun"),
    );
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = project_manifest, .data = "module app\n" });
    try std.Io.Dir.cwd().deleteFile(io, sdk_manifest);
    try std.testing.expectError(
        error.GoSdkNotFound,
        validateGoProject(io, allocator, project_root, root, sdk_root, sdk_manifest, "electrobun"),
    );
}

fn buildOdinMainExecutable(ctx: *const Context, config: CommandContext, platform_paths: PlatformPaths, bundle: AppBundlePaths) ![]const u8 {
    return buildOdinExecutable(ctx, config, platform_paths, bundle, .main);
}

fn buildOdinSidecar(ctx: *const Context, config: CommandContext, platform_paths: PlatformPaths, bundle: AppBundlePaths, _: []const u8) ![]const u8 {
    if (!ctx.target.isNative()) return error.UnsupportedCrossArchitectureSidecar;
    return buildOdinExecutable(ctx, config, platform_paths, bundle, .sidecar);
}

const OdinBuildInput = struct { path: []const u8, single_file: bool };

fn odinBuildInput(ctx: *const Context, entrypoint: []const u8, role: NativeExecutableRole) !OdinBuildInput {
    // Keep the host's existing convention: compile the containing package.
    if (role == .main) {
        if (!pathExists(ctx.io, entrypoint)) return error.OdinEntrypointNotFound;
        return .{ .path = std.fs.path.dirname(entrypoint) orelse entrypoint, .single_file = false };
    }
    try ensureOutputTargetWithin(ctx, ctx.project_root, entrypoint);
    const stat = std.Io.Dir.cwd().statFile(ctx.io, entrypoint, .{ .follow_symlinks = false }) catch return error.OdinEntrypointNotFound;
    return switch (stat.kind) {
        .directory => .{ .path = entrypoint, .single_file = false },
        .file => if (std.mem.endsWith(u8, entrypoint, ".odin"))
            .{ .path = entrypoint, .single_file = true }
        else
            error.InvalidOdinEntrypoint,
        else => error.InvalidOdinEntrypoint,
    };
}

fn buildOdinExecutable(ctx: *const Context, config: CommandContext, platform_paths: PlatformPaths, bundle: AppBundlePaths, role: NativeExecutableRole) ![]const u8 {
    if (builtin.os.tag == .windows and builtin.cpu.arch == .aarch64) {
        ctx.writeStderr("hutch electrobun: Odin main processes are not supported on Windows ARM64\n", .{});
        return error.OdinWindowsArm64Unsupported;
    }
    const leased_odin_toolchain = try resolveBuildToolchain(ctx, config.root, platform_paths, .odin);
    defer leased_odin_toolchain.close(ctx.io);
    const odin_toolchain = leased_odin_toolchain.resolution;
    const odin_binary = odin_toolchain.binary;

    const input = try odinBuildInput(ctx, try resolveMainEntrypoint(ctx, config.root, .odin), role);

    const temp_build_dir = try std.fs.path.join(ctx.allocator, &.{ bundle.build_root, ".electrobun-odin-main", try std.fmt.allocPrint(ctx.allocator, "{s}-{s}", .{ osName(), ctx.target.archName() }) });
    try createOutputDirWithin(ctx, bundle.build_root, temp_build_dir);
    const odin_out_bin = try std.fs.path.join(ctx.allocator, &.{ temp_build_dir, executableFileName("main") });

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.allocator);
    try argv.appendSlice(ctx.allocator, &.{ odin_binary, "build", input.path });
    if (input.single_file) try argv.append(ctx.allocator, "-file");
    try argv.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "-out:{s}", .{odin_out_bin}));
    if (role == .main) {
        const devkit = platform_paths.devkit orelse return error.ElectrobunDevkitNotResolved;
        const projection = platform_paths.projection orelse return error.ElectrobunDevkitNotProjected;
        if (!pathExists(ctx.io, projection.odin_entrypoint)) return error.OdinSdkNotFound;
        try argv.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "-collection:{s}={s}", .{ devkit.sdks.odin.collection_name, projection.odin_collection }));
    }
    if (odinMainStackLinkerArg(builtin.os.tag)) |arg| {
        try argv.append(ctx.allocator, arg);
    }
    try argv.appendSlice(ctx.allocator, odinMainPlatformArguments(builtin.os.tag));
    if (config.build_env != .dev) {
        try argv.append(ctx.allocator, "-o:size");
    }

    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = argv.items,
        .cwd = .{ .path = ctx.project_root },
        .create_no_window = true,
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);

    if (termExitCode(result.term) != 0) {
        if (result.stdout.len > 0) ctx.writeStdout("{s}", .{result.stdout});
        if (result.stderr.len > 0) ctx.writeStderr("{s}", .{result.stderr});
        if (builtin.os.tag == .windows) {
            ctx.writeStderr("Odin on Windows requires link.exe from Visual Studio Build Tools.\n", .{});
        }
        return error.OdinBuildFailed;
    }

    if (!pathExists(ctx.io, odin_out_bin)) return error.OdinMainBinaryNotFound;
    return odin_out_bin;
}

fn odinMainStackLinkerArg(os_tag: std.Target.Os.Tag) ?[]const u8 {
    // link.exe's 1 MiB default is easy for a native Odin host with a large
    // dispatcher to exhaust. Reserving virtual address space is cheap on x64
    // and brings Windows in line with typical Unix main-thread stacks.
    return if (os_tag == .windows) "-extra-linker-flags:/STACK:8388608" else null;
}

fn odinMainPlatformArguments(os_tag: std.Target.Os.Tag) []const []const u8 {
    // Without an explicit deployment target Odin's linker can inherit the
    // build machine's SDK version. Keep shipped apps usable on macOS 14 and
    // avoid generating instructions specific to the CI runner's CPU.
    return if (os_tag == .macos)
        &.{ "-minimum-os-version:14.0", "-microarch:generic" }
    else
        &.{};
}

test "macOS Odin main arguments pin deployment and generic CPU compatibility" {
    const args = odinMainPlatformArguments(.macos);
    try std.testing.expectEqual(@as(usize, 2), args.len);
    try std.testing.expectEqualStrings("-minimum-os-version:14.0", args[0]);
    try std.testing.expectEqualStrings("-microarch:generic", args[1]);
    try std.testing.expectEqual(@as(usize, 0), odinMainPlatformArguments(.linux).len);
    try std.testing.expectEqual(@as(usize, 0), odinMainPlatformArguments(.windows).len);
}

test "Windows Odin main processes reserve an eight MiB stack" {
    try std.testing.expectEqualStrings(
        "-extra-linker-flags:/STACK:8388608",
        odinMainStackLinkerArg(.windows).?,
    );
    try std.testing.expect(odinMainStackLinkerArg(.linux) == null);
    try std.testing.expect(odinMainStackLinkerArg(.macos) == null);
}

fn copyBundledPreloadScripts(
    ctx: *const Context,
    bundle: AppBundlePaths,
    platform_paths: PlatformPaths,
) !void {
    try copyPath(
        ctx,
        platform_paths.preload_full_js,
        try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "preload-full.js" }),
    );
    try copyPath(
        ctx,
        platform_paths.preload_sandboxed_js,
        try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "preload-sandboxed.js" }),
    );
}

fn copyBundledUninstallManager(
    ctx: *const Context,
    bundle: AppBundlePaths,
    platform_paths: PlatformPaths,
) !void {
    try copyPath(
        ctx,
        platform_paths.extractor,
        try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, bundled_uninstall_manager_file_name }),
    );
}

// Both Hop runners include GPU UI. Only the full runner accepts scene submissions.
fn hopThunderEnabled(root: std.json.Value) !bool {
    const platform = platformBuildObject(root) orelse return true;
    const option = platform.get("bundleThunder") orelse return true;
    if (option != .bool) return error.InvalidBundleThunder;
    return option.bool;
}

// A Spark sidecar contains only a Wasm guest and a shared headless worker.
// The dispatcher's isolated staging directory belongs to this helper alone.
fn buildSparkSidecar(
    ctx: *const Context,
    config: CommandContext,
    platform_paths: PlatformPaths,
    bundle: AppBundlePaths,
    name: []const u8,
) !sidecars.Guest {
    const build = getObjectField(config.root, "build") orelse return error.InvalidConfig;
    const process = try getMainProcess(config.root);
    if (process != .spark and process != .hop) return error.InvalidMainProcess;
    // Legacy Hop helpers share Spark's headless defaults, including main.ts.
    const options = build.get(mainProcessName(process)) orelse std.json.Value{ .object = .empty };
    if (options != .object) return error.InvalidSparkSidecarOptions;
    for (options.object.keys()) |key| {
        if (std.mem.eql(u8, key, "entrypoint")) continue;
        if (std.mem.eql(u8, key, "optimize") and
            std.mem.eql(u8, getStringFieldFromObject(options.object, key) orelse "", "releaseSmall")) continue;
        ctx.writeStderr("hutch electrobun: Spark sidecar {s} only supports entrypoint and optimize=releaseSmall (invalid option: {s})\n", .{ name, key });
        return error.InvalidSparkSidecarOptions;
    }
    const entry = if (options.object.get("entrypoint")) |value| try sidecars.projectPath(value) else "main.ts";
    const source = try absoluteProjectPath(ctx, entry);
    try ensureOutputTargetWithin(ctx, ctx.project_root, source);
    if ((try std.Io.Dir.cwd().statFile(ctx.io, source, .{ .follow_symlinks = false })).kind != .file)
        return error.InvalidSidecarFile;
    const devkit = dirnameOrSelf(platform_paths.launcher);
    const worker = try std.fs.path.join(ctx.allocator, &.{ devkit, executableFileName("spark-worker") });
    if (!pathExists(ctx.io, worker)) {
        ctx.writeStderr("hutch electrobun: Spark sidecar {s} needs a target devkit with {s}\n", .{ name, worker });
        return error.MissingSparkWorker;
    }
    const output = try std.fs.path.join(ctx.allocator, &.{ bundle.build_root, "main.wasm" });
    try ensureOutputTargetWithin(ctx, bundle.build_root, output);
    const module = try compileHop(ctx, devkit, source, output);
    const wasm = try readHopModule(ctx, module);
    defer ctx.allocator.free(wasm);
    if (!outputPathsEqual(module, output)) {
        try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = output, .data = wasm });
    }
    return .{ .executable = worker, .entrypoint = output };
}

fn readHopModule(ctx: *const Context, module: []const u8) ![]u8 {
    const wasm = try std.Io.Dir.cwd().readFileAlloc(ctx.io, module, ctx.allocator, .limited(16 << 20));
    errdefer ctx.allocator.free(wasm);
    if (!std.mem.startsWith(u8, wasm, "\x00asm\x01\x00\x00\x00")) return error.InvalidHopModule;
    return wasm;
}

fn compileHop(ctx: *const Context, devkit: []const u8, source: []const u8, worker_output: ?[]const u8) ![]const u8 {
    if (std.mem.endsWith(u8, source, ".wasm")) return source;
    if (!std.mem.endsWith(u8, source, ".ts")) return error.InvalidHopEntrypoint;
    const compiler = try std.fs.path.join(ctx.allocator, &.{ devkit, "hop-compiler.mjs" });
    if (!pathExists(ctx.io, compiler)) {
        ctx.writeStderr("hutch electrobun: devkit has no Spark compiler at {s}\n", .{compiler});
        return error.MissingHopCompiler;
    }
    const output = worker_output orelse try std.fs.path.join(ctx.allocator, &.{ try ensureCliTempDir(ctx), "main.wasm" });
    const runtime = try resolveHelperRuntime(ctx);
    defer runtime.close(ctx.io);
    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = if (worker_output != null) &.{ runtime.executable, compiler, source, output, "--worker" } else &.{ runtime.executable, compiler, source, output },
        .cwd = .{ .path = ctx.project_root },
        .environ_map = ctx.environ_map,
        .create_no_window = true,
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);
    if (termExitCode(result.term) != 0) {
        ctx.writeStderr("{s}{s}", .{ result.stdout, result.stderr });
        return error.HopCompilationFailed;
    }
    return output;
}

test "Spark sidecars isolate modules and need no view, UI runner or project compiler for Wasm" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var ctx = Context{ .init = undefined, .io = io, .allocator = a, .environ_map = &env, .self_exe_path = "", .project_root = root };
    var paths: PlatformPaths = undefined;
    paths.launcher = try std.fs.path.join(a, &.{ root, "launcher" });
    var bundle: AppBundlePaths = undefined;
    try tmp.dir.createDirPath(io, "first");
    try tmp.dir.createDirPath(io, "second");
    bundle.build_root = try std.fs.path.join(a, &.{ root, "first" });
    const worker_name = executableFileName("spark-worker");
    const wasm = "\x00asm\x01\x00\x00\x00\x01\x05\x01\x60\x00\x01\x7f\x03\x02\x01\x00\x07\x07\x01\x03run\x00\x00\x0a\x06\x01\x04\x00\x41\x07\x0b";
    try tmp.dir.writeFile(io, .{ .sub_path = "first guest.wasm", .data = wasm });
    const parse = struct {
        fn parse(allocator: std.mem.Allocator, json: []const u8) !CommandContext {
            return .{ .raw_json = json, .build_env = .dev, .root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{}) };
        }
    }.parse;
    const config = try parse(a,
        \\{"build":{"mainProcess":"spark","spark":{"entrypoint":"first guest.wasm","optimize":"releaseSmall"}}}
    );
    try std.testing.expectError(error.MissingSparkWorker, buildSparkSidecar(&ctx, config, paths, bundle, "first"));
    try tmp.dir.writeFile(io, .{ .sub_path = worker_name, .data = "worker" });
    const first = try buildSparkSidecar(&ctx, config, paths, bundle, "first");
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ root, worker_name }), first.executable);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ root, "first", "main.wasm" }), first.entrypoint);
    try std.testing.expect(first.assets == null);

    bundle.build_root = try std.fs.path.join(a, &.{ root, "second" });
    const hop = try parse(a,
        \\{"build":{"mainProcess":"hop","hop":{"entrypoint":"second.wasm"}}}
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "second.wasm", .data = "invalid" });
    try std.testing.expectError(error.InvalidHopModule, buildSparkSidecar(&ctx, hop, paths, bundle, "second"));
    const another = wasm[0 .. wasm.len - 2] ++ "\x08\x0b";
    try tmp.dir.writeFile(io, .{ .sub_path = "second.wasm", .data = another });
    const second = try buildSparkSidecar(&ctx, hop, paths, bundle, "second");
    try std.testing.expectEqualStrings(first.executable, second.executable);
    try std.testing.expectEqualStrings(wasm, try readHopModule(&ctx, first.entrypoint));
    try std.testing.expectEqualStrings(another, try readHopModule(&ctx, second.entrypoint));

    const invalid = try parse(a,
        \\{"build":{"spark":{"entrypoint":"../outside.wasm"}}}
    );
    try std.testing.expectError(error.InvalidSidecarPath, buildSparkSidecar(&ctx, invalid, paths, bundle, "outside"));
    for ([_][]const u8{
        \\{"build":{"spark":{"managedUpdateControls":true}}}
        ,
        \\{"build":{"spark":{"view":"index.html"}}}
        ,
        \\{"build":{"spark":{"optimize":"releaseFast"}}}
    }) |json| {
        try std.testing.expectError(error.InvalidSparkSidecarOptions, buildSparkSidecar(&ctx, try parse(a, json), paths, bundle, "bad"));
    }

    if (builtin.os.tag != .windows) {
        // A shell fixture checks the exact argument vector passed to the
        // selected compiler, including the worker flag and private output.
        ctx.helper_runtime = .{ .kind = .bun, .executable = "/bin/sh", .root = null, .local = true };
        try tmp.dir.writeFile(io, .{ .sub_path = "main.ts", .data = "export function run(): i32 { return 7 }" });
        try tmp.dir.writeFile(io, .{ .sub_path = "hop-compiler.mjs", .data =
            \\[ "$#" = 3 ] && [ "$1" = "$PWD/main.ts" ] && [ "$2" = "$PWD/second/main.wasm" ] && [ "$3" = "--worker" ] || exit 1
            \\/bin/cp "first guest.wasm" "$2"
        });
        const source = try parse(a,
            \\{"build":{"mainProcess":"spark"}}
        );
        const compiled = try buildSparkSidecar(&ctx, source, paths, bundle, "second");
        try std.testing.expectEqualStrings(wasm, try readHopModule(&ctx, compiled.entrypoint));
    }
}

fn hasHopScene(html: []const u8) bool {
    var rest = html;
    while (std.mem.indexOfScalar(u8, rest, '<')) |start| {
        rest = rest[start + 1 ..];
        if (std.mem.startsWith(u8, rest, "!--")) {
            const end = std.mem.indexOf(u8, rest, "-->") orelse return false;
            rest = rest[end + 3 ..];
        } else if (std.mem.startsWith(u8, rest, "gpuview") and rest.len > 7 and
            (std.ascii.isWhitespace(rest[7]) or rest[7] == '>' or rest[7] == '/')) return true;
    }
    return false;
}

test "Hop source skips commented and unrelated scene tags" {
    try std.testing.expect(!hasHopScene("<!-- <gpuview/> --><gpuviewer></gpuviewer>"));
    try std.testing.expect(hasHopScene("<!-- <gpuview/> --> <gpuview id='scene'>"));
    try std.testing.expect(hasHopScene("<gpuview/>"));
}

const SparkOptimization = enum { releaseSmall, releaseFast };

fn sparkOptimization(root: std.json.Value, process: MainProcess) !SparkOptimization {
    const build = getObjectField(root, "build") orelse return .releaseSmall;
    const options = getObjectFieldFromObject(build, mainProcessName(process)) orelse return .releaseSmall;
    const mode = options.get("optimize") orelse return .releaseSmall;
    if (mode != .string) return error.InvalidSparkOptimization;
    return std.meta.stringToEnum(SparkOptimization, mode.string) orelse error.InvalidSparkOptimization;
}

fn sparkRunner(thunder: bool, optimize: SparkOptimization) []const u8 {
    return switch (optimize) {
        .releaseSmall => if (thunder) executableFileName("hop") else executableFileName("hop-ui"),
        .releaseFast => if (thunder) executableFileName("hop-fast") else executableFileName("hop-ui-fast"),
    };
}

fn sparkTreeshakeEnabled(root: std.json.Value) !bool {
    const build = getObjectField(root, "build") orelse return false;
    const spark = getObjectFieldFromObject(build, "spark") orelse return false;
    const setting = spark.get("treeshake") orelse return false;
    if (setting != .bool) return error.InvalidSparkTreeshake;
    if (setting.bool and try getMainProcess(root) != .spark) return error.TreeshakeRequiresSpark;
    return setting.bool;
}

// Only the scene runner drops desktop services. The UI runner keeps them.
fn sparkSceneConflict(config: CommandContext) !?[]const u8 {
    const root = config.root;
    const build = getObjectField(root, "build") orelse return error.InvalidConfig;
    if (config.helpers.len != 0) return "sidecars";
    if (getObjectField(root, "insights") != null) return "Insights";
    // Template opt-in alone cannot activate sparkManagedUpdateIdentity.
    // Preserve the full host whenever an actual release is configured.
    if (try distributionTarget(config) == null) {
        if (releaseManagedConfig(root) != null) return "managed release updates";
        if (getObjectField(root, "release")) |release| {
            const base_url = getStringFieldFromObject(release, "baseUrl") orelse "";
            if (base_url.len != 0 or release.contains("feedName") or release.contains("updateProxy")) return "release updates";
        }
    }
    if (bundleUsesCef(root) or bundleUsesWgpu(root) or getBoolFieldFromObject(build, "useAsar")) return "CEF, WGPU or ASAR";
    if (getObjectFieldFromObject(build, "views")) |views| {
        if (views.count() > 0) return "bundled webviews";
    }
    if (platformBuildObject(root)) |platform| {
        if (getBoolFieldFromObject(platform, "portableUpdateTools")) return "portable update tools";
    }
    if (getObjectField(root, "app")) |app| {
        if (app.contains("urlSchemes") or app.contains("fileAssociations")) return "launch associations";
    }
    return null;
}

const SparkRunnerChoice = struct { path: []const u8, compact: bool };

fn fullSparkFallback(ctx: *const Context, reason: []const u8) ?SparkRunnerChoice {
    ctx.writeStderr("hutch electrobun: Spark treeshake using the full runtime ({s})\n", .{reason});
    return null;
}

// The selected devkit owns the ABI and validates this exact guest and view.
// Exit 0 selects the compact scene host, 3 selects the UI host, 2 requests
// the full host. Any other exit is an analysis failure.
fn selectSparkRunner(
    ctx: *const Context,
    config: CommandContext,
    devkit: []const u8,
    optimize: SparkOptimization,
    module: []const u8,
    resources: []const u8,
) !?SparkRunnerChoice {
    // Explicit bundleThunder: false already selects hop-ui and validates the view.
    if (!try sparkTreeshakeEnabled(config.root) or !try hopThunderEnabled(config.root)) return null;
    const helper = try std.fs.path.join(ctx.allocator, &.{ devkit, "spark-treeshake.mjs" });
    if (!pathExists(ctx.io, helper)) return fullSparkFallback(ctx, "devkit lacks Spark treeshake support");
    const runtime = try resolveHelperRuntime(ctx);
    defer runtime.close(ctx.io);
    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = &.{ runtime.executable, helper, module, resources },
        .cwd = .{ .path = ctx.project_root },
        .environ_map = ctx.environ_map,
        .create_no_window = true,
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);
    switch (termExitCode(result.term)) {
        0, 3 => |code| {
            const compact = code == 0;
            if (compact) {
                if (try sparkSceneConflict(config)) |reason| return fullSparkFallback(ctx, reason);
            }
            const name = if (!compact)
                sparkRunner(false, optimize)
            else if (optimize == .releaseFast)
                executableFileName("spark-compact-fast")
            else
                executableFileName("spark-compact");
            const runner = try std.fs.path.join(ctx.allocator, &.{ devkit, name });
            if (!pathExists(ctx.io, runner)) return fullSparkFallback(ctx, "devkit lacks the selected Spark runner");
            ctx.writeStdout("Spark treeshake: {s}\n", .{name});
            return .{ .path = runner, .compact = compact };
        },
        2 => {
            const reason = std.mem.trim(u8, if (result.stderr.len > 0) result.stderr else result.stdout, " \t\r\n");
            return fullSparkFallback(ctx, if (reason.len != 0) reason else "incompatible Spark guest or resources");
        },
        else => {
            ctx.writeStderr("hutch electrobun: Spark treeshake analysis failed\n{s}{s}", .{ result.stdout, result.stderr });
            return error.SparkTreeshakeAnalysisFailed;
        },
    }
}

test "Spark treeshake is an explicit main-process option independent of AOT" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = struct {
        fn parse(allocator: std.mem.Allocator, text: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{});
        }
    }.parse;
    try std.testing.expect(!try sparkTreeshakeEnabled(try parse(a,
        \\{"build":{"spark":{"optimize":"releaseFast"}}}
    )));
    try std.testing.expect(!try sparkTreeshakeEnabled(try parse(a,
        \\{"build":{"spark":{"treeshake":false}}}
    )));
    try std.testing.expectError(error.InvalidSparkTreeshake, sparkTreeshakeEnabled(try parse(a,
        \\{"build":{"spark":{"treeshake":"true"}}}
    )));
    try std.testing.expectError(error.TreeshakeRequiresSpark, sparkTreeshakeEnabled(try parse(a,
        \\{"build":{"mainProcess":"rust","spark":{"treeshake":true}}}
    )));
    const Case = struct { json: []const u8, compact: bool = false };
    for ([_]Case{
        .{ .json =
        \\{"build":{"spark":{"treeshake":true},"views":{}},"release":{"baseUrl":""}}
        , .compact = true },
        .{ .json =
        \\{"build":{"spark":{"treeshake":true,"optimize":"releaseFast"}}}
        , .compact = true },
        .{ .json =
        \\{"build":{"spark":{"treeshake":true,"managedUpdateControls":true}}}
        , .compact = true },
        .{ .json =
        \\{"build":{"spark":{"treeshake":true,"managedUpdateControls":true}},"release":{"managed":{"appId":"app_test"}}}
        },
        .{ .json =
        \\{"build":{"spark":{"treeshake":true}},"release":{"feedName":"beta"}}
        },
        .{ .json =
        \\{"build":{"spark":{"treeshake":true}},"release":{"updateProxy":"http://127.0.0.1:8080"}}
        },
        .{ .json =
        \\{"build":{"spark":{"treeshake":true}},"insights":{"appId":"test"}}
        },
        .{ .json =
        \\{"build":{"spark":{"treeshake":true}},"release":{"managed":{"appId":"test"}}}
        },
        .{ .json =
        \\{"build":{"spark":{"treeshake":true}},"release":{"baseUrl":"https://example.test"}}
        },
        .{ .json =
        \\{"build":{"spark":{"treeshake":true},"views":{"index":{"entrypoint":"index.html"}}}}
        },
        .{ .json =
        \\{"build":{"spark":{"treeshake":true}},"app":{"urlSchemes":["demo"]}}
        },
        .{ .json =
        \\{"build":{"spark":{"treeshake":true},"mac":{"bundleCEF":true},"win":{"bundleCEF":true},"linux":{"bundleCEF":true}}}
        },
    }) |case| {
        const config = CommandContext{ .root = try parse(a, case.json), .raw_json = case.json, .build_env = .dev };
        try std.testing.expect(try sparkTreeshakeEnabled(config.root));
        try std.testing.expectEqual(case.compact, try sparkSceneConflict(config) == null);
        var sidecar = config;
        const helpers: [1]sidecars.Plan = undefined;
        sidecar.helpers = &helpers;
        try std.testing.expectEqualStrings("sidecars", (try sparkSceneConflict(sidecar)).?);
    }
}

fn sparkGuestLibrary(os: std.Target.Os.Tag) ![]const u8 {
    return switch (os) {
        .macos => "spark-guest.dylib",
        .windows => "spark-guest.dll",
        .linux => "spark-guest.so",
        else => error.UnsupportedElectrobunPlatform,
    };
}

const SparkPaths = struct { runner: []const u8, aot: ?[]const u8 = null };

fn sparkCompilerPaths(ctx: *const Context, root: std.json.Value, paths: PlatformPaths, optimize: SparkOptimization) !SparkPaths {
    const devkit = dirnameOrSelf(paths.launcher);
    const runner = try std.fs.path.join(ctx.allocator, &.{ devkit, sparkRunner(try hopThunderEnabled(root), optimize) });
    if (!pathExists(ctx.io, runner)) {
        ctx.writeStderr("hutch electrobun: target devkit has no Spark {s} runner at {s}\n", .{ @tagName(optimize), runner });
        return error.MissingHopRunner;
    }
    if (optimize == .releaseSmall) return .{ .runner = runner };
    const compiler = try std.fs.path.join(ctx.allocator, &.{ devkit, "spark-aot", "compile.mjs" });
    if (!pathExists(ctx.io, compiler)) {
        ctx.writeStderr("hutch electrobun: releaseFast requires a Spark AOT compiler at {s}\n", .{compiler});
        return error.MissingSparkAotCompiler;
    }
    return .{ .runner = runner, .aot = compiler };
}

fn compileSparkNative(ctx: *const Context, root: std.json.Value, paths: PlatformPaths, compiler: []const u8, module: []const u8, exec_dir: []const u8) !void {
    const target = try ctx.target.platformKey();
    const output = try std.fs.path.join(ctx.allocator, &.{ exec_dir, try sparkGuestLibrary(builtin.os.tag) });
    try ensureOutputTargetWithin(ctx, exec_dir, output);
    const zig = try resolveBuildToolchain(ctx, root, paths, .zig);
    defer zig.close(ctx.io);
    const runtime = try resolveHelperRuntime(ctx);
    defer runtime.close(ctx.io);
    var env = std.process.Environ.Map.init(ctx.allocator);
    defer env.deinit();
    try prepareZigBuildEnvironment(ctx, &env);
    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = &.{ runtime.executable, compiler, "--wasm", module, "--target", target, "--out", output, "--zig", zig.resolution.binary },
        .cwd = .{ .path = ctx.project_root },
        .environ_map = &env,
        .create_no_window = true,
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);
    if (termExitCode(result.term) != 0) {
        ctx.writeStderr("hutch electrobun: Spark releaseFast compilation failed for {s}\n{s}{s}", .{ target, result.stdout, result.stderr });
        return error.SparkAotCompilationFailed;
    }
    const stat = try std.Io.Dir.cwd().statFile(ctx.io, output, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.size == 0) return error.InvalidSparkAotOutput;
    // Seal the stripped library before sealing a dev app. Release signing
    // visits this Mach-O or PE with the rest of the executable directory.
    if (builtin.os.tag == .macos) {
        try runReleaseCommand(ctx, &.{ "/usr/bin/codesign", "--force", "--sign", "-", output }, ctx.project_root, null);
    }
}

fn packageHop(ctx: *const Context, config: CommandContext, paths: PlatformPaths, bundle: AppBundlePaths) !bool {
    const root = config.root;
    const devkit = dirnameOrSelf(paths.launcher);
    const thunder = try hopThunderEnabled(root);
    const process = try getMainProcess(root);
    const optimize = try sparkOptimization(root, process);
    const tools = try sparkCompilerPaths(ctx, root, paths, optimize);
    const source = try resolveMainEntrypoint(ctx, root, process);
    const module = try compileHop(ctx, devkit, source, null);
    const wasm = try readHopModule(ctx, module);
    defer ctx.allocator.free(wasm);
    const build = getObjectField(root, "build") orelse return error.InvalidConfig;
    const view = if (getObjectFieldFromObject(build, mainProcessName(process))) |hop| getStringFieldFromObject(hop, "view") else null;
    try copySparkResources(ctx, source, view, thunder, bundle.resources_dir);
    const selected = try selectSparkRunner(ctx, config, devkit, optimize, module, bundle.resources_dir);
    try copyPath(ctx, if (selected) |runner| runner.path else tools.runner, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, if (process == .spark) executableFileName("spark") else executableFileName("hop") }));
    if (tools.aot) |compiler| {
        try compileSparkNative(ctx, root, paths, compiler, module, bundle.exec_dir);
    } else {
        const output = try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "main.wasm" });
        try ensureOutputTargetWithin(ctx, bundle.resources_dir, output);
        try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = output, .data = wasm });
    }
    return selected != null and selected.?.compact;
}

fn copySparkResources(ctx: *const Context, source: []const u8, view: ?[]const u8, thunder: bool, resources_dir: []const u8) !void {
    for ([_][]const u8{ "view.html", "style.css", if (builtin.os.tag == .windows) "icon.ico" else "icon.png" }) |file| {
        const is_view = std.mem.eql(u8, file, "view.html");
        const input = if (is_view and view != null) try absoluteProjectPath(ctx, view.?) else try std.fs.path.join(ctx.allocator, &.{ dirnameOrSelf(source), file });
        // A webview-only or tray-only main process has no GPU UI document.
        // Keep explicit view paths mandatory so a typo still fails at build time.
        if (!(is_view and view != null)) {
            _ = std.Io.Dir.cwd().statFile(ctx.io, input, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
        }
        if (is_view and !thunder) {
            const html = try std.Io.Dir.cwd().readFileAlloc(ctx.io, input, ctx.allocator, .limited(16 << 20));
            if (hasHopScene(html)) {
                ctx.writeStderr("hutch electrobun: enable bundleThunder to use <gpuview> in {s}\n", .{input});
                return error.HopRequiresThunder;
            }
        }
        try copyPath(ctx, input, try std.fs.path.join(ctx.allocator, &.{ resources_dir, file }));
    }
}

fn buildSidecar(ctx: *const Context, plan: sidecars.Plan, build_env: BuildEnvironment, paths: PlatformPaths, bundle: AppBundlePaths, shared_bun: *?[]const u8) !sidecars.Artifact {
    const config = CommandContext{ .raw_json = "", .root = plan.config, .build_env = build_env };
    const output = try std.fs.path.join(ctx.allocator, &.{ try ensureCliTempDir(ctx), "sidecars", plan.name });
    try recreateDirWithin(ctx, ctx.project_root, output);
    var local = bundle;
    local.build_root = output;
    return switch (plan.runtime) {
        .binary => unreachable,
        .go => .{ .native = try buildGoSidecar(ctx, config, paths, local, plan.name) },
        .rust => .{ .native = try buildRustSidecar(ctx, config, paths, local, plan.name) },
        .zig => .{ .native = try buildZigSidecar(ctx, config, paths, local, plan.name) },
        .odin => .{ .native = try buildOdinSidecar(ctx, config, paths, local, plan.name) },
        .bun => .{ .guest = try buildBunSidecar(ctx, config, paths, local, plan.name, shared_bun) },
        .cottontail => .{ .guest = try buildCottontailSidecar(ctx, config, paths, local, plan.name) },
        .spark => .{ .guest = try buildSparkSidecar(ctx, config, paths, local, plan.name) },
    };
}

fn stageSidecars(ctx: *const Context, config: CommandContext, paths: PlatformPaths, bundle: AppBundlePaths, project: std.Io.Dir, resources: std.Io.Dir) !sidecars.Report {
    const plans = try ctx.allocator.dupe(sidecars.Plan, config.helpers);
    var cleanup: std.ArrayList(Context) = .empty;
    defer for (cleanup.items) |*job| cleanupCliTempDir(job);
    // The devkit pins one Bun per target. Sidecars cannot override that pin.
    // Keep the first private copy alive until all helpers have been staged.
    var shared_bun: ?[]const u8 = null;
    for (plans) |*plan| {
        if (plan.runtime == .binary) continue;
        const root = try sidecars.childDir(ctx.io, project, plan.root);
        defer root.close(ctx.io);
        var child = ctx.*;
        child.project_root = try root.realPathFileAlloc(ctx.io, ".", ctx.allocator);
        if (!std.mem.eql(u8, child.project_root, ctx.project_root)) try cleanup.append(ctx.allocator, child);
        plan.artifact = buildSidecar(&child, plan.*, config.build_env, paths, bundle, &shared_bun) catch |err| {
            ctx.writeStderr("hutch electrobun: sidecar {s} ({t}) failed: {t}\n", .{ plan.name, plan.runtime, err });
            return err;
        };
    }
    return sidecars.stage(ctx.allocator, ctx.io, ctx.target, project, resources, plans);
}

fn copySidecarSupervisor(ctx: *const Context, core: []const u8, exec_dir: []const u8) !u64 {
    const name = switch (builtin.os.tag) {
        .macos => "libElectrobunSidecars.dylib",
        .windows => "ElectrobunSidecars.dll",
        else => "libElectrobunSidecars.so",
    };
    const path = try std.fs.path.join(ctx.allocator, &.{ dirnameOrSelf(core), name });
    const stat = std.Io.Dir.cwd().statFile(ctx.io, path, .{ .follow_symlinks = false }) catch |err| {
        ctx.writeStderr("hutch electrobun: build.sidecars requires a devkit with {s} beside Core, missing {s} ({t})\n", .{ name, path, err });
        return error.SidecarSupervisorUnavailable;
    };
    if (stat.kind != .file or stat.size == 0) return error.InvalidSidecarSupervisorLibrary;
    try copyPath(ctx, path, try std.fs.path.join(ctx.allocator, &.{ exec_dir, name }));
    return stat.size;
}

fn buildBundledElectrobunApp(ctx: *const Context, config: CommandContext) !void {
    const platform_paths = try getPlatformPaths(ctx, config.root);
    const bundle = try appBundlePaths(ctx, config);
    const main_process = try getMainProcess(config.root);
    const bun_aot = try bunAotEnabled(config.root);

    try createOutputDirWithin(ctx, bundle.build_root, bundle.exec_dir);
    try createOutputDirWithin(ctx, bundle.build_root, bundle.resources_dir);
    try createOutputDirWithin(ctx, bundle.build_root, bundle.app_code_dir);
    if (bundle.frameworks_dir) |frameworks_dir| {
        try createOutputDirWithin(ctx, bundle.build_root, frameworks_dir);
    }

    if (builtin.os.tag == .macos) {
        try writeInfoPlist(ctx, config, bundle);
    }

    try launch_associations.write(ctx.allocator, ctx.io, builtin.os.tag, config.root, bundle.resources_dir);
    const external = try distributionTarget(config);
    // Stage the actual guest first so watch builds can promote or demote
    // the host on any edit, without compiling the same source twice.
    const compact = switch (main_process) {
        .spark, .hop => try packageHop(ctx, config, platform_paths, bundle),
        else => false,
    };
    // The dev channel never bootstraps an installed uninstaller or applies
    // updates. Retain the install manager for every direct distribution,
    // even when its update authority is external or disabled.
    const trim_dev = config.build_env == .dev and try sparkTreeshakeEnabled(config.root);
    if (external == null and !trim_dev) try copyBundledUninstallManager(ctx, bundle, platform_paths);
    const include_tools = if (external == .portable and builtin.os.tag == .windows) blk: {
        const setting = platformBuildObject(config.root).?.get("portableUpdateTools") orelse break :blk false;
        if (setting != .bool) return error.InvalidPortableUpdateTools;
        break :blk setting.bool;
    } else external == null and !trim_dev and std.mem.eql(u8, try releaseUpdateAuthority(config.root), "direct");
    try copyPath(ctx, platform_paths.launcher, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, launcherFileName() }));
    if (main_process == .bun and !bun_aot) {
        try copyBundledBun(ctx, config.root, platform_paths, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, bunBinaryFileName() }));
    }
    if (main_process == .cottontail) {
        const bundled = try resolveBundledCottontailBinary(ctx, config.build_env, platform_paths);
        defer if (bundled.lease) |lease| lease.close(ctx.io);
        try copyPath(ctx, bundled.executable, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, cottontailBinaryFileName() }));
    }
    if (!compact) {
        try copyPath(ctx, platform_paths.core_lib, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, std.fs.path.basename(platform_paths.core_lib) }));
        const native_wrapper_source = selectNativeWrapperPath(
            bundleUsesCef(config.root),
            platform_paths.native_wrapper,
            platform_paths.native_wrapper_cef,
        );
        try copyPath(ctx, native_wrapper_source, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, std.fs.path.basename(platform_paths.native_wrapper) }));
        try copyPath(ctx, platform_paths.libasar, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, std.fs.path.basename(platform_paths.libasar) }));
        if (include_tools and pathExists(ctx.io, platform_paths.bspatch)) {
            try copyPath(ctx, platform_paths.bspatch, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, std.fs.path.basename(platform_paths.bspatch) }));
        }
        if (include_tools and pathExists(ctx.io, platform_paths.zig_zstd)) {
            try copyPath(ctx, platform_paths.zig_zstd, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, std.fs.path.basename(platform_paths.zig_zstd) }));
        }
    }

    if (main_process == .bun) {
        try copyPath(ctx, platform_paths.main_js, try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "main.js" }));
    }
    if (main_process == .cottontail) {
        try buildCottontailLauncherScript(ctx, bundle);
    }
    if (!compact) try copyBundledPreloadScripts(ctx, bundle, platform_paths);

    if (main_process != .spark and main_process != .hop and bundleUsesWgpu(config.root) and pathExists(ctx.io, platform_paths.wgpu_lib)) {
        try copyPath(ctx, platform_paths.wgpu_lib, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, std.fs.path.basename(platform_paths.wgpu_lib) }));
        for (platform_paths.wgpu_auxiliary_libraries) |library| {
            try copyPath(ctx, library, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, std.fs.path.basename(library) }));
        }
    }

    if (bundleUsesCef(config.root)) {
        try copyBundledCef(ctx, bundle, platform_paths, main_process);
    }

    try writeBundledRuntimeMetadata(ctx, config, bundle, platform_paths);

    switch (main_process) {
        .bun => {
            const main_source = try resolveMainEntrypoint(ctx, config.root, .bun);
            const bun_dir = try std.fs.path.join(ctx.allocator, &.{ bundle.app_code_dir, "bun" });
            try createOutputDirWithin(ctx, bundle.app_code_dir, bun_dir);
            const main_output = try std.fs.path.join(ctx.allocator, &.{ bun_dir, "index.js" });
            try buildMainEntrypoint(ctx, config, platform_paths, .bun, main_source, main_output);
        },
        .spark, .hop => {}, // staged before shared runtime selection
        .zig => {
            const main_binary = try buildZigMainExecutable(ctx, config, platform_paths, bundle);
            try copyPath(ctx, main_binary, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, executableFileName("main") }));
        },
        .rust => {
            const main_binary = try buildRustMainExecutable(ctx, config, platform_paths, bundle);
            try copyPath(ctx, main_binary, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, executableFileName("main") }));
        },
        .go => {
            const main_binary = try buildGoMainExecutable(ctx, config, platform_paths, bundle);
            try copyPath(ctx, main_binary, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, executableFileName("main") }));
        },
        .odin => {
            const main_binary = try buildOdinMainExecutable(ctx, config, platform_paths, bundle);
            try copyPath(ctx, main_binary, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, executableFileName("main") }));
        },
        .cottontail => {
            const main_source = try resolveMainEntrypoint(ctx, config.root, .cottontail);
            const bun_dir = try std.fs.path.join(ctx.allocator, &.{ bundle.app_code_dir, "bun" });
            try createOutputDirWithin(ctx, bundle.app_code_dir, bun_dir);
            const main_output = try std.fs.path.join(ctx.allocator, &.{ bun_dir, "index.js" });
            try buildMainEntrypoint(ctx, config, platform_paths, .cottontail, main_source, main_output);
        },
    }

    if (main_process == .cottontail) {
        const main_output = try std.fs.path.join(ctx.allocator, &.{ bundle.app_code_dir, "bun", "index.js" });
        try installCottontailRuntimeCapabilities(ctx, config, platform_paths, bundle, main_output);
    }

    try buildViews(ctx, config, platform_paths, bundle.app_code_dir);
    try copyStaticAssets(ctx, config.root, bundle.app_code_dir);
    // Version resources describe the distributed application. Leave dev
    // runtime bytes alone so rebuilding does not rewrite the entire Bun PE.
    // AOT executables carry a Bun overlay and are emitted separately below.
    if (builtin.os.tag == .windows and config.build_env != .dev) {
        const name = try getAppName(ctx, config.root);
        const version = try getAppVersion(ctx, config.root);
        try windows_icon.stampVersion(ctx.io, ctx.allocator, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, launcherFileName() }), name, version);
        if (main_process == .bun and !bun_aot) {
            try windows_icon.stampVersion(ctx.io, ctx.allocator, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, bunBinaryFileName() }), name, version);
        }
    }
    // Let Bun embed the Windows icon while emitting the native executable.
    try installBundleAssets(ctx, config, bundle, !bun_aot);

    if (config.helpers.len != 0) {
        const supervisor_bytes = try copySidecarSupervisor(ctx, platform_paths.core_lib, bundle.exec_dir);
        const project = try std.Io.Dir.openDirAbsolute(ctx.io, ctx.project_root, .{});
        defer project.close(ctx.io);
        const resources = try std.Io.Dir.openDirAbsolute(ctx.io, bundle.resources_dir, .{ .follow_symlinks = false });
        defer resources.close(ctx.io);
        const report = stageSidecars(ctx, config, platform_paths, bundle, project, resources) catch |err| {
            ctx.writeStderr("hutch electrobun: could not stage build.sidecars for {s}-{s}: {t}\n", .{ ctx.target.osName(), ctx.target.archName(), err });
            return err;
        };
        for (config.helpers, report.helper_bytes) |helper, bytes| {
            ctx.writeStdout("sidecar {s}: {d} bytes\n", .{ helper.name, bytes });
        }
        ctx.writeStdout("sidecar supervisor: {d} bytes\n", .{supervisor_bytes});
        ctx.writeStdout("sidecars including supervisor and manifest (before signing): {d} bytes\n", .{report.total_bytes + supervisor_bytes});
        if (builtin.os.tag == .macos and config.build_env == .dev) {
            // The app seal treats Resources as data. It does not make an
            // unsigned worker executable on Apple Silicon.
            if (report.spark_worker) |worker| {
                const path = try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "sidecars", worker });
                defer ctx.allocator.free(path);
                try signUnsignedSparkFile(ctx, path);
            }
        }
    }

    if (builtin.os.tag == .macos and config.build_env == .dev and (main_process == .spark or main_process == .hop)) {
        try signSparkDevRuntime(ctx, bundle.exec_dir);
    }
    const carrot_dir = try buildCarrotOutput(ctx, config, bundle);
    if (carrot_dir) |dir| {
        var extra_env = std.process.Environ.Map.init(ctx.allocator);
        defer extra_env.deinit();
        try extra_env.put("ELECTROBUN_CARROT_DIR", dir);
        try runHook(ctx, config, "postBuild", &extra_env);
    } else {
        try runHook(ctx, config, "postBuild", null);
    }
    // Compile the final scripts (including hook edits) before signing, hashing
    // or archiving. The compiler belongs to the app, not Hutch's script host.
    if (bun_aot) try compileBundledBun(ctx, config, platform_paths, bundle);
}

fn copyBundledBun(ctx: *const Context, root: std.json.Value, paths: PlatformPaths, executable: []const u8) !void {
    const devkit = paths.devkit orelse return error.ElectrobunDevkitNotResolved;
    if (devkit.runtime.bun) |embedded| return copyPath(ctx, embedded, executable);
    const bun = try resolveBundledBunToolchain(ctx, root, paths);
    defer bun.close(ctx.io);
    try copyPath(ctx, bun.resolution.binary, executable);
}

fn compileBundledBun(ctx: *const Context, config: CommandContext, paths: PlatformPaths, bundle: AppBundlePaths) !void {
    const bun = try resolveBundledBunToolchain(ctx, config.root, paths);
    defer bun.close(ctx.io);
    try compileBunScripts(ctx, config.build_env, bun.resolution.binary, bundle);
}

fn compileBunScripts(ctx: *const Context, build_env: BuildEnvironment, compiler: []const u8, bundle: AppBundlePaths) !void {
    const cwd = std.Io.Dir.cwd();
    const executable = try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, bunBinaryFileName() });
    const bootstrap = "./main.js";
    const worker = "./app/bun/index.js";
    const inputs = [_][]const u8{
        try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, bootstrap }),
        try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, worker }),
    };
    // Recheck paths after postBuild. Don't overwrite a custom runtime left
    // by a hook, or remove an input when either pass of compilation fails.
    for (inputs) |input| try ensureOutputTargetWithin(ctx, ctx.project_root, input);
    try ensureOutputTargetWithin(ctx, ctx.project_root, executable);
    if (pathExists(ctx.io, executable)) return error.BunAotOutputConflict;

    // Explicit entry points keep the launcher's dynamically selected Worker
    // in the executable. Its embedded path is relative to Resources.
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.allocator);
    try argv.appendSlice(ctx.allocator, &.{
        compiler,  "build", "--compile", "--aot",    "--no-env-file", "--root", ".",
        bootstrap, worker,  "--outfile", executable,
    });
    if (build_env == .dev) try argv.append(ctx.allocator, "--development");
    if (builtin.os.tag == .windows) {
        const icon = try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "app.ico" });
        if (pathExists(ctx.io, icon)) try argv.append(ctx.allocator, "--windows-icon=./app.ico");
    }
    var environment = try config_runtime.environment(ctx.allocator, ctx.environ_map);
    defer environment.deinit();
    ctx.writeStdout("Compiling Bun main process and worker (experimental AOT)\n", .{});
    if (!try runReleaseCommandSuccess(ctx, argv.items, bundle.resources_dir, &environment) or !pathExists(ctx.io, executable)) {
        ctx.writeStderr("hutch electrobun: Bun AOT compilation failed. Resolve the compiler diagnostics or disable build.bun.aot.\n", .{});
        return error.BunAotCompilationFailed;
    }
    for (inputs) |input| try cwd.deleteFile(ctx.io, input);
}

// Run the helper's bundled module directly. Neither the app bootstrap nor
// its launcher, window setup, updates or process lock belong in the helper.
fn buildJavaScriptSidecarEntry(
    ctx: *const Context,
    config: CommandContext,
    paths: PlatformPaths,
    bundle: AppBundlePaths,
    name: []const u8,
    runtime: MainProcess,
) ![]const u8 {
    const source = try resolveMainEntrypoint(ctx, config.root, runtime);
    const dir = try std.fs.path.join(ctx.allocator, &.{ bundle.build_root, "entry" });
    try createOutputDirWithin(ctx, bundle.build_root, dir);
    const output = try std.fs.path.join(ctx.allocator, &.{ dir, "index.js" });
    try buildMainEntrypoint(ctx, config, paths, runtime, source, output);
    // The v1 guest contract stages exactly one module. Do not publish a
    // broken executable with missing chunks, linked maps or imported files.
    var directory = try std.Io.Dir.openDirAbsolute(ctx.io, dir, .{ .iterate = true });
    defer directory.close(ctx.io);
    var it = directory.iterate();
    while (try it.next(ctx.io)) |entry| {
        if (entry.kind == .file and std.mem.eql(u8, entry.name, "index.js")) continue;
        ctx.writeStderr("hutch electrobun: sidecar {s} emitted additional output {s}; bundle one file and use inline source maps\n", .{ name, entry.name });
        return error.UnsupportedSidecarOutput;
    }
    if (!pathExists(ctx.io, output)) return error.BuiltMainNotFound;
    return output;
}

fn buildBunSidecar(
    ctx: *const Context,
    config: CommandContext,
    platform_paths: PlatformPaths,
    bundle: AppBundlePaths,
    name: []const u8,
    shared_bun: *?[]const u8,
) !sidecars.Guest {
    const entry = try buildJavaScriptSidecarEntry(ctx, config, platform_paths, bundle, name, .bun);
    if (shared_bun.*) |binary| return .{ .executable = binary, .entrypoint = entry };
    const binary = try std.fs.path.join(ctx.allocator, &.{ bundle.build_root, bunBinaryFileName() });
    try copyBundledBun(ctx, config.root, platform_paths, binary);
    shared_bun.* = binary;
    return .{ .executable = binary, .entrypoint = entry };
}

fn buildCottontailSidecar(
    ctx: *const Context,
    config: CommandContext,
    platform_paths: PlatformPaths,
    bundle: AppBundlePaths,
    name: []const u8,
) !sidecars.Guest {
    if (config.build_env != .dev) {
        const build = getObjectField(config.root, "build") orelse return error.InvalidConfig;
        if (getObjectFieldFromObject(build, "cottontail")) |options| {
            if (options.get("bytecode")) |value| {
                // Hutch does not yet have an app bytecode compiler. Never
                // silently ship source for a requested obfuscated release.
                if (value != .bool or value.bool) return error.UnsupportedSidecarBytecode;
            }
        }
    }

    const entry = try buildJavaScriptSidecarEntry(ctx, config, platform_paths, bundle, name, .cottontail);
    const runtime = try resolveBundledCottontailBinary(ctx, config.build_env, platform_paths);
    defer if (runtime.lease) |lease| lease.close(ctx.io);
    const runtime_dir = std.fs.path.dirname(runtime.executable) orelse return error.InvalidCottontailRuntimeLayout;
    const binary = try std.fs.path.join(ctx.allocator, &.{ bundle.build_root, cottontailBinaryFileName() });
    const assets = try std.fs.path.join(ctx.allocator, &.{ bundle.build_root, "assets" });
    var selected = try resolveCottontailCapabilityIds(ctx, config.root, entry, runtime_dir);
    defer selected.deinit(ctx.allocator);
    try copyPath(ctx, runtime.executable, binary);
    try copyCottontailRuntimeAssets(ctx, assets, runtime_dir, selected.items);
    return .{ .executable = binary, .entrypoint = entry, .assets = assets };
}

test "JavaScript sidecar isolates Cottontail capabilities and rejects unsupported release bytecode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const project = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = std.process.Environ.Map.init(a);
    const ctx: Context = .{ .init = undefined, .io = io, .allocator = a, .environ_map = &env, .project_root = project, .self_exe_path = "" };
    const json =
        \\{"build":{"mainProcess":"cottontail","cottontail":{"capabilities":["archive"],"bytecode":"obfuscate"}}}
    ;
    const config: CommandContext = .{ .raw_json = json, .root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}), .build_env = .stable };
    try std.testing.expectError(error.UnsupportedSidecarBytecode, buildCottontailSidecar(&ctx, config, std.mem.zeroes(PlatformPaths), std.mem.zeroes(AppBundlePaths), "indexer"));

    try writeLocalCottontailTestComponents(tmp.dir, io);
    for ([_][]const u8{ "archive", "sqlite", "ffi" }) |cap| {
        const dir = try std.fs.path.join(a, &.{ "cottontail-stdlib", cap });
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "main.jsc" }), .data = cap });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "cottontail-stdlib/capabilities.json", .data =
        \\{"schema":1,"capabilities":{"archive":{"requires":["compression"]},"compression":{"requires":[]},"sqlite":{"requires":[]},"ffi":{"requires":[]}}}
    });
    for ([_][]const u8{ "first", "second" }, 0..) |name, index| {
        const entry = try std.fs.path.join(a, &.{ project, name });
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = if (index == 0) "import 'node:sqlite'" else "import 'bun:ffi'" });
        const root = if (index == 0) config.root else try std.json.parseFromSliceLeaky(std.json.Value, a, "{}", .{});
        var selected = try resolveCottontailCapabilityIds(&ctx, root, entry, project);
        defer selected.deinit(a);
        const assets = try std.fs.path.join(a, &.{ project, "output", name });
        try copyCottontailRuntimeAssets(&ctx, assets, project, selected.items);
        try std.testing.expect(pathExists(io, try std.fs.path.join(a, &.{ assets, "cottontail-core", "host-bootstrap.jsc" })));
        for ([_][]const u8{ "archive", "compression", "sqlite", "ffi" }) |cap| {
            const path = try std.fs.path.join(a, &.{ assets, "cottontail-stdlib", cap, "main.jsc" });
            try std.testing.expectEqual(std.mem.eql(u8, cap, "ffi") == (index == 1), pathExists(io, path));
        }
    }
}

test "JavaScript sidecar builds and runs a headless entry with real runtimes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(a);
    const bun = env.get("HUTCH_TEST_SIDECAR_BUN") orelse return error.SkipZigTest;
    const ct = env.get("HUTCH_TEST_SIDECAR_COTTONTAIL") orelse return error.SkipZigTest;
    try env.put(bundled_cottontail_override_variable, ct);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const project = try tmp.dir.realPathFileAlloc(io, ".", a);
    const ctx: Context = .{
        .init = undefined,
        .io = io,
        .allocator = a,
        .environ_map = &env,
        .project_root = project,
        .self_exe_path = "",
        .helper_runtime = .{ .kind = .bun, .executable = bun, .root = null, .local = true },
    };
    var paths = std.mem.zeroes(PlatformPaths);
    paths.devkit = std.mem.zeroes(electrobun_devkit.Resolution);
    paths.devkit.?.runtime.bun = bun;
    paths.projection = std.mem.zeroes(electrobun_devkit.Projection);
    try tmp.dir.writeFile(io, .{ .sub_path = "worker test.ts", .data = "const word: string = MESSAGE; console.log(word);" });
    const json =
        \\{"build":{"bun":{"entrypoint":"worker test.ts","define":{"MESSAGE":"\"Bun guest\""}},"cottontail":{"entrypoint":"worker test.ts","capabilities":["archive"],"define":{"MESSAGE":"\"CT guest\""}}}}
    ;
    const config: CommandContext = .{ .raw_json = json, .root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}), .build_env = .dev };
    var shared_bun: ?[]const u8 = null;
    for ([_][]const u8{ "parser", "indexer", "second-bun" }, 0..) |name, index| {
        var bundle = std.mem.zeroes(AppBundlePaths);
        bundle.build_root = try std.fs.path.join(a, &.{ project, "work", name });
        try createOutputDirWithin(&ctx, project, bundle.build_root);
        const guest = if (index == 1)
            try buildCottontailSidecar(&ctx, config, paths, bundle, name)
        else
            try buildBunSidecar(&ctx, config, paths, bundle, name, &shared_bun);
        if (index == 2) {
            try std.testing.expectEqualStrings(shared_bun.?, guest.executable);
            try std.testing.expect(!pathExists(io, try std.fs.path.join(a, &.{ bundle.build_root, bunBinaryFileName() })));
        }
        const runtime_dir = guest.assets orelse dirnameOrSelf(guest.executable);
        const executable = try std.fs.path.join(a, &.{ runtime_dir, std.fs.path.basename(guest.executable) });
        if (guest.assets != null) {
            try std.Io.Dir.cwd().rename(guest.executable, .cwd(), executable, io);
            try std.testing.expect(pathExists(io, try std.fs.path.join(a, &.{ runtime_dir, "cottontail-stdlib", "compression", "main.jsc" })));
            try std.testing.expect(!pathExists(io, try std.fs.path.join(a, &.{ runtime_dir, "cottontail-stdlib", "sqlite" })));
        }
        const result = try std.process.run(a, io, .{ .argv = &.{ executable, guest.entrypoint }, .cwd = .{ .path = project }, .environ_map = &env });
        try std.testing.expectEqual(0, termExitCode(result.term));
        try std.testing.expectEqualStrings(if (index == 1) "CT guest" else "Bun guest", std.mem.trim(u8, result.stdout, " \n\r"));
    }

    const maps_json =
        \\{"build":{"bun":{"entrypoint":"worker test.ts","sourcemap":"external","define":{"MESSAGE":"42"}}}}
    ;
    const maps: CommandContext = .{ .raw_json = maps_json, .root = try std.json.parseFromSliceLeaky(std.json.Value, a, maps_json, .{}), .build_env = .dev };
    var bundle = std.mem.zeroes(AppBundlePaths);
    bundle.build_root = try std.fs.path.join(a, &.{ project, "work", "maps" });
    try createOutputDirWithin(&ctx, project, bundle.build_root);
    try std.testing.expectError(error.UnsupportedSidecarOutput, buildBunSidecar(&ctx, maps, paths, bundle, "maps", &shared_bun));
}

const CottontailCapability = struct {
    config_name: []const u8,
    directory_name: []const u8,
    scan_needles: []const []const u8,
};

const cottontail_capability_manifest_file = "capabilities.json";

const cottontail_capabilities = [_]CottontailCapability{
    .{ .config_name = "ffi", .directory_name = "ffi", .scan_needles = &.{ "bun:ffi", "Cottontail.ffi", "Cottontail.bun.ffi" } },
    .{ .config_name = "sqlite", .directory_name = "sqlite", .scan_needles = &.{ "bun:sqlite", "node:sqlite", "Cottontail.sqlite", "Cottontail.node.sqlite", "Cottontail.bun.sqlite" } },
    .{ .config_name = "sql", .directory_name = "sql", .scan_needles = &.{ "bun:sql", "Cottontail.sql", "Cottontail.bun.sql" } },
    .{ .config_name = "redis", .directory_name = "redis", .scan_needles = &.{ "bun:redis", "Cottontail.redis", "Cottontail.bun.redis" } },
    .{ .config_name = "s3", .directory_name = "s3", .scan_needles = &.{ "bun:s3", "Cottontail.s3", "Cottontail.bun.s3" } },
    .{ .config_name = "toml", .directory_name = "toml", .scan_needles = &.{ "bun:toml", "Cottontail.toml", "Cottontail.bun.toml" } },
    .{ .config_name = "json5", .directory_name = "json5", .scan_needles = &.{ "bun:json5", "Cottontail.json5", "Cottontail.bun.json5" } },
    .{ .config_name = "colors", .directory_name = "colors", .scan_needles = &.{ "bun:color", "Cottontail.colors", "Cottontail.bun.color" } },
    .{ .config_name = "jscTools", .directory_name = "jsc-tools", .scan_needles = &.{ "bun:jsc", "Cottontail.jscTools", "Cottontail.bun.jsc" } },
    .{ .config_name = "yaml", .directory_name = "yaml", .scan_needles = &.{ "bun:yaml", "Cottontail.yaml", "Cottontail.bun.yaml" } },
    .{ .config_name = "test", .directory_name = "test", .scan_needles = &.{ "bun:test", "node:test", "Cottontail.test", "Cottontail.node.test", "Cottontail.bun.test" } },
    .{ .config_name = "shell", .directory_name = "shell", .scan_needles = &.{ "bun:shell", "Cottontail.shell", "Cottontail.bun.shell" } },
    .{ .config_name = "build", .directory_name = "build", .scan_needles = &.{ "bun:build", "Cottontail.build", "Cottontail.bun.build" } },
    .{ .config_name = "bake", .directory_name = "bake", .scan_needles = &.{ "bun:bake", "Cottontail.bake", "Cottontail.bun.bake" } },
    .{ .config_name = "cookies", .directory_name = "cookies", .scan_needles = &.{ "bun:cookie", "Cottontail.cookies", "Cottontail.bun.cookie" } },
    .{ .config_name = "websocket", .directory_name = "websocket", .scan_needles = &.{ "bun:websocket", "Cottontail.websocket", "Cottontail.bun.websocket" } },
    .{ .config_name = "glob", .directory_name = "glob", .scan_needles = &.{ "bun:glob", "Cottontail.glob", "Cottontail.bun.glob" } },
    .{ .config_name = "text", .directory_name = "text", .scan_needles = &.{ "bun:text", "Cottontail.text", "Cottontail.bun.text" } },
    .{ .config_name = "uuid", .directory_name = "uuid", .scan_needles = &.{ "bun:uuid", "Cottontail.uuid", "Cottontail.bun.uuid" } },
    .{ .config_name = "password", .directory_name = "password", .scan_needles = &.{ "bun:password", "Cottontail.password", "Cottontail.bun.password" } },
    .{ .config_name = "hashing", .directory_name = "hashing", .scan_needles = &.{ "bun:hashing", "Cottontail.hashing", "Cottontail.bun.hashing" } },
    .{ .config_name = "data", .directory_name = "data", .scan_needles = &.{ "bun:data", "Cottontail.data", "Cottontail.bun.data" } },
    .{ .config_name = "markdown", .directory_name = "markdown", .scan_needles = &.{ "bun:markdown", "Cottontail.markdown", "Cottontail.bun.markdown" } },
    .{ .config_name = "compression", .directory_name = "compression", .scan_needles = &.{ "node:zlib", "Cottontail.compression", "Cottontail.node.zlib", "gzipSync", "deflateSync", "inflateSync" } },
    .{ .config_name = "archive", .directory_name = "archive", .scan_needles = &.{ "bun:archive", "Cottontail.archive", "Cottontail.bun.archive" } },
    .{ .config_name = "filesystemRouter", .directory_name = "filesystem-router", .scan_needles = &.{ "bun:filesystem-router", "Cottontail.filesystemRouter", "Cottontail.bun.filesystemRouter" } },
    .{ .config_name = "htmlRewriter", .directory_name = "html-rewriter", .scan_needles = &.{ "bun:html-rewriter", "Cottontail.htmlRewriter", "Cottontail.bun.htmlRewriter" } },
    .{ .config_name = "terminal", .directory_name = "terminal", .scan_needles = &.{ "bun:terminal", "Cottontail.terminal", "Cottontail.bun.terminal" } },
    .{ .config_name = "csrf", .directory_name = "csrf", .scan_needles = &.{ "bun:csrf", "Cottontail.csrf", "Cottontail.bun.csrf" } },
    .{ .config_name = "secrets", .directory_name = "secrets", .scan_needles = &.{ "bun:secrets", "Cottontail.secrets", "Cottontail.bun.secrets" } },
    .{ .config_name = "inspector", .directory_name = "inspector", .scan_needles = &.{ "node:inspector", "Cottontail.node.inspector" } },
    .{ .config_name = "repl", .directory_name = "repl", .scan_needles = &.{ "node:repl", "Cottontail.node.repl" } },
    .{ .config_name = "sea", .directory_name = "sea", .scan_needles = &.{ "node:sea", "Cottontail.node.sea" } },
};

fn cottontailCapabilityByName(name: []const u8) ?*const CottontailCapability {
    for (&cottontail_capabilities) |*capability| {
        if (std.mem.eql(u8, name, capability.config_name) or std.mem.eql(u8, name, capability.directory_name)) return capability;
    }
    return null;
}

fn appendCottontailCapability(
    allocator: std.mem.Allocator,
    selected: *std.ArrayList(*const CottontailCapability),
    capability: *const CottontailCapability,
) !void {
    for (selected.items) |existing| if (existing == capability) return;
    try selected.append(allocator, capability);
}

fn isCottontailCapabilityId(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| {
        if ((byte >= 'a' and byte <= 'z') or
            (byte >= '0' and byte <= '9') or
            byte == '-') continue;
        return false;
    }
    return true;
}

fn parseCottontailCapabilityManifest(
    allocator: std.mem.Allocator,
    source: []const u8,
) !std.json.ObjectMap {
    const root = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{
        .duplicate_field_behavior = .@"error",
    }) catch return error.InvalidCottontailCapabilityManifest;
    if (root != .object) return error.InvalidCottontailCapabilityManifest;

    const schema = root.object.get("schema") orelse return error.InvalidCottontailCapabilityManifest;
    if (schema != .integer) return error.InvalidCottontailCapabilityManifest;
    if (schema.integer != 1) return error.UnsupportedCottontailCapabilityManifestSchema;

    const capabilities_value = root.object.get("capabilities") orelse
        return error.InvalidCottontailCapabilityManifest;
    if (capabilities_value != .object) return error.InvalidCottontailCapabilityManifest;
    const capabilities = capabilities_value.object;

    var capability_iterator = capabilities.iterator();
    while (capability_iterator.next()) |entry| {
        if (!isCottontailCapabilityId(entry.key_ptr.*))
            return error.InvalidCottontailCapabilityManifest;
        if (entry.value_ptr.* != .object) return error.InvalidCottontailCapabilityManifest;
        const requires = entry.value_ptr.*.object.get("requires") orelse
            return error.InvalidCottontailCapabilityManifest;
        if (requires != .array) return error.InvalidCottontailCapabilityManifest;

        for (requires.array.items) |dependency| {
            if (dependency != .string or !isCottontailCapabilityId(dependency.string))
                return error.InvalidCottontailCapabilityManifest;
            if (capabilities.get(dependency.string) == null)
                return error.UnknownCottontailCapabilityDependency;
        }
    }

    return capabilities;
}

fn appendCottontailCapabilityId(
    allocator: std.mem.Allocator,
    selected: *std.ArrayList([]const u8),
    capability: []const u8,
) !void {
    for (selected.items) |existing| {
        if (std.mem.eql(u8, existing, capability)) return;
    }
    try selected.append(allocator, capability);
}

fn expandCottontailCapabilityDependencies(
    allocator: std.mem.Allocator,
    roots: []const *const CottontailCapability,
    manifest: std.json.ObjectMap,
) !std.ArrayList([]const u8) {
    var selected: std.ArrayList([]const u8) = .empty;
    errdefer selected.deinit(allocator);

    for (roots) |capability| {
        try appendCottontailCapabilityId(allocator, &selected, capability.directory_name);
    }

    var index: usize = 0;
    while (index < selected.items.len) : (index += 1) {
        const capability = manifest.get(selected.items[index]) orelse
            return error.CottontailCapabilityMissingFromManifest;
        const requires = capability.object.get("requires") orelse
            return error.InvalidCottontailCapabilityManifest;
        for (requires.array.items) |dependency| {
            try appendCottontailCapabilityId(allocator, &selected, dependency.string);
        }
    }
    return selected;
}

fn cottontailCapabilityRootIds(
    allocator: std.mem.Allocator,
    roots: []const *const CottontailCapability,
) !std.ArrayList([]const u8) {
    var selected: std.ArrayList([]const u8) = .empty;
    errdefer selected.deinit(allocator);
    for (roots) |capability| {
        try appendCottontailCapabilityId(allocator, &selected, capability.directory_name);
    }
    return selected;
}

fn loadCottontailCapabilityManifest(
    ctx: *const Context,
    runtime_dir: []const u8,
) !?std.json.ObjectMap {
    const manifest_path = try std.fs.path.join(ctx.allocator, &.{
        runtime_dir,
        "cottontail-stdlib",
        cottontail_capability_manifest_file,
    });
    // Capability manifests were added after the split runtime layout. Older
    // and local runtimes retain their original flat, root-only selection.
    if (!pathExists(ctx.io, manifest_path)) return null;
    const source = std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        manifest_path,
        ctx.allocator,
        .limited(1024 * 1024),
    ) catch |err| {
        ctx.writeStderr(
            "hutch electrobun: could not read the Cottontail capability manifest at {s}: {s}\n",
            .{ manifest_path, @errorName(err) },
        );
        return error.CottontailCapabilityManifestUnreadable;
    };
    return parseCottontailCapabilityManifest(ctx.allocator, source) catch |err| {
        ctx.writeStderr(
            "hutch electrobun: invalid Cottontail capability manifest at {s}: {s}\n",
            .{ manifest_path, @errorName(err) },
        );
        return err;
    };
}

fn cottontailCapabilityAppearsInSource(capability: *const CottontailCapability, source: []const u8) bool {
    for (capability.scan_needles) |needle| {
        var offset: usize = 0;
        while (std.mem.indexOfPos(u8, source, offset, needle)) |index| {
            offset = index + needle.len;
            // All three SQL spellings are prefixes of SQLite spellings.
            // Keep looking in case the bundle also uses SQL independently.
            if (std.mem.eql(u8, capability.config_name, "sql") and std.mem.startsWith(u8, source[offset..], "ite")) continue;
            return true;
        }
    }
    return false;
}

fn scanCottontailCapabilities(
    allocator: std.mem.Allocator,
    source: []const u8,
) !std.ArrayList(*const CottontailCapability) {
    var discovered: std.ArrayList(*const CottontailCapability) = .empty;
    errdefer discovered.deinit(allocator);
    for (&cottontail_capabilities) |*capability| {
        if (cottontailCapabilityAppearsInSource(capability, source))
            try discovered.append(allocator, capability);
    }
    return discovered;
}

fn writeCottontailCapabilityScan(
    writer: *std.Io.Writer,
    discovered: []const *const CottontailCapability,
) !void {
    try writer.writeAll("hutch electrobun: Cottontail capabilities discovered by scan: [");
    for (discovered, 0..) |capability, index| {
        if (index != 0) try writer.writeAll(", ");
        try writer.writeAll(capability.config_name);
    }
    try writer.writeAll("]\n");
}

fn selectedCottontailCapabilities(
    ctx: *const Context,
    root: std.json.Value,
    bundled_main_path: []const u8,
) !std.ArrayList(*const CottontailCapability) {
    const source = try std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        bundled_main_path,
        ctx.allocator,
        .limited(64 * 1024 * 1024),
    );
    var selected = try scanCottontailCapabilities(ctx.allocator, source);
    errdefer selected.deinit(ctx.allocator);

    var scan_output: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer scan_output.deinit();
    try writeCottontailCapabilityScan(&scan_output.writer, selected.items);
    ctx.writeStdout("{s}", .{scan_output.written()});

    const build = getObjectField(root, "build") orelse return selected;
    const cottontail = getObjectFieldFromObject(build, "cottontail") orelse return selected;
    if (cottontail.get("capabilities")) |configured| {
        if (configured != .array) return error.InvalidCottontailCapabilities;
        for (configured.array.items) |item| {
            if (item != .string) return error.InvalidCottontailCapabilities;
            const capability = cottontailCapabilityByName(item.string) orelse {
                ctx.writeStderr("hutch electrobun: unknown Cottontail capability {s}\n", .{item.string});
                return error.UnknownCottontailCapability;
            };
            try appendCottontailCapability(ctx.allocator, &selected, capability);
        }
    }
    return selected;
}

test "Cottontail capability names accept public and on-disk spellings" {
    try std.testing.expectEqualStrings("filesystem-router", cottontailCapabilityByName("filesystemRouter").?.directory_name);
    try std.testing.expectEqualStrings("filesystem-router", cottontailCapabilityByName("filesystem-router").?.directory_name);
    try std.testing.expectEqualStrings("jsc-tools", cottontailCapabilityByName("jscTools").?.directory_name);
    try std.testing.expect(cottontailCapabilityByName("not-a-capability") == null);
}

test "Cottontail capability scan distinguishes SQL from SQLite" {
    const sqlite = cottontailCapabilityByName("sqlite").?;
    const sql = cottontailCapabilityByName("sql").?;
    const sqlite_only = "import 'bun:sqlite'; Cottontail.sqlite.Database; Cottontail.bun.sqlite;";
    try std.testing.expect(cottontailCapabilityAppearsInSource(sqlite, sqlite_only));
    try std.testing.expect(!cottontailCapabilityAppearsInSource(sql, sqlite_only));
    for (sql.scan_needles) |needle| {
        const both = try std.mem.concat(std.testing.allocator, u8, &.{ sqlite_only, needle });
        defer std.testing.allocator.free(both);
        try std.testing.expect(cottontailCapabilityAppearsInSource(sql, both));
    }
}

test "Cottontail capability scanner recognizes namespace and compatibility surfaces" {
    try std.testing.expect(cottontailCapabilityAppearsInSource(
        cottontailCapabilityByName("sqlite").?,
        "import { Database } from 'bun:sqlite';",
    ));
    try std.testing.expect(cottontailCapabilityAppearsInSource(
        cottontailCapabilityByName("compression").?,
        "const zlib = require(\"node:zlib\");",
    ));
    try std.testing.expect(cottontailCapabilityAppearsInSource(
        cottontailCapabilityByName("htmlRewriter").?,
        "new Cottontail.htmlRewriter.HTMLRewriter()",
    ));
    try std.testing.expect(!cottontailCapabilityAppearsInSource(
        cottontailCapabilityByName("sqlite").?,
        "console.log('no optional runtime APIs');",
    ));
}

test "Cottontail capability scan reports discoveries in deterministic catalog order" {
    var discovered = try scanCottontailCapabilities(
        std.testing.allocator,
        "Cottontail.compression.gzipSync('later'); import { Database } from 'node:sqlite'; require('node:sqlite');",
    );
    defer discovered.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), discovered.items.len);
    try std.testing.expectEqualStrings("sqlite", discovered.items[0].config_name);
    try std.testing.expectEqualStrings("compression", discovered.items[1].config_name);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeCottontailCapabilityScan(&output.writer, discovered.items);
    try std.testing.expectEqualStrings(
        "hutch electrobun: Cottontail capabilities discovered by scan: [sqlite, compression]\n",
        output.written(),
    );
}

test "Cottontail capability scan reports an explicit empty list" {
    var discovered = try scanCottontailCapabilities(
        std.testing.allocator,
        "console.log('no optional runtime APIs');",
    );
    defer discovered.deinit(std.testing.allocator);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeCottontailCapabilityScan(&output.writer, discovered.items);
    try std.testing.expectEqualStrings(
        "hutch electrobun: Cottontail capabilities discovered by scan: []\n",
        output.written(),
    );
}

test "Cottontail capability manifest expands transitive dependencies once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const manifest = try parseCottontailCapabilityManifest(
        allocator,
        \\{
        \\  "schema": 1,
        \\  "capabilities": {
        \\    "archive": {"requires": ["compression", "capability-support"]},
        \\    "compression": {"requires": ["data"]},
        \\    "capability-support": {"requires": ["data"]},
        \\    "data": {"requires": ["archive"]}
        \\  }
        \\}
        ,
    );
    const roots = [_]*const CottontailCapability{
        cottontailCapabilityByName("archive").?,
    };
    var selected = try expandCottontailCapabilityDependencies(allocator, &roots, manifest);
    defer selected.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 4), selected.items.len);
    try std.testing.expectEqualStrings("archive", selected.items[0]);
    try std.testing.expectEqualStrings("compression", selected.items[1]);
    try std.testing.expectEqualStrings("capability-support", selected.items[2]);
    try std.testing.expectEqualStrings("data", selected.items[3]);
}

test "Cottontail capability manifest rejects malformed and unresolved graphs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectError(
        error.UnsupportedCottontailCapabilityManifestSchema,
        parseCottontailCapabilityManifest(
            allocator,
            \\{"schema":2,"capabilities":{}}
            ,
        ),
    );
    try std.testing.expectError(
        error.UnknownCottontailCapabilityDependency,
        parseCottontailCapabilityManifest(
            allocator,
            \\{"schema":1,"capabilities":{"archive":{"requires":["compression"]}}}
            ,
        ),
    );
    try std.testing.expectError(
        error.InvalidCottontailCapabilityManifest,
        parseCottontailCapabilityManifest(
            allocator,
            \\{"schema":1,"capabilities":{"../archive":{"requires":[]}}}
            ,
        ),
    );
}

test "Cottontail capability roots must exist in the runtime manifest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const manifest = try parseCottontailCapabilityManifest(
        allocator,
        \\{"schema":1,"capabilities":{"archive":{"requires":[]}}}
        ,
    );
    const roots = [_]*const CottontailCapability{
        cottontailCapabilityByName("terminal").?,
    };
    try std.testing.expectError(
        error.CottontailCapabilityMissingFromManifest,
        expandCottontailCapabilityDependencies(allocator, &roots, manifest),
    );
}

test "Cottontail runtimes without manifests retain flat root selection" {
    const roots = [_]*const CottontailCapability{
        cottontailCapabilityByName("archive").?,
        cottontailCapabilityByName("compression").?,
        cottontailCapabilityByName("archive").?,
    };
    var selected = try cottontailCapabilityRootIds(std.testing.allocator, &roots);
    defer selected.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), selected.items.len);
    try std.testing.expectEqualStrings("archive", selected.items[0]);
    try std.testing.expectEqualStrings("compression", selected.items[1]);
}

fn installCottontailRuntimeCapabilities(
    ctx: *const Context,
    config: CommandContext,
    platform_paths: PlatformPaths,
    bundle: AppBundlePaths,
    bundled_main_path: []const u8,
) !void {
    const runtime = try resolveBundledCottontailBinary(ctx, config.build_env, platform_paths);
    defer if (runtime.lease) |lease| lease.close(ctx.io);
    const runtime_dir = std.fs.path.dirname(runtime.executable) orelse return error.InvalidCottontailRuntimeLayout;

    var selected = try resolveCottontailCapabilityIds(ctx, config.root, bundled_main_path, runtime_dir);
    defer selected.deinit(ctx.allocator);
    try installCottontailRuntimeAssets(ctx, bundle, runtime_dir, selected.items);
}

fn resolveCottontailCapabilityIds(
    ctx: *const Context,
    root: std.json.Value,
    bundled_main_path: []const u8,
    runtime_dir: []const u8,
) !std.ArrayList([]const u8) {
    var roots = try selectedCottontailCapabilities(ctx, root, bundled_main_path);
    defer roots.deinit(ctx.allocator);
    const manifest = try loadCottontailCapabilityManifest(ctx, runtime_dir);
    return if (manifest) |capabilities|
        expandCottontailCapabilityDependencies(ctx.allocator, roots.items, capabilities) catch |err| {
            ctx.writeStderr(
                "hutch electrobun: could not resolve Cottontail capability dependencies: {s}\n",
                .{@errorName(err)},
            );
            return err;
        }
    else
        try cottontailCapabilityRootIds(ctx.allocator, roots.items);
}

fn installCottontailRuntimeAssets(
    ctx: *const Context,
    bundle: AppBundlePaths,
    runtime_dir: []const u8,
    selected: []const []const u8,
) !void {
    // Bytecode is a resource. Signing it as generic code inside MacOS stores
    // its signature in xattrs, which cannot survive our portable update tar.
    // Preserve Cottontail's executable-relative lookup through directory links;
    // the signer still finds and signs native capability libraries in Resources.
    const asset_root = if (builtin.os.tag == .macos) bundle.resources_dir else bundle.exec_dir;
    try copyCottontailRuntimeAssets(ctx, asset_root, runtime_dir, selected);
    if (builtin.os.tag == .macos) {
        for ([_][]const u8{ "cottontail-core", "cottontail-stdlib" }) |name| {
            if (!pathExists(ctx.io, try std.fs.path.join(ctx.allocator, &.{ asset_root, name }))) continue;
            try std.Io.Dir.cwd().symLink(
                ctx.io,
                try std.mem.concat(ctx.allocator, u8, &.{ "../Resources/", name }),
                try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, name }),
                .{ .is_directory = true },
            );
        }
    }
}

fn copyCottontailRuntimeAssets(
    ctx: *const Context,
    asset_root: []const u8,
    runtime_dir: []const u8,
    selected: []const []const u8,
) !void {
    try copyPath(
        ctx,
        try std.fs.path.join(ctx.allocator, &.{ runtime_dir, "cottontail-core" }),
        try std.fs.path.join(ctx.allocator, &.{ asset_root, "cottontail-core" }),
    );

    for (selected) |capability| {
        try copyPath(
            ctx,
            try std.fs.path.join(ctx.allocator, &.{ runtime_dir, "cottontail-stdlib", capability }),
            try std.fs.path.join(ctx.allocator, &.{ asset_root, "cottontail-stdlib", capability }),
        );
    }
}

fn relativePathObject(ctx: *const Context, path: []const u8) !std.json.ObjectMap {
    var object: std.json.ObjectMap = .empty;
    try object.put(ctx.allocator, "relativePath", .{ .string = path });
    return object;
}

fn normalizeCarrotDependencies(ctx: *const Context, dependencies: std.json.ObjectMap) !std.json.ObjectMap {
    var normalized: std.json.ObjectMap = .empty;
    var it = dependencies.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == .string and
            (std.mem.startsWith(u8, entry.value_ptr.*.string, "file:") or
                std.mem.startsWith(u8, entry.value_ptr.*.string, "workspace:")))
        {
            try normalized.put(ctx.allocator, entry.key_ptr.*, .{ .string = "*" });
        } else {
            try normalized.put(ctx.allocator, entry.key_ptr.*, entry.value_ptr.*);
        }
    }
    return normalized;
}

fn resolvedUiManifest(ctx: *const Context, source: std.json.ObjectMap) !?std.json.ObjectMap {
    var resolved: std.json.ObjectMap = .empty;
    var it = source.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const path = getStringFieldFromObject(entry.value_ptr.*.object, "path") orelse continue;
        const name = getStringFieldFromObject(entry.value_ptr.*.object, "name") orelse entry.key_ptr.*;
        var item: std.json.ObjectMap = .empty;
        try item.put(ctx.allocator, "name", .{ .string = name });
        try item.put(ctx.allocator, "path", .{ .string = path });
        try resolved.put(ctx.allocator, entry.key_ptr.*, .{ .object = item });
    }
    if (resolved.count() == 0) return null;
    return resolved;
}

fn buildCarrotOutput(ctx: *const Context, config: CommandContext, bundle: AppBundlePaths) !?[]const u8 {
    const build = getObjectField(config.root, "build") orelse return null;
    const carrot = getObjectFieldFromObject(build, "carrot") orelse return null;
    const carrot_id = getStringFieldFromObject(carrot, "id") orelse return error.InvalidConfig;
    const carrot_name = getStringFieldFromObject(carrot, "name") orelse carrot_id;
    const carrot_description = getStringFieldFromObject(carrot, "description") orelse "";
    const carrot_mode = getStringFieldFromObject(carrot, "mode") orelse "window";
    try validateSafeOutputSegment(carrot_id);

    const build_root = try buildOutputRoot(ctx, config);
    const carrot_root = try safeOutputJoin(ctx, build_root, "carrot");
    const carrot_dir = try safeOutputJoin(ctx, carrot_root, carrot_id);
    try recreateDirWithin(ctx, build_root, carrot_dir);

    const worker_src = try std.fs.path.join(ctx.allocator, &.{ bundle.app_code_dir, "bun", "index.js" });
    if (pathExists(ctx.io, worker_src)) {
        try copyPath(ctx, worker_src, try std.fs.path.join(ctx.allocator, &.{ carrot_dir, "worker.js" }));
    }

    const views_src = try std.fs.path.join(ctx.allocator, &.{ bundle.app_code_dir, "views" });
    if (pathExists(ctx.io, views_src)) {
        try copyPath(ctx, views_src, try std.fs.path.join(ctx.allocator, &.{ carrot_dir, "views" }));
    }

    if (getObjectFieldFromObject(build, "copy")) |copy| {
        var it = copy.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .string) continue;
            const built_asset = try std.fs.path.join(ctx.allocator, &.{ bundle.app_code_dir, entry.value_ptr.*.string });
            if (pathExists(ctx.io, built_asset)) {
                const destination = try safeOutputJoin(ctx, carrot_dir, entry.value_ptr.*.string);
                try copyPathWithin(ctx, carrot_dir, built_asset, destination);
            }
        }
    }

    var manifest: std.json.ObjectMap = .empty;
    try manifest.put(ctx.allocator, "id", .{ .string = carrot_id });
    try manifest.put(ctx.allocator, "name", .{ .string = carrot_name });
    try manifest.put(ctx.allocator, "version", .{ .string = try getAppVersion(ctx, config.root) });
    try manifest.put(ctx.allocator, "description", .{ .string = carrot_description });
    try manifest.put(ctx.allocator, "mode", .{ .string = carrot_mode });
    if (getObjectFieldFromObject(carrot, "dependencies")) |dependencies| {
        try manifest.put(ctx.allocator, "dependencies", .{ .object = try normalizeCarrotDependencies(ctx, dependencies) });
    } else {
        try manifest.put(ctx.allocator, "dependencies", .{ .object = .empty });
    }
    if (getObjectFieldFromObject(carrot, "contributions")) |contributions| {
        if (contributions.count() > 0) try manifest.put(ctx.allocator, "contributions", .{ .object = contributions });
    }
    try manifest.put(ctx.allocator, "worker", .{ .object = try relativePathObject(ctx, "worker.js") });
    if (pathExists(ctx.io, views_src)) {
        try manifest.put(ctx.allocator, "view", .{ .object = try relativePathObject(ctx, "views/index.html") });
    }
    if (getObjectFieldFromObject(carrot, "remoteUIs")) |remote_uis| {
        if (try resolvedUiManifest(ctx, remote_uis)) |resolved| {
            try manifest.put(ctx.allocator, "remoteUIs", .{ .object = resolved });
        }
    }
    if (getObjectFieldFromObject(carrot, "slateUIs")) |slate_uis| {
        if (try resolvedUiManifest(ctx, slate_uis)) |resolved| {
            try manifest.put(ctx.allocator, "slateUIs", .{ .object = resolved });
        }
    }

    const manifest_json = try std.json.Stringify.valueAlloc(ctx.allocator, std.json.Value{ .object = manifest }, .{});
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fs.path.join(ctx.allocator, &.{ carrot_dir, "carrot.json" }),
        .data = manifest_json,
    });
    ctx.writeStdout("Carrot built: {s} v{s}\n", .{ carrot_id, try getAppVersion(ctx, config.root) });
    return carrot_dir;
}

fn buildCottontailLauncherScript(ctx: *const Context, bundle: AppBundlePaths) !void {
    const output_path = try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "main.js" });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = output_path,
        .data = "import \"./app/bun/index.js\";\n",
    });
}

fn spawnBuiltApp(
    ctx: *const Context,
    config: CommandContext,
    inspector: ?MainProcessInspector,
) !std.process.Child {
    return switch (try getMainProcess(config.root)) {
        .bun, .cottontail, .spark, .hop, .zig, .rust, .go, .odin => |main_process| blk: {
            const bundle = try appBundlePaths(ctx, config);
            const launcher_path = try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, launcherFileName() });
            if (!pathExists(ctx.io, launcher_path)) return error.BuiltMainNotFound;

            const command = try buildBuiltAppLaunchCommand(
                ctx.allocator,
                main_process,
                launcher_path,
                inspector,
            );
            var environment = try ctx.environ_map.clone(ctx.allocator);
            defer environment.deinit();
            _ = environment.swapRemove(build_lock_environment_variable);
            if (command.bun_inspect) |value| {
                try environment.put("BUN_INSPECT", value);
            }
            if (command.force_console) {
                try environment.put("ELECTROBUN_CONSOLE", "1");
            }

            break :blk try std.process.spawn(ctx.io, .{
                .argv = &command.argv,
                .cwd = .{ .path = bundle.exec_dir },
                .environ_map = &environment,
                .stdin = .inherit,
                .stdout = .inherit,
                .stderr = .inherit,
                .create_no_window = true,
            });
        },
    };
}

fn runHook(ctx: *const Context, config: CommandContext, hook_name: []const u8, extra_env: ?*const std.process.Environ.Map) !void {
    const scripts = getObjectField(config.root, "scripts") orelse return;
    const hook_value = scripts.get(hook_name) orelse return;
    if (hook_value != .string or hook_value.string.len == 0) return;

    const tmp_dir = try ensureCliTempDir(ctx);
    const hook_source = try absoluteProjectPath(ctx, hook_value.string);
    const hook_wrapper = try std.fs.path.join(ctx.allocator, &.{ tmp_dir, "hook.runner.ts" });
    const hook_source_literal = try jsonStringLiteral(ctx, hook_source);

    const helper_source = try std.mem.replaceOwned(
        u8,
        ctx.allocator,
        run_hook_template,
        "\"./__MODULE_NAME__\"",
        hook_source_literal,
    );
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = hook_wrapper,
        .data = helper_source,
    });

    var env_map = std.process.Environ.Map.init(ctx.allocator);
    defer env_map.deinit();

    try inheritCurrentEnvironmentFromContext(ctx, &env_map);
    try env_map.put("ELECTROBUN_BUILD_ENV", buildEnvironmentName(config.build_env));
    try env_map.put("ELECTROBUN_OS", osName());
    try env_map.put("ELECTROBUN_ARCH", ctx.target.archName());
    try env_map.put("ELECTROBUN_HOST_ARCH", archName());
    try env_map.put("ELECTROBUN_BUILD_DIR", try buildOutputRoot(ctx, config));
    try env_map.put("ELECTROBUN_APP_NAME", try getAppName(ctx, config.root));
    try env_map.put("ELECTROBUN_APP_VERSION", try getAppVersion(ctx, config.root));
    try env_map.put("ELECTROBUN_APP_IDENTIFIER", try getAppIdentifier(ctx, config));
    try env_map.put("ELECTROBUN_ARTIFACT_DIR", try artifactOutputRoot(ctx, config.root));
    if (extra_env) |map| {
        var it = map.iterator();
        while (it.next()) |entry| {
            try env_map.put(entry.key_ptr.*, entry.value_ptr.*);
        }
    }

    const runtime = try resolveHelperRuntime(ctx);
    defer runtime.close(ctx.io);
    var child = try std.process.spawn(ctx.io, .{
        .argv = &[_][]const u8{ runtime.executable, hook_wrapper },
        .cwd = .{ .path = ctx.project_root },
        .environ_map = &env_map,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
        .create_no_window = true,
    });
    defer child.kill(ctx.io);

    const term = try child.wait(ctx.io);
    if (termExitCode(term) != 0) {
        return error.HookFailed;
    }
    // These hooks can change the payload itself. A missing AOT marker makes
    // the launcher prepend a virtual script name to the user's arguments.
    if (try bunAotEnabled(config.root) and
        (std.mem.eql(u8, hook_name, "postBuild") or
            (std.mem.eql(u8, hook_name, "postWrap") and try expandedMacosBundle(config.root)) or
            (std.mem.eql(u8, hook_name, "postPackage") and config.build_env == .dev)))
    {
        try checkBunAotMetadata(ctx, (try appBundlePaths(ctx, config)).resources_dir);
    }
}

fn jsonStringLiteral(ctx: *const Context, value: []const u8) ![]const u8 {
    return try std.json.Stringify.valueAlloc(ctx.allocator, std.json.Value{ .string = value }, .{});
}

fn buildMainEntrypoint(
    ctx: *const Context,
    config: CommandContext,
    platform_paths: PlatformPaths,
    main_process: MainProcess,
    source_path: []const u8,
    output_path: []const u8,
) !void {
    const build = getObjectField(config.root, "build") orelse return error.InvalidConfig;
    const options = switch (main_process) {
        .cottontail => getObjectFieldFromObject(build, "cottontail") orelse getObjectFieldFromObject(build, "main") orelse getObjectFieldFromObject(build, "bun"),
        .bun => getObjectFieldFromObject(build, "bun") orelse std.json.ObjectMap.empty,
        .spark, .hop, .zig, .rust, .go, .odin => null,
    } orelse return error.InvalidConfig;

    const entry_path = source_path;

    var spec: std.json.ObjectMap = .empty;
    try spec.put(ctx.allocator, "entryPoints", .{ .array = try singleValueArray(ctx.allocator, .{ .string = entry_path }) });
    try spec.put(ctx.allocator, "bundle", .{ .bool = true });
    try spec.put(ctx.allocator, "platform", .{ .string = switch (main_process) {
        .bun => "node",
        else => "neutral",
    } });
    try spec.put(ctx.allocator, "format", .{ .string = "esm" });
    try spec.put(ctx.allocator, "outfile", .{ .string = output_path });

    try appendSharedEsbuildOptions(ctx, &spec, options, .main);
    if (main_process == .bun) {
        try addExternalStrings(ctx, &spec, &.{ "bun", "bun:ffi" });
    }
    try addElectrobunImportAliases(ctx, platform_paths, &spec, main_process, getObjectFieldFromObject(build, "carrot") != null);
    try runJavaScriptBuild(ctx, &spec, config.build_env);
}

fn buildViews(ctx: *const Context, config: CommandContext, platform_paths: PlatformPaths, app_dir: []const u8) !void {
    const build = getObjectField(config.root, "build") orelse return;
    const views = getObjectFieldFromObject(build, "views") orelse return;

    var it = views.iterator();
    while (it.next()) |entry| {
        const view_name = entry.key_ptr.*;
        try validateSafeRelativeOutputPath(view_name);
        const view_value = entry.value_ptr.*;
        if (view_value != .object) continue;

        const entrypoint = getStringFieldFromObject(view_value.object, "entrypoint") orelse continue;
        const source_path = try absoluteProjectPath(ctx, entrypoint);
        const views_root = try safeOutputJoin(ctx, app_dir, "views");
        const output_dir = try safeOutputJoin(ctx, views_root, view_name);
        // HTML bundles include their scripts, stylesheets and referenced assets.
        const html = std.ascii.eqlIgnoreCase(std.fs.path.extension(entrypoint), ".html");
        const output_file = try safeOutputJoin(ctx, output_dir, if (html) "index.html" else "index.js");

        try createOutputDirWithin(ctx, app_dir, output_dir);
        try ensureOutputTargetWithin(ctx, app_dir, output_file);

        var spec: std.json.ObjectMap = .empty;
        try spec.put(ctx.allocator, "entryPoints", .{ .array = try singleValueArray(ctx.allocator, .{ .string = source_path }) });
        try spec.put(ctx.allocator, "bundle", .{ .bool = true });
        try spec.put(ctx.allocator, "platform", .{ .string = "browser" });
        try spec.put(ctx.allocator, "outfile", .{ .string = output_file });

        try appendSharedEsbuildOptions(ctx, &spec, view_value.object, .view);
        try addElectrobunImportAliases(ctx, platform_paths, &spec, null, getObjectFieldFromObject(build, "carrot") != null);
        try runJavaScriptBuild(ctx, &spec, config.build_env);
    }
}

fn copyStaticAssets(ctx: *const Context, root: std.json.Value, app_dir: []const u8) !void {
    const build = getObjectField(root, "build") orelse return;
    const copy = getObjectFieldFromObject(build, "copy") orelse return;

    var it = copy.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .string) continue;

        const dest_path = try safeOutputJoin(ctx, app_dir, entry.value_ptr.*.string);
        const source_path = try absoluteProjectPath(ctx, entry.key_ptr.*);
        // Existing literal paths retain their old meaning, including names
        // containing characters such as brackets or braces.
        const glob_spec = if (copyLiteralSourceExists(ctx.io, source_path)) null else try copyGlobSpec(ctx.allocator, entry.key_ptr.*);
        if (glob_spec) |glob| {
            try copyGlobAssets(ctx, build, app_dir, glob, dest_path);
        } else {
            try copyPathWithin(ctx, app_dir, source_path, dest_path);
        }
    }
}

const CopyGlob = struct {
    base: []const u8,
    pattern: []const u8,
};

fn copyLiteralSourceExists(io: std.Io, absolute_path: []const u8) bool {
    if (builtin.os.tag == .windows) {
        // These characters can occur in glob patterns but not literal Windows
        // filenames. Passing them to accessAbsolute triggers OBJECT_NAME_INVALID
        // and a Zig Debug panic, so only probe paths that could be literal.
        const path = if (std.mem.startsWith(u8, absolute_path, "\\\\?\\") or
            std.mem.startsWith(u8, absolute_path, "\\??\\")) absolute_path[4..] else absolute_path;
        for (path) |byte| {
            if (byte < 32 or std.mem.indexOfScalar(u8, "*?<>\"|", byte) != null) return false;
        }
    }
    return pathExists(io, absolute_path);
}

// Glob destinations are directories. Preserve the part of each matched path
// below the literal directory prefix: src/**/*.html -> views/a/index.html.
fn copyGlobSpec(allocator: std.mem.Allocator, source: []const u8) !?CopyGlob {
    if (std.mem.indexOfAny(u8, source, "*?[{") == null) return null;
    const normalized = try allocator.dupe(u8, source);
    std.mem.replaceScalar(u8, normalized, '\\', '/');
    var pattern: []const u8 = normalized;
    while (std.mem.startsWith(u8, pattern, "./")) pattern = pattern[2..];
    try validateSafeRelativeOutputPath(pattern);
    // Each copy entry selects files; exclusion-only keys have no destination
    // semantics and must not silently invert the selection.
    if (pattern[0] == '!') return error.InvalidCopyGlob;
    const wildcard = std.mem.indexOfAny(u8, pattern, "*?[{").?;
    const slash = std.mem.lastIndexOfScalar(u8, pattern[0..wildcard], '/');
    const relative_pattern = if (slash) |index| pattern[index + 1 ..] else pattern;
    return .{
        .base = if (slash) |index| pattern[0..index] else "",
        // Removing a directory prefix must not turn a filename beginning in
        // ! into a negated pattern that selects unrelated files.
        .pattern = if (relative_pattern[0] == '!') try std.fmt.allocPrint(allocator, "\\{s}", .{relative_pattern}) else relative_pattern,
    };
}

fn copyGlobAssets(
    ctx: *const Context,
    build: std.json.ObjectMap,
    app_dir: []const u8,
    glob: CopyGlob,
    dest_path: []const u8,
) !void {
    const source_root = try absoluteProjectPath(ctx, glob.base);
    const build_root = try safeOutputJoin(ctx, ctx.project_root, getStringFieldFromObject(build, "buildFolder") orelse "build");
    const artifact_root = try safeOutputJoin(ctx, ctx.project_root, getStringFieldFromObject(build, "artifactFolder") orelse "artifacts");
    const excluded_roots = [_][]const u8{ app_dir, build_root, artifact_root };
    for (excluded_roots) |excluded| {
        if (outputPathsEqual(source_root, excluded) or outputPathHasParent(source_root, excluded)) return error.CopySourceMissing;
    }
    var source_dir = std.Io.Dir.openDirAbsolute(ctx.io, source_root, .{ .iterate = true }) catch |err| {
        ctx.writeStderr("hutch electrobun: copy glob directory is unavailable: {s}\n", .{source_root});
        return if (err == error.FileNotFound) error.CopySourceMissing else err;
    };
    defer source_dir.close(ctx.io);
    // The walker skips directory symlink entries, but an alias can also occur
    // in the literal base or one of its ancestors. Compare against the canonical
    // project root so invoking Hutch through a project-root alias remains valid.
    const canonical_project_root = try std.Io.Dir.cwd().realPathFileAlloc(ctx.io, ctx.project_root, ctx.allocator);
    const expected_source_root = try std.fs.path.resolve(ctx.allocator, &.{ canonical_project_root, glob.base });
    const canonical_source_root = try source_dir.realPathFileAlloc(ctx.io, ".", ctx.allocator);
    if (!outputPathsEqual(expected_source_root, canonical_source_root)) return error.CopyGlobDirectorySymlink;
    var walker = try source_dir.walkSelectively(ctx.allocator);
    defer {
        while (walker.stack.items.len > 0) walker.leave(ctx.io);
        walker.deinit();
    }
    var matches: std.ArrayList([]const u8) = .empty;
    defer matches.deinit(ctx.allocator);
    while (try walker.next(ctx.io)) |entry| {
        const source_file = try std.fs.path.join(ctx.allocator, &.{ source_root, entry.path });
        var excluded = false;
        for (excluded_roots) |output| {
            if (outputPathsEqual(source_file, output) or outputPathHasParent(source_file, output)) {
                excluded = true;
                break;
            }
        }
        if (excluded) continue;
        if (entry.kind == .directory) {
            try walker.enter(ctx.io, entry);
            continue;
        }
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!asset_glob.match(glob.pattern, entry.path).matches()) continue;
        // Do not follow directory symlinks, including cycles and output aliases.
        if (entry.kind == .sym_link and (try std.Io.Dir.cwd().statFile(ctx.io, source_file, .{})).kind != .file) continue;
        try matches.append(ctx.allocator, try ctx.allocator.dupe(u8, entry.path));
    }
    if (matches.items.len == 0) {
        ctx.writeStderr("hutch electrobun: copy glob matched no files: {s}/{s}\n", .{ glob.base, glob.pattern });
        return error.CopySourceMissing;
    }
    std.mem.sort([]const u8, matches.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    // Snapshot the selection before writing, and retain the same output path
    // checks as literal copies for every matched file.
    for (matches.items) |relative| {
        const source_file = try std.fs.path.join(ctx.allocator, &.{ source_root, relative });
        const destination = try safeOutputJoin(ctx, dest_path, relative);
        try copyPathWithin(ctx, app_dir, source_file, destination);
    }
}

test "copy globs preserve brace matches and literal copy behavior" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const project_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    for ([_][]const u8{ "src/nested", "assets", "build/app" }) |directory| try tmp.dir.createDirPath(io, directory);
    for ([_][]const u8{ "src/index.html", "src/.hidden.css", "src/nested/style.css", "src/nested/app.js", "assets/logo.txt" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = path });
    }
    const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"copy":{"src/**/*.{html,css}":"views","assets":"assets","src/nested/app.js":"renamed.js"}}}
    , .{});
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .project_root = project_root };
    const app_dir = try std.fs.path.join(allocator, &.{ project_root, "build", "app" });
    try copyStaticAssets(&ctx, config, app_dir);
    for ([_]struct { source: []const u8, destination: []const u8 }{
        .{ .source = "src/index.html", .destination = "build/app/views/index.html" },
        .{ .source = "src/.hidden.css", .destination = "build/app/views/.hidden.css" },
        .{ .source = "src/nested/style.css", .destination = "build/app/views/nested/style.css" },
        .{ .source = "assets/logo.txt", .destination = "build/app/assets/logo.txt" },
        .{ .source = "src/nested/app.js", .destination = "build/app/renamed.js" },
    }) |fixture| {
        const actual = try tmp.dir.readFileAlloc(io, fixture.destination, allocator, .limited(1024));
        try std.testing.expectEqualStrings(fixture.source, actual);
    }
    try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ app_dir, "views", "nested", "app.js" })));
    const roots = try collectWatchRoots(&ctx, config);
    const expected_root = try std.fs.path.join(allocator, &.{ project_root, "src" });
    var found_source_root = false;
    for (roots.items) |root| {
        try std.testing.expect(std.mem.indexOfAny(u8, root, "*?{") == null);
        if (outputPathsEqual(root, expected_root)) found_source_root = true;
    }
    try std.testing.expect(found_source_root);
}

test "copy globs support Windows separators and skip generated output" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const project_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    for ([_][]const u8{ "src/nested", "out/app", "dist" }) |directory| try tmp.dir.createDirPath(io, directory);
    for ([_][]const u8{ "src/root.css", "src/nested/theme.css", "root.html", "out/app/old.html", "dist/old.html" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = path });
    }
    const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"buildFolder":"out","artifactFolder":"dist","copy":{"src\\**\\*.css":"styles","**/*.html":"pages"}}}
    , .{});
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .project_root = project_root };
    const app_dir = try std.fs.path.join(allocator, &.{ project_root, "out", "app" });
    try copyStaticAssets(&ctx, config, app_dir);
    for ([_][]const u8{ "styles/root.css", "styles/nested/theme.css", "pages/root.html" }) |relative| {
        try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ app_dir, relative })));
    }
    try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ app_dir, "pages", "out" })));
    try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ app_dir, "pages", "dist" })));
    const glob = (try copyGlobSpec(allocator, "./src/page-[ab]?.{html,css}")).?;
    try std.testing.expectEqualStrings("src", glob.base);
    try std.testing.expect(asset_glob.match(glob.pattern, "page-a1.html").matches());
    try std.testing.expect(!asset_glob.match(glob.pattern, "nested/page-a1.html").matches());
    try std.testing.expect(!asset_glob.match(glob.pattern, "page-c1.html").matches());
}

test "copy globs avoid literal Windows filename probes for pattern characters" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const project_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    for ([_][]const u8{ "assets", "build/app" }) |directory| try tmp.dir.createDirPath(io, directory);
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/a.txt", .data = "MATCH" });
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/b.txt", .data = "OTHER" });
    const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"bun":{"entrypoint":"main/index.ts"},"copy":{
        \\  "assets/[?a].txt":"question", "assets/[*a].txt":"star",
        \\  "assets/[<a].txt":"less", "assets/[>a].txt":"greater",
        \\  "assets/[\"a].txt":"quote", "assets/[|a].txt":"pipe"
        \\}}}
    , .{});
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .project_root = project_root };
    const app_dir = try std.fs.path.join(allocator, &.{ project_root, "build", "app" });
    try copyStaticAssets(&ctx, config, app_dir);
    for ([_][]const u8{ "question", "star", "less", "greater", "quote", "pipe" }) |destination| {
        const matched_path = try std.fs.path.join(allocator, &.{ app_dir, destination, "a.txt" });
        try std.testing.expectEqualStrings("MATCH", try std.Io.Dir.cwd().readFileAlloc(io, matched_path, allocator, .limited(1024)));
        try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ app_dir, destination, "b.txt" })));
    }
    const roots = try collectWatchRoots(&ctx, config);
    const assets_root = try std.fs.path.join(allocator, &.{ project_root, "assets" });
    var found_assets_root = false;
    for (roots.items) |root| {
        if (outputPathsEqual(root, assets_root)) found_assets_root = true;
    }
    try std.testing.expect(found_assets_root);
    if (builtin.os.tag == .windows) {
        const literal_path = try std.fs.path.join(allocator, &.{ assets_root, "a.txt" });
        const extended_path = try std.fmt.allocPrint(allocator, "\\\\?\\{s}", .{literal_path});
        try std.testing.expect(copyLiteralSourceExists(io, extended_path));
    }
}

test "copy globs reject no matches and unsafe paths" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const project_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.ts", .data = "SOURCE" });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .project_root = project_root };
    const app_dir = try std.fs.path.join(allocator, &.{ project_root, "build", "app" });
    for ([_][]const u8{
        \\{"build":{"copy":{"src/**/*.html":"views"}}}
        ,
        \\{"build":{"copy":{"missing/**/*.html":"views"}}}
        ,
    }) |json| {
        const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        try std.testing.expectError(error.CopySourceMissing, copyStaticAssets(&ctx, config, app_dir));
    }
    const unsafe = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"copy":{"src/**/*.ts":"../escape"}}}
    , .{});
    try std.testing.expectError(error.UnsafeOutputPath, copyStaticAssets(&ctx, unsafe, app_dir));
    for ([_][]const u8{ "../**/*.html", "/tmp/*.html", "C:\\src\\*.html", "src/../*.html" }) |pattern| {
        try std.testing.expectError(error.UnsafeOutputPath, copyGlobSpec(allocator, pattern));
    }
    const colon_pattern = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"copy":{"src/[a:].txt":"views"}}}
    , .{});
    try std.testing.expectError(error.UnsafeOutputPath, copyStaticAssets(&ctx, colon_pattern, app_dir));
    try std.testing.expectError(error.UnsafeOutputPath, collectWatchRoots(&ctx, colon_pattern));
    try std.testing.expectError(error.InvalidCopyGlob, copyGlobSpec(allocator, "!src/**/*.html"));
    try std.testing.expect(!pathExists(io, app_dir));
}

test "copy globs watch newly added files below their literal source prefix" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const project_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    try tmp.dir.createDirPath(io, "assets/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/first.css", .data = "first" });
    const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"bun":{"entrypoint":"main/index.ts"},"copy":{"assets/**/*.css":"styles"}}}
    , .{});
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var init: std.process.Init = undefined;
    init.gpa = std.testing.allocator;
    const ctx = Context{ .init = init, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .project_root = project_root };
    const before = try watchSignature(&ctx, config);
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/nested/added.css", .data = "new stylesheet" });
    const after = try watchSignature(&ctx, config);
    try std.testing.expect(before != after);
    try std.testing.expectEqual(after, try watchSignature(&ctx, config));
}

test "copy globs preserve literal metacharacter paths and watch roots" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const project_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    for ([_][]const u8{ "assets[1]", "docs{old}", "build/app" }) |directory| try tmp.dir.createDirPath(io, directory);
    for ([_][]const u8{ "assets[1]/icon[2].png", "assets[1]/theme{old}.css", "docs{old}/readme.txt" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = path });
    }
    const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"bun":{"entrypoint":"main/index.ts"},"copy":{"assets[1]/icon[2].png":"renamed.png","assets[1]/theme{old}.css":"style.css","docs{old}":"docs"}}}
    , .{});
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .project_root = project_root };
    const app_dir = try std.fs.path.join(allocator, &.{ project_root, "build", "app" });
    try copyStaticAssets(&ctx, config, app_dir);
    for ([_]struct { source: []const u8, destination: []const u8 }{
        .{ .source = "assets[1]/icon[2].png", .destination = "build/app/renamed.png" },
        .{ .source = "assets[1]/theme{old}.css", .destination = "build/app/style.css" },
        .{ .source = "docs{old}/readme.txt", .destination = "build/app/docs/readme.txt" },
    }) |fixture| {
        try std.testing.expectEqualStrings(fixture.source, try tmp.dir.readFileAlloc(io, fixture.destination, allocator, .limited(1024)));
    }
    const roots = try collectWatchRoots(&ctx, config);
    const literal_parent = try std.fs.path.join(allocator, &.{ project_root, "assets[1]" });
    var found_literal_parent = false;
    for (roots.items) |root| {
        if (outputPathsEqual(root, literal_parent)) found_literal_parent = true;
    }
    try std.testing.expect(found_literal_parent);
}

test "copy globs do not negate filenames after removing a directory prefix" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const project_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    for ([_][]const u8{ "assets", "build/app" }) |directory| try tmp.dir.createDirPath(io, directory);
    for ([_][]const u8{ "assets/!keep.txt", "assets/ordinary.txt", "assets/other.css", "assets/.env" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = path });
    }
    const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"copy":{"assets/!*.txt":"selected"}}}
    , .{});
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .project_root = project_root };
    const app_dir = try std.fs.path.join(allocator, &.{ project_root, "build", "app" });
    try copyStaticAssets(&ctx, config, app_dir);
    try std.testing.expectEqualStrings("assets/!keep.txt", try tmp.dir.readFileAlloc(io, "build/app/selected/!keep.txt", allocator, .limited(1024)));
    for ([_][]const u8{ "ordinary.txt", "other.css", ".env" }) |name| {
        try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ app_dir, "selected", name })));
    }
}

test "copy globs reject directory aliases in their base but allow a project root alias" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{ "real/assets/nested", "real/build/app" }) |directory| try tmp.dir.createDirPath(io, directory);
    try tmp.dir.writeFile(io, .{ .sub_path = "real/assets/nested/theme.css", .data = "SOURCE" });
    try tmp.dir.writeFile(io, .{ .sub_path = "real/build/app/generated.css", .data = "GENERATED" });
    for ([_]struct { target: []const u8, link: []const u8 }{
        .{ .target = "build", .link = "real/build-alias" },
        .{ .target = "assets", .link = "real/assets-alias" },
        .{ .target = "../build", .link = "real/assets/output-link" },
        .{ .target = "real", .link = "project-alias" },
    }) |alias| {
        tmp.dir.symLink(io, alias.target, alias.link, .{ .is_directory = true }) catch |err| {
            if (builtin.os.tag == .windows and (err == error.AccessDenied or err == error.PermissionDenied)) return error.SkipZigTest;
            return err;
        };
    }
    const project_root = try tmp.dir.realPathFileAlloc(io, "real", allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{ .init = undefined, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .project_root = project_root };
    const app_dir = try std.fs.path.join(allocator, &.{ project_root, "build", "app" });
    for ([_][]const u8{
        \\{"build":{"copy":{"build-alias/**/*.css":"copied"}}}
        ,
        \\{"build":{"copy":{"assets-alias/nested/*.css":"copied"}}}
        ,
    }) |json| {
        const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        try std.testing.expectError(error.CopyGlobDirectorySymlink, copyStaticAssets(&ctx, config, app_dir));
        try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ app_dir, "copied" })));
    }
    var aliased_ctx = ctx;
    const fixture_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    aliased_ctx.project_root = try std.fs.path.join(allocator, &.{ fixture_root, "project-alias" });
    const aliased_app_dir = try std.fs.path.join(allocator, &.{ aliased_ctx.project_root, "build", "app" });
    const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"copy":{"assets/**/*.css":"copied"}}}
    , .{});
    try copyStaticAssets(&aliased_ctx, config, aliased_app_dir);
    try std.testing.expectEqualStrings("SOURCE", try tmp.dir.readFileAlloc(io, "real/build/app/copied/nested/theme.css", allocator, .limited(1024)));
    try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ app_dir, "copied", "output-link" })));
}

fn appendSharedEsbuildOptions(
    ctx: *const Context,
    spec: *std.json.ObjectMap,
    object: std.json.ObjectMap,
    comptime kind: enum { main, view },
) !void {
    if (getBoolFieldFromObject(object, "minify")) {
        try spec.put(ctx.allocator, "minify", .{ .bool = true });
    }

    if (getValueFieldFromObject(object, "sourcemap")) |value| {
        switch (value) {
            .bool, .string => try spec.put(ctx.allocator, "sourcemap", value),
            else => {},
        }
    }

    if (kind == .view) {
        if (getStringFieldFromObject(object, "format")) |format| {
            try spec.put(ctx.allocator, "format", .{ .string = format });
        }
    }

    if (getValueFieldFromObject(object, "target")) |value| {
        switch (value) {
            .string, .array => try spec.put(ctx.allocator, "target", value),
            else => {},
        }
    }

    if (getValueFieldFromObject(object, "external")) |value| {
        if (value == .array) try spec.put(ctx.allocator, "external", value);
    }

    if (getValueFieldFromObject(object, "define")) |value| {
        if (value == .object) try spec.put(ctx.allocator, "define", value);
    }

    if (getValueFieldFromObject(object, "alias")) |value| {
        if (value == .object) try spec.put(ctx.allocator, "alias", value);
    }
}

fn addElectrobunImportAliases(
    ctx: *const Context,
    platform_paths: PlatformPaths,
    spec: *std.json.ObjectMap,
    main_process: ?MainProcess,
    use_runtime_sdk_aliases: bool,
) !void {
    const devkit = platform_paths.devkit orelse return error.ElectrobunDevkitNotResolved;
    const projection = platform_paths.projection orelse return error.ElectrobunDevkitNotProjected;
    const default_main_sdk = devkit.sdks.javascript.main;
    const default_view_sdk = devkit.sdks.javascript.browser;

    var alias: std.json.ObjectMap = .empty;
    try putElectrobunManifestAliases(
        ctx.allocator,
        &alias,
        projection.package_root,
        devkit.sdks.javascript.relative_root,
        devkit.sdks.javascript.exports,
    );

    if (use_runtime_sdk_aliases) {
        const main_sdk = (try optionalEnvProjectPath(ctx, "DASH_RUNTIME_SDK_MAIN_MODULE")) orelse
            (try optionalEnvProjectPath(ctx, "DASH_RUNTIME_SDK_BUN_MODULE"));
        if (main_sdk) |runtime_main_sdk| {
            try overrideElectrobunSdkRootAliases(
                ctx.allocator,
                &alias,
                devkit.sdks.javascript.exports,
                default_main_sdk,
                runtime_main_sdk,
            );
        }
        if (try optionalEnvProjectPath(ctx, "DASH_RUNTIME_SDK_VIEW_MODULE")) |runtime_view_sdk| {
            try overrideElectrobunSdkRootAliases(
                ctx.allocator,
                &alias,
                devkit.sdks.javascript.exports,
                default_view_sdk,
                runtime_view_sdk,
            );
        }
    }

    // Both supported build runtimes resolve their own Bun/Node built-ins.
    // Only Electrobun SDK imports need filesystem aliases here.
    _ = main_process;

    if (getValueFieldFromObject(spec.*, "alias")) |existing_alias| {
        if (existing_alias == .object) {
            var it = existing_alias.object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* == .string) {
                    try alias.put(ctx.allocator, entry.key_ptr.*, entry.value_ptr.*);
                }
            }
        }
    }

    try spec.put(ctx.allocator, "alias", .{ .object = alias });
}

fn putElectrobunManifestAliases(
    allocator: std.mem.Allocator,
    alias: *std.json.ObjectMap,
    projection_root: []const u8,
    source_root: []const u8,
    exports: []const electrobun_devkit.JavaScriptExport,
) !void {
    for (exports) |item| {
        const specifier = if (std.mem.eql(u8, item.specifier, "."))
            "electrobun"
        else if (std.mem.startsWith(u8, item.specifier, "./") and item.specifier.len > 2)
            try std.mem.concat(allocator, u8, &.{ "electrobun/", item.specifier[2..] })
        else
            return error.InvalidElectrobunDevkitManifest;
        try alias.put(
            allocator,
            specifier,
            .{ .string = try electrobun_devkit.projectedJavaScriptPath(
                allocator,
                projection_root,
                source_root,
                item.relative_path,
            ) },
        );
    }
}

fn overrideElectrobunSdkRootAliases(
    allocator: std.mem.Allocator,
    alias: *std.json.ObjectMap,
    exports: []const electrobun_devkit.JavaScriptExport,
    manifest_root: []const u8,
    runtime_root: []const u8,
) !void {
    for (exports) |item| {
        if (!std.mem.eql(u8, item.absolute_path, manifest_root)) continue;
        const specifier = if (std.mem.eql(u8, item.specifier, "."))
            "electrobun"
        else
            try std.mem.concat(allocator, u8, &.{ "electrobun/", item.specifier[2..] });
        try alias.put(allocator, specifier, .{ .string = runtime_root });
    }
}

test "Electrobun build aliases include every manifest export" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const projection_root = "/project/.hutch/devkit";
    var aliases: std.json.ObjectMap = .empty;
    const exports = [_]electrobun_devkit.JavaScriptExport{
        .{ .specifier = ".", .relative_path = "js-sdk/main.ts", .absolute_path = "/sdk/main.ts" },
        .{ .specifier = "./main/ui", .relative_path = "js-sdk/main/ui.ts", .absolute_path = "/sdk/main/ui.ts" },
        .{ .specifier = "./browser/ui", .relative_path = "js-sdk/browser/ui.ts", .absolute_path = "/sdk/browser/ui.ts" },
    };
    try putElectrobunManifestAliases(
        arena.allocator(),
        &aliases,
        projection_root,
        "js-sdk",
        &exports,
    );

    for ([_][2][]const u8{
        .{ "electrobun", "main.ts" },
        .{ "electrobun/main/ui", "main/ui.ts" },
        .{ "electrobun/browser/ui", "browser/ui.ts" },
    }) |expected| {
        const value = aliases.get(expected[0]) orelse return error.MissingElectrobunAlias;
        const expected_path = try std.fs.path.join(
            arena.allocator(),
            &.{ projection_root, "api", expected[1] },
        );
        try std.testing.expectEqualStrings(expected_path, value.string);
    }
}

test "Electrobun runtime SDK overrides are limited to manifest root exports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var aliases: std.json.ObjectMap = .empty;
    const exports = [_]electrobun_devkit.JavaScriptExport{
        .{ .specifier = ".", .relative_path = "api/main.ts", .absolute_path = "/sdk/main.ts" },
        .{ .specifier = "./main", .relative_path = "api/main.ts", .absolute_path = "/sdk/main.ts" },
        .{ .specifier = "./main/ui", .relative_path = "api/main/ui.ts", .absolute_path = "/sdk/main/ui.ts" },
    };
    const projection_root = "/project/.hutch/devkit";
    try putElectrobunManifestAliases(
        arena.allocator(),
        &aliases,
        projection_root,
        "api",
        &exports,
    );
    try overrideElectrobunSdkRootAliases(arena.allocator(), &aliases, &exports, "/sdk/main.ts", "/runtime/main.ts");

    try std.testing.expectEqualStrings("/runtime/main.ts", aliases.get("electrobun").?.string);
    try std.testing.expectEqualStrings("/runtime/main.ts", aliases.get("electrobun/main").?.string);
    const expected_main_ui = try std.fs.path.join(
        arena.allocator(),
        &.{ projection_root, "api", "main/ui.ts" },
    );
    try std.testing.expectEqualStrings(expected_main_ui, aliases.get("electrobun/main/ui").?.string);
}

fn optionalEnvProjectPath(ctx: *const Context, name: []const u8) !?[]const u8 {
    const raw = ctx.environ_map.get(name) orelse return null;
    const value = std.mem.trim(u8, raw, " \r\n\t");
    if (value.len == 0) return null;
    return try absoluteProjectPath(ctx, value);
}

// A selected process runtime is borrowed from the command dispatcher. Tests
// and standalone contexts may resolve one locally; only that local resolution
// owns a lease which this call must close.
fn resolveHelperRuntime(ctx: *const Context) !runtime_resolver.Selected {
    if (ctx.helper_runtime) |selected| {
        var borrowed = selected;
        borrowed.lease = null;
        return borrowed;
    }
    return runtime_resolver.resolveSelected(ctx.init, ctx.allocator, &.{});
}

fn runJavaScriptBuild(ctx: *const Context, spec: *std.json.ObjectMap, build_env: BuildEnvironment) !void {
    const runtime = try resolveHelperRuntime(ctx);
    defer runtime.close(ctx.io);
    // Bun 1.5 defaults to production even with NODE_ENV=development.
    // Only the Bun helper accepts this option. Keep Cottontail's spec unchanged.
    if (runtime.kind == .bun) try spec.put(ctx.allocator, "development", .{ .bool = build_env == .dev });

    const tmp_dir = try ensureCliTempDir(ctx);
    const helper_path = try std.fs.path.join(ctx.allocator, &.{ tmp_dir, "javascript-build-helper.mjs" });
    const spec_path = try std.fs.path.join(ctx.allocator, &.{ tmp_dir, "javascript-build-spec.json" });
    const spec_json = try std.json.Stringify.valueAlloc(ctx.allocator, std.json.Value{ .object = spec.* }, .{});
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = helper_path, .data = build_helper_template });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = spec_path, .data = spec_json });

    const result = try std.process.run(ctx.allocator, ctx.io, .{
        .argv = &[_][]const u8{ runtime.executable, helper_path, spec_path },
        .cwd = .{ .path = ctx.project_root },
        .environ_map = ctx.environ_map,
        .create_no_window = true,
    });
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);

    if (termExitCode(result.term) != 0) {
        if (result.stdout.len > 0) ctx.writeStdout("{s}", .{result.stdout});
        if (result.stderr.len > 0) ctx.writeStderr("{s}", .{result.stderr});
        return error.JavaScriptBuildFailed;
    }
}

fn copyPath(ctx: *const Context, source_path: []const u8, dest_path: []const u8) !void {
    try ensureOutputTargetWithin(ctx, ctx.project_root, dest_path);
    if (std.Io.Dir.cwd().statFile(ctx.io, source_path, .{})) |stat| {
        switch (stat.kind) {
            .file, .sym_link => {
                try ensureParentDir(ctx, dest_path);
                try std.Io.Dir.copyFileAbsolute(source_path, dest_path, ctx.io, .{});
                return;
            },
            .directory => {
                try std.Io.Dir.cwd().createDirPath(ctx.io, dest_path);
                var src_dir = try std.Io.Dir.openDirAbsolute(ctx.io, source_path, .{ .iterate = true });
                defer src_dir.close(ctx.io);

                var walker = try src_dir.walk(ctx.allocator);
                defer walker.deinit();

                while (try walker.next(ctx.io)) |entry| {
                    const target_path = try std.fs.path.join(ctx.allocator, &.{ dest_path, entry.path });
                    try ensureOutputTargetWithin(ctx, ctx.project_root, target_path);
                    switch (entry.kind) {
                        .directory => try std.Io.Dir.cwd().createDirPath(ctx.io, target_path),
                        .file, .sym_link => {
                            const source_file = try std.fs.path.join(ctx.allocator, &.{ source_path, entry.path });
                            try ensureParentDir(ctx, target_path);
                            try std.Io.Dir.copyFileAbsolute(source_file, target_path, ctx.io, .{});
                        },
                        else => {},
                    }
                }
                return;
            },
            else => return,
        }
    } else |_| {
        ctx.writeStderr("hutch electrobun: required source is missing: {s}\n", .{source_path});
        return error.CopySourceMissing;
    }
}

fn copyPathWithin(
    ctx: *const Context,
    intended_root: []const u8,
    source_path: []const u8,
    dest_path: []const u8,
) !void {
    try ensureOutputTargetWithin(ctx, intended_root, dest_path);
    try copyPath(ctx, source_path, dest_path);
}

fn ensureParentDir(ctx: *const Context, path: []const u8) !void {
    try ensureOutputTargetWithin(ctx, ctx.project_root, path);
    const parent = std.fs.path.dirname(path) orelse return;
    try std.Io.Dir.cwd().createDirPath(ctx.io, parent);
    try ensureOutputTargetWithin(ctx, ctx.project_root, path);
}

fn createOutputDirWithin(
    ctx: *const Context,
    intended_root: []const u8,
    absolute_path: []const u8,
) !void {
    try ensureOutputTargetWithin(ctx, ctx.project_root, absolute_path);
    try ensureOutputTargetWithin(ctx, intended_root, absolute_path);
    try std.Io.Dir.cwd().createDirPath(ctx.io, absolute_path);
    try ensureOutputTargetWithin(ctx, ctx.project_root, absolute_path);
    try ensureOutputTargetWithin(ctx, intended_root, absolute_path);
}

fn deleteTreeWithin(
    ctx: *const Context,
    intended_root: []const u8,
    absolute_path: []const u8,
) !void {
    try ensureOutputTargetWithin(ctx, ctx.project_root, absolute_path);
    try ensureOutputTargetWithin(ctx, intended_root, absolute_path);
    if (pathExists(ctx.io, absolute_path)) {
        try std.Io.Dir.cwd().deleteTree(ctx.io, absolute_path);
    }
}

fn recreateDirWithin(
    ctx: *const Context,
    intended_root: []const u8,
    absolute_path: []const u8,
) !void {
    try deleteTreeWithin(ctx, intended_root, absolute_path);
    try createOutputDirWithin(ctx, intended_root, absolute_path);
}

fn ensureCliTempDir(ctx: *const Context) ![]const u8 {
    const tmp_dir = try cliTempDir(ctx);
    try createOutputDirWithin(ctx, ctx.project_root, tmp_dir);
    return tmp_dir;
}

fn cliTempDir(ctx: *const Context) ![]const u8 {
    const process_id = switch (builtin.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        else => @as(u64, @intCast(std.posix.system.getpid())),
    };
    const process_dir = try std.fmt.allocPrint(ctx.allocator, "{d}", .{process_id});
    return std.fs.path.join(ctx.allocator, &.{ ctx.project_root, ".cottontail-tmp", "electrobun", process_dir });
}

fn cleanupCliTempDir(ctx: *const Context) void {
    const tmp_dir = cliTempDir(ctx) catch return;
    deleteTreeWithin(ctx, ctx.project_root, tmp_dir) catch {};
}

fn singleValueArray(allocator: std.mem.Allocator, value: std.json.Value) !std.json.Array {
    const items = try allocator.alloc(std.json.Value, 1);
    items[0] = value;
    return .fromOwnedSlice(allocator, items);
}

fn addExternalStrings(ctx: *const Context, spec: *std.json.ObjectMap, values: []const []const u8) !void {
    const existing = spec.get("external");
    const existing_items = if (existing != null and existing.? == .array) existing.?.array.items else &[_]std.json.Value{};
    const items = try ctx.allocator.alloc(std.json.Value, existing_items.len + values.len);

    for (existing_items, 0..) |item, index| {
        items[index] = item;
    }
    for (values, 0..) |value, index| {
        items[existing_items.len + index] = .{ .string = value };
    }

    try spec.put(ctx.allocator, "external", .{ .array = .fromOwnedSlice(ctx.allocator, items) });
}

fn findConfigPath(ctx: *const Context) ?[]const u8 {
    const candidates = [_][]const u8{
        "electrobun.config.ts",
        "electrobun.config.mts",
        "electrobun.config.js",
        "electrobun.config.mjs",
    };

    for (candidates) |candidate| {
        const absolute = std.fs.path.join(ctx.allocator, &.{ ctx.project_root, candidate }) catch continue;
        if (pathExists(ctx.io, absolute)) return absolute;
    }

    return null;
}

fn resolveMainEntrypoint(ctx: *const Context, root: std.json.Value, main_process: MainProcess) ![]const u8 {
    const build = getObjectField(root, "build") orelse return error.InvalidConfig;

    const relative = switch (main_process) {
        .cottontail => blk: {
            if (getObjectFieldFromObject(build, "cottontail")) |object| {
                if (getStringFieldFromObject(object, "entrypoint")) |path| break :blk path;
            }
            if (getObjectFieldFromObject(build, "main")) |object| {
                if (getStringFieldFromObject(object, "entrypoint")) |path| break :blk path;
            }
            if (getObjectFieldFromObject(build, "bun")) |object| {
                if (getStringFieldFromObject(object, "entrypoint")) |path| break :blk path;
            }
            break :blk "src/main.ts";
        },
        .bun => blk: {
            if (getObjectFieldFromObject(build, "bun")) |object| {
                if (getStringFieldFromObject(object, "entrypoint")) |path| break :blk path;
            }
            break :blk "src/bun/index.ts";
        },
        .spark => if (getObjectFieldFromObject(build, "spark")) |spark| getStringFieldFromObject(spark, "entrypoint") orelse "main.ts" else "main.ts",
        .hop => if (getObjectFieldFromObject(build, "hop")) |hop| getStringFieldFromObject(hop, "entrypoint") orelse "src/hop/main.ts" else "src/hop/main.ts",
        .zig => return error.ZigUsesProjectBuildFile,
        .rust => return error.RustUsesCargoManifest,
        .go => return error.GoMainProcessUsesPackage,
        .odin => blk: {
            if (getObjectFieldFromObject(build, "odin")) |object| {
                if (getStringFieldFromObject(object, "entrypoint")) |path| break :blk path;
            }
            break :blk "src/odin/main.odin";
        },
    };

    return absoluteProjectPath(ctx, relative);
}

fn absoluteProjectPath(ctx: *const Context, relative_or_absolute: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(relative_or_absolute)) {
        return relative_or_absolute;
    }
    return std.fs.path.join(ctx.allocator, &.{ ctx.project_root, relative_or_absolute });
}

fn validateSafeOutputSegment(value: []const u8) !void {
    if (value.len == 0 or
        std.mem.eql(u8, value, ".") or
        std.mem.eql(u8, value, "..") or
        value[value.len - 1] == ' ' or
        value[value.len - 1] == '.')
    {
        return error.UnsafeOutputPath;
    }
    for (value) |byte| {
        if (byte <= 31 or byte == 127 or byte == '/' or byte == '\\' or byte == ':') {
            return error.UnsafeOutputPath;
        }
    }
    if (isWindowsDeviceOutputSegment(value)) return error.UnsafeOutputPath;
}

fn isWindowsDeviceOutputSegment(value: []const u8) bool {
    const extension = std.mem.indexOfScalar(u8, value, '.') orelse value.len;
    const base = std.mem.trimEnd(u8, value[0..extension], " .");
    inline for (.{ "CON", "PRN", "AUX", "NUL" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(base, reserved)) return true;
    }
    if (base.len == 4 and base[3] >= '1' and base[3] <= '9') {
        return std.ascii.eqlIgnoreCase(base[0..3], "COM") or
            std.ascii.eqlIgnoreCase(base[0..3], "LPT");
    }
    return false;
}

fn validateSafeRelativeOutputPath(value: []const u8) !void {
    if (value.len == 0 or
        std.fs.path.isAbsolutePosix(value) or
        std.fs.path.isAbsoluteWindows(value) or
        (value.len >= 2 and value[1] == ':'))
    {
        return error.UnsafeOutputPath;
    }

    var components = std.mem.splitAny(u8, value, "/\\");
    var count: usize = 0;
    while (components.next()) |component| {
        try validateSafeOutputSegment(component);
        count += 1;
    }
    if (count == 0) return error.UnsafeOutputPath;
}

fn safeOutputJoin(
    ctx: *const Context,
    intended_root: []const u8,
    relative_path: []const u8,
) ![]const u8 {
    try validateSafeRelativeOutputPath(relative_path);
    const target = try std.fs.path.join(ctx.allocator, &.{ intended_root, relative_path });
    try ensureLexicalOutputDescendant(ctx, intended_root, target);
    return target;
}

fn outputPathsEqual(lhs: []const u8, rhs: []const u8) bool {
    return if (builtin.os.tag == .windows)
        std.ascii.eqlIgnoreCase(lhs, rhs)
    else
        std.mem.eql(u8, lhs, rhs);
}

fn outputPathHasParent(child: []const u8, parent: []const u8) bool {
    if (child.len <= parent.len or !outputPathsEqual(child[0..parent.len], parent)) return false;
    return std.fs.path.isSep(child[parent.len]);
}

fn resolvedOutputPaths(
    ctx: *const Context,
    intended_root: []const u8,
    target: []const u8,
) !struct { root: []const u8, target: []const u8 } {
    const canonical_cwd = try std.Io.Dir.cwd().realPathFileAlloc(ctx.io, ".", ctx.allocator);
    const root = try std.fs.path.resolve(ctx.allocator, &.{ canonical_cwd, intended_root });
    const resolved_target = try std.fs.path.resolve(ctx.allocator, &.{ canonical_cwd, target });
    if (!outputPathHasParent(resolved_target, root)) return error.UnsafeOutputPath;
    return .{ .root = root, .target = resolved_target };
}

fn ensureLexicalOutputDescendant(
    ctx: *const Context,
    intended_root: []const u8,
    target: []const u8,
) !void {
    _ = try resolvedOutputPaths(ctx, intended_root, target);
}

fn ensureOutputTargetWithin(
    ctx: *const Context,
    intended_root: []const u8,
    target: []const u8,
) !void {
    const resolved = try resolvedOutputPaths(ctx, intended_root, target);
    const canonical_root = std.Io.Dir.cwd().realPathFileAlloc(
        ctx.io,
        resolved.root,
        ctx.allocator,
    ) catch return error.UnsafeOutputPath;
    const relative = try std.fs.path.relative(
        ctx.allocator,
        resolved.root,
        null,
        resolved.root,
        resolved.target,
    );

    var current = canonical_root[0..canonical_root.len];
    var missing_ancestor = false;
    var components = std.fs.path.componentIterator(relative);
    while (components.next()) |component| {
        current = try std.fs.path.join(ctx.allocator, &.{ current, component.name });
        if (missing_ancestor) continue;

        const stat = std.Io.Dir.cwd().statFile(ctx.io, current, .{
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.FileNotFound => {
                missing_ancestor = true;
                continue;
            },
            else => return err,
        };
        if (stat.kind == .sym_link) return error.UnsafeOutputPath;
        const canonical_current = std.Io.Dir.cwd().realPathFileAlloc(
            ctx.io,
            current,
            ctx.allocator,
        ) catch return error.UnsafeOutputPath;
        if (!outputPathsEqual(current, canonical_current)) return error.UnsafeOutputPath;
    }
}

fn validateOutputConfiguration(ctx: *const Context, config: CommandContext) !void {
    const build = getObjectField(config.root, "build") orelse return error.InvalidConfig;
    try validateSafeRelativeOutputPath(getStringFieldFromObject(build, "buildFolder") orelse "build");
    try validateSafeRelativeOutputPath(getStringFieldFromObject(build, "artifactFolder") orelse "artifacts");

    try validateSafeOutputSegment(try getAppName(ctx, config.root));
    _ = try artifactAppFileName(ctx, config);
    _ = try bundleDisplayName(ctx, config);

    if (getObjectFieldFromObject(build, "carrot")) |carrot| {
        try validateSafeOutputSegment(getStringFieldFromObject(carrot, "id") orelse return error.InvalidConfig);
    }
    if (getObjectFieldFromObject(build, "views")) |views| {
        var it = views.iterator();
        while (it.next()) |entry| try validateSafeRelativeOutputPath(entry.key_ptr.*);
    }
    if (getObjectFieldFromObject(build, "copy")) |copy| {
        var it = copy.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == .string) try validateSafeRelativeOutputPath(entry.value_ptr.*.string);
        }
    }
    if (flatpakEnabled(config.root)) {
        try validateSafeOutputSegment(try getAppIdentifier(ctx, config));
        try validateSafeRelativeOutputPath(flatpakConfigString(config.root, "outputPath", "flatpak"));
    }
}

test "output configuration accepts nested paths and rejects traversal-capable fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    const project_root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    const ctx = Context{
        .init = undefined,
        .io = std.testing.io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = project_root,
    };

    const valid_json =
        \\{
        \\  "app":{"name":"Safe App","identifier":"com.example.safe","version":"1.0.0"},
        \\  "build":{
        \\    "buildFolder":"build/matrix/zig-0.15",
        \\    "artifactFolder":"artifacts/matrix/zig-0.15",
        \\    "views":{"playgrounds/file-dialog":{}},
        \\    "copy":{"src/index.html":"views/playgrounds/file-dialog/index.html"},
        \\    "carrot":{"id":"com.example.carrot"},
        \\    "linux":{"flatpak":{"enabled":true,"outputPath":"flatpak/canary"}}
        \\  }
        \\}
    ;
    const valid_root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, valid_json, .{});
    try validateOutputConfiguration(&ctx, .{
        .raw_json = valid_json,
        .root = valid_root,
        .build_env = .stable,
    });

    const cases = [_][]const u8{
        \\{"app":{"name":"Safe","identifier":"com.example.safe","version":"1"},"build":{"buildFolder":"."}}
        ,
        \\{"app":{"name":"Safe","identifier":"com.example.safe","version":"1"},"build":{"artifactFolder":"../outside"}}
        ,
        \\{"app":{"name":"../Outside","identifier":"com.example.safe","version":"1"},"build":{}}
        ,
        \\{"app":{"name":"Bad\\\\Name","identifier":"com.example.safe","version":"1"},"build":{}}
        ,
        \\{"app":{"name":"Safe","identifier":"com.example.safe","version":"1"},"build":{"carrot":{"id":"../outside"}}}
        ,
        \\{"app":{"name":"Safe","identifier":"com.example.safe","version":"1"},"build":{"views":{"../outside":{}}}}
        ,
        \\{"app":{"name":"Safe","identifier":"com.example.safe","version":"1"},"build":{"copy":{"src/file":"views/../../outside"}}}
        ,
        \\{"app":{"name":"Safe","identifier":"com.example.safe","version":"1"},"build":{"linux":{"flatpak":{"enabled":true,"outputPath":"/tmp/outside"}}}}
        ,
        \\{"app":{"name":"Safe","identifier":"com/example/safe","version":"1"},"build":{"linux":{"flatpak":{"enabled":true}}}}
        ,
    };
    for (cases) |config_json| {
        const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, config_json, .{});
        try std.testing.expectError(error.UnsafeOutputPath, validateOutputConfiguration(&ctx, .{
            .raw_json = config_json,
            .root = root,
            .build_env = .stable,
        }));
    }

    for ([_][]const u8{ "", ".", "..", ". ", ".. ", "a/../b", "a\\..\\b", "/tmp/out", "C:\\out", "C:out", "safe/file:stream" }) |path| {
        try std.testing.expectError(error.UnsafeOutputPath, validateSafeRelativeOutputPath(path));
    }
    for ([_][]const u8{ "line\nbreak", "tab\tname", "delete\x7fbyte" }) |name| {
        try std.testing.expectError(error.UnsafeOutputPath, validateSafeOutputSegment(name));
    }

    for ([_][]const u8{
        "CON",              "con.txt",  "PrN.tar.gz", "aux",      "NUL.json",
        "COM1",             "com9.log", "LPT1",       "lPt9.txt", "nested/CON.txt",
        "nested\\LPT2.log",
    }) |path| {
        try std.testing.expectError(error.UnsafeOutputPath, validateSafeRelativeOutputPath(path));
    }
    for ([_][]const u8{ "console", "conifer.txt", "COM0", "COM10", "LPT0", "LPT10" }) |path| {
        try validateSafeRelativeOutputPath(path);
    }
}

test "Electrobun build outputs cannot overlap the project state namespace" {
    const state = "/project/.hutch";
    try std.testing.expect(projectPathsOverlap(state, state));
    try std.testing.expect(projectPathsOverlap(state, "/project/.hutch/subdir"));
    try std.testing.expect(projectPathsOverlap(state, "/project"));
    try std.testing.expect(!projectPathsOverlap(state, "/project/.hutch-cache"));
    if (builtin.os.tag == .windows or builtin.os.tag == .macos) {
        try std.testing.expect(projectPathsOverlap(state, "/project/.HUTCH/subdir"));
    }
}

test "output mutation refuses project roots parents and symlink escapes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const project_root = try std.fs.path.join(allocator, &.{ root, "project" });
    const outside_root = try std.fs.path.join(allocator, &.{ root, "outside" });
    try std.Io.Dir.cwd().createDirPath(io, project_root);
    try std.Io.Dir.cwd().createDirPath(io, outside_root);
    const sentinel = try std.fs.path.join(allocator, &.{ outside_root, "sentinel.txt" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sentinel, .data = "KEEP" });

    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = project_root,
    };

    try std.testing.expectError(error.UnsafeOutputPath, recreateDirWithin(&ctx, project_root, project_root));
    try std.testing.expectError(error.UnsafeOutputPath, recreateDirWithin(&ctx, project_root, root));

    const build_link = try std.fs.path.join(allocator, &.{ project_root, "build" });
    try std.Io.Dir.cwd().symLink(io, outside_root, build_link, .{ .is_directory = true });
    const escaped_build = try std.fs.path.join(allocator, &.{ build_link, "stable" });
    try std.testing.expectError(error.UnsafeOutputPath, recreateDirWithin(&ctx, project_root, escaped_build));

    const output_root = try std.fs.path.join(allocator, &.{ project_root, "output" });
    try std.Io.Dir.cwd().createDirPath(io, output_root);
    const views_link = try std.fs.path.join(allocator, &.{ output_root, "views" });
    try std.Io.Dir.cwd().symLink(io, outside_root, views_link, .{ .is_directory = true });
    const source = try std.fs.path.join(allocator, &.{ project_root, "source.txt" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = source, .data = "SOURCE" });
    const escaped_copy = try std.fs.path.join(allocator, &.{ views_link, "copied.txt" });
    try std.testing.expectError(
        error.UnsafeOutputPath,
        copyPathWithin(&ctx, output_root, source, escaped_copy),
    );

    try std.testing.expect(pathExists(io, sentinel));
    try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ outside_root, "copied.txt" })));
}

fn buildOutputRoot(ctx: *const Context, config: CommandContext) ![]const u8 {
    const build = getObjectField(config.root, "build") orelse return error.InvalidConfig;
    const build_folder = getStringFieldFromObject(build, "buildFolder") orelse "build";
    const build_folder_root = try safeOutputJoin(ctx, ctx.project_root, build_folder);
    const prefix = try std.fmt.allocPrint(ctx.allocator, "{s}-{s}-{s}", .{
        buildEnvironmentName(config.build_env),
        osName(),
        ctx.target.archName(),
    });
    return safeOutputJoin(ctx, build_folder_root, prefix);
}

fn artifactOutputRoot(ctx: *const Context, root: std.json.Value) ![]const u8 {
    const build = getObjectField(root, "build") orelse return error.InvalidConfig;
    const artifact_folder = getStringFieldFromObject(build, "artifactFolder") orelse "artifacts";
    return safeOutputJoin(ctx, ctx.project_root, artifact_folder);
}

fn getMainProcess(root: std.json.Value) !MainProcess {
    const build = getObjectField(root, "build") orelse return .bun;
    const configured = build.get("mainProcess") orelse return if (build.get("spark") != null) .spark else if (build.get("hop") != null) .hop else .bun;
    if (configured != .string) return error.InvalidMainProcess;
    return std.meta.stringToEnum(MainProcess, configured.string) orelse
        error.UnsupportedMainProcess;
}

fn validateRemovedBunVersionConfig(root: std.json.Value) !void {
    const build = getObjectField(root, "build") orelse return;
    if (build.get("bunVersion") != null or build.get("bunnyBun") != null) {
        return error.LegacyBunVersionConfig;
    }
}

fn bunAotEnabled(root: std.json.Value) !bool {
    const build = getObjectField(root, "build") orelse return false;
    const bun = getObjectFieldFromObject(build, "bun") orelse return false;
    const option = bun.get("aot") orelse return false;
    if (option != .bool) return error.InvalidBunAot;
    if (!option.bool) return false;
    if (try getMainProcess(root) != .bun) return error.BunAotRequiresBun;
    // Bun's second pass bundles all static imports. Never silently pull an
    // explicitly externalized dependency back into the standalone executable.
    if (bun.get("external")) |external| {
        if (external != .array or external.array.items.len != 0) return error.BunAotExternalPackages;
    }
    return true;
}

fn validateBunAotToolchain(ctx: *const Context, root: std.json.Value, kit: electrobun_devkit.Resolution) !void {
    if (!ctx.target.isNative()) {
        ctx.writeStderr("hutch electrobun: build.bun.aot requires the host architecture. Build on {s} or disable AOT.\n", .{ctx.target.archName()});
        return error.UnsupportedCrossArchitectureBunAot;
    }
    if (!kit.supports_bun_aot or kit.runtime.bun != null) {
        ctx.writeStderr("hutch electrobun: this Electrobun devkit does not support build.bun.aot. Upgrade the devkit or disable AOT.\n", .{});
        return error.BunAotDevkitRequired;
    }
    const version = try configuredToolchainVersion(root, .bun, kit.toolchains.bun);
    const compiler = try std.SemanticVersion.parse(version);
    if (compiler.order(.{ .major = 1, .minor = 5, .patch = 0 }) == .lt) {
        ctx.writeStderr("hutch electrobun: build.bun.aot requires Bun 1.5.0 or newer, got {s}.\n", .{version});
        return error.BunAotCompilerRequired;
    }
}

fn checkBunAotMetadata(ctx: *const Context, resources: []const u8) !void {
    errdefer ctx.writeStderr("hutch electrobun: keep Resources/build.json below 10 KiB with mainProcess set to bun and bunAotVersion set to 1.\n", .{});
    const path = try std.fs.path.join(ctx.allocator, &.{ resources, "build.json" });
    defer ctx.allocator.free(path);
    try ensureOutputTargetWithin(ctx, ctx.project_root, path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.allocator, .limited(launcher_metadata_limit)) catch |err| switch (err) {
        error.StreamTooLong => return error.BunAotMetadataTooLarge,
        else => return err,
    };
    defer ctx.allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, ctx.allocator, bytes, .{});
    defer parsed.deinit();
    const process = getStringField(parsed.value, "mainProcess") orelse return error.InvalidBunAotMetadata;
    const marker = parsed.value.object.get("bunAotVersion") orelse return error.InvalidBunAotMetadata;
    if (!std.mem.eql(u8, process, "bun") or marker != .integer or marker.integer != 1) return error.InvalidBunAotMetadata;
}

fn mainProcessName(main_process: MainProcess) []const u8 {
    return switch (main_process) {
        .bun => "bun",
        .cottontail => "cottontail",
        .spark => "spark",
        .hop => "hop",
        .zig => "zig",
        .rust => "rust",
        .go => "go",
        .odin => "odin",
    };
}

fn getAppName(_: *const Context, root: std.json.Value) ![]const u8 {
    const app = getObjectField(root, "app") orelse return error.InvalidConfig;
    return getStringFieldFromObject(app, "name") orelse error.InvalidConfig;
}

fn getAppIdentifier(ctx: *const Context, config: CommandContext) ![]const u8 {
    const app = getObjectField(config.root, "app") orelse return error.InvalidConfig;
    const identifier = getStringFieldFromObject(app, "identifier") orelse return error.InvalidConfig;
    // Managed apps configure one base identity. Canary installs coexist with
    // stable installs, and the service validates this same derived identity.
    // Existing static-host apps retain their configured updater identity.
    if (config.build_env == .canary and releaseManagedConfig(config.root) != null) {
        return std.mem.concat(ctx.allocator, u8, &.{ identifier, ".canary" });
    }
    return identifier;
}

fn getAppVersion(_: *const Context, root: std.json.Value) ![]const u8 {
    const app = getObjectField(root, "app") orelse return error.InvalidConfig;
    return getStringFieldFromObject(app, "version") orelse error.InvalidConfig;
}

fn getObjectField(value: std.json.Value, field: []const u8) ?std.json.ObjectMap {
    if (value != .object) return null;
    return getObjectFieldFromObject(value.object, field);
}

fn getObjectFieldFromObject(object: std.json.ObjectMap, field: []const u8) ?std.json.ObjectMap {
    const value = object.get(field) orelse return null;
    if (value != .object) return null;
    return value.object;
}

fn getStringFieldFromObject(object: std.json.ObjectMap, field: []const u8) ?[]const u8 {
    const value = object.get(field) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn getBoolFieldFromObject(object: std.json.ObjectMap, field: []const u8) bool {
    const value = object.get(field) orelse return false;
    if (value != .bool) return false;
    return value.bool;
}

fn getValueFieldFromObject(object: std.json.ObjectMap, field: []const u8) ?std.json.Value {
    return object.get(field);
}

fn buildEnvironmentName(build_env: BuildEnvironment) []const u8 {
    return switch (build_env) {
        .dev => "dev",
        .canary => "canary",
        .stable => "stable",
    };
}

fn osName() []const u8 {
    return switch (builtin.os.tag) {
        .windows => "win",
        .macos => "macos",
        else => "linux",
    };
}

fn archName() []const u8 {
    return switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        else => "unknown",
    };
}

fn inheritCurrentEnvironmentFromContext(ctx: *const Context, env_map: *std.process.Environ.Map) !void {
    var it = ctx.environ_map.iterator();
    while (it.next()) |entry| {
        try env_map.put(entry.key_ptr.*, entry.value_ptr.*);
    }
    if (ctx.build_lock_key) |key| try env_map.put(build_lock_environment_variable, key);
}

fn watchSignature(parent: *const Context, root: std.json.Value) !u64 {
    return scanWatchRoots(parent, root, null);
}

fn scanWatchRoots(parent: *const Context, root: std.json.Value, visited_files: ?*usize) !u64 {
    // Roots, walker buffers, full file paths and ignore checks are scratch
    // allocations. Only the signature survives the poll, even on failure.
    var arena = std.heap.ArenaAllocator.init(parent.init.gpa);
    defer arena.deinit();
    var scan_ctx = parent.*;
    scan_ctx.allocator = arena.allocator();
    scan_ctx.init.arena = &arena;
    const ctx = &scan_ctx;
    var roots = try collectWatchRoots(ctx, root);
    defer roots.deinit(ctx.allocator);

    var hasher = std.hash.Wyhash.init(0);
    const build = getObjectField(root, "build") orelse return hasher.final();
    // Compare normalized host paths. Resolve once per root, not for every
    // file visited, and keep the original path for filesystem operations.
    const outputs = [_][]const u8{
        try std.fs.path.resolve(ctx.allocator, &.{ ctx.project_root, getStringFieldFromObject(build, "buildFolder") orelse "build" }),
        try std.fs.path.resolve(ctx.allocator, &.{ ctx.project_root, getStringFieldFromObject(build, "artifactFolder") orelse "artifacts" }),
    };
    for (roots.items) |root_path| {
        if (!pathExists(ctx.io, root_path)) continue;
        const normalized = try std.fs.path.resolve(ctx.allocator, &.{root_path});

        if (std.Io.Dir.cwd().statFile(ctx.io, root_path, .{})) |stat| {
            if (stat.kind == .file) {
                if (!shouldIgnoreWatchPath(ctx, build, outputs, normalized, .file)) {
                    hasher.update(normalized);
                    hasher.update(std.mem.asBytes(&stat.size));
                    hasher.update(std.mem.asBytes(&stat.mtime));
                }
                continue;
            }
        } else |_| {}

        // A helper or explicit watch root can itself be inside an excluded tree.
        if (shouldIgnoreWatchPath(ctx, build, outputs, normalized, .directory)) continue;
        var dir = try std.Io.Dir.openDirAbsolute(ctx.io, root_path, .{ .iterate = true });
        defer dir.close(ctx.io);

        var walker = try dir.walkSelectively(ctx.allocator);
        defer {
            while (walker.stack.items.len > 0) walker.leave(ctx.io);
            walker.deinit();
        }
        while (try walker.next(ctx.io)) |entry| {
            if (entry.kind != .file and entry.kind != .directory) continue;
            if (builtin.is_test and entry.kind == .file) {
                if (visited_files) |count| count.* += 1;
            }
            const full_path = try std.fs.path.join(ctx.allocator, &.{ normalized, entry.path });
            defer ctx.allocator.free(full_path);
            if (shouldIgnoreWatchPath(ctx, build, outputs, full_path, entry.kind)) continue;
            if (entry.kind == .directory) {
                try walker.enter(ctx.io, entry);
                continue;
            }
            const stat = entry.dir.statFile(ctx.io, entry.basename, .{}) catch continue;
            hasher.update(full_path);
            hasher.update(std.mem.asBytes(&stat.size));
            hasher.update(std.mem.asBytes(&stat.mtime));
        }
    }

    return hasher.final();
}

fn collectWatchRoots(ctx: *const Context, root: std.json.Value) !std.ArrayList([]const u8) {
    var roots: std.ArrayList([]const u8) = .empty;
    const build = getObjectField(root, "build") orelse return roots;

    const main_process = try getMainProcess(root);
    if (main_process == .zig) {
        try appendWatchRoot(ctx, &roots, try projectZigBuildFilePath(ctx.allocator, ctx.project_root));
        const zon_path = try std.fs.path.join(ctx.allocator, &.{ ctx.project_root, "build.zig.zon" });
        if (pathExists(ctx.io, zon_path)) try appendWatchRoot(ctx, &roots, zon_path);
        try appendWatchRoot(ctx, &roots, try std.fs.path.join(ctx.allocator, &.{ ctx.project_root, "src" }));
    } else if (main_process == .rust) {
        const project = try rustProject(ctx, root);
        try appendWatchRoot(ctx, &roots, dirnameOrSelf(project.manifest));
    } else if (main_process == .go) {
        const main_package = try configuredGoPackage(root);
        try appendWatchRoot(
            ctx,
            &roots,
            try absoluteGoPackagePath(ctx.allocator, ctx.project_root, main_package),
        );
        for ([_][]const u8{ "go.mod", "go.sum" }) |module_file| {
            const path = try std.fs.path.join(ctx.allocator, &.{ ctx.project_root, module_file });
            if (pathExists(ctx.io, path)) try appendWatchRoot(ctx, &roots, path);
        }
    } else {
        const main_entry = try resolveMainEntrypoint(ctx, root, main_process);
        try appendWatchRoot(ctx, &roots, dirnameOrSelf(main_entry));
    }

    if (getObjectFieldFromObject(build, "views")) |views| {
        var it = views.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .object) continue;
            const entrypoint = getStringFieldFromObject(entry.value_ptr.*.object, "entrypoint") orelse continue;
            try appendWatchRoot(ctx, &roots, dirnameOrSelf(try absoluteProjectPath(ctx, entrypoint)));
        }
    }

    if (getObjectFieldFromObject(build, "copy")) |copy| {
        var it = copy.iterator();
        while (it.next()) |entry| {
            const source_path = try absoluteProjectPath(ctx, entry.key_ptr.*);
            const glob_spec = if (copyLiteralSourceExists(ctx.io, source_path)) null else try copyGlobSpec(ctx.allocator, entry.key_ptr.*);
            if (glob_spec) |glob| {
                try appendWatchRoot(ctx, &roots, try absoluteProjectPath(ctx, glob.base));
            } else {
                try appendWatchRoot(ctx, &roots, dirnameOrSelf(source_path));
            }
        }
    }

    for (try resolveSidecars(ctx, root)) |plan| {
        const base = try absoluteProjectPath(ctx, plan.root);
        if (plan.runtime == .binary) {
            try appendWatchRoot(ctx, &roots, try std.fs.path.join(ctx.allocator, &.{ base, plan.binary }));
        } else {
            var child = ctx.*;
            child.project_root = base;
            const helper_roots = try collectWatchRoots(&child, plan.config);
            for (helper_roots.items) |path| try appendWatchRoot(ctx, &roots, path);
        }
        for (plan.files) |file| try appendWatchRoot(ctx, &roots, try std.fs.path.join(ctx.allocator, &.{ base, file }));
    }

    if (getValueFieldFromObject(build, "watch")) |watch_value| {
        if (watch_value == .array) {
            for (watch_value.array.items) |item| {
                if (item != .string) continue;
                try appendWatchRoot(ctx, &roots, dirnameOrSelf(try absoluteProjectPath(ctx, item.string)));
            }
        }
    }

    return roots;
}

fn appendWatchRoot(ctx: *const Context, roots: *std.ArrayList([]const u8), path: []const u8) !void {
    for (roots.items) |existing| {
        if (std.mem.eql(u8, existing, path)) return;
    }
    try roots.append(ctx.allocator, path);
}

fn dirnameOrSelf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse path;
}

fn shouldIgnoreWatchPath(ctx: *const Context, build: std.json.ObjectMap, outputs: [2][]const u8, full_path: []const u8, kind: std.Io.File.Kind) bool {
    inline for (.{ "node_modules", ".cottontail-tmp", ".hutch" }) |name| {
        // A regular file with one of these names is still a source file.
        if (kind == .directory and std.mem.eql(u8, std.fs.path.basename(full_path), name)) return true;
        if (std.mem.indexOf(u8, full_path, "/" ++ name ++ "/") != null) return true;
        if (std.mem.indexOf(u8, full_path, "\\" ++ name ++ "\\") != null) return true;
    }

    for (outputs) |output| {
        if (projectPathContains(output, full_path)) return true;
    }

    if (getValueFieldFromObject(build, "watchIgnore")) |ignore_value| {
        if (ignore_value == .array) {
            const relative = if (projectPathContains(ctx.project_root, full_path))
                full_path[@min(full_path.len, ctx.project_root.len + 1)..]
            else
                full_path;

            for (ignore_value.array.items) |item| {
                if (item != .string) continue;
                if (watchIgnoreMatches(relative, item.string, kind)) return true;
            }
        }
    }

    return false;
}

fn watchIgnoreMatches(relative_path: []const u8, pattern: []const u8, kind: std.Io.File.Kind) bool {
    // A literal ignores one file. Only a trailing /** covers all descendants.
    if (kind == .file and watchPathsEqual(relative_path, pattern)) return true;

    if (pattern.len >= 3 and
        isWatchPathSeparator(pattern[pattern.len - 3]) and
        std.mem.eql(u8, pattern[pattern.len - 2 ..], "**"))
    {
        const base = pattern[0 .. pattern.len - 3];
        if (base.len == 0 or watchPathsEqual(relative_path, base)) return true;

        return relative_path.len > base.len and
            watchPathStartsWith(relative_path, base) and
            isWatchPathSeparator(relative_path[base.len]);
    }

    return false;
}

fn watchPathsEqual(left: []const u8, right: []const u8) bool {
    return left.len == right.len and watchPathStartsWith(left, right);
}

fn watchPathStartsWith(path: []const u8, prefix: []const u8) bool {
    if (path.len < prefix.len) return false;

    for (prefix, 0..) |expected, index| {
        const actual = path[index];
        if (actual == expected) continue;
        if (!isWatchPathSeparator(actual) or !isWatchPathSeparator(expected)) return false;
    }

    return true;
}

fn isWatchPathSeparator(character: u8) bool {
    return character == '/' or character == '\\';
}

fn checkWatchAllocationFailures(allocator: std.mem.Allocator, parent: *const Context, root: std.json.Value) !void {
    var ctx = parent.*;
    ctx.init.gpa = allocator;
    _ = try watchSignature(&ctx, root);
}

test "Electrobun watch rebuilds release managed leases and temporary allocations" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer fixture_arena.deinit();
    const allocator = fixture_arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    const root = try std.fs.path.join(allocator, &.{ home, "releases", "fixture" });
    try std.Io.Dir.cwd().createDirPath(io, root);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("HUTCH_HOME", home);
    var tracked = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var process_arena = std.heap.ArenaAllocator.init(tracked.allocator());
    defer process_arena.deinit();
    var init: std.process.Init = undefined;
    init.io = io;
    init.gpa = tracked.allocator();
    init.arena = &process_arena;
    init.environ_map = &environment;
    const parent = Context{
        .init = init,
        .io = io,
        .allocator = process_arena.allocator(),
        .environ_map = &environment,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = home,
    };
    for (0..32) |_| {
        {
            var build = DevWatchBuild{ .arena = .init(init.gpa) };
            defer build.deinit(io);
            const ctx = build.context(&parent);
            const graph = try managed_store.acquireUsageLock(ctx.init, ctx.allocator);
            defer graph.close(io);
            try retainManagedRootLeaseUnderGraph(&ctx, root);
            try retainManagedRootLeaseUnderGraph(&ctx, root);
            try std.testing.expectEqual(@as(usize, 1), build.managed_root_leases.items.len);
            try std.testing.expect((try store_locks.tryAcquireObjectExclusive(io, allocator, root)) == null);
            // Lock contention can invalidate/reacquire leases during a build.
            suspendManagedRootLeasesBeforeProjectBuildLockWait(&ctx);
            try retainManagedRootLeaseUnderGraph(&ctx, root);
            try std.testing.expect((try store_locks.tryAcquireObjectExclusive(io, allocator, root)) == null);
        }
        const exclusive = (try store_locks.tryAcquireObjectExclusive(io, allocator, root)).?;
        exclusive.close(io);
        try std.testing.expectEqual(@as(usize, 0), process_arena.queryCapacity());
        try std.testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
    }
}

test "Electrobun watch polls release allocations and detect changes without rebuilding for ignored files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer fixture_arena.deinit();
    const allocator = fixture_arena.allocator();
    const project_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"bun":{"entrypoint":"src/main.ts"},
        \\ "views":{"main":{"entrypoint":"views/main.ts"}},
        \\ "copy":{"assets/static.txt":"static.txt"},
        \\ "watch":["project.marker","src/main.ts"],
        \\ "watchIgnore":["generated/**"]}}
    , .{});
    for ([_][]const u8{ "src", "views", "assets", "generated", "node_modules/pkg", ".hutch/cache", ".cottontail-tmp", "build", "artifacts" }) |directory| {
        try tmp.dir.createDirPath(io, directory);
    }
    const watched_paths = [_][]const u8{ "src/main.ts", "views/main.ts", "assets/static.txt", "project.marker" };
    for (watched_paths) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "original" });
    }
    // Include enough nested paths to grow the old process arena on every poll.
    for (0..64) |index| {
        const path = try std.fmt.allocPrint(allocator, "src/source-{d}.ts", .{index});
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "export {};" });
    }
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var tracked = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var process_arena = std.heap.ArenaAllocator.init(tracked.allocator());
    defer process_arena.deinit();
    var init: std.process.Init = undefined;
    init.gpa = tracked.allocator();
    init.arena = &process_arena;
    const ctx = Context{
        .init = init,
        .io = io,
        .allocator = process_arena.allocator(),
        .environ_map = &environment,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = project_root,
    };
    var signature = try watchSignature(&ctx, config);
    for (0..256) |_| {
        try std.testing.expectEqual(signature, try watchSignature(&ctx, config));
        try std.testing.expectEqual(@as(usize, 0), process_arena.queryCapacity());
        try std.testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
    }
    for ([_][]const u8{ "generated/ignored.ts", "node_modules/pkg/index.ts", ".hutch/cache/projection.json", ".cottontail-tmp/helper.js", "build/app.js", "artifacts/app.tar" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "ignored creation" });
        try std.testing.expectEqual(signature, try watchSignature(&ctx, config));
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "ignored change with a different size" });
        try std.testing.expectEqual(signature, try watchSignature(&ctx, config));
    }
    for (watched_paths) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "changed with a different size" });
        const changed = try watchSignature(&ctx, config);
        try std.testing.expect(changed != signature);
        signature = changed;
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "src/added.ts", .data = "new source" });
    const added = try watchSignature(&ctx, config);
    try std.testing.expect(added != signature);
    try tmp.dir.rename("src/added.ts", tmp.dir, "src/renamed.ts", io);
    const renamed = try watchSignature(&ctx, config);
    try std.testing.expect(renamed != added);
    try tmp.dir.deleteFile(io, "src/renamed.ts");
    try std.testing.expect((try watchSignature(&ctx, config)) != renamed);
    try std.testing.expectEqual(@as(usize, 0), process_arena.queryCapacity());
    try std.testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
    // Arena growth can resize in place depending on the allocator's current
    // buckets/pages. Require new allocations here so the exhaustive failure
    // sweep has the same allocation points on every run and platform. The
    // normal allocator's resize behavior remains covered by the polls above.
    var no_resize = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), checkWatchAllocationFailures, .{ &ctx, config });
}

test "Electrobun watch prunes ignored helper subtrees before enumeration" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const project_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var init: std.process.Init = undefined;
    init.gpa = std.testing.allocator;
    const ctx = Context{ .init = init, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .project_root = project_root };
    const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"bun":{"entrypoint":"src/main.ts"},
        \\ "sidecars":{"worker":{"root":"helper","mainProcess":"spark"}},
        \\ "buildFolder":"helper/out","artifactFolder":"helper/releases",
        \\ "watch":["helper/generated/sub/entry.ts","helper/node_modules/pkg/index.ts"],
        \\ "watchIgnore":["helper/generated/**","helper\\mixed\\cache\\**","helper/ignored.ts","helper/src"]}}
    , .{});

    const watched = [_][]const u8{ "src/main.ts", "helper/main.ts", "helper/src/fresh.ts", "helper/generated-old/lib.ts", "helper/deps/.hutch", "helper/.hutch-tools/main.ts" };
    for (watched) |path| {
        try tmp.dir.createDirPath(io, std.fs.path.dirname(path).?);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "source" });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "helper/ignored.ts", .data = "skip" });
    const excluded = [_][]const u8{
        "helper/node_modules/pkg", "helper/.hutch/cache",     "helper/.cottontail-tmp/output",  "helper/generated/sub",
        "helper/out/bin",          "helper/releases/archive", "helper/nested/node_modules/pkg", "helper/mixed/cache",
    };
    const per_dir = 16;
    for (excluded) |subtree| {
        try tmp.dir.createDirPath(io, subtree);
        for (0..per_dir) |i| {
            const path = try std.fmt.allocPrint(allocator, "{s}/{d}.ts", .{ subtree, i });
            try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "generated" });
        }
    }
    if (builtin.os.tag != .windows) {
        try tmp.dir.symLink(io, "generated", "helper/linked-dir", .{ .is_directory = true });
        try tmp.dir.symLink(io, "ignored.ts", "helper/linked-file", .{});
    }

    // Measure the former recursive traversal on the same roots. Explicit
    // watches inside two ignored directories would visit those files twice.
    var roots = try collectWatchRoots(&ctx, config);
    defer roots.deinit(allocator);
    var recursive: usize = 0;
    for (roots.items) |path| {
        var dir = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind == .file) recursive += 1;
        }
    }
    const visible_files = watched.len + 1; // The literal ignored file is still enumerated.
    try std.testing.expectEqual(visible_files + (excluded.len + 2) * per_dir, recursive);
    var visited: usize = 0;
    var signature = try scanWatchRoots(&ctx, config, &visited);
    try std.testing.expectEqual(visible_files, visited);
    for ([_][]const u8{ "helper/generated/sub/0.ts", "helper/.hutch/cache/0.ts", "helper/ignored.ts" }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "ignored edit" });
        try std.testing.expectEqual(signature, try watchSignature(&ctx, config));
    }
    for (watched) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "changed source" });
        const edited = try watchSignature(&ctx, config);
        try std.testing.expect(edited != signature);
        signature = edited;
    }
}

test "watchIgnore globstar includes its base directory without matching sibling prefixes" {
    const ignored_paths = [_][]const u8{
        "src",
        "src/",
        "src/main.ts",
        "src/components/button.tsx",
        "src\\main.ts",
    };
    for (ignored_paths) |path| {
        try std.testing.expect(watchIgnoreMatches(path, "src/**", .file));
    }

    const watched_paths = [_][]const u8{
        "src-old",
        "src-old/main.ts",
        "src2/main.ts",
        "source/src/main.ts",
    };
    for (watched_paths) |path| {
        try std.testing.expect(!watchIgnoreMatches(path, "src/**", .file));
    }

    try std.testing.expect(watchIgnoreMatches("assets/generated", "assets/generated/**", .file));
    try std.testing.expect(watchIgnoreMatches("assets\\generated", "assets/generated/**", .directory));
    try std.testing.expect(!watchIgnoreMatches("assets\\generated", "assets/generated", .directory));
    try std.testing.expect(watchIgnoreMatches("assets\\generated", "assets/generated", .file));
    try std.testing.expect(watchIgnoreMatches("assets\\generated\\app.js", "assets/generated/**", .file));
    try std.testing.expect(!watchIgnoreMatches("assets/generated-old/app.js", "assets/generated/**", .file));
}

fn launcherFileName() []const u8 {
    return switch (builtin.os.tag) {
        .windows => "launcher.exe",
        else => "launcher",
    };
}

fn bunBinaryFileName() []const u8 {
    return switch (builtin.os.tag) {
        .windows => "bun.exe",
        else => "bun",
    };
}

fn windowsMainProcessExecutableName(main_process: MainProcess) []const u8 {
    return switch (main_process) {
        .bun => "bun.exe",
        .cottontail => "cottontail.exe",
        .spark => "spark.exe",
        .hop => "hop.exe",
        .zig, .rust, .go, .odin => "main.exe",
    };
}

test "Windows icon embedding covers every main-process executable" {
    try std.testing.expectEqualStrings("bun.exe", windowsMainProcessExecutableName(.bun));
    try std.testing.expectEqualStrings("cottontail.exe", windowsMainProcessExecutableName(.cottontail));
    inline for (.{ MainProcess.zig, MainProcess.rust, MainProcess.go, MainProcess.odin }) |main_process| {
        try std.testing.expectEqualStrings("main.exe", windowsMainProcessExecutableName(main_process));
    }
}

fn cottontailBinaryFileName() []const u8 {
    return switch (builtin.os.tag) {
        .windows => "cottontail.exe",
        else => "cottontail",
    };
}

const BundledCottontail = struct {
    executable: []const u8,
    lease: ?store_locks.ObjectLease = null,
};

// The bundled Cottontail is an app runtime component: the Electrobun
// release's devkit manifest pins its exact version, the same way the
// bundled Bun is pinned, so the shipped runtime never varies with the
// build machine's tooling. Configs, scripts, and bundling use Bun by default;
// HUTCH_RUNTIME=cottontail selects Cottontail for those helpers independently.
// Devkits published before the manifest pin existed retain the paired
// Cottontail fallback when the app explicitly selects that main process.
// HUTCH_ELECTROBUN_COTTONTAIL_BINARY explicitly selects a local
// app runtime in dev builds. DASH_USE_LOCAL_COTTONTAIL is the compatibility
// alias that selects the build-time binary with the same validation and
// provenance; DASH_COTTONTAIL alone does not override the app runtime.
fn resolveBundledCottontailBinary(
    ctx: *const Context,
    build_env: BuildEnvironment,
    platform_paths: PlatformPaths,
) !BundledCottontail {
    if (try configuredBundledCottontailOverride(ctx, build_env)) |executable| {
        return .{ .executable = executable };
    }
    const devkit = platform_paths.devkit orelse return error.ElectrobunDevkitNotResolved;
    const pinned = devkit.toolchains.cottontail orelse {
        try requireNativeCottontailFallback(ctx);
        const runtime = try resolveCottontailRuntime(ctx);
        return .{ .executable = runtime.executable, .lease = runtime.lease };
    };
    return resolvePinnedBundledCottontailBinary(ctx, pinned);
}

fn requireNativeCottontailFallback(ctx: *const Context) !void {
    if (ctx.target.isNative()) return;
    ctx.writeStderr("hutch electrobun: cross-architecture Cottontail builds require an exact runtime pin in the devkit; local runtime overrides and legacy host fallbacks are not supported\n", .{});
    return error.CrossArchitectureCottontailRequiresPin;
}

const bundled_cottontail_override_variable = "HUTCH_ELECTROBUN_COTTONTAIL_BINARY";

fn requireLocalCottontailFile(ctx: *const Context, path: []const u8) !void {
    const stat = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch
        return error.InvalidLocalCottontailRuntime;
    if (stat.kind != .file or stat.size == 0) return error.InvalidLocalCottontailRuntime;
}

fn configuredBundledCottontailOverride(ctx: *const Context, build_env: BuildEnvironment) !?[]const u8 {
    const explicit_binary = ctx.environ_map.get(bundled_cottontail_override_variable);
    const legacy_local_mode = environmentFlagEnabled(ctx.environ_map, "DASH_USE_LOCAL_COTTONTAIL");
    if (explicit_binary == null and !legacy_local_mode) return null;
    try requireNativeCottontailFallback(ctx);
    // A deliberately named app-runtime override is distinct from build-time
    // COTTONTAIL_BINARY. Never let an inherited development setting alter a
    // canary/stable release, and never mutate or masquerade as a managed pin.
    if (build_env != .dev) {
        ctx.writeStderr("hutch electrobun: {s} is only allowed with --env=dev\n", .{if (explicit_binary != null) bundled_cottontail_override_variable else "DASH_USE_LOCAL_COTTONTAIL"});
        return error.LocalCottontailOverrideRequiresDev;
    }
    const legacy_runtime = if (explicit_binary == null) try resolveCottontailRuntime(ctx) else null;
    defer if (legacy_runtime) |runtime| runtime.close(ctx.io);
    const configured = explicit_binary orelse legacy_runtime.?.executable;
    if (configured.len == 0 or !std.fs.path.isAbsolute(configured)) return error.InvalidLocalCottontailRuntime;
    try requireLocalCottontailFile(ctx, configured);
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(ctx.io, configured, ctx.allocator);
    const runtime_dir = std.fs.path.dirname(executable) orelse return error.InvalidLocalCottontailRuntime;
    for ([_][]const u8{ "host-bootstrap.jsc", "capability-namespace.jsc" }) |file| {
        try requireLocalCottontailFile(ctx, try std.fs.path.join(ctx.allocator, &.{ runtime_dir, "cottontail-core", file }));
    }
    var core_runtime = std.Io.Dir.cwd().openDir(ctx.io, try std.fs.path.join(ctx.allocator, &.{ runtime_dir, "cottontail-core", "runtime" }), .{}) catch
        return error.InvalidLocalCottontailRuntime;
    core_runtime.close(ctx.io);
    const capabilities = (try loadCottontailCapabilityManifest(ctx, runtime_dir)) orelse
        return error.InvalidLocalCottontailRuntime;
    var capability_iterator = capabilities.iterator();
    while (capability_iterator.next()) |entry| {
        try requireLocalCottontailFile(ctx, try std.fs.path.join(ctx.allocator, &.{ runtime_dir, "cottontail-stdlib", entry.key_ptr.*, "main.jsc" }));
    }
    return executable;
}

fn localCottontailProvenance(ctx: *const Context, executable: []const u8) !LocalCottontailProvenance {
    const file = try std.Io.Dir.cwd().openFile(ctx.io, executable, .{});
    defer file.close(ctx.io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var reader_buffer: [64 * 1024]u8 = undefined;
    var content_buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(ctx.io, &reader_buffer);
    while (true) {
        const count = try reader.interface.readSliceShort(&content_buffer);
        if (count == 0) break;
        hasher.update(content_buffer[0..count]);
    }
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return .{ .executable = executable, .sourceExecutableSha256 = try ctx.allocator.dupe(u8, &hex) };
}

test "local bundled Cottontail override requires a complete absolute dev runtime" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var environment = std.process.Environ.Map.init(allocator);
    const ctx: Context = .{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &environment,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "build-time-runtime",
        .project_root = "",
    };
    // Ordinary build-time overrides do not alter the release-selected bundle.
    try environment.put("COTTONTAIL_BINARY", "unrelated-build-time-runtime");
    try std.testing.expect(try configuredBundledCottontailOverride(&ctx, .dev) == null);
    try environment.put(bundled_cottontail_override_variable, "relative/cottontail");
    try std.testing.expectError(error.InvalidLocalCottontailRuntime, configuredBundledCottontailOverride(&ctx, .dev));
    try std.testing.expectError(error.LocalCottontailOverrideRequiresDev, configuredBundledCottontailOverride(&ctx, .stable));
    try std.testing.expectError(error.LocalCottontailOverrideRequiresDev, configuredBundledCottontailOverride(&ctx, .canary));

    try temp.dir.writeFile(io, .{ .sub_path = cottontailBinaryFileName(), .data = "runtime fixture" });
    const executable = try temp.dir.realPathFileAlloc(io, cottontailBinaryFileName(), allocator);
    try environment.put(bundled_cottontail_override_variable, executable);
    try std.testing.expectError(error.InvalidLocalCottontailRuntime, configuredBundledCottontailOverride(&ctx, .dev));
    try temp.dir.createDirPath(io, "cottontail-core/runtime");
    try temp.dir.createDirPath(io, "cottontail-stdlib/compression");
    for ([_][]const u8{ "cottontail-core/host-bootstrap.jsc", "cottontail-core/capability-namespace.jsc", "cottontail-core/runtime/fs.jsc" }) |path| {
        try temp.dir.writeFile(io, .{ .sub_path = path, .data = "core fixture" });
    }
    try temp.dir.writeFile(io, .{
        .sub_path = "cottontail-stdlib/capabilities.json",
        .data = "{\"schema\":1,\"capabilities\":{\"compression\":{\"requires\":[]}}}",
    });
    try std.testing.expectError(error.InvalidLocalCottontailRuntime, configuredBundledCottontailOverride(&ctx, .dev));
    try temp.dir.writeFile(io, .{ .sub_path = "cottontail-stdlib/compression/main.jsc", .data = "capability fixture" });
    try std.testing.expectEqualStrings(executable, (try configuredBundledCottontailOverride(&ctx, .dev)).?);
    const provenance = try localCottontailProvenance(&ctx, executable);
    var expected_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("runtime fixture", &expected_digest, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(expected_digest, .lower), provenance.sourceExecutableSha256);
}

test "local bundled Cottontail provenance never claims the published runtime pin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var environment = std.process.Environ.Map.init(allocator);
    const ctx: Context = .{
        .init = undefined,
        .io = std.testing.io,
        .allocator = allocator,
        .environ_map = &environment,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = "",
    };
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, "{\"build\":{\"mainProcess\":\"cottontail\"}}", .{});
    const json = try bundledRuntimeMetadataJson(&ctx, .{ .raw_json = "", .root = root, .build_env = .dev }, .{
        .electrobun_version = "2.0.2-beta.22",
        .bun_runtime_version = "1.4.0",
        .cottontail_runtime_version = "0.7.0-canary.6",
        .cottontail_local_override = .{ .executable = "local runtime/cottontail", .sourceExecutableSha256 = "local-source-digest" },
    });
    const metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
    try std.testing.expect(metadata.object.get("runtimeVersions") == null);
    try std.testing.expectEqualStrings("2.0.2-beta.22", getStringField(metadata, "electrobunVersion").?);
    const runtime = metadata.object.get("runtimeOverrides").?.object.get("cottontail").?;
    try std.testing.expectEqualStrings("local", getStringField(runtime, "source").?);
    try std.testing.expectEqualStrings("local runtime/cottontail", getStringField(runtime, "executable").?);
    try std.testing.expectEqualStrings("local-source-digest", getStringField(runtime, "sourceExecutableSha256").?);
}

fn resolvePinnedBundledCottontailBinary(
    ctx: *const Context,
    pinned: []const u8,
) !BundledCottontail {
    const selector = version_selector.parse(pinned) catch
        return error.InvalidElectrobunToolchainVersion;
    const options = release_store.Options{
        .offline = environmentFlagEnabled(ctx.environ_map, "DASH_RELEASE_OFFLINE"),
    };
    const release = (if (ctx.target.isNative())
        release_store.resolveLeased(ctx.init, ctx.allocator, .cottontail, selector, options)
    else
        release_store.resolveLeasedForPlatform(ctx.init, ctx.allocator, .cottontail, selector, options, try ctx.target.platformKey())) catch |err| {
        ctx.writeStderr(
            "hutch electrobun: could not resolve the bundled Cottontail {s}: {s}\n",
            .{ pinned, @errorName(err) },
        );
        return err;
    };
    return .{
        .executable = release.resolution.executable,
        .lease = release.lease,
    };
}

// This path is only for explicitly selected Cottontail app runtimes. A Bun
// helper runtime does not provision Cottontail merely to load configuration.
fn resolveCottontailRuntime(ctx: *const Context) !runtime_resolver.Resolution {
    if (ctx.cottontail_binary.len != 0) {
        if (!pathExists(ctx.io, ctx.cottontail_binary)) return error.CottontailNotFound;
        return .{
            .root = ctx.cottontail_home,
            .executable = ctx.cottontail_binary,
            .local = true,
        };
    }
    return runtime_resolver.resolveCottontail(ctx.init, ctx.allocator, &.{});
}

fn writeLocalCottontailTestComponents(dir: std.Io.Dir, io: std.Io) !void {
    try dir.createDirPath(io, "cottontail-core/runtime");
    try dir.createDirPath(io, "cottontail-stdlib/compression");
    for ([_][]const u8{ "cottontail-core/host-bootstrap.jsc", "cottontail-core/capability-namespace.jsc", "cottontail-core/runtime/fs.jsc", "cottontail-stdlib/compression/main.jsc" }) |path| {
        try dir.writeFile(io, .{ .sub_path = path, .data = "local runtime component fixture" });
    }
    try dir.writeFile(io, .{
        .sub_path = "cottontail-stdlib/capabilities.json",
        .data = "{\"schema\":1,\"capabilities\":{\"compression\":{\"requires\":[]}}}",
    });
}

test "bundled Cottontail only overrides the pinned runtime for explicit local mode" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "local-cottontail", .data = "local runtime fixture" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_binary = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "local-cottontail" });
    const binary = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_binary, allocator);
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    try env_map.put("DASH_COTTONTAIL", binary);
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = binary,
        .project_root = "",
    };
    // An invalid pin proves the published branch is selected without making
    // a network request. Other platform paths are irrelevant to this resolver.
    var paths = std.mem.zeroes(PlatformPaths);
    var devkit = std.mem.zeroes(electrobun_devkit.Resolution);
    devkit.toolchains.cottontail = "invalid test pin";
    paths.devkit = devkit;

    try std.testing.expectError(error.InvalidElectrobunToolchainVersion, resolveBundledCottontailBinary(&ctx, .dev, paths));
    for ([_][]const u8{ "", "0", "false" }) |disabled| {
        try env_map.put("DASH_USE_LOCAL_COTTONTAIL", disabled);
        try std.testing.expectError(error.InvalidElectrobunToolchainVersion, resolveBundledCottontailBinary(&ctx, .dev, paths));
    }
    try env_map.put("DASH_USE_LOCAL_COTTONTAIL", "1");
    try std.testing.expectError(error.InvalidLocalCottontailRuntime, resolveBundledCottontailBinary(&ctx, .dev, paths));
    try writeLocalCottontailTestComponents(tmp.dir, io);
    for ([_][]const u8{ "1", "true", "yes" }) |enabled| {
        try env_map.put("DASH_USE_LOCAL_COTTONTAIL", enabled);
        const bundled = try resolveBundledCottontailBinary(&ctx, .dev, paths);
        try std.testing.expectEqualStrings(binary, bundled.executable);
        try std.testing.expect(bundled.lease == null);
        try std.testing.expectError(error.LocalCottontailOverrideRequiresDev, resolveBundledCottontailBinary(&ctx, .canary, paths));
        try std.testing.expectError(error.LocalCottontailOverrideRequiresDev, resolveBundledCottontailBinary(&ctx, .stable, paths));
    }
    // An explicit binary is authoritative even if the compatibility alias is
    // enabled: an invalid override must not silently select the build runtime.
    try env_map.put(bundled_cottontail_override_variable, "relative/cottontail");
    try std.testing.expectError(error.InvalidLocalCottontailRuntime, resolveBundledCottontailBinary(&ctx, .dev, paths));
    try env_map.put(bundled_cottontail_override_variable, binary);
    try std.testing.expectEqualStrings(binary, (try resolveBundledCottontailBinary(&ctx, .dev, paths)).executable);
    _ = env_map.swapRemove(bundled_cottontail_override_variable);
    try tmp.dir.deleteFile(io, "local-cottontail");
    try std.testing.expectError(error.CottontailNotFound, resolveBundledCottontailBinary(&ctx, .dev, paths));
}

fn getPlatformPaths(ctx: *const Context, config_root: std.json.Value) !PlatformPaths {
    const graph = try managed_store.acquireUsageLock(ctx.init, ctx.allocator);
    defer graph.close(ctx.io);
    return getPlatformPathsUnderGraph(ctx, config_root);
}

fn getPlatformPathsUnderGraph(ctx: *const Context, config_root: std.json.Value) !PlatformPaths {
    var platform_paths = try resolveProductPlatformPathsUnderGraph(ctx);
    try ensureRequiredPlatformArtifacts(ctx, config_root, &platform_paths);
    return platform_paths;
}

fn resolveProductPlatformPaths(ctx: *const Context) !PlatformPaths {
    const graph = try managed_store.acquireUsageLock(ctx.init, ctx.allocator);
    defer graph.close(ctx.io);
    return resolveProductPlatformPathsUnderGraph(ctx);
}

fn resolveProductPlatformPathsUnderGraph(ctx: *const Context) !PlatformPaths {
    const version = ctx.electrobun_version orelse return error.ElectrobunVersionMissing;
    const devkit = if (ctx.cached_managed_devkit) |cached| cached.* orelse create: {
        const loaded = try loadProductDevkitUnderGraph(ctx, version);
        cached.* = loaded;
        break :create loaded;
    } else try loadProductDevkitUnderGraph(ctx, version);
    const projection = electrobun_devkit.project(
        ctx.io,
        ctx.allocator,
        ctx.project_root,
        devkit,
        .{ .force = ctx.init.environ_map.get("HUTCH_ELECTROBUN_DEVKIT_ROOT") != null },
    ) catch |err| {
        ctx.writeStderr(
            "hutch electrobun: could not project the Electrobun {s} devkit: {s}\n",
            .{ version, @errorName(err) },
        );
        return err;
    };
    var paths = try platformPathsFromDevkit(ctx, devkit, projection);
    if (!ctx.target.isNative()) {
        const host_devkit = try loadHostProductDevkitUnderGraph(ctx, version);
        paths.host_devkit = host_devkit;
        paths.build_bsdiff = host_devkit.runtime.bsdiff;
        paths.build_zig_zstd = host_devkit.runtime.zig_zstd;
    }
    return paths;
}

fn loadProductDevkitUnderGraph(
    ctx: *const Context,
    version: []const u8,
) !electrobun_devkit.Resolution {
    const managed = ctx.init.environ_map.get("HUTCH_ELECTROBUN_DEVKIT_ROOT") == null;
    const core_root = if (!managed) blk: {
        const configured = ctx.init.environ_map.get("HUTCH_ELECTROBUN_DEVKIT_ROOT").?;
        if (configured.len == 0) return error.InvalidElectrobunDevkitRoot;
        break :blk std.Io.Dir.cwd().realPathFileAlloc(ctx.io, configured, ctx.allocator) catch |err| {
            ctx.writeStderr(
                "hutch electrobun: local devkit root {s} is unavailable: {s}\n",
                .{ configured, @errorName(err) },
            );
            return err;
        };
    } else electrobun_artifacts.ensureCoreFor(ctx.init, ctx.allocator, version, ctx.target) catch |err| {
        ctx.writeStderr(
            "hutch electrobun: could not install the Electrobun {s} devkit: {s}\n",
            .{ version, @errorName(err) },
        );
        return err;
    };
    const devkit = electrobun_devkit.loadFor(
        ctx.io,
        ctx.allocator,
        core_root,
        version,
        ctx.target,
    ) catch |err| {
        ctx.writeStderr(
            "hutch electrobun: Electrobun {s} has an invalid native devkit: {s}\n",
            .{ version, @errorName(err) },
        );
        return err;
    };
    if (managed) try retainManagedRootLeaseUnderGraph(ctx, devkit.root);
    return devkit;
}

fn loadHostProductDevkitUnderGraph(ctx: *const Context, version: []const u8) !electrobun_devkit.Resolution {
    var host_environment = try ctx.environ_map.clone(ctx.allocator);
    defer host_environment.deinit();
    _ = host_environment.swapRemove("HUTCH_ELECTROBUN_DEVKIT_ROOT");
    if (ctx.environ_map.get("HUTCH_ELECTROBUN_HOST_DEVKIT_ROOT")) |root| {
        try host_environment.put("HUTCH_ELECTROBUN_DEVKIT_ROOT", root);
    }
    var host_ctx = ctx.*;
    host_ctx.target = .{};
    host_ctx.environ_map = &host_environment;
    host_ctx.init.environ_map = &host_environment;
    host_ctx.cached_managed_devkit = null;
    return loadProductDevkitUnderGraph(&host_ctx, version);
}

fn retainManagedRootLeaseUnderGraph(ctx: *const Context, root: []const u8) !void {
    const managed_leases = ctx.managed_root_leases orelse return;
    for (managed_leases.items) |*managed| {
        if (!projectPathsEqual(managed.root, root)) continue;
        if (managed.lease == null) {
            const home = try release_store.hutchHome(ctx.init, ctx.allocator);
            managed.lease = try store_locks.acquireObjectLease(ctx.io, ctx.allocator, home, root);
        }
        return;
    }
    const home = try release_store.hutchHome(ctx.init, ctx.allocator);
    try managed_leases.append(ctx.allocator, .{
        .root = try ctx.allocator.dupe(u8, root),
        .lease = try store_locks.acquireObjectLease(ctx.io, ctx.allocator, home, root),
    });
}

fn suspendManagedRootLeaseUnderGraph(ctx: *const Context, root: []const u8) void {
    const managed_leases = ctx.managed_root_leases orelse return;
    for (managed_leases.items) |*managed| {
        if (!projectPathsEqual(managed.root, root)) continue;
        if (managed.lease) |lease| lease.close(ctx.io);
        managed.lease = null;
        return;
    }
}

fn ensureRequiredPlatformArtifacts(
    ctx: *const Context,
    config_root: std.json.Value,
    platform_paths: *PlatformPaths,
) !void {
    if (!bundleUsesCef(config_root)) return;
    if (ctx.init.environ_map.get("HUTCH_ELECTROBUN_DEVKIT_ROOT") != null) {
        if (pathExists(ctx.io, platform_paths.cef_dir)) return;
        ctx.writeStderr(
            "hutch electrobun: local devkit root does not contain its required cef directory\n",
            .{},
        );
        return error.ElectrobunLocalDevkitCefNotFound;
    }

    const version = platform_paths.electrobun_version;
    const managed_root = (platform_paths.devkit orelse
        return error.ElectrobunDevkitNotResolved).root;
    suspendManagedRootLeaseUnderGraph(ctx, managed_root);
    const platform_root = electrobun_artifacts.ensureCefFor(
        ctx.init,
        ctx.allocator,
        version,
        ctx.target,
    ) catch |err| {
        ctx.writeStderr(
            "hutch electrobun: could not install CEF for Electrobun {s}: {s}\n",
            .{ version, @errorName(err) },
        );
        return err;
    };
    try retainManagedRootLeaseUnderGraph(ctx, managed_root);
    platform_paths.cef_dir = try std.fs.path.join(ctx.allocator, &.{ platform_root, "cef" });
    if (!pathExists(ctx.io, platform_paths.cef_dir)) return error.ElectrobunCefNotFound;
}

fn platformPathsFromDevkit(
    ctx: *const Context,
    devkit: electrobun_devkit.Resolution,
    projection: electrobun_devkit.Projection,
) !PlatformPaths {
    return .{
        .shared_dist_dir = devkit.root,
        .electrobun_version = devkit.version,
        .devkit = devkit,
        .projection = projection,
        .launcher = devkit.runtime.launcher,
        .main_js = devkit.runtime.main,
        .preload_full_js = devkit.runtime.preload_full,
        .preload_sandboxed_js = devkit.runtime.preload_sandboxed,
        .core_lib = devkit.runtime.core_library,
        .native_wrapper = devkit.runtime.native_wrapper,
        .native_wrapper_cef = devkit.runtime.native_wrapper_cef,
        .libasar = devkit.runtime.asar_library,
        .process_helper = devkit.runtime.process_helper,
        .cef_dir = try std.fs.path.join(ctx.allocator, &.{ devkit.root, "cef" }),
        .wgpu_lib = devkit.runtime.wgpu_library,
        .wgpu_auxiliary_libraries = devkit.runtime.wgpu_auxiliary_libraries,
        .extractor = devkit.runtime.extractor,
        .headless_installer = devkit.runtime.headless_installer,
        .bsdiff = devkit.runtime.bsdiff,
        .bspatch = devkit.runtime.bspatch,
        .zig_zstd = devkit.runtime.zig_zstd,
    };
}

fn appBundlePaths(ctx: *const Context, config: CommandContext) !AppBundlePaths {
    const build_root = try buildOutputRoot(ctx, config);
    const bundle_name = try bundleDisplayName(ctx, config);
    try validateSafeOutputSegment(bundle_name);

    if (builtin.os.tag == .macos) {
        const bundle_root = try safeOutputJoin(ctx, build_root, bundle_name);
        const contents_dir = try std.fs.path.join(ctx.allocator, &.{ bundle_root, "Contents" });
        const exec_dir = try std.fs.path.join(ctx.allocator, &.{ contents_dir, "MacOS" });
        const resources_dir = try std.fs.path.join(ctx.allocator, &.{ contents_dir, "Resources" });
        const frameworks_dir = try std.fs.path.join(ctx.allocator, &.{ contents_dir, "Frameworks" });
        const app_code_dir = try std.fs.path.join(ctx.allocator, &.{ resources_dir, "app" });
        return .{
            .build_root = build_root,
            .bundle_root = bundle_root,
            .exec_dir = exec_dir,
            .resources_dir = resources_dir,
            .frameworks_dir = frameworks_dir,
            .app_code_dir = app_code_dir,
        };
    }

    const bundle_root = try safeOutputJoin(ctx, build_root, bundle_name);
    const exec_dir = try std.fs.path.join(ctx.allocator, &.{ bundle_root, "bin" });
    const resources_dir = try std.fs.path.join(ctx.allocator, &.{ bundle_root, "Resources" });
    const app_code_dir = try std.fs.path.join(ctx.allocator, &.{ resources_dir, "app" });
    return .{
        .build_root = build_root,
        .bundle_root = bundle_root,
        .exec_dir = exec_dir,
        .resources_dir = resources_dir,
        .frameworks_dir = null,
        .app_code_dir = app_code_dir,
    };
}

fn bundleDisplayName(ctx: *const Context, config: CommandContext) ![]const u8 {
    const result = if (builtin.os.tag == .macos)
        try std.fmt.allocPrint(ctx.allocator, "{s}.app", .{try appDisplayName(ctx, config)})
    else
        try artifactAppFileName(ctx, config);
    try validateSafeOutputSegment(result);
    return result;
}

fn appDisplayName(ctx: *const Context, config: CommandContext) ![]const u8 {
    const app_name = try getAppName(ctx, config.root);
    return switch (config.build_env) {
        .stable => app_name,
        else => std.fmt.allocPrint(ctx.allocator, "{s}-{s}", .{ app_name, buildEnvironmentName(config.build_env) }),
    };
}

fn bundleUsesCef(root: std.json.Value) bool {
    const platform = platformBuildObject(root) orelse return false;
    return getBoolFieldFromObject(platform, "bundleCEF");
}

fn selectNativeWrapperPath(use_cef: bool, native_wrapper: []const u8, native_wrapper_cef: []const u8) []const u8 {
    return if (builtin.os.tag == .linux and use_cef) native_wrapper_cef else native_wrapper;
}

test "Linux CEF bundles select the CEF native wrapper" {
    const expected = if (builtin.os.tag == .linux) "cef" else "native";
    try std.testing.expectEqualStrings(expected, selectNativeWrapperPath(true, "native", "cef"));
    try std.testing.expectEqualStrings("native", selectNativeWrapperPath(false, "native", "cef"));
}

fn bundleUsesWgpu(root: std.json.Value) bool {
    const platform = platformBuildObject(root) orelse return false;
    return getBoolFieldFromObject(platform, "bundleWGPU");
}

fn platformBuildObject(root: std.json.Value) ?std.json.ObjectMap {
    const build = getObjectField(root, "build") orelse return null;
    return switch (builtin.os.tag) {
        .macos => getObjectFieldFromObject(build, "mac"),
        .windows => getObjectFieldFromObject(build, "win"),
        else => getObjectFieldFromObject(build, "linux"),
    };
}

const windows_auto_grant_permissions = [_][]const u8{
    "camera",
    "microphone",
    "geolocation",
    "notifications",
};

fn appendWindowsWebView2Settings(
    allocator: std.mem.Allocator,
    metadata: *std.json.ObjectMap,
    root: std.json.Value,
    target_is_windows: bool,
) !void {
    if (!target_is_windows) return;
    const build = getObjectField(root, "build") orelse return;
    const windows = getObjectFieldFromObject(build, "win") orelse return;
    if (windows.get("webview2PasswordAutosave")) |autosave| {
        if (autosave != .bool) return error.InvalidConfig;
        try metadata.put(allocator, "webview2PasswordAutosave", autosave);
    }
    const configured = windows.get("autoGrantPermissions") orelse return;
    if (configured != .array) return error.InvalidConfig;

    var permissions = std.json.Array.init(allocator);
    for (configured.array.items) |item| {
        if (item != .string) return error.InvalidConfig;
        var allowed = false;
        for (windows_auto_grant_permissions) |permission| {
            if (std.mem.eql(u8, item.string, permission)) {
                allowed = true;
                break;
            }
        }
        if (!allowed) return error.InvalidConfig;

        var duplicate = false;
        for (permissions.items) |existing| {
            if (std.mem.eql(u8, existing.string, item.string)) {
                duplicate = true;
                break;
            }
        }
        if (!duplicate) try permissions.append(.{ .string = item.string });
    }
    if (permissions.items.len > 0) {
        try metadata.put(allocator, "autoGrantPermissions", .{ .array = permissions });
    }
}

const EntitlementUsageDescription = struct {
    entitlement: []const u8,
    plist_key: []const u8,
};

const entitlement_usage_descriptions = [_]EntitlementUsageDescription{
    .{ .entitlement = "com.apple.security.device.camera", .plist_key = "NSCameraUsageDescription" },
    .{ .entitlement = "com.apple.security.device.microphone", .plist_key = "NSMicrophoneUsageDescription" },
    .{ .entitlement = "com.apple.security.device.audio-input", .plist_key = "NSMicrophoneUsageDescription" },
    .{ .entitlement = "com.apple.security.personal-information.location", .plist_key = "NSLocationUsageDescription" },
    .{ .entitlement = "com.apple.security.personal-information.location-when-in-use", .plist_key = "NSLocationWhenInUseUsageDescription" },
    .{ .entitlement = "com.apple.security.personal-information.contacts", .plist_key = "NSContactsUsageDescription" },
    .{ .entitlement = "com.apple.security.personal-information.calendars", .plist_key = "NSCalendarsUsageDescription" },
    .{ .entitlement = "com.apple.security.personal-information.reminders", .plist_key = "NSRemindersUsageDescription" },
    .{ .entitlement = "com.apple.security.personal-information.photos-library", .plist_key = "NSPhotoLibraryUsageDescription" },
    .{ .entitlement = "com.apple.security.personal-information.apple-music-library", .plist_key = "NSAppleMusicUsageDescription" },
    .{ .entitlement = "com.apple.security.personal-information.motion", .plist_key = "NSMotionUsageDescription" },
    .{ .entitlement = "com.apple.security.personal-information.speech-recognition", .plist_key = "NSSpeechRecognitionUsageDescription" },
    .{ .entitlement = "com.apple.security.device.bluetooth", .plist_key = "NSBluetoothAlwaysUsageDescription" },
    .{ .entitlement = "com.apple.security.files.user-selected.read-write", .plist_key = "NSDocumentsFolderUsageDescription" },
    .{ .entitlement = "com.apple.security.files.downloads.read-write", .plist_key = "NSDownloadsFolderUsageDescription" },
    .{ .entitlement = "com.apple.security.files.desktop.read-write", .plist_key = "NSDesktopFolderUsageDescription" },
};

fn writeInfoPlist(ctx: *const Context, config: CommandContext, bundle: AppBundlePaths) !void {
    const contents = try infoPlistContents(ctx, config);
    const plist_path = try std.fs.path.join(ctx.allocator, &.{ bundle.bundle_root, "Contents", "Info.plist" });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = plist_path, .data = contents });
}

fn infoPlistContents(ctx: *const Context, config: CommandContext) ![]const u8 {
    var output: std.ArrayList(u8) = .empty;
    try output.appendSlice(
        ctx.allocator,
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" " ++
            "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
            "<plist version=\"1.0\">\n<dict>\n",
    );
    try appendPlistStringEntry(&output, ctx.allocator, 4, "CFBundleExecutable", "launcher");
    try appendPlistStringEntry(
        &output,
        ctx.allocator,
        4,
        "CFBundleIdentifier",
        try getAppIdentifier(ctx, config),
    );
    try appendPlistStringEntry(
        &output,
        ctx.allocator,
        4,
        "CFBundleName",
        try appDisplayName(ctx, config),
    );
    try appendPlistStringEntry(
        &output,
        ctx.allocator,
        4,
        "CFBundleVersion",
        try getAppVersion(ctx, config.root),
    );
    try appendPlistStringEntry(&output, ctx.allocator, 4, "CFBundlePackageType", "APPL");

    const build = getObjectField(config.root, "build");
    const mac = if (build) |object| getObjectFieldFromObject(object, "mac") else null;
    if (mac) |platform| {
        if (getStringFieldFromObject(platform, "icons")) |icons| {
            if (try macIconSource(ctx, config.root, icons) != null)
                try appendPlistStringEntry(&output, ctx.allocator, 4, "CFBundleIconFile", "AppIcon");
            if (std.mem.endsWith(u8, icons, ".icon")) {
                try appendPlistStringEntry(
                    &output,
                    ctx.allocator,
                    4,
                    "CFBundleIconName",
                    std.fs.path.stem(std.fs.path.basename(icons)),
                );
            }
        }
        if (getObjectFieldFromObject(platform, "entitlements")) |entitlements| {
            try appendUsageDescriptions(&output, ctx.allocator, entitlements);
        }
    }

    const app = getObjectField(config.root, "app") orelse return error.InvalidConfig;
    try appendUrlTypes(
        &output,
        ctx.allocator,
        app,
        try getAppIdentifier(ctx, config),
    );
    try appendDocumentTypes(ctx, &output, app, try getAppIdentifier(ctx, config));

    try output.appendSlice(ctx.allocator, "</dict>\n</plist>\n");
    return output.toOwnedSlice(ctx.allocator);
}

fn appendPlistKey(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    indent: usize,
    key: []const u8,
) !void {
    try appendSpaces(output, allocator, indent);
    try output.appendSlice(allocator, "<key>");
    try appendXmlEscaped(output, allocator, key);
    try output.appendSlice(allocator, "</key>\n");
}

fn appendPlistStringEntry(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    indent: usize,
    key: []const u8,
    value: []const u8,
) !void {
    try appendPlistKey(output, allocator, indent, key);
    try appendSpaces(output, allocator, indent);
    try output.appendSlice(allocator, "<string>");
    try appendXmlEscaped(output, allocator, value);
    try output.appendSlice(allocator, "</string>\n");
}

fn appendUsageDescriptions(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    entitlements: std.json.ObjectMap,
) !void {
    for (entitlement_usage_descriptions) |mapping| {
        const value = entitlements.get(mapping.entitlement) orelse continue;
        if (!entitlementRequestsUsageDescription(value)) continue;
        try appendPlistKey(output, allocator, 4, mapping.plist_key);
        try appendSpaces(output, allocator, 4);
        try output.appendSlice(allocator, "<string>");
        if (value == .string) {
            try appendXmlEscaped(output, allocator, value.string);
        } else {
            try output.appendSlice(allocator, "This app requires access for ");
            const suffix_start = if (std.mem.lastIndexOfScalar(u8, mapping.entitlement, '.')) |index|
                index + 1
            else
                0;
            for (mapping.entitlement[suffix_start..]) |byte| {
                try output.append(allocator, if (byte == '-') ' ' else byte);
            }
        }
        try output.appendSlice(allocator, "</string>\n");
    }
}

fn entitlementRequestsUsageDescription(value: std.json.Value) bool {
    return switch (value) {
        .bool => |enabled| enabled,
        .string => |description| description.len > 0,
        .array => true,
        else => false,
    };
}

fn appendUrlTypes(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    app: std.json.ObjectMap,
    identifier: []const u8,
) !void {
    const value = app.get("urlSchemes") orelse return;
    if (value != .array) return;
    var valid_count: usize = 0;
    for (value.array.items) |scheme| {
        if (scheme == .string and scheme.string.len > 0) valid_count += 1;
    }
    if (valid_count == 0) return;

    try appendPlistKey(output, allocator, 4, "CFBundleURLTypes");
    try output.appendSlice(
        allocator,
        "    <array>\n" ++
            "        <dict>\n",
    );
    try appendPlistStringEntry(output, allocator, 12, "CFBundleURLName", identifier);
    try appendPlistStringEntry(output, allocator, 12, "CFBundleTypeRole", "Viewer");
    try appendPlistKey(output, allocator, 12, "CFBundleURLSchemes");
    try output.appendSlice(allocator, "            <array>\n");
    for (value.array.items) |scheme| {
        if (scheme != .string or scheme.string.len == 0) continue;
        try appendSpaces(output, allocator, 16);
        try output.appendSlice(allocator, "<string>");
        try appendXmlEscaped(output, allocator, scheme.string);
        try output.appendSlice(allocator, "</string>\n");
    }
    try output.appendSlice(
        allocator,
        "            </array>\n" ++
            "        </dict>\n" ++
            "    </array>\n",
    );
}

fn appendDocumentTypes(
    ctx: *const Context,
    output: *std.ArrayList(u8),
    app: std.json.ObjectMap,
    identifier: []const u8,
) !void {
    const value = app.get("fileAssociations") orelse return;
    if (value != .array) return;

    var valid_count: usize = 0;
    for (value.array.items) |association| {
        if (validFileAssociation(association)) valid_count += 1;
    }
    if (valid_count == 0) return;

    try appendPlistKey(output, ctx.allocator, 4, "CFBundleDocumentTypes");
    try output.appendSlice(ctx.allocator, "    <array>\n");
    for (value.array.items) |association| {
        if (!validFileAssociation(association)) continue;
        const object = association.object;
        const extensions = fileAssociationExtensions(object);
        const name = getStringFieldFromObject(object, "name").?;
        const role = getStringFieldFromObject(object, "role") orelse "Viewer";
        const icon_stem = try documentIconStem(ctx, object);

        try output.appendSlice(ctx.allocator, "        <dict>\n");
        try appendPlistStringEntry(output, ctx.allocator, 12, "CFBundleTypeName", name);
        try appendPlistStringEntry(output, ctx.allocator, 12, "CFBundleTypeRole", role);
        if (getStringFieldFromObject(object, "rank")) |rank| {
            try appendPlistStringEntry(output, ctx.allocator, 12, "LSHandlerRank", rank);
        }
        if (icon_stem) |icon| {
            try appendPlistStringEntry(output, ctx.allocator, 12, "CFBundleTypeIconFile", icon);
        }
        try appendPlistKey(output, ctx.allocator, 12, "LSItemContentTypes");
        try output.appendSlice(ctx.allocator, "            <array>\n");
        if (fileAssociationUti(object)) |uti| {
            try appendXmlString(output, ctx.allocator, 16, uti);
        } else {
            for (extensions) |extension_value| {
                const extension = cleanFileExtension(extension_value) orelse continue;
                try appendUtiString(output, ctx.allocator, 16, identifier, extension);
            }
        }
        try output.appendSlice(ctx.allocator, "            </array>\n");
        try appendPlistKey(output, ctx.allocator, 12, "CFBundleTypeExtensions");
        try output.appendSlice(ctx.allocator, "            <array>\n");
        for (extensions) |extension_value| {
            const extension = cleanFileExtension(extension_value) orelse continue;
            try appendXmlString(output, ctx.allocator, 16, extension);
        }
        try output.appendSlice(ctx.allocator, "            </array>\n        </dict>\n");
    }
    try output.appendSlice(ctx.allocator, "    </array>\n");

    for ([_][]const u8{ "imported", "exported" }) |declaration| {
        var opened = false;
        for (value.array.items) |association| {
            if (!validFileAssociation(association)) continue;
            const object = association.object;
            const selected = try fileAssociationDeclaration(object);
            if (!std.mem.eql(u8, selected, declaration)) continue;
            if (!opened) {
                try appendPlistKey(output, ctx.allocator, 4, if (std.mem.eql(u8, declaration, "imported"))
                    "UTImportedTypeDeclarations"
                else
                    "UTExportedTypeDeclarations");
                try output.appendSlice(ctx.allocator, "    <array>\n");
                opened = true;
            }
            if (fileAssociationUti(object)) |uti| {
                try appendDocumentTypeDeclaration(ctx, output, object, uti, null);
            } else {
                for (fileAssociationExtensions(object)) |extension_value| {
                    const extension = cleanFileExtension(extension_value) orelse continue;
                    const uti = try std.fmt.allocPrint(ctx.allocator, "{s}.{s}", .{ identifier, extension });
                    defer ctx.allocator.free(uti);
                    try appendDocumentTypeDeclaration(ctx, output, object, uti, extension);
                }
            }
        }
        if (opened) try output.appendSlice(ctx.allocator, "    </array>\n");
    }
}

fn fileAssociationUti(object: std.json.ObjectMap) ?[]const u8 {
    const uti = getStringFieldFromObject(object, "uti") orelse return null;
    return if (uti.len > 0) uti else null;
}

fn fileAssociationExtensions(object: std.json.ObjectMap) []const std.json.Value {
    const extensions = object.get("ext") orelse return &.{};
    return if (extensions == .array) extensions.array.items else &.{};
}

fn fileAssociationDeclaration(object: std.json.ObjectMap) ![]const u8 {
    if (object.get("declaration")) |value| {
        if (value != .string or
            (!std.mem.eql(u8, value.string, "imported") and !std.mem.eql(u8, value.string, "exported")))
            return error.InvalidFileAssociationDeclaration;
        if (std.mem.eql(u8, value.string, "imported") and fileAssociationUti(object) == null)
            return error.ImportedFileAssociationRequiresUti;
        return value.string;
    }
    // Referencing a known type must not claim ownership of it. Legacy extension-only
    // associations retain their generated, app-owned declarations.
    return if (fileAssociationUti(object) != null) "none" else "exported";
}

fn appendDocumentTypeDeclaration(
    ctx: *const Context,
    output: *std.ArrayList(u8),
    object: std.json.ObjectMap,
    uti: []const u8,
    legacy_extension: ?[]const u8,
) !void {
    try output.appendSlice(ctx.allocator, "        <dict>\n");
    try appendPlistStringEntry(output, ctx.allocator, 12, "UTTypeIdentifier", uti);
    try appendPlistStringEntry(output, ctx.allocator, 12, "UTTypeDescription", getStringFieldFromObject(object, "name").?);
    try appendPlistKey(output, ctx.allocator, 12, "UTTypeConformsTo");
    try output.appendSlice(ctx.allocator, "            <array>\n");
    if (object.get("conformsTo")) |parents| {
        if (parents != .array) return error.InvalidFileAssociationConformance;
        for (parents.array.items) |parent| {
            if (parent != .string or parent.string.len == 0) return error.InvalidFileAssociationConformance;
            try appendXmlString(output, ctx.allocator, 16, parent.string);
        }
    } else {
        try appendXmlString(output, ctx.allocator, 16, "public.data");
    }
    try output.appendSlice(ctx.allocator, "            </array>\n");
    if (try documentIconStem(ctx, object)) |icon| {
        try appendPlistKey(output, ctx.allocator, 12, "UTTypeIconFiles");
        try output.appendSlice(ctx.allocator, "            <array>\n");
        try appendXmlString(output, ctx.allocator, 16, icon);
        try output.appendSlice(ctx.allocator, "            </array>\n");
    }
    try appendPlistKey(output, ctx.allocator, 12, "UTTypeTagSpecification");
    try output.appendSlice(ctx.allocator, "            <dict>\n");
    try appendPlistKey(output, ctx.allocator, 16, "public.filename-extension");
    try output.appendSlice(ctx.allocator, "                <array>\n");
    if (legacy_extension) |extension| {
        try appendXmlString(output, ctx.allocator, 20, extension);
    } else {
        for (fileAssociationExtensions(object)) |extension_value| {
            const extension = cleanFileExtension(extension_value) orelse continue;
            try appendXmlString(output, ctx.allocator, 20, extension);
        }
    }
    try output.appendSlice(ctx.allocator, "                </array>\n");
    if (object.get("mimeTypes")) |mime_types| {
        if (mime_types != .array) return error.InvalidFileAssociationMimeTypes;
        try appendPlistKey(output, ctx.allocator, 16, "public.mime-type");
        try output.appendSlice(ctx.allocator, "                <array>\n");
        for (mime_types.array.items) |mime| {
            if (mime != .string or mime.string.len == 0) return error.InvalidFileAssociationMimeTypes;
            try appendXmlString(output, ctx.allocator, 20, mime.string);
        }
        try output.appendSlice(ctx.allocator, "                </array>\n");
    }
    try output.appendSlice(ctx.allocator, "            </dict>\n        </dict>\n");
}

fn validFileAssociation(value: std.json.Value) bool {
    if (value != .object) return false;
    const name = getStringFieldFromObject(value.object, "name") orelse return false;
    if (name.len == 0) return false;
    if (fileAssociationUti(value.object) != null) return true;
    for (fileAssociationExtensions(value.object)) |extension| {
        if (cleanFileExtension(extension) != null) return true;
    }
    return false;
}

fn cleanFileExtension(value: std.json.Value) ?[]const u8 {
    if (value != .string) return null;
    const cleaned = if (std.mem.startsWith(u8, value.string, "."))
        value.string[1..]
    else
        value.string;
    return if (cleaned.len == 0) null else cleaned;
}

fn documentIconStem(ctx: *const Context, association: std.json.ObjectMap) !?[]const u8 {
    const icon = getStringFieldFromObject(association, "icon") orelse return null;
    const source = try absoluteProjectPath(ctx, icon);
    if (!pathExists(ctx.io, source)) return null;
    return std.fs.path.stem(std.fs.path.basename(icon));
}

fn appendUtiString(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    indent: usize,
    identifier: []const u8,
    extension: []const u8,
) !void {
    try appendSpaces(output, allocator, indent);
    try output.appendSlice(allocator, "<string>");
    try appendXmlEscaped(output, allocator, identifier);
    try output.append(allocator, '.');
    try appendXmlEscaped(output, allocator, extension);
    try output.appendSlice(allocator, "</string>\n");
}

fn appendXmlString(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    indent: usize,
    value: []const u8,
) !void {
    try appendSpaces(output, allocator, indent);
    try output.appendSlice(allocator, "<string>");
    try appendXmlEscaped(output, allocator, value);
    try output.appendSlice(allocator, "</string>\n");
}

fn cefHelperBaseName(main_process: MainProcess) []const u8 {
    return switch (main_process) {
        .bun => "bun",
        .cottontail => "cottontail",
        .spark => "spark",
        .hop => "hop",
        .zig => "main",
        .rust, .go, .odin => "main",
    };
}

const cef_helper_suffixes = [_][]const u8{
    " Helper",
    " Helper (Alerts)",
    " Helper (GPU)",
    " Helper (Plugin)",
    " Helper (Renderer)",
};

// libNativeWrapper.dll is delay-linked against libcef.dll and checks for CEF
// beside the main executable before initializing it. DLLs, ICU and V8 data
// live there once; resources and locales remain under cef/, matching the
// native wrapper's resources_dir_path. Keep the Vulkan manifest beside its DLL
// because its library_path is relative to that manifest.
const windows_cef_root_files = [_][]const u8{
    "libcef.dll",
    "chrome_elf.dll",
    "d3dcompiler_47.dll",
    "dxcompiler.dll",
    "dxil.dll",
    "libEGL.dll",
    "libGLESv2.dll",
    "vk_swiftshader.dll",
    "vulkan-1.dll",
    "icudtl.dat",
    "v8_context_snapshot.bin",
    "vk_swiftshader_icd.json",
};

// CEF also loads these resources beside its executable despite the configured
// resources_dir_path. Windows runtime validation without the root copies logs
// missing resources and extension-manifest errors, so retain both locations,
// including the 200% resource pack for high-DPI executable-relative lookups.
const windows_cef_shared_resources = [_][]const u8{
    "chrome_100_percent.pak",
    "chrome_200_percent.pak",
    "resources.pak",
};

const linux_cef_shared_libraries = [_][]const u8{
    "libcef.so",
    "libEGL.so",
    "libGLESv2.so",
    "libvk_swiftshader.so",
    "libvulkan.so.1",
};

const linux_cef_root_resources = [_][]const u8{
    "icudtl.dat",
    "v8_context_snapshot.bin",
    "snapshot_blob.bin",
    "resources.pak",
    "chrome_100_percent.pak",
    "chrome_200_percent.pak",
    "locales",
    "chrome-sandbox",
    "vk_swiftshader_icd.json",
};

fn copyWindowsBundledCef(ctx: *const Context, bundle: AppBundlePaths, platform_paths: PlatformPaths, main_process: MainProcess) !void {
    const cef_dest = try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, "cef" });
    var source_dir = try std.Io.Dir.openDirAbsolute(ctx.io, platform_paths.cef_dir, .{ .iterate = true });
    defer source_dir.close(ctx.io);
    var entries = source_dir.iterate();
    while (try entries.next(ctx.io)) |entry| {
        const beside_executable = for (windows_cef_root_files) |file_name| {
            if (std.mem.eql(u8, entry.name, file_name)) break true;
        } else false;
        const source_path = try std.fs.path.join(ctx.allocator, &.{ platform_paths.cef_dir, entry.name });
        const destination = try std.fs.path.join(ctx.allocator, &.{ if (beside_executable) bundle.exec_dir else cef_dest, entry.name });
        try copyPath(ctx, source_path, destination);
    }

    for (windows_cef_shared_resources) |file_name| {
        const source_path = try std.fs.path.join(ctx.allocator, &.{ platform_paths.cef_dir, file_name });
        if (pathExists(ctx.io, source_path)) {
            try copyPath(ctx, source_path, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, file_name }));
        }
    }

    if (!pathExists(ctx.io, platform_paths.process_helper)) return;

    const base_name = cefHelperBaseName(main_process);
    for (cef_helper_suffixes) |suffix| {
        const helper_name = try std.fmt.allocPrint(ctx.allocator, "{s}{s}.exe", .{ base_name, suffix });
        try copyPath(ctx, platform_paths.process_helper, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, helper_name }));
    }
}

fn copyLinuxBundledCef(ctx: *const Context, bundle: AppBundlePaths, platform_paths: PlatformPaths, main_process: MainProcess) !void {
    const cef_dest = try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, "cef" });
    try copyPath(ctx, platform_paths.cef_dir, cef_dest);

    for (linux_cef_root_resources) |file_name| {
        const source_path = try std.fs.path.join(ctx.allocator, &.{ platform_paths.cef_dir, file_name });
        if (pathExists(ctx.io, source_path)) {
            try copyPath(ctx, source_path, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, file_name }));
        }
    }

    for (linux_cef_shared_libraries) |file_name| {
        const source_path = try std.fs.path.join(ctx.allocator, &.{ platform_paths.cef_dir, file_name });
        if (!pathExists(ctx.io, source_path)) continue;

        const dest_path = try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, file_name });
        std.Io.Dir.cwd().deleteFile(ctx.io, dest_path) catch {};
        const link_target = try std.fs.path.join(ctx.allocator, &.{ "cef", file_name });
        std.Io.Dir.cwd().symLink(ctx.io, link_target, dest_path, .{}) catch {
            try copyPath(ctx, source_path, dest_path);
        };
    }

    if (!pathExists(ctx.io, platform_paths.process_helper)) return;

    const base_name = cefHelperBaseName(main_process);
    for (cef_helper_suffixes) |suffix| {
        const helper_name = try std.fmt.allocPrint(ctx.allocator, "{s}{s}", .{ base_name, suffix });
        try copyPath(ctx, platform_paths.process_helper, try std.fs.path.join(ctx.allocator, &.{ bundle.exec_dir, helper_name }));
    }
}

fn copyBundledCef(ctx: *const Context, bundle: AppBundlePaths, platform_paths: PlatformPaths, main_process: MainProcess) !void {
    if (!pathExists(ctx.io, platform_paths.cef_dir)) return;

    switch (builtin.os.tag) {
        .macos => {
            const frameworks_dir = bundle.frameworks_dir orelse return;
            const framework_source = try std.fs.path.join(ctx.allocator, &.{ platform_paths.cef_dir, "Chromium Embedded Framework.framework" });
            const framework_dest = try std.fs.path.join(ctx.allocator, &.{ frameworks_dir, "Chromium Embedded Framework.framework" });
            try copyPath(ctx, framework_source, framework_dest);

            const base_name = cefHelperBaseName(main_process);
            const helper_names = [_][]const u8{
                try std.fmt.allocPrint(ctx.allocator, "{s} Helper", .{base_name}),
                try std.fmt.allocPrint(ctx.allocator, "{s} Helper (Alerts)", .{base_name}),
                try std.fmt.allocPrint(ctx.allocator, "{s} Helper (GPU)", .{base_name}),
                try std.fmt.allocPrint(ctx.allocator, "{s} Helper (Plugin)", .{base_name}),
                try std.fmt.allocPrint(ctx.allocator, "{s} Helper (Renderer)", .{base_name}),
            };
            for (helper_names) |helper_name| {
                const helper_app_name = try std.fmt.allocPrint(ctx.allocator, "{s}.app", .{helper_name});
                const helper_dest = try std.fs.path.join(ctx.allocator, &.{ frameworks_dir, helper_app_name, "Contents", "MacOS", helper_name });
                try copyPath(ctx, platform_paths.process_helper, helper_dest);
            }
        },
        .windows => try copyWindowsBundledCef(ctx, bundle, platform_paths, main_process),
        .linux => try copyLinuxBundledCef(ctx, bundle, platform_paths, main_process),
        else => {},
    }
}

test "preload scripts are resources rather than code-directory files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "platform");
    try tmp.dir.createDirPath(io, "bundle/Contents/MacOS");
    try tmp.dir.createDirPath(io, "bundle/Contents/Resources");
    try tmp.dir.writeFile(io, .{ .sub_path = "platform/preload-full.js", .data = "full" });
    try tmp.dir.writeFile(io, .{ .sub_path = "platform/preload-sandboxed.js", .data = "sandboxed" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const absolute_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const exec_dir = try std.fs.path.join(allocator, &.{ absolute_root, "bundle", "Contents", "MacOS" });
    const resources_dir = try std.fs.path.join(allocator, &.{ absolute_root, "bundle", "Contents", "Resources" });

    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = absolute_root,
    };
    const bundle = AppBundlePaths{
        .build_root = absolute_root,
        .bundle_root = absolute_root,
        .exec_dir = exec_dir,
        .resources_dir = resources_dir,
        .frameworks_dir = null,
        .app_code_dir = resources_dir,
    };
    const platform_paths = PlatformPaths{
        .shared_dist_dir = absolute_root,
        .electrobun_version = "2.0.0-test",
        .devkit = null,
        .projection = null,
        .launcher = "",
        .main_js = "",
        .preload_full_js = try std.fs.path.join(allocator, &.{ absolute_root, "platform", "preload-full.js" }),
        .preload_sandboxed_js = try std.fs.path.join(allocator, &.{ absolute_root, "platform", "preload-sandboxed.js" }),
        .core_lib = "",
        .native_wrapper = "",
        .native_wrapper_cef = "",
        .libasar = "",
        .process_helper = "",
        .cef_dir = "",
        .wgpu_lib = "",
        .wgpu_auxiliary_libraries = &.{},
        .extractor = "",
        .bsdiff = "",
        .bspatch = "",
        .zig_zstd = "",
    };

    try copyBundledPreloadScripts(&ctx, bundle, platform_paths);

    try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ resources_dir, "preload-full.js" })));
    try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ resources_dir, "preload-sandboxed.js" })));
    try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ exec_dir, "preload-full.js" })));
    try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ exec_dir, "preload-sandboxed.js" })));
}

test "bundled extractor is an uninstall manager resource" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "platform");
    try tmp.dir.createDirPath(io, "bundle/Resources");
    try tmp.dir.writeFile(io, .{ .sub_path = "platform/extractor", .data = "EXTRACTOR" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const absolute_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const resources_dir = try std.fs.path.join(allocator, &.{ absolute_root, "bundle", "Resources" });

    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = absolute_root,
    };
    const bundle = AppBundlePaths{
        .build_root = absolute_root,
        .bundle_root = absolute_root,
        .exec_dir = absolute_root,
        .resources_dir = resources_dir,
        .frameworks_dir = null,
        .app_code_dir = resources_dir,
    };
    const platform_paths = PlatformPaths{
        .shared_dist_dir = absolute_root,
        .electrobun_version = "2.0.0-test",
        .devkit = null,
        .projection = null,
        .launcher = "",
        .main_js = "",
        .preload_full_js = "",
        .preload_sandboxed_js = "",
        .core_lib = "",
        .native_wrapper = "",
        .native_wrapper_cef = "",
        .libasar = "",
        .process_helper = "",
        .cef_dir = "",
        .wgpu_lib = "",
        .wgpu_auxiliary_libraries = &.{},
        .extractor = try std.fs.path.join(allocator, &.{ absolute_root, "platform", "extractor" }),
        .bsdiff = "",
        .bspatch = "",
        .zig_zstd = "",
    };

    try copyBundledUninstallManager(&ctx, bundle, platform_paths);

    const uninstall_path = try std.fs.path.join(allocator, &.{ resources_dir, bundled_uninstall_manager_file_name });
    const contents = try std.Io.Dir.cwd().readFileAlloc(io, uninstall_path, allocator, .limited(1024));
    try std.testing.expectEqualStrings("EXTRACTOR", contents);
}

test "bundled CEF layouts match the native wrapper contract" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "platform/cef/Resources/locales");
    try tmp.dir.createDirPath(io, "bundle/bin");
    for (windows_cef_root_files) |file_name| {
        const source_sub_path = try std.fs.path.join(std.testing.allocator, &.{ "platform", "cef", file_name });
        defer std.testing.allocator.free(source_sub_path);
        try tmp.dir.writeFile(io, .{
            .sub_path = source_sub_path,
            .data = file_name,
        });
    }
    for (linux_cef_shared_libraries) |file_name| {
        const source_sub_path = try std.fs.path.join(std.testing.allocator, &.{ "platform", "cef", file_name });
        defer std.testing.allocator.free(source_sub_path);
        try tmp.dir.writeFile(io, .{ .sub_path = source_sub_path, .data = file_name });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "platform/cef/icudtl.dat", .data = "icu" });
    const windows_resources = [_][]const u8{ "resources.pak", "chrome_100_percent.pak", "chrome_200_percent.pak" };
    for (windows_resources) |file_name| {
        const sub_path = try std.fs.path.join(std.testing.allocator, &.{ "platform", "cef", file_name });
        defer std.testing.allocator.free(sub_path);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = file_name });
    }
    try tmp.dir.createDirPath(io, "platform/cef/locales");
    try tmp.dir.writeFile(io, .{ .sub_path = "platform/cef/locales/en-US.pak", .data = "locale" });
    try tmp.dir.writeFile(io, .{ .sub_path = "platform/cef/Resources/locales/en-US.pak", .data = "locale" });
    try tmp.dir.writeFile(io, .{ .sub_path = "platform/process_helper.exe", .data = "helper" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const absolute_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const cef_dir = try std.fs.path.join(allocator, &.{ absolute_root, "platform", "cef" });
    const process_helper = try std.fs.path.join(allocator, &.{ absolute_root, "platform", "process_helper.exe" });
    const exec_dir = try std.fs.path.join(allocator, &.{ absolute_root, "bundle", "bin" });

    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = absolute_root,
    };
    const bundle = AppBundlePaths{
        .build_root = absolute_root,
        .bundle_root = absolute_root,
        .exec_dir = exec_dir,
        .resources_dir = absolute_root,
        .frameworks_dir = null,
        .app_code_dir = absolute_root,
    };
    const platform_paths = PlatformPaths{
        .shared_dist_dir = absolute_root,
        .electrobun_version = "2.0.0-test",
        .devkit = null,
        .projection = null,
        .launcher = "",
        .main_js = "",
        .preload_full_js = "",
        .preload_sandboxed_js = "",
        .core_lib = "",
        .native_wrapper = "",
        .native_wrapper_cef = "",
        .libasar = "",
        .process_helper = process_helper,
        .cef_dir = cef_dir,
        .wgpu_lib = "",
        .wgpu_auxiliary_libraries = &.{},
        .extractor = "",
        .bsdiff = "",
        .bspatch = "",
        .zig_zstd = "",
    };

    try copyWindowsBundledCef(&ctx, bundle, platform_paths, .bun);

    for (windows_cef_root_files) |file_name| {
        try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ exec_dir, file_name })));
        try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ exec_dir, "cef", file_name })));
        try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ cef_dir, file_name })));
    }
    for (windows_resources) |file_name| {
        const resource_path = try std.fs.path.join(allocator, &.{ exec_dir, "cef", file_name });
        const root_path = try std.fs.path.join(allocator, &.{ exec_dir, file_name });
        const resource_bytes = try std.Io.Dir.cwd().readFileAlloc(io, resource_path, allocator, .limited(100));
        try std.testing.expectEqualStrings(file_name, resource_bytes);
        const root_bytes = try std.Io.Dir.cwd().readFileAlloc(io, root_path, allocator, .limited(100));
        try std.testing.expectEqualStrings(file_name, root_bytes);
    }
    try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ exec_dir, "cef", "Resources", "locales", "en-US.pak" })));
    for (cef_helper_suffixes) |suffix| {
        const helper_name = try std.fmt.allocPrint(allocator, "bun{s}.exe", .{suffix});
        try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ exec_dir, helper_name })));
    }

    if (builtin.os.tag == .linux) {
        try copyLinuxBundledCef(&ctx, bundle, platform_paths, .bun);
        for (linux_cef_shared_libraries) |file_name| {
            try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ exec_dir, file_name })));
        }
        try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ exec_dir, "icudtl.dat" })));
        try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ exec_dir, "locales", "en-US.pak" })));
        for (cef_helper_suffixes) |suffix| {
            const helper_name = try std.fmt.allocPrint(allocator, "bun{s}", .{suffix});
            try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ exec_dir, helper_name })));
        }
    }
}

fn sparkManagedUpdateIdentity(ctx: *const Context, config: CommandContext, main_process: MainProcess) !?std.json.Value {
    if (main_process != .spark or config.build_env == .dev) return null;
    const build = getObjectField(config.root, "build") orelse return null;
    const spark = getObjectFieldFromObject(build, "spark") orelse return null;
    if (!getBoolFieldFromObject(spark, "managedUpdateControls")) return null;
    const managed = releaseManagedConfig(config.root) orelse return null;
    // Use the installed app's URL rules, including verified custom domains.
    // External and disabled update authorities have no direct update URL.
    if ((try releaseBaseUrl(ctx, config.root)).len == 0) return null;
    return try managedPublicMetadata(ctx, managed);
}

test "Spark managed update controls require explicit opt-in and direct managed release metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ctx = Context{
        .init = undefined,
        .io = std.testing.io,
        .allocator = allocator,
        .environ_map = &environment,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator),
    };
    const Case = struct {
        channel: BuildEnvironment = .stable,
        process: []const u8 = "spark",
        spark: []const u8 = "{\"managedUpdateControls\":true}",
        release: []const u8 = "{\"managed\":{\"appId\":\"app_test\"}}",
        enabled: bool = false,
    };
    for ([_]Case{
        .{ .channel = .canary, .enabled = true },
        .{ .release = "{\"managed\":{\"appId\":\"app_test\"},\"updateAuthority\":\"direct\",\"baseUrl\":\"https://updates.example.test\"}", .enabled = true },
        .{ .release = "{\"managed\":{\"appId\":\"app_test\",\"apiUrl\":\"https://API.Example.test:443/\"}}", .enabled = true },
        .{ .channel = .dev },
        .{ .process = "bun" },
        .{ .process = "hop" },
        .{ .spark = "{}" },
        .{ .spark = "{\"managedUpdateControls\":false}" },
        .{ .spark = "{\"managedUpdateControls\":\"true\"}" },
        .{ .release = "{}" },
        .{ .release = "{\"baseUrl\":\"https://static.example.test\"}" },
        .{ .release = "{\"managed\":{\"appId\":\"app_test\"},\"updateAuthority\":\"external\"}" },
        .{ .release = "{\"managed\":{\"appId\":\"app_test\"},\"updateAuthority\":\"none\"}" },
    }) |case| {
        const raw = try std.fmt.allocPrint(allocator,
            \\{{"app":{{"name":"Example","identifier":"com.example.app","version":"1.2.3"}},"build":{{"mainProcess":"{s}","spark":{s}}},"release":{s}}}
        , .{ case.process, case.spark, case.release });
        const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, raw, .{});
        const config = CommandContext{ .raw_json = raw, .root = root, .build_env = case.channel };
        const json = try bundledRuntimeMetadataJson(&ctx, config, .{ .electrobun_version = "2.0.0", .bun_runtime_version = "1.3.0" });
        const metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        const controls = metadata.object.get("managedUpdateControls");
        if (case.enabled) {
            try std.testing.expect(controls != null and controls.? == .bool and controls.?.bool);
            // Spark checks the build identity against Core's installed version
            // before exposing controls. A boolean alone never enables the menu.
            const bundle = try appBundlePaths(&ctx, config);
            try std.Io.Dir.cwd().createDirPath(ctx.io, bundle.resources_dir);
            try writeVersionMetadata(&ctx, config, bundle, "buildhash");
            const path = try std.fs.path.join(allocator, &.{ bundle.resources_dir, "version.json" });
            const bytes = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, allocator, .limited(64 * 1024));
            const version = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{});
            const managed = getObjectField(metadata, "managed") orelse return error.MissingSparkUpdateIdentity;
            const installed = getObjectField(version, "managed").?;
            try std.testing.expectEqual(@as(usize, 2), managed.count());
            for ([_][]const u8{ "appId", "apiUrl" }) |key| {
                try std.testing.expectEqualStrings(getStringFieldFromObject(installed, key).?, getStringFieldFromObject(managed, key).?);
            }
            try std.testing.expectEqualStrings(getStringField(version, "channel").?, getStringField(metadata, "buildEnvironment").?);
            try std.testing.expectEqualStrings("direct", getStringField(metadata, "updateAuthority").?);
        } else {
            try std.testing.expect(controls == null);
            try std.testing.expect(metadata.object.get("managed") == null);
        }
    }
}

fn bundledRuntimeMetadataJson(
    ctx: *const Context,
    config: CommandContext,
    provenance: BundledRuntimeProvenance,
) ![]const u8 {
    const runtime_value = getValueFieldFromObject(config.root.object, "runtime") orelse std.json.Value{ .object = .empty };
    const platform = platformBuildObject(config.root);
    const main_process = try getMainProcess(config.root);

    var available_renderers = std.json.Array.init(ctx.allocator);
    try available_renderers.append(.{ .string = "native" });
    if (bundleUsesCef(config.root)) try available_renderers.append(.{ .string = "cef" });

    var metadata: std.json.ObjectMap = .empty;
    try metadata.put(ctx.allocator, "mainProcess", .{ .string = mainProcessName(main_process) });
    const bun_aot = try bunAotEnabled(config.root);
    if (bun_aot) try metadata.put(ctx.allocator, "bunAotVersion", .{ .integer = 1 });
    try metadata.put(ctx.allocator, "electrobunVersion", .{ .string = provenance.electrobun_version });
    if (main_process == .bun or
        (main_process == .cottontail and provenance.cottontail_runtime_version != null and provenance.cottontail_local_override == null))
    {
        var runtime_versions: std.json.ObjectMap = .empty;
        switch (main_process) {
            .bun => try runtime_versions.put(ctx.allocator, "bun", .{ .string = provenance.bun_runtime_version }),
            .cottontail => try runtime_versions.put(ctx.allocator, "cottontail", .{ .string = provenance.cottontail_runtime_version.? }),
            else => unreachable,
        }
        try metadata.put(ctx.allocator, "runtimeVersions", .{ .object = runtime_versions });
    }
    if (main_process == .cottontail) {
        if (provenance.cottontail_local_override) |local| {
            var runtime_override: std.json.ObjectMap = .empty;
            try runtime_override.put(ctx.allocator, "source", .{ .string = "local" });
            try runtime_override.put(ctx.allocator, "executable", .{ .string = local.executable });
            try runtime_override.put(ctx.allocator, "sourceExecutableSha256", .{ .string = local.sourceExecutableSha256 });
            var overrides: std.json.ObjectMap = .empty;
            try overrides.put(ctx.allocator, "cottontail", .{ .object = runtime_override });
            try metadata.put(ctx.allocator, "runtimeOverrides", .{ .object = overrides });
        }
    }
    try metadata.put(
        ctx.allocator,
        "defaultRenderer",
        .{ .string = if (platform) |value| getStringFieldFromObject(value, "defaultRenderer") orelse "native" else "native" },
    );
    try metadata.put(ctx.allocator, "availableRenderers", .{ .array = available_renderers });
    try metadata.put(ctx.allocator, "buildEnvironment", .{ .string = buildEnvironmentName(config.build_env) });
    if (try distributionTarget(config)) |target| {
        try metadata.put(ctx.allocator, "packageTarget", .{ .string = @tagName(target) });
        try metadata.put(ctx.allocator, "updateAuthority", .{ .string = packageUpdateAuthority(target) });
    } else {
        try metadata.put(ctx.allocator, "updateAuthority", .{ .string = try releaseUpdateAuthority(config.root) });
        if (try sparkManagedUpdateIdentity(ctx, config, main_process)) |identity| {
            try metadata.put(ctx.allocator, "managed", identity);
            try metadata.put(ctx.allocator, "managedUpdateControls", .{ .bool = true });
        }
    }
    if (getObjectField(config.root, "insights")) |settings| {
        var insights = try managedPublicMetadata(ctx, settings);
        // The same app's Insights requests may use its custom managed origin.
        // An explicit endpoint or unrelated Insights app keeps its own routing.
        if (settings.get("apiUrl") == null) {
            if (releaseManagedConfig(config.root)) |managed| {
                if (std.mem.eql(u8, try managedAppId(settings), try managedAppId(managed))) {
                    if (try managedCustomBaseUrl(ctx, config.root)) |base| try insights.object.put(ctx.allocator, "apiUrl", .{ .string = base });
                }
            }
        }
        if (settings.get("enabled")) |enabled| {
            if (enabled != .bool) return error.InvalidInsightsConfig;
            try insights.object.put(ctx.allocator, "enabled", enabled);
        }
        try metadata.put(ctx.allocator, "insights", insights);
    }
    try metadata.put(ctx.allocator, "runtime", runtime_value);
    try appendWindowsWebView2Settings(ctx.allocator, &metadata, config.root, builtin.os.tag == .windows);

    if (platform) |value| {
        if (value.get("chromiumFlags")) |chromium_flags| {
            if (chromium_flags == .object and chromium_flags.object.count() > 0) {
                try metadata.put(ctx.allocator, "chromiumFlags", chromium_flags);
            }
        }
    }

    // The launcher cannot read build.json at or above 10 KiB. Keep existing
    // helper ownership ahead of optional menu metadata on oversized builds.
    const limit = launcher_metadata_limit;
    if (config.helpers.len != 0 and provenance.supports_sidecar_owner) {
        try metadata.put(ctx.allocator, "sidecarOwnerVersion", .{ .integer = 1 });
    }
    var bytes = try std.json.Stringify.valueAlloc(ctx.allocator, std.json.Value{ .object = metadata }, .{});
    if (bytes.len >= limit and metadata.swapRemove("managedUpdateControls")) {
        ctx.allocator.free(bytes);
        _ = metadata.swapRemove("managed");
        ctx.writeStderr("hutch electrobun: build.json reached the launcher metadata limit, omitting managed Spark update controls\n", .{});
        bytes = try std.json.Stringify.valueAlloc(ctx.allocator, std.json.Value{ .object = metadata }, .{});
    }
    if (bytes.len >= limit and metadata.swapRemove("sidecarOwnerVersion")) {
        ctx.allocator.free(bytes);
        ctx.writeStderr("hutch electrobun: build.json reached the launcher metadata limit, keeping legacy sidecar ownership\n", .{});
        bytes = try std.json.Stringify.valueAlloc(ctx.allocator, std.json.Value{ .object = metadata }, .{});
    }
    if (bytes.len >= limit and bun_aot) {
        ctx.allocator.free(bytes);
        ctx.writeStderr("hutch electrobun: Bun AOT needs build.json below the launcher's 10 KiB limit. Reduce runtime metadata.\n", .{});
        return error.BunAotMetadataTooLarge;
    }
    return bytes;
}

fn writeBundledRuntimeMetadata(
    ctx: *const Context,
    config: CommandContext,
    bundle: AppBundlePaths,
    platform_paths: PlatformPaths,
) !void {
    const identifier = try getAppIdentifier(ctx, config);
    const app_name = try appDisplayName(ctx, config);
    const version_name = try getAppVersion(ctx, config.root);
    const devkit = platform_paths.devkit orelse return error.ElectrobunDevkitNotPrepared;
    const local_cottontail = if (try getMainProcess(config.root) == .cottontail)
        try configuredBundledCottontailOverride(ctx, config.build_env)
    else
        null;
    const build_json = try bundledRuntimeMetadataJson(ctx, config, .{
        .electrobun_version = devkit.version,
        .supports_sidecar_owner = devkit.supports_sidecar_owner,
        .bun_runtime_version = if (devkit.runtime.bun != null)
            devkit.toolchains.bun
        else
            try configuredToolchainVersion(config.root, .bun, devkit.toolchains.bun),
        .cottontail_runtime_version = if (local_cottontail != null) null else devkit.toolchains.cottontail,
        .cottontail_local_override = if (local_cottontail) |executable| try localCottontailProvenance(ctx, executable) else null,
    });
    var version_metadata: std.json.ObjectMap = .empty;
    try version_metadata.put(ctx.allocator, "version", .{ .string = version_name });
    try version_metadata.put(ctx.allocator, "hash", .{ .string = "dev" });
    try version_metadata.put(ctx.allocator, "channel", .{ .string = buildEnvironmentName(config.build_env) });
    try version_metadata.put(ctx.allocator, "name", .{ .string = app_name });
    try version_metadata.put(ctx.allocator, "identifier", .{ .string = identifier });
    try version_metadata.put(ctx.allocator, "baseUrl", .{ .string = "" });
    // postBuild and postWrap see the same update policy as the finalized app.
    if (try distributionTarget(config)) |target| {
        try version_metadata.put(ctx.allocator, "packageTarget", .{ .string = @tagName(target) });
        try version_metadata.put(ctx.allocator, "updateAuthority", .{ .string = packageUpdateAuthority(target) });
    } else {
        try version_metadata.put(ctx.allocator, "updateAuthority", .{ .string = try releaseUpdateAuthority(config.root) });
        if (releaseManagedConfig(config.root)) |managed| try version_metadata.put(ctx.allocator, "managed", try managedPublicMetadata(ctx, managed));
    }
    const version_json = try std.json.Stringify.valueAlloc(ctx.allocator, std.json.Value{ .object = version_metadata }, .{});

    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "build.json" }),
        .data = build_json,
    });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fs.path.join(ctx.allocator, &.{ bundle.resources_dir, "version.json" }),
        .data = version_json,
    });
}

test "bundled Cottontail metadata distinguishes explicit local mode from build-time overrides" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const root_path = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = cottontailBinaryFileName(), .data = "local runtime fixture" });
    try writeLocalCottontailTestComponents(tmp.dir, io);
    const binary = try tmp.dir.realPathFileAlloc(io, cottontailBinaryFileName(), allocator);
    try env_map.put("DASH_COTTONTAIL", binary);
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = binary,
        .project_root = root_path,
    };
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"app":{"name":"Test","identifier":"test.local-runtime","version":"1.0.0"},"build":{"mainProcess":"cottontail"}}
    , .{});
    const config = CommandContext{ .raw_json = "", .root = root, .build_env = .dev };
    var bundle = std.mem.zeroes(AppBundlePaths);
    bundle.resources_dir = root_path;
    var paths = std.mem.zeroes(PlatformPaths);
    var devkit = std.mem.zeroes(electrobun_devkit.Resolution);
    devkit.version = "2.0.2-beta.22";
    devkit.toolchains.bun = "1.3.10";
    devkit.toolchains.cottontail = "0.7.0-canary.6";
    paths.devkit = devkit;

    for ([_]?[]const u8{ null, "0", "1" }) |flag| {
        if (flag) |value| try env_map.put("DASH_USE_LOCAL_COTTONTAIL", value);
        try writeBundledRuntimeMetadata(&ctx, config, bundle, paths);
        const json = try tmp.dir.readFileAlloc(io, "build.json", allocator, .limited(64 * 1024));
        const metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
        if (flag != null and std.mem.eql(u8, flag.?, "1")) {
            try std.testing.expect(metadata.object.get("runtimeVersions") == null);
            const runtime = metadata.object.get("runtimeOverrides").?.object.get("cottontail").?;
            try std.testing.expectEqualStrings("local", getStringField(runtime, "source").?);
            try std.testing.expectEqualStrings(binary, getStringField(runtime, "executable").?);
            try std.testing.expectEqualStrings((try localCottontailProvenance(&ctx, binary)).sourceExecutableSha256, getStringField(runtime, "sourceExecutableSha256").?);
        } else {
            try std.testing.expect(metadata.object.get("runtimeOverrides") == null);
            try std.testing.expectEqualStrings("0.7.0-canary.6", getStringFieldFromObject(metadata.object.get("runtimeVersions").?.object, "cottontail").?);
        }
    }
}

test "Bun AOT requires an explicit boolean, a Bun main process and bundled dependencies" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "{}", "{\"build\":{\"bun\":{}}}", "{\"build\":{\"bun\":{\"aot\":false}}}" }) |source| {
        try t.expect(!try bunAotEnabled(try std.json.parseFromSliceLeaky(std.json.Value, a, source, .{})));
    }
    const invalid = [_]struct { json: []const u8, err: anyerror }{
        .{ .json = "{\"build\":{\"bun\":{\"aot\":\"true\"}}}", .err = error.InvalidBunAot },
        .{ .json = "{\"build\":{\"bun\":{\"aot\":{}}}}", .err = error.InvalidBunAot },
        .{ .json = "{\"build\":{\"spark\":{},\"bun\":{\"aot\":true}}}", .err = error.BunAotRequiresBun },
        .{ .json = "{\"build\":{\"mainProcess\":\"cottontail\",\"bun\":{\"aot\":true}}}", .err = error.BunAotRequiresBun },
        .{ .json = "{\"build\":{\"bun\":{\"aot\":true,\"external\":[\"private-pkg\"]}}}", .err = error.BunAotExternalPackages },
    };
    for (invalid) |case| {
        const root = try std.json.parseFromSliceLeaky(std.json.Value, a, case.json, .{});
        try t.expectError(case.err, bunAotEnabled(root));
    }
}

test "Bun AOT preflights the launcher, target, effective compiler and inspector" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var ctx = Context{ .init = undefined, .io = t.io, .allocator = a, .environ_map = &env, .self_exe_path = "", .project_root = "" };
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"build":{"mainProcess":"bun","bun":{"aot":true,"external":[]}}}
    , .{});
    try t.expect(try bunAotEnabled(root));
    var kit = std.mem.zeroes(electrobun_devkit.Resolution);
    kit.toolchains.bun = "1.5.0";
    try t.expectError(error.BunAotDevkitRequired, validateBunAotToolchain(&ctx, root, kit));
    kit.supports_bun_aot = true;
    try validateBunAotToolchain(&ctx, root, kit);
    const old = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"build":{"bun":{"aot":true,"version":"1.4.4"}}}
    , .{});
    try t.expectError(error.BunAotCompilerRequired, validateBunAotToolchain(&ctx, old, kit));
    ctx.target = .{ .arch = if (builtin.cpu.arch == .aarch64) .x86_64 else .aarch64 };
    try t.expectError(error.UnsupportedCrossArchitectureBunAot, validateBunAotToolchain(&ctx, root, kit));
    try t.expectError(error.UnsupportedMainProcessInspector, resolveMainProcessInspectorForRun(&ctx, root, &.{"--inspect"}));
    try t.expect(try resolveMainProcessInspectorForRun(&ctx, root, &.{"--no-inspect"}) == null);
}

test "Bun AOT metadata only changes the command for standalone apps and never silently falls back" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    const ctx = Context{ .init = undefined, .io = t.io, .allocator = a, .environ_map = &env, .self_exe_path = "", .project_root = "" };
    const kit = BundledRuntimeProvenance{ .electrobun_version = "2.0.9", .bun_runtime_version = "1.5.0", .supports_sidecar_owner = true };
    const source =
        \\{"build":{"bun":{"aot":true},"sidecars":{"worker":{"binary":"worker.exe"}}}}
    ;
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, source, .{});
    var config = CommandContext{ .root = root, .raw_json = source, .build_env = .dev, .helpers = try resolveSidecars(&ctx, root) };
    const encoded = try bundledRuntimeMetadataJson(&ctx, config, kit);
    const metadata = try std.json.parseFromSliceLeaky(std.json.Value, a, encoded, .{});
    try t.expectEqualStrings("bun", getStringField(metadata, "mainProcess").?);
    try t.expectEqualStrings("1.5.0", getStringField(metadata.object.get("runtimeVersions").?, "bun").?);
    try t.expectEqual(@as(i64, 1), metadata.object.get("bunAotVersion").?.integer);
    try t.expectEqual(@as(i64, 1), metadata.object.get("sidecarOwnerVersion").?.integer);
    const padding: [10240]u8 = @splat('x');
    try config.root.object.put(a, "runtime", .{ .string = &padding });
    try t.expectError(error.BunAotMetadataTooLarge, bundledRuntimeMetadataJson(&ctx, config, kit));
    _ = config.root.object.swapRemove("runtime");
    _ = config.root.object.getPtr("build").?.object.swapRemove("bun");
    const normal = try bundledRuntimeMetadataJson(&ctx, config, kit);
    try t.expect((try std.json.parseFromSliceLeaky(std.json.Value, a, normal, .{})).object.get("bunAotVersion") == null);
}

test "Bun AOT rechecks the actual launcher contract after hook and Flatpak edits" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    const project = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const ctx = Context{ .init = undefined, .io = t.io, .allocator = a, .environ_map = &env, .self_exe_path = "", .project_root = project };
    const resources = try std.fs.path.join(a, &.{ project, "Resources" });
    try tmp.dir.createDirPath(t.io, "Resources");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "Resources/version.json", .data = "{}" });
    const path = "Resources/build.json";
    for ([_][]const u8{
        "{\"mainProcess\":\"bun\"}",
        "{\"mainProcess\":\"spark\",\"bunAotVersion\":1}",
        "{\"mainProcess\":\"bun\",\"bunAotVersion\":\"1\"}",
    }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = bad });
        try t.expectError(error.InvalidBunAotMetadata, checkBunAotMetadata(&ctx, resources));
    }
    const padding: [launcher_metadata_limit - 96]u8 = @splat('x');
    const json = try std.json.Stringify.valueAlloc(a, .{ .mainProcess = "bun", .bunAotVersion = 1, .runtime = .{ .message = &padding } }, .{});
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = json });
    try checkBunAotMetadata(&ctx, resources);
    try annotateFlatpakPayloadMetadata(&ctx, project);
    try t.expectError(error.BunAotMetadataTooLarge, checkBunAotMetadata(&ctx, resources));
}

test "bundled runtime metadata pairs only helper apps built with a supporting launcher" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    const ctx = Context{
        .init = undefined,
        .io = t.io,
        .allocator = a,
        .environ_map = &env,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = "",
    };
    const config_json =
        \\{"build":{"mainProcess":"spark","sidecars":{"converter":{"binary":"convert.exe"}}}}
    ;
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, config_json, .{});
    const helpers = try resolveSidecars(&ctx, root);
    try t.expectEqual(@as(usize, 1), helpers.len);
    var config = CommandContext{ .root = root, .raw_json = config_json, .build_env = .dev };
    var kit = BundledRuntimeProvenance{ .electrobun_version = "2.0.0", .bun_runtime_version = "1.4.0" };
    const original = try bundledRuntimeMetadataJson(&ctx, config, kit);
    kit.supports_sidecar_owner = true;
    try t.expectEqualStrings(original, try bundledRuntimeMetadataJson(&ctx, config, kit));
    config.helpers = helpers;
    const paired = try std.json.parseFromSliceLeaky(std.json.Value, a, try bundledRuntimeMetadataJson(&ctx, config, kit), .{});
    try t.expectEqual(@as(i64, 1), paired.object.get("sidecarOwnerVersion").?.integer);
    kit.supports_sidecar_owner = false;
    try t.expectEqualStrings(original, try bundledRuntimeMetadataJson(&ctx, config, kit));
    kit.supports_sidecar_owner = true;
    var large: std.json.ObjectMap = .empty;
    const payload: [10240]u8 = @splat('a');
    try large.put(a, "payload", .{ .string = &payload });
    try config.root.object.put(a, "runtime", .{ .object = large });
    const legacy = try std.json.parseFromSliceLeaky(std.json.Value, a, try bundledRuntimeMetadataJson(&ctx, config, kit), .{});
    try t.expect(legacy.object.get("sidecarOwnerVersion") == null);
    try t.expectEqualStrings("spark", legacy.object.get("mainProcess").?.string);

    // A newly added menu identity cannot make a previously readable
    // launcher configuration lose its main process or helper ownership.
    const controlled =
        \\{"build":{"mainProcess":"spark","spark":{"managedUpdateControls":true},"sidecars":{"converter":{"binary":"convert.exe"}}},"release":{"managed":{"appId":"app_test"}},"runtime":{"padding":""}}
    ;
    config = .{ .raw_json = controlled, .root = try std.json.parseFromSliceLeaky(std.json.Value, a, controlled, .{}), .build_env = .canary, .helpers = helpers };
    const base = try bundledRuntimeMetadataJson(&ctx, config, kit);
    const padding = config.root.object.getPtr("runtime").?.object.getPtr("padding").?;
    for ([_]usize{ 10239, 10240, 10241 }) |size| {
        padding.* = .{ .string = payload[0 .. size - base.len] };
        const bytes = try bundledRuntimeMetadataJson(&ctx, config, kit);
        try t.expect(bytes.len < 10240);
        const meta = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
        try t.expectEqualStrings("spark", meta.object.get("mainProcess").?.string);
        try t.expectEqual(@as(i64, 1), meta.object.get("sidecarOwnerVersion").?.integer);
        try t.expectEqual(size < 10240, meta.object.contains("managedUpdateControls"));
        try t.expectEqual(size < 10240, meta.object.contains("managed"));
    }
}

test "bundled runtime metadata carries resolved provenance and CEF debugging policy inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = std.testing.io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = "",
    };
    const root = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{
        \\  "build": {
        \\    "mainProcess": "cottontail",
        \\    "mac": {
        \\      "bundleCEF": true,
        \\      "defaultRenderer": "cef",
        \\      "chromiumFlags": {"remote-debugging-port": "9331", "show-paint-rects": true}
        \\    },
        \\    "win": {
        \\      "bundleCEF": true,
        \\      "defaultRenderer": "cef",
        \\      "chromiumFlags": {"remote-debugging-port": "9332", "show-paint-rects": true}
        \\    },
        \\    "linux": {
        \\      "bundleCEF": true,
        \\      "defaultRenderer": "cef",
        \\      "chromiumFlags": {"remote-debugging-port": "9333", "show-paint-rects": true}
        \\    }
        \\  },
        \\  "runtime": {"exitOnLastWindowClosed": false}
        \\}
    ,
        .{},
    );
    const provenance: BundledRuntimeProvenance = .{
        .electrobun_version = "2.0.0-beta.1",
        .bun_runtime_version = "1.4.0",
        .cottontail_runtime_version = "0.5.0",
    };
    const json = try bundledRuntimeMetadataJson(&ctx, .{
        .raw_json = "",
        .root = root,
        .build_env = .dev,
    }, provenance);
    const metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});

    try std.testing.expectEqualStrings("dev", getStringField(metadata, "buildEnvironment").?);
    try std.testing.expectEqualStrings("2.0.0-beta.1", getStringField(metadata, "electrobunVersion").?);
    try std.testing.expectEqualStrings(
        "0.5.0",
        getStringFieldFromObject(metadata.object.get("runtimeVersions").?.object, "cottontail").?,
    );
    try std.testing.expectEqualStrings("cef", getStringField(metadata, "defaultRenderer").?);
    const renderers = metadata.object.get("availableRenderers").?;
    try std.testing.expectEqual(@as(usize, 2), renderers.array.items.len);

    const chromium_flags = metadata.object.get("chromiumFlags").?;
    const expected_port = switch (builtin.os.tag) {
        .macos => "9331",
        .windows => "9332",
        else => "9333",
    };
    try std.testing.expectEqualStrings(
        expected_port,
        getStringFieldFromObject(chromium_flags.object, "remote-debugging-port").?,
    );
    try std.testing.expect(chromium_flags.object.get("show-paint-rects").?.bool);
    try std.testing.expect(!metadata.object.get("runtime").?.object.get("exitOnLastWindowClosed").?.bool);

    const packaged_root = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"build":{"mainProcess":"cottontail"},"runtime":{}}
    ,
        .{},
    );
    const packaged_json = try bundledRuntimeMetadataJson(&ctx, .{
        .raw_json = "",
        .root = packaged_root,
        .build_env = .stable,
    }, provenance);
    const packaged = try std.json.parseFromSliceLeaky(std.json.Value, allocator, packaged_json, .{});
    try std.testing.expectEqualStrings("stable", getStringField(packaged, "buildEnvironment").?);
    try std.testing.expectEqualStrings(
        "0.5.0",
        getStringFieldFromObject(packaged.object.get("runtimeVersions").?.object, "cottontail").?,
    );
    try std.testing.expect(packaged.object.get("chromiumFlags") == null);

    const legacy_cottontail_json = try bundledRuntimeMetadataJson(&ctx, .{
        .raw_json = "",
        .root = packaged_root,
        .build_env = .stable,
    }, .{
        .electrobun_version = "2.0.1-beta.18",
        .bun_runtime_version = "1.3.13",
    });
    const legacy_cottontail = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        legacy_cottontail_json,
        .{},
    );
    try std.testing.expect(legacy_cottontail.object.get("runtimeVersions") == null);

    const bun_root = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"build":{"mainProcess":"bun"},"runtime":{}}
    ,
        .{},
    );
    const bun_json = try bundledRuntimeMetadataJson(&ctx, .{
        .raw_json = "",
        .root = bun_root,
        .build_env = .stable,
    }, provenance);
    const bun_metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bun_json, .{});
    const runtime_versions = bun_metadata.object.get("runtimeVersions").?;
    try std.testing.expectEqualStrings(
        "1.4.0",
        getStringFieldFromObject(runtime_versions.object, "bun").?,
    );
}

test "paired build-time and devkit-pinned Cottontail releases retain distinct reachability identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var objects: std.ArrayList(managed_store.ManagedObject) = .empty;

    const paired: managed_store.ManagedObject = .{
        .kind = .release,
        .relative_root = "releases/cottontail/0.4.2/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/macos-arm64",
        .version = "0.4.2",
        .platform = "macos-arm64",
        .release_product = "cottontail",
        .revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .archive_sha256 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    };
    const bundled: managed_store.ManagedObject = .{
        .kind = .release,
        .relative_root = "releases/cottontail/0.5.0/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/macos-arm64",
        .version = "0.5.0",
        .platform = "macos-arm64",
        .release_product = "cottontail",
        .revision = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        .archive_sha256 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    };

    try appendManagedObjectIfDistinct(allocator, &objects, paired);
    try appendManagedObjectIfDistinct(allocator, &objects, bundled);
    try appendManagedObjectIfDistinct(allocator, &objects, bundled);
    try std.testing.expectEqual(@as(usize, 2), objects.items.len);
    try std.testing.expectEqualStrings("0.4.2", objects.items[0].version);
    try std.testing.expectEqualStrings("0.5.0", objects.items[1].version);
}

test "WebView2 password autosave requires an explicit Windows boolean independent of permission grants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"win":{"webview2PasswordAutosave":true}}}
    , .{});
    var metadata: std.json.ObjectMap = .empty;
    try appendWindowsWebView2Settings(allocator, &metadata, root, false);
    try std.testing.expect(metadata.get("webview2PasswordAutosave") == null);
    try appendWindowsWebView2Settings(allocator, &metadata, root, true);
    try std.testing.expect(metadata.get("webview2PasswordAutosave").?.bool);

    const invalid = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"win":{"webview2PasswordAutosave":"true"}}}
    , .{});
    try std.testing.expectError(error.InvalidConfig, appendWindowsWebView2Settings(allocator, &metadata, invalid, true));
}

test "Windows runtime metadata validates and deduplicates auto-granted permissions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"build":{"win":{"autoGrantPermissions":["microphone","camera","microphone"]}}}
    ,
        .{},
    );

    var metadata: std.json.ObjectMap = .empty;
    try appendWindowsWebView2Settings(allocator, &metadata, root, true);
    const permissions = metadata.get("autoGrantPermissions").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), permissions.len);
    try std.testing.expectEqualStrings("microphone", permissions[0].string);
    try std.testing.expectEqualStrings("camera", permissions[1].string);

    var non_windows_metadata: std.json.ObjectMap = .empty;
    try appendWindowsWebView2Settings(allocator, &non_windows_metadata, root, false);
    try std.testing.expect(non_windows_metadata.get("autoGrantPermissions") == null);

    const invalid = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"build":{"win":{"autoGrantPermissions":["clipboard-read"]}}}
    ,
        .{},
    );
    var invalid_metadata: std.json.ObjectMap = .empty;
    try std.testing.expectError(
        error.InvalidConfig,
        appendWindowsWebView2Settings(allocator, &invalid_metadata, invalid, true),
    );
}

fn termExitCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| @intCast(code),
        .signal => 1,
        .stopped => 1,
        .unknown => 1,
    };
}

test "Electrobun accepts every supported main process and defaults to Bun" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    inline for (.{ "bun", "cottontail", "spark", "hop", "zig", "rust", "go", "odin" }) |name| {
        const source = try std.fmt.allocPrint(
            arena.allocator(),
            \\{{"build":{{"mainProcess":"{s}"}}}}
        ,
            .{name},
        );
        const config = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena.allocator(),
            source,
            .{},
        );
        try std.testing.expectEqualStrings(name, mainProcessName(try getMainProcess(config)));
    }

    const default_config = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena.allocator(),
        "{}",
        .{},
    );
    try std.testing.expectEqual(MainProcess.bun, try getMainProcess(default_config));
}

test "Electrobun rejects unknown and non-string main processes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const unknown = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena.allocator(),
        \\{"build":{"mainProcess":"bnu"}}
    ,
        .{},
    );
    try std.testing.expectError(error.UnsupportedMainProcess, getMainProcess(unknown));

    inline for (.{ "null", "true", "42", "[]", "{}" }) |value| {
        const source = try std.fmt.allocPrint(
            arena.allocator(),
            \\{{"build":{{"mainProcess":{s}}}}}
        ,
            .{value},
        );
        const config = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena.allocator(),
            source,
            .{},
        );
        try std.testing.expectError(error.InvalidMainProcess, getMainProcess(config));
    }
}

test "Electrobun rejects removed Bun version fields without rejecting unknown build fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    inline for (.{ "bunVersion", "bunnyBun" }) |field| {
        const source = try std.fmt.allocPrint(
            arena.allocator(),
            \\{{"build":{{"{s}":null}}}}
        ,
            .{field},
        );
        const config = try std.json.parseFromSliceLeaky(
            std.json.Value,
            arena.allocator(),
            source,
            .{},
        );
        try std.testing.expectError(
            error.LegacyBunVersionConfig,
            validateRemovedBunVersionConfig(config),
        );
    }

    const forward_compatible = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena.allocator(),
        \\{"build":{"futureBuildOption":true}}
    ,
        .{},
    );
    try validateRemovedBunVersionConfig(forward_compatible);
}

test "Zig toolchain versions use the devkit default or exact project overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const default_config = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"build":{"zig":{}}}
    ,
        .{},
    );
    try std.testing.expectEqualStrings(
        "0.16.0",
        try configuredToolchainVersion(default_config, .zig, "0.16.0"),
    );

    inline for (.{ "0.14.1", "0.15.2" }) |override| {
        const source = try std.fmt.allocPrint(
            allocator,
            \\{{"build":{{"zig":{{"version":"{s}"}}}}}}
        ,
            .{override},
        );
        const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{});
        try std.testing.expectEqualStrings(
            override,
            try configuredToolchainVersion(config, .zig, "0.16.0"),
        );
    }

    inline for (.{ ".", "..", "latest", "0.16" }) |invalid| {
        const source = try std.fmt.allocPrint(
            allocator,
            \\{{"build":{{"zig":{{"version":"{s}"}}}}}}
        ,
            .{invalid},
        );
        const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{});
        try std.testing.expectError(
            error.InvalidToolchainVersion,
            configuredToolchainVersion(config, .zig, "0.16.0"),
        );
    }

    try std.testing.expectEqualStrings(
        "dev-2026-07a",
        try configuredToolchainVersion(default_config, .odin, "dev-2026-07a"),
    );
}

test "legacy Zig entrypoint configuration is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = std.testing.io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "hutch",
        .cottontail_home = "/cottontail",
        .cottontail_binary = "/cottontail/bin/cottontail",
        .project_root = "/project",
    };
    const config = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"build":{"mainProcess":"zig","zig":{"entrypoint":"src/zig/main.zig"}}}
    ,
        .{},
    );

    try std.testing.expectError(
        error.ZigEntrypointConfigRemoved,
        validateProjectZigConfig(&ctx, config),
    );
}

test "Zig watch roots follow the project build contract" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = std.testing.io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "hutch",
        .cottontail_home = "/cottontail",
        .cottontail_binary = "/cottontail/bin/cottontail",
        .project_root = "/project",
    };
    const config = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"build":{"mainProcess":"zig","zig":{"version":"0.16.0"},"watch":["native/watch.marker"]}}
    ,
        .{},
    );

    var roots = try collectWatchRoots(&ctx, config);
    defer roots.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 3), roots.items.len);
    try std.testing.expectEqualStrings(try std.fs.path.join(allocator, &.{ "/project", "build.zig" }), roots.items[0]);
    try std.testing.expectEqualStrings(try std.fs.path.join(allocator, &.{ "/project", "src" }), roots.items[1]);
    try std.testing.expectEqualStrings(try std.fs.path.join(allocator, &.{ "/project", "native" }), roots.items[2]);
}

test "Zig builds invoke the project build file with the projected SDK contract" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var argv: std.ArrayList([]const u8) = .empty;

    try appendProjectZigBuildArguments(
        allocator,
        &argv,
        "/toolchains/zig/0.16.0/zig",
        "/project/build.zig",
        "/project/build/private/install",
        "/project/build/private/cache",
        "/project/.hutch/devkit/zig-sdk/electrobun.zig",
        .dev,
        .{},
    );

    const baseline_cpu = builtin.os.tag == .windows or builtin.os.tag == .macos;
    const optimize_index: usize = if (baseline_cpu) 11 else 10;
    try std.testing.expectEqual(@as(usize, if (baseline_cpu) 13 else 12), argv.items.len);
    try std.testing.expectEqualStrings("/toolchains/zig/0.16.0/zig", argv.items[0]);
    try std.testing.expectEqualStrings("build", argv.items[1]);
    try std.testing.expectEqualStrings("install", argv.items[2]);
    try std.testing.expectEqualStrings("--build-file", argv.items[3]);
    try std.testing.expectEqualStrings("/project/build.zig", argv.items[4]);
    try std.testing.expectEqualStrings("--prefix", argv.items[5]);
    try std.testing.expectEqualStrings("/project/build/private/install", argv.items[6]);
    try std.testing.expectEqualStrings("--cache-dir", argv.items[7]);
    try std.testing.expectEqualStrings("/project/build/private/cache", argv.items[8]);
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(allocator, "-Dtarget={s}", .{zigTargetName()}),
        argv.items[9],
    );
    if (baseline_cpu) try std.testing.expectEqualStrings("-Dcpu=baseline", argv.items[10]);
    try std.testing.expectEqualStrings("-Doptimize=Debug", argv.items[optimize_index]);
    try std.testing.expectEqualStrings(
        "-Delectrobun-sdk=/project/.hutch/devkit/zig-sdk/electrobun.zig",
        argv.items[optimize_index + 1],
    );

    argv.clearRetainingCapacity();
    try appendProjectZigBuildArguments(
        allocator,
        &argv,
        "zig",
        "/project/build.zig",
        "/install",
        "/cache",
        "/sdk/electrobun.zig",
        .stable,
        .{},
    );
    try std.testing.expectEqualStrings("-Doptimize=ReleaseSmall", argv.items[optimize_index]);
}

test "Zig sidecar builds use the selected target without requiring host SDK options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    const target: ElectrobunTarget = .{ .arch = if (builtin.cpu.arch == .aarch64) .x86_64 else .aarch64 };
    try appendProjectZigBuildArguments(allocator, &argv, "zig", "/tool A/build.zig", "/tool A/install", "/tool A/cache", null, .stable, target);
    try std.testing.expectEqualStrings("/tool A/build.zig", argv.items[4]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(allocator, "-Dtarget={s}", .{zigTargetNameFor(builtin.os.tag, target.arch)}), argv.items[9]);
    try std.testing.expectEqualStrings("-Doptimize=ReleaseSmall", argv.items[argv.items.len - 1]);
    for (argv.items) |arg| try std.testing.expect(!std.mem.startsWith(u8, arg, "-Delectrobun-sdk="));
}

test "Odin sidecar accepts a standalone file or a package without changing host semantics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "worker 雪", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "worker 雪/task.odin", .data = "package task" });
    try tmp.dir.writeFile(io, .{ .sub_path = "worker 雪/readme", .data = "" });
    var ctx: Context = undefined;
    ctx.allocator = allocator;
    ctx.io = io;
    ctx.project_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    const dir = try absoluteProjectPath(&ctx, "worker 雪");
    const file = try absoluteProjectPath(&ctx, "worker 雪/task.odin");
    const package = try odinBuildInput(&ctx, dir, .sidecar);
    try std.testing.expectEqualStrings(dir, package.path);
    try std.testing.expect(!package.single_file);
    const single = try odinBuildInput(&ctx, file, .sidecar);
    try std.testing.expectEqualStrings(file, single.path);
    try std.testing.expect(single.single_file);
    try std.testing.expectEqualStrings(dir, (try odinBuildInput(&ctx, file, .main)).path);
    try std.testing.expectError(error.InvalidOdinEntrypoint, odinBuildInput(&ctx, try absoluteProjectPath(&ctx, "worker 雪/readme"), .sidecar));
    try std.testing.expectError(error.OdinEntrypointNotFound, odinBuildInput(&ctx, try absoluteProjectPath(&ctx, "missing.odin"), .sidecar));
    try std.testing.expectError(error.UnsafeOutputPath, odinBuildInput(&ctx, try absoluteProjectPath(&ctx, "../escape.odin"), .sidecar));
}

test "locked subprocesses inherit build ownership while scrubbing Zig overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var source = std.process.Environ.Map.init(allocator);
    defer source.deinit();
    try source.put("PATH", "/tools");
    try source.put("ZIG_LIB_DIR", "/wrong/lib");
    try source.put("ZIG_LOCAL_CACHE_DIR", "/wrong/local-cache");
    try source.put("ZIG_GLOBAL_CACHE_DIR", "/wrong/global-cache");
    try source.put("ZIG_BUILD_RUNNER", "/wrong/runner");
    const ctx = Context{
        .init = undefined,
        .io = std.testing.io,
        .allocator = allocator,
        .environ_map = &source,
        .self_exe_path = "hutch",
        .cottontail_home = "/cottontail",
        .cottontail_binary = "/cottontail/bin/cottontail",
        .project_root = "/project",
    };
    var locked_ctx = projectBuildLockContext(&ctx);
    var sanitized = std.process.Environ.Map.init(allocator);
    defer sanitized.deinit();

    try prepareZigBuildEnvironment(&locked_ctx, &sanitized);

    try std.testing.expectEqualStrings("/tools", sanitized.get("PATH").?);
    try std.testing.expectEqualStrings("/project", sanitized.get(build_lock_environment_variable).?);
    for ([_][]const u8{
        "ZIG_LIB_DIR",
        "ZIG_LOCAL_CACHE_DIR",
        "ZIG_GLOBAL_CACHE_DIR",
        "ZIG_BUILD_RUNNER",
    }) |name| {
        try std.testing.expect(!sanitized.contains(name));
    }
}

test "release base36 formatting is stable" {
    const allocator = std.testing.allocator;
    const zero = try formatBase36(allocator, 0);
    defer allocator.free(zero);
    const thirty_five = try formatBase36(allocator, 35);
    defer allocator.free(thirty_five);
    const thirty_six = try formatBase36(allocator, 36);
    defer allocator.free(thirty_six);
    const large = try formatBase36(allocator, 4_294_967_295);
    defer allocator.free(large);

    try std.testing.expectEqualStrings("0", zero);
    try std.testing.expectEqualStrings("z", thirty_five);
    try std.testing.expectEqualStrings("10", thirty_six);
    try std.testing.expectEqualStrings("1z141z3", large);
}

test "previous release fetch URLs bypass mutable caches without changing filenames" {
    const allocator = std.testing.allocator;
    const cache_buster = "0123456789abcdef0123456789abcdef";
    const metadata_url = try cacheBustedReleaseUrl(
        allocator,
        "https://updates.example.test/releases",
        "stable-win-x64-update.json",
        cache_buster,
    );
    defer allocator.free(metadata_url);
    const archive_url = try cacheBustedReleaseUrl(
        allocator,
        "https://updates.example.test/releases",
        "stable-win-x64-Example%20App.tar.zst",
        cache_buster,
    );
    defer allocator.free(archive_url);

    try std.testing.expectEqualStrings(
        "https://updates.example.test/releases/stable-win-x64-update.json?cache=0123456789abcdef0123456789abcdef",
        metadata_url,
    );
    try std.testing.expectEqualStrings(
        "https://updates.example.test/releases/stable-win-x64-Example%20App.tar.zst?cache=0123456789abcdef0123456789abcdef",
        archive_url,
    );
}

test "managed custom and self-hosted patch generation fetch ordinary files from one flat folder" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const Server = struct {
        listener: std.Io.net.Server,
        responses: []const Response,
        received: std.atomic.Value(usize) = .init(0),
        const Response = struct { path: []const u8, body: []const u8, location: ?[]const u8 = null };

        fn serve(self: *@This()) !void {
            const server_io = std.testing.io;
            for (self.responses) |response| {
                const connection = try self.listener.accept(server_io);
                defer connection.close(server_io);
                var input_buffer: [4096]u8 = undefined;
                var reader = connection.reader(server_io, &input_buffer);
                var parts = std.mem.splitScalar(u8, try reader.interface.takeDelimiterInclusive('\n'), ' ');
                try std.testing.expectEqualStrings("GET", parts.next().?);
                const target = parts.next().?;
                const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
                try std.testing.expectEqualStrings(response.path, path);
                if (!std.mem.startsWith(u8, path, "/redirected/")) {
                    try std.testing.expect(std.mem.find(u8, target, "?cache=") != null);
                }
                while (true) {
                    const header = try reader.interface.takeDelimiterInclusive('\n');
                    if (std.mem.eql(u8, header, "\r\n")) break;
                    try std.testing.expect(!std.ascii.startsWithIgnoreCase(header, "authorization:"));
                    try std.testing.expect(!std.ascii.startsWithIgnoreCase(header, "cookie:"));
                    // Build runners always generate patches from the public
                    // release, even if this machine tests candidate installs.
                    try std.testing.expect(!std.ascii.startsWithIgnoreCase(header, "x-electrobun-installation-id:"));
                }
                _ = self.received.fetchAdd(1, .release);
                var output_buffer: [4096]u8 = undefined;
                var writer = connection.writer(server_io, &output_buffer);
                try writer.interface.print("HTTP/1.1 {d} Response\r\nContent-Length: {d}\r\nConnection: close\r\n", .{ @as(u16, if (response.location == null) 200 else 302), response.body.len });
                if (response.location) |location| try writer.interface.print("Location: {s}\r\n", .{location});
                try writer.interface.writeAll("\r\n");
                try writer.interface.writeAll(response.body);
                try writer.interface.flush();
            }
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const project_root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &environment,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = project_root,
    };
    var tools = std.mem.zeroes(PlatformPaths);
    // The network contract is the subject of this test. Stop after fetching
    // the previous archive instead of requiring platform compression tools.
    tools.bsdiff = "/usr/bin/false";
    tools.zig_zstd = "/usr/bin/false";
    const Hosting = enum { self_hosted, managed_default, managed_custom };
    for ([_]Hosting{ .self_hosted, .managed_default, .managed_custom }) |hosting| {
        const managed = hosting != .self_hosted;
        for ([_]BuildEnvironment{ .stable, .canary }) |channel| {
            const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
            var server: Server = .{ .listener = try address.listen(io, .{}), .responses = &.{} };
            defer server.listener.deinit(io);
            const origin = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{server.listener.socket.address.getPort()});
            const folder = switch (hosting) {
                .managed_default => "/v1/electrobun/apps/app_test/updates",
                .managed_custom => "",
                .self_hosted => "/my-existing-bucket-folder",
            };
            const expected_base = try std.mem.concat(allocator, u8, &.{ origin, folder });
            const configuration = if (managed)
                try std.fmt.allocPrint(allocator, "{{\"app\":{{\"name\":\"Example\",\"identifier\":\"dev.example.app\",\"version\":\"2.0.0\"}},\"release\":{{\"managed\":{{\"appId\":\"app_test\",\"apiUrl\":\"{s}\"}}}}}}", .{origin})
            else
                try std.fmt.allocPrint(allocator, "{{\"app\":{{\"name\":\"Example\",\"identifier\":\"dev.example.app\",\"version\":\"2.0.0\"}},\"release\":{{\"baseUrl\":\"{s}/\"}}}}", .{expected_base});
            const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, configuration, .{});
            if (hosting == .managed_custom) try root.object.getPtr("release").?.object.put(allocator, "baseUrl", .{ .string = origin });
            const config = CommandContext{ .raw_json = configuration, .root = root, .build_env = channel };
            const app_file = try artifactAppFileName(&ctx, config);
            const tar_name = try std.mem.concat(allocator, u8, &.{ app_file, if (builtin.os.tag == .macos) ".app.tar" else ".tar" });
            const current_tar = try std.fs.path.join(allocator, &.{ project_root, tar_name });
            const prefix = try std.fmt.allocPrint(allocator, "{s}-{s}-{s}", .{ buildEnvironmentName(channel), osName(), archName() });
            const archive_file = try std.mem.concat(allocator, u8, &.{ prefix, "-", tar_name, ".zst" });
            // A managed response is a plain canonical manifest, without an
            // envelope, release ID, or download base. Older static metadata
            // still works, including the existing manifest redirect behavior.
            const manifest = if (managed)
                try releaseUpdateJson(&ctx, try getAppIdentifier(&ctx, config), buildEnvironmentName(channel), "1.0.0", "oldhash", osName(), archName(), archive_file)
            else
                try std.json.Stringify.valueAlloc(allocator, .{ .version = "1.0.0", .hash = "oldhash", .platform = osName(), .arch = archName() }, .{});
            const metadata_path = try std.mem.concat(allocator, u8, &.{ folder, "/", prefix, "-update.json" });
            const archive_path = try std.mem.concat(allocator, u8, &.{ folder, "/", archive_file });
            var responses: [3]Server.Response = undefined;
            if (managed) {
                responses[0] = .{ .path = metadata_path, .body = manifest };
                responses[1] = .{ .path = archive_path, .body = "previous archive" };
                server.responses = responses[0..2];
            } else {
                responses[0] = .{ .path = metadata_path, .body = "", .location = try std.mem.concat(allocator, u8, &.{ origin, "/redirected/manifest.json" }) };
                responses[1] = .{ .path = "/redirected/manifest.json", .body = manifest };
                responses[2] = .{ .path = archive_path, .body = "previous archive" };
                server.responses = &responses;
            }
            var serving = try io.concurrent(Server.serve, .{&server});
            defer serving.cancel(io) catch {};
            try std.testing.expectEqual(@as(?[]const u8, null), try generateDeltaPatch(&ctx, config, tools, current_tar));
            try std.testing.expectEqual(server.responses.len, server.received.load(.acquire));
            try serving.await(io);
        }
    }
}

test "previous release patch source accepts legacy metadata and validates modern identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const expected_artifact = "stable-win-x64-Example.tar.zst";
    const valid = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{
        \\  "schemaVersion": 1,
        \\  "identifier": "com.example.update",
        \\  "channel": "stable",
        \\  "hash": "1z141z3",
        \\  "platform": "win",
        \\  "arch": "x64",
        \\  "artifact": {"file": "stable-win-x64-Example.tar.zst"}
        \\}
    ,
        .{},
    );
    const source = previousReleasePatchSource(
        valid,
        "com.example.update",
        "stable",
        "win",
        "x64",
        expected_artifact,
    ).?;
    try std.testing.expectEqualStrings("1z141z3", source.hash);
    try std.testing.expectEqualStrings(expected_artifact, source.artifact_file);

    const malicious_hash = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{
        \\  "schemaVersion": 1,
        \\  "identifier": "com.example.update",
        \\  "channel": "stable",
        \\  "hash": "../../outside",
        \\  "platform": "win",
        \\  "arch": "x64",
        \\  "artifact": {"file": "stable-win-x64-Example.tar.zst"}
        \\}
    ,
        .{},
    );
    try std.testing.expect(previousReleasePatchSource(
        malicious_hash,
        "com.example.update",
        "stable",
        "win",
        "x64",
        expected_artifact,
    ) == null);

    try std.testing.expect(previousReleasePatchSource(
        valid,
        "com.example.other",
        "stable",
        "win",
        "x64",
        expected_artifact,
    ) == null);
    try std.testing.expect(previousReleasePatchSource(
        valid,
        "com.example.update",
        "stable",
        "macos",
        "x64",
        expected_artifact,
    ) == null);
    try std.testing.expect(previousReleasePatchSource(
        valid,
        "com.example.update",
        "stable",
        "win",
        "x64",
        "stable-win-x64-Other.tar.zst",
    ) == null);

    const legacy = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{"version":"1.18.4","hash":"abc123","platform":"win","arch":"x64"}
    ,
        .{},
    );
    const legacy_source = previousReleasePatchSource(
        legacy,
        "com.example.update",
        "stable",
        "win",
        "x64",
        expected_artifact,
    ).?;
    try std.testing.expectEqualStrings("abc123", legacy_source.hash);
    try std.testing.expectEqualStrings(expected_artifact, legacy_source.artifact_file);

    try std.testing.expect(previousReleasePatchSource(
        legacy,
        "com.example.update",
        "stable",
        "linux",
        "x64",
        expected_artifact,
    ) == null);
}

test "Electrobun release hashes are lowercase base36 with bounded length" {
    inline for (.{ "0", "z", "10", "1z141z3", "zzzzzzzzzzzzz" }) |valid| {
        try std.testing.expect(isElectrobunReleaseHash(valid));
    }
    inline for (.{ "", "A", "abc-def", "abc_def", "../../outside", "zzzzzzzzzzzzzz" }) |invalid| {
        try std.testing.expect(!isElectrobunReleaseHash(invalid));
    }
}

test "release artifact filenames are encoded as one URL path segment" {
    const encoded = try encodeUrlPathSegment(
        std.testing.allocator,
        "Example #?%/café+你好.tar.zst",
    );
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings(
        "Example%20%23%3F%25%2Fcaf%C3%A9%2B%E4%BD%A0%E5%A5%BD.tar.zst",
        encoded,
    );
}

test "release entitlements plist preserves types and escapes XML" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{
        \\  "com.example.enabled": true,
        \\  "com.example.disabled": false,
        \\  "com.example.message": "camera & <microphone>",
        \\  "com.example.groups": ["group.one", "group.&two"]
        \\}
    ,
        .{},
    );
    const plist = try entitlementsPlist(allocator, parsed.object);
    try std.testing.expectEqualStrings(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" " ++
            "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
            "<plist version=\"1.0\">\n" ++
            "<dict>\n" ++
            "    <key>com.example.enabled</key>\n" ++
            "    <true/>\n" ++
            "    <key>com.example.disabled</key>\n" ++
            "    <false/>\n" ++
            "    <key>com.example.message</key>\n" ++
            "    <string>camera &amp; &lt;microphone&gt;</string>\n" ++
            "    <key>com.example.groups</key>\n" ++
            "    <array>\n" ++
            "        <string>group.one</string>\n" ++
            "        <string>group.&amp;two</string>\n" ++
            "    </array>\n" ++
            "</dict>\n" ++
            "</plist>\n",
        plist,
    );
}

test "release bundle hashes are deterministic and content sensitive" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bundle/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "bundle/z.txt", .data = "last" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bundle/nested/a.txt", .data = "first" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const absolute_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const bundle_root = try std.fs.path.join(allocator, &.{ absolute_root, "bundle" });
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = absolute_root,
    };

    const semantic_fields = [_][]const u8{
        "com.example.application",
        "Example App",
        "1.0.0",
        "stable",
        "https://updates.example.test",
        osName(),
        archName(),
        "ExampleApp",
    };
    const changed_semantic_fields = [_][]const u8{
        "com.example.application",
        "Example App",
        "2.0.0",
        "stable",
        "https://updates.example.test",
        osName(),
        archName(),
        "ExampleApp",
    };

    const first = try hashBundle(&ctx, bundle_root, &semantic_fields);
    const second = try hashBundle(&ctx, bundle_root, &semantic_fields);
    try std.testing.expectEqualStrings(first, second);
    var config: CommandContext = .{
        .raw_json = "",
        .build_env = .stable,
        .root = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
            \\{"app":{"name":"Example App","identifier":"com.example.application","version":"1.0.0"},"release":{"baseUrl":"https://updates.example.test"}}
        , .{}),
    };
    try std.testing.expectEqualStrings(first, try releaseBundleHash(&ctx, config, bundle_root, "ExampleApp"));
    const release = &config.root.object.getPtr("release").?.object;
    try release.put(allocator, "updateProxy", .{ .string = "http://proxy.lan:8080" });
    const proxied = try releaseBundleHash(&ctx, config, bundle_root, "ExampleApp");
    try std.testing.expect(!std.mem.eql(u8, first, proxied));
    try release.put(allocator, "updateProxy", .{ .string = "http://proxy.lan:8090" });
    try std.testing.expect(!std.mem.eql(u8, proxied, try releaseBundleHash(&ctx, config, bundle_root, "ExampleApp")));
    _ = release.swapRemove("updateProxy");
    try release.put(allocator, "feedName", .{ .string = "Lite" });
    const named = try releaseBundleHash(&ctx, config, bundle_root, "ExampleApp");
    try std.testing.expect(!std.mem.eql(u8, first, named));
    try release.put(allocator, "feedName", .{ .string = "Pro" });
    try std.testing.expect(!std.mem.eql(u8, named, try releaseBundleHash(&ctx, config, bundle_root, "ExampleApp")));
    try release.put(allocator, "managed", .{ .object = .empty });
    try std.testing.expectError(error.ReleaseFeedNameRequiresSelfHosting, releaseFeedName(config.root));

    const metadata_changed = try hashBundle(&ctx, bundle_root, &changed_semantic_fields);
    try std.testing.expect(!std.mem.eql(u8, first, metadata_changed));

    // A content hash must change even when the replacement has the same byte
    // length; update identity cannot rely on file sizes or timestamps.
    try tmp.dir.writeFile(io, .{ .sub_path = "bundle/nested/a.txt", .data = "other" });
    const changed = try hashBundle(&ctx, bundle_root, &semantic_fields);
    try std.testing.expect(!std.mem.eql(u8, first, changed));

    // Separate build roots with the same relative paths must have the same
    // content sensitivity as an in-place rebuild.
    try tmp.dir.createDirPath(io, "other-bundle/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "other-bundle/z.txt", .data = "last" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other-bundle/nested/a.txt", .data = "first" });
    const other_bundle_root = try std.fs.path.join(allocator, &.{ absolute_root, "other-bundle" });
    const other_first = try hashBundle(&ctx, other_bundle_root, &semantic_fields);
    try std.testing.expectEqualStrings(first, other_first);
    try tmp.dir.writeFile(io, .{ .sub_path = "other-bundle/nested/a.txt", .data = "other" });
    const other_changed = try hashBundle(&ctx, other_bundle_root, &semantic_fields);
    try std.testing.expectEqualStrings(changed, other_changed);

    // Exercise incremental hashing around large neighboring files, matching a
    // packaged app where a small resource is surrounded by runtime binaries.
    var large_contents: [128 * 1024]u8 = undefined;
    @memset(&large_contents, 0x5a);
    try tmp.dir.createDirPath(io, "large-bundle/Resources/app");
    try tmp.dir.createDirPath(io, "large-bundle/bin");
    try tmp.dir.writeFile(io, .{
        .sub_path = "large-bundle/Resources/app/marker.txt",
        .data = "fixture 1.0.0",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "large-bundle/bin/runtime.exe",
        .data = &large_contents,
    });
    const large_bundle_root = try std.fs.path.join(allocator, &.{ absolute_root, "large-bundle" });
    const large_first = try hashBundle(&ctx, large_bundle_root, &semantic_fields);
    try tmp.dir.writeFile(io, .{
        .sub_path = "large-bundle/Resources/app/marker.txt",
        .data = "fixture 2.0.0",
    });
    const large_changed = try hashBundle(&ctx, large_bundle_root, &semantic_fields);
    try std.testing.expect(!std.mem.eql(u8, large_first, large_changed));

    // This compact pair collided under the previous path/NUL/content/FF
    // streaming Wyhash implementation. Keep it as a direct regression for
    // update identity rather than relying only on ordinary text changes.
    var collision_suffix: [29]u8 = undefined;
    _ = try std.fmt.hexToBytes(
        &collision_suffix,
        "4d0f45c24c89e848c1c02048b9db28b4a0d17e03e74831c848ba2c8d78",
    );
    var collision_a: [30]u8 = undefined;
    var collision_b: [30]u8 = undefined;
    collision_a[0] = '1';
    collision_b[0] = '2';
    @memcpy(collision_a[1..], &collision_suffix);
    @memcpy(collision_b[1..], &collision_suffix);
    try tmp.dir.createDirPath(io, "collision-a");
    try tmp.dir.createDirPath(io, "collision-b");
    try tmp.dir.writeFile(io, .{ .sub_path = "collision-a/a", .data = &collision_a });
    try tmp.dir.writeFile(io, .{ .sub_path = "collision-b/a", .data = &collision_b });
    const collision_a_root = try std.fs.path.join(allocator, &.{ absolute_root, "collision-a" });
    const collision_b_root = try std.fs.path.join(allocator, &.{ absolute_root, "collision-b" });
    const collision_a_hash = try hashBundle(&ctx, collision_a_root, &semantic_fields);
    const collision_b_hash = try hashBundle(&ctx, collision_b_root, &semantic_fields);
    try std.testing.expect(!std.mem.eql(u8, collision_a_hash, collision_b_hash));

    if (builtin.os.tag != .windows) {
        try tmp.dir.createDirPath(io, "link-a");
        try tmp.dir.createDirPath(io, "link-b");
        try tmp.dir.symLink(io, "target-one", "link-a/current", .{});
        try tmp.dir.symLink(io, "target-two", "link-b/current", .{});
        const link_a_root = try std.fs.path.join(allocator, &.{ absolute_root, "link-a" });
        const link_b_root = try std.fs.path.join(allocator, &.{ absolute_root, "link-b" });
        const link_a_hash = try hashBundle(&ctx, link_a_root, &semantic_fields);
        const link_b_hash = try hashBundle(&ctx, link_b_root, &semantic_fields);
        try std.testing.expect(!std.mem.eql(u8, link_a_hash, link_b_hash));

        try tmp.dir.createDirPath(io, "mode-bundle");
        try tmp.dir.writeFile(io, .{ .sub_path = "mode-bundle/tool", .data = "same bytes" });
        const mode_root = try std.fs.path.join(allocator, &.{ absolute_root, "mode-bundle" });
        const non_executable_hash = try hashBundle(&ctx, mode_root, &semantic_fields);
        const mode_file = try tmp.dir.openFile(io, "mode-bundle/tool", .{ .mode = .read_write });
        try mode_file.setPermissions(io, @fromBackingInt(@intCast(0o755)));
        mode_file.close(io);
        const executable_hash = try hashBundle(&ctx, mode_root, &semantic_fields);
        try std.testing.expect(!std.mem.eql(u8, non_executable_hash, executable_hash));
    }
}

test "release tar integrity covers exact archive bytes across streaming boundaries" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "release.tar" });
    defer std.testing.allocator.free(path);

    try tmp.dir.writeFile(io, .{ .sub_path = "release.tar", .data = "abc" });
    const known = try releaseTarIntegrity(io, path);
    try std.testing.expectEqual(@as(u64, 3), known.size);
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &known.sha256);

    // Archive headers, signing data, and trailing padding must all contribute,
    // even when the source spans multiple reads and ends in a short read.
    var bytes: [128 * 1024 + 17]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i *% 37);
    try tmp.dir.writeFile(io, .{ .sub_path = "release.tar", .data = &bytes });
    const original = try releaseTarIntegrity(io, path);
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&bytes, &expected, .{});
    try std.testing.expectEqual(@as(u64, bytes.len), original.size);
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(expected, .lower), &original.sha256);

    bytes[bytes.len - 1] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = "release.tar", .data = &bytes });
    const changed = try releaseTarIntegrity(io, path);
    try std.testing.expectEqual(original.size, changed.size);
    try std.testing.expect(!std.mem.eql(u8, &original.sha256, &changed.sha256));
}

test "release update metadata remains readable by strict legacy clients with separate checksum metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = std.testing.io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = "",
    };

    const json = try releaseUpdateJson(
        &ctx,
        "com.example.update",
        "canary",
        "2.0.0",
        "abc123",
        "win",
        "x64",
        "canary-win-x64-Example-canary.tar.zst",
    );
    // This is the strict manifest shape shipped by native Dash 0.0.115.
    // Reading the producer's JSON through it catches additional fields at any
    // level, which otherwise prevent installed clients from downloading a fix.
    const LegacyManifest = struct {
        schemaVersion: u32,
        identifier: []const u8,
        channel: []const u8,
        version: []const u8,
        hash: []const u8,
        platform: enum { macos, linux, win },
        arch: enum { x64, arm64 },
        artifact: struct { file: []const u8 },
    };
    const legacy = try std.json.parseFromSlice(LegacyManifest, allocator, json, .{});
    defer legacy.deinit();
    try std.testing.expectEqual(@as(u32, 1), legacy.value.schemaVersion);
    try std.testing.expectEqualStrings("com.example.update", legacy.value.identifier);
    try std.testing.expectEqualStrings("canary", legacy.value.channel);
    try std.testing.expectEqualStrings("2.0.0", legacy.value.version);
    try std.testing.expectEqualStrings("abc123", legacy.value.hash);
    try std.testing.expectEqual(.win, legacy.value.platform);
    try std.testing.expectEqual(.x64, legacy.value.arch);
    try std.testing.expectEqualStrings("canary-win-x64-Example-canary.tar.zst", legacy.value.artifact.file);

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
    const previous = previousReleasePatchSource(
        parsed,
        "com.example.update",
        "canary",
        "win",
        "x64",
        "canary-win-x64-Example-canary.tar.zst",
    ).?;
    try std.testing.expectEqualStrings("abc123", previous.hash);

    const checksum_json = try releaseChecksumJson(&ctx, "abc123", .{
        .sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".*,
        .size = 3,
    });
    const checksum = try std.json.parseFromSliceLeaky(std.json.Value, allocator, checksum_json, .{});
    try std.testing.expectEqual(@as(usize, 3), checksum.object.count());
    try std.testing.expectEqualStrings("abc123", checksum.object.get("hash").?.string);
    try std.testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        checksum.object.get("tarSha256").?.string,
    );
    try std.testing.expectEqual(@as(i64, 3), checksum.object.get("tarSize").?.integer);
    try std.testing.expectError(error.InvalidReleaseArchiveSize, releaseChecksumJson(&ctx, "abc123", .{
        .sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".*,
        .size = std.math.maxInt(u64),
    }));
}

test "release version metadata keeps display and artifact names distinct" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const project_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const resources_dir = try std.fs.path.join(allocator, &.{ project_root, "Resources" });
    try std.Io.Dir.cwd().createDirPath(io, resources_dir);

    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = project_root,
    };
    const root = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{
        \\  "app":{"name":"Migration App","identifier":"com.example.migration","version":"2.0.0"},
        \\  "release":{"baseUrl":"https://updates.example.test"}
        \\}
    ,
        .{},
    );
    const config = CommandContext{ .raw_json = "", .root = root, .build_env = .canary };
    const bundle = AppBundlePaths{
        .build_root = project_root,
        .bundle_root = project_root,
        .exec_dir = project_root,
        .resources_dir = resources_dir,
        .frameworks_dir = null,
        .app_code_dir = project_root,
    };

    try writeVersionMetadata(&ctx, config, bundle, "abc123");
    const version_path = try std.fs.path.join(allocator, &.{ resources_dir, "version.json" });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, version_path, allocator, .limited(64 * 1024));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{});
    try std.testing.expectEqualStrings(
        "MigrationApp-canary",
        parsed.object.get("name").?.string,
    );
    try std.testing.expectEqualStrings(
        "Migration App",
        parsed.object.get("displayName").?.string,
    );
    try std.testing.expectEqualStrings("https://updates.example.test", parsed.object.get("baseUrl").?.string);
    try std.testing.expect(parsed.object.get("managed") == null);
    try std.testing.expect(parsed.object.get("releaseId") == null);
}

test "release artifacts use a legacy manifest replaceable checksum and channel-specific installers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const Flat = struct {
        fn expect(root_path: []const u8, names: []const []const u8) !void {
            var directory = try std.Io.Dir.openDirAbsolute(std.testing.io, root_path, .{ .iterate = true });
            defer directory.close(std.testing.io);
            var iterator = directory.iterate();
            var count: usize = 0;
            while (try iterator.next(std.testing.io)) |entry| {
                try std.testing.expectEqual(std.Io.File.Kind.file, entry.kind);
                var found = false;
                for (names) |name| if (std.mem.eql(u8, name, entry.name)) {
                    found = true;
                    break;
                };
                try std.testing.expect(found);
                count += 1;
            }
            try std.testing.expectEqual(names.len, count);
        }
    };
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const absolute_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const compressed_path = try std.fs.path.join(allocator, &.{ absolute_root, "MigrationApp.tar.zst" });
    const patch_path = try std.fs.path.join(allocator, &.{ absolute_root, "oldhash.patch" });
    const installer_path = try std.fs.path.join(allocator, &.{ absolute_root, "MigrationApp-Setup.zip" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = compressed_path, .data = "compressed" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = patch_path, .data = "patch" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = installer_path, .data = "installer" });

    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = absolute_root,
    };
    const root = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{
        \\  "app":{"name":"Migration App","identifier":"com.example.migration","version":"2.0.0"},
        \\  "build":{"artifactFolder":"artifacts"}
        \\}
    ,
        .{},
    );
    const config = CommandContext{ .raw_json = "", .root = root, .build_env = .stable };
    const unused_bundle = AppBundlePaths{
        .build_root = absolute_root,
        .bundle_root = absolute_root,
        .exec_dir = absolute_root,
        .resources_dir = absolute_root,
        .frameworks_dir = null,
        .app_code_dir = absolute_root,
    };
    const artifact_root = try std.fs.path.join(allocator, &.{ absolute_root, "artifacts" });
    const stable_prefix = try std.fmt.allocPrint(allocator, "stable-{s}-{s}", .{ osName(), archName() });
    const stale_stable_manifest = try std.fs.path.join(
        allocator,
        &.{ artifact_root, try std.mem.concat(allocator, u8, &.{ stable_prefix, "-update-v2.json" }) },
    );
    try std.Io.Dir.cwd().createDirPath(io, artifact_root);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stale_stable_manifest, .data = "stale integrity manifest" });
    try writeReleaseArtifacts(&ctx, config, .{
        .bundle = unused_bundle,
        .hash = "newhash",
        .tar_integrity = .{ .sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".*, .size = 3 },
        .compressed_tar_path = compressed_path,
        .patch_path = patch_path,
        .flatpak_payload_path = null,
    }, installer_path);

    const installer_prefix = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ osName(), archName() });
    const stable_files = [_][]const u8{
        try std.mem.concat(allocator, u8, &.{ stable_prefix, "-update.json" }),
        try std.mem.concat(allocator, u8, &.{ stable_prefix, "-checksum.json" }),
        try std.mem.concat(allocator, u8, &.{ stable_prefix, "-MigrationApp.tar.zst" }),
        try std.mem.concat(allocator, u8, &.{ stable_prefix, "-oldhash.patch" }),
        try std.mem.concat(allocator, u8, &.{ installer_prefix, "-MigrationApp-Setup.zip" }),
    };
    try Flat.expect(artifact_root, &stable_files);
    const variant = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"release":{"feedName":"Pro_2"}}
    , .{});
    const variant_config = CommandContext{ .raw_json = "", .root = variant, .build_env = .stable };
    try std.testing.expectEqualStrings(try std.mem.concat(allocator, u8, &.{ stable_prefix, "-feed_Pro_2" }), try releasePlatformPrefix(&ctx, variant_config));
    try std.testing.expectEqualStrings(try releasePlatformPrefix(&ctx, variant_config), try installerPlatformPrefix(&ctx, variant_config));
    try variant.object.getPtr("release").?.object.put(allocator, "updateProxy", .{ .string = "http://proxy.lan:8080" });
    try std.testing.expectEqualStrings("http://proxy.lan:8080", (try releaseUpdateProxy(variant)).?);
    try variant.object.getPtr("release").?.object.put(allocator, "updateProxy", .{ .string = "http://user:secret@proxy.lan" });
    try std.testing.expectError(error.InvalidUpdateProxy, releaseUpdateProxy(variant));
    try variant.object.getPtr("release").?.object.put(allocator, "feedName", .{ .string = "../other" });
    try std.testing.expectError(error.InvalidReleaseFeedName, releasePlatformPrefix(&ctx, variant_config));
    try std.testing.expect(!pathExists(io, stale_stable_manifest));

    const stable_update_path = try std.fs.path.join(
        allocator,
        &.{ artifact_root, try std.mem.concat(allocator, u8, &.{ stable_prefix, "-update.json" }) },
    );
    const stable_bytes = try std.Io.Dir.cwd().readFileAlloc(io, stable_update_path, allocator, .limited(64 * 1024));
    const stable_update = try std.json.parseFromSliceLeaky(std.json.Value, allocator, stable_bytes, .{});
    try std.testing.expectEqualStrings("stable", stable_update.object.get("channel").?.string);
    try std.testing.expectEqualStrings(
        try std.mem.concat(allocator, u8, &.{ stable_prefix, "-MigrationApp.tar.zst" }),
        stable_update.object.get("artifact").?.object.get("file").?.string,
    );
    try std.testing.expectEqual(@as(usize, 1), stable_update.object.get("artifact").?.object.count());
    try std.testing.expect(stable_update.object.get("patch") == null);
    try std.testing.expectEqualStrings("newhash", stable_update.object.get("hash").?.string);
    const stable_checksum_path = try std.fs.path.join(allocator, &.{ artifact_root, stable_files[1] });
    const stable_checksum_bytes = try std.Io.Dir.cwd().readFileAlloc(io, stable_checksum_path, allocator, .limited(64 * 1024));
    const stable_checksum = try std.json.parseFromSliceLeaky(std.json.Value, allocator, stable_checksum_bytes, .{});
    try std.testing.expectEqual(@as(usize, 3), stable_checksum.object.count());
    try std.testing.expectEqualStrings("newhash", stable_checksum.object.get("hash").?.string);
    try std.testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        stable_checksum.object.get("tarSha256").?.string,
    );
    try std.testing.expectEqual(@as(i64, 3), stable_checksum.object.get("tarSize").?.integer);

    const removed_prefix = try std.fmt.allocPrint(allocator, "production-{s}-{s}", .{ osName(), archName() });
    for ([_][]const u8{
        try std.mem.concat(allocator, u8, &.{ removed_prefix, "-update.json" }),
        try std.mem.concat(allocator, u8, &.{ removed_prefix, "-MigrationApp.tar.zst" }),
        try std.mem.concat(allocator, u8, &.{ removed_prefix, "-oldhash.patch" }),
    }) |name| {
        try std.testing.expect(!pathExists(io, try std.fs.path.join(allocator, &.{ artifact_root, name })));
    }

    const canary_config = CommandContext{ .raw_json = "", .root = root, .build_env = .canary };
    const canary_installer_prefix = try installerPlatformPrefix(&ctx, canary_config);
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(allocator, "canary-{s}-{s}", .{ osName(), archName() }),
        canary_installer_prefix,
    );
    const canary_compressed_path = try std.fs.path.join(allocator, &.{ absolute_root, "MigrationApp-canary.tar.zst" });
    const canary_installer_path = try std.fs.path.join(allocator, &.{ absolute_root, "MigrationApp-canary-Setup.zip" });
    const stale_canary_manifest = try std.fs.path.join(
        allocator,
        &.{ artifact_root, try std.mem.concat(allocator, u8, &.{ canary_installer_prefix, "-update-v2.json" }) },
    );
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = canary_compressed_path, .data = "compressed canary" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = canary_installer_path, .data = "canary installer" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = patch_path, .data = "canary patch" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stale_canary_manifest, .data = "stale integrity manifest" });
    try writeReleaseArtifacts(&ctx, canary_config, .{
        .bundle = unused_bundle,
        .hash = "canaryhash",
        .tar_integrity = .{ .sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".*, .size = 3 },
        .compressed_tar_path = canary_compressed_path,
        .patch_path = patch_path,
        .flatpak_payload_path = null,
    }, canary_installer_path);
    for ([_][]const u8{
        "-update.json",
        "-checksum.json",
        "-MigrationApp-canary.tar.zst",
        "-oldhash.patch",
        "-MigrationApp-canary-Setup.zip",
    }) |suffix| {
        try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{
            artifact_root, try std.mem.concat(allocator, u8, &.{ canary_installer_prefix, suffix }),
        })));
    }
    try std.testing.expect(!pathExists(io, stale_canary_manifest));
    try std.testing.expect(!pathExists(io, stable_update_path));
    const canary_update_path = try std.fs.path.join(
        allocator,
        &.{ artifact_root, try std.mem.concat(allocator, u8, &.{ canary_installer_prefix, "-update.json" }) },
    );
    const canary_bytes = try std.Io.Dir.cwd().readFileAlloc(io, canary_update_path, allocator, .limited(64 * 1024));
    const canary_update = try std.json.parseFromSliceLeaky(std.json.Value, allocator, canary_bytes, .{});
    try std.testing.expectEqualStrings("canary", canary_update.object.get("channel").?.string);
    try std.testing.expectEqualStrings("canaryhash", canary_update.object.get("hash").?.string);
    const canary_artifact = canary_update.object.get("artifact").?.object;
    try std.testing.expectEqualStrings(
        try std.mem.concat(allocator, u8, &.{ canary_installer_prefix, "-MigrationApp-canary.tar.zst" }),
        canary_artifact.get("file").?.string,
    );
    try std.testing.expectEqual(@as(usize, 1), canary_artifact.count());
    const canary_checksum_path = try std.fs.path.join(allocator, &.{ artifact_root, try std.mem.concat(allocator, u8, &.{ canary_installer_prefix, "-checksum.json" }) });
    const canary_checksum_bytes = try std.Io.Dir.cwd().readFileAlloc(io, canary_checksum_path, allocator, .limited(64 * 1024));
    const canary_checksum = try std.json.parseFromSliceLeaky(std.json.Value, allocator, canary_checksum_bytes, .{});
    try std.testing.expectEqual(@as(usize, 3), canary_checksum.object.count());
    try std.testing.expectEqualStrings("canaryhash", canary_checksum.object.get("hash").?.string);
    try std.testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        canary_checksum.object.get("tarSha256").?.string,
    );
    try std.testing.expectEqual(@as(i64, 3), canary_checksum.object.get("tarSize").?.integer);

    const canary_files = [_][]const u8{
        try std.mem.concat(allocator, u8, &.{ canary_installer_prefix, "-update.json" }),
        try std.mem.concat(allocator, u8, &.{ canary_installer_prefix, "-checksum.json" }),
        try std.mem.concat(allocator, u8, &.{ canary_installer_prefix, "-MigrationApp-canary.tar.zst" }),
        try std.mem.concat(allocator, u8, &.{ canary_installer_prefix, "-oldhash.patch" }),
        try std.mem.concat(allocator, u8, &.{ canary_installer_prefix, "-MigrationApp-canary-Setup.zip" }),
    };
    try Flat.expect(artifact_root, &canary_files);

    // Re-running an unchanged release version replaces its fixed metadata,
    // including when the produced build hash changes. No checksum history is
    // added beside the flat installer/archive/patch files.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = canary_compressed_path, .data = "rebuilt archive" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = canary_installer_path, .data = "rebuilt installer" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = patch_path, .data = "rebuilt patch" });
    const stale_checksum_path = try std.fs.path.join(allocator, &.{ artifact_root, try std.mem.concat(allocator, u8, &.{ canary_installer_prefix, "-canaryhash-checksum.json" }) });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stale_checksum_path, .data = "old hash-named checksum" });
    try writeReleaseArtifacts(&ctx, canary_config, .{
        .bundle = unused_bundle,
        .hash = "rebuilthash",
        .tar_integrity = .{ .sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".*, .size = 3 },
        .compressed_tar_path = canary_compressed_path,
        .patch_path = patch_path,
        .flatpak_payload_path = null,
    }, canary_installer_path);
    try Flat.expect(artifact_root, &canary_files);
    const rebuilt_checksum = try std.json.parseFromSliceLeaky(std.json.Value, allocator, try std.Io.Dir.cwd().readFileAlloc(io, canary_checksum_path, allocator, .limited(64 * 1024)), .{});
    try std.testing.expectEqualStrings("rebuilthash", rebuilt_checksum.object.get("hash").?.string);
    try std.testing.expect(!pathExists(io, stale_checksum_path));

    // An opted-in native installer joins the flat output without replacing
    // the ordinary installer or changing the update protocol filenames.
    const headless_path = try std.fs.path.join(allocator, &.{ absolute_root, "MigrationApp-canary-Headless-Setup" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = canary_compressed_path, .data = "archive" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = canary_installer_path, .data = "installer" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = patch_path, .data = "patch" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = headless_path, .data = "headless installer" });
    try writeReleaseArtifacts(&ctx, canary_config, .{
        .bundle = unused_bundle,
        .hash = "headlesshash",
        .tar_integrity = .{ .sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".*, .size = 3 },
        .compressed_tar_path = canary_compressed_path,
        .patch_path = patch_path,
        .flatpak_payload_path = null,
        .headless_installer_path = headless_path,
    }, canary_installer_path);
    const headless_files = canary_files ++ [_][]const u8{try std.mem.concat(allocator, u8, &.{ canary_installer_prefix, "-MigrationApp-canary-Headless-Setup" })};
    try Flat.expect(artifact_root, &headless_files);
    try std.testing.expect(!pathExists(io, headless_path));

    // Managed hosting changes only the delivery base and public deployment
    // defaults. It must never introduce release folders or rename artifacts.
    var managed_root = root;
    const managed_release = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"managed":{"appId":"app_fixture"}}
    , .{});
    try managed_root.object.put(allocator, "release", managed_release);
    for ([_]BuildEnvironment{ .stable, .canary }) |channel| {
        const is_canary = channel == .canary;
        const managed_config = CommandContext{ .raw_json = "", .root = managed_root, .build_env = channel };
        // Packaging moves these build outputs into artifacts; each subsequent
        // build supplies a fresh set before the folder is recreated.
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = if (is_canary) canary_compressed_path else compressed_path, .data = "managed archive" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = if (is_canary) canary_installer_path else installer_path, .data = "managed installer" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = patch_path, .data = "managed patch" });
        try writeReleaseArtifacts(&ctx, managed_config, .{
            .bundle = unused_bundle,
            .hash = "managedhash",
            .tar_integrity = .{ .sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".*, .size = 3 },
            .compressed_tar_path = if (is_canary) canary_compressed_path else compressed_path,
            .patch_path = patch_path,
            .flatpak_payload_path = null,
        }, if (is_canary) canary_installer_path else installer_path);
        const files = if (is_canary) &canary_files else &stable_files;
        const managed_files = files.* ++ [_][]const u8{"managed-deploy.json"};
        try Flat.expect(artifact_root, &managed_files);
        const managed_checksum = try std.json.parseFromSliceLeaky(std.json.Value, allocator, try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(allocator, &.{ artifact_root, managed_files[1] }), allocator, .limited(64 * 1024)), .{});
        try std.testing.expectEqualStrings("managedhash", managed_checksum.object.get("hash").?.string);
    }
}

test "release metadata and macOS plist preserve public app configuration" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const absolute_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = absolute_root,
    };
    const root = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{
        \\  "app": {
        \\    "name": "Dash & Draw",
        \\    "identifier": "com.example.dash",
        \\    "version": "1.2.3",
        \\    "urlSchemes": ["dash&draw"],
        \\    "fileAssociations": [{
        \\      "ext": [".dash"],
        \\      "name": "Dash & Document",
        \\      "role": "Editor"
        \\    }]
        \\  },
        \\  "build": {
        \\    "mac": {
        \\      "icons": "Dash.icon",
        \\      "entitlements": {
        \\        "com.apple.security.device.camera": "Camera <required>",
        \\        "com.apple.security.device.microphone": true
        \\      }
        \\    }
        \\  }
        \\}
    ,
        .{},
    );
    const config = CommandContext{
        .raw_json = "",
        .root = root,
        .build_env = .canary,
    };
    const expected_bundle_name = if (builtin.os.tag == .macos)
        "Dash & Draw-canary.app"
    else
        "Dash&Draw-canary";
    try std.testing.expectEqualStrings(expected_bundle_name, try bundleDisplayName(&ctx, config));

    const metadata = try extractorMetadataJson(&ctx, config, "hash-123");
    const parsed_metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, metadata, .{});
    try std.testing.expectEqualStrings("com.example.dash", getStringField(parsed_metadata, "identifier").?);
    try std.testing.expectEqualStrings("Dash & Draw", getStringField(parsed_metadata, "name").?);
    try std.testing.expectEqualStrings("canary", getStringField(parsed_metadata, "channel").?);
    try std.testing.expectEqualStrings("hash-123", getStringField(parsed_metadata, "hash").?);

    const plist = try infoPlistContents(&ctx, config);
    for ([_][]const u8{
        "<string>Dash &amp; Draw-canary</string>",
        "<key>CFBundleIconName</key>",
        "<string>Dash</string>",
        "<key>NSCameraUsageDescription</key>",
        "<string>Camera &lt;required&gt;</string>",
        "<key>NSMicrophoneUsageDescription</key>",
        "<string>This app requires access for microphone</string>",
        "<key>CFBundleURLTypes</key>",
        "<string>dash&amp;draw</string>",
        "<key>CFBundleDocumentTypes</key>",
        "<string>Dash &amp; Document</string>",
        "<string>com.example.dash.dash</string>",
        "<key>UTExportedTypeDeclarations</key>",
    }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, plist, needle) != null);
    }
}

fn fileAssociationTestPlist(allocator: std.mem.Allocator, associations: []const u8) ![]const u8 {
    return fileAssociationTestPlistForIdentifier(allocator, associations, "com.example.uti-fixture");
}

fn fileAssociationTestPlistForIdentifier(allocator: std.mem.Allocator, associations: []const u8, identifier: []const u8) ![]const u8 {
    const quoted_identifier = try std.json.Stringify.valueAlloc(allocator, identifier, .{});
    const json = try std.mem.concat(allocator, u8, &.{
        "{\"app\":{\"name\":\"UTI Fixture\",\"identifier\":",
        quoted_identifier,
        ",\"version\":\"1.0.0\",\"fileAssociations\":",
        associations,
        "}}",
    });
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{
        .init = undefined,
        .io = std.testing.io,
        .allocator = allocator,
        .environ_map = &environment,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = ".",
    };
    const config = CommandContext{
        .raw_json = json,
        .root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{}),
        .build_env = .stable,
    };
    return infoPlistContents(&ctx, config);
}

test "Electrobun issue 551 references an existing UTI without exporting or renaming it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plist = try fileAssociationTestPlist(arena.allocator(),
        \\[{"name":"Markdown & Text","uti":"net.daringfireball.markdown","role":"Editor","rank":"Alternate"}]
    );
    try std.testing.expect(std.mem.indexOf(u8, plist, "<string>net.daringfireball.markdown</string>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "<string>Markdown &amp; Text</string>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "<key>LSHandlerRank</key>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "UTExportedTypeDeclarations") == null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "UTImportedTypeDeclarations") == null);
}

test "Electrobun issue 551 preserves legacy generated exports and rejects ambiguous imports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const plist = try fileAssociationTestPlist(allocator,
        \\[{"name":"Legacy","ext":[".one","two"]}]
    );
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, plist, "<key>UTTypeIdentifier</key>"));
    try std.testing.expect(std.mem.indexOf(u8, plist, "<string>com.example.uti-fixture.one</string>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist, "<string>com.example.uti-fixture.two</string>") != null);
    try std.testing.expectError(error.ImportedFileAssociationRequiresUti, fileAssociationTestPlist(allocator,
        \\[{"name":"External","ext":["md"],"declaration":"imported"}]
    ));
    try std.testing.expectError(error.InvalidFileAssociationDeclaration, fileAssociationTestPlist(allocator,
        \\[{"name":"External","uti":"public.text","declaration":"import"}]
    ));
}

test "Electrobun issue 551 macOS parses separate imported and exported UTI metadata" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const plist = try fileAssociationTestPlist(allocator,
        \\[
        \\ {"name":"Markdown","ext":[".md","markdown"],"uti":"net.daringfireball.markdown","declaration":"imported","conformsTo":["public.plain-text"],"mimeTypes":["text/markdown"]},
        \\ {"name":"Our Document","ext":["ours"],"uti":"com.example.owned","declaration":"exported","conformsTo":["public.content","public.data"]},
        \\ {"name":"Existing Text","uti":"public.text"}
        \\]
    );
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Info.plist", .data = plist });
    const path = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "Info.plist" });
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "/usr/bin/plutil", "-convert", "json", "-o", "-", path } });
    try std.testing.expectEqual(@as(u8, 0), termExitCode(result.term));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, result.stdout, .{});
    const imported = parsed.object.get("UTImportedTypeDeclarations").?.array.items;
    const exported = parsed.object.get("UTExportedTypeDeclarations").?.array.items;
    const documents = parsed.object.get("CFBundleDocumentTypes").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), imported.len);
    try std.testing.expectEqual(@as(usize, 1), exported.len);
    try std.testing.expectEqual(@as(usize, 3), documents.len);
    try std.testing.expectEqualStrings("net.daringfireball.markdown", getStringField(imported[0], "UTTypeIdentifier").?);
    try std.testing.expectEqualStrings("com.example.owned", getStringField(exported[0], "UTTypeIdentifier").?);
    const tags = imported[0].object.get("UTTypeTagSpecification").?.object;
    try std.testing.expectEqualStrings("md", tags.get("public.filename-extension").?.array.items[0].string);
    try std.testing.expectEqualStrings("markdown", tags.get("public.filename-extension").?.array.items[1].string);
    try std.testing.expectEqualStrings("text/markdown", tags.get("public.mime-type").?.array.items[0].string);
    try std.testing.expectEqualStrings("public.plain-text", imported[0].object.get("UTTypeConformsTo").?.array.items[0].string);
    try std.testing.expectEqualStrings("public.text", documents[2].object.get("LSItemContentTypes").?.array.items[0].string);
}

test "Electrobun issue 551 macOS registers an existing UTI editor with LaunchServices" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Keep the application fixture outside the hidden compiler cache.
    const temporary = try std.process.run(allocator, io, .{ .argv = &.{ "/usr/bin/mktemp", "-d", "/tmp/hutch-file-associations.XXXXXXXX" } });
    try std.testing.expectEqual(@as(u8, 0), termExitCode(temporary.term));
    const root = std.mem.trim(u8, temporary.stdout, "\r\n");
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const bundle = try std.fs.path.join(allocator, &.{ root, "UTI Editor.app" });
    const executable_dir = try std.fs.path.join(allocator, &.{ bundle, "Contents", "MacOS" });
    try std.Io.Dir.cwd().createDirPath(io, executable_dir);
    const identifier = try std.fmt.allocPrint(allocator, "sh.blackboard.hutch-uti-test-{x}", .{std.hash.Wyhash.hash(0, &tmp.sub_path)});
    const plist = try fileAssociationTestPlistForIdentifier(allocator,
        \\[{"name":"Existing Plain Text","uti":"public.plain-text","role":"Editor","rank":"Alternate"}]
    , identifier);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(allocator, &.{ bundle, "Contents", "Info.plist" }),
        .data = plist,
    });
    const probe = try std.fs.path.join(allocator, &.{ root, "association-probe" });
    const compiled = try std.process.run(allocator, io, .{ .argv = &.{
        "/usr/bin/xcrun",                                         "clang", "-fobjc-arc", "-framework", "Foundation", "-framework", "CoreServices",
        "tests/electrobun/macos-file-association-registration.m", "-o",    probe,
    } });
    if (termExitCode(compiled.term) != 0) std.debug.print("{s}\n", .{compiled.stderr});
    try std.testing.expectEqual(@as(u8, 0), termExitCode(compiled.term));
    const executable = try std.fs.path.join(allocator, &.{ executable_dir, "launcher" });
    const copied = try std.process.run(allocator, io, .{ .argv = &.{ "/bin/cp", probe, executable } });
    try std.testing.expectEqual(@as(u8, 0), termExitCode(copied.term));
    const signed = try std.process.run(allocator, io, .{ .argv = &.{ "/usr/bin/codesign", "--force", "--sign", "-", bundle } });
    try std.testing.expectEqual(@as(u8, 0), termExitCode(signed.term));
    const result = try std.process.run(allocator, io, .{ .argv = &.{ probe, bundle } });
    if (termExitCode(result.term) != 0) std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
    try std.testing.expectEqual(@as(u8, 0), termExitCode(result.term));
}

test "PowerShell installer paths escape single quotes" {
    const escaped = try powershellSingleQuote(std.testing.allocator, "O'Brien's App");
    defer std.testing.allocator.free(escaped);
    try std.testing.expectEqualStrings("O''Brien''s App", escaped);
}

test "Electrobun issue 397 constructs Bun and Cottontail inspector launcher environments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    for ([_]MainProcess{ .bun, .cottontail }) |main_process| {
        const command = try buildBuiltAppLaunchCommand(
            allocator,
            main_process,
            "/app/launcher",
            .{ .mode = .inspect_wait, .address = "127.0.0.1:9229" },
        );
        try std.testing.expectEqual(@as(usize, 1), command.argv.len);
        try std.testing.expectEqualStrings("/app/launcher", command.argv[0]);
        try std.testing.expectEqualStrings("127.0.0.1:9229?wait=1", command.bun_inspect.?);
        try std.testing.expect(command.force_console);
    }

    const breakpoint = try buildBuiltAppLaunchCommand(
        allocator,
        .cottontail,
        "/app/launcher",
        .{ .mode = .inspect_brk },
    );
    try std.testing.expectEqualStrings("127.0.0.1:6499?break=1", breakpoint.bun_inspect.?);

    const normal = try buildBuiltAppLaunchCommand(allocator, .bun, "/app/launcher", null);
    try std.testing.expect(normal.bun_inspect == null);
    try std.testing.expect(!normal.force_console);
}

test "Electrobun issue 397 resolves inspector CLI environment and config precedence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(
        std.json.Value,
        allocator,
        \\{
        \\  "build": { "mainProcess": "cottontail" },
        \\  "runtime": {
        \\    "mainProcessInspector": {
        \\      "mode": "inspect-brk",
        \\      "address": "127.0.0.1:7000"
        \\    }
        \\  }
        \\}
    ,
        .{},
    );

    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("ELECTROBUN_INSPECT", "--inspect-wait=127.0.0.1:8000");

    const cli_args = [_][:0]const u8{"--inspect=127.0.0.1:9000"};
    const cli = (try resolvedInspectorSelection(root, &cli_args, &environment)).?;
    try std.testing.expectEqual(MainProcessInspectorMode.inspect, cli.mode);
    try std.testing.expectEqualStrings("127.0.0.1:9000", cli.address.?);

    const no_args = [_][:0]const u8{};
    const from_environment = (try resolvedInspectorSelection(root, &no_args, &environment)).?;
    try std.testing.expectEqual(MainProcessInspectorMode.inspect_wait, from_environment.mode);
    try std.testing.expectEqualStrings("127.0.0.1:8000", from_environment.address.?);

    var no_environment = std.process.Environ.Map.init(std.testing.allocator);
    defer no_environment.deinit();
    const from_config = (try resolvedInspectorSelection(root, &no_args, &no_environment)).?;
    try std.testing.expectEqual(MainProcessInspectorMode.inspect_brk, from_config.mode);
    try std.testing.expectEqualStrings("127.0.0.1:7000", from_config.address.?);

    const disable_args = [_][:0]const u8{"--no-inspect"};
    try std.testing.expect((try resolvedInspectorSelection(root, &disable_args, &environment)) == null);
}

test "Electrobun issue 397 rejects conflicting and unsupported inspector launches" {
    const conflicting = [_][:0]const u8{ "--inspect", "--inspect-wait=9229" };
    try std.testing.expectError(
        error.ConflictingInspectorOptions,
        inspectorSelectionFromCli(&conflicting),
    );

    try std.testing.expectError(
        error.UnsupportedMainProcessInspector,
        buildBuiltAppLaunchCommand(
            std.testing.allocator,
            .zig,
            "/app/launcher",
            .{ .mode = .inspect },
        ),
    );

    const native_normal = try buildBuiltAppLaunchCommand(
        std.testing.allocator,
        .rust,
        "/app/launcher",
        null,
    );
    try std.testing.expectEqualStrings("/app/launcher", native_normal.argv[0]);
}

test "Electrobun issue 287 notarization API keys preserve argv and take precedence over Apple ID" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Auth Key 雪.p8", .data = "test-only key fixture" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const key_path = try tmp.dir.realPathFileAlloc(io, "Auth Key 雪.p8", allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("ELECTROBUN_APPLEAPIKEYPATH", key_path);
    try environment.put("ELECTROBUN_APPLEAPIKEY", "TESTKEY123");
    try environment.put("ELECTROBUN_APPLEAPIISSUER", "test-issuer");
    try environment.put("ELECTROBUN_APPLEID", "test@example.invalid");
    try environment.put("ELECTROBUN_APPLEIDPASS", "unused-test-password");
    try environment.put("ELECTROBUN_TEAMID", "TESTTEAM");

    const command = try notarizationCommand(io, &environment, "/tmp/My App 雪.zip");
    const expected = [_][]const u8{
        "xcrun",    "notarytool",  "submit", "--key",           key_path, "--key-id", "TESTKEY123",
        "--issuer", "test-issuer", "--wait", "--output-format", "json",
        "/tmp/My App 雪.zip",
    };
    for (expected, command) |want, got| try std.testing.expectEqualStrings(want, got);

    // A configured but missing key is an error, even when Apple ID credentials
    // are present; do not silently submit with a different account.
    try tmp.dir.deleteFile(io, "Auth Key 雪.p8");
    try std.testing.expectError(error.AppleApiKeyNotFound, notarizationCommand(io, &environment, "app.zip"));
}

test "Electrobun issue 287 notarization retains Apple ID fallback for incomplete API key configuration" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("ELECTROBUN_APPLEAPIKEY", "incomplete-api-key");
    try environment.put("ELECTROBUN_APPLEID", "test@example.invalid");
    try environment.put("ELECTROBUN_APPLEIDPASS", "test password with spaces");
    try environment.put("ELECTROBUN_TEAMID", "TESTTEAM");

    const command = try notarizationCommand(std.testing.io, &environment, "app.dmg");
    const expected = [_][]const u8{
        "xcrun",                     "notarytool", "submit",   "--apple-id", "test@example.invalid", "--password",
        "test password with spaces", "--team-id",  "TESTTEAM", "--wait",     "--output-format",      "json",
        "app.dmg",
    };
    for (expected, command) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "Electrobun issue 287 notarization rejects missing and incomplete credentials" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try std.testing.expectError(error.MissingNotarizationCredentials, notarizationCommand(std.testing.io, &environment, "app.zip"));
    try environment.put("ELECTROBUN_APPLEAPIISSUER", "test-issuer");
    try environment.put("ELECTROBUN_APPLEAPIKEY", "TESTKEY123");
    try std.testing.expectError(error.MissingNotarizationCredentials, notarizationCommand(std.testing.io, &environment, "app.zip"));
    try environment.put("ELECTROBUN_APPLEID", "test@example.invalid");
    try environment.put("ELECTROBUN_APPLEIDPASS", "test-password");
    try std.testing.expectError(error.MissingNotarizationCredentials, notarizationCommand(std.testing.io, &environment, "app.zip"));
}

test "notarization response must explicitly be accepted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(try notarizationAccepted(
        arena.allocator(),
        "{\"id\":\"submission-id\",\"status\":\"Accepted\"}",
    ));
    try std.testing.expect(!try notarizationAccepted(
        arena.allocator(),
        "{\"id\":\"submission-id\",\"status\":\"Invalid\"}",
    ));
    try std.testing.expect(!try notarizationAccepted(
        arena.allocator(),
        "{\"id\":\"submission-id\"}",
    ));
}

test "Linux installer payload uses the extractor marker contract" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "extractor", .data = "EXTRACTOR" });
    try tmp.dir.writeFile(io, .{ .sub_path = "archive.tar.zst", .data = "ARCHIVE" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const absolute_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const extractor_path = try std.fs.path.join(allocator, &.{ absolute_root, "extractor" });
    const archive_path = try std.fs.path.join(allocator, &.{ absolute_root, "archive.tar.zst" });
    const output_path = try std.fs.path.join(allocator, &.{ absolute_root, "installer" });
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = absolute_root,
    };

    try concatenateLinuxInstaller(
        &ctx,
        extractor_path,
        "{\"hash\":\"abc\"}",
        archive_path,
        output_path,
    );
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        output_path,
        allocator,
        .limited(1024),
    );
    try std.testing.expectEqualStrings(
        "EXTRACTORELECTROBUN_METADATA_V1" ++
            "{\"hash\":\"abc\"}" ++
            "ELECTROBUN_ARCHIVE_V1ARCHIVE",
        bytes,
    );
}

test "headless installer config patch preserves native file layout and rejects ambiguous slots" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &environment,
        .self_exe_path = "",
        .project_root = root,
    };
    const slot_size = headless_installer_slot_start.len + 8 + headless_installer_config_capacity + headless_installer_slot_end.len;
    const engine = try allocator.alloc(u8, "NATIVE-ENGINE".len + slot_size + "SIGNATURE".len);
    @memset(engine, 0);
    @memcpy(engine[0.."NATIVE-ENGINE".len], "NATIVE-ENGINE");
    @memcpy(engine["NATIVE-ENGINE".len..][0..headless_installer_slot_start.len], headless_installer_slot_start);
    @memcpy(engine["NATIVE-ENGINE".len + slot_size - headless_installer_slot_end.len ..][0..headless_installer_slot_end.len], headless_installer_slot_end);
    @memcpy(engine[engine.len - "SIGNATURE".len ..], "SIGNATURE");
    try tmp.dir.writeFile(io, .{ .sub_path = "engine", .data = engine });
    const output = try std.fs.path.join(allocator, &.{ root, "installer" });
    const metadata = "{\"schemaVersion\":1,\"defaults\":{\"key\":\"value\"}}";
    try writeConfiguredHeadlessInstaller(&ctx, try std.fs.path.join(allocator, &.{ root, "engine" }), metadata, output);
    const bytes = try tmp.dir.readFileAlloc(io, "installer", allocator, .limited(2 * 1024 * 1024));
    try std.testing.expect(std.mem.startsWith(u8, bytes, "NATIVE-ENGINE" ++ headless_installer_slot_start));
    try std.testing.expect(std.mem.endsWith(u8, bytes, headless_installer_slot_end ++ "SIGNATURE"));
    const length_offset = "NATIVE-ENGINE".len + headless_installer_slot_start.len;
    const length = std.mem.readInt(u64, bytes[length_offset..][0..8], .little);
    try std.testing.expectEqual(@as(u64, metadata.len), length);
    try std.testing.expectEqualStrings(metadata, bytes[length_offset + 8 ..][0..metadata.len]);
    try std.testing.expectEqual(engine.len, bytes.len);
    try std.testing.expectError(error.HeadlessInstallerConfigSlotNotFound, headlessInstallerSlot("INVALID-ENGINE"));
    const duplicate = try std.mem.concat(allocator, u8, &.{ engine, engine });
    try std.testing.expectError(error.AmbiguousHeadlessInstallerConfigSlot, headlessInstallerSlot(duplicate));
}

test "Windows headless installers finalize metadata before signing and propagate signing failures" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &environment,
        .self_exe_path = "",
        .project_root = root_path,
    };
    const slot_size = headless_installer_slot_start.len + 8 + headless_installer_config_capacity + headless_installer_slot_end.len;
    const engine = try allocator.alloc(u8, slot_size);
    @memset(engine, 0);
    @memcpy(engine[0..headless_installer_slot_start.len], headless_installer_slot_start);
    @memcpy(engine[engine.len - headless_installer_slot_end.len ..], headless_installer_slot_end);
    try tmp.dir.writeFile(io, .{ .sub_path = "source-headless.exe", .data = engine });
    const engine_path = try std.fs.path.join(allocator, &.{ root_path, "source-headless.exe" });
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"app":{"name":"HeadlessSigning","identifier":"dev.example.headless-signing","version":"1.0.0"},
        \\ "build":{"win":{"codesign":true,"signing":{"provider":"certificateStore",
        \\   "certificateThumbprint":"0123456789abcdef0123456789abcdef01234567",
        \\   "signtoolPath":"missing-signing-tool.exe","timestampServer":false}}},
        \\ "release":{"baseUrl":"https://updates.example.test","headlessInstaller":{"enabled":true,
        \\   "defaults":{"marker":"embedded-before-signing"}}}}
    , .{});

    for ([_]BuildEnvironment{ .canary, .stable }) |build_env| {
        const config = CommandContext{ .raw_json = "", .root = root, .build_env = build_env };
        // A signing failure must abort artifact publication. Inspect the failed
        // build output to prove the application metadata was finalized first.
        try std.testing.expectError(error.WindowsSigningToolNotFound, createHeadlessInstallerFromEngine(&ctx, config, root_path, engine_path));
        const filename = try std.mem.concat(allocator, u8, &.{ try artifactAppFileName(&ctx, config), "-Headless-Setup.exe" });
        const bytes = try tmp.dir.readFileAlloc(io, filename, allocator, .limited(2 * 1024 * 1024));
        const slot = try headlessInstallerSlot(bytes);
        const length_offset = slot + headless_installer_slot_start.len;
        const length: usize = @intCast(std.mem.readInt(u64, bytes[length_offset..][0..8], .little));
        const metadata = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes[length_offset + 8 ..][0..length], .{});
        try std.testing.expectEqualStrings(buildEnvironmentName(build_env), getStringField(metadata, "channel").?);
        try std.testing.expectEqualStrings("embedded-before-signing", metadata.object.get("defaults").?.object.get("marker").?.string);
    }

    // Dev builds and explicit opt-out never resolve the intentionally missing
    // signing tool, and the cached source engine remains unchanged in all cases.
    _ = try createHeadlessInstallerFromEngine(&ctx, .{ .raw_json = "", .root = root, .build_env = .dev }, root_path, engine_path);
    root.object.getPtr("build").?.object.getPtr("win").?.object.getPtr("codesign").?.* = .{ .bool = false };
    _ = try createHeadlessInstallerFromEngine(&ctx, .{ .raw_json = "", .root = root, .build_env = .stable }, root_path, engine_path);
    const source = try tmp.dir.readFileAlloc(io, "source-headless.exe", allocator, .limited(2 * 1024 * 1024));
    try std.testing.expectEqualSlices(u8, engine, source);
}

test "Linux bundle archives desktop entries independently of icon configuration" {
    const IconState = enum { valid, absent, invalid };
    const cases = [_]struct {
        directory: []const u8,
        icon_state: IconState,
        with_associations: bool = false,
        build_env: BuildEnvironment,
        desktop_stem: []const u8,
        display_name: []const u8,
        config_json: []const u8,
    }{
        .{
            .directory = "valid-icon",
            .icon_state = .valid,
            .with_associations = true,
            .build_env = .stable,
            .desktop_stem = "ArchiveApp",
            .display_name = "Archive App",
            .config_json =
            \\{
            \\  "app": {"urlSchemes":["archive"],"name":"Archive App","description":"Archive fixture","identifier":"com.example.archive","version":"1.0.0"},
            \\  "build": {"mainProcess":"cottontail","linux":{"icon":"icon.png"}}
            \\}
            ,
        },
        .{
            .directory = "without-icon",
            .icon_state = .absent,
            .build_env = .canary,
            .desktop_stem = "ArchiveApp-canary",
            .display_name = "Archive App (Canary)",
            .config_json =
            \\{
            \\  "app": {"name":"Archive App","description":"Archive fixture","identifier":"com.example.archive","version":"1.0.0"},
            \\  "build": {"mainProcess":"zig"}
            \\}
            ,
        },
        .{
            .directory = "invalid-icon",
            .icon_state = .invalid,
            .build_env = .dev,
            .desktop_stem = "ArchiveApp-dev",
            .display_name = "Archive App (Development)",
            .config_json =
            \\{
            \\  "app": {"name":"Archive App","description":"Archive fixture","identifier":"com.example.archive","version":"1.0.0"},
            \\  "build": {"mainProcess":"go","linux":{"icon":"missing.png"}}
            \\}
            ,
        },
    };

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const absolute_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    switch (builtin.os.tag) {
        .windows => {
            try env_map.put("PATH", "C:\\Windows\\System32");
            try env_map.put("SystemRoot", "C:\\Windows");
        },
        else => try env_map.put("PATH", "/usr/local/bin:/usr/bin:/bin"),
    }

    for (cases) |case| {
        const case_root = try std.fs.path.join(allocator, &.{ absolute_root, case.directory });
        const bundle_root = try std.fs.path.join(allocator, &.{ case_root, "bundle" });
        const resources_dir = try std.fs.path.join(allocator, &.{ bundle_root, "Resources" });
        const app_code_dir = try std.fs.path.join(allocator, &.{ resources_dir, "app" });
        try std.Io.Dir.cwd().createDirPath(io, app_code_dir);

        if (case.icon_state == .valid) {
            try std.Io.Dir.cwd().writeFile(io, .{
                .sub_path = try std.fs.path.join(allocator, &.{ case_root, "icon.png" }),
                .data = "PNG",
            });
        }

        const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, case.config_json, .{});
        const config = CommandContext{
            .raw_json = case.config_json,
            .root = root,
            .build_env = case.build_env,
        };
        const ctx = Context{
            .init = undefined,
            .io = io,
            .allocator = allocator,
            .environ_map = &env_map,
            .self_exe_path = "",
            .cottontail_home = "",
            .cottontail_binary = "",
            .project_root = case_root,
        };
        const bundle = AppBundlePaths{
            .build_root = case_root,
            .bundle_root = bundle_root,
            .exec_dir = try std.fs.path.join(allocator, &.{ bundle_root, "bin" }),
            .resources_dir = resources_dir,
            .frameworks_dir = null,
            .app_code_dir = app_code_dir,
        };

        try launch_associations.write(allocator, io, .linux, root, bundle.resources_dir);
        try installLinuxBundleAssets(&ctx, config, bundle);

        const desktop_name = try std.mem.concat(allocator, u8, &.{ case.desktop_stem, ".desktop" });
        const desktop_path = try std.fs.path.join(allocator, &.{ bundle_root, desktop_name });
        const desktop = try std.Io.Dir.cwd().readFileAlloc(io, desktop_path, allocator, .limited(4096));
        try std.testing.expect(std.mem.indexOf(u8, desktop, "[Desktop Entry]") != null);
        const expected_name = try std.fmt.allocPrint(allocator, "Name={s}\n", .{case.display_name});
        try std.testing.expect(std.mem.indexOf(u8, desktop, expected_name) != null);
        const expected_wm_class = try std.fmt.allocPrint(allocator, "StartupWMClass={s}\n", .{case.desktop_stem});
        try std.testing.expect(std.mem.indexOf(u8, desktop, expected_wm_class) != null);
        try std.testing.expectEqual(
            case.icon_state == .valid,
            std.mem.indexOf(u8, desktop, "Icon=appIcon\n") != null,
        );

        const bundled_icon = try std.fs.path.join(allocator, &.{ resources_dir, "appIcon.png" });
        try std.testing.expectEqual(case.icon_state == .valid, pathExists(io, bundled_icon));

        const tar_path = try std.fs.path.join(allocator, &.{ case_root, "bundle.tar" });
        try createBundleTar(&ctx, bundle_root, tar_path);
        const archive = try std.Io.Dir.cwd().readFileAlloc(io, tar_path, allocator, .limited(1024 * 1024));
        try std.testing.expect(std.mem.indexOf(u8, archive, desktop_name) != null);
        try std.testing.expectEqual(case.with_associations, std.mem.indexOf(u8, archive, "Resources/launch-associations.json") != null);
    }
}

test "Flatpak manifest uses identifier channel architecture and only /app install paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const finish_args = [_][]const u8{
        "--socket=wayland",
        "--socket=fallback-x11",
        "--device=dri",
    };

    const json = try flatpakManifestJson(allocator, .{
        .app_id = "com.example.ArchiveApp",
        .channel = "canary",
        .architecture = "aarch64",
        .runtime = "org.freedesktop.Platform",
        .runtime_version = "25.08",
        .sdk = "org.freedesktop.Sdk",
        .payload_path = "payload",
        .desktop_path = "com.example.ArchiveApp.desktop",
        .has_icon = true,
        .finish_args = &finish_args,
    });
    const manifest = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});

    try std.testing.expectEqualStrings("com.example.ArchiveApp", getStringField(manifest, "id").?);
    try std.testing.expectEqualStrings("canary", getStringField(manifest, "branch").?);
    try std.testing.expectEqualStrings("org.freedesktop.Platform", getStringField(manifest, "runtime").?);
    try std.testing.expectEqualStrings("25.08", getStringField(manifest, "runtime-version").?);
    try std.testing.expectEqualStrings("org.freedesktop.Sdk", getStringField(manifest, "sdk").?);
    try std.testing.expectEqualStrings("launcher", getStringField(manifest, "command").?);

    const permissions = manifest.object.get("finish-args").?.array.items;
    try std.testing.expectEqual(finish_args.len, permissions.len);
    for (finish_args, permissions) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual.string);
    }

    const metadata = manifest.object.get("x-electrobun").?.object;
    try std.testing.expectEqualStrings("canary", getStringFieldFromObject(metadata, "channel").?);
    try std.testing.expectEqualStrings("aarch64", getStringFieldFromObject(metadata, "architecture").?);
    try std.testing.expectEqualStrings(
        "disabled-expanded-payload",
        getStringFieldFromObject(metadata, "self-extraction").?,
    );
    try std.testing.expectEqualStrings(
        "unsupported-use-flatpak-updates",
        getStringFieldFromObject(metadata, "built-in-updater").?,
    );

    const module = manifest.object.get("modules").?.array.items[0].object;
    const commands = module.get("build-commands").?.array.items;
    var saw_launcher = false;
    var saw_desktop = false;
    var saw_icon = false;
    for (commands) |command| {
        try std.testing.expect(std.mem.indexOf(u8, command.string, "/usr/") == null);
        try std.testing.expect(std.mem.indexOf(u8, command.string, "/app/") != null);
        saw_launcher = saw_launcher or std.mem.indexOf(u8, command.string, "/app/bin/launcher") != null;
        saw_desktop = saw_desktop or std.mem.indexOf(
            u8,
            command.string,
            "/app/share/applications/com.example.ArchiveApp.desktop",
        ) != null;
        saw_icon = saw_icon or std.mem.indexOf(
            u8,
            command.string,
            "/app/share/icons/hicolor/256x256/apps/com.example.ArchiveApp.png",
        ) != null;
    }
    try std.testing.expect(saw_launcher);
    try std.testing.expect(saw_desktop);
    try std.testing.expect(saw_icon);

    const sources = module.get("sources").?.array.items;
    try std.testing.expectEqualStrings("payload", getStringFieldFromObject(sources[0].object, "path").?);
    try std.testing.expectEqualStrings(
        "aarch64",
        sources[0].object.get("only-arches").?.array.items[0].string,
    );
}

test "Flatpak desktop entry uses exported launcher and icon names" {
    const with_icon = try flatpakDesktopEntry(
        std.testing.allocator,
        "Archive App (Canary)",
        "Archive fixture",
        "com.example.ArchiveApp",
        "ArchiveApp-canary",
        true,
    );
    defer std.testing.allocator.free(with_icon);
    try std.testing.expect(std.mem.indexOf(u8, with_icon, "Exec=launcher\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_icon, "Icon=com.example.ArchiveApp\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_icon, "Icon=appIcon.png") == null);
    try std.testing.expect(std.mem.indexOf(u8, with_icon, "Icon=appIcon\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, with_icon, "StartupWMClass=ArchiveApp-canary\n") != null);

    const without_icon = try flatpakDesktopEntry(
        std.testing.allocator,
        "Archive App",
        "Archive fixture",
        "com.example.ArchiveApp",
        "ArchiveApp",
        false,
    );
    defer std.testing.allocator.free(without_icon);
    try std.testing.expect(std.mem.indexOf(u8, without_icon, "Icon=") == null);
}

test "Flatpak staging strips only unmodified devkit tools and preserves the installer" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const ctx = Context{ .init = undefined, .io = t.io, .allocator = a, .environ_map = &env, .self_exe_path = "", .project_root = root };
    const bundle = AppBundlePaths{
        .build_root = try std.fs.path.join(a, &.{ root, "build" }),
        .bundle_root = try std.fs.path.join(a, &.{ root, "build/App" }),
        .exec_dir = try std.fs.path.join(a, &.{ root, "build/App/bin" }),
        .resources_dir = try std.fs.path.join(a, &.{ root, "build/App/Resources" }),
        .app_code_dir = try std.fs.path.join(a, &.{ root, "build/App/Resources/app" }),
        .frameworks_dir = null,
    };
    var paths: PlatformPaths = undefined;
    paths.bspatch = try std.fs.path.join(a, &.{ root, "kit/bspatch" });
    paths.zig_zstd = try std.fs.path.join(a, &.{ root, "kit/zig-zstd" });
    paths.extractor = try std.fs.path.join(a, &.{ root, "kit/extractor" });
    try tmp.dir.createDirPath(t.io, "kit");
    try tmp.dir.createDirPath(t.io, "build/App/bin");
    try tmp.dir.createDirPath(t.io, "build/App/Resources/app");
    for ([_][]const u8{ "kit/bspatch", "kit/zig-zstd", "kit/extractor" }) |tool| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = tool, .data = "TOOL" });
    }
    try copyPath(&ctx, paths.bspatch, try std.fs.path.join(a, &.{ bundle.exec_dir, "bspatch" }));
    try copyPath(&ctx, paths.zig_zstd, try std.fs.path.join(a, &.{ bundle.exec_dir, "zig-zstd" }));
    try copyBundledUninstallManager(&ctx, bundle, paths);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "build/App/Resources/app/uninstall", .data = "TOOL" });
    const staged = try stageFlatpakPayload(&ctx, bundle, paths);
    for ([_][]const u8{ "bin/bspatch", "bin/zig-zstd", "Resources/uninstall" }) |tool| {
        try t.expect(!pathExists(t.io, try std.fs.path.join(a, &.{ staged, tool })));
        try t.expect(pathExists(t.io, try std.fs.path.join(a, &.{ bundle.bundle_root, tool })));
    }
    try t.expect(pathExists(t.io, try std.fs.path.join(a, &.{ staged, "Resources/app/uninstall" })));

    // A postBuild hook may remove a helper, supply a same-size replacement,
    // or use its name for a directory of application data.
    try tmp.dir.deleteFile(t.io, "build/App/bin/bspatch");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "build/App/bin/zig-zstd", .data = "USER" });
    try tmp.dir.deleteFile(t.io, "build/App/Resources/uninstall");
    try tmp.dir.createDirPath(t.io, "build/App/Resources/uninstall");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "build/App/Resources/uninstall/user", .data = "USER" });
    _ = try stageFlatpakPayload(&ctx, bundle, paths);
    for ([_][]const u8{ "bin/zig-zstd", "Resources/uninstall/user" }) |file| {
        const path = try std.fs.path.join(a, &.{ staged, file });
        try t.expectEqualStrings("USER", try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(16)));
    }
}

test "opt-in Flatpak output stages expanded payload and disables release metadata updates" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative_root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const project_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const staged_payload = try std.fs.path.join(allocator, &.{ project_root, "staged-payload" });
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(allocator, &.{ staged_payload, "bin" }));
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(allocator, &.{ staged_payload, "Resources" }));
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(allocator, &.{ staged_payload, "bin", "launcher" }),
        .data = "LAUNCHER",
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(allocator, &.{ staged_payload, "Resources", "appIcon.png" }),
        .data = "PNG",
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(allocator, &.{ staged_payload, "Resources", "version.json" }),
        .data = "{\"baseUrl\":\"https://updates.example.test\",\"channel\":\"canary\",\"updateAuthority\":\"direct\",\"managed\":{\"appId\":\"app_test\"},\"feedName\":\"hello\",\"updateProxy\":\"http://localhost\"}",
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(allocator, &.{ staged_payload, "Resources", "build.json" }),
        .data = "{\"mainProcess\":\"spark\",\"managedUpdateControls\":true,\"managed\":{\"appId\":\"app_test\",\"apiUrl\":\"https://api.electrobun.dev/v1/electrobun\"},\"insights\":{\"appId\":\"app_test\"}}",
    });

    const config_json =
        \\{
        \\  "app": {"name":"Archive App","description":"Archive fixture","identifier":"com.example.ArchiveApp","version":"1.0.0"},
        \\  "build": {
        \\    "artifactFolder":"dist-artifacts",
        \\    "mainProcess":"spark",
        \\    "linux":{"flatpak":{"enabled":true,"outputPath":"flatpak-mvp"}}
        \\  }
        \\}
    ;
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, config_json, .{});
    var env_map = std.process.Environ.Map.init(allocator);
    defer env_map.deinit();
    const ctx = Context{
        .init = undefined,
        .io = io,
        .allocator = allocator,
        .environ_map = &env_map,
        .self_exe_path = "",
        .cottontail_home = "",
        .cottontail_binary = "",
        .project_root = project_root,
    };
    const config = CommandContext{
        .raw_json = config_json,
        .root = root,
        .build_env = .canary,
    };
    try std.testing.expect(flatpakEnabled(root));
    // Zig's build test protocol owns stdout, so this unit test must not emit
    // the build status line while exercising the real output writer.
    try writeFlatpakOutput(&ctx, config, staged_payload, .{ .announce = false });

    const architecture = try flatpakArchitectureName();
    const output_name = try std.fmt.allocPrint(
        allocator,
        "com.example.ArchiveApp-canary-{s}",
        .{architecture},
    );
    const output_root = try std.fs.path.join(
        allocator,
        &.{ project_root, "dist-artifacts", "flatpak-mvp", output_name },
    );
    try std.testing.expect(pathExists(io, try std.fs.path.join(
        allocator,
        &.{ output_root, "com.example.ArchiveApp.json" },
    )));

    const desktop = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try std.fs.path.join(allocator, &.{ output_root, "com.example.ArchiveApp.desktop" }),
        allocator,
        .limited(4096),
    );
    try std.testing.expect(std.mem.indexOf(u8, desktop, "Exec=launcher\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, desktop, "Icon=com.example.ArchiveApp\n") != null);

    const build_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try std.fs.path.join(allocator, &.{ output_root, "payload", "Resources", "build.json" }),
        allocator,
        .limited(4096),
    );
    const build = try std.json.parseFromSliceLeaky(std.json.Value, allocator, build_bytes, .{});
    try std.testing.expect(build.object.get("managedUpdateControls") == null);
    try std.testing.expect(build.object.get("managed") == null);
    try std.testing.expect(build.object.contains("insights"));
    try std.testing.expectEqualStrings("external", getStringField(build, "updateAuthority").?);
    try std.testing.expectEqualStrings("flatpak", getStringField(build, "packageTarget").?);

    const version_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try std.fs.path.join(allocator, &.{ output_root, "payload", "Resources", "version.json" }),
        allocator,
        .limited(4096),
    );
    const version = try std.json.parseFromSliceLeaky(std.json.Value, allocator, version_bytes, .{});
    try std.testing.expectEqualStrings("", getStringField(version, "baseUrl").?);
    try std.testing.expectEqualStrings("external", getStringField(version, "updateAuthority").?);
    try std.testing.expectEqualStrings("flatpak", getStringField(version, "packageTarget").?);
    try std.testing.expect(!version.object.contains("managed"));
    try std.testing.expect(!version.object.contains("feedName"));
    try std.testing.expect(!version.object.contains("updateProxy"));
    try std.testing.expectEqualStrings("flatpak", getStringField(version, "packaging").?);
    try std.testing.expect(!version.object.get("selfExtraction").?.bool);
    try std.testing.expectEqualStrings("unsupported", getStringField(version, "electrobunUpdater").?);
}

test "Hop source projects select Hop while legacy configs retain Bun" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const config = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"build":{"hop":{}}}
    , .{});
    try std.testing.expectEqual(MainProcess.hop, try getMainProcess(config));
    try std.testing.expect(try hopThunderEnabled(config));
    const ui = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"build":{"mac":{"bundleThunder":false},"linux":{"bundleThunder":false},"win":{"bundleThunder":false}}}
    , .{});
    try std.testing.expect(!try hopThunderEnabled(ui));
    try std.testing.expectEqual(MainProcess.bun, try getMainProcess(ui));
}

test "Spark webview-only projects omit implicit GPU UI inputs but honor configured views" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const ctx = Context{ .init = undefined, .io = io, .allocator = allocator, .environ_map = &env, .self_exe_path = "", .project_root = root };
    const source = try std.fs.path.join(allocator, &.{ root, "main.ts" });
    const dest = try std.fs.path.join(allocator, &.{ root, "Resources" });
    try copySparkResources(&ctx, source, null, false, dest);
    try copySparkResources(&ctx, source, null, true, dest);
    try std.testing.expectError(error.FileNotFound, copySparkResources(&ctx, source, "missing.html", false, dest));
    try tmp.dir.writeFile(io, .{ .sub_path = "layout.html", .data = "<main/>" });
    try copySparkResources(&ctx, source, "layout.html", false, dest);
    try std.testing.expect(pathExists(io, try std.fs.path.join(allocator, &.{ dest, "view.html" })));
}

test "Spark defaults to releaseSmall and requires explicit releaseFast with its own runner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{
        \\{"build":{"spark":{}}}
        ,
        \\{"build":{"mainProcess":"spark"}}
        ,
        \\{"build":{"spark":{"optimize":"releaseSmall"}}}
        ,
    }) |text| {
        const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{});
        try std.testing.expectEqual(SparkOptimization.releaseSmall, try sparkOptimization(config, try getMainProcess(config)));
    }
    const fast = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"spark":{"optimize":"releaseFast"}}}
    , .{});
    try std.testing.expectEqual(SparkOptimization.releaseFast, try sparkOptimization(fast, try getMainProcess(fast)));
    for ([_][]const u8{ "false", "null", "\"ReleaseFast\"", "\"jit\"" }) |value| {
        const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator, try std.fmt.allocPrint(allocator, "{{\"build\":{{\"spark\":{{\"optimize\":{s}}}}}}}", .{value}), .{});
        try std.testing.expectError(error.InvalidSparkOptimization, sparkOptimization(config, .spark));
    }
    try std.testing.expectEqualStrings(executableFileName("hop"), sparkRunner(true, .releaseSmall));
    try std.testing.expectEqualStrings(executableFileName("hop-ui"), sparkRunner(false, .releaseSmall));
    try std.testing.expectEqualStrings(executableFileName("hop-fast"), sparkRunner(true, .releaseFast));
    try std.testing.expectEqualStrings(executableFileName("hop-ui-fast"), sparkRunner(false, .releaseFast));
    try std.testing.expectEqualStrings("spark-guest.dylib", try sparkGuestLibrary(.macos));
    try std.testing.expectEqualStrings("spark-guest.dll", try sparkGuestLibrary(.windows));
    try std.testing.expectEqualStrings("spark-guest.so", try sparkGuestLibrary(.linux));
    try std.testing.expectError(error.UnsupportedElectrobunPlatform, sparkGuestLibrary(.ios));
}

test "watch signature tracks only selected custom sidecar files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const project_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    try tmp.dir.createDirPath(io, "vendor");
    const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"bun":{"entrypoint":"src/index.ts"},"sidecars":{"worker":{"root":"vendor","binary":"worker.exe","files":["data"]}}}}
    , .{});
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var init: std.process.Init = undefined;
    init.gpa = std.testing.allocator;
    const ctx = Context{ .init = init, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .project_root = project_root };
    const before = try watchSignature(&ctx, config);
    try tmp.dir.writeFile(io, .{ .sub_path = "vendor/other", .data = "ignored" });
    try std.testing.expectEqual(before, try watchSignature(&ctx, config));
    try tmp.dir.writeFile(io, .{ .sub_path = "vendor/worker.exe", .data = "app" });
    const worker = try watchSignature(&ctx, config);
    try std.testing.expect(before != worker);
    try tmp.dir.writeFile(io, .{ .sub_path = "vendor/data", .data = "updated" });
    try std.testing.expect(worker != try watchSignature(&ctx, config));
}

test "watch signature distinguishes output directories from sibling main and sidecar sources" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const project_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var init: std.process.Init = undefined;
    init.gpa = std.testing.allocator;
    const ctx = Context{ .init = init, .io = io, .allocator = allocator, .environ_map = &environment, .self_exe_path = "", .project_root = project_root };
    const config = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"bun":{"entrypoint":"build-tools/main.ts"},
        \\ "sidecars":{"worker":{"root":"artifacts-src","mainProcess":"bun","bun":{"entrypoint":"src/main.ts"}}},
        \\ "watch":["./build/dev/out","./artifacts/dev/out"]}}
    , .{});
    const custom = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{"build":{"bun":{"entrypoint":"./src/main.ts"},
        \\ "buildFolder":"src/out","artifactFolder":"src/dist"}}
    , .{});
    try checkWatchOutputs(&ctx, tmp.dir, config, .{ "build-tools/main.ts", "artifacts-src/src/main.ts" }, .{ "build/dev/out", "artifacts/dev/out" });
    try checkWatchOutputs(&ctx, tmp.dir, custom, .{ "src/out-tools/lib.ts", "src/dist.ts" }, .{ "src/out/dev/app", "src/dist/package" });
}

fn checkWatchOutputs(ctx: *const Context, dir: std.Io.Dir, config: std.json.Value, sources: [2][]const u8, outputs: [2][]const u8) !void {
    const io = ctx.io;
    for (sources ++ outputs) |file| {
        try dir.createDirPath(io, std.fs.path.dirname(file).?);
        try dir.writeFile(io, .{ .sub_path = file, .data = "original" });
    }
    var signature = try watchSignature(ctx, config);
    for (sources) |file| {
        try dir.writeFile(io, .{ .sub_path = file, .data = "edited" });
        const next = try watchSignature(ctx, config);
        try std.testing.expect(next != signature);
        signature = next;
    }
    for (outputs) |file| {
        try dir.writeFile(io, .{ .sub_path = file, .data = "generated" });
        try std.testing.expectEqual(signature, try watchSignature(ctx, config));
    }
}
