// Finder reads the volume root's .DS_Store before showing the installer.
// Build the single-leaf catalog directly in the staging folder so headless
// builds never launch Finder or mount a writable copy of the distribution.
const std = @import("std");
const S = []const u8;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const invalid = error.InvalidDmgLayout;

const Point = struct { x: u32, y: u32 };
const Layout = struct {
    background: S,
    width: u32 = 680,
    height: u32 = 380,
    iconSize: u32 = 96,
    app: ?Point = null,
    applications: ?Point = null,

    fn parse(a: Allocator, value: std.json.Value) !Layout {
        var v = std.json.parseFromValueLeaky(Layout, a, value, .{}) catch return invalid;
        if (v.background.len == 0 or v.width < 320 or v.width > 4096 or v.height < 180 or v.height > 2160 or v.iconSize < 32 or v.iconSize > 128) return invalid;
        const app = v.app orelse Point{ .x = v.width / 4, .y = v.height / 2 - 16 };
        const apps = v.applications orelse Point{ .x = v.width * 3 / 4, .y = v.height / 2 - 16 };
        const radius = (v.iconSize + 1) / 2;
        for ([_]Point{ app, apps }) |p| {
            if (p.x < radius or p.x > v.width - radius or p.y < radius or p.y > v.height - radius - 24) return invalid;
        }
        if (@max(app.x, apps.x) - @min(app.x, apps.x) < v.iconSize and @max(app.y, apps.y) - @min(app.y, apps.y) < v.iconSize + 24) return invalid;
        v.app = app;
        v.applications = apps;
        return v;
    }
};

fn command(a: Allocator, io: std.Io, argv: []const S) !S {
    const result = try std.process.run(a, io, .{
        .argv = argv,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    if (result.term != .exited or result.term.exited != 0) return invalid;
    return result.stdout;
}

fn picture(a: Allocator, io: std.Io, cfg: Layout, root: S, staging: S) !void {
    const path = try std.fs.path.resolve(a, &.{ root, cfg.background });
    const info = try command(a, io, &.{ "/usr/bin/sips", "-g", "format", "-g", "pixelWidth", "-g", "pixelHeight", path });
    var lines = std.mem.tokenizeScalar(u8, info, '\n');
    var width: u32 = 0;
    var height: u32 = 0;
    var supported = false;
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " :\r\t");
        const field = fields.next() orelse continue;
        const val = fields.next() orelse continue;
        if (std.mem.eql(u8, field, "format")) supported = std.mem.eql(u8, val, "png") or std.mem.eql(u8, val, "jpeg");
        if (std.mem.eql(u8, field, "pixelWidth")) width = std.fmt.parseInt(u32, val, 10) catch return invalid;
        if (std.mem.eql(u8, field, "pixelHeight")) height = std.fmt.parseInt(u32, val, 10) catch return invalid;
    }
    if (!supported) return invalid;
    const dpi: S = if (width == cfg.width and height == cfg.height) "72" else if (width == cfg.width * 2 and height == cfg.height * 2) "144" else return invalid;
    const folder = try std.fs.path.join(a, &.{ staging, ".background" });
    try std.Io.Dir.cwd().createDir(io, folder, .default_dir);
    const dest = try std.fs.path.join(a, &.{ folder, "background.tiff" });
    _ = try command(a, io, &.{ "/usr/bin/sips", "-s", "format", "tiff", "-s", "formatOptions", "lzw", "-s", "dpiWidth", dpi, "-s", "dpiHeight", dpi, path, "--out", dest });
}

// Alias Manager v2. The disk hasn't been created, so no filesystem object
// IDs exist yet. Use the volume name and a volume-relative path, never a
// machine-specific path to the staging directory.
fn aliasTag(w: *Writer, id: u16, data: S) !void {
    try w.writeInt(u16, id, .big);
    try w.writeInt(u16, @intCast(data.len), .big);
    try w.writeAll(data);
    if (data.len % 2 != 0) try w.writeByte(0);
}

