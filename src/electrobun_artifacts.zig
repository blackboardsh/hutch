const std = @import("std");
const builtin = @import("builtin");
const Target = @import("electrobun_target.zig").Target;
const archive_util = @import("archive.zig");
const electrobun_devkit = @import("electrobun_devkit.zig");
const file_locks = @import("file_locks.zig");
const release_store = @import("release_store.zig");
const store_locks = @import("store_locks.zig");

const default_releases_base_url =
    "https://github.com/blackboardsh/electrobun/releases/download";
const artifact_index_file_name = "electrobun-artifacts.json";
const artifact_index_schema_version = 1;
const native_devkit_manifest_file_name = "native-devkit.json";
const native_devkit_schema_version = 1;
const supported_core_abi_version = 1;
const supported_sdk_abi_version = 1;
const max_artifact_index_bytes = 1024 * 1024;
const max_core_archive_bytes = 512 * 1024 * 1024;
const max_cef_archive_bytes = 1024 * 1024 * 1024;
const max_core_entries = 100_000;
const max_cef_entries = 250_000;
const max_core_file_bytes = 1024 * 1024 * 1024;
const max_cef_file_bytes = 2 * 1024 * 1024 * 1024;
const max_core_extracted_bytes = 2 * 1024 * 1024 * 1024;
const max_cef_extracted_bytes = 4 * 1024 * 1024 * 1024;

pub const Kind = enum {
    core,
    cef,

    fn name(self: Kind) []const u8 {
        return @tagName(self);
    }

    fn maxArchiveBytes(self: Kind) usize {
        return switch (self) {
            .core => max_core_archive_bytes,
            .cef => max_cef_archive_bytes,
        };
    }
};

const Artifact = struct {
    url: []const u8,
    sha256: []const u8,
    size: usize,
};

const Abi = struct {
    core_name: []const u8,
    core_version: usize,
    sdk_name: []const u8,
    sdk_version: usize,
};

const ArtifactSelection = struct {
    target: Target = .{},
    version: []const u8,
    target_os: []const u8,
    target_arch: []const u8,
    devkit_manifest: []const u8,
    devkit_schema_version: usize,
    abi: Abi,
    core: Artifact,
    cef: ?Artifact,

    fn artifact(self: ArtifactSelection, kind: Kind) !Artifact {
        return switch (kind) {
            .core => self.core,
            .cef => self.cef orelse error.ElectrobunCefArtifactUnavailable,
        };
    }
};

const InstallationStatus = enum {
    missing,
    invalid,
    valid,
};

pub fn ensureCore(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    version: []const u8,
) ![]const u8 {
    return ensureCoreFor(init, allocator, version, .{});
}

pub fn ensureCef(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    version: []const u8,
) ![]const u8 {
    return ensureCefFor(init, allocator, version, .{});
}

pub fn ensureCoreFor(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    version: []const u8,
    target: Target,
) ![]const u8 {
    return ensure(init, allocator, version, .core, target);
}

pub fn ensureCefFor(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    version: []const u8,
    target: Target,
) ![]const u8 {
    _ = try ensure(init, allocator, version, .core, target);
    return ensure(init, allocator, version, .cef, target);
}

fn ensure(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    version: []const u8,
    kind: Kind,
    target: Target,
) ![]const u8 {
    try validateVersion(version);
    const home = try release_store.hutchHome(init, allocator);
    const platform = try target.platformKey();
    const root = try std.fs.path.join(allocator, &.{
        home,
        release_store.releases_directory_name,
        "electrobun",
        version,
        platform,
    });
    const parent = std.fs.path.dirname(root) orelse return error.InvalidElectrobunInstallPath;
    try std.Io.Dir.cwd().createDirPath(init.io, parent);
    const lock = (try lockForInstallationFor(
        init.io,
        allocator,
        root,
        kind,
        version,
        environmentFlagEnabled(init.environ_map, "DASH_RELEASE_OFFLINE"),
        target,
    )) orelse return root;
    defer lock.close(init.io);

    const base_url = try releasesBaseUrl(init, allocator);
    const selection = try resolveArtifactSelection(
        init,
        allocator,
        base_url,
        version,
        platform,
        target,
    );
    const artifact = try selection.artifact(kind);

    std.debug.print(
        "hutch: downloading Electrobun {s} {s} for {s}\n",
        .{ version, kind.name(), platform },
    );
    const archive = try fetchArtifactBytes(
        init,
        allocator,
        try archiveDownloadUrl(allocator, init.environ_map.get("ELECTROBUN_RELEASES_MIRROR_URL"), base_url, artifact.url),
        artifact.size,
    );
    try validateArchiveBytes(artifact, archive);

    switch (kind) {
        .core => try installCore(init.io, allocator, root, archive, selection),
        .cef => try installCef(init.io, allocator, root, archive, selection),
    }
    return root;
}

// A valid cached core is immutable and can be read alongside a running app's
// shared object lease. Taking the installation writer lock before this check
// would make even `electrobun sync` wait for every app using this release.
// The caller keeps the store graph shared until it acquires its object lease,
// so the validated object cannot be detached during that handoff.
fn lockForInstallation(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    kind: Kind,
    version: []const u8,
    offline: bool,
) !?release_store.PersistentFileLock {
    return lockForInstallationFor(io, allocator, root, kind, version, offline, .{});
}

fn lockForInstallationFor(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    kind: Kind,
    version: []const u8,
    offline: bool,
    build_target: Target,
) !?release_store.PersistentFileLock {
    const lock_path = try std.mem.concat(allocator, u8, &.{ root, ".lock" });
    try store_locks.initializePersistentFile(io, lock_path);
    var contended = false;
    while (true) {
        // Repeated validation while an invalid installation is leased must
        // not accumulate parsed manifests for the lifetime of that app.
        var check_arena = std.heap.ArenaAllocator.init(allocator);
        defer check_arena.deinit();
        {
            const reader = try file_locks.openBlocking(
                io,
                std.Io.Dir.cwd(),
                lock_path,
                .read_write,
                .shared,
            );
            defer reader.close(io);
            const local_status = try localInstallationStatusFor(io, check_arena.allocator(), root, kind, version, build_target);
            if (local_status == .valid) return null;
            if (offline) {
                return if (local_status == .invalid)
                    error.ElectrobunReleaseInvalid
                else
                    error.ElectrobunReleaseNotInstalled;
            }
        }

        // Never upgrade a retained reader: two cold peers could deadlock.
        // Also avoid queuing indefinitely for exclusive access: a peer can
        // install the release and immediately acquire a long-lived app lease.
        // Re-enter shared validation after contention to reuse that result.
        const writer = file_locks.openNonblocking(
            io,
            std.Io.Dir.cwd(),
            lock_path,
            .read_write,
            .exclusive,
        ) catch |err| switch (err) {
            error.WouldBlock => {
                contended = true;
                try std.Io.sleep(io, .fromMilliseconds(10), .awake);
                continue;
            },
            else => return err,
        };
        errdefer writer.close(io);
        // A peer may publish in the reader-to-writer gap. Check again before
        // downloading or replacing anything, now under the writer lock.
        if (try localInstallationStatusFor(io, check_arena.allocator(), root, kind, version, build_target) == .valid) {
            writer.close(io);
            return null;
        }
        return .{ .file = writer, .contended = contended };
    }
}

