//! Evidence the test runner records, never asserted by a test: the count of the tests a run's
//! binary holds.
const std = @import("std");

/// The shard a run's tests are, `PREFLIGHT_SHARD`: its name, `2/5` (`2/5@17` where a seed deals it) or empty for all of the
/// tests, and the part of a record's name it gives, `2of5` or `all`.
pub const Shard = struct {
    name: []const u8,
    part: []const u8,

    pub fn read(a: std.mem.Allocator, environ: std.process.Environ) (std.process.Environ.CreateMapError || std.mem.Allocator.Error)!Shard {
        var env = try environ.createMap(a);
        defer env.deinit();
        return of(a, env.get("PREFLIGHT_SHARD") orelse "");
    }

    pub fn of(a: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!Shard {
        return .{ .name = try a.dupe(u8, name), .part = if (name.len == 0) "all" else try std.mem.replaceOwned(u8, a, name, "/", "of") };
    }
};

/// What a run's binary holds, as the runner tells it to the build: its root, the artifact
/// that compiles it, whether the compiler kept only the tests a filter names, how many tests
/// the binary holds, how many of them the run's shard selects, and the names of those that
/// skipped themselves (`error.SkipZigTest`), once the run is over. `names` is every test the
/// binary holds, where no job's timings name them (`Tests`): the count says which of the
/// package's test blocks this machine did not run (`checks/ran.zig`).
pub const Count = struct {
    root: []const u8,
    artifact: []const u8,
    filtered: bool,
    tests: usize,
    selected: usize,
    shard: []const u8 = "",
    skipped: []const []const u8 = &.{},
    names: []const []const u8 = &.{},
    /// How many of the selected the run left out, as they had passed (`passed.zig`).
    left_out: usize = 0,
};

/// What `count` fails with: the records' directory or file, or memory.
pub const CountError = std.Io.Dir.CreateDirPathError || std.Io.Dir.WriteFileError || std.Io.Writer.Error || std.mem.Allocator.Error;

/// Writes `record`, of the run's `shard`, to `<stem>-<shard part>.json`, in place of an earlier run's: the build's
/// count of the run's tests reads it after the run. A run that is one of its job's parts
/// (`part`, `2/4`; empty for the whole) writes `<stem>-<shard part>-2of4.json`, beside its
/// fellows': the parts of one binary run at once.
pub fn count(io: std.Io, shard: Shard, stem: []const u8, part: []const u8, record: Count) CountError!void {
    const a = std.heap.page_allocator;
    const path = if (part.len == 0)
        try a.print("{s}-{s}.json", .{ stem, shard.part })
    else
        try a.print("{s}-{s}-{s}.json", .{ stem, shard.part, (try Shard.of(a, part)).part });
    if (std.Io.Dir.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    var with_shard = record;
    with_shard.shard = shard.name;
    // std.json, not strand: the test runner is a compile root built into every package's tests, and imports nothing but std.
    const json = try std.json.Stringify.valueAlloc(a, with_shard, .{});
    defer a.free(json);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json });
}

/// The directory a hosted job's test runners write their progress into, one file per process:
/// a line for each test slower than `slow_ns` as it ends, one for a test that runs on or that
/// the watchdog ends, as it happens, and one for the binary as the build ends it. `preflight run` prints each line as it lands, so a job its deadline ends still shows
/// where its time went, where the build's summary of its steps comes only at its end.
pub const progress_variable = "PREFLIGHT_PROGRESS";
/// A test that runs longer than this gets a line of its own.
pub const slow_ns = std.time.ns_per_s;

/// One process's progress file, or none outside a hosted job. A line lost is evidence lost and
/// no test's failure, so a write that fails ends the file and nothing else.
pub const Progress = struct {
    file: ?std.Io.File = null,
    artifact: []const u8 = "",
    /// Held by the thread writing a line: the tests' and the watchdog's each write theirs.
    writing: std.atomic.Mutex = .unlocked,

    /// The progress file of the binary `artifact`, in the directory `environ` names, if any.
    pub fn open(io: std.Io, environ: std.process.Environ, artifact: []const u8) Progress {
        const a = std.heap.page_allocator;
        var env = environ.createMap(a) catch return .{};
        defer env.deinit();
        const directory = env.get(progress_variable) orelse return .{};
        if (directory.len == 0) return .{};
        var dir = std.Io.Dir.cwd().openDir(io, directory, .{}) catch return .{};
        defer dir.close(io);
        var name: [256]u8 = undefined;
        // Several processes of one binary run at once, each shard's and each build's: the
        // first name free is this one's.
        for (0..1000) |n| {
            const sub_path = std.mem.print(&name, "{s}-{d}.txt", .{ artifact, n }) catch return .{};
            if (dir.createFile(io, sub_path, .{ .exclusive = true })) |file| {
                return .{ .file = file, .artifact = artifact };
            } else |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return .{},
            }
        }
        return .{};
    }

    /// Writes one line, `<artifact>: ` and `format` with `args`.
    pub fn line(progress: *Progress, io: std.Io, comptime format: []const u8, args: anytype) void {
        while (!progress.writing.tryLock()) std.atomic.spinLoopHint();
        defer progress.writing.unlock();
        const file = progress.file orelse return;
        var buffer: [1024]u8 = undefined;
        const text = std.mem.print(&buffer, "{s}: " ++ format ++ "\n", .{progress.artifact} ++ args) catch |err| switch (err) {
            // A name longer than the buffer: the line is cut, ended all the same.
            error.NoSpaceLeft => cut: {
                buffer[buffer.len - 1] = '\n';
                break :cut &buffer;
            },
        };
        file.writeStreamingAll(io, text) catch |err| switch (err) {
            // Whatever ended the write, a full disk or a file gone, the rest of this process's
            // lines go with it: they are evidence, and no test's result.
            else => {
                file.close(io);
                progress.file = null;
            },
        };
    }

    pub fn close(progress: *Progress, io: std.Io) void {
        if (progress.file) |file| file.close(io);
        progress.file = null;
    }
};

