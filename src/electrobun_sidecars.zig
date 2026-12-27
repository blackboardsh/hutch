// Build plans and staged artifacts for Electrobun's sidecars.json v1 contract.
// Configuration and manifest values borrow the command arena.
const std = @import("std");
const builtin = @import("builtin");
const Target = @import("electrobun_target.zig").Target;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Value = std.json.Value;
const String = []const u8;
fn eq(a: String, b: String) bool {
    return std.mem.eql(u8, a, b);
}
const Launch = struct { allowArgs: bool = false, env: []const String = &.{} };
pub const Runtime = enum { binary, zig, rust, go, odin, bun, cottontail, spark };
pub const Guest = struct { executable: String, entrypoint: String, assets: ?String = null };
pub const Artifact = union(enum) { native: String, guest: Guest };
pub const Plan = struct {
    runtime: Runtime = .binary,
    config: Value = .null,
    artifact: ?Artifact = null,
    name: String,
    root: String,
    binary: String,
    files: []const String,
    launch: Launch,
};
const Entry = struct { runtime: String = "binary", executable: String, launch: Launch, entrypoint: ?String = null };
const Manifest = struct {
    schemaVersion: u32 = 1,
    target: String,
    sidecars: std.json.ArrayHashMap(Entry) = .{},
};

fn reserved(part: String) bool {
    const stem = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
    for ([_]String{ "con", "prn", "aux", "nul" }) |device| {
        if (std.ascii.eqlIgnoreCase(device, stem)) return true;
    }
    if (stem.len < 4 or (!std.ascii.eqlIgnoreCase(stem[0..3], "com") and !std.ascii.eqlIgnoreCase(stem[0..3], "lpt"))) return false;
    return (stem.len == 4 and stem[3] >= '1' and stem[3] <= '9') or
        eq(stem[3..], "¹") or eq(stem[3..], "²") or eq(stem[3..], "³");
}

fn validateName(name: String) !void {
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0]) or reserved(name)) return error.InvalidSidecarName;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return error.InvalidSidecarName;
    }
}

pub fn projectPath(value: Value) !String {
    if (value != .string) return error.InvalidSidecarPath;
    const path = if (std.mem.startsWith(u8, value.string, "./")) value.string[2..] else value.string;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or reserved(part) or part[part.len - 1] == '.' or part[part.len - 1] == ' ')
            return error.InvalidSidecarPath;
        for (part) |c| {
            if (c < 32 or std.mem.indexOfScalar(u8, "<>:\"\\|?*", c) != null) return error.InvalidSidecarPath;
        }
    }
    return path;
}

fn targetName(allocator: Allocator, target: Target) !String {
    // Sidecar target keys follow the app config ("win", not the release index's "windows").
    return std.fmt.allocPrint(allocator, "{s}-{s}", .{ target.osName(), target.archName() });
}

fn binaryFor(binary: Value, selected: String) !String {
    if (binary == .string) return projectPath(binary);
    if (binary != .object) return error.InvalidSidecarBinary;
    var it = binary.object.iterator();
    var path: ?String = null;
    while (it.next()) |item| {
        const key = item.key_ptr.*;
        for ([_]String{ "macos-x64", "macos-arm64", "win-x64", "win-arm64", "linux-x64", "linux-arm64" }) |valid| {
            if (eq(key, valid)) break;
        } else return error.InvalidSidecarTarget;
        const candidate = try projectPath(item.value_ptr.*);
        if (eq(key, selected)) path = candidate;
    }
    return path orelse error.MissingSidecarTarget;
}

fn unique(items: []const String, value: String) !void {
    for (items) |item| {
        if (std.ascii.eqlIgnoreCase(item, value)) return error.DuplicateSidecarValue;
    }
}

fn stringList(allocator: Allocator, value: ?Value, comptime env: bool) ![]const String {
    const list = value orelse return &.{};
    if (list != .array) return error.InvalidSidecarList;
    const result = try allocator.alloc(String, list.array.items.len);
    for (list.array.items, 0..) |item, i| {
        if (env) {
            if (item != .string or item.string.len == 0 or std.ascii.isDigit(item.string[0])) return error.InvalidSidecarEnvironment;
            for (item.string) |c| {
                if (c != '_' and !std.ascii.isAlphanumeric(c)) return error.InvalidSidecarEnvironment;
            }
            result[i] = item.string;
        } else result[i] = try projectPath(item);
        try unique(result[0..i], result[i]);
    }
    return result;
}