fn resolveArtifactSelection(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    base_url: []const u8,
    version: []const u8,
    platform: []const u8,
    build_target: Target,
) !ArtifactSelection {
    const url = try artifactIndexUrl(allocator, base_url, version);
    const downloaded = try fetchBoundedBytes(
        init,
        allocator,
        url,
        max_artifact_index_bytes,
    );
    return parseArtifactIndexFor(
        allocator,
        downloaded,
        base_url,
        version,
        platform,
        build_target,
    );
}

fn parseArtifactIndex(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    base_url: []const u8,
    expected_version: []const u8,
    platform: []const u8,
) !ArtifactSelection {
    return parseArtifactIndexFor(allocator, bytes, base_url, expected_version, platform, .{});
}

fn parseArtifactIndexFor(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    base_url: []const u8,
    expected_version: []const u8,
    platform: []const u8,
    build_target: Target,
) !ArtifactSelection {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{
        .duplicate_field_behavior = .@"error",
    });
    if (try jsonPositiveUsize(root, "schemaVersion") != artifact_index_schema_version) {
        return error.UnsupportedElectrobunArtifactIndexSchema;
    }

    const product = try jsonObject(root, "product");
    if (!std.mem.eql(u8, try jsonString(product, "name"), "electrobun")) {
        return error.ElectrobunArtifactProductMismatch;
    }
    const version = try jsonString(product, "version");
    try validateVersion(version);
    if (!std.mem.eql(u8, version, expected_version)) {
        return error.ElectrobunArtifactVersionMismatch;
    }

    const devkit = try jsonObject(root, "devkit");
    const devkit_manifest = try jsonString(devkit, "manifest");
    if (!std.mem.eql(u8, devkit_manifest, native_devkit_manifest_file_name)) {
        return error.InvalidElectrobunDevkitManifestPath;
    }
    const devkit_schema_version = try jsonPositiveUsize(devkit, "schemaVersion");
    if (devkit_schema_version != native_devkit_schema_version) {
        return error.UnsupportedElectrobunDevkitSchema;
    }

    const abi_value = try jsonObject(root, "abi");
    const core_abi = try jsonObject(abi_value, "core");
    const sdk_abi = try jsonObject(abi_value, "sdk");
    const abi: Abi = .{
        .core_name = try jsonString(core_abi, "name"),
        .core_version = try jsonPositiveUsize(core_abi, "version"),
        .sdk_name = try jsonString(sdk_abi, "name"),
        .sdk_version = try jsonPositiveUsize(sdk_abi, "version"),
    };
    if (!std.mem.eql(u8, abi.core_name, "electrobun-core") or
        !std.mem.eql(u8, abi.sdk_name, "electrobun-sdk"))
    {
        return error.InvalidElectrobunAbiIdentity;
    }
    if (abi.core_version != supported_core_abi_version) {
        return error.UnsupportedElectrobunCoreAbi;
    }
    if (abi.sdk_version != supported_sdk_abi_version) {
        return error.UnsupportedElectrobunSdkAbi;
    }

    const platforms = try jsonObject(root, "platforms");
    const platform_value = platforms.object.get(platform) orelse
        return error.ElectrobunArtifactPlatformMissing;
    if (platform_value != .object) return error.InvalidElectrobunArtifactIndex;
    const target = try jsonObject(platform_value, "target");
    const target_os = try jsonString(target, "os");
    const target_arch = try jsonString(target, "arch");
    if (!std.mem.eql(u8, target_os, build_target.osName()) or
        !std.mem.eql(u8, target_arch, build_target.archName()))
    {
        return error.ElectrobunArtifactTargetMismatch;
    }

    const core = try parseArtifact(
        allocator,
        platform_value,
        "core",
        base_url,
        version,
        .core,
        build_target,
    );
    const cef = if (platform_value.object.get("cef") != null)
        try parseArtifact(allocator, platform_value, "cef", base_url, version, .cef, build_target)
    else
        null;

    return .{
        .target = build_target,
        .version = version,
        .target_os = target_os,
        .target_arch = target_arch,
        .devkit_manifest = devkit_manifest,
        .devkit_schema_version = devkit_schema_version,
        .abi = abi,
        .core = core,
        .cef = cef,
    };
}

fn parseArtifact(
    allocator: std.mem.Allocator,
    platform_value: std.json.Value,
    field_name: []const u8,
    base_url: []const u8,
    version: []const u8,
    kind: Kind,
    build_target: Target,
) !Artifact {
    const value = try jsonObject(platform_value, field_name);
    const url = try jsonString(value, "url");
    const expected_url = try artifactUrlFor(allocator, base_url, version, kind, build_target);
    if (!std.mem.eql(u8, url, expected_url)) return error.UntrustedElectrobunArtifactUrl;
    const sha256 = try jsonString(value, "sha256");
    try validateSha256(sha256);
    const size = try jsonPositiveUsize(value, "size");
    if (size > kind.maxArchiveBytes()) return error.ElectrobunArtifactTooLarge;
    return .{ .url = url, .sha256 = sha256, .size = size };
}

fn validateArchiveBytes(artifact: Artifact, archive: []const u8) !void {
    if (archive.len != artifact.size) return error.ElectrobunArtifactSizeMismatch;
    if (!release_store.sha256Matches(archive, artifact.sha256)) {
        return error.ElectrobunArtifactChecksumMismatch;
    }
}

