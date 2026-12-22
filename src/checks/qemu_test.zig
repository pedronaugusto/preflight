//! The machines' QEMU as preflight-vm starts it (`vm/qemu.zig`), with a program in its place
//! that never ends of itself.
const std = @import("std");
const conduit = @import("conduit");
const builtin = @import("builtin");
const test_options = @import("test_options");

/// How long a program is given to start, and to be gone once what started it is.
const patience: std.Io.Duration = .fromSeconds(10);
const pause: std.Io.Duration = .fromMilliseconds(20);

test "a machine ends with the program that started it, by the signal the build ends a run with" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.qemu, a);
    for ([_]std.posix.SIG{ .TERM, .INT, .HUP, .KILL }) |sig| {
        // macOS tells no process that another has ended: there a KILL leaves the machine.
        if (sig == .KILL and builtin.target.os.tag != .linux) continue;
        errdefer std.debug.print("ended by {t}\n", .{sig});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const directory = try tmp.dir.realPathFileAlloc(io, ".", a);
        var starter = try conduit.Child.spawn(a, io, .{ .argv = &.{ program, "/bin/sh", "-c", "echo $$ > written && mv written pid && exec sleep 60" }, .cwd = directory });
        defer starter.deinit(io);
        const machine = try started(io, tmp.dir);
        try std.posix.kill(starter.processId().?, sig);
        try std.testing.expectEqual(conduit.Term{ .signal = sig }, try starter.wait(io));
        try expectGone(io, machine);
    }
}

/// The process the starter's program wrote the number of, once it has.
fn started(io: std.Io, dir: std.Io.Dir) !std.posix.pid_t {
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = patience, .clock = .awake });
    var buffer: [32]u8 = undefined;
    while (true) {
        if (dir.readFile(io, "pid", &buffer)) |text| {
            return std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, text, "\n"), 10);
        } else |err| if (err != error.FileNotFound) return err;
        if (std.Io.Clock.Timestamp.compare(.now(io, .awake), .gte, deadline)) return error.MachineNeverStarted;
        try io.sleep(pause, .awake);
    }
}

/// Waits for the process `pid` to be gone; one that is not is ended, and fails the test.
fn expectGone(io: std.Io, pid: std.posix.pid_t) !void {
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = patience, .clock = .awake });
    while (std.posix.kill(pid, @fromBackingInt(@intCast(0)))) |_| {
        if (std.Io.Clock.Timestamp.compare(.now(io, .awake), .gte, deadline)) {
            std.posix.kill(pid, .KILL) catch |err| if (err != error.ProcessNotFound) return err;
            return error.MachineOutlivedItsProgram;
        }
        try io.sleep(pause, .awake);
    } else |err| try std.testing.expectEqual(error.ProcessNotFound, err);
}
