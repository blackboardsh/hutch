const std = @import("std");
const builtin = @import("builtin");
const file_locks = @import("file_locks.zig");
const store_locks = @import("store_locks.zig");
const release_store = @import("release_store.zig");
const zig_tls_patch = @import("zig_tls_patch.zig");
const ElectrobunTarget = @import("electrobun_target.zig").Target;

const max_archive_bytes = 1536 * 1024 * 1024;

// Hutch's pinned script runtime, also used by generic packageManager: "bun"
// projects. Electrobun package-manager selection can use its devkit's Bun pin.
pub const default_bun_version = "1.5.0";

pub const Kind = enum {
    zig,
    rust,
    go,
    odin,
    bun,

    pub fn name(self: Kind) []const u8 {
        return @tagName(self);
    }

    fn executableName(self: Kind) []const u8 {
        return switch (self) {
            .zig => if (builtin.os.tag == .windows) "zig.exe" else "zig",
            .rust => if (builtin.os.tag == .windows) "rustc.exe" else "rustc",
            .go => if (builtin.os.tag == .windows) "go.exe" else "go",
            .odin => if (builtin.os.tag == .windows) "odin.exe" else "odin",
            .bun => if (builtin.os.tag == .windows) "bun.exe" else "bun",
        };
    }

    fn systemExecutable(self: Kind) []const u8 {
        return switch (self) {
            .zig => "zig",
            .rust => "rustc",
            .go => "go",
            .odin => "odin",
            .bun => "bun",
        };
    }

    fn versionArgs(self: Kind) []const []const u8 {
        return switch (self) {
            .zig, .odin => &.{"version"},
            .rust, .bun => &.{"--version"},
            .go => &.{"version"},
        };
    }
};

pub const Resolution = struct {
    binary: []const u8,
    root: ?[]const u8,
    version: []const u8,
    system: bool,
};

pub const LeasedResolution = struct {
    resolution: Resolution,
    lease: ?store_locks.ObjectLease,

    pub fn close(self: LeasedResolution, io: std.Io) void {
        if (self.lease) |lease| lease.close(io);
    }
};

pub fn rustCargoBinary(
    allocator: std.mem.Allocator,
    resolution: Resolution,
) ![]const u8 {
    const root = resolution.root orelse return "cargo";
    return std.fs.path.join(allocator, &.{
        root,
        "bin",
        if (builtin.os.tag == .windows) "cargo.exe" else "cargo",
    });
}

const Archive = struct {
    url: []const u8,
    filename: []const u8,
};

pub fn resolveVersion(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    kind: Kind,
    version: []const u8,
) !LeasedResolution {
    try validateVersion(kind, version);
    if (try systemResolution(init, allocator, kind, version)) |system| return .{
        .resolution = system,
        .lease = null,
    };

    const home = try release_store.hutchHome(init, allocator);
    const graph = try store_locks.acquireGraph(init.io, allocator, home, .shared);
    defer graph.close(init.io);
    return resolveManagedVersionUnderGraph(init, allocator, home, kind, version);
}

/// Resolves while the caller already holds the store graph shared. This is
/// used by project preparation so it does not recursively acquire graph.lock.
pub fn resolveVersionUnderGraph(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    kind: Kind,
    version: []const u8,
) !LeasedResolution {
    try validateVersion(kind, version);
    if (try systemResolution(init, allocator, kind, version)) |system| return .{
        .resolution = system,
        .lease = null,
    };
    const home = try release_store.hutchHome(init, allocator);
    return resolveManagedVersionUnderGraph(init, allocator, home, kind, version);
}

/// Resolves only the managed install, never a PATH executable. Bundled
/// runtimes ship the resolved binary itself, so a system executable (often a
/// version-manager shim) is never an acceptable artifact source.
pub fn resolveManagedOnlyVersion(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    kind: Kind,
    version: []const u8,
) !LeasedResolution {
    try validateVersion(kind, version);
    const home = try release_store.hutchHome(init, allocator);
    const graph = try store_locks.acquireGraph(init.io, allocator, home, .shared);
    defer graph.close(init.io);
    return resolveManagedVersionUnderGraph(init, allocator, home, kind, version);
}

pub fn resolveManagedOnlyVersionUnderGraph(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    kind: Kind,
    version: []const u8,
) !LeasedResolution {
    try validateVersion(kind, version);
    const home = try release_store.hutchHome(init, allocator);
    return resolveManagedVersionUnderGraph(init, allocator, home, kind, version);
}

/// A bundled Bun is an artifact for the selected target, not a build tool.
/// Cross targets are authenticated from the exact upstream release checksum
/// manifest and inspected as data. Never execute their binary on the host.
pub fn resolveManagedBunForTarget(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    version: []const u8,
    target: ElectrobunTarget,
) !LeasedResolution {
    if (target.isNative()) return resolveManagedOnlyVersion(init, allocator, .bun, version);
    try validateVersion(.bun, version);
    const home = try release_store.hutchHome(init, allocator);
    const graph = try store_locks.acquireGraph(init.io, allocator, home, .shared);
    defer graph.close(init.io);
    return resolveManagedBunForTargetUnderGraph(init, allocator, version, target);
}

pub fn resolveManagedBunForTargetUnderGraph(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    version: []const u8,
    target: ElectrobunTarget,
) !LeasedResolution {
    if (target.isNative()) return resolveManagedOnlyVersionUnderGraph(init, allocator, .bun, version);
    try validateVersion(.bun, version);
    const home = try release_store.hutchHome(init, allocator);
    const platform = try target.platformKey();
    const root = try std.fs.path.join(allocator, &.{ home, "toolchains", "bun", version, bunCachePlatform(platform) });
    const binary = try installedBinaryPath(allocator, root, .bun);
    if (try installedTargetBunState(init.io, allocator, root, version, target) == .valid) {
        return leaseManagedResolutionUnderGraph(init.io, allocator, home, .{
            .binary = binary,
            .root = root,
            .version = version,
            .system = false,
        });
    }
    const parent = std.fs.path.dirname(root) orelse return error.InvalidToolchainInstallPath;
    try std.Io.Dir.cwd().createDirPath(init.io, parent);
    const lock_path = try std.mem.concat(allocator, u8, &.{ root, ".lock" });
    const lock = try release_store.acquirePersistentFileLock(init.io, lock_path);
    var lock_open = true;
    defer if (lock_open) lock.close(init.io);

    const state = try installedTargetBunState(init.io, allocator, root, version, target);
    if (state != .valid) {
        if (environmentFlagEnabled(init.environ_map, "DASH_RELEASE_OFFLINE")) return offlineError(state);
        const filename = try bunArchiveNameFor(allocator, builtin.os.tag, target.arch);
        const base = try std.fmt.allocPrint(allocator, "https://github.com/oven-sh/bun/releases/download/bun-v{s}", .{version});
        const checksums = try release_store.fetchBytes(init, allocator, try std.mem.concat(allocator, u8, &.{ base, "/SHASUMS256.txt" }), 1024 * 1024);
        defer allocator.free(checksums);
        const digest = try bunArchiveChecksum(checksums, filename);
        std.debug.print("hutch: downloading bundled Bun {s} for {s}\n", .{ version, platform });
        const archive = try release_store.fetchBytes(init, allocator, try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, filename }), max_archive_bytes);
        defer allocator.free(archive);
        if (!release_store.sha256Matches(archive, digest)) return error.ToolchainArchiveChecksumMismatch;
        try installTargetBun(init, allocator, home, root, version, target, filename, archive, digest);
    }
    lock.close(init.io);
    lock_open = false;
    return leaseManagedResolutionUnderGraph(init.io, allocator, home, .{
        .binary = binary,
        .root = root,
        .version = version,
        .system = false,
    });
}

const target_bun_marker = ".hutch-bun-target.json";
const TargetBunMetadata = struct {
    schemaVersion: u8 = 1,
    version: []const u8,
    platform: []const u8,
    archiveSha256: []const u8,
    binarySha256: []const u8,
};

fn bunArchiveChecksum(checksums: []const u8, filename: []const u8) ![]const u8 {
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, checksums, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const digest = fields.next() orelse continue;
        const name = fields.next() orelse continue;
        const actual_name = if (std.mem.startsWith(u8, name, "*")) name[1..] else name;
        if (!std.mem.eql(u8, actual_name, filename)) continue;
        if (fields.next() != null or found != null or !validSha256(digest)) return error.InvalidBunChecksumManifest;
        found = digest;
    }
    return found orelse error.BunArchiveChecksumMissing;
}

fn validSha256(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

fn installedTargetBunState(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    version: []const u8,
    target: ElectrobunTarget,
) !InstalledState {
    if (!pathExists(io, root)) return .missing;
    const marker_path = try std.fs.path.join(allocator, &.{ root, target_bun_marker });
    const metadata_bytes = std.Io.Dir.cwd().readFileAlloc(io, marker_path, allocator, .limited(4096)) catch return .damaged;
    defer allocator.free(metadata_bytes);
    const parsed = std.json.parseFromSlice(TargetBunMetadata, allocator, metadata_bytes, .{ .duplicate_field_behavior = .@"error" }) catch return .damaged;
    defer parsed.deinit();
    const metadata = parsed.value;
    if (metadata.schemaVersion != 1 or !std.mem.eql(u8, metadata.version, version) or
        !std.mem.eql(u8, metadata.platform, try target.platformKey()) or
        !validSha256(metadata.archiveSha256) or !validSha256(metadata.binarySha256)) return .damaged;
    const version_path = try std.fs.path.join(allocator, &.{ root, ".hutch-toolchain" });
    const installed_version = std.Io.Dir.cwd().readFileAlloc(io, version_path, allocator, .limited(256)) catch return .damaged;
    defer allocator.free(installed_version);
    if (!std.mem.eql(u8, std.mem.trim(u8, installed_version, " \t\r\n"), version)) return .damaged;
    const binary = try installedBinaryPath(allocator, root, .bun);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, binary, allocator, .limited(max_archive_bytes)) catch return .damaged;
    defer allocator.free(bytes);
    if (!binaryMatchesTarget(bytes, builtin.os.tag, target.arch) or
        !release_store.sha256Matches(bytes, metadata.binarySha256)) return .damaged;
    return .valid;
}