fn fetchArtifactBytes(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    url: []const u8,
    expected_size: usize,
) ![]const u8 {
    const buffer = try allocator.alloc(u8, expected_size);
    errdefer allocator.free(buffer);

    const end = try fetchArtifactWithRetry(init, allocator, url, buffer, error.ElectrobunArtifactSizeMismatch);
    if (end != expected_size) return error.ElectrobunArtifactSizeMismatch;
    return buffer[0..end];
}

const artifact_download_attempts = 3;

/// Artifact downloads are immutable and verified afterwards, so transient
/// transport errors (a keep-alive connection the server closed mid-handshake,
/// a reset) and throttling statuses (403/429/5xx) are safe to retry. The final
/// failure names the URL so field reports are actionable.
fn fetchArtifactWithRetry(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    url: []const u8,
    buffer: []u8,
    overflow_error: anyerror,
) !usize {
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        var writer: std.Io.Writer = .fixed(buffer);
        var client: std.http.Client = .{ .allocator = allocator, .io = init.io };
        defer client.deinit();
        client.initDefaultProxies(allocator, init.environ_map) catch {};

        const result = client.fetch(.{
            .location = .{ .url = url },
            .response_writer = &writer,
            .keep_alive = builtin.os.tag != .windows,
        }) catch |err| switch (err) {
            error.WriteFailed => return overflow_error,
            else => |e| {
                if (attempt >= artifact_download_attempts) {
                    std.debug.print(
                        "hutch electrobun: download failed after {d} attempts ({s}): {s}\n",
                        .{ attempt, @errorName(e), url },
                    );
                    return e;
                }
                std.Io.sleep(init.io, .fromSeconds(@intCast(attempt)), .awake) catch {};
                continue;
            },
        };
        const status: u16 = @backingInt(result.status);
        if (status >= 200 and status < 300) return writer.end;
        const retryable = status == 403 or status == 429 or status >= 500;
        if (retryable and attempt < artifact_download_attempts) {
            std.Io.sleep(init.io, .fromSeconds(@intCast(attempt)), .awake) catch {};
            continue;
        }
        std.debug.print(
            "hutch electrobun: download failed with HTTP {d} after {d} attempt(s): {s}\n",
            .{ status, attempt, url },
        );
        return error.ReleaseDownloadFailed;
    }
}

fn fetchBoundedBytes(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    url: []const u8,
    max_size: usize,
) ![]const u8 {
    const capacity = std.math.add(usize, max_size, 1) catch return error.OutOfMemory;
    const buffer = try allocator.alloc(u8, capacity);
    errdefer allocator.free(buffer);

    const end = try fetchArtifactWithRetry(init, allocator, url, buffer, error.ReleaseDownloadTooLarge);
    if (end > max_size) return error.ReleaseDownloadTooLarge;
    return buffer[0..end];
}

fn installCore(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    archive: []const u8,
    selection: ArtifactSelection,
) !void {
    const temporary = try std.mem.concat(allocator, u8, &.{ root, ".core-tmp" });
    std.Io.Dir.cwd().deleteTree(io, temporary) catch {};
    try std.Io.Dir.cwd().createDirPath(io, temporary);
    errdefer std.Io.Dir.cwd().deleteTree(io, temporary) catch {};

    {
        var destination = try std.Io.Dir.cwd().openDir(io, temporary, .{});
        defer destination.close(io);
        try archive_util.extractTarGzip(
            io,
            allocator,
            destination,
            archive,
            .{
                .strip_components = 0,
                .max_entries = max_core_entries,
                .max_file_bytes = max_core_file_bytes,
                .max_total_file_bytes = max_core_extracted_bytes,
            },
        );
    }
    try validateCoreInstallation(io, allocator, temporary, selection);
    try writeMarker(io, allocator, temporary, .core, selection.core.sha256);

    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    try std.Io.Dir.cwd().rename(temporary, std.Io.Dir.cwd(), root, io);
}

fn installCef(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    archive: []const u8,
    selection: ArtifactSelection,
) !void {
    if (try installationStatus(io, allocator, root, .core, selection) != .valid) {
        return error.ElectrobunCoreNotInstalled;
    }
    const cef_artifact = selection.cef orelse return error.ElectrobunCefArtifactUnavailable;

    const temporary = try std.mem.concat(allocator, u8, &.{ root, ".cef-tmp" });
    std.Io.Dir.cwd().deleteTree(io, temporary) catch {};
    try std.Io.Dir.cwd().createDirPath(io, temporary);
    defer std.Io.Dir.cwd().deleteTree(io, temporary) catch {};

    {
        var destination = try std.Io.Dir.cwd().openDir(io, temporary, .{});
        defer destination.close(io);
        try archive_util.extractTarGzip(
            io,
            allocator,
            destination,
            archive,
            .{
                .strip_components = 0,
                .max_entries = max_cef_entries,
                .max_file_bytes = max_cef_file_bytes,
                .max_total_file_bytes = max_cef_extracted_bytes,
            },
        );
    }

    const extracted_cef = try std.fs.path.join(allocator, &.{ temporary, "cef" });
    if (!pathIsDirectory(io, extracted_cef)) return error.ElectrobunCefArchiveInvalid;
    try validateCefPayload(io, allocator, extracted_cef);
    const installed_cef = try std.fs.path.join(allocator, &.{ root, "cef" });
    std.Io.Dir.cwd().deleteTree(io, installed_cef) catch {};
    try std.Io.Dir.cwd().rename(extracted_cef, std.Io.Dir.cwd(), installed_cef, io);
    try writeMarker(io, allocator, root, .cef, cef_artifact.sha256);
}

fn installationStatus(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    kind: Kind,
    selection: ArtifactSelection,
) !InstallationStatus {
    const marker = try markerPath(allocator, root, kind);
    const value = std.Io.Dir.cwd().readFileAlloc(
        io,
        marker,
        allocator,
        .limited(128),
    ) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.StreamTooLong => return .invalid,
        else => |e| return e,
    };
    if (!std.mem.eql(
        u8,
        std.mem.trim(u8, value, " \t\r\n"),
        (try selection.artifact(kind)).sha256,
    )) return .invalid;

    switch (kind) {
        .core => validateCoreInstallation(io, allocator, root, selection) catch return .invalid,
        .cef => {
            const cef = try std.fs.path.join(allocator, &.{ root, "cef" });
            validateCefPayload(io, allocator, cef) catch return .invalid;
        },
    }
    return .valid;
}

fn localInstallationStatus(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    kind: Kind,
    version: []const u8,
) !InstallationStatus {
    return localInstallationStatusFor(io, allocator, root, kind, version, .{});
}