fn utf16(a: Allocator, text: S) !S {
    const units = try std.unicode.utf8ToUtf16LeAlloc(a, text);
    for (units) |*unit| unit.* = @byteSwap(unit.*);
    return std.mem.sliceAsBytes(units);
}

fn alias(a: Allocator, volume: S) !S {
    if (volume.len == 0 or volume.len > 255) return invalid;
    var data: Writer.Allocating = .init(a);
    const w = &data.writer;
    const name = "background.tiff";
    const short = volume[0..@min(volume.len, 27)];
    try w.splatByteAll(0, 6); // creator + size, patched below
    try w.writeInt(u16, 2, .big);
    try w.writeInt(u16, 0, .big); // file
    try w.writeByte(@intCast(short.len));
    try w.writeAll(short);
    try w.splatByteAll(0, 27 - short.len + 4);
    try w.writeAll("H+\x00\x05\xff\xff\xff\xff");
    try w.writeByte(name.len);
    try w.writeAll(name);
    try w.splatByteAll(0, 63 - name.len);
    try w.writeInt(i32, -1, .big);
    try w.splatByteAll(0, 12);
    try w.writeInt(i32, -1, .big);
    try w.splatByteAll(0, 16);
    std.debug.assert(w.end == 150);
    try aliasTag(w, 0, ".background");
    try aliasTag(w, 2, try std.mem.concat(a, u8, &.{ volume, ":.background:" ++ name }));
    for ([_]S{ name, volume }, 14..) |text, tag| {
        const unicode = try utf16(a, text);
        try w.writeInt(u16, @intCast(tag), .big);
        try w.writeInt(u16, @intCast(unicode.len + 2), .big);
        try w.writeInt(u16, @intCast(unicode.len / 2), .big);
        try w.writeAll(unicode);
    }
    try aliasTag(w, 18, "/.background/" ++ name);
    try aliasTag(w, 19, "/");
    try aliasTag(w, 0xffff, "");
    std.mem.writeInt(u16, w.buffer[4..6], @intCast(w.end), .big);
    return w.buffered();
}

fn plist(a: Allocator, io: std.Io, staging: S, contents: S) !S {
    const path = try std.fs.path.join(a, &.{ staging, ".layout.plist" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = contents });
    const bytes = try command(a, io, &.{ "/usr/bin/plutil", "-convert", "binary1", "-o", "-", path });
    try std.Io.Dir.cwd().deleteFile(io, path);
    return bytes;
}

fn blob(w: *Writer, data: S) !void {
    try w.writeAll("blob");
    try w.writeInt(u32, @intCast(data.len), .big);
    try w.writeAll(data);
}

fn location(a: Allocator, w: *Writer, file: S, point: Point) !void {
    const name = try utf16(a, file);
    try w.writeInt(u32, @intCast(name.len / 2), .big);
    try w.writeAll(name);
    try w.writeAll("Ilocblob");
    try w.writeInt(u32, 16, .big);
    try w.writeInt(u32, point.x, .big);
    try w.writeInt(u32, point.y, .big);
    try w.writeInt(u64, 0xffff_ffff_ffff_0000, .big);
}