fn installTargetBun(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    home: []const u8,
    root: []const u8,
    version: []const u8,
    target: ElectrobunTarget,
    filename: []const u8,
    archive: []const u8,
    archive_sha256: []const u8,
) !void {
    const extraction = try std.mem.concat(allocator, u8, &.{ root, ".extract-tmp" });
    const archive_path = try temporaryArchivePath(init.io, allocator, home, filename);
    try prepareExtraction(init.io, .cwd(), extraction);
    defer std.Io.Dir.cwd().deleteTree(init.io, extraction) catch {};
    defer std.Io.Dir.cwd().deleteFile(init.io, archive_path) catch {};
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = archive_path, .data = archive });
    try extractArchive(init, allocator, archive_path, extraction);
    const extracted_root = try extractedRoot(init.io, allocator, extraction);
    const binary = try installedBinaryPath(allocator, extracted_root, .bun);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, binary, allocator, .limited(max_archive_bytes));
    defer allocator.free(bytes);
    if (!binaryMatchesTarget(bytes, builtin.os.tag, target.arch)) return error.BunTargetArchitectureMismatch;
    if (builtin.os.tag != .windows) try makeExecutable(init.io, binary);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const binary_sha256 = std.fmt.bytesToHex(digest, .lower);
    const metadata = try std.json.Stringify.valueAlloc(allocator, TargetBunMetadata{
        .version = version,
        .platform = try target.platformKey(),
        .archiveSha256 = archive_sha256,
        .binarySha256 = &binary_sha256,
    }, .{});
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try std.fs.path.join(allocator, &.{ extracted_root, target_bun_marker }), .data = metadata });
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try std.fs.path.join(allocator, &.{ extracted_root, ".hutch-toolchain" }), .data = version });
    std.Io.Dir.cwd().deleteTree(init.io, root) catch {};
    try renameWithWindowsRetries(init.io, std.Io.Dir.cwd(), extracted_root, std.Io.Dir.cwd(), root);
}

fn binaryMatchesTarget(bytes: []const u8, os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) bool {
    if (arch != .aarch64 and arch != .x86_64) return false;
    return switch (os) {
        .macos => bytes.len >= 32 and std.mem.eql(u8, bytes[0..4], &.{ 0xcf, 0xfa, 0xed, 0xfe }) and
            std.mem.readInt(u32, bytes[4..8], .little) == @as(u32, if (arch == .aarch64) 0x0100000c else 0x01000007),
        .linux => bytes.len >= 64 and std.mem.eql(u8, bytes[0..4], "\x7fELF") and bytes[4] == 2 and bytes[5] == 1 and
            std.mem.readInt(u16, bytes[18..20], .little) == @as(u16, if (arch == .aarch64) 183 else 62),
        .windows => blk: {
            if (bytes.len < 64 or !std.mem.eql(u8, bytes[0..2], "MZ")) break :blk false;
            const offset: usize = std.mem.readInt(u32, bytes[60..64], .little);
            if (offset > bytes.len - 6 or !std.mem.eql(u8, bytes[offset..][0..4], "PE\x00\x00")) break :blk false;
            break :blk std.mem.readInt(u16, bytes[offset + 4 ..][0..2], .little) == @as(u16, if (arch == .aarch64) 0xaa64 else 0x8664);
        },
        else => false,
    };
}

fn systemResolution(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    kind: Kind,
    version: []const u8,
) !?Resolution {
    // Covered Zig versions must carry our native TLS revocation policy. Use a
    // private managed install rather than changing an unrelated PATH compiler.
    if (kind == .zig and zig_tls_patch.appliesTo(version)) return null;
    const executable_matches = try systemExecutableMatchesVersion(
        init.io,
        allocator,
        kind.systemExecutable(),
        kind,
        version,
    );
    const system_cargo_matches = kind != .rust or
        try cargoMatchesVersion(init.io, allocator, "cargo", version);
    if (executable_matches and system_cargo_matches) {
        return Resolution{
            .binary = kind.systemExecutable(),
            .root = null,
            .version = version,
            .system = true,
        };
    }
    return null;
}

fn resolveManagedVersionUnderGraph(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    home: []const u8,
    kind: Kind,
    version: []const u8,
) !LeasedResolution {
    const root = try toolchainRoot(allocator, home, kind, version);
    const binary = try installedBinaryPath(allocator, root, kind);
    const initial_state = try installedToolchainState(
        init.io,
        allocator,
        root,
        binary,
        kind,
        version,
    );
    if (initial_state == .valid) {
        if (kind == .zig and zig_tls_patch.appliesTo(version)) {
            const lock_path = try std.mem.concat(allocator, u8, &.{ root, ".lock" });
            const lock = try release_store.acquirePersistentFileLock(init.io, lock_path);
            defer lock.close(init.io);
            try zig_tls_patch.apply(init.io, allocator, root);
        }
        return leaseManagedResolutionUnderGraph(init.io, allocator, home, .{
            .binary = binary,
            .root = root,
            .version = version,
            .system = false,
        });
    }

    return resolveAfterInstalledMiss(init, allocator, home, root, binary, kind, version);
}

fn resolveAfterInstalledMiss(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    home: []const u8,
    root: []const u8,
    binary: []const u8,
    kind: Kind,
    version: []const u8,
) !LeasedResolution {
    const parent = std.fs.path.dirname(root) orelse return error.InvalidToolchainInstallPath;
    try std.Io.Dir.cwd().createDirPath(init.io, parent);
    const lock_path = try std.mem.concat(allocator, u8, &.{ root, ".lock" });
    const lock = try release_store.acquirePersistentFileLock(init.io, lock_path);
    var lock_open = true;
    defer if (lock_open) lock.close(init.io);

    const locked_state = try installedToolchainState(init.io, allocator, root, binary, kind, version);
    if (locked_state == .valid) {
        if (kind == .zig and zig_tls_patch.appliesTo(version))
            try zig_tls_patch.apply(init.io, allocator, root);
        lock.close(init.io);
        lock_open = false;
        return leaseManagedResolutionUnderGraph(init.io, allocator, home, .{
            .binary = binary,
            .root = root,
            .version = version,
            .system = false,
        });
    }
    if (environmentFlagEnabled(init.environ_map, "DASH_RELEASE_OFFLINE")) {
        return offlineError(locked_state);
    }
    switch (locked_state) {
        .valid => unreachable,
        .missing => {},
        .damaged => std.Io.Dir.cwd().deleteTree(init.io, root) catch {},
    }

    const archive = try archiveFor(allocator, kind, version, .{
        .rust_compression = if (builtin.os.tag == .windows and kind == .rust)
            try windowsRustCompression(init, allocator)
        else
            .xz,
    });
    std.debug.print(
        "hutch: downloading {s} {s} toolchain for {s}\n",
        .{ kind.name(), version, try platformKey() },
    );
    try install(init, allocator, home, root, kind, version, archive);

    const installed_binary = try installedBinaryPath(allocator, root, kind);
    if (!try executableMatchesVersion(init.io, allocator, installed_binary, kind, version)) {
        return error.ToolchainVersionMismatch;
    }
    const resolution: Resolution = .{
        .binary = installed_binary,
        .root = root,
        .version = version,
        .system = false,
    };
    lock.close(init.io);
    lock_open = false;
    return leaseManagedResolutionUnderGraph(init.io, allocator, home, resolution);
}

fn leaseManagedResolutionUnderGraph(
    io: std.Io,
    allocator: std.mem.Allocator,
    home: []const u8,
    resolution: Resolution,
) !LeasedResolution {
    const root = resolution.root orelse return error.ManagedToolchainRootMissing;
    return .{
        .resolution = resolution,
        .lease = try store_locks.acquireObjectLease(io, allocator, home, root),
    };
}

fn install(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    home: []const u8,
    root: []const u8,
    kind: Kind,
    version: []const u8,
    archive: Archive,
) !void {
    const extraction = try std.mem.concat(allocator, u8, &.{ root, ".extract-tmp" });
    const temporary = try std.mem.concat(allocator, u8, &.{ root, ".install-tmp" });
    const archive_path = try temporaryArchivePath(init.io, allocator, home, archive.filename);
    // The gzip Rust distribution can exceed 400 MiB. Stream directly into the
    // same disposable archive used by the native zip reader and tar.
    try release_store.fetchToFile(init, allocator, archive.url, max_archive_bytes, archive_path);
    defer std.Io.Dir.cwd().deleteFile(init.io, archive_path) catch {};
    try prepareExtraction(init.io, .cwd(), extraction);
    defer std.Io.Dir.cwd().deleteTree(init.io, extraction) catch {};
    try std.Io.Dir.cwd().deleteTree(init.io, temporary);
    defer std.Io.Dir.cwd().deleteTree(init.io, temporary) catch {};

    try extractArchive(init, allocator, archive_path, extraction);

    const extracted_root = try extractedRoot(init.io, allocator, extraction);
    if (kind == .rust) {
        try installRustDistribution(init, allocator, extracted_root, temporary);
    } else {
        try renameWithWindowsRetries(init.io, std.Io.Dir.cwd(), extracted_root, std.Io.Dir.cwd(), temporary);
    }

    try publishInstalledToolchain(init.io, allocator, root, temporary, kind, version);
}

// On Windows, freshly-written toolchain files (extracted `.zip` / `.tar.xz`
// contents) are often still held by antivirus / SmartScreen scanners when
// hutch publishes the install directory. MoveFileEx then returns AccessDenied
// or SharingViolation. Retry with backoff until the scanner releases the
// handle; ~15s worst case, dominated by tail 1s attempts.
fn renameWithWindowsRetries(
    io: std.Io,
    old_dir: std.Io.Dir,
    old_sub_path: []const u8,
    new_dir: std.Io.Dir,
    new_sub_path: []const u8,
) std.Io.Dir.RenameError!void {
    if (comptime builtin.os.tag != .windows) {
        return old_dir.rename(old_sub_path, new_dir, new_sub_path, io);
    }
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        old_dir.rename(old_sub_path, new_dir, new_sub_path, io) catch |err| switch (err) {
            error.AccessDenied,
            error.PermissionDenied,
            error.FileBusy,
            error.AntivirusInterference,
            => {
                if (attempt >= 25) return err;
                const delay_ms: i64 = @min(@as(i64, 50) * @as(i64, @intCast(attempt + 1)), 1000);
                std.Io.sleep(io, .fromMilliseconds(delay_ms), .awake) catch {};
                continue;
            },
            else => return err,
        };
        return;
    }
}

fn temporaryArchivePath(
    io: std.Io,
    allocator: std.mem.Allocator,
    home: []const u8,
    archive_filename: []const u8,
) ![]const u8 {
    var random: [12]u8 = undefined;
    io.random(&random);
    const suffix = std.fmt.bytesToHex(random, .lower);
    const temporary_root = try std.fs.path.join(allocator, &.{ home, "state", "tmp" });
    try std.Io.Dir.cwd().createDirPath(io, temporary_root);
    // The archive filename stays last so extension-based extraction
    // detection (".zip.tmp") sees the real archive format.
    return std.fs.path.join(allocator, &.{
        temporary_root,
        try std.fmt.allocPrint(allocator, "toolchain-{s}-{s}.tmp", .{ &suffix, archive_filename }),
    });
}

