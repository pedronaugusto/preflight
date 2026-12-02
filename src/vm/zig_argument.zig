//! `<zig> <library>`: a run given the build's Zig (`.zig_exe`) and its library (`.zig_lib`)
//! runs that Zig where the run runs. Under `-Dci-vm` it is the machine's own build of the
//! pinned version (vm.zig's `guestZig`), not the host's, which ended InvalidExe on both
//! machines (glint-0.8's soundness suite). It reports its version, this program's own, and the
//! library holds std.
const std = @import("std");
const builtin = @import("builtin");
const ensign = @import("ensign");
const conduit = @import("conduit");

const Arguments = struct {
    zig: []const u8,
    library: []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .name = "preflight-zig-argument",
        .about = "Check that the run's Zig runs where the run does, and its library holds std",
        .options = .{ .zig = .{ .positional = true, .hint = .file, .help = "The build's Zig, as a run is given it" }, .library = .{ .positional = true, .hint = .directory, .help = "Its library" } },
    };
};

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const args = ensign.parseOrExit(Arguments, init);
    const stderr = std.Io.File.stderr();
    const ran = version(a, io, args.zig) catch |err| {
        try stderr.writeStreamingAll(io, try a.print("zig argument: {s} does not run here ({t}): the run was given another machine's Zig\n", .{ args.zig, err }));
        return 1;
    };
    const said = std.mem.trimEnd(u8, ran.stdout(), "\r\n");
    if (!conduit.succeeded(ran.term()) or !std.mem.eql(u8, said, builtin.zig_version_string)) {
        try stderr.writeStreamingAll(io, try a.print("zig argument: {s} version ended {any} and printed \"{s}\" ({s}); this program was built by Zig {s}\n", .{ args.zig, ran.term(), said, ran.stderr(), builtin.zig_version_string }));
        return 1;
    }
    std.Io.Dir.cwd().access(io, try std.Io.Dir.path.join(a, &.{ args.library, "std", "std.zig" }), .{}) catch |err| {
        try stderr.writeStreamingAll(io, try a.print("zig argument: the library {s} holds no std/std.zig ({t})\n", .{ args.library, err }));
        return 1;
    };
    return 0;
}

/// `zig version` run where this program runs, its output collected.
fn version(a: std.mem.Allocator, io: std.Io, zig: []const u8) !conduit.Child.Output {
    var child = try conduit.Child.spawn(a, io, .{ .argv = &.{ zig, "version" }, .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .pipe } } });
    defer child.deinit(io);
    return child.output(a, io, .{});
}