fn localInstallationStatusFor(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    kind: Kind,
    version: []const u8,
    build_target: Target,
) !InstallationStatus {
    const marker = try markerPath(allocator, root, kind);
    const value = std.Io.Dir.cwd().readFileAlloc(
        io,
        marker,
        allocator,
        .limited(128),
    ) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        error.StreamTooLong => return .invalid,
        else => |e| return e,
    };
    validateSha256(std.mem.trim(u8, value, " \t\r\n")) catch return .invalid;

    switch (kind) {
        .core => validateLocalCoreInstallationFor(io, allocator, root, version, build_target) catch return .invalid,
        .cef => {
            const cef = try std.fs.path.join(allocator, &.{ root, "cef" });
            validateCefPayload(io, allocator, cef) catch return .invalid;
        },
    }
    return .valid;
}

fn validateCefPayload(io: std.Io, allocator: std.mem.Allocator, cef: []const u8) !void {
    if (!pathIsDirectory(io, cef)) return error.ElectrobunCefArchiveInvalid;
    const required: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{
            "Chromium Embedded Framework.framework/Chromium Embedded Framework",
            "Chromium Embedded Framework.framework/Resources/icudtl.dat",
        },
        .linux => &.{ "libcef.so", "icudtl.dat" },
        .windows => &.{ "libcef.dll", "icudtl.dat" },
        else => return error.UnsupportedElectrobunPlatform,
    };
    for (required) |relative| {
        const path = try std.fs.path.join(allocator, &.{ cef, relative });
        const stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
        if (stat.kind != .file or stat.size == 0) return error.ElectrobunCefArchiveInvalid;
    }
}

fn validateLocalCoreInstallation(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    version: []const u8,
) !void {
    return validateLocalCoreInstallationFor(io, allocator, root, version, .{});
}

fn validateLocalCoreInstallationFor(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    version: []const u8,
    build_target: Target,
) !void {
    const path = try std.fs.path.join(allocator, &.{ root, native_devkit_manifest_file_name });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        allocator,
        .limited(max_artifact_index_bytes),
    );
    const manifest = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{
        .duplicate_field_behavior = .@"error",
    });
    if (try jsonPositiveUsize(manifest, "schemaVersion") != native_devkit_schema_version) {
        return error.ElectrobunDevkitIdentityMismatch;
    }
    const product = try jsonObject(manifest, "product");
    if (!std.mem.eql(u8, try jsonString(product, "name"), "electrobun") or
        !std.mem.eql(u8, try jsonString(product, "version"), version))
    {
        return error.ElectrobunDevkitIdentityMismatch;
    }
    const target = try jsonObject(manifest, "target");
    if (!std.mem.eql(u8, try jsonString(target, "os"), build_target.osName()) or
        !std.mem.eql(u8, try jsonString(target, "arch"), build_target.archName()))
    {
        return error.ElectrobunDevkitIdentityMismatch;
    }
    const abi = try jsonObject(manifest, "abi");
    const core = try jsonObject(abi, "core");
    const sdk = try jsonObject(abi, "sdk");
    if (!std.mem.eql(u8, try jsonString(core, "name"), "electrobun-core") or
        try jsonPositiveUsize(core, "version") != supported_core_abi_version or
        !std.mem.eql(u8, try jsonString(sdk, "name"), "electrobun-sdk") or
        try jsonPositiveUsize(sdk, "version") != supported_sdk_abi_version)
    {
        return error.ElectrobunDevkitIdentityMismatch;
    }
    _ = try electrobun_devkit.loadFor(io, allocator, root, version, build_target);
}

fn validateCoreInstallation(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    selection: ArtifactSelection,
) !void {
    try validateNativeDevkitIdentity(io, allocator, root, selection);
    _ = try electrobun_devkit.loadFor(io, allocator, root, selection.version, selection.target);
}

fn validateNativeDevkitIdentity(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    selection: ArtifactSelection,
) !void {
    const path = try std.fs.path.join(allocator, &.{ root, selection.devkit_manifest });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        allocator,
        .limited(max_artifact_index_bytes),
    );
    const manifest = try std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{
        .duplicate_field_behavior = .@"error",
    });
    if (try jsonPositiveUsize(manifest, "schemaVersion") != selection.devkit_schema_version) {
        return error.ElectrobunDevkitIdentityMismatch;
    }
    const product = try jsonObject(manifest, "product");
    if (!std.mem.eql(u8, try jsonString(product, "name"), "electrobun") or
        !std.mem.eql(u8, try jsonString(product, "version"), selection.version))
    {
        return error.ElectrobunDevkitIdentityMismatch;
    }
    const target = try jsonObject(manifest, "target");
    if (!std.mem.eql(u8, try jsonString(target, "os"), selection.target_os) or
        !std.mem.eql(u8, try jsonString(target, "arch"), selection.target_arch))
    {
        return error.ElectrobunDevkitIdentityMismatch;
    }
    const abi = try jsonObject(manifest, "abi");
    const core = try jsonObject(abi, "core");
    const sdk = try jsonObject(abi, "sdk");
    if (!std.mem.eql(u8, try jsonString(core, "name"), selection.abi.core_name) or
        try jsonPositiveUsize(core, "version") != selection.abi.core_version or
        !std.mem.eql(u8, try jsonString(sdk, "name"), selection.abi.sdk_name) or
        try jsonPositiveUsize(sdk, "version") != selection.abi.sdk_version)
    {
        return error.ElectrobunDevkitIdentityMismatch;
    }
}

fn writeMarker(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    kind: Kind,
    sha256: []const u8,
) !void {
    const marker = try markerPath(allocator, root, kind);
    const value = try std.mem.concat(allocator, u8, &.{ sha256, "\n" });
    try release_store.writeAtomicFile(io, allocator, marker, value);
}

fn markerPath(allocator: std.mem.Allocator, root: []const u8, kind: Kind) ![]const u8 {
    return switch (kind) {
        .core => std.fs.path.join(allocator, &.{ root, ".core-complete" }),
        // Keep the CEF identity inside its independently managed root. This
        // lets pruning detach CEF without mutating or invalidating core.
        .cef => std.fs.path.join(allocator, &.{ root, "cef", ".cef-complete" }),
    };
}