fn publishInstalledToolchain(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    temporary: []const u8,
    kind: Kind,
    version: []const u8,
) !void {
    const installed_binary = try installedBinaryPath(allocator, temporary, kind);
    if (!pathExists(io, installed_binary)) return error.ToolchainExecutableMissing;
    if (builtin.os.tag != .windows) try makeExecutable(io, installed_binary);
    if (!try executableMatchesVersion(io, allocator, installed_binary, kind, version)) {
        return error.ToolchainVersionMismatch;
    }
    if (kind == .rust) {
        const cargo_binary = try rustCargoBinary(allocator, .{
            .binary = installed_binary,
            .root = temporary,
            .version = version,
            .system = false,
        });
        if (!pathExists(io, cargo_binary)) return error.ToolchainExecutableMissing;
        if (builtin.os.tag != .windows) try makeExecutable(io, cargo_binary);
        if (!try cargoMatchesVersion(io, allocator, cargo_binary, version)) {
            return error.ToolchainVersionMismatch;
        }
    }

    const marker = try std.fs.path.join(allocator, &.{ temporary, ".hutch-toolchain" });
    if (kind == .zig and zig_tls_patch.appliesTo(version))
        try zig_tls_patch.apply(io, allocator, temporary);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker, .data = version });
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try renameWithWindowsRetries(io, std.Io.Dir.cwd(), temporary, std.Io.Dir.cwd(), root);
}

// Both installers hold the per-toolchain lock. An interrupted install may
// leave a partial archive tree, which must never be merged into a new one.
fn prepareExtraction(io: std.Io, parent: std.Io.Dir, name: []const u8) !void {
    try parent.deleteTree(io, name);
    try parent.createDir(io, name, .default_dir);
}

fn extractArchive(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    archive_path: []const u8,
    destination: []const u8,
) !void {
    // Zip extraction is native: Expand-Archive refuses non-.zip filenames and
    // minimal Linux hosts lack unzip, so neither is an acceptable dependency.
    if (std.mem.endsWith(u8, archive_path, ".zip.tmp")) {
        return extractZipArchive(init.io, archive_path, destination);
    }
    const tar_argv0 = try systemTarBinary(init.environ_map, allocator);
    try runCommand(init, allocator, &.{ tar_argv0, "-xf", archive_path, "-C", destination });
}

// On Windows, MSYS/Git-Bash's `tar` misreads drive-letter paths like `C:\...`
// as `HOST:PATH` and fails with "Cannot connect to C: resolve failed". The
// system tar (bsdtar in %SystemRoot%\System32\tar.exe on Windows 10 1803+)
// handles Windows paths natively, so hutch invokes it by absolute path
// instead of relying on PATH. Shared with electrobun.zig so bundle-time tar
// invocations get the same fix.
pub fn systemTarBinary(environ_map: *const std.process.Environ.Map, allocator: std.mem.Allocator) ![]const u8 {
    if (comptime builtin.os.tag != .windows) return "tar";
    const system_root = environ_map.get("SystemRoot") orelse "C:\\Windows";
    return std.fs.path.join(allocator, &.{ system_root, "System32", "tar.exe" });
}

fn extractZipArchive(io: std.Io, archive_path: []const u8, destination: []const u8) !void {
    var destination_dir = try std.Io.Dir.cwd().openDir(io, destination, .{});
    defer destination_dir.close(io);
    var archive = try std.Io.Dir.cwd().openFile(io, archive_path, .{});
    defer archive.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var reader = archive.reader(io, &buffer);
    try std.zip.extract(destination_dir, &reader, .{});
}

fn installRustDistribution(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    source: []const u8,
    destination: []const u8,
) !void {
    if (builtin.os.tag != .windows) {
        try std.Io.Dir.cwd().createDirPath(init.io, destination);
        const installer = try std.fs.path.join(allocator, &.{ source, "install.sh" });
        if (!pathExists(init.io, installer)) return error.RustInstallerMissing;
        const prefix = try std.fmt.allocPrint(allocator, "--prefix={s}", .{destination});
        try runCommand(init, allocator, &.{ "sh", installer, prefix, "--disable-ldconfig" });
        return;
    }

    try stageWindowsRust(init.io, allocator, .cwd(), source, destination);
}

// Extraction and installation are disposable siblings on the same volume.
// Move entire subtrees (especially rust-docs) and merge only shared directories.
// The caller validates rustc and Cargo before publishing the staging directory.
fn stageWindowsRust(
    io: std.Io,
    allocator: std.mem.Allocator,
    parent: std.Io.Dir,
    source: []const u8,
    destination: []const u8,
) !void {
    const distribution = try parent.openDir(io, source, .{ .follow_symlinks = false });
    defer distribution.close(io);
    const no_follow: std.Io.Dir.StatFileOptions = .{ .follow_symlinks = false };
    if ((try distribution.statFile(io, "components", no_follow)).kind != .file) return error.InvalidRustComponent;
    const list = try distribution.readFileAlloc(io, "components", allocator, .limited(64 * 1024));
    defer allocator.free(list);

    // Only names from the components file may select a directory. Check the
    // whole list before consuming any of the extracted payloads.
    var components: std.ArrayList([]const u8) = .empty;
    defer components.deinit(allocator);
    var lines = std.mem.tokenizeAny(u8, list, "\r\n");
    while (lines.next()) |name| {
        if (!std.ascii.isAlphanumeric(name[0]) or name[name.len - 1] == '.') return error.InvalidRustComponent;
        for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return error.InvalidRustComponent;
        }
        for (components.items) |previous| {
            if (std.ascii.eqlIgnoreCase(name, previous)) return error.InvalidRustComponent;
        }
        if ((try distribution.statFile(io, name, no_follow)).kind != .directory) return error.InvalidRustComponent;
        try components.append(allocator, name);
    }
    if (components.items.len == 0) return error.InvalidRustComponent;

    // A failed cleanup of an earlier staging directory must not mix releases.
    try parent.createDir(io, destination, .default_dir);
    errdefer parent.deleteTree(io, destination) catch {};
    const stage = try parent.openDir(io, destination, .{ .follow_symlinks = false });
    defer stage.close(io);
    for (components.items) |name| {
        const component = try distribution.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
        defer component.close(io);
        try mergeRustDirectory(io, allocator, component, stage, true);
    }
}

fn mergeRustDirectory(
    io: std.Io,
    allocator: std.mem.Allocator,
    source: std.Io.Dir,
    destination: std.Io.Dir,
    component_root: bool,
) !void {
    // Renaming while iterating can skip entries. Keep only the current level's
    // names, independent of the number of files in a moved subtree.
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var entries: std.ArrayList(std.Io.Dir.Entry) = .empty;
    var iterator = source.iterate();
    while (try iterator.next(io)) |entry| {
        if (component_root and std.ascii.eqlIgnoreCase(entry.name, "manifest.in")) continue;
        if (entry.kind != .file and entry.kind != .directory) return error.InvalidRustComponentEntry;
        var saved = entry;
        saved.name = try arena.dupe(u8, entry.name);
        try entries.append(arena, saved);
    }
    for (entries.items) |entry| {
        const name = entry.name;
        const existing = destination.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (existing) |stat| {
            if (stat.kind != entry.kind) return error.RustComponentConflict;
            if (entry.kind == .directory) {
                const src = try source.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
                defer src.close(io);
                const dst = try destination.openDir(io, name, .{ .follow_symlinks = false });
                defer dst.close(io);
                try mergeRustDirectory(io, allocator, src, dst, false);
                continue;
            }
        }
        // As with the Rust installer, later components replace earlier files.
        try renameWithWindowsRetries(io, source, name, destination, name);
    }
}

fn extractedRoot(io: std.Io, allocator: std.mem.Allocator, extraction: []const u8) ![]const u8 {
    var directory = try std.Io.Dir.cwd().openDir(io, extraction, .{ .iterate = true });
    defer directory.close(io);
    var iterator = directory.iterate();
    var only_directory: ?[]const u8 = null;
    var count: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".DS_Store")) continue;
        count += 1;
        if (entry.kind == .directory and only_directory == null) {
            only_directory = try allocator.dupe(u8, entry.name);
        } else {
            only_directory = null;
        }
    }
    if (count == 0) return error.EmptyToolchainArchive;
    if (count == 1 and only_directory != null) {
        return std.fs.path.join(allocator, &.{ extraction, only_directory.? });
    }
    return extraction;
}

const RustCompression = enum { xz, gz };

// Some Windows builds of bsdtar delegate XZ to a separate process. A Git
// for Windows xz.exe on PATH can deadlock that pipe before the first file.
// Keep the smaller distribution where tar advertises its own XZ decoder.
fn rustCompressionForTar(version: []const u8) RustCompression {
    var words = std.mem.tokenizeAny(u8, version, " \t\r\n");
    while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, "liblzma/") and word.len > "liblzma/".len) return .xz;
    }
    return .gz;
}

fn windowsRustCompression(init: std.process.Init, allocator: std.mem.Allocator) !RustCompression {
    const tar = try systemTarBinary(init.environ_map, allocator);
    defer allocator.free(tar);
    return probeRustCompression(init.io, allocator, tar);
}

