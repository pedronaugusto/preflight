//! A stream of a run's output held whole until it ends (`bounded.Command.whole`): runs side by
//! side, the release tier's cross builds, write each stream of each its own block where their
//! lines would interleave. Each stream's forwarder owns its own, so nothing here is shared.
const std = @import("std");

pub const Held = struct {
    gpa: std.mem.Allocator,
    /// What came, in the order it came; null where nothing is held.
    bytes: ?std.ArrayList(u8),

    /// Holding where `hold` says, else passing every piece through.
    pub fn init(gpa: std.mem.Allocator, hold: bool) Held {
        return .{ .gpa = gpa, .bytes = if (hold) .empty else null };
    }

    pub fn deinit(held: *Held) void {
        if (held.bytes) |*bytes| bytes.deinit(held.gpa);
        held.* = undefined;
    }

    /// Holds `piece` while holding: whether it was held, else the caller writes it as it comes.
    pub fn keep(held: *Held, piece: []const u8) bool {
        const bytes = if (held.bytes) |*bytes| bytes else return false;
        bytes.appendSlice(held.gpa, piece) catch @panic("OOM");
        return true;
    }

    /// Writes what is held to `to` in one block, under stderr's lock, so no other run's block or
    /// report lands inside it, and holds nothing after.
    pub fn release(held: *Held, io: std.Io, to: std.Io.File) !void {
        const bytes = if (held.bytes) |*bytes| bytes else return;
        defer {
            bytes.deinit(held.gpa);
            held.bytes = null;
        }
        if (bytes.items.len == 0) return;
        var buffer: [64]u8 = undefined;
        _ = std.debug.lockStderr(&buffer);
        defer std.debug.unlockStderr();
        try to.writeStreamingAll(io, bytes.items);
    }
};

test "runs side by side, each holding its output, write each its own block once it ends" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "log", .{});
    defer file.close(io);
    // Each run's pieces come a moment apart, while the other's come too.
    const Run = struct {
        failed: ?anyerror = null,
        fn go(run: *@This(), letter: u8, to: std.Io.File) void {
            var held: Held = .init(std.testing.allocator, true);
            defer held.deinit();
            for (0..8) |i| {
                const line = [_]u8{ letter, '0' + @as(u8, @intCast(i)), '\n' };
                if (!held.keep(&line)) run.failed = error.NotHeld;
                std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch |err| {
                    run.failed = err;
                };
            }
            held.release(std.testing.io, to) catch |err| {
                run.failed = err;
            };
        }
    };
    var runs: [2]Run = .{ .{}, .{} };
    const threads = [2]std.Thread{ try std.Thread.spawn(.{}, Run.go, .{ &runs[0], 'a', file }), try std.Thread.spawn(.{}, Run.go, .{ &runs[1], 'b', file }) };
    for (threads) |thread| thread.join();
    for (runs) |run| if (run.failed) |err| return err;
    const log = try tmp.dir.readFileAlloc(io, "log", std.testing.allocator, .limited(1 << 10));
    defer std.testing.allocator.free(log);
    // 16 lines, each run's 8 one block: the letter changes once.
    try std.testing.expectEqual(@as(usize, 16), std.mem.count(u8, log, "\n"));
    var changes: usize = 0;
    for (1..16) |line| changes += @intFromBool(log[line * 3] != log[(line - 1) * 3]);
    try std.testing.expectEqual(@as(usize, 1), changes);
    // Released, or never holding, each piece passes through, and a release writes nothing.
    var passing: Held = .init(std.testing.allocator, false);
    defer passing.deinit();
    try std.testing.expect(!passing.keep("x\n"));
    try passing.release(io, file);
    var released: Held = .init(std.testing.allocator, true);
    defer released.deinit();
    try std.testing.expect(released.keep("y\n"));
    try released.release(io, file);
    try std.testing.expect(!released.keep("z\n"));
    const after = try tmp.dir.readFileAlloc(io, "log", std.testing.allocator, .limited(1 << 10));
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings("y\n", after[log.len..]);
}