test "CEF completion identity is stored inside its independently managed root" {
    const allocator = std.testing.allocator;
    const root = try std.fs.path.join(allocator, &.{ "releases", "electrobun", "2.0.0", "platform" });
    defer allocator.free(root);
    const core = try markerPath(allocator, root, .core);
    defer allocator.free(core);
    const cef = try markerPath(allocator, root, .cef);
    defer allocator.free(cef);
    const expected_core = try std.fs.path.join(allocator, &.{ root, ".core-complete" });
    defer allocator.free(expected_core);
    const expected_cef = try std.fs.path.join(allocator, &.{ root, "cef", ".cef-complete" });
    defer allocator.free(expected_cef);
    try std.testing.expectEqualStrings(expected_core, core);
    try std.testing.expectEqualStrings(expected_cef, cef);
}

test "CEF completion markers require a concrete platform payload" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const relative = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative, allocator);
    const cef = try std.fs.path.join(allocator, &.{ root, "cef" });
    try std.Io.Dir.cwd().createDirPath(io, cef);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(allocator, &.{ cef, ".cef-complete" }),
        .data = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n",
    });
    try std.testing.expectEqual(
        InstallationStatus.invalid,
        try localInstallationStatus(io, allocator, root, .cef, "2.0.0"),
    );

    const payload_names: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{
            "Chromium Embedded Framework.framework/Chromium Embedded Framework",
            "Chromium Embedded Framework.framework/Resources/icudtl.dat",
        },
        .linux => &.{ "libcef.so", "icudtl.dat" },
        .windows => &.{ "libcef.dll", "icudtl.dat" },
        else => return error.SkipZigTest,
    };
    for (payload_names) |payload_name| {
        const payload = try std.fs.path.join(allocator, &.{ cef, payload_name });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(payload).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = payload, .data = "cef" });
    }
    try std.testing.expectEqual(
        InstallationStatus.valid,
        try localInstallationStatus(io, allocator, root, .cef, "2.0.0"),
    );
}

fn artifactIndexUrl(
    allocator: std.mem.Allocator,
    base_url: []const u8,
    version: []const u8,
) ![]const u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s}/v{s}/{s}",
        .{ base_url, version, artifact_index_file_name },
    );
}

fn artifactUrl(
    allocator: std.mem.Allocator,
    base_url: []const u8,
    version: []const u8,
    kind: Kind,
) ![]const u8 {
    return artifactUrlFor(allocator, base_url, version, kind, .{});
}

fn artifactUrlFor(
    allocator: std.mem.Allocator,
    base_url: []const u8,
    version: []const u8,
    kind: Kind,
    build_target: Target,
) ![]const u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s}/v{s}/electrobun-{s}-{s}-{s}.tar.gz",
        .{ base_url, version, kind.name(), build_target.releasePlatformName(), build_target.archName() },
    );
}

// Redirect the bytes only after the trusted index has fixed the expected
// platform URL, size and digest. Never fetch metadata from the archive mirror.
fn archiveDownloadUrl(allocator: std.mem.Allocator, mirror: ?[]const u8, origin: []const u8, canonical: []const u8) ![]const u8 {
    const base = std.mem.trimEnd(u8, mirror orelse return canonical, "/");
    const uri = std.Uri.parse(base) catch return error.InvalidElectrobunMirror;
    if (!std.mem.startsWith(u8, base, "https://") or uri.host == null or uri.user != null or uri.password != null or uri.query != null or uri.fragment != null)
        return error.InvalidElectrobunMirror;
    if (!std.mem.startsWith(u8, canonical, origin) or canonical.len <= origin.len or canonical[origin.len] != '/')
        return error.UnexpectedArtifactUrl;
    return std.mem.concat(allocator, u8, &.{ base, canonical[origin.len..] });
}

test "archive mirror keeps the trusted release path and rejects ambiguous bases" {
    const origin = "https://origin.example/releases";
    const url = origin ++ "/v2.5.0/electrobun-cef-linux-x64.tar.gz";
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings(url, try archiveDownloadUrl(a, null, origin, url));
    const mirrored = try archiveDownloadUrl(a, "https://mirror.example/cache/", origin, url);
    defer a.free(mirrored);
    try std.testing.expectEqualStrings("https://mirror.example/cache/v2.5.0/electrobun-cef-linux-x64.tar.gz", mirrored);
    for ([_][]const u8{ "http://mirror.example", "https://x@example.org", "https://example.org/?q=1", "https://example.org/#fragment", "" }) |bad|
        try std.testing.expectError(error.InvalidElectrobunMirror, archiveDownloadUrl(a, bad, origin, url));
    try std.testing.expectError(error.UnexpectedArtifactUrl, archiveDownloadUrl(a, "https://mirror.example", origin, "https://other.example/a"));
}

fn releasesBaseUrl(init: std.process.Init, allocator: std.mem.Allocator) ![]const u8 {
    const configured = init.environ_map.get("ELECTROBUN_RELEASES_BASE_URL") orelse
        default_releases_base_url;
    const value = std.mem.trimEnd(u8, configured, "/");
    if (!std.mem.startsWith(u8, value, "https://") and
        !std.mem.startsWith(u8, value, "http://127.0.0.1") and
        !std.mem.startsWith(u8, value, "http://localhost"))
    {
        return error.InvalidElectrobunReleasesBaseUrl;
    }
    return allocator.dupe(u8, value);
}

fn environmentFlagEnabled(environ_map: *const std.process.Environ.Map, name: []const u8) bool {
    const value = environ_map.get(name) orelse return false;
    return std.mem.eql(u8, value, "1") or
        std.ascii.eqlIgnoreCase(value, "true") or
        std.ascii.eqlIgnoreCase(value, "yes");
}

fn validateVersion(version: []const u8) !void {
    if (version.len == 0 or version.len > 128) return error.InvalidElectrobunVersion;
    _ = std.SemanticVersion.parse(version) catch return error.InvalidElectrobunVersion;
}

fn validateSha256(value: []const u8) !void {
    if (value.len != 64) return error.InvalidElectrobunArtifactChecksum;
    for (value) |byte| {
        if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte)) {
            return error.InvalidElectrobunArtifactChecksum;
        }
    }
}

fn jsonObject(value: std.json.Value, name: []const u8) !std.json.Value {
    if (value != .object) return error.InvalidElectrobunArtifactIndex;
    const field = value.object.get(name) orelse return error.InvalidElectrobunArtifactIndex;
    if (field != .object) return error.InvalidElectrobunArtifactIndex;
    return field;
}

fn jsonString(value: std.json.Value, name: []const u8) ![]const u8 {
    if (value != .object) return error.InvalidElectrobunArtifactIndex;
    const field = value.object.get(name) orelse return error.InvalidElectrobunArtifactIndex;
    if (field != .string or field.string.len == 0) return error.InvalidElectrobunArtifactIndex;
    return field.string;
}