// Buddy allocator offsets start after the first 4 bytes. One 32-byte
// superblock, one 2 KiB allocator table, and one 4 KiB leaf suffice for
// two view plists, two view flags and two icon records.
fn finderStore(a: Allocator, cfg: Layout, app_name: S, window: S, icons: S) !S {
    const file = try a.alloc(u8, 4 + 8192);
    @memset(file, 0);
    var w: Writer = .fixed(file);
    try w.writeInt(u32, 1, .big);
    try w.writeAll("Bud1");
    for (0..3) |_| try w.writeInt(u32, 2048, .big);
    const count = 6;
    w.end = 4 + 32;
    for ([_]u32{ 2, 0, count, 1, 4096 }) |n| try w.writeInt(u32, n, .big);
    w.end = 4 + 2048;
    for ([_]u32{ 3, 0, 2048 | 11, 32 | 5, 4096 | 12 }) |n| try w.writeInt(u32, n, .big);
    w.end += (256 - 3) * 4;
    try w.writeInt(u32, 1, .big);
    try w.writeAll("\x04DSDB");
    try w.writeInt(u32, 1, .big);
    for (0..32) |power| {
        const free = (power >= 6 and power < 11) or (power >= 13 and power < 31);
        try w.writeInt(u32, @intFromBool(free), .big);
        if (free) try w.writeInt(u32, @as(u32, 1) << @intCast(power), .big);
    }
    w.end = 4 + 4096;
    try w.writeInt(u32, 0, .big);
    try w.writeInt(u32, count, .big);
    const directory = "\x00\x00\x00\x01\x00.";
    try w.writeAll(directory ++ "bwsp");
    try blob(&w, window);
    try w.writeAll(directory ++ "icvltypeicnv");
    try w.writeAll(directory ++ "icvp");
    try blob(&w, icons);
    try w.writeAll(directory ++ "vSrnlong\x00\x00\x00\x01");
    const app_first = std.ascii.lessThanIgnoreCase(app_name, "Applications");
    if (app_first) try location(a, &w, app_name, cfg.app.?);
    try location(a, &w, "Applications", cfg.applications.?);
    if (!app_first) try location(a, &w, app_name, cfg.app.?);
    return file;
}

pub fn stage(a: Allocator, io: std.Io, config: std.json.Value, root: S, staging: S, volume: S, app_name: S) !void {
    const cfg = try Layout.parse(a, config);
    try picture(a, io, cfg, root, staging);
    // Finder stores the whole window frame but draws the background in
    // the content area. Reserve space for its compact macOS title bar.
    const title_bar = 29;
    const window = try plist(a, io, staging, try std.fmt.allocPrint(a,
        \\<plist version="1.0"><dict>
        \\<key>WindowBounds</key><string>{{{{120, 120}}, {{{d}, {d}}}}}</string>
        \\<key>ContainerShowSidebar</key><false/><key>ShowPathbar</key><false/>
        \\<key>ShowSidebar</key><false/><key>ShowStatusBar</key><false/>
        \\<key>ShowTabView</key><false/><key>ShowToolbar</key><false/>
        \\</dict></plist>
    , .{ cfg.width, cfg.height + title_bar }));
    const ref = try alias(a, volume);
    const encoded = std.base64.standard.Encoder.encode(try a.alloc(u8, std.base64.standard.Encoder.calcSize(ref.len)), ref);
    const icons = try plist(a, io, staging, try std.fmt.allocPrint(a,
        \\<plist version="1.0"><dict>
        \\<key>viewOptionsVersion</key><integer>1</integer>
        \\<key>arrangeBy</key><string>none</string>
        \\<key>backgroundColorRed</key><real>1</real><key>backgroundColorGreen</key><real>1</real>
        \\<key>backgroundColorBlue</key><real>1</real><key>gridOffsetX</key><real>0</real>
        \\<key>gridOffsetY</key><real>0</real><key>gridSpacing</key><real>100</real>
        \\<key>backgroundType</key><integer>2</integer>
        \\<key>backgroundImageAlias</key><data>{s}</data>
        \\<key>iconSize</key><real>{d}</real><key>textSize</key><real>14</real>
        \\<key>labelOnBottom</key><true/><key>showIconPreview</key><true/>
        \\<key>showItemInfo</key><false/><key>scrollPositionX</key><real>0</real>
        \\<key>scrollPositionY</key><real>0</real></dict></plist>
    , .{ encoded, cfg.iconSize }));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ staging, ".DS_Store" }), .data = try finderStore(a, cfg, app_name, window, icons) });
}

