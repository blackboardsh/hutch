const std = @import("std");
const release_store = @import("release_store");

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    _ = args.next();
    const url = args.next() orelse return error.MissingUrl;
    const path = args.next() orelse return error.MissingOutput;
    const bytes = try release_store.fetchBytes(init, allocator, url, 4096);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = bytes });
}
