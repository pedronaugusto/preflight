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

/// Whether what a fuzzing build runs before its fuzzers passed: each test once, unfuzzed. Under
/// `--fuzz` Zig's build runner starts the fuzzers whatever failed there, a test or a compile, and
/// exits with the failure only once they end: a session ended at its deadline has no exit to say
/// so. The build says it instead, by a run that waits for all of that (`fuzz.sayBegan`) and
/// writes the file this names (`say`).
pub const Began = struct {
    path: []const u8,

    const path_variable = "PREFLIGHT_FUZZ_BEGAN";
    const step_variable = "PREFLIGHT_FUZZ_STEP";

    /// Asks the build about to run `step` with `environ` to write `path`, absolute, taking away
    /// what an earlier one wrote there.
    pub fn ask(io: std.Io, environ: *std.process.Environ.Map, step: []const u8, path: []const u8) !Began {
        const began: Began = .{ .path = path };
        try began.forget(io);
        try environ.put(path_variable, path);
        try environ.put(step_variable, step);
        return began;
    }

    /// Whether the build got to its fuzzers with nothing failed.
    pub fn passed(began: Began, io: std.Io) !bool {
        std.Io.Dir.cwd().access(io, began.path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    /// Takes the file away.
    pub fn forget(began: Began, io: std.Io) !void {
        std.Io.Dir.cwd().deleteFile(io, began.path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    /// The build's word for `step`, where it was asked for (`ask`): a step that holds another
    /// runs the other's too, which is not the one asked about.
    pub fn say(io: std.Io, environ: *const std.process.Environ.Map, step: []const u8) !void {
        const path = environ.get(path_variable) orelse return;
        if (!std.mem.eql(u8, step, environ.get(step_variable) orelse return)) return;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "" });
    }
};

test "a fuzzing build says its unfuzzed run passed for the step it was asked for alone, and anew each time" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var environ: std.process.Environ.Map = .init(a);
    // Asked by none, a build says nothing.
    try Began.say(io, &environ, "fuzz-tests");
    const path = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "began" });
    const began: Began = try .ask(io, &environ, "fuzz-tests", path);
    try std.testing.expect(!try began.passed(io));
    try Began.say(io, &environ, "ci-test");
    try std.testing.expect(!try began.passed(io));
    try Began.say(io, &environ, "fuzz-tests");
    try std.testing.expect(try began.passed(io));
    const next: Began = try .ask(io, &environ, "fuzz-tests", path);
    try std.testing.expect(!try next.passed(io));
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