fn policy(allocator: Allocator, value: ?Value) !Launch {
    const raw = value orelse return .{};
    if (raw != .object) return error.InvalidSidecarLaunch;
    for (raw.object.keys()) |key| {
        if (!eq(key, "allowArgs") and !eq(key, "env")) return error.InvalidSidecarLaunch;
    }
    const args = raw.object.get("allowArgs") orelse Value{ .bool = false };
    if (args != .bool) return error.InvalidSidecarLaunch;
    return .{ .allowArgs = args.bool, .env = try stringList(allocator, raw.object.get("env"), true) };
}

fn sourceConfig(allocator: Allocator, runtime: Runtime, raw: Value) !Value {
    if (raw != .object) return error.InvalidSidecarOptions;
    const allowed: []const String = switch (runtime) {
        .go => &.{ "version", "package" },
        .rust => &.{ "version", "manifest", "binary" },
        .zig => &.{"version"},
        .odin => &.{ "version", "entrypoint" },
        .spark => &.{ "entrypoint", "optimize" },
        .bun => &.{ "entrypoint", "external", "define", "alias", "minify", "sourcemap", "target" },
        .cottontail => &.{ "entrypoint", "external", "define", "alias", "minify", "sourcemap", "target", "capabilities", "bytecode" },
        .binary => unreachable,
    };
    for (raw.object.keys(), raw.object.values()) |key, v| {
        for (allowed) |option| {
            if (eq(key, option)) break;
        } else return error.UnknownSidecarOption;
        if (eq(key, "entrypoint") or eq(key, "manifest")) _ = try projectPath(v);
        if (eq(key, "version") and (v != .string or v.string.len == 0)) return error.InvalidSidecarVersion;
        // Reject desktop-only AOT before resolving the worker's toolchains.
        if (runtime == .spark and eq(key, "optimize") and (v != .string or !eq(v.string, "releaseSmall"))) return error.InvalidSparkSidecarOptions;
    }
    var build: std.json.ObjectMap = .empty;
    try build.put(allocator, "mainProcess", .{ .string = @tagName(runtime) });
    try build.put(allocator, @tagName(runtime), raw);
    var root: std.json.ObjectMap = .empty;
    try root.put(allocator, "build", .{ .object = build });
    return .{ .object = root };
}

pub fn resolve(allocator: Allocator, target: Target, value: ?Value) ![]const Plan {
    const raw = value orelse return &.{};
    if (raw != .object) return error.InvalidSidecars;
    if (raw.object.count() == 0) return &.{};
    const selected = try targetName(allocator, target);
    const plans = try allocator.alloc(Plan, raw.object.count());
    for (raw.object.keys(), raw.object.values(), 0..) |name, entry, i| {
        try validateName(name);
        try unique(raw.object.keys()[0..i], name);
        if (entry != .object) return error.InvalidSidecar;
        const obj = entry.object;
        const selector = obj.get("mainProcess");
        if (selector != null and (selector.? != .string or obj.contains("binary") or eq(selector.?.string, "binary"))) return error.InvalidSidecarSource;
        const input = if (selector) |v| v.string else "binary";
        const runtime = if (eq(input, "hop")) Runtime.spark else std.meta.stringToEnum(Runtime, input) orelse return error.InvalidSidecarSource;
        for (obj.keys()) |key| {
            if (!eq(key, "root") and !eq(key, input) and !eq(key, "mainProcess") and !eq(key, "files") and !eq(key, "launch")) return error.UnknownSidecarOption;
        }
        const binary = if (runtime == .binary) try binaryFor(obj.get("binary") orelse return error.MissingSidecarBinary, selected) else if (builtin.os.tag == .windows) try std.mem.concat(allocator, u8, &.{ name, ".exe" }) else name;
        if (builtin.os.tag == .windows and !std.ascii.endsWithIgnoreCase(binary, ".exe")) return error.InvalidWindowsSidecarExecutable;
        const root = obj.get("root") orelse Value{ .string = "." };
        const files = try stringList(allocator, obj.get("files"), false);
        try unique(files, switch (runtime) {
            .spark => "main.wasm",
            .bun, .cottontail => "index.js",
            else => binary,
        });
        plans[i] = .{
            .runtime = runtime,
            .config = if (runtime == .binary) .null else try sourceConfig(allocator, runtime, obj.get(input) orelse .{ .object = .empty }),
            .name = name,
            .root = if (root == .string and eq(root.string, ".")) "." else try projectPath(root),
            .binary = binary,
            .files = files,
            .launch = try policy(allocator, obj.get("launch")),
        };
    }
    return plans;
}