/// The directory a hosted job's test runners write each test's time into, one file per process
/// (`Tests`), which `preflight run` empties before each build or replay and gathers after it
/// into the job's timings (`checks/times.zig`).
pub const tests_variable = "PREFLIGHT_TIMINGS";

/// One test's time, a line of its process's file: what the job's timings artifact holds.
pub const Timed = struct {
    test_name: []const u8,
    seconds: f64,
    /// When its body ended, seconds since the epoch: a job's processes run tests side by side,
    /// so the time they took together is read from when each ran, not from their sum.
    ended: f64,
    /// When this process's binary was compiled, its file's time, seconds since the epoch: a
    /// build runs one binary's tests while it compiles the next, so the compile's end is not
    /// where the tests start. Null where the file does not say.
    compiled: ?f64 = null,
    /// `pass`, `skip` or `fail`.
    status: []const u8,
    root: []const u8,
    artifact: []const u8,
    /// The run's shard, `PREFLIGHT_SHARD` (`2/5`, empty for all of the tests).
    shard: []const u8,
    /// This process's part of its job's run of the binary (`2/4`), empty for the whole.
    part: []const u8,
};

/// One process's file of test times, in the directory `tests_variable` names, or none outside
/// a hosted job: the directory read at the process's start (`read`), before the runner takes
/// preflight's controls out of the tests' environment, which on Windows is the process's own
/// (every Windows runner wrote no time); the file opened at its first
/// test, so a process that runs none (a dispatcher) leaves no file. A line lost is evidence lost and no test's failure, so a write that fails ends the
/// file and nothing else. Each line is written as its test ends: a job its deadline ends keeps
/// the times of what ran.
pub const Tests = struct {
    state: enum { unopened, open, none } = .none,
    file: std.Io.File = undefined,
    /// Where the file goes, and this process's shard: read at its start.
    directory: []const u8 = "",
    shard: []const u8 = "",
    /// This binary's compile's end (`Timed.compiled`), read as the file is opened.
    compiled: ?f64 = null,

    /// Where `environ` names the files go, and the process's shard, for `record` to open its
    /// file in at its first test; none where it names none.
    pub fn read(environ: std.process.Environ) Tests {
        const a = std.heap.page_allocator;
        var env = environ.createMap(a) catch return .{};
        defer env.deinit();
        const directory = env.get(tests_variable) orelse return .{};
        if (directory.len == 0) return .{};
        return .{
            .state = .unopened,
            .directory = a.dupe(u8, directory) catch return .{},
            .shard = a.dupe(u8, env.get("PREFLIGHT_SHARD") orelse "") catch return .{},
        };
    }

    /// Writes `timed`, its shard and its binary's compile this process's, opening the file first where none is.
    pub fn record(tests: *Tests, io: std.Io, timed: Timed) void {
        if (tests.state == .unopened) {
            tests.state = .none;
            if (opened(io, tests.directory, timed.artifact)) |file| {
                tests.file = file;
                tests.compiled = ownCompile(io);
                tests.state = .open;
            }
        }
        if (tests.state != .open) return;
        var line = timed;
        line.shard = tests.shard;
        line.compiled = tests.compiled;
        // Written as it is made, so no name is too long for a buffer. Whatever ends a write, a
        // full disk or a file gone, this process's later lines go with it, the line it cut
        // left whole-line readers drop: they are evidence, and no test's result.
        var buffer: [4096]u8 = undefined;
        var writer = tests.file.writerStreaming(io, &buffer);
        // std.json, not strand: the test runner imports nothing but std.
        std.json.Stringify.value(line, .{}, &writer.interface) catch |err| switch (err) {
            error.WriteFailed => return tests.end(io),
        };
        writer.interface.writeByte('\n') catch |err| switch (err) {
            error.WriteFailed => return tests.end(io),
        };
        writer.interface.flush() catch |err| switch (err) {
            error.WriteFailed => return tests.end(io),
        };
    }

    /// When this process's binary was last written, which its link does last; none where its
    /// file cannot be read.
    fn ownCompile(io: std.Io) ?f64 {
        const binary = std.process.openExecutable(io, .{}) catch return null;
        defer binary.close(io);
        const stat = binary.stat(io) catch return null;
        return @as(f64, @floatFromInt(stat.mtime.nanoseconds)) / std.time.ns_per_s;
    }

    fn end(tests: *Tests, io: std.Io) void {
        tests.file.close(io);
        tests.state = .none;
    }

    /// The file of the binary `artifact`'s process in `directory`, the one read at its start;
    /// none where it cannot be made.
    fn opened(io: std.Io, directory: []const u8, artifact: []const u8) ?std.Io.File {
        var dir = std.Io.Dir.cwd().openDir(io, directory, .{}) catch return null;
        defer dir.close(io);
        var name: [256]u8 = undefined;
        // Several processes of one binary run at once, each worker's and each shard's: the
        // first name free is this one's.
        for (0..1000) |n| {
            const sub_path = std.mem.print(&name, "{s}-{d}.jsonl", .{ artifact, n }) catch return null;
            if (dir.createFile(io, sub_path, .{ .exclusive = true })) |file| {
                return file;
            } else |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return null,
            }
        }
        return null;
    }

    pub fn close(tests: *Tests, io: std.Io) void {
        if (tests.state == .open) tests.file.close(io);
        tests.state = .none;
    }
};
