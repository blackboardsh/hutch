const std = @import("std");
const builtin = @import("builtin");

pub const Config = struct {
    provider: enum { certificate_store, azure },
    certificate_thumbprint: ?[]const u8 = null,
    certificate_store: []const u8 = "My",
    machine_store: bool = false,
    endpoint: ?[]const u8 = null,
    account_name: ?[]const u8 = null,
    certificate_profile_name: ?[]const u8 = null,
    signtool_path: ?[]const u8 = null,
    dlib_path: ?[]const u8 = null,
    timestamp_server: ?[]const u8 = "http://timestamp.digicert.com",
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    project_root: []const u8,
};

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(name) else null;
}

fn string(value: std.json.Value, name: []const u8) !?[]const u8 {
    const v = field(value, name) orelse return null;
    if (v != .string or std.mem.trim(u8, v.string, " \t\r\n").len == 0 or
        std.mem.indexOfScalar(u8, v.string, 0) != null) return error.InvalidWindowsSigningConfig;
    return v.string;
}

fn boolean(value: std.json.Value, name: []const u8, default: bool) !bool {
    const v = field(value, name) orelse return default;
    if (v != .bool) return error.InvalidWindowsSigningConfig;
    return v.bool;
}

/// The config is ignored for dev and non-Windows builds. Enabled release
/// signing is strict: a misspelled or incomplete provider never emits unsigned files.
pub fn parse(root: std.json.Value, enabled_platform: bool) !?Config {
    if (!enabled_platform) return null;
    const build = field(root, "build") orelse return null;
    const win = field(build, "win") orelse return null;
    if (!try boolean(win, "codesign", false)) return null;
    const signing = field(win, "signing") orelse return error.InvalidWindowsSigningConfig;
    const provider = try string(signing, "provider") orelse return error.InvalidWindowsSigningConfig;
    var result: Config = undefined;
    if (std.mem.eql(u8, provider, "certificateStore")) {
        result = .{ .provider = .certificate_store };
        const thumbprint = try string(signing, "certificateThumbprint") orelse return error.InvalidWindowsSigningConfig;
        if (thumbprint.len != 40) return error.InvalidWindowsSigningConfig;
        for (thumbprint) |c| if (!std.ascii.isHex(c)) return error.InvalidWindowsSigningConfig;
        result.certificate_thumbprint = thumbprint;
        result.certificate_store = try string(signing, "certificateStore") orelse "My";
        result.machine_store = try boolean(signing, "machineStore", false);
        for ([_][]const u8{ "endpoint", "accountName", "certificateProfileName", "dlibPath" }) |key| {
            if (field(signing, key) != null) return error.InvalidWindowsSigningConfig;
        }
    } else if (std.mem.eql(u8, provider, "azure")) {
        result = .{ .provider = .azure, .timestamp_server = "http://timestamp.acs.microsoft.com" };
        result.endpoint = try string(signing, "endpoint") orelse return error.InvalidWindowsSigningConfig;
        if (!std.mem.startsWith(u8, result.endpoint.?, "https://")) return error.InvalidWindowsSigningConfig;
        result.account_name = try string(signing, "accountName") orelse return error.InvalidWindowsSigningConfig;
        result.certificate_profile_name = try string(signing, "certificateProfileName") orelse return error.InvalidWindowsSigningConfig;
        result.dlib_path = try string(signing, "dlibPath");
        for ([_][]const u8{ "certificateThumbprint", "certificateStore", "machineStore" }) |key| {
            if (field(signing, key) != null) return error.InvalidWindowsSigningConfig;
        }
    } else return error.InvalidWindowsSigningConfig;
    result.signtool_path = try string(signing, "signtoolPath");
    if (field(signing, "timestampServer")) |timestamp| {
        if (timestamp == .bool and !timestamp.bool) {
            result.timestamp_server = null;
        } else {
            result.timestamp_server = try string(signing, "timestampServer") orelse return error.InvalidWindowsSigningConfig;
            if (!std.mem.startsWith(u8, result.timestamp_server.?, "http://") and
                !std.mem.startsWith(u8, result.timestamp_server.?, "https://")) return error.InvalidWindowsSigningConfig;
        }
    }
    return result;
}