fn probeRustCompression(io: std.Io, allocator: std.mem.Allocator, tar: []const u8) !RustCompression {
    const result = try std.process.run(allocator, io, .{
        .argv = &.{ tar, "--version" },
        .create_no_window = true,
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (termExitCode(result.term) != 0) return .gz;
    return rustCompressionForTar(result.stdout);
}

fn archiveFor(allocator: std.mem.Allocator, kind: Kind, version: []const u8, options: struct {
    rust_compression: RustCompression = .xz,
}) !Archive {
    const filename = switch (kind) {
        .zig => try zigArchiveName(allocator, version),
        .rust => try std.fmt.allocPrint(
            allocator,
            "rust-{s}-{s}.tar.{s}",
            .{ version, rustHostTriple(), @tagName(options.rust_compression) },
        ),
        .go => try std.fmt.allocPrint(
            allocator,
            "go{s}.{s}-{s}.{s}",
            .{
                version,
                if (builtin.os.tag == .macos) "darwin" else if (builtin.os.tag == .windows) "windows" else "linux",
                if (builtin.cpu.arch == .aarch64) "arm64" else "amd64",
                if (builtin.os.tag == .windows) "zip" else "tar.gz",
            },
        ),
        .odin => try odinArchiveName(allocator, version, builtin.os.tag, builtin.cpu.arch),
        .bun => try bunArchiveName(allocator),
    };
    const url = switch (kind) {
        .zig => try std.fmt.allocPrint(allocator, "https://ziglang.org/download/{s}/{s}", .{ version, filename }),
        .rust => try std.fmt.allocPrint(allocator, "https://static.rust-lang.org/dist/{s}", .{filename}),
        .go => try std.fmt.allocPrint(allocator, "https://go.dev/dl/{s}", .{filename}),
        .odin => try std.fmt.allocPrint(
            allocator,
            "https://github.com/odin-lang/Odin/releases/download/{s}/{s}",
            .{ version, filename },
        ),
        .bun => try std.fmt.allocPrint(
            allocator,
            "https://github.com/oven-sh/bun/releases/download/bun-v{s}/{s}",
            .{ version, filename },
        ),
    };
    return .{ .url = url, .filename = filename };
}

fn bunArchiveName(allocator: std.mem.Allocator) ![]const u8 {
    return bunArchiveNameFor(allocator, builtin.os.tag, builtin.cpu.arch);
}

pub const linux_x64_bun_cache = "linux-x64-baseline";

// A managed Bun can be packaged for a different machine with the same
// architecture. Never reuse an older Linux cache containing an AVX2 binary.
fn bunCachePlatform(platform: []const u8) []const u8 {
    return if (std.mem.eql(u8, platform, "linux-x64")) linux_x64_bun_cache else platform;
}

fn bunArchiveNameFor(allocator: std.mem.Allocator, target_os: std.Target.Os.Tag, target_arch: std.Target.Cpu.Arch) ![]const u8 {
    const os = switch (target_os) {
        .macos => "darwin",
        .linux => "linux",
        .windows => "windows",
        else => return error.UnsupportedToolchainPlatform,
    };
    const arch = switch (target_arch) {
        .aarch64 => "aarch64",
        .x86_64 => if (target_os == .macos) "x64" else "x64-baseline",
        else => return error.UnsupportedToolchainPlatform,
    };
    return std.fmt.allocPrint(allocator, "bun-{s}-{s}.zip", .{ os, arch });
}

fn zigArchiveName(allocator: std.mem.Allocator, version: []const u8) ![]const u8 {
    const os = switch (builtin.os.tag) {
        .macos => "macos",
        .linux => "linux",
        .windows => "windows",
        else => return error.UnsupportedToolchainPlatform,
    };
    const arch = zigHostArch(version, builtin.os.tag, builtin.cpu.arch);
    const ext = if (builtin.os.tag == .windows) "zip" else "tar.xz";
    // ziglang.org flipped archive naming from zig-<os>-<arch>-<version> to
    // zig-<arch>-<os>-<version> starting with 0.14.1 (verified: 0.14.0 only
    // serves the old form, 0.14.1 only the new form). Older electrobun
    // packages still pin 0.13.0, so both forms must resolve.
    if (zigLegacyArchiveNaming(version)) {
        return std.fmt.allocPrint(allocator, "zig-{s}-{s}-{s}.{s}", .{ os, arch, version, ext });
    }
    return std.fmt.allocPrint(allocator, "zig-{s}-{s}-{s}.{s}", .{ arch, os, version, ext });
}

fn zigLegacyArchiveNaming(version: []const u8) bool {
    const parsed = std.SemanticVersion.parse(version) catch return false;
    const flip = std.SemanticVersion{ .major = 0, .minor = 14, .patch = 1 };
    return parsed.order(flip) == .lt;
}

fn zigHostArch(version: []const u8, os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) []const u8 {
    if (arch != .aarch64) return "x86_64";
    if (os != .windows) return "aarch64";
    // Native Windows ARM64 compiler distributions are available from 0.17.
    // Keep older project/editor pins on their existing x64 distribution.
    const parsed = std.SemanticVersion.parse(version) catch return "x86_64";
    const first_native = std.SemanticVersion{ .major = 0, .minor = 17, .patch = 0 };
    return if (parsed.order(first_native) == .lt) "x86_64" else "aarch64";
}

fn odinArchiveName(allocator: std.mem.Allocator, version: []const u8, host_os: std.Target.Os.Tag, host_arch: std.Target.Cpu.Arch) ![]const u8 {
    if (host_os == .windows and host_arch == .aarch64) return error.OdinWindowsArm64Unsupported;
    // The holiday release changes only the filename. Keep the exact tag in
    // both the download URL and the installed toolchain's cache key.
    const christmas = std.mem.eql(u8, version, "dev-2026-12a");
    if (christmas and host_os == .macos and host_arch == .x86_64) return error.OdinReleaseWithoutIntelMac;
    const os = switch (host_os) {
        .macos => "macos",
        .linux => "linux",
        .windows => "windows",
        else => return error.UnsupportedToolchainPlatform,
    };
    const arch = if (host_arch == .aarch64) "arm64" else "amd64";
    return std.fmt.allocPrint(
        allocator,
        "odin-{s}-{s}-{s}{s}.{s}",
        .{ os, arch, version, if (christmas) "-christmas" else "", if (host_os == .windows) "zip" else "tar.gz" },
    );
}

fn rustHostTriple() []const u8 {
    return switch (builtin.os.tag) {
        .macos => if (builtin.cpu.arch == .aarch64) "aarch64-apple-darwin" else "x86_64-apple-darwin",
        .linux => if (builtin.cpu.arch == .aarch64) "aarch64-unknown-linux-gnu" else "x86_64-unknown-linux-gnu",
        .windows => if (builtin.cpu.arch == .aarch64) "aarch64-pc-windows-msvc" else "x86_64-pc-windows-msvc",
        else => "unsupported",
    };
}

fn installedBinaryPath(allocator: std.mem.Allocator, root: []const u8, kind: Kind) ![]const u8 {
    return switch (kind) {
        .rust, .go => std.fs.path.join(allocator, &.{ root, "bin", kind.executableName() }),
        .zig, .odin, .bun => std.fs.path.join(allocator, &.{ root, kind.executableName() }),
    };
}

const InstalledState = enum {
    missing,
    damaged,
    valid,
};

fn installedToolchainState(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    binary: []const u8,
    kind: Kind,
    version: []const u8,
) !InstalledState {
    if (!pathExists(io, root)) return .missing;
    if (!pathExists(io, binary)) return .damaged;
    if (kind == .rust) {
        const cargo_binary = try rustCargoBinary(allocator, .{
            .binary = binary,
            .root = root,
            .version = version,
            .system = false,
        });
        if (!pathExists(io, cargo_binary)) return .damaged;
        if (!try cargoMatchesVersion(io, allocator, cargo_binary, version)) return .damaged;
    }
    const marker = try std.fs.path.join(allocator, &.{ root, ".hutch-toolchain" });
    const value = std.Io.Dir.cwd().readFileAlloc(
        io,
        marker,
        allocator,
        .limited(256),
    ) catch return .damaged;
    if (!std.mem.eql(u8, std.mem.trim(u8, value, " \t\r\n"), version)) return .damaged;
    if (!try executableMatchesVersion(io, allocator, binary, kind, version)) return .damaged;
    return .valid;
}

fn offlineError(state: InstalledState) anyerror {
    return switch (state) {
        .missing => error.ToolchainNotInstalledOffline,
        .damaged => error.ToolchainDamagedOffline,
        .valid => unreachable,
    };
}

fn cargoMatchesVersion(
    io: std.Io,
    allocator: std.mem.Allocator,
    executable: []const u8,
    version: []const u8,
) !bool {
    const result = std.process.run(allocator, io, .{
        .argv = &.{ executable, "--version" },
        .create_no_window = true,
    }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (termExitCode(result.term) != 0) return false;
    const output = std.mem.trim(u8, result.stdout, " \t\r\n");
    return std.mem.startsWith(
        u8,
        output,
        try std.fmt.allocPrint(allocator, "cargo {s} ", .{version}),
    );
}

fn executableMatchesVersion(
    io: std.Io,
    allocator: std.mem.Allocator,
    executable: []const u8,
    kind: Kind,
    version: []const u8,
) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, executable);
    try argv.appendSlice(allocator, kind.versionArgs());
    const result = std.process.run(allocator, io, .{
        .argv = argv.items,
        .create_no_window = true,
    }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (termExitCode(result.term) != 0) return false;
    const output = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (kind == .zig and builtin.os.tag == .windows and builtin.cpu.arch == .aarch64 and
        std.mem.eql(u8, zigHostArch(version, .windows, .aarch64), "aarch64"))
    {
        if (!std.mem.eql(u8, output, version)) return false;
        // Validate both PATH compilers and previously cached x64 installs.
        // Version alone cannot distinguish the two official distributions.
        const info = std.process.run(allocator, io, .{
            .argv = &.{ executable, "env" },
            .create_no_window = true,
        }) catch return false;
        defer allocator.free(info.stdout);
        defer allocator.free(info.stderr);
        if (termExitCode(info.term) != 0) return false;
        return zigEnvIsNativeWindowsArm64(info.stdout);
    }
    return switch (kind) {
        .zig, .bun => std.mem.eql(u8, output, version),
        .rust => std.mem.startsWith(u8, output, try std.fmt.allocPrint(allocator, "rustc {s} ", .{version})),
        .go => std.mem.startsWith(u8, output, try std.fmt.allocPrint(allocator, "go version go{s} ", .{version})),
        .odin => blk: {
            var prefix = version;
            if (prefix.len > 0 and std.ascii.isAlphabetic(prefix[prefix.len - 1])) {
                prefix = prefix[0 .. prefix.len - 1];
            }
            break :blk std.mem.indexOf(u8, output, prefix) != null;
        },
    };
}

fn zigEnvIsNativeWindowsArm64(output: []const u8) bool {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, ".target = ")) {
            return std.mem.startsWith(u8, trimmed, ".target = \"aarch64-windows.");
        }
    }
    return false;
}

fn systemExecutableMatchesVersion(
    io: std.Io,
    allocator: std.mem.Allocator,
    executable: []const u8,
    kind: Kind,
    version: []const u8,
) !bool {
    // Odin's `version` output identifies only the dated build month plus a
    // source revision, not the exact immutable release tag suffix (`a`, `b`,
    // ...). A same-month system binary therefore cannot prove it satisfies a
    // `dev-YYYY-MM[a-z]?` pin. Exact dated pins always use the URL-keyed install;
    // executable output remains an archive sanity check there.
    if (kind == .odin and std.mem.startsWith(u8, version, "dev-")) return false;
    return executableMatchesVersion(io, allocator, executable, kind, version);
}