fn readAt(io: std.Io, file: std.Io.File, offset: u64, comptime len: usize) ![len]u8 {
    var buf: [len]u8 = undefined;
    if (try file.readPositionalAll(io, &buf, offset) != len) return error.TruncatedSidecar;
    return buf;
}

fn thinMach(header: []const u8, cpu: u32) bool {
    return std.mem.readInt(u32, header[0..4], .little) == 0xfeedfacf and
        std.mem.readInt(u32, header[4..8], .little) == cpu and
        std.mem.readInt(u32, header[12..16], .little) == 2; // MH_EXECUTE
}

// Inspect the copied bytes, never execute an untrusted or cross-target helper.
fn matches(io: std.Io, file: std.Io.File, size: u64, os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) !bool {
    const arm = arch == .aarch64;
    const h = try readAt(io, file, 0, 64);
    switch (os) {
        .linux => return std.mem.eql(u8, h[0..7], "\x7fELF\x02\x01\x01") and
            (std.mem.readInt(u16, h[16..18], .little) == 2 or std.mem.readInt(u16, h[16..18], .little) == 3) and
            std.mem.readInt(u16, h[18..20], .little) == @as(u16, if (arm) 183 else 62) and
            std.mem.readInt(u32, h[20..24], .little) == 1 and std.mem.readInt(u64, h[24..32], .little) != 0 and
            std.mem.readInt(u16, h[52..54], .little) == 64,
        .windows => {
            if (!eq(h[0..2], "MZ")) return false;
            const offset: u64 = std.mem.readInt(u32, h[60..64], .little);
            if (offset < 64) return false;
            const pe = try readAt(io, file, offset, 26);
            const optional = std.mem.readInt(u16, pe[20..22], .little);
            return eq(pe[0..4], "PE\x00\x00") and
                std.mem.readInt(u16, pe[4..6], .little) == @as(u16, if (arm) 0xaa64 else 0x8664) and
                std.mem.readInt(u16, pe[22..24], .little) & 0x2002 == 2 and
                optional >= 112 and offset + 24 + optional <= size and std.mem.readInt(u16, pe[24..26], .little) == 0x20b;
        },
        .macos => {
            const cpu: u32 = if (arm) 0x0100000c else 0x01000007;
            const magic = std.mem.readInt(u32, h[0..4], .big);
            if (magic != 0xcafebabe and magic != 0xcafebabf) return thinMach(&h, cpu);
            const wide = magic == 0xcafebabf;
            const stride: u64 = if (wide) 32 else 20;
            const count = std.mem.readInt(u32, h[4..8], .big);
            if (count > 64 or 8 + stride * count > size) return false;
            for (0..count) |i| {
                const slice = try readAt(io, file, 8 + i * stride, 24);
                if (std.mem.readInt(u32, slice[0..4], .big) != cpu) continue;
                const offset: u64 = if (wide) std.mem.readInt(u64, slice[8..16], .big) else std.mem.readInt(u32, slice[8..12], .big);
                const len: u64 = if (wide) std.mem.readInt(u64, slice[16..24], .big) else std.mem.readInt(u32, slice[12..16], .big);
                if (offset < 8 + stride * count or offset > size or len < 32 or len > size - offset) return false;
                return thinMach(&try readAt(io, file, offset, 32), cpu);
            }
            return false;
        },
        else => return false,
    }
}

pub fn childDir(io: std.Io, root: Dir, path: String) !Dir {
    var current = try root.openDir(io, ".", .{});
    errdefer current.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (eq(part, ".")) continue;
        const next = try current.openDir(io, part, .{ .follow_symlinks = false });
        current.close(io);
        current = next;
    }
    return current;
}

fn stageFile(io: std.Io, root: Dir, dest: Dir, path: String, target: ?Target) !u64 {
    const parent = try childDir(io, root, std.fs.path.dirname(path) orelse ".");
    defer parent.close(io);
    const name = std.fs.path.basename(path);
    return copyAs(io, parent, name, dest, path, target);
}