fn jsonPositiveUsize(value: std.json.Value, name: []const u8) !usize {
    if (value != .object) return error.InvalidElectrobunArtifactIndex;
    const field = value.object.get(name) orelse return error.InvalidElectrobunArtifactIndex;
    if (field != .integer or field.integer <= 0) return error.InvalidElectrobunArtifactIndex;
    return std.math.cast(usize, field.integer) orelse error.InvalidElectrobunArtifactIndex;
}

pub fn platformKey() ![]const u8 {
    return switch (builtin.os.tag) {
        .macos => switch (builtin.cpu.arch) {
            .aarch64 => "macos-arm64",
            .x86_64 => "macos-x64",
            else => error.UnsupportedElectrobunPlatform,
        },
        .linux => switch (builtin.cpu.arch) {
            .aarch64 => "linux-arm64",
            .x86_64 => "linux-x64",
            else => error.UnsupportedElectrobunPlatform,
        },
        .windows => if (builtin.cpu.arch == .aarch64) "windows-arm64" else "windows-x64",
        else => error.UnsupportedElectrobunPlatform,
    };
}

fn targetOsName() []const u8 {
    return switch (builtin.os.tag) {
        .macos => "macos",
        .linux => "linux",
        .windows => "win",
        else => "unsupported",
    };
}

fn releasePlatformName() []const u8 {
    return switch (builtin.os.tag) {
        .macos => "darwin",
        .linux => "linux",
        .windows => "win",
        else => "unsupported",
    };
}

fn releaseArchName() []const u8 {
    return switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        else => "x64",
    };
}