fn exists(runtime: Runtime, path: []const u8) bool {
    std.Io.Dir.cwd().access(runtime.io, path, .{}) catch return false;
    return true;
}

fn absolute(runtime: Runtime, path: []const u8) ![]const u8 {
    return std.fs.path.resolve(runtime.allocator, &.{ runtime.project_root, path });
}

fn configuredPath(runtime: Runtime, configured: ?[]const u8, environment: []const u8) !?[]const u8 {
    const path = configured orelse runtime.environ.get(environment) orelse return null;
    if (path.len == 0) return null;
    const resolved = try absolute(runtime, path);
    if (!exists(runtime, resolved)) return error.WindowsSigningToolNotFound;
    return resolved;
}

fn sdkVersionNewer(_: void, a: []const u8, b: []const u8) bool {
    var left = std.mem.splitScalar(u8, a, '.');
    var right = std.mem.splitScalar(u8, b, '.');
    while (left.next()) |part| {
        const other = right.next() orelse return true;
        const n = std.fmt.parseInt(u32, part, 10) catch return std.mem.order(u8, a, b) == .gt;
        const m = std.fmt.parseInt(u32, other, 10) catch return std.mem.order(u8, a, b) == .gt;
        if (n != m) return n > m;
    }
    return false;
}

/// SDK selection follows the tool host, not the architecture of the app being signed.
pub fn resolveSignTool(runtime: Runtime, config: Config) ![]const u8 {
    if (try configuredPath(runtime, config.signtool_path, "ELECTROBUN_WINDOWS_SIGNTOOL")) |path| return path;
    var paths = std.mem.splitScalar(u8, runtime.environ.get("PATH") orelse "", ';');
    while (paths.next()) |entry| {
        const clean = std.mem.trim(u8, entry, "\"");
        if (clean.len == 0) continue;
        const candidate = try std.fs.path.join(runtime.allocator, &.{ clean, "signtool.exe" });
        if (exists(runtime, candidate)) return candidate;
    }
    const program_files = runtime.environ.get("ProgramFiles(x86)") orelse "C:\\Program Files (x86)";
    const sdk = try std.fs.path.join(runtime.allocator, &.{ program_files, "Windows Kits", "10", "bin" });
    var dir = std.Io.Dir.openDirAbsolute(runtime.io, sdk, .{ .iterate = true }) catch return error.WindowsSignToolNotFound;
    defer dir.close(runtime.io);
    var versions: std.ArrayList([]const u8) = .empty;
    var iter = dir.iterate();
    while (try iter.next(runtime.io)) |entry| {
        if (entry.kind == .directory and std.mem.startsWith(u8, entry.name, "10."))
            try versions.append(runtime.allocator, try runtime.allocator.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, versions.items, {}, sdkVersionNewer);
    const hosts: []const []const u8 = switch (builtin.cpu.arch) {
        .aarch64 => &.{ "arm64", "x64", "x86" },
        .x86_64 => &.{ "x64", "x86" },
        else => &.{"x86"},
    };
    for (versions.items) |version| for (hosts) |host| {
        const path = try std.fs.path.join(runtime.allocator, &.{ sdk, version, host, "signtool.exe" });
        if (exists(runtime, path)) return path;
    };
    return error.WindowsSignToolNotFound;
}

pub fn preflight(runtime: Runtime, config: Config) !void {
    _ = try resolveSignTool(runtime, config);
    if (config.provider == .azure) {
        _ = try configuredPath(runtime, config.dlib_path, "ELECTROBUN_WINDOWS_SIGNING_DLIB") orelse
            return error.WindowsSigningDlibRequired;
    }
}

/// Check PE headers instead of extensions: the bundled uninstall manager has no extension.
pub fn isPeFile(io: std.Io, path: []const u8) !bool {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return false;
    var dos: [64]u8 = undefined;
    if (try file.readPositionalAll(io, &dos, 0) != dos.len or !std.mem.eql(u8, dos[0..2], "MZ")) return false;
    const offset = std.mem.readInt(u32, dos[60..64], .little);
    if (offset < dos.len) return false;
    var pe: [26]u8 = undefined;
    if (try file.readPositionalAll(io, &pe, offset) != pe.len or !std.mem.eql(u8, pe[0..4], "PE\x00\x00")) return false;
    const magic = std.mem.readInt(u16, pe[24..26], .little);
    return magic == 0x10b or magic == 0x20b;
}

pub fn signArguments(allocator: std.mem.Allocator, config: Config, tool: []const u8, dlib: ?[]const u8, metadata: ?[]const u8, target: []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(allocator, &.{ tool, "sign", "/v", "/fd", "SHA256" });
    switch (config.provider) {
        .certificate_store => {
            try argv.appendSlice(allocator, &.{ "/sha1", config.certificate_thumbprint.?, "/s", config.certificate_store });
            if (config.machine_store) try argv.append(allocator, "/sm");
        },
        .azure => try argv.appendSlice(allocator, &.{ "/dlib", dlib.?, "/dmdf", metadata.? }),
    }
    if (config.timestamp_server) |server| try argv.appendSlice(allocator, &.{ "/tr", server, "/td", "SHA256" });
    try argv.append(allocator, target);
    return argv.toOwnedSlice(allocator);
}

pub fn azureMetadata(allocator: std.mem.Allocator, config: Config) ![]const u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .Endpoint = config.endpoint.?,
        .CodeSigningAccountName = config.account_name.?,
        .CertificateProfileName = config.certificate_profile_name.?,
    }, .{});
}

