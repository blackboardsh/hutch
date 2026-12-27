//! Optional installer input, stored beside version.json. Select fields rather
//! than serializing app metadata (which may contain private build settings).
const std = @import("std");

const Association = struct {
    name: []const u8,
    ext: []const []const u8 = &.{},
    mimeTypes: []const []const u8 = &.{},
    role: enum { Viewer, Editor, Shell, None } = .Viewer,
    rank: enum { Owner, Default, Alternate, None } = .Default,
};

const App = struct {
    urlSchemes: []const []const u8 = &.{},
    fileAssociations: []const Association = &.{},
};

fn validToken(value: []const u8, extra: []const u8) bool {
    if (value.len == 0 or value.len > 127 or !std.ascii.isAlphanumeric(value[0])) return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, extra, c) == null) return false;
    return true;
}

// Validate before creating the archive. The installer rechecks the same
// bounds independently because a payload need not have been built by Hutch.
fn validate(app: App) !void {
    var count = app.urlSchemes.len;
    for (app.urlSchemes) |scheme| {
        if (!validToken(scheme, "+-.") or !std.ascii.isAlphabetic(scheme[0])) return error.InvalidUrlScheme;
    }
    for (app.fileAssociations) |assoc| {
        if (assoc.name.len == 0 or assoc.name.len > 512) return error.InvalidFileTypeName;
        for (assoc.name) |c| if (std.ascii.isControl(c)) return error.InvalidFileTypeName;
        for (assoc.ext) |ext| {
            if (!validToken(ext, "+-_.") or ext[ext.len - 1] == '.') return error.InvalidFileExtension;
        }
        for (assoc.mimeTypes) |mime| {
            const sep = std.mem.indexOfScalar(u8, mime, '/') orelse return error.InvalidMimeType;
            if (!validToken(mime[0..sep], "!#$&^_-.+") or !validToken(mime[sep + 1 ..], "!#$&^_-.+") or
                std.ascii.eqlIgnoreCase(mime[0..sep], "x-scheme-handler")) return error.InvalidMimeType;
        }
        count += assoc.ext.len + assoc.mimeTypes.len;
    }
    if (count > 256 or app.fileAssociations.len > 256) return error.TooManyLaunchAssociations;
}

const filename = "launch-associations.json";

pub fn write(allocator: std.mem.Allocator, io: std.Io, os: std.Target.Os.Tag, root: std.json.Value, resources: []const u8) !void {
    if (os != .windows and os != .linux) return;
    const value = root.object.get("app") orelse return;
    if (value != .object or (!value.object.contains("urlSchemes") and !value.object.contains("fileAssociations"))) return;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app = try std.json.parseFromValueLeaky(App, a, value, .{ .ignore_unknown_fields = true });
    if (app.urlSchemes.len == 0 and app.fileAssociations.len == 0) return;
    try validate(app);
    const data = try std.json.Stringify.valueAlloc(a, .{
        .schemaVersion = @as(u32, 1),
        .urlSchemes = app.urlSchemes,
        .fileAssociations = app.fileAssociations,
    }, .{});
    if (data.len > 64 * 1024) return error.LaunchAssociationsTooLarge;
    const path = try std.fs.path.join(a, &.{ resources, filename });
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

test "launch associations emit only installer metadata for Linux and Windows" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"app":{"name":"Example","private":"exclude","urlSchemes":["app+test"],"fileAssociations":[
        \\  {"name":"絵 & Photos","ext":["photo"],"mimeTypes":["image/x-photo"],"role":"Editor","rank":"Alternate","icon":"exclude"},
        \\  {"name":"Book","ext":["book"]}
        \\]}}
    , .{});
    for ([_]std.Target.Os.Tag{ .linux, .windows }) |os| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(io, "Resources 文書", .default_dir);
        const resources = try tmp.dir.realPathFileAlloc(io, "Resources 文書", a);
        try write(a, io, os, root, resources);
        const bytes = try tmp.dir.readFileAlloc(io, "Resources 文書/" ++ filename, a, .limited(4096));
        try std.testing.expect(std.mem.indexOf(u8, bytes, "exclude") == null);
        const result = (try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{})).object;
        try std.testing.expectEqual(1, result.get("schemaVersion").?.integer);
        try std.testing.expectEqualStrings("app+test", result.get("urlSchemes").?.array.items[0].string);
        const types = result.get("fileAssociations").?.array.items;
        try std.testing.expectEqualStrings("絵 & Photos", types[0].object.get("name").?.string);
        try std.testing.expectEqualStrings("photo", types[0].object.get("ext").?.array.items[0].string);
        try std.testing.expectEqualStrings("image/x-photo", types[0].object.get("mimeTypes").?.array.items[0].string);
        try std.testing.expectEqualStrings("Editor", types[0].object.get("role").?.string);
        try std.testing.expectEqualStrings("Alternate", types[0].object.get("rank").?.string);
        try std.testing.expectEqualStrings("Viewer", types[1].object.get("role").?.string);
    }
}

test "launch associations skip macOS and empty configs, reject unsafe handlers before packaging" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bad_scheme = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"app":{"urlSchemes":["tool;bad"]}}
    , .{});
    try write(a, io, .macos, bad_scheme, path);
    try std.testing.expectError(error.InvalidUrlScheme, write(a, io, .linux, bad_scheme, path));
    const bad_ext = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"app":{"fileAssociations":[{"name":"Bad","ext":["../txt"]}]}}
    , .{});
    try std.testing.expectError(error.InvalidFileExtension, write(a, io, .windows, bad_ext, path));
    for ([_][]const u8{ "{\"app\":{}}", "{\"app\":{\"fileAssociations\":[],\"urlSchemes\":[]}}" }) |input| {
        try write(a, io, .linux, try std.json.parseFromSliceLeaky(std.json.Value, a, input, .{}), path);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, filename, .{}));
}
