// VS_VERSION_INFO blocks use byte lengths, UTF-16 string value lengths
// (including NUL), and DWORD alignment before every value and child.
const std = @import("std");

const Builder = struct {
    words: []u16,
    len: usize = 0,

    fn push(self: *Builder, word: u16) !void {
        if (self.len == self.words.len) return error.VersionResourceTooLarge;
        self.words[self.len] = std.mem.nativeToLittle(u16, word);
        self.len += 1;
    }

    fn text(self: *Builder, value: []const u8) !void {
        if (std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidVersionString;
        if (try std.unicode.calcUtf16LeLen(value) >= self.words.len - self.len) return error.VersionResourceTooLarge;
        self.len += try std.unicode.utf8ToUtf16Le(self.words[self.len..], value);
        try self.push(0);
    }

    fn begin(self: *Builder, key: []const u8, kind: u16, size: u16) !usize {
        if (self.len % 2 != 0) try self.push(0);
        const start = self.len;
        try self.push(0);
        try self.push(size);
        try self.push(kind);
        try self.text(key);
        if (self.len % 2 != 0) try self.push(0);
        return start;
    }

    fn end(self: *Builder, start: usize) void {
        self.words[start] = std.mem.nativeToLittle(u16, @intCast((self.len - start) * 2));
    }

    fn string(self: *Builder, key: []const u8, value: []const u8) !void {
        const start = try self.begin(key, 1, 0);
        const offset = self.len;
        try self.text(value);
        self.words[start + 1] = std.mem.nativeToLittle(u16, @intCast(self.len - offset));
        self.end(start);
    }
};

pub fn encode(words: []u16, name: []const u8, version: []const u8) ![]const u8 {
    var b = Builder{ .words = words[0..@min(words.len, 32767)] };
    const root = try b.begin("VS_VERSION_INFO", 0, 52);
    var parts = std.mem.splitScalar(u8, version[0 .. std.mem.indexOfAny(u8, version, "+-") orelse version.len], '.');
    var numbers: [4]u16 = @splat(0);
    for (&numbers) |*n| n.* = std.fmt.parseUnsigned(u16, parts.next() orelse break, 10) catch 0;
    // VS_FIXEDFILEINFO. Preserve prerelease and build labels in the strings.
    const ms = @as(u32, numbers[0]) << 16 | numbers[1];
    const ls = @as(u32, numbers[2]) << 16 | numbers[3];
    for ([_]u32{ 0xfeef04bd, 0x10000, ms, ls, ms, ls, 0x3f, 0, 0x40004, 1, 0, 0, 0 }) |dword| {
        try b.push(@truncate(dword));
        try b.push(@truncate(dword >> 16));
    }
    const strings = try b.begin("StringFileInfo", 1, 0);
    const table = try b.begin("040904B0", 1, 0);
    try b.string("FileDescription", name);
    try b.string("ProductName", name);
    try b.string("FileVersion", version);
    try b.string("ProductVersion", version);
    b.end(table);
    b.end(strings);
    const vars = try b.begin("VarFileInfo", 1, 0);
    const translation = try b.begin("Translation", 0, 4);
    try b.push(0x409);
    try b.push(1200);
    b.end(translation);
    b.end(vars);
    b.end(root);
    return std.mem.sliceAsBytes(words[0..b.len]);
}

test "app version preserves Unicode and prerelease strings with numeric fixed fields" {
    var buffer: [1024]u16 = undefined;
    const bytes = try encode(&buffer, "試験 🚀", "2.5.31-beta.2");
    try std.testing.expectEqual(bytes.len, std.mem.readInt(u16, bytes[0..2], .little));
    try std.testing.expectEqual(0xfeef04bd, std.mem.readInt(u32, bytes[40..44], .little));
    try std.testing.expectEqual(0x00020005, std.mem.readInt(u32, bytes[48..52], .little));
    try std.testing.expectEqual(0x001f0000, std.mem.readInt(u32, bytes[52..56], .little));
    inline for (.{ "試験 🚀", "2.5.31-beta.2" }) |value| {
        try std.testing.expectEqual(2, std.mem.count(u8, bytes, std.mem.sliceAsBytes(std.unicode.utf8ToUtf16LeStringLiteral(value))));
    }
    try std.testing.expectError(error.VersionResourceTooLarge, encode(buffer[0..100], "app", "1"));
}