fn run(runtime: Runtime, argv: []const []const u8) !void {
    const result = try std.process.run(runtime.allocator, runtime.io, .{
        .argv = argv,
        .cwd = .{ .path = runtime.project_root },
        .environ_map = runtime.environ,
        .create_no_window = true,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer runtime.allocator.free(result.stdout);
    defer runtime.allocator.free(result.stderr);
    const success = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!success) {
        std.debug.print("hutch electrobun: Windows signing command failed ({s})\n{s}\n{s}\n", .{ argv[1], result.stdout, result.stderr });
        return error.WindowsSigningFailed;
    }
}

pub fn signFile(runtime: Runtime, config: Config, build_root: []const u8, target: []const u8) !void {
    const tool = try resolveSignTool(runtime, config);
    const metadata_path = try std.fs.path.join(runtime.allocator, &.{ build_root, ".hutch-azure-signing.json" });
    defer if (config.provider == .azure) std.Io.Dir.cwd().deleteFile(runtime.io, metadata_path) catch {};
    var dlib: ?[]const u8 = null;
    if (config.provider == .azure) {
        dlib = try configuredPath(runtime, config.dlib_path, "ELECTROBUN_WINDOWS_SIGNING_DLIB") orelse return error.WindowsSigningDlibRequired;
        try std.Io.Dir.cwd().writeFile(runtime.io, .{ .sub_path = metadata_path, .data = try azureMetadata(runtime.allocator, config) });
    }
    // Some SIP providers select by extension. Signing a temporary .exe also
    // covers extensionless uninstall and .node files without changing shipped names.
    const ordinary_extension = std.ascii.endsWithIgnoreCase(target, ".exe") or std.ascii.endsWithIgnoreCase(target, ".dll") or std.ascii.endsWithIgnoreCase(target, ".msix");
    const temporary = try std.fs.path.join(runtime.allocator, &.{ build_root, ".hutch-signing-target.exe" });
    const sign_path = if (ordinary_extension) target else temporary;
    defer if (!ordinary_extension) std.Io.Dir.cwd().deleteFile(runtime.io, temporary) catch {};
    if (!ordinary_extension) try std.Io.Dir.cwd().copyFile(target, std.Io.Dir.cwd(), temporary, runtime.io, .{});
    try run(runtime, try signArguments(runtime.allocator, config, tool, dlib, metadata_path, sign_path));
    // /tw makes a missing requested timestamp a nonzero warning, which is fatal.
    if (config.timestamp_server != null) {
        try run(runtime, &.{ tool, "verify", "/pa", "/all", "/v", "/tw", sign_path });
    } else {
        try run(runtime, &.{ tool, "verify", "/pa", "/all", "/v", sign_path });
    }
    if (!ordinary_extension) try std.Io.Dir.cwd().copyFile(temporary, std.Io.Dir.cwd(), target, runtime.io, .{});
    std.debug.print("signed Windows binary: {s}\n", .{target});
}

pub fn signBundle(runtime: Runtime, config: Config, build_root: []const u8, bundle_root: []const u8) !void {
    var root = try std.Io.Dir.openDirAbsolute(runtime.io, bundle_root, .{ .iterate = true });
    defer root.close(runtime.io);
    var walker = try root.walk(runtime.allocator);
    defer walker.deinit();
    var targets: std.ArrayList([]const u8) = .empty;
    defer targets.deinit(runtime.allocator);
    while (try walker.next(runtime.io)) |entry| {
        if (entry.kind != .file) continue;
        const path = try std.fs.path.join(runtime.allocator, &.{ bundle_root, entry.path });
        if (try isPeFile(runtime.io, path)) try targets.append(runtime.allocator, path);
    }
    std.mem.sort([]const u8, targets.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    for (targets.items) |path| try signFile(runtime, config, build_root, path);
}

test "Windows signing rejects incomplete and contradictory providers" {
    const allocator = std.testing.allocator;
    const invalid = [_][]const u8{
        "{\"build\":{\"win\":{\"codesign\":\"true\"}}}",
        "{\"build\":{\"win\":{\"codesign\":true}}}",
        "{\"build\":{\"win\":{\"codesign\":true,\"signing\":{\"provider\":\"pfx\"}}}}",
        "{\"build\":{\"win\":{\"codesign\":true,\"signing\":{\"provider\":\"certificateStore\",\"certificateThumbprint\":\"no\"}}}}",
        "{\"build\":{\"win\":{\"codesign\":true,\"signing\":{\"provider\":\"azure\",\"endpoint\":\"http://bad\",\"accountName\":\"a\",\"certificateProfileName\":\"p\"}}}}",
        "{\"build\":{\"win\":{\"codesign\":true,\"signing\":{\"provider\":\"azure\",\"endpoint\":\"https://example.com\",\"accountName\":\"a\",\"certificateProfileName\":\"p\",\"machineStore\":false}}}}",
        "{\"build\":{\"win\":{\"codesign\":true,\"signing\":{\"provider\":\"azure\",\"endpoint\":\"https://example.com\",\"accountName\":\"a\",\"certificateProfileName\":\"p\",\"timestampServer\":true}}}}",
    };
    for (invalid) |json| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidWindowsSigningConfig, parse(parsed.value, true));
        try std.testing.expectEqual(@as(?Config, null), try parse(parsed.value, false));
    }
}