fn runCommand(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    argv: []const []const u8,
) !void {
    const result = try std.process.run(allocator, init.io, .{
        .argv = argv,
        .create_no_window = true,
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (termExitCode(result.term) != 0) {
        if (result.stdout.len > 0) std.debug.print("{s}", .{result.stdout});
        if (result.stderr.len > 0) std.debug.print("{s}", .{result.stderr});
        return error.ToolchainCommandFailed;
    }
}

fn termExitCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| @truncate(code),
        else => 1,
    };
}

fn makeExecutable(io: std.Io, path: []const u8) !void {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    try file.setPermissions(io, .executable_file);
}

pub fn validateVersion(kind: Kind, version: []const u8) !void {
    if (version.len == 0 or version.len > 128 or
        std.mem.eql(u8, version, ".") or std.mem.eql(u8, version, ".."))
    {
        return error.InvalidToolchainVersion;
    }
    for (version) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-' and byte != '+') {
            return error.InvalidToolchainVersion;
        }
    }
    if (kind == .odin) {
        try validateExactOdinVersion(version);
    } else {
        _ = std.SemanticVersion.parse(version) catch return error.InvalidToolchainVersion;
    }
}

fn validateExactOdinVersion(version: []const u8) !void {
    if (std.SemanticVersion.parse(version)) |_| return else |_| {}
    if (version.len != 11 and version.len != 12) return error.InvalidToolchainVersion;
    if (!std.mem.startsWith(u8, version, "dev-") or version[8] != '-') return error.InvalidToolchainVersion;
    for (version[4..8]) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidToolchainVersion;
    for (version[9..11]) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidToolchainVersion;
    const month = std.fmt.parseInt(u8, version[9..11], 10) catch return error.InvalidToolchainVersion;
    if (month < 1 or month > 12) return error.InvalidToolchainVersion;
    if (version.len == 12 and !std.ascii.isLower(version[11])) return error.InvalidToolchainVersion;
}

fn toolchainRoot(
    allocator: std.mem.Allocator,
    home: []const u8,
    kind: Kind,
    version: []const u8,
) ![]const u8 {
    try validateVersion(kind, version);
    return std.fs.path.join(allocator, &.{
        home,
        "toolchains",
        kind.name(),
        version,
        if (kind == .bun) bunCachePlatform(try platformKey()) else try platformKey(),
    });
}

fn platformKey() ![]const u8 {
    return switch (builtin.os.tag) {
        .macos => if (builtin.cpu.arch == .aarch64) "macos-arm64" else "macos-x64",
        .linux => if (builtin.cpu.arch == .aarch64) "linux-arm64" else "linux-x64",
        .windows => if (builtin.cpu.arch == .aarch64) "windows-arm64" else "windows-x64",
        else => error.UnsupportedToolchainPlatform,
    };
}

fn pathExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn environmentFlagEnabled(environment: *const std.process.Environ.Map, name: []const u8) bool {
    const value = environment.get(name) orelse return false;
    return std.mem.eql(u8, value, "1") or
        std.ascii.eqlIgnoreCase(value, "true") or
        std.ascii.eqlIgnoreCase(value, "yes");
}

test "toolchain versions cannot escape their toolchain path" {
    try std.testing.expectError(error.InvalidToolchainVersion, validateVersion(.zig, "."));
    try std.testing.expectError(error.InvalidToolchainVersion, validateVersion(.go, ".."));
    try std.testing.expectError(error.InvalidToolchainVersion, validateVersion(.rust, "../1.88.0"));
    try std.testing.expectError(error.InvalidToolchainVersion, validateVersion(.go, "stable"));
    try std.testing.expectError(error.InvalidToolchainVersion, validateVersion(.go, "1.26"));
    try std.testing.expectError(error.InvalidToolchainVersion, validateVersion(.odin, "latest"));
    try std.testing.expectError(error.InvalidToolchainVersion, validateVersion(.odin, "stable"));
    try std.testing.expectError(error.InvalidToolchainVersion, validateVersion(.odin, "dev-2026-13"));
    try std.testing.expectError(error.InvalidToolchainVersion, validateVersion(.bun, "latest"));
    try std.testing.expectError(error.InvalidToolchainVersion, validateVersion(.bun, "1.3"));
    try validateVersion(.zig, "0.16.0");
    try validateVersion(.rust, "1.88.0");
    try validateVersion(.go, "1.26.4");
    try validateVersion(.odin, "dev-2026-07a");
    try validateVersion(.bun, "1.4.0");
}

test "bun archives resolve from upstream oven-sh releases" {
    const archive = try archiveFor(std.testing.allocator, .bun, "1.4.0", .{});
    defer std.testing.allocator.free(archive.url);
    defer std.testing.allocator.free(archive.filename);
    try std.testing.expect(std.mem.startsWith(
        u8,
        archive.url,
        "https://github.com/oven-sh/bun/releases/download/bun-v1.4.0/bun-",
    ));
    try std.testing.expect(std.mem.endsWith(u8, archive.filename, ".zip"));
    try std.testing.expectEqual(builtin.os.tag != .macos and builtin.cpu.arch == .x86_64, std.mem.indexOf(u8, archive.filename, "baseline") != null);
}

test "managed and packaged Linux and Windows x64 Bun use baseline archives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqualStrings("bun-linux-x64-baseline.zip", try bunArchiveNameFor(allocator, .linux, .x86_64));
    try std.testing.expectEqualStrings("bun-windows-x64-baseline.zip", try bunArchiveNameFor(allocator, .windows, .x86_64));
    try std.testing.expectEqualStrings("bun-darwin-x64.zip", try bunArchiveNameFor(allocator, .macos, .x86_64));
    try std.testing.expectEqualStrings("bun-linux-aarch64.zip", try bunArchiveNameFor(allocator, .linux, .aarch64));
    try std.testing.expectEqualStrings("bun-windows-aarch64.zip", try bunArchiveNameFor(allocator, .windows, .aarch64));
    try std.testing.expectEqualStrings("linux-x64-baseline", bunCachePlatform("linux-x64"));
    try std.testing.expectEqualStrings("linux-arm64", bunCachePlatform("linux-arm64"));
}

test "zip archives extract natively without external tools" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const name = "bun-fixture/bun";
    const content = "#!/bin/sh\necho fixture\n";
    const crc = std.hash.Crc32.hash(content);

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    const local: std.zip.LocalFileHeader = .{
        .signature = std.zip.local_file_header_sig,
        .version_needed_to_extract = 20,
        .flags = .{ .encrypted = false, ._ = 0 },
        .compression_method = .store,
        .last_modification_time = 0,
        .last_modification_date = 0,
        .crc32 = crc,
        .compressed_size = content.len,
        .uncompressed_size = content.len,
        .filename_len = name.len,
        .extra_len = 0,
    };
    try bytes.appendSlice(allocator, std.mem.asBytes(&local));
    try bytes.appendSlice(allocator, name);
    try bytes.appendSlice(allocator, content);
    const central_offset: u32 = @intCast(bytes.items.len);
    const central: std.zip.CentralDirectoryFileHeader = .{
        .signature = std.zip.central_file_header_sig,
        .version_made_by = 20,
        .version_needed_to_extract = 20,
        .flags = .{ .encrypted = false, ._ = 0 },
        .compression_method = .store,
        .last_modification_time = 0,
        .last_modification_date = 0,
        .crc32 = crc,
        .compressed_size = content.len,
        .uncompressed_size = content.len,
        .filename_len = name.len,
        .extra_len = 0,
        .comment_len = 0,
        .disk_number = 0,
        .internal_file_attributes = 0,
        .external_file_attributes = 0,
        .local_file_header_offset = 0,
    };
    try bytes.appendSlice(allocator, std.mem.asBytes(&central));
    try bytes.appendSlice(allocator, name);
    const end: std.zip.EndRecord = .{
        .signature = std.zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = 1,
        .record_count_total = 1,
        .central_directory_size = @intCast(bytes.items.len - central_offset),
        .central_directory_offset = central_offset,
        .comment_len = 0,
    };
    try bytes.appendSlice(allocator, std.mem.asBytes(&end));

    try tmp.dir.createDirPath(io, "out");
    try tmp.dir.writeFile(io, .{ .sub_path = "toolchain-fixture.zip.tmp", .data = bytes.items });
    const relative = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const fixture_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative, allocator);

    try extractZipArchive(
        io,
        try std.fs.path.join(allocator, &.{ fixture_root, "toolchain-fixture.zip.tmp" }),
        try std.fs.path.join(allocator, &.{ fixture_root, "out" }),
    );
    const extracted = try std.Io.Dir.cwd().readFileAlloc(
        io,
        try std.fs.path.join(allocator, &.{ fixture_root, "out", "bun-fixture", "bun" }),
        allocator,
        .limited(1024),
    );
    try std.testing.expectEqualStrings(content, extracted);
}

test "system tar resolves through SystemRoot on Windows and stays bare elsewhere" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var environ_map = std.process.Environ.Map.init(allocator);
    defer environ_map.deinit();

    if (builtin.os.tag == .windows) {
        try environ_map.put("SystemRoot", "D:\\CustomWindows");
        const resolved = try systemTarBinary(&environ_map, allocator);
        try std.testing.expectEqualStrings("D:\\CustomWindows\\System32\\tar.exe", resolved);

        _ = environ_map.orderedRemove("SystemRoot");
        const fallback = try systemTarBinary(&environ_map, allocator);
        try std.testing.expectEqualStrings("C:\\Windows\\System32\\tar.exe", fallback);
    } else {
        const resolved = try systemTarBinary(&environ_map, allocator);
        try std.testing.expectEqualStrings("tar", resolved);
    }
}

test "temporary toolchain archives keep the archive extension last" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const relative = try std.fs.path.join(arena.allocator(), &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const home = try std.Io.Dir.cwd().realPathFileAlloc(io, relative, arena.allocator());
    const path = try temporaryArchivePath(io, arena.allocator(), home, "bun-darwin-aarch64.zip");
    try std.testing.expect(std.mem.endsWith(u8, path, ".zip.tmp"));
}

// Include the streaming download tests in the filtered install suite.
test {
    _ = release_store;
}