fn pathIsDirectory(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

fn validIndexJson(
    allocator: std.mem.Allocator,
    base_url: []const u8,
    version: []const u8,
) ![]const u8 {
    return validIndexJsonFor(allocator, base_url, version, .{});
}

fn validIndexJsonFor(
    allocator: std.mem.Allocator,
    base_url: []const u8,
    version: []const u8,
    build_target: Target,
) ![]const u8 {
    const platform = try build_target.platformKey();
    const core_url = try artifactUrlFor(allocator, base_url, version, .core, build_target);
    defer allocator.free(core_url);
    const cef_url = try artifactUrlFor(allocator, base_url, version, .cef, build_target);
    defer allocator.free(cef_url);
    return std.fmt.allocPrint(allocator,
        \\{{
        \\  "schemaVersion": 1,
        \\  "product": {{"name":"electrobun","version":"{s}"}},
        \\  "devkit": {{"manifest":"native-devkit.json","schemaVersion":1}},
        \\  "abi": {{
        \\    "core": {{"name":"electrobun-core","version":1}},
        \\    "sdk": {{"name":"electrobun-sdk","version":1}}
        \\  }},
        \\  "platforms": {{
        \\    "{s}": {{
        \\      "target": {{"os":"{s}","arch":"{s}"}},
        \\      "core": {{"url":"{s}","size":4,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}},
        \\      "cef": {{"url":"{s}","size":3,"sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}
        \\    }}
        \\  }}
        \\}}
    , .{ version, platform, build_target.osName(), build_target.archName(), core_url, cef_url });
}

test "Electrobun artifact indexes select an exact verified platform asset" {
    const allocator = std.testing.allocator;
    const base_url = "https://releases.example.test";
    const version = "2.0.0-beta.17";
    const json = try validIndexJson(allocator, base_url, version);
    defer allocator.free(json);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const selection = try parseArtifactIndex(
        arena.allocator(),
        json,
        base_url,
        version,
        try platformKey(),
    );
    try std.testing.expectEqualStrings(version, selection.version);
    try std.testing.expectEqual(@as(usize, 4), selection.core.size);
    try std.testing.expect(selection.cef != null);
}

test "Electrobun artifact indexes reject URLs outside the exact release" {
    const allocator = std.testing.allocator;
    const base_url = "https://releases.example.test";
    const version = "2.0.0";
    const valid = try validIndexJson(allocator, base_url, version);
    defer allocator.free(valid);
    const expected = try artifactUrl(allocator, base_url, version, .core);
    defer allocator.free(expected);
    const hostile = try std.mem.replaceOwned(
        u8,
        allocator,
        valid,
        expected,
        "https://attacker.example/electrobun-core.tar.gz",
    );
    defer allocator.free(hostile);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try std.testing.expectError(
        error.UntrustedElectrobunArtifactUrl,
        parseArtifactIndex(
            arena.allocator(),
            hostile,
            base_url,
            version,
            try platformKey(),
        ),
    );
}

test "Electrobun artifact indexes reject unsupported ABI identities before download" {
    const allocator = std.testing.allocator;
    const base_url = "https://releases.example.test";
    const version = "2.0.0";
    const valid = try validIndexJson(allocator, base_url, version);
    defer allocator.free(valid);
    const unsupported = try std.mem.replaceOwned(
        u8,
        allocator,
        valid,
        "\"core\": {\"name\":\"electrobun-core\",\"version\":1}",
        "\"core\": {\"name\":\"electrobun-core\",\"version\":2}",
    );
    defer allocator.free(unsupported);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try std.testing.expectError(
        error.UnsupportedElectrobunCoreAbi,
        parseArtifactIndex(
            arena.allocator(),
            unsupported,
            base_url,
            version,
            try platformKey(),
        ),
    );
}

test "Electrobun artifact archives must match both declared size and SHA-256" {
    const bytes = "core";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const checksum = std.fmt.bytesToHex(digest, .lower);
    try validateArchiveBytes(.{
        .url = "https://releases.example.test/core.tar.gz",
        .sha256 = &checksum,
        .size = bytes.len,
    }, bytes);
    try std.testing.expectError(
        error.ElectrobunArtifactSizeMismatch,
        validateArchiveBytes(.{
            .url = "https://releases.example.test/core.tar.gz",
            .sha256 = &checksum,
            .size = bytes.len + 1,
        }, bytes),
    );
    try std.testing.expectError(
        error.ElectrobunArtifactChecksumMismatch,
        validateArchiveBytes(.{
            .url = "https://releases.example.test/core.tar.gz",
            .sha256 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            .size = bytes.len,
        }, bytes),
    );
}

test "Electrobun index URLs and versions cannot escape the release URL" {
    const url = try artifactIndexUrl(
        std.testing.allocator,
        "https://releases.example.test",
        "2.0.0-beta.17",
    );
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings(
        "https://releases.example.test/v2.0.0-beta.17/electrobun-artifacts.json",
        url,
    );
    try validateVersion("2.0.0-beta.17");
    try std.testing.expectError(error.InvalidElectrobunVersion, validateVersion("."));
    try std.testing.expectError(error.InvalidElectrobunVersion, validateVersion(".."));
    try std.testing.expectError(error.InvalidElectrobunVersion, validateVersion("../../other"));
    try std.testing.expectError(error.InvalidElectrobunVersion, validateVersion("2.0.0/path"));
}

const test_core_manifest_template =
    \\{
    \\  "schemaVersion": 1,
    \\  "product": { "name": "electrobun", "version": "2.0.0" },
    \\  "target": { "os": "__OS__", "arch": "__ARCH__" },
    \\  "abi": {
    \\    "core": { "name": "electrobun-core", "version": 1 },
    \\    "sdk": { "name": "electrobun-sdk", "version": 1 }
    \\  },
    \\  "toolchains": {
    \\    "zig": { "defaultVersion": "0.16.0" },
    \\    "rust": { "defaultVersion": "1.88.0" },
    \\    "go": { "defaultVersion": "1.26.4" },
    \\    "odin": { "defaultVersion": "1.0.0" },
    \\    "bun": { "defaultVersion": "1.4.0" }
    \\  },
    \\  "layout": {
    \\    "runtime": {
    \\      "main": "missing/main.js",
    \\      "preloadFull": "missing/preload-full.js",
    \\      "preloadSandboxed": "missing/preload-sandboxed.js",
    \\      "launcher": "missing/launcher",
    \\      "extractor": "missing/extractor",
    \\      "coreLibrary": "missing/core",
    \\      "nativeWrapper": "missing/native",
    \\      "nativeWrapperCef": "missing/native-cef",
    \\      "asarLibrary": "missing/asar",
    \\      "wgpuLibrary": "missing/wgpu",
    \\      "processHelper": "missing/helper",
    \\      "bsdiff": "missing/bsdiff",
    \\      "bspatch": "missing/bspatch",
    \\      "zigAsar": "missing/zig-asar",
    \\      "zigZstd": "missing/zig-zstd"
    \\    },
    \\    "sdks": {
    \\      "javascript": {
    \\        "root": "missing/api",
    \\        "main": "missing/api/main.ts",
    \\        "browser": "missing/api/browser.ts",
    \\        "config": "missing/api/config.ts",
    \\        "preload": "missing/api/preload",
    \\        "exports": { ".": "missing/api/main.ts" }
    \\      },
    \\      "zig": { "root": "missing/zig", "entrypoint": "missing/zig/electrobun.zig" },
    \\      "rust": { "root": "missing/rust", "manifest": "missing/rust/Cargo.toml" },
    \\      "go": { "root": "missing/go", "manifest": "missing/go/go.mod", "module": "electrobun" },
    \\      "odin": {
    \\        "root": "missing/odin/electrobun",
    \\        "entrypoint": "missing/odin/electrobun/electrobun.odin",
    \\        "collection": "missing/odin",
    \\        "collectionName": "electrobun_sdk"
    \\      }
    \\    }
    \\  }
    \\}
;

test "matching core markers do not hide incomplete manifest layouts" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const with_os = try std.mem.replaceOwned(
        u8,
        allocator,
        test_core_manifest_template,
        "__OS__",
        targetOsName(),
    );
    const manifest = try std.mem.replaceOwned(
        u8,
        allocator,
        with_os,
        "__ARCH__",
        releaseArchName(),
    );
    try tmp.dir.writeFile(io, .{
        .sub_path = native_devkit_manifest_file_name,
        .data = manifest,
    });

    const checksum = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try tmp.dir.writeFile(io, .{
        .sub_path = ".core-complete",
        .data = checksum ++ "\n",
    });
    const relative_root = try std.fs.path.join(allocator, &.{
        ".zig-cache",
        "tmp",
        &tmp.sub_path,
    });
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, relative_root, allocator);
    const selection: ArtifactSelection = .{
        .version = "2.0.0",
        .target_os = targetOsName(),
        .target_arch = releaseArchName(),
        .devkit_manifest = native_devkit_manifest_file_name,
        .devkit_schema_version = native_devkit_schema_version,
        .abi = .{
            .core_name = "electrobun-core",
            .core_version = supported_core_abi_version,
            .sdk_name = "electrobun-sdk",
            .sdk_version = supported_sdk_abi_version,
        },
        .core = .{
            .url = "https://releases.example.test/core.tar.gz",
            .sha256 = checksum,
            .size = 1,
        },
        .cef = null,
    };

    try validateNativeDevkitIdentity(io, allocator, root, selection);
    try std.testing.expectError(
        error.ElectrobunDevkitLayoutMissing,
        validateCoreInstallation(io, allocator, root, selection),
    );
    try std.testing.expectEqual(
        InstallationStatus.invalid,
        try installationStatus(io, allocator, root, .core, selection),
    );

    try tmp.dir.createDirPath(io, "missing/main.js");
    try std.testing.expectError(
        error.ElectrobunDevkitLayoutInvalid,
        validateCoreInstallation(io, allocator, root, selection),
    );
    try std.testing.expectEqual(
        InstallationStatus.invalid,
        try installationStatus(io, allocator, root, .core, selection),
    );
}

fn createTestCoreInstallation(io: std.Io, allocator: std.mem.Allocator, root: []const u8) !void {
    return createTestCoreInstallationFor(io, allocator, root, .{});
}

fn createTestCoreInstallationFor(io: std.Io, allocator: std.mem.Allocator, root: []const u8, build_target: Target) !void {
    try std.Io.Dir.cwd().createDirPath(io, root);
    const with_os = try std.mem.replaceOwned(u8, allocator, test_core_manifest_template, "__OS__", build_target.osName());
    const manifest = try std.mem.replaceOwned(u8, allocator, with_os, "__ARCH__", build_target.archName());
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(allocator, &.{ root, native_devkit_manifest_file_name }),
        .data = manifest,
    });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, manifest, .{});
    try materializeTestLayout(io, allocator, root, try jsonObject(parsed, "layout"));
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = try markerPath(allocator, root, .core),
        .data = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n",
    });
}

