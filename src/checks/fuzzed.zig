//! What Zig's fuzzer leaves in the cache it ran on, which the runs that fuzz are judged by
//! (`campaign.zig`, `budget.zig`): an input saved to `f/crash`, and the runs its coverage files
//! (`v/<id>`, each headed by `std.Build.abi.fuzz.SeenPcsHeader`) count.
const std = @import("std");
const aegis = @import("aegis");
const seam = @import("input.zig");

/// When a file was last written: an instant of the real clock, in nanoseconds as std keeps it.
const Saved = aegis.units.Instant(std.Io.Clock.real, .nanosecond, i96);

/// What the fuzzer has left in a cache.
pub const State = struct {
    /// The runs every coverage file counts, accumulated across campaigns.
    runs: u64 = 0,
    /// When the fuzzer last saved a crashing input.
    crash: ?std.Io.Timestamp = null,
};

pub const Verdict = enum { ran, crashed, idle };

pub fn state(io: std.Io, cache: std.Io.Dir) !State {
    var found: State = .{};
    if (cache.statFile(io, "f/crash", .{})) |stat| {
        found.crash = stat.mtime;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    var coverage = cache.openDir(io, "v", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return found,
        else => return err,
    };
    defer coverage.close(io);
    var entries = coverage.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file) continue;
        // A file the fuzzer is still creating holds no header yet, and counts no runs.
        const header = try seam.header(std.Build.abi.fuzz.SeenPcsHeader, io, coverage, entry.name) orelse continue;
        found.runs += header.n_runs;
    }
    return found;
}

/// A crash saved during the campaign fails it, and so does a campaign that
/// ran no input: a fuzz test that never started is not a passing one.
pub fn judge(before: State, after: State) Verdict {
    if (after.crash) |saved| {
        const earlier = before.crash orelse return .crashed;
        if (!Saved.fromTimestamp(saved, .exact).eql(.fromTimestamp(earlier, .exact))) return .crashed;
    }
    return if (after.runs > before.runs) .ran else .idle;
}

test "a crash saved during the campaign fails it, one from before does not" {
    const old: std.Io.Timestamp = .{ .nanoseconds = 1 };
    const new: std.Io.Timestamp = .{ .nanoseconds = 2 };
    try std.testing.expectEqual(Verdict.crashed, judge(.{}, .{ .runs = 10, .crash = new }));
    try std.testing.expectEqual(Verdict.crashed, judge(.{ .crash = old }, .{ .runs = 10, .crash = new }));
    try std.testing.expectEqual(Verdict.ran, judge(.{ .runs = 4, .crash = old }, .{ .runs = 10, .crash = old }));
}

test "a campaign whose coverage counts no new run ran nothing" {
    try std.testing.expectEqual(Verdict.idle, judge(.{}, .{}));
    try std.testing.expectEqual(Verdict.idle, judge(.{ .runs = 3224 }, .{ .runs = 3224 }));
    try std.testing.expectEqual(Verdict.ran, judge(.{ .runs = 3224 }, .{ .runs = 6225 }));
}

test "the state is the coverage files' runs and the saved crash" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqual(State{}, try state(io, tmp.dir));
    try tmp.dir.createDirPath(io, "v");
    for ([_]usize{ 7, 35 }, [_][]const u8{ "v/1a", "v/2b" }) |runs, name| {
        const header: std.Build.abi.fuzz.SeenPcsHeader = .{ .n_runs = runs, .unique_runs = 1, .pcs_len = 1 };
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = std.mem.asBytes(&header) });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "v/partial", .data = "x" });
    try tmp.dir.createDirPath(io, "f");
    try tmp.dir.writeFile(io, .{ .sub_path = "f/crash", .data = "input" });
    const found = try state(io, tmp.dir);
    try std.testing.expectEqual(@as(u64, 42), found.runs);
    try std.testing.expect(found.crash != null);
}