test "Windows Rust install requests the upstream gzip distribution unless tar has native XZ" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { version: []const u8, expected: RustCompression }{
        .{ .version = "bsdtar 3.5.2 - libarchive 3.5.2 zlib/1.2.11\r\n", .expected = .gz },
        .{ .version = "bsdtar 3.8.11 - libarchive 3.8.11 zlib/1.4 liblzma/5.8.5 bz2lib/1.0.8\r\n", .expected = .xz },
        .{ .version = "bsdtar - liblzma/ no-liblzma/1", .expected = .gz },
        .{ .version = "", .expected = .gz },
    };
    for (cases) |case| {
        const format = rustCompressionForTar(case.version);
        try std.testing.expectEqual(case.expected, format);
        const archive = try archiveFor(allocator, .rust, "1.101.0", .{ .rust_compression = format });
        defer allocator.free(archive.url);
        defer allocator.free(archive.filename);
        const expected_url = try std.fmt.allocPrint(allocator, "https://static.rust-lang.org/dist/rust-1.101.0-{s}.tar.{s}", .{
            rustHostTriple(), if (case.expected == .xz) "xz" else "gz",
        });
        defer allocator.free(expected_url);
        try std.testing.expectEqualStrings(expected_url, archive.url);
        try std.testing.expectEqualStrings(std.fs.path.basename(expected_url), archive.filename);
    }
}

test "Windows Rust install propagates a missing extractor before choosing a download" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    const missing = try std.fs.path.join(arena.allocator(), &.{ root, "missing-tar.exe" });
    try std.testing.expectError(error.FileNotFound, probeRustCompression(io, arena.allocator(), missing));
}

test "Windows Rust install restarts with an empty extraction tree after interruption" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try prepareExtraction(io, tmp.dir, "staging");
    try tmp.dir.createDirPath(io, "staging/rustc/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "staging/rustc/bin/stale.dll", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sibling", .data = "untouched" });
    try prepareExtraction(io, tmp.dir, "staging");
    try tmp.dir.access(io, "sibling", .{});
    const dir = try tmp.dir.openDir(io, "staging", .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterate();
    try std.testing.expect(try iter.next(io) == null);
}

test "Windows Rust install moves whole trees and merges shared directories in component order" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const files = [_][2][]const u8{
        .{ "components", "rustc\r\ncargo\r\nrust-std-x86_64-pc-windows-msvc\r\nrust-docs\r\n" },
        .{ "rustc/manifest.in", "installer metadata" },
        .{ "rustc/bin/rustc.exe", "compiler" },
        .{ "rustc/bin/common.dll", "old" },
        .{ "rustc/share/doc/rustc/index.html", "rustc docs" },
        .{ "cargo/bin/cargo.exe", "package manager" },
        .{ "cargo/bin/common.dll", "new" },
        .{ "cargo/NOTICE", "top-level file" },
        .{ "rust-std-x86_64-pc-windows-msvc/lib/rustlib/std.rlib", "stdlib" },
        .{ "rust-docs/share/doc/rust/html/manifest.in", "real content" },
        .{ "rust-docs/share/doc/rust/html/雪 [1].html", "docs" },
        .{ "not-listed/bin/unrelated", "ignore" },
    };
    try tmp.dir.createDirPath(io, "dist");
    const dist = try tmp.dir.openDir(io, "dist", .{});
    defer dist.close(io);
    for (files) |file| {
        if (std.fs.path.dirname(file[0])) |path| try dist.createDirPath(io, path);
        try dist.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    const docs = try dist.statFile(io, "rust-docs/share/doc/rust", .{});
    try stageWindowsRust(io, allocator, tmp.dir, "dist", "stage");
    const stage = try tmp.dir.openDir(io, "stage", .{});
    defer stage.close(io);
    try std.testing.expectEqual(docs.inode, (try stage.statFile(io, "share/doc/rust", .{})).inode);
    try std.testing.expectError(error.FileNotFound, dist.statFile(io, "rust-docs/share/doc/rust", .{}));
    try dist.access(io, "rustc/manifest.in", .{});
    try dist.access(io, "not-listed/bin/unrelated", .{});
    for ([_][2][]const u8{
        .{ "bin/rustc.exe", "compiler" },
        .{ "bin/cargo.exe", "package manager" },
        .{ "bin/common.dll", "new" },
        .{ "NOTICE", "top-level file" },
        .{ "lib/rustlib/std.rlib", "stdlib" },
        .{ "share/doc/rustc/index.html", "rustc docs" },
        .{ "share/doc/rust/html/manifest.in", "real content" },
        .{ "share/doc/rust/html/雪 [1].html", "docs" },
    }) |file| {
        const contents = try stage.readFileAlloc(io, file[0], allocator, .limited(64));
        defer allocator.free(contents);
        try std.testing.expectEqualStrings(file[1], contents);
    }
    for ([_][]const u8{ "manifest.in", "components", "bin/unrelated" }) |name| {
        try std.testing.expectError(error.FileNotFound, stage.access(io, name, .{}));
    }
}

test "Windows Rust install consumes every entry across directory iteration buffers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dist/rustc/bin");
    try tmp.dir.createDirPath(io, "dist/cargo/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "dist/components", .data = "rustc\ncargo" });
    const source = try tmp.dir.openDir(io, "dist/cargo/bin", .{});
    defer source.close(io);
    var buffer: [80]u8 = undefined;
    const pattern = "cargo-component-with-a-long-name-{d}.dll";
    for (0..80) |i| {
        const name = try std.fmt.bufPrint(&buffer, pattern, .{i});
        try source.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    try stageWindowsRust(io, std.testing.allocator, tmp.dir, "dist", "stage");
    const destination = try tmp.dir.openDir(io, "stage/bin", .{});
    defer destination.close(io);
    for (0..80) |i| {
        try destination.access(io, try std.fmt.bufPrint(&buffer, pattern, .{i}), .{});
    }
}

test "Windows Rust install rejects invalid components and stale staging without moving input" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dist/rustc/bin");
    for ([_][]const u8{ "", "\r\n", ".", "..", "rustc/..", "..\\other", "C:other", "rustc.", "rustc\nRUSTC", "components" }) |list| {
        try tmp.dir.writeFile(io, .{ .sub_path = "dist/components", .data = list });
        try std.testing.expectError(error.InvalidRustComponent, stageWindowsRust(io, std.testing.allocator, tmp.dir, "dist", "stage"));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "dist/components", .data = "rustc\nmissing" });
    try std.testing.expectError(error.FileNotFound, stageWindowsRust(io, std.testing.allocator, tmp.dir, "dist", "stage"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "stage", .{}));
    try tmp.dir.createDirPath(io, "stage/existing");
    try tmp.dir.writeFile(io, .{ .sub_path = "dist/components", .data = "rustc" });
    try std.testing.expectError(error.PathAlreadyExists, stageWindowsRust(io, std.testing.allocator, tmp.dir, "dist", "stage"));
    try tmp.dir.access(io, "stage/existing", .{});
    try tmp.dir.access(io, "dist/rustc/bin", .{});
}

test "Windows Rust install discards a failed stage when files and directories conflict" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dist/rustc/bin");
    try tmp.dir.createDirPath(io, "dist/cargo/bin/overlap");
    try tmp.dir.writeFile(io, .{ .sub_path = "dist/components", .data = "rustc\ncargo\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dist/rustc/bin/overlap", .data = "file" });
    try std.testing.expectError(error.RustComponentConflict, stageWindowsRust(io, std.testing.allocator, tmp.dir, "dist", "stage"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "stage", .{}));
}

test "Rust Cargo is selected from the resolved Rust toolchain" {
    const installed = Resolution{
        .binary = "/toolchains/rust/bin/rustc",
        .root = "/toolchains/rust",
        .version = "1.88.0",
        .system = false,
    };
    const cargo = try rustCargoBinary(std.testing.allocator, installed);
    defer std.testing.allocator.free(cargo);
    const expected = try std.fs.path.join(std.testing.allocator, &.{
        "/toolchains/rust",
        "bin",
        if (builtin.os.tag == .windows) "cargo.exe" else "cargo",
    });
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(
        expected,
        cargo,
    );

    const system = Resolution{
        .binary = "rustc",
        .root = null,
        .version = "1.88.0",
        .system = true,
    };
    try std.testing.expectEqualStrings(
        "cargo",
        try rustCargoBinary(std.testing.allocator, system),
    );
}

test "a managed toolchain resolution retains its sibling object lease" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const fixture = try std.Io.Dir.cwd().realPathFileAlloc(io, relative, allocator);
    const home = try std.fs.path.join(allocator, &.{ fixture, "home" });
    const root = try std.fs.path.join(allocator, &.{
        home,
        "toolchains",
        "zig",
        "0.16.0",
        try platformKey(),
    });
    try std.Io.Dir.cwd().createDirPath(io, root);

    const graph = try store_locks.acquireGraph(io, allocator, home, .shared);
    const leased = try leaseManagedResolutionUnderGraph(io, allocator, home, .{
        .binary = try installedBinaryPath(allocator, root, .zig),
        .root = root,
        .version = "0.16.0",
        .system = false,
    });
    graph.close(io);
    try std.testing.expect((try store_locks.tryAcquireObjectExclusive(
        io,
        allocator,
        root,
    )) == null);

    leased.close(io);
    const exclusive = (try store_locks.tryAcquireObjectExclusive(
        io,
        allocator,
        root,
    )).?;
    exclusive.close(io);
}

test "a mismatched toolchain executable is never published" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try tmp.dir.createDirPath(io, "candidate");
    try tmp.dir.writeFile(io, .{
        .sub_path = "candidate/zig",
        .data = "#!/bin/sh\nprintf '0.15.0\\n'\n",
    });
    const relative = try std.fs.path.join(arena.allocator(), &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const fixture_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative, arena.allocator());
    const candidate = try std.fs.path.join(arena.allocator(), &.{ fixture_root, "candidate" });
    const published = try std.fs.path.join(arena.allocator(), &.{ fixture_root, "published" });

    try std.testing.expectError(
        error.ToolchainVersionMismatch,
        publishInstalledToolchain(io, arena.allocator(), published, candidate, .zig, "0.16.0"),
    );
    try std.testing.expect(!pathExists(io, published));
    try std.testing.expect(pathExists(io, try std.fs.path.join(arena.allocator(), &.{ candidate, "zig" })));
    try std.testing.expect(!pathExists(io, try std.fs.path.join(arena.allocator(), &.{ candidate, ".hutch-toolchain" })));
}