fn copyArtifact(io: std.Io, source: String, dest: Dir, path: String, target: ?Target) !u64 {
    if (!std.fs.path.isAbsolute(source)) return error.InvalidSidecarArtifact;
    const parent = try Dir.openDirAbsolute(io, std.fs.path.dirname(source) orelse return error.InvalidSidecarArtifact, .{});
    defer parent.close(io);
    return copyAs(io, parent, std.fs.path.basename(source), dest, path, target);
}

fn copyAs(io: std.Io, parent: Dir, name: String, dest: Dir, path: String, target: ?Target) !u64 {
    if ((try parent.statFile(io, name, .{ .follow_symlinks = false })).kind != .file) return error.InvalidSidecarFile;
    const input = try parent.openFile(io, name, .{ .follow_symlinks = false });
    defer input.close(io);
    const stat = try input.stat(io);
    if (stat.kind != .file) return error.InvalidSidecarFile;
    const executable = builtin.os.tag != .windows and stat.permissions.toMode() & 0o111 != 0;
    if (builtin.os.tag != .windows and target != null and !executable) return error.MissingSidecarExecutePermission;

    if (std.fs.path.dirname(path)) |dir| try dest.createDirPath(io, dir);
    const output = try dest.createFile(io, path, .{ .exclusive = true, .read = target != null });
    defer output.close(io);
    var reader = input.reader(io, &.{});
    var buf: [4096]u8 = undefined;
    var writer = output.writer(io, &buf);
    const bytes = writer.interface.sendFileAll(&reader, .unlimited) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.WriteFailed => return writer.err.?,
    };
    try writer.flush();
    if (bytes != stat.size) return error.SidecarSourceChanged;
    if (builtin.os.tag != .windows) try output.setPermissions(io, .fromMode(if (executable) 0o755 else 0o644));
    if (target) |t| {
        if (!try matches(io, output, bytes, builtin.os.tag, t.arch)) return error.WrongSidecarExecutable;
    }
    return bytes;
}

fn stageAssets(allocator: Allocator, io: std.Io, from: String, dest: Dir) !u64 {
    const root = try Dir.openDirAbsolute(io, from, .{ .iterate = true, .follow_symlinks = false });
    defer root.close(io);
    var bytes: u64 = 0;
    var walker = try root.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => try dest.createDirPath(io, entry.path),
            .file => bytes += try copyAs(io, entry.dir, entry.basename, dest, entry.path, null),
            else => return error.InvalidSidecarRuntimeAsset,
        }
    }
    return bytes;
}

// Adapters may make distinct temporary copies of one pinned runtime.
// Compare those incrementally rather than retaining complete executables.
fn sameRuntime(io: std.Io, a: String, b: String) !bool {
    if (eq(a, b)) return true;
    const lhs = try Dir.openFileAbsolute(io, a, .{ .follow_symlinks = false });
    defer lhs.close(io);
    const rhs = try Dir.openFileAbsolute(io, b, .{ .follow_symlinks = false });
    defer rhs.close(io);
    const size = (try lhs.stat(io)).size;
    if (size != (try rhs.stat(io)).size) return false;
    var left: [16384]u8 = undefined;
    var right: [16384]u8 = undefined;
    var offset: u64 = 0;
    while (offset < size) {
        const n: usize = @intCast(@min(size - offset, left.len));
        if (try lhs.readPositionalAll(io, left[0..n], offset) != n or
            try rhs.readPositionalAll(io, right[0..n], offset) != n or
            !eq(left[0..n], right[0..n])) return false;
        offset += n;
    }
    return true;
}

pub const Report = struct {
    helper_bytes: []const u64 = &.{},
    total_bytes: u64 = 0,
    // Relative to the staged sidecars directory, shared by all Spark guests.
    spark_worker: ?String = null,
};