test "dmg layout validates icon rectangles and sizes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]S{
        \\{}
        ,
        \\{"background":"a.png","app":{"x":0,"y":95}}
        ,
        \\{"background":"a.png","app":{"x":499,"y":176}}
        ,
        \\{"background":"a.png","applications":{"x":500,"y":310}}
        ,
        \\{"background":"a.png","iconSize":200}
        ,
        \\{"background":"a.png","width":-1}
        ,
    }) |bad| {
        try std.testing.expectError(invalid, Layout.parse(a, try std.json.parseFromSliceLeaky(std.json.Value, a, bad, .{})));
    }
    const basic = try Layout.parse(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"background\":\"a.png\"}", .{}));
    try std.testing.expectEqual(Point{ .x = 170, .y = 174 }, basic.app.?);
}

test "dmg layout builds a Finder catalog with retina artwork" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDir(io, "staging", .default_dir);
    const staging = try std.fs.path.join(a, &.{ root, "staging" });
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x04\x00\x00\x00\xb5\x1c\x0c\x02\x00\x00\x00\x0bIDATx\xdac\xfc\xff\x1f\x00\x03\x03\x02\x00\xef\xa3\x99\x7f\x00\x00\x00\x00IEND\xaeB`\x82";
    try tmp.dir.writeFile(io, .{ .sub_path = "source.png", .data = png });
    const config = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"background":"art.png","width":680,"height":380,"app":{"x":160,"y":174},"applications":{"x":520,"y":174}}
    , .{});
    const art = try std.fs.path.join(a, &.{ root, "art.png" });
    const input = try std.fs.path.join(a, &.{ root, "source.png" });
    try tmp.dir.writeFile(io, .{ .sub_path = "art.png", .data = png });
    try std.testing.expectError(invalid, stage(a, io, config, root, staging, "Hutch Art Test", "App.app"));
    _ = try command(a, io, &.{ "/usr/bin/sips", "-z", "760", "1360", input, "--out", art });
    try stage(a, io, config, root, staging, "Hutch Art Test", "App 🐇.app");
    const catalog = try tmp.dir.readFileAlloc(io, "staging/.DS_Store", a, .limited(16384));
    try std.testing.expect(std.mem.startsWith(u8, catalog, "\x00\x00\x00\x01Bud1"));
    try std.testing.expect(std.mem.indexOf(u8, catalog, "backgroundImageAlias") != null);
    try std.testing.expect(std.mem.indexOf(u8, catalog, "{{120, 120}, {680, 409}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, catalog, "Ilocblob\x00\x00\x00\x10\x00\x00\x00\xa0\x00\x00\x00\xae") != null);
    try std.testing.expect(std.mem.indexOf(u8, catalog, "Ilocblob\x00\x00\x00\x10\x00\x00\x02\x08\x00\x00\x00\xae") != null);
    const tiff = try std.fs.path.join(a, &.{ staging, ".background/background.tiff" });
    const info = try command(a, io, &.{ "/usr/bin/sips", "-g", "dpiWidth", tiff });
    try std.testing.expect(std.mem.indexOf(u8, info, "dpiWidth: 144") != null);

    // A 1x source and an app that sorts *after* Applications.
    try tmp.dir.createDir(io, "single", .default_dir);
    const single = try std.fs.path.join(a, &.{ root, "single" });
    _ = try command(a, io, &.{ "/usr/bin/sips", "-z", "380", "680", "-s", "format", "jpeg", input, "--out", try std.fs.path.join(a, &.{ root, "art.jpg" }) });
    const jpeg = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"background\":\"art.jpg\"}", .{});
    try stage(a, io, jpeg, root, single, "Hutch Art Test", "Zed.app");
    const single_info = try command(a, io, &.{ "/usr/bin/sips", "-g", "dpiWidth", try std.fs.path.join(a, &.{ single, ".background/background.tiff" }) });
    try std.testing.expect(std.mem.indexOf(u8, single_info, "dpiWidth: 72") != null);
}