test "managed Zig refuses unexpected TLS sources for current and previous 0.17 pins" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const relative = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative, a);
    const candidate = try std.fs.path.join(a, &.{ root, "candidate" });
    const published = try std.fs.path.join(a, &.{ root, "published" });
    try tmp.dir.createDirPath(io, "candidate/lib/std/crypto");
    try tmp.dir.writeFile(io, .{ .sub_path = "candidate/lib/std/crypto/Certificate.zig", .data = "unexpected source" });
    inline for (.{ "0.17.0", "0.17.1" }) |version| {
        try tmp.dir.writeFile(io, .{ .sub_path = "candidate/zig", .data = "#!/bin/sh\necho " ++ version ++ "\n" });
        try std.testing.expectError(error.ZigTlsSourceDrift, publishInstalledToolchain(io, a, published, candidate, .zig, version));
        try std.testing.expect(!pathExists(io, published));
        try std.testing.expect(!pathExists(io, try std.fs.path.join(a, &.{ candidate, ".hutch-toolchain" })));
    }
}

test "a Rust toolchain with mismatched Cargo is never published" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try tmp.dir.createDirPath(io, "candidate/bin");
    try tmp.dir.writeFile(io, .{
        .sub_path = "candidate/bin/rustc",
        .data = "#!/bin/sh\nprintf 'rustc 1.88.0 (fixture)\\n'\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "candidate/bin/cargo",
        .data = "#!/bin/sh\nprintf 'cargo 1.87.0 (fixture)\\n'\n",
    });
    const relative = try std.fs.path.join(arena.allocator(), &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const fixture_root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative, arena.allocator());
    const candidate = try std.fs.path.join(arena.allocator(), &.{ fixture_root, "candidate" });
    const published = try std.fs.path.join(arena.allocator(), &.{ fixture_root, "published" });

    try std.testing.expectError(
        error.ToolchainVersionMismatch,
        publishInstalledToolchain(io, arena.allocator(), published, candidate, .rust, "1.88.0"),
    );
    try std.testing.expect(!pathExists(io, published));
    try std.testing.expect(!pathExists(io, try std.fs.path.join(arena.allocator(), &.{ candidate, ".hutch-toolchain" })));
}

test "dated Odin pins never select an ambiguous system compiler" {
    if (builtin.os.tag == .windows) {
        try std.testing.expect(!try systemExecutableMatchesVersion(
            std.testing.io,
            std.testing.allocator,
            "odin.exe",
            .odin,
            "dev-2026-07a",
        ));
        return;
    }

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    try tmp.dir.writeFile(io, .{
        .sub_path = "odin",
        .data = "#!/bin/sh\nprintf 'version dev-2026-07-nightly:819fdc7\\n'\n",
        .flags = .{ .permissions = .executable_file },
    });
    const relative = try std.fs.path.join(arena.allocator(), &.{ ".zig-cache", "tmp", &tmp.sub_path, "odin" });
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, relative, arena.allocator());

    try std.testing.expect(try executableMatchesVersion(
        io,
        arena.allocator(),
        executable,
        .odin,
        "dev-2026-07a",
    ));
    try std.testing.expect(!try systemExecutableMatchesVersion(
        io,
        arena.allocator(),
        executable,
        .odin,
        "dev-2026-07a",
    ));
}

test "toolchain archive URLs follow upstream release naming" {
    if (builtin.os.tag == .windows and builtin.cpu.arch == .aarch64) {
        try std.testing.expectError(error.OdinWindowsArm64Unsupported, archiveFor(std.testing.allocator, .odin, "dev-2026-07a", .{}));
        return;
    }
    const archive = try archiveFor(std.testing.allocator, .odin, "dev-2026-07a", .{});
    defer std.testing.allocator.free(archive.url);
    defer std.testing.allocator.free(archive.filename);
    try std.testing.expect(std.mem.indexOf(u8, archive.url, "/dev-2026-07a/odin-") != null);
}

test "Odin release filenames preserve exact tags and platform availability" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tag = "dev-2026-12a";
    try std.testing.expectEqualStrings("odin-linux-amd64-dev-2026-12a-christmas.tar.gz", try odinArchiveName(a, tag, .linux, .x86_64));
    try std.testing.expectEqualStrings("odin-linux-arm64-dev-2026-12a-christmas.tar.gz", try odinArchiveName(a, tag, .linux, .aarch64));
    try std.testing.expectEqualStrings("odin-macos-arm64-dev-2026-12a-christmas.tar.gz", try odinArchiveName(a, tag, .macos, .aarch64));
    try std.testing.expectEqualStrings("odin-windows-amd64-dev-2026-12a-christmas.zip", try odinArchiveName(a, tag, .windows, .x86_64));
    try std.testing.expectError(error.OdinWindowsArm64Unsupported, odinArchiveName(a, tag, .windows, .aarch64));
    try std.testing.expectError(error.OdinReleaseWithoutIntelMac, odinArchiveName(a, tag, .macos, .x86_64));
    try std.testing.expectEqualStrings("odin-macos-amd64-dev-2026-07a.tar.gz", try odinArchiveName(a, "dev-2026-07a", .macos, .x86_64));
    try std.testing.expectEqualStrings("odin-linux-amd64-dev-2026-12.tar.gz", try odinArchiveName(a, "dev-2026-12", .linux, .x86_64));
    if ((builtin.os.tag == .windows and builtin.cpu.arch == .aarch64) or
        (builtin.os.tag == .macos and builtin.cpu.arch == .x86_64)) return;
    const archive = try archiveFor(a, .odin, tag, .{});
    try std.testing.expectEqualStrings(
        try std.mem.concat(a, u8, &.{ "https://github.com/odin-lang/Odin/releases/download/dev-2026-12a/", archive.filename }),
        archive.url,
    );
}

test "offline toolchain resolution reuses a valid installed toolchain" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var environ_map = std.process.Environ.Map.init(std.testing.allocator);
    defer environ_map.deinit();

    const home = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    try environ_map.put("HUTCH_HOME", home);
    try environ_map.put("DASH_RELEASE_OFFLINE", "1");
    try environ_map.put("HTTPS_PROXY", "http://127.0.0.1:1");

    const version = "dev-2099-12z";
    const root = try toolchainRoot(arena.allocator(), home, .odin, version);
    const binary = try installedBinaryPath(arena.allocator(), root, .odin);
    try std.Io.Dir.cwd().createDirPath(io, root);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = binary,
        .data = "#!/bin/sh\nprintf 'version dev-2099-12-nightly:fixture\\n'\n",
        .flags = .{ .permissions = .executable_file },
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(arena.allocator(), &.{ root, ".hutch-toolchain" }),
        .data = version,
    });

    const resolution = try resolveVersion(
        testProcessInit(&arena, &environ_map),
        arena.allocator(),
        .odin,
        version,
    );
    defer resolution.close(io);
    try std.testing.expect(!resolution.resolution.system);
    try std.testing.expectEqualStrings(root, resolution.resolution.root.?);
    try std.testing.expectEqualStrings(binary, resolution.resolution.binary);
}

test "offline toolchain resolution rejects missing and damaged installs before HTTP" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var environ_map = std.process.Environ.Map.init(std.testing.allocator);
    defer environ_map.deinit();

    const home = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    try environ_map.put("HUTCH_HOME", home);
    try environ_map.put("DASH_RELEASE_OFFLINE", "yes");
    // If the offline guard regresses, network access fails locally rather than
    // reaching an upstream toolchain host.
    try environ_map.put("HTTPS_PROXY", "http://127.0.0.1:1");

    const version = "dev-2099-11z";
    try std.testing.expectError(
        error.ToolchainNotInstalledOffline,
        resolveVersion(
            testProcessInit(&arena, &environ_map),
            arena.allocator(),
            .odin,
            version,
        ),
    );

    const root = try toolchainRoot(arena.allocator(), home, .odin, version);
    try std.testing.expect(!pathExists(io, root));
    try std.Io.Dir.cwd().createDirPath(io, root);
    const marker = try std.fs.path.join(arena.allocator(), &.{ root, ".hutch-toolchain" });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = marker,
        .data = version,
    });
    try std.testing.expectError(
        error.ToolchainDamagedOffline,
        resolveVersion(
            testProcessInit(&arena, &environ_map),
            arena.allocator(),
            .odin,
            version,
        ),
    );
    try std.testing.expect(pathExists(io, root));
    try std.testing.expect(pathExists(io, marker));
}

test "offline toolchain resolution revalidates after waiting for an installer" {
    // This fixture publishes a POSIX shell executable. Windows lock handoff is
    // covered directly in file_locks.zig and by the cross-process release
    // store smoke instead of weakening this toolchain fixture with a fake PE.
    if (builtin.os.tag == .windows or builtin.single_threaded) return error.SkipZigTest;

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var environ_map = std.process.Environ.Map.init(std.testing.allocator);
    defer environ_map.deinit();

    const home = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    try environ_map.put("HUTCH_HOME", home);
    try environ_map.put("DASH_RELEASE_OFFLINE", "1");
    try environ_map.put("HTTPS_PROXY", "http://127.0.0.1:1");

    const version = "dev-2099-10z";
    const root = try toolchainRoot(arena.allocator(), home, .odin, version);
    const binary = try installedBinaryPath(arena.allocator(), root, .odin);
    const parent = std.fs.path.dirname(root).?;
    try std.Io.Dir.cwd().createDirPath(io, parent);
    const lock_path = try std.mem.concat(arena.allocator(), u8, &.{ root, ".lock" });
    const publisher_lock = try release_store.acquirePersistentFileLock(io, lock_path);
    var publisher_lock_open = true;
    errdefer if (publisher_lock_open) publisher_lock.close(io);

    var context = OfflineWaitContext{
        .environ_map = &environ_map,
        .home = home,
        .root = root,
        .binary = binary,
        .version = version,
        .lock_path = lock_path,
    };
    const resolver_thread = try std.Thread.spawn(.{}, OfflineWaitContext.run, .{&context});
    var resolver_thread_joined = false;
    defer {
        if (publisher_lock_open) {
            publisher_lock.close(io);
            publisher_lock_open = false;
        }
        if (!resolver_thread_joined) resolver_thread.join();
    }
    try context.contended.wait(io);

    try std.Io.Dir.cwd().createDirPath(io, root);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = binary,
        .data = "#!/bin/sh\nprintf 'version dev-2099-10-nightly:fixture\\n'\n",
        .flags = .{ .permissions = .executable_file },
    });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(arena.allocator(), &.{ root, ".hutch-toolchain" }),
        .data = version,
    });
    publisher_lock.close(io);
    publisher_lock_open = false;
    resolver_thread.join();
    resolver_thread_joined = true;

    if (context.failure) |err| return err;
    try std.testing.expect(context.resolved_installed);
}