pub fn stage(allocator: Allocator, io: std.Io, target: Target, project: Dir, resources: Dir, plans: []const Plan) !Report {
    if (plans.len == 0) return .{};
    const temp = ".hutch-sidecars";
    try resources.createDir(io, temp, .default_dir);
    errdefer resources.deleteTree(io, temp) catch {};
    var manifest: Manifest = .{ .target = try targetName(allocator, target) };
    var spark_worker: ?String = null;
    const sizes = try allocator.alloc(u64, plans.len);
    var total: u64 = 0;
    {
        const dir = try resources.openDir(io, temp, .{ .follow_symlinks = false });
        defer dir.close(io);
        var shared: std.json.ArrayHashMap(String) = .{};
        for (plans, sizes) |plan, *size| {
            const source = try childDir(io, project, plan.root);
            defer source.close(io);
            try dir.createDir(io, plan.name, .default_dir);
            const dest = try dir.openDir(io, plan.name, .{ .follow_symlinks = false });
            defer dest.close(io);
            var entry = Entry{ .runtime = @tagName(plan.runtime), .launch = plan.launch, .executable = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ plan.name, plan.binary }) };
            if (plan.runtime == .binary) {
                size.* = try stageFile(io, source, dest, plan.binary, target);
            } else switch (plan.artifact orelse return error.MissingSidecarArtifact) {
                .native => |file| size.* = try copyArtifact(io, file, dest, plan.binary, target),
                .guest => |guest| {
                    const module = if (plan.runtime == .spark) "main.wasm" else "index.js";
                    entry.entrypoint = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ plan.name, module });
                    size.* = try copyArtifact(io, guest.entrypoint, dest, module, null);
                    const group = if (plan.runtime == .cottontail) try std.fmt.allocPrint(allocator, "_runtimes/cottontail-{s}", .{plan.name}) else "_runtimes";
                    const filename = try std.mem.concat(allocator, u8, &.{ @tagName(plan.runtime), if (builtin.os.tag == .windows) ".exe" else "" });
                    entry.executable = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ group, filename });
                    if (plan.runtime == .spark) spark_worker = entry.executable;
                    const cached = try shared.map.getOrPut(allocator, entry.executable);
                    if (cached.found_existing) {
                        if (guest.assets != null or !try sameRuntime(io, cached.value_ptr.*, guest.executable)) return error.ConflictingSidecarRuntime;
                    } else {
                        cached.value_ptr.* = guest.executable;
                        size.* += try copyArtifact(io, guest.executable, dir, entry.executable, target);
                        if (guest.assets) |assets| {
                            const runtime_dir = try dir.openDir(io, group, .{});
                            defer runtime_dir.close(io);
                            size.* += try stageAssets(allocator, io, assets, runtime_dir);
                        }
                    }
                },
            }
            for (plan.files) |path| size.* += try stageFile(io, source, dest, path, null);
            total += size.*;
            try manifest.sidecars.map.put(allocator, plan.name, entry);
        }
        const json = try std.json.Stringify.valueAlloc(allocator, manifest, .{ .emit_null_optional_fields = false });
        if (json.len >= 1024 * 1024) return error.SidecarManifestTooLarge;
        const output = try dir.createFile(io, "sidecars.json", .{ .exclusive = true });
        defer output.close(io);
        try output.writeStreamingAll(io, json);
        try output.writeStreamingAll(io, "\n");
        total += json.len + 1;
    }
    try resources.renamePreserve(temp, resources, "sidecars", io);
    return .{ .helper_bytes = sizes, .total_bytes = total, .spark_worker = spark_worker };
}

test "custom helper staging reads the current architecture and preserves the launch contract" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.createDirPath(io, "Vendor 名/files");
    try dir.writeFile(io, .{ .sub_path = "Vendor 名/files/data.txt", .data = "hi" });
    const exe = try std.process.executablePathAlloc(io, a);
    try Dir.cwd().copyFile(exe, dir, "Vendor 名/files/tool.exe", io, .{});
    const raw = try std.json.parseFromSliceLeaky(Value, a,
        \\{"converter":{"root":"./Vendor 名","binary":"files/tool.exe","files":["./files/data.txt"],"launch":{"allowArgs":true,"env":["LANG"]}}}
    , .{});
    const plans = try resolve(a, .native(), raw);
    const result = try stage(a, io, .native(), dir, dir, plans);
    const json = try dir.readFileAlloc(io, "sidecars/sidecars.json", a, .limited(4096));
    const manifest = try std.json.parseFromSliceLeaky(Manifest, a, json, .{});
    const entry = manifest.sidecars.map.get("converter").?;
    try std.testing.expectEqualStrings("binary", entry.runtime);
    try std.testing.expectEqualStrings("converter/files/tool.exe", entry.executable);
    try std.testing.expect(entry.launch.allowArgs);
    try std.testing.expectEqualStrings("LANG", entry.launch.env[0]);
    try std.testing.expectEqualStrings("hi", try dir.readFileAlloc(io, "sidecars/converter/files/data.txt", a, .limited(8)));
    try std.testing.expectEqual(result.helper_bytes[0] + json.len, result.total_bytes);
    try std.testing.expectError(error.PathAlreadyExists, stage(a, io, .native(), dir, dir, plans));
}

