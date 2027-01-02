//! `<out> <options> <root> [<name> <path>]...`: a build's options as a Zig file, its values as they are in
//! `options` and each named path as the build gives it here, absolute. Zig's own options step writes a
//! path from the directory the build was started in, and a program that starts in another finds nothing
//! there. `root`, where the package is, is in the file so that a package moved with its cache is not
//! answered with the paths it had. Std alone.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 4 or args.len % 2 != 0) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    const values = try cwd.readFileAlloc(init.io, args[2], a, .limited(16 << 20));
    var file = try cwd.createFile(init.io, args[1], .{});
    defer file.close(init.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(init.io, &buffer);
    const out = &writer.interface;
    try out.print("//! Made for {f}.\n", .{std.zig.fmtString(args[3])});
    try out.writeAll(values);
    var at: usize = 4;
    while (at < args.len) : (at += 2) {
        try out.print("pub const {f}: []const u8 = \"{f}\";\n", .{ std.zig.fmtId(args[at]), std.zig.fmtString(args[at + 1]) });
    }
    try out.flush();
}
