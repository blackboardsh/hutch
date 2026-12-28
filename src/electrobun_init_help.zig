const std = @import("std");

// Both the launcher and a directly invoked engine can answer before consulting
// project pins, resolving a runtime or fetching the template catalog.
pub fn printIfRequested(io: std.Io, args: []const [:0]const u8) !bool {
    if (args.len < 3 or !std.mem.eql(u8, args[0], "electrobun") or !std.mem.eql(u8, args[1], "init")) return false;
    for (args[2..]) |arg| {
        if (!std.mem.eql(u8, arg, "--help") and !std.mem.eql(u8, arg, "-h")) continue;
        try std.Io.File.stdout().writeStreamingAll(io,
            \\Create an Electrobun desktop app.
            \\
            \\Usage: hutch electrobun init [project-name] [options]
            \\
            \\Run without arguments to choose a main process and template.
            \\Example: hutch electrobun init my-app
            \\
            \\  --template=<id>          Skip the template picker
            \\  --channel=stable|beta    Choose the template catalog
            \\  --beta                   Use the beta catalog
            \\  --skip-install           Skip the project's install task
            \\  -h, --help               Show this help
            \\
            \\The catalog follows the active channel (normally stable for hutch, beta for hutch-canary).
            \\Creating a project requires network access and prepares the devkit.
            \\
        );
        return true;
    }
    return false;
}