test "target map matches the Electrobun fixture and launch permissions default to empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const targets = try std.json.parseFromSliceLeaky(Value, a,
        \\{"macos-arm64":"vendor/macos-arm64/convert","macos-x64":"vendor/macos-x64/convert","linux-arm64":"vendor/linux-arm64/convert","linux-x64":"vendor/linux-x64/convert","win-arm64":"vendor/win-arm64/convert.exe","win-x64":"vendor/win-x64/convert.exe"}
    , .{});
    for (targets.object.keys(), targets.object.values()) |key, item| {
        try std.testing.expectEqualStrings(item.string, try binaryFor(targets, key));
    }
    const fixture = try std.json.parseFromSliceLeaky(Value, a,
        \\{"converter":{"root":"vendor","binary":"convert.exe"}}
    , .{});
    const plans = try resolve(a, .native(), fixture);
    const plan = plans[0];
    const entry = Entry{ .executable = try std.fmt.allocPrint(a, "{s}/{s}", .{ plan.name, plan.binary }), .launch = plan.launch };
    try std.testing.expectEqualStrings(
        \\{"runtime":"binary","executable":"converter/convert.exe","launch":{"allowArgs":false,"env":[]}}
    , try std.json.Stringify.valueAlloc(a, entry, .{ .emit_null_optional_fields = false }));
}

test "reject invalid declarations before staging any sidecars" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { String, anyerror }{
        .{ "{\"a\":{\"mainProcess\":\"node\"}}", error.InvalidSidecarSource },
        .{ "{\"a\":{\"binary\":\"x.exe\",\"rust\":{}}}", error.UnknownSidecarOption },
        .{ "{\"a\":{\"binary\":{}}}", error.MissingSidecarTarget },
        .{ "{\"a\":{\"binary\":{\"win-32\":\"x\"}}}", error.InvalidSidecarTarget },
        .{ "{\"aux\":{\"binary\":\"x.exe\"}}", error.InvalidSidecarName },
        .{ "{\"tool\":{\"binary\":\"x.exe\"},\"Tool\":{\"binary\":\"y\"}}", error.DuplicateSidecarValue },
        .{ "{\"a\":{\"binary\":\"../x\"}}", error.InvalidSidecarPath },
        .{ "{\"a\":{\"binary\":\"x.exe\",\"files\":[\"X.exe\"]}}", error.DuplicateSidecarValue },
        .{ "{\"a\":{\"binary\":\"x.exe\",\"root\":\"C:/project\"}}", error.InvalidSidecarPath },
        .{ "{\"a\":{\"binary\":\"x.exe\",\"launch\":{\"env\":[\"A=1\"]}}}", error.InvalidSidecarEnvironment },
        .{ "{\"a\":{\"binary\":\"x.exe\",\"launch\":{\"env\":[\"Path\",\"PATH\"]}}}", error.DuplicateSidecarValue },
        .{ "{\"a\":{\"binary\":\"x.exe\",\"launch\":{\"shell\":true}}}", error.InvalidSidecarLaunch },
    }) |case| {
        const raw = try std.json.parseFromSliceLeaky(Value, a, case[0], .{});
        try std.testing.expectError(case[1], resolve(a, .native(), raw));
    }
}

test "empty, malformed and linked payloads leave no partial staging files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const none = try stage(a, io, .native(), dir, dir, try resolve(a, .native(), null));
    try std.testing.expectEqual(@as(u64, 0), none.total_bytes);
    const plans = try resolve(a, .native(), try std.json.parseFromSliceLeaky(Value, a,
        \\{"tool":{"binary":"my-tool.exe"}}
    , .{}));
    try dir.writeFile(io, .{ .sub_path = "my-tool.exe", .data = &(@as([128]u8, @splat(0))) });
    if (builtin.os.tag != .windows) {
        try dir.setFilePermissions(io, "my-tool.exe", .fromMode(0o644), .{});
        try std.testing.expectError(error.MissingSidecarExecutePermission, stage(a, io, .native(), dir, dir, plans));
        try dir.setFilePermissions(io, "my-tool.exe", .fromMode(0o755), .{});
    }
    try std.testing.expectError(error.WrongSidecarExecutable, stage(a, io, .native(), dir, dir, plans));
    if (builtin.os.tag != .windows) {
        try dir.deleteFile(io, "my-tool.exe");
        try dir.symLink(io, "another-file", "my-tool.exe", .{});
        try std.testing.expectError(error.InvalidSidecarFile, stage(a, io, .native(), dir, dir, plans));
    }
    try std.testing.expectError(error.FileNotFound, dir.statFile(io, ".hutch-sidecars", .{}));
    try std.testing.expectError(error.FileNotFound, dir.statFile(io, "sidecars", .{}));
}

