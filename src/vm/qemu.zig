//! The machines' QEMU, the one process preflight-vm starts: it ends with this program, however
//! this program ends. Zig's build ends a run that outlasts its timeout by a signal to the one
//! process it started, and a machine left behind keeps its memory and its processors: with
//! this program gone nothing reads its ports, so its program stalls and it never powers off.
//!
//! On Linux conduit's supervisor ends the machine once this program is gone, a KILL included,
//! and on Windows the job that holds it. macOS tells no process that another has ended, so
//! there this program takes the signals that would end it, ends the machine first, and then
//! itself by the same signal.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const conduit = @import("conduit");
const Io = std.Io;

/// Whether this program ends the machine itself where a signal ends this program: where
/// nothing else would.
const by_signal = builtin.target.os.tag.isDarwin();

/// `path` as a value of one of QEMU's comma-separated options (`-drive`, `-chardev`, `-fsdev`),
/// which reads a comma of the value's own written twice, and ends the value at a single one.
pub fn optionValue(gpa: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]const u8 {
    return std.mem.replaceOwned(u8, gpa, path, ",", ",,");
}

test "a path that holds a comma is one value of an option of QEMU's" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("/a,,b/run", try optionValue(arena.allocator(), "/a,b/run"));
    try std.testing.expectEqualStrings("/a/run", try optionValue(arena.allocator(), "/a/run"));
}

/// A machine's QEMU, running.
pub const Machine = struct {
    child: conduit.Child,
    /// Whether `end` has let go of the machine; held while the machine is ended, by a signal or
    /// by `end`.
    over: aegis.BlockingGuarded(bool) = .init(false),

    /// Starts QEMU as `argv` names it, its input a pipe (`child.takeStdin`) and its output this
    /// program's. A program starts one machine and `end`s it: a second's signals could reach the
    /// thread that waits for the first's.
    pub fn start(io: Io, gpa: std.mem.Allocator, argv: []const []const u8) !*Machine {
        // Never freed: the thread that waits for a signal keeps it as long as the program lives.
        const machine = try std.heap.page_allocator.create(Machine);
        errdefer std.heap.page_allocator.destroy(machine);
        // Held before the machine starts, and by every thread started after: one that comes
        // meanwhile waits for `endWith`. conduit starts a child with none held.
        if (comptime by_signal) hold(std.posix.SIG.BLOCK);
        errdefer if (comptime by_signal) hold(std.posix.SIG.UNBLOCK);
        machine.* = .{ .child = conduit.Child.spawn(gpa, io, .{ .argv = argv, .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .inherit, .stderr = .inherit } }, .descendants = .contain }) catch |err| {
            try Io.File.stderr().writeStreamingAll(io, try gpa.print("preflight-vm: starting {s}: {t}\n", .{ argv[0], err }));
            return err;
        } };
        errdefer machine.child.deinit(io);
        if (comptime by_signal) (try std.Thread.spawn(.{}, endWith, .{ machine, io })).detach();
        return machine;
    }

    /// Lets go of the machine, ending it if it has not ended.
    pub fn end(machine: *Machine, io: Io) void {
        var over = machine.over.acquireUncancelable(io);
        defer over.deinit(io);
        over.value().* = true;
        machine.child.deinit(io);
    }

    /// Waits for a signal that ends this program, ends the machine, and then this program by it.
    fn endWith(machine: *Machine, io: Io) void {
        var set = signals();
        var number: c_int = 0;
        const failed = std.c.sigwait(&set, &number);
        if (failed != 0) std.debug.panic("preflight-vm: waiting for the signals that end it: error {d}", .{failed});
        // Never let go: `end` has nothing to do once this program is ending.
        const over = machine.over.acquireUncancelable(io);
        if (!over.value().*) machine.child.kill(io, .kill) catch |err| std.log.err("preflight-vm: the machine is left running: {t}", .{err});
        const code: u8 = @truncate(128 +% @as(c_uint, @bitCast(number))); // safe: an exit code is a byte, as a shell takes 128 + a signal
        hold(std.posix.SIG.UNBLOCK);
        std.posix.raise(@fromBackingInt(@intCast(number))) catch std.process.exit(code); // safe: a signal sigwait returned is one of the set's
        std.process.exit(code);
    }
};

/// Blocks or unblocks the signals `endWith` waits for, in this thread.
fn hold(how: u32) void {
    var set = signals();
    std.posix.sigprocmask(how, &set, null);
}

/// The signals that end this program and that a program may take: a terminal's hangup and
/// interrupt, and the request to end. One this program was started to ignore ends nothing.
fn signals() std.posix.sigset_t {
    var set = std.posix.sigemptyset();
    for ([_]std.posix.SIG{ .HUP, .INT, .TERM }) |sig| {
        var action: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &action);
        if (action.handler.handler != std.posix.SIG.IGN) std.posix.sigaddset(&set, sig);
    }
    return set;
}