test "Windows signing certificate store commands use explicit identity and optional timestamps" {
    const allocator = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"build":{"win":{"codesign":true,"signing":{"provider":"certificateStore","certificateThumbprint":"0123456789abcdef0123456789abcdef01234567","machineStore":true,"timestampServer":false}}}}
    , .{});
    defer parsed.deinit();
    const config = (try parse(parsed.value, true)).?;
    try std.testing.expect(config.timestamp_server == null);
    const argv = try signArguments(allocator, config, "signtool.exe", null, null, "quoted app.exe");
    defer allocator.free(argv);
    try std.testing.expectEqualSlices([]const u8, &.{ "signtool.exe", "sign", "/v", "/fd", "SHA256", "/sha1", config.certificate_thumbprint.?, "/s", "My", "/sm", "quoted app.exe" }, argv);
}

test "Windows Azure signing serializes metadata and supplies timestamp and plugin" {
    const allocator = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"build":{"win":{"codesign":true,"signing":{"provider":"azure","endpoint":"https://eus.codesigning.azure.net","accountName":"account","certificateProfileName":"profile"}}}}
    , .{});
    defer parsed.deinit();
    const config = (try parse(parsed.value, true)).?;
    const metadata = try azureMetadata(allocator, config);
    defer allocator.free(metadata);
    try std.testing.expectEqualStrings("{\"Endpoint\":\"https://eus.codesigning.azure.net\",\"CodeSigningAccountName\":\"account\",\"CertificateProfileName\":\"profile\"}", metadata);
    const argv = try signArguments(allocator, config, "tool", "plugin.dll", "meta.json", "file.exe");
    defer allocator.free(argv);
    try std.testing.expectEqualSlices([]const u8, &.{ "tool", "sign", "/v", "/fd", "SHA256", "/dlib", "plugin.dll", "/dmdf", "meta.json", "/tr", "http://timestamp.acs.microsoft.com", "/td", "SHA256", "file.exe" }, argv);
}