const OfflineWaitContext = struct {
    environ_map: *std.process.Environ.Map,
    home: []const u8,
    root: []const u8,
    binary: []const u8,
    version: []const u8,
    lock_path: []const u8,
    contended: std.Io.Event = .unset,
    failure: ?anyerror = null,
    resolved_installed: bool = false,

    fn run(context: *@This()) void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const probe = file_locks.openNonblocking(
            std.testing.io,
            std.Io.Dir.cwd(),
            context.lock_path,
            .read_write,
            .exclusive,
        ) catch |err| switch (err) {
            error.WouldBlock => {
                context.contended.set(std.testing.io);
                return context.resolve(&arena);
            },
            else => {
                context.failure = err;
                context.contended.set(std.testing.io);
                return;
            },
        };
        probe.close(std.testing.io);
        context.failure = error.ExpectedToolchainLockContention;
        context.contended.set(std.testing.io);
    }

    fn resolve(context: *@This(), arena: *std.heap.ArenaAllocator) void {
        const resolution = resolveAfterInstalledMiss(
            testProcessInit(arena, context.environ_map),
            arena.allocator(),
            context.home,
            context.root,
            context.binary,
            .odin,
            context.version,
        ) catch |err| {
            context.failure = err;
            return;
        };
        defer resolution.close(std.testing.io);
        context.resolved_installed = !resolution.resolution.system;
    }
};

fn testProcessInit(
    arena: *std.heap.ArenaAllocator,
    environ_map: *std.process.Environ.Map,
) std.process.Init {
    return .{
        .minimal = .{
            .environ = .empty,
            .args = .{ .vector = &.{} },
        },
        .arena = arena,
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .environ_map = environ_map,
        .preopens = .empty,
    };
}

test "zig archive naming flips at 0.14.1" {
    // Old pins (<= 0.14.0) use zig-<os>-<arch>-<version>; 0.14.1+ uses
    // zig-<arch>-<os>-<version>. Both must resolve so older electrobun
    // packages keep working.
    try std.testing.expect(zigLegacyArchiveNaming("0.13.0"));
    try std.testing.expect(zigLegacyArchiveNaming("0.14.0"));
    try std.testing.expect(!zigLegacyArchiveNaming("0.14.1"));
    try std.testing.expect(!zigLegacyArchiveNaming("0.16.0"));
    try std.testing.expect(!zigLegacyArchiveNaming("0.17.0"));
    try std.testing.expect(!zigLegacyArchiveNaming("0.17.1"));

    const legacy = try zigArchiveName(std.testing.allocator, "0.13.0");
    defer std.testing.allocator.free(legacy);
    const modern = try zigArchiveName(std.testing.allocator, "0.17.1");
    defer std.testing.allocator.free(modern);
    const legacy_arch = zigHostArch("0.13.0", builtin.os.tag, builtin.cpu.arch);
    const arch = zigHostArch("0.17.1", builtin.os.tag, builtin.cpu.arch);
    try std.testing.expect(std.mem.startsWith(u8, legacy, "zig-") and
        std.mem.indexOf(u8, legacy, legacy_arch) != null);
    try std.testing.expect(std.mem.indexOf(u8, modern, "-0.17.1.") != null);
    // Modern names lead with the arch segment.
    var prefix_buf: [32]u8 = undefined;
    const modern_prefix = try std.fmt.bufPrint(&prefix_buf, "zig-{s}-", .{arch});
    try std.testing.expect(std.mem.startsWith(u8, modern, modern_prefix));
    try std.testing.expect(!std.mem.startsWith(u8, legacy, modern_prefix) or
        builtin.os.tag == .windows);
}

test "Zig Windows ARM64 host selection preserves older pins" {
    try std.testing.expectEqualStrings("x86_64", zigHostArch("0.13.0", .windows, .aarch64));
    try std.testing.expectEqualStrings("x86_64", zigHostArch("0.16.0", .windows, .aarch64));
    try std.testing.expectEqualStrings("x86_64", zigHostArch("0.17.0-dev.1", .windows, .aarch64));
    try std.testing.expectEqualStrings("aarch64", zigHostArch("0.17.0", .windows, .aarch64));
    try std.testing.expectEqualStrings("aarch64", zigHostArch("0.17.1", .windows, .aarch64));
    try std.testing.expectEqualStrings("aarch64", zigHostArch("0.18.0", .windows, .aarch64));
    try std.testing.expectEqualStrings("x86_64", zigHostArch("0.17.0", .windows, .x86_64));
    try std.testing.expectEqualStrings("aarch64", zigHostArch("0.16.0", .linux, .aarch64));
    try std.testing.expectEqualStrings("aarch64", zigHostArch("0.16.0", .macos, .aarch64));
}

test "Zig environment rejects cached or PATH x64 compilers on Windows ARM64" {
    try std.testing.expect(zigEnvIsNativeWindowsArm64(".{\n    .target = \"aarch64-windows.win11_br...win11_br-gnu\",\n}\n"));
    try std.testing.expect(!zigEnvIsNativeWindowsArm64(".{\n    .target = \"x86_64-windows.win11_br...win11_br-gnu\",\n}\n"));
    try std.testing.expect(!zigEnvIsNativeWindowsArm64(".zig_exe = \"aarch64-windows.exe\",\n"));
}

test "toolchain versions resolve to isolated toolchain roots without downloading" {
    const first = try toolchainRoot(std.testing.allocator, "/tmp/hutch-test-home", .zig, "0.14.1");
    defer std.testing.allocator.free(first);
    const second = try toolchainRoot(std.testing.allocator, "/tmp/hutch-test-home", .zig, "0.15.2");
    defer std.testing.allocator.free(second);

    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expect(std.mem.indexOf(u8, first, "0.14.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "0.15.2") != null);
}

test "toolchain versions reject unsafe path components" {
    for ([_][]const u8{ "", ".", "..", "0.16.0/../../escape", "0.16.0\\escape" }) |version| {
        try std.testing.expectError(error.InvalidToolchainVersion, validateVersion(.zig, version));
    }
}

test "bundled Bun target checksum selection is exact and rejects ambiguity" {
    const digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try std.testing.expectEqualStrings(digest, try bunArchiveChecksum(digest ++ "  bun-fixture.zip\n", "bun-fixture.zip"));
    try std.testing.expectEqualStrings(digest, try bunArchiveChecksum(digest ++ " *bun-fixture.zip\r\n", "bun-fixture.zip"));
    try std.testing.expectError(error.BunArchiveChecksumMissing, bunArchiveChecksum(digest ++ "  bun-other.zip\n", "bun-fixture.zip"));
    try std.testing.expectError(error.InvalidBunChecksumManifest, bunArchiveChecksum("short  bun-fixture.zip\n", "bun-fixture.zip"));
    try std.testing.expectError(error.InvalidBunChecksumManifest, bunArchiveChecksum(digest ++ "  bun-fixture.zip\n" ++ digest ++ "  bun-fixture.zip\n", "bun-fixture.zip"));
}

fn targetBunTestHeader(os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) [128]u8 {
    var bytes: [128]u8 = @splat(0);
    switch (os) {
        .macos => {
            @memcpy(bytes[0..4], &[_]u8{ 0xcf, 0xfa, 0xed, 0xfe });
            std.mem.writeInt(u32, bytes[4..8], if (arch == .aarch64) 0x0100000c else 0x01000007, .little);
        },
        .linux => {
            @memcpy(bytes[0..4], "\x7fELF");
            bytes[4] = 2;
            bytes[5] = 1;
            std.mem.writeInt(u16, bytes[18..20], if (arch == .aarch64) 183 else 62, .little);
        },
        .windows => {
            @memcpy(bytes[0..2], "MZ");
            std.mem.writeInt(u32, bytes[60..64], 64, .little);
            @memcpy(bytes[64..68], "PE\x00\x00");
            std.mem.writeInt(u16, bytes[68..70], if (arch == .aarch64) 0xaa64 else 0x8664, .little);
        },
        else => {},
    }
    return bytes;
}

test "bundled Bun target headers validate both architectures without execution" {
    for ([_]std.Target.Os.Tag{ .macos, .linux, .windows }) |os| {
        for ([_]std.Target.Cpu.Arch{ .aarch64, .x86_64 }) |arch| {
            const bytes = targetBunTestHeader(os, arch);
            try std.testing.expect(binaryMatchesTarget(&bytes, os, arch));
            try std.testing.expect(!binaryMatchesTarget(&bytes, os, if (arch == .aarch64) .x86_64 else .aarch64));
            try std.testing.expect(!binaryMatchesTarget(bytes[0..16], os, arch));
        }
    }
    var invalid = targetBunTestHeader(.windows, .x86_64);
    std.mem.writeInt(u32, invalid[60..64], 0xffffffff, .little);
    try std.testing.expect(!binaryMatchesTarget(&invalid, .windows, .x86_64));
    try std.testing.expect(!binaryMatchesTarget("#!/bin/sh\nexit 0\n", builtin.os.tag, builtin.cpu.arch));
}

test "bundled Bun target cache works offline without a runnable binary and detects corruption" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux and builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var environment = std.process.Environ.Map.init(allocator);
    const home = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    try environment.put("HUTCH_HOME", home);
    try environment.put("DASH_RELEASE_OFFLINE", "1");
    const target = ElectrobunTarget{ .arch = if (builtin.cpu.arch == .aarch64) .x86_64 else .aarch64 };
    const version = "1.4.4";
    const root = try std.fs.path.join(allocator, &.{ home, "toolchains", "bun", version, bunCachePlatform(try target.platformKey()) });
    try std.Io.Dir.cwd().createDirPath(io, root);
    const binary = try installedBinaryPath(allocator, root, .bun);
    var bytes = targetBunTestHeader(builtin.os.tag, target.arch);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = binary, .data = &bytes });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&bytes, &digest, .{});
    const binary_sha256 = std.fmt.bytesToHex(digest, .lower);
    const metadata = try std.json.Stringify.valueAlloc(allocator, TargetBunMetadata{
        .version = version,
        .platform = try target.platformKey(),
        .archiveSha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        .binarySha256 = &binary_sha256,
    }, .{});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ root, target_bun_marker }), .data = metadata });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(allocator, &.{ root, ".hutch-toolchain" }), .data = version });
    const init = testProcessInit(&arena, &environment);
    const resolution = try resolveManagedBunForTarget(init, allocator, version, target);
    try std.testing.expectEqualStrings(binary, resolution.resolution.binary);
    // A second resolution while the first lease is alive must reuse the cache,
    // without blocking on an exclusive install lock or running the target.
    const second = try resolveManagedBunForTarget(init, allocator, version, target);
    second.close(io);
    resolution.close(io);
    bytes[127] = 1;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = binary, .data = &bytes });
    try std.testing.expectError(error.ToolchainDamagedOffline, resolveManagedBunForTarget(init, allocator, version, target));
}