test "headless Spark workers reject native desktop optimization at config resolution" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try std.json.parseFromSliceLeaky(Value, a,
        \\{"worker":{"mainProcess":"spark","spark":{"optimize":"releaseFast"}}}
    , .{});
    try std.testing.expectError(error.InvalidSparkSidecarOptions, resolve(a, .native(), raw));
}

test "runtime sharing compares the final partial chunk even for equal-sized copies" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var data: [16384 + 1]u8 = @splat(0);
    try tmp.dir.writeFile(io, .{ .sub_path = "first", .data = &data });
    try tmp.dir.writeFile(io, .{ .sub_path = "second", .data = &data });
    const first = try tmp.dir.realPathFileAlloc(io, "first", a);
    defer a.free(first);
    const second = try tmp.dir.realPathFileAlloc(io, "second", a);
    defer a.free(second);
    try std.testing.expect(try sameRuntime(io, first, second));
    data[data.len - 1] = 1;
    try tmp.dir.writeFile(io, .{ .sub_path = "second", .data = &data });
    try std.testing.expect(!try sameRuntime(io, first, second));
}

test "source adapters share compatible runtimes, stage native outputs and isolate guest assets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const raw = try std.json.parseFromSliceLeaky(Value, a,
        \\{"one":{"mainProcess":"bun"},"two":{"mainProcess":"bun"},"three":{"mainProcess":"cottontail"},"four":{"mainProcess":"hop","hop":{"entrypoint":"worker.ts"}},"native":{"mainProcess":"zig"}}
    , .{});
    const plans = try a.dupe(Plan, try resolve(a, .native(), raw));
    try std.testing.expectEqual(Runtime.spark, plans[3].runtime);
    const exe = try std.process.executablePathAlloc(io, a);
    try Dir.cwd().copyFile(exe, dir, "copy", io, .{});
    try dir.writeFile(io, .{ .sub_path = "index.js", .data = "hello" });
    try dir.createDirPath(io, "capabilities/cottontail-core");
    try dir.writeFile(io, .{ .sub_path = "capabilities/cottontail-core/data", .data = "assets" });
    const copy = try dir.realPathFileAlloc(io, "copy", a);
    const entry = try dir.realPathFileAlloc(io, "index.js", a);
    const assets = try dir.realPathFileAlloc(io, "capabilities", a);
    for (plans[0..4], 0..) |*plan, i| plan.artifact = .{ .guest = .{
        .executable = if (i == 1) copy else exe,
        .entrypoint = entry,
        .assets = if (i == 2) assets else null,
    } };
    plans[4].artifact = .{ .native = exe };
    const report = try stage(a, io, .native(), dir, dir, plans);
    try std.testing.expectEqual(@as(u64, 5), report.helper_bytes[1]);
    const json = try dir.readFileAlloc(io, "sidecars/sidecars.json", a, .limited(4096));
    const manifest = try std.json.parseFromSliceLeaky(Manifest, a, json, .{});
    try std.testing.expectEqualStrings(manifest.sidecars.map.get("one").?.executable, manifest.sidecars.map.get("two").?.executable);
    try std.testing.expectEqualStrings("two/index.js", manifest.sidecars.map.get("two").?.entrypoint.?);
    try std.testing.expectEqualStrings("four/main.wasm", manifest.sidecars.map.get("four").?.entrypoint.?);
    try std.testing.expectEqualStrings(manifest.sidecars.map.get("four").?.executable, report.spark_worker.?);
    try std.testing.expectEqualStrings("zig", manifest.sidecars.map.get("native").?.runtime);
    try std.testing.expectEqualStrings("assets", try dir.readFileAlloc(io, "sidecars/_runtimes/cottontail-three/cottontail-core/data", a, .limited(8)));
    try std.testing.expect(!try sameRuntime(io, copy, entry));
}