fn materializeTestLayout(io: std.Io, allocator: std.mem.Allocator, root: []const u8, layout: std.json.Value) !void {
    var fields = layout.object.iterator();
    while (fields.next()) |field| {
        const value = field.value_ptr.*;
        if (value == .object) {
            try materializeTestLayout(io, allocator, root, value);
        } else if (value == .string and std.mem.startsWith(u8, value.string, "missing/")) {
            const path = try std.fs.path.join(allocator, &.{ root, value.string });
            const is_directory = std.mem.eql(u8, field.key_ptr.*, "root") or
                std.mem.eql(u8, field.key_ptr.*, "preload") or
                std.mem.eql(u8, field.key_ptr.*, "collection");
            if (is_directory) {
                try std.Io.Dir.cwd().createDirPath(io, path);
            } else {
                try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
                try std.Io.Dir.cwd().writeFile(io, .{
                    .sub_path = path,
                    .data = if (std.mem.endsWith(u8, path, "go.mod")) "module electrobun\n" else "fixture\n",
                });
            }
        }
    }
}

const CachedInstallationContext = struct {
    root: []const u8,
    kind: Kind = .core,
    version: []const u8 = "2.0.0",
    offline: bool = true,
    done: std.Io.Event = .unset,
    failure: ?anyerror = null,
    reused: bool = false,

    fn run(context: *@This()) void {
        const io = std.testing.io;
        defer context.done.set(io);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const writer = lockForInstallation(io, arena.allocator(), context.root, context.kind, context.version, context.offline) catch |err| {
            context.failure = err;
            return;
        };
        if (writer) |lock| lock.close(io);
        context.reused = writer == null;
    }
};

fn checkWhileCoreIsLeased(allocator: std.mem.Allocator, context: *CachedInstallationContext) !void {
    if (builtin.single_threaded) return error.SkipZigTest;
    const io = std.testing.io;
    const lock_path = try std.mem.concat(allocator, u8, &.{ context.root, ".lock" });
    try store_locks.initializePersistentFile(io, lock_path);
    const app_lease = try file_locks.openBlocking(io, std.Io.Dir.cwd(), lock_path, .read_write, .shared);
    var waiter: ?std.Thread = null;
    defer {
        // If a regression blocks on exclusive access, release this fixture's
        // lease before joining so the test fails with a timeout, not a hang.
        app_lease.close(io);
        if (waiter) |thread| thread.join();
    }
    waiter = try std.Thread.spawn(.{}, CachedInstallationContext.run, .{context});
    try context.done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    waiter.?.join();
    waiter = null;
    try std.testing.expect((try store_locks.tryAcquireObjectExclusive(io, allocator, context.root)) == null);
}

test "cached Electrobun core is reusable while an app holds its shared lease" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixture = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    const root = try std.fs.path.join(allocator, &.{ fixture, "core" });
    try createTestCoreInstallation(io, allocator, root);

    for ([_]bool{ false, true }) |offline| {
        var context: CachedInstallationContext = .{ .root = root, .offline = offline };
        try checkWhileCoreIsLeased(allocator, &context);
        if (context.failure) |err| return err;
        try std.testing.expect(context.reused);
    }
}

test "leased Electrobun offline validation rejects wrong versions damaged layouts and missing markers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixture = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    const root = try std.fs.path.join(allocator, &.{ fixture, "core" });
    try createTestCoreInstallation(io, allocator, root);

    var wrong_version: CachedInstallationContext = .{ .root = root, .version = "2.0.1" };
    try checkWhileCoreIsLeased(allocator, &wrong_version);
    try std.testing.expectEqual(error.ElectrobunReleaseInvalid, wrong_version.failure.?);

    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(allocator, &.{ root, "missing", "main.js" }));
    var damaged: CachedInstallationContext = .{ .root = root };
    try checkWhileCoreIsLeased(allocator, &damaged);
    try std.testing.expectEqual(error.ElectrobunReleaseInvalid, damaged.failure.?);

    try std.Io.Dir.cwd().deleteFile(io, try markerPath(allocator, root, .core));
    var missing: CachedInstallationContext = .{ .root = root };
    try checkWhileCoreIsLeased(allocator, &missing);
    try std.testing.expectEqual(error.ElectrobunReleaseNotInstalled, missing.failure.?);
}

test "missing Electrobun core requires an exclusive installation lock" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fixture = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    const root = try std.fs.path.join(allocator, &.{ fixture, "core" });
    const writer = (try lockForInstallation(io, allocator, root, .core, "2.0.0", false)).?;
    defer writer.close(io);
    const lock_path = try std.mem.concat(allocator, u8, &.{ root, ".lock" });
    try std.testing.expectError(error.WouldBlock, file_locks.openNonblocking(io, std.Io.Dir.cwd(), lock_path, .read_write, .shared));
}

test "cross architecture Electrobun artifacts validate target URLs and cached manifests" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cross: Target = .{ .arch = if (builtin.cpu.arch == .aarch64) .x86_64 else .aarch64 };
    const base_url = "https://releases.example.test";
    const version = "2.0.0";
    const index = try validIndexJsonFor(allocator, base_url, version, cross);
    const platform = try cross.platformKey();
    const selection = try parseArtifactIndexFor(allocator, index, base_url, version, platform, cross);
    try std.testing.expectEqual(cross.arch, selection.target.arch);
    try std.testing.expectEqualStrings(cross.archName(), selection.target_arch);
    try std.testing.expectError(error.ElectrobunArtifactTargetMismatch, parseArtifactIndexFor(allocator, index, base_url, version, platform, .{}));
    const wrong_url = try std.mem.replaceOwned(u8, allocator, index, try artifactUrlFor(allocator, base_url, version, .core, cross), try artifactUrl(allocator, base_url, version, .core));
    try std.testing.expectError(error.UntrustedElectrobunArtifactUrl, parseArtifactIndexFor(allocator, wrong_url, base_url, version, platform, cross));

    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    try createTestCoreInstallationFor(io, allocator, root, cross);
    try std.testing.expectEqual(InstallationStatus.valid, try localInstallationStatusFor(io, allocator, root, .core, version, cross));
    try std.testing.expectEqual(InstallationStatus.invalid, try localInstallationStatus(io, allocator, root, .core, version));
    try validateCoreInstallation(io, allocator, root, selection);
    try std.testing.expect((try lockForInstallationFor(io, allocator, root, .core, version, true, cross)) == null);
    try std.testing.expectError(error.ElectrobunReleaseInvalid, lockForInstallation(io, allocator, root, .core, version, true));
}