test "Windows signing discovers extensionless PE files and ignores non-PE content" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [128]u8 = @splat(0);
    @memcpy(bytes[0..2], "MZ");
    std.mem.writeInt(u32, bytes[60..64], 64, .little);
    @memcpy(bytes[64..68], "PE\x00\x00");
    std.mem.writeInt(u16, bytes[88..90], 0x20b, .little);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "uninstall", .data = &bytes });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "uninstall" });
    defer std.testing.allocator.free(path);
    try std.testing.expect(try isPeFile(std.testing.io, path));
    std.mem.writeInt(u32, bytes[60..64], 0xffff_ffff, .little);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "uninstall", .data = &bytes });
    try std.testing.expect(!try isPeFile(std.testing.io, path));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "uninstall", .data = "MZ not an executable" });
    try std.testing.expect(!try isPeFile(std.testing.io, path));
}

test "Windows signing explicit tool paths override the environment and fail closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "custom-tool.exe", .data = "tool fixture" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    var environ = std.process.Environ.Map.init(allocator);
    defer environ.deinit();
    try environ.put("ELECTROBUN_WINDOWS_SIGNTOOL", "missing.exe");
    const runtime: Runtime = .{ .allocator = allocator, .io = std.testing.io, .environ = &environ, .project_root = root };
    var config: Config = .{ .provider = .certificate_store, .signtool_path = "custom-tool.exe" };
    try std.testing.expectEqualStrings(try std.fs.path.join(allocator, &.{ root, "custom-tool.exe" }), try resolveSignTool(runtime, config));
    config.signtool_path = null;
    try std.testing.expectError(error.WindowsSigningToolNotFound, resolveSignTool(runtime, config));
    try environ.put("ELECTROBUN_WINDOWS_SIGNTOOL", "custom-tool.exe");
    try std.testing.expectEqualStrings(try std.fs.path.join(allocator, &.{ root, "custom-tool.exe" }), try resolveSignTool(runtime, config));
    config.provider = .azure;
    try std.testing.expectError(error.WindowsSigningDlibRequired, preflight(runtime, config));
}

test "Windows signing remains opt-in" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "{}", "{\"build\":{\"win\":{}}}", "{\"build\":{\"win\":{\"codesign\":false,\"signing\":{\"provider\":\"unconfigured\"}}}}" }) |json| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(?Config, null), try parse(parsed.value, true));
    }
}

test "Windows signing selects SDK versions numerically" {
    try std.testing.expect(sdkVersionNewer({}, "10.0.26100.0", "10.0.9999.0"));
    try std.testing.expect(!sdkVersionNewer({}, "10.0.9999.0", "10.0.26100.0"));
    try std.testing.expect(sdkVersionNewer({}, "10.0.26100.10", "10.0.26100.2"));
    try std.testing.expect(!sdkVersionNewer({}, "10.0.26100.0", "10.0.26100.0"));
}
