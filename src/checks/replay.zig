//! A suite compiled apart, run with no Zig: its compile job recorded each run of the tests
//! (`recording.zig`, through `preflight recorded`), and each of its jobs replays them here, in
//! the order the build would start them, from the caches unpacked where the compile left them.
//! A test binary is driven as Zig's build drives it, over its test protocol (`--listen=-`):
//! asked for its tests, then for each in turn, its answer counted, so preflight's runner
//! dispatches each binary's tests to the runner's cores (`dispatch.job_workers_flag`,
//! by the machine it runs on), divides them between the job's shards (`PREFLIGHT_SHARD`) and
//! ends a test at the job's deadline (`PREFLIGHT_DEADLINE`), all from the environment the job
//! starts it in. No build and no gate bounds a replay from outside, so it holds each run to that
//! deadline itself: a run that has not ended by then is ended and named, by the test it was
//! waited for. A run that holds nothing to divide runs on the one shard its name is dealt to
//! (`dealt.zig`); every other runs on each.
const std = @import("std");
const aegis = @import("aegis");
const conduit = @import("conduit");
const strand = @import("strand");
const src = @import("source.zig");
const input = @import("input.zig");
const deadline = @import("deadline.zig");
const Span = @import("budget.zig").Span;
const format = @import("../recorded.zig");
const dealt = @import("../dealt.zig");
const roots = @import("roots.zig");
const Server = std.zig.Server.Message;
const Client = std.zig.Client.Message;

/// Writes the run `given` resolves (`preflight recorded`): each argument as the Maker gave it,
/// its role ahead of it (`recorded.Role`), with the run's spec, read from `spec_file`, to `out`
/// (`<caches>/preflight-runs/<suite>/<kind>/<run>.json`). Each path is written from the place it is in
/// (`roots.zig`), and each other package one is in is carried; one in no place is refused.
pub fn write(c: src.Context, out: []const u8, spec_file: []const u8, given: []const []const u8) !void {
    const spec_text = try input.file(c.io, std.Io.Dir.cwd(), spec_file, c.a, .run);
    var recorded: format.Recorded = .{ .spec = try strand.json.parseLeaky(format.Spec, c.a, spec_text, .{ .limits = .sized(spec_text.len) }), .argv = &.{} };
    const runs = std.Io.Dir.path.dirname(out) orelse return error.InvalidRecordPath;
    const cache = roots.cacheOf(runs);
    var places: roots.Roots = .{ .cache = if (cache.len == 0) cache else try std.Io.Dir.path.resolveAlloc(c.a, &.{cache}), .package = "", .preflight = try roots.programs(c) };
    var packages: std.ArrayList([]const u8) = .empty;
    for (given) |token| {
        // The Maker gives a package's root as `<root>/.`, and bay's development build has the
        // package's as `<root>/.zig-cache/bay/../../.`.
        if (valueOf(token, format.Role.package)) |root| places.package = try std.Io.Dir.path.resolveAlloc(c.a, &.{root});
        if (valueOf(token, format.Role.other_package)) |root| try packages.append(c.a, try std.Io.Dir.path.resolveAlloc(c.a, &.{root}));
        if (valueOf(token, format.Role.zig)) |root| places.zig = try std.Io.Dir.path.resolveAlloc(c.a, &.{root});
        if (valueOf(token, format.Role.zig_lib)) |root| places.zig_lib = try std.Io.Dir.path.resolveAlloc(c.a, &.{root});
    }
    places.packages = packages.items;
    var namer: Namer = .{ .c = c, .places = places, .run = recorded.spec.name };
    var argv: std.ArrayList([]const u8) = .empty;
    var libraries: std.ArrayList([]const u8) = .empty;
    for (given) |token| {
        if (valueOf(token, format.Role.arg)) |text| {
            try argv.append(c.a, try namer.text(text));
        } else if (valueOf(token, format.Role.path)) |sized| {
            const colon = std.mem.findScalar(u8, sized, ':') orelse return error.UnknownRecordedArgument;
            const prefix = std.fmt.parseUnsigned(usize, sized[0..colon], 10) catch return error.UnknownRecordedArgument;
            try argv.append(c.a, try namer.path(sized[colon + 1 ..], prefix));
        } else if (valueOf(token, format.Role.cwd)) |directory| {
            recorded.cwd = try namer.path(directory, 0);
        } else if (valueOf(token, format.Role.stdin)) |file| {
            recorded.stdin_file = try namer.path(file, 0);
        } else if (valueOf(token, format.Role.cache)) |directory| {
            recorded.cache_dir = try namer.path(directory, 0);
        } else if (valueOf(token, format.Role.libraries)) |directory| {
            try libraries.append(c.a, try namer.path(directory, 0));
        } else for ([_][]const u8{ format.Role.package, format.Role.other_package, format.Role.zig, format.Role.zig_lib }) |role| {
            if (valueOf(token, role) != null) break;
        } else {
            c.report("preflight recorded: {s}: an argument with no role; the build helper writes each with one\n", .{token});
            return error.UnknownRecordedArgument;
        }
    }
    recorded.argv = argv.items;
    recorded.libraries = libraries.items;
    const variables = try c.a.alloc([2][]const u8, recorded.spec.env.len);
    for (variables, recorded.spec.env) |*variable, pair| variable.* = .{ pair[0], try namer.text(pair[1]) };
    recorded.spec.env = variables;
    if (namer.refused) return error.PathInNoPlace;
    for (namer.packages.keys()) |package| try roots.carry(c, places.cache, package);
    var text: std.Io.Writer.Allocating = .init(c.a);
    // Held to no limit of its own: what it holds was read within one.
    try strand.json.write(&text.writer, recorded, .{ .limits = .sized(std.math.maxInt(usize)) });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(c.io, runs);
    try cwd.writeFile(c.io, .{ .sub_path = out, .data = text.written() });
}

fn valueOf(token: []const u8, role: []const u8) ?[]const u8 {
    return std.mem.cutPrefix(u8, token, role);
}

/// Writes a run's paths from their places (`roots.zig`), naming each that is in none.
const Namer = struct {
    c: src.Context,
    places: roots.Roots,
    run: []const u8,
    packages: std.array_hash_map.String(void) = .empty,
    refused: bool = false,

    /// What the Maker resolved to a path, after `prefix` bytes of the argument's own.
    fn path(namer: *Namer, given: []const u8, prefix: usize) ![]const u8 {
        const named = try namer.places.name(namer.c.io, namer.c.a, given[prefix..], .path, &namer.packages);
        if (!roots.placed(named, 0)) namer.refuse(given[prefix..]);
        return std.mem.concat(namer.c.a, u8, &.{ given[0..prefix], named });
    }

    fn text(namer: *Namer, given: []const u8) ![]const u8 {
        const named = try namer.places.name(namer.c.io, namer.c.a, given, .text, &namer.packages);
        if (try roots.stray(namer.c.io, named)) |outside| namer.refuse(outside);
        return named;
    }

    fn refuse(namer: *Namer, outside: []const u8) void {
        namer.refused = true;
        namer.c.report("preflight recorded: {s}: names {s}, which is in none of the places a suite's job has (the package as checked out, the other packages it depends on, the caches, preflight, Zig): keep it in the package or make it in a step of the build, or run this in a step of its own, outside the tests\n", .{ namer.run, outside });
    }
};

/// `recorded` with this job's places in its paths.
fn placedHere(c: src.Context, places: roots.Roots, recorded: format.Recorded) !format.Recorded {
    var filled = recorded;
    const argv = try c.a.alloc([]const u8, recorded.argv.len);
    for (argv, recorded.argv) |*arg, named| arg.* = try places.fill(c.a, named);
    filled.argv = argv;
    const variables = try c.a.alloc([2][]const u8, recorded.spec.env.len);
    for (variables, recorded.spec.env) |*variable, pair| variable.* = .{ pair[0], try places.fill(c.a, pair[1]) };
    filled.spec.env = variables;
    if (recorded.cwd) |named| filled.cwd = try places.fill(c.a, named);
    if (recorded.stdin_file) |named| filled.stdin_file = try places.fill(c.a, named);
    if (recorded.cache_dir) |named| filled.cache_dir = try places.fill(c.a, named);
    const libraries = try c.a.alloc([]const u8, recorded.libraries.len);
    for (libraries, recorded.libraries) |*directory, named| directory.* = try places.fill(c.a, named);
    filled.libraries = libraries;
    return filled;
}

/// What a job's replay ran.
pub const Tally = struct {
    runs: usize = 0,
    /// The runs dealt to another shard.
    away: usize = 0,
    tests: usize = 0,
    skipped: usize = 0,
    /// The runs that failed, each named as it ended.
    failed: usize = 0,
};

/// Replays every run recorded under `dir`, in order, in `environ` (the job's), each failure
/// named as it ends; fails once all have run if any failed.
pub fn replay(c: src.Context, environ: *const std.process.Environ.Map, dir: []const u8) !Tally {
    const cwd = std.Io.Dir.cwd();
    var opened = cwd.openDir(c.io, dir, .{ .iterate = true }) catch |err| {
        c.report("preflight: {s}: no runs recorded there ({t}); the compile job records them (-Dci-recorded)\n", .{ dir, err });
        return error.NoRecordedRuns;
    };
    defer opened.close(c.io);
    var names: std.ArrayList([]const u8) = .empty;
    var listing = opened.iterate();
    while (try listing.next(c.io)) |entry| if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".json")) try names.append(c.a, try c.a.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, lessThan);
    if (names.items.len == 0) {
        c.report("preflight: {s}: no runs recorded there; the compile job records them (-Dci-recorded)\n", .{dir});
        return error.NoRecordedRuns;
    }
    const shard: ?dealt.Shard = if (environ.get("PREFLIGHT_SHARD")) |text| if (text.len == 0) null else dealt.Shard.parse(text) orelse {
        c.report("preflight: PREFLIGHT_SHARD={s}: " ++ dealt.form ++ "\n", .{text});
        return error.InvalidShard;
    } else null;
    const given = environ.get("PREFLIGHT_DEADLINE");
    const left = deadline.left(c.io, given) catch |err| {
        if (err == error.InvalidDeadline) c.report("preflight: PREFLIGHT_DEADLINE={s}: the job's deadline is whole seconds since the epoch\n", .{given.?});
        return err;
    };
    // On the clock the waits take.
    const until: std.Io.Timeout = if (left) |span| .{ .deadline = .fromNow(c.io, .{ .raw = span.toIoDuration(), .clock = .awake }) } else .none;
    const places = try roots.here(c, environ, dir);
    var tally: Tally = .{};
    for (names.items) |name| {
        const text = try input.file(c.io, opened, name, c.a, .run);
        const named = try strand.json.parseLeaky(format.Recorded, c.a, text, .{ .limits = .sized(text.len) });
        const recorded = placedHere(c, places, named) catch |err| {
            if (err == error.NoZigForRun) c.report("preflight: {s}: names Zig, and this job has none on its path or at ZIG\n", .{named.spec.name});
            return err;
        };
        if (shard) |job| if (recorded.spec.once and job.count > 1 and dealt.shardOf(recorded.spec.name, job.count, job.seed) != job.index) {
            tally.away += 1;
            continue;
        };
        tally.runs += 1;
        const passed = one(c, environ, recorded, &tally, until) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            // This run's own: a program that does not start, or that writes past what a check
            // reads. The others run all the same, as a build's do.
            else => failed: {
                c.report("preflight: {s}: could not be run ({t})\n", .{ recorded.spec.name, err });
                break :failed false;
            },
        };
        if (!passed) {
            tally.failed += 1;
            c.report("preflight: {s} failed\n", .{recorded.spec.name});
        }
    }
    c.report("preflight: {d} runs replayed ({d} dealt to other shards), {d} tests, {d} skipped, {d} runs failed\n", .{ tally.runs, tally.away, tally.tests, tally.skipped, tally.failed });
    if (tally.failed != 0) return error.ReplayFailed;
    return tally;
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

/// Whether the job's time is over.
fn over(c: src.Context, until: std.Io.Timeout) bool {
    const left = until.toDurationFromNow(c.io) orelse return false;
    return Span.fromIoDurationClamped(left.raw, .down).eql(.fromRaw(0));
}

/// Whether the runner has no more time for tests: it takes none in the job's last 20 s
/// (`watchdog.naming_s`).
fn endingTests(c: src.Context, until: std.Io.Timeout) bool {
    const left = until.toDurationFromNow(c.io) orelse return false;
    return Span.fromIoDurationClamped(left.raw, .down).compare(.literal("20s")) != .gt;
}

/// Runs `recorded` in the job's environment, ended at `until`; whether it passed.
fn one(c: src.Context, environ: *const std.process.Environ.Map, recorded: format.Recorded, tally: *Tally, until: std.Io.Timeout) !bool {
    if (over(c, until)) {
        c.report("preflight: {s} did not start: the job's time had run out before its turn\n", .{recorded.spec.name});
        return false;
    }
    try ensureCwd(c, recorded);
    const env = try environment(c.a, environ, recorded);
    return switch (recorded.spec.stdio) {
        .zig_test => tests(c, &env, recorded, tally, until),
        .check => checked(c, &env, recorded, until),
        .inherit => plain(c, &env, recorded, until),
    };
}

/// The job's environment with what the run sets and takes out, and the directories of the DLLs
/// its program links on `PATH`, after what the job has there, as the build puts them.
fn environment(a: std.mem.Allocator, environ: *const std.process.Environ.Map, recorded: format.Recorded) !std.process.Environ.Map {
    var env = try environ.clone(a);
    for (recorded.spec.unset) |key| _ = env.swapRemove(key);
    for (recorded.spec.env) |pair| try env.put(pair[0], pair[1]);
    for (recorded.libraries) |directory| {
        try env.put("PATH", if (env.get("PATH")) |known| try a.print("{s}{c}{s}", .{ known, std.Io.Dir.path.delimiter, directory }) else directory);
    }
    return env;
}

/// A run that must exit 0, its output the job's; one that reads an input is held as a checked run
/// is, its output shown where it fails.
fn plain(c: src.Context, env: *const std.process.Environ.Map, recorded: format.Recorded, until: std.Io.Timeout) !bool {
    if (recorded.stdin_file != null or recorded.spec.stdin != null) {
        var held = recorded;
        held.spec.exit = 0;
        return checked(c, env, held, until);
    }
    return c.runChild(.{ .name = recorded.spec.name, .argv = recorded.argv, .cwd = cwdOf(recorded), .environ_map = env });
}

/// A run held to its checks: its exit, and its output exactly or holding each piece. What it
/// wrote is held for them, so where one fails all of it is shown: the error it failed with, a
/// panic's message and trace, is nowhere else. One still running at `until` is ended, and shown so.
fn checked(c: src.Context, env: *const std.process.Environ.Map, recorded: format.Recorded, until: std.Io.Timeout) !bool {
    const ran = try input.run(c.a, c.io, .{ .argv = recorded.argv, .cwd = cwdOf(recorded), .environ_map = env, .input = try inputOf(c, recorded), .timeout = until }, .checked);
    const spec = recorded.spec;
    if (ran.timed_out) {
        c.report("preflight: {s} still ran when the job's time ran out: it is ended, with every process it started\n", .{spec.name});
        wrote(c, spec.name, ran);
        return false;
    }
    var passed = true;
    if (spec.exit) |code| if (ran.term != .exited or ran.term.exited != code) {
        c.report("preflight: {s}: expected exit {d}, got {any}\n", .{ spec.name, code, ran.term });
        passed = false;
    };
    for (spec.stdout_exact) |text| if (!std.mem.eql(u8, ran.stdout, text)) {
        c.report("preflight: {s}: its output is not the one expected:\n{s}\n", .{ spec.name, text });
        passed = false;
    };
    for (spec.stderr_exact) |text| if (!std.mem.eql(u8, ran.stderr, text)) {
        c.report("preflight: {s}: its error output is not the one expected:\n{s}\n", .{ spec.name, text });
        passed = false;
    };
    for (spec.stdout_match) |text| if (std.mem.find(u8, ran.stdout, text) == null) {
        c.report("preflight: {s}: its output lacks {s}\n", .{ spec.name, text });
        passed = false;
    };
    for (spec.stderr_match) |text| if (std.mem.find(u8, ran.stderr, text) == null) {
        c.report("preflight: {s}: its error output lacks {s}\n", .{ spec.name, text });
        passed = false;
    };
    if (!passed) wrote(c, spec.name, ran);
    return passed;
}

/// Shows all that the run `name` wrote.
fn wrote(c: src.Context, name: []const u8, ran: input.Ran) void {
    for ([_][2][]const u8{ .{ "output", ran.stdout }, .{ "error output", ran.stderr } }) |stream| {
        c.report("preflight: {s}: its {s}{s}\n{s}{s}", .{ name, stream[0], if (stream[1].len == 0) " is empty" else ":", stream[1], if (stream[1].len == 0 or stream[1][stream[1].len - 1] == '\n') "" else "\n" });
    }
}

/// What the run reads from its standard input, bytes the build gave it or a file's; null for none.
fn inputOf(c: src.Context, recorded: format.Recorded) !?[]const u8 {
    const path = recorded.stdin_file orelse return recorded.spec.stdin;
    return try input.file(c.io, std.Io.Dir.cwd(), path, c.a, .input);
}

/// Makes the run's directory where it is gone: one in Zig's scratch directories (`tmp`), which
/// each job makes and no compile carries.
fn ensureCwd(c: src.Context, recorded: format.Recorded) !void {
    if (recorded.cwd) |path| try std.Io.Dir.cwd().createDirPath(c.io, path);
}

fn cwdOf(recorded: format.Recorded) input.Cwd {
    return if (recorded.cwd) |path| .{ .path = path } else .inherit;
}

/// A test binary driven over Zig's test protocol, as the build drives it: its tests asked for,
/// then each in turn; a process that ends in a test fails that test, and one is started again
/// for the tests after it. Whether every test passed, leaked nothing and logged no error, and
/// the binary exited 0. One that has not ended by `until` is ended, named by the test it was
/// waited for; its answers until then, and its error output, were the job's as they came.
fn tests(c: src.Context, env: *const std.process.Environ.Map, recorded: format.Recorded, tally: *Tally, until: std.Io.Timeout) !bool {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.a, recorded.argv);
    if (recorded.cache_dir) |dir| try argv.append(c.a, try c.a.print("--cache-dir={s}", .{dir}));
    var seed_bytes: [4]u8 = undefined;
    c.io.random(&seed_bytes);
    const seed = std.mem.readInt(u32, &seed_bytes, .little);
    try argv.append(c.a, try c.a.print("--seed=0x{x}", .{seed}));
    try argv.append(c.a, "--listen=-");
    var metadata: ?Metadata = null;
    var passed = true;
    while (true) {
        var child = try conduit.Child.spawn(c.a, c.io, .{ .argv = argv.items, .cwd = try c.cwdPath(cwdOf(recorded)), .environ = env, .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .inherit } } });
        defer child.deinit(c.io);
        var session: Session = .{ .c = c, .child = &child, .spec = recorded.spec, .tally = tally, .until = until };
        const ended = try session.served(&metadata) orelse return session.late(metadata);
        if (!session.passed) passed = false;
        child.closeStdin(c.io);
        const term = try child.waitTimeout(c.io, until) orelse {
            _ = try child.killWait(c.io, .zero);
            return session.late(metadata);
        };
        switch (ended) {
            .done => {
                if (!conduit.succeeded(term)) {
                    c.report("preflight: {s}: the test process exited {any} after its tests\n", .{ recorded.spec.name, term });
                    return false;
                }
                return passed;
            },
            .crashed => |index| {
                c.report("preflight: {s}: '{s}' ended the test process ({any}); seed {d}\n", .{ recorded.spec.name, metadata.?.name(index), term, seed });
                passed = false;
                if (over(c, until)) {
                    c.report("preflight: {s}: the tests after it did not run: the job's time had run out\n", .{recorded.spec.name});
                    return false;
                }
            },
            .broken => {
                c.report("preflight: {s}: the test process ended ({any}) before it answered\n", .{ recorded.spec.name, term });
                return false;
            },
        }
    }
}

/// A binary's tests as it answered for them: each one's name, and whether it expects a panic
/// (the build runs none of those: their process would end).
const Metadata = struct {
    names: []const u32,
    expected_panic_msgs: []const u32,
    string_bytes: []const u8,
    /// The next test to ask for.
    next: u32 = 0,

    fn name(metadata: Metadata, index: u32) []const u8 {
        return std.mem.sliceTo(metadata.string_bytes[metadata.names[index]..], 0);
    }

    /// The next test that expects no panic, taken as asked for; null once none is left.
    fn following(metadata: *Metadata) ?u32 {
        while (metadata.next < metadata.names.len) {
            const index = metadata.next;
            metadata.next += 1;
            if (metadata.expected_panic_msgs[index] == 0) return index;
        }
        return null;
    }
};

const Session = struct {
    c: src.Context,
    child: *conduit.Child,
    spec: format.Spec,
    tally: *Tally,
    /// When the job's time ends (`replay`).
    until: std.Io.Timeout,
    passed: bool = true,
    /// The test the process was asked for and has not answered.
    active: ?u32 = null,
    /// What `serve` returned, once it has.
    answered: aegis.Signal(anyerror!Ended) = .init(),
    input_buffer: [64]u8 = undefined,
    output_buffer: [4096]u8 = undefined,

    const Ended = union(enum) {
        /// Every test was asked for and answered, and the process told to exit, or gone.
        done,
        /// The process ended in the test at this index, or before it took it.
        crashed: u32,
        /// The process ended before it said what its tests are.
        broken,
    };

    /// `serve` until the job's time ends; null where that came first, the process then ended with every
    /// process it started. Served beside this task, which is the one that ends the process: a
    /// read of its output has no end of its own while something holds the pipe.
    fn served(session: *Session, metadata: *?Metadata) !?Ended {
        const io = session.c.io;
        const until = session.until;
        var serving = try io.concurrent(answer, .{ session, metadata });
        // Ends the reading where a process that left the tree still holds the output.
        defer serving.cancel(io);
        while (true) {
            if (session.answered.waitTimeout(io, until)) |ended| return try ended.* else |err| switch (err) {
                error.Timeout => if (over(session.c, until) and session.answered.get() == null) {
                    _ = try session.child.killWait(io, .zero);
                    return null;
                },
                error.Canceled => return error.Canceled,
            }
        }
    }

    /// `serve`, what it returned set for the task that waits on it.
    fn answer(session: *Session, metadata: *?Metadata) void {
        aegis.assert.invariant(session.answered.set(session.c.io, session.serve(metadata)), "a session is served once");
    }

    /// Names a process ended at the job's deadline by what it was waited for; false, as its run
    /// failed.
    fn late(session: *const Session, metadata: ?Metadata) bool {
        const c = session.c;
        const name = session.spec.name;
        const known = metadata orelse {
            c.report("preflight: {s}: the job's time ran out before the test process said what its tests are: it is ended, with every process it started\n", .{name});
            return false;
        };
        if (session.active) |index| {
            c.report("preflight: {s}: the job's time ran out while '{s}' was waited for: the test process is ended, with every process it started\n", .{ name, known.name(index) });
        } else {
            c.report("preflight: {s}: the job's time ran out with every test answered and the test process still running: it is ended, with every process it started\n", .{name});
        }
        return false;
    }

    /// Asks the process for its tests, or where an earlier one ended in a test, for the next,
    /// then each in turn, until all are answered or the process ends.
    fn serve(session: *Session, metadata: *?Metadata) !Ended {
        const c = session.c;
        var writer = session.child.stdinWriter(c.io, &session.input_buffer) orelse return error.TestInput;
        const w = &writer.interface;
        const out = session.child.stdoutFile() orelse return error.TestOutput;
        var reader = input.testProtocol(c.io, out, &session.output_buffer);
        const r = &reader.interface;
        if (metadata.*) |*known| {
            session.active = known.following();
            ask(w, session.active) catch return unanswered(session.active);
        } else {
            send(w, .query_test_metadata, &.{}) catch return .broken;
        }
        while (true) {
            const header = r.takeStruct(Server.Header, .little) catch |err| switch (err) {
                error.EndOfStream, error.ReadFailed => return if (session.active) |index| .{ .crashed = index } else if (metadata.* != null and metadata.*.?.next >= metadata.*.?.names.len) .done else .broken,
            };
            const body = r.readAllocAll(c.a, header.bytes_len) catch return if (session.active) |index| .{ .crashed = index } else .broken;
            var body_reader: std.Io.Reader = .fixed(body);
            switch (header.tag) {
                .test_metadata => {
                    const head = try body_reader.takeStruct(Server.TestMetadata, .little);
                    const names = try c.a.alloc(u32, head.tests_len);
                    for (names) |*each| each.* = try body_reader.takeInt(u32, .little);
                    const panics = try c.a.alloc(u32, head.tests_len);
                    for (panics) |*each| each.* = try body_reader.takeInt(u32, .little);
                    metadata.* = .{ .names = names, .expected_panic_msgs = panics, .string_bytes = try body_reader.take(head.string_bytes_len) };
                    session.active = metadata.*.?.following();
                    ask(w, session.active) catch return unanswered(session.active);
                },
                .test_results => {
                    const results = try body_reader.takeStruct(Server.TestResults, .little);
                    session.count(metadata.*.?, results);
                    session.active = metadata.*.?.following();
                    ask(w, session.active) catch return unanswered(session.active);
                },
                // A test's start, a fuzzer's report, the Zig version: nothing a replay keeps.
                else => {},
            }
        }
    }

    /// Asks for `test_index`, or tells the process to exit where none is left.
    fn ask(w: *std.Io.Writer, test_index: ?u32) !void {
        const index = test_index orelse return send(w, .exit, &.{});
        var body: [4]u8 = undefined;
        std.mem.writeInt(u32, &body, index, .little);
        try send(w, .run_test, &body);
    }

    /// How a process that no longer takes what it is asked ended: in the test it was asked for,
    /// or, asked for none, with every one answered.
    fn unanswered(asked: ?u32) Ended {
        return if (asked) |index| .{ .crashed = index } else .done;
    }

    fn count(session: *Session, metadata: Metadata, results: Server.TestResults) void {
        const c = session.c;
        const name = metadata.name(results.index);
        session.tally.tests += 1;
        switch (results.flags.status) {
            .pass => {},
            .skip => {
                session.tally.skipped += 1;
                // The runner answers each test it has no more time for with a skip, says how many
                // in one line and fails as it ends.
                if (!endingTests(c, session.until)) c.report("preflight: {s}: '{s}' skipped\n", .{ session.spec.name, name });
            },
            .fail => {
                session.passed = false;
                c.report("preflight: {s}: '{s}' failed\n", .{ session.spec.name, name });
            },
        }
        if (results.flags.leak_count != 0) {
            session.passed = false;
            c.report("preflight: {s}: '{s}' leaked {d} allocations\n", .{ session.spec.name, name, results.flags.leak_count });
        }
        if (results.flags.log_err_count != 0) {
            session.passed = false;
            c.report("preflight: {s}: '{s}' logged {d} errors\n", .{ session.spec.name, name, results.flags.log_err_count });
        }
    }
};

fn send(w: *std.Io.Writer, tag: Client.Tag, body: []const u8) !void {
    try w.writeStruct(Client.Header{ .tag = tag, .bytes_len = @intCast(body.len) }, .little);
    try w.writeAll(body);
    try w.flush();
}

/// What a test process of two tests, `first` and `second`, answers: `metadata`, and `result`,
/// that the first passed, a file each in `dir` for a script that plays the process.
fn answers(a: std.mem.Allocator, dir: std.Io.Dir) !void {
    const io = std.testing.io;
    const names = "first\x00second\x00";
    var metadata: std.Io.Writer.Allocating = .init(a);
    const head: Server.TestMetadata = .{ .string_bytes_len = names.len, .tests_len = 2 };
    try metadata.writer.writeStruct(Server.Header{ .tag = .test_metadata, .bytes_len = @sizeOf(Server.TestMetadata) + 4 * @sizeOf(u32) + names.len }, .little);
    try metadata.writer.writeStruct(head, .little);
    // Each test's name, then the panic each expects: none.
    for ([_]u32{ 0, "first\x00".len, 0, 0 }) |word| try metadata.writer.writeInt(u32, word, .little);
    try metadata.writer.writeAll(names);
    var result: std.Io.Writer.Allocating = .init(a);
    try result.writer.writeStruct(Server.Header{ .tag = .test_results, .bytes_len = @sizeOf(Server.TestResults) }, .little);
    try result.writer.writeStruct(Server.TestResults{ .index = 0, .flags = .{ .status = .pass, .fuzz = false, .log_err_count = 0, .leak_count = 0 } }, .little);
    try dir.writeFile(io, .{ .sub_path = "metadata", .data = metadata.written() });
    try dir.writeFile(io, .{ .sub_path = "result", .data = result.written() });
}

test "a test process that ends between two tests, exiting 0, fails the run by the one it was asked for next" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try answers(a, tmp.dir);
    // Asked for its tests (8 bytes) and for the first (12), it takes no more before it answers
    // for the first; started again, it has none left to run.
    try tmp.dir.writeFile(io, .{ .sub_path = "tests.sh", .data =
        \\cd "$1" || exit 1
        \\if [ -e started ]; then exit 0; fi
        \\: > started
        \\cat metadata
        \\head -c 20 > asked
        \\exec 0<&-
        \\cat result
        \\exit 0
        \\
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const env = try std.testing.environ.createMap(a);
    var said: std.Io.Writer.Allocating = .init(a);
    const c: src.Context = .{ .a = a, .io = io, .held = &said };
    var tally: Tally = .{};
    const recorded: format.Recorded = .{ .spec = .{ .name = "run tests", .stdio = .zig_test, .once = false }, .argv = &.{ "/bin/sh", try std.Io.Dir.path.join(a, &.{ root, "tests.sh" }), root } };
    try std.testing.expect(!try tests(c, &env, recorded, &tally, .none));
    try std.testing.expectEqual(1, tally.tests);
    try std.testing.expect(std.mem.startsWith(u8, said.written(), "preflight: run tests: 'second' ended the test process"));
    try std.testing.expect(std.mem.containsAtLeast(u8, said.written(), 1, "); seed "));
}

test "a run still going at the job's deadline is ended and named by what it was waited for, with what it wrote, and the run after it does not start" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try answers(a, tmp.dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // Each never ends of itself, and a process it started holds its output as it does.
    const Case = struct { script: []const u8, stdio: @FieldType(format.Spec, "stdio") = .zig_test, said: []const []const u8 };
    for ([_]Case{
        .{ .script = "cd \"$1\"; cat metadata; head -c 20 > asked; cat result; sleep 600", .said = &.{ "preflight: run hangs: the job's time ran out while 'second' was waited for: ", ", 1 tests, 0 skipped, 2 runs failed\n" } },
        .{ .script = "sleep 600", .said = &.{"preflight: run hangs: the job's time ran out before the test process said what its tests are: "} },
        .{ .script = "cd \"$1\"; cat metadata result result; sleep 600", .said = &.{"preflight: run hangs: the job's time ran out with every test answered and the test process still running: "} },
        .{ .script = "echo half; echo 'where it stood' >&2; sleep 600", .stdio = .check, .said = &.{ "preflight: run hangs still ran when the job's time ran out: ", "its output:\nhalf\n", "its error output:\nwhere it stood\n" } },
    }) |case| {
        const began: std.Io.Clock.Timestamp = .now(io, .awake);
        const failed = try replayUntil(a, tmp.dir, std.Io.Clock.real.now(io).toSeconds() + 3, &.{
            .{ .spec = .{ .name = "run hangs", .stdio = case.stdio, .once = false, .exit = if (case.stdio == .check) 0 else null }, .argv = &.{ "/bin/sh", "-c", case.script, "sh", root } },
            .{ .spec = .{ .name = "run after", .stdio = .check, .once = false, .exit = 0 }, .argv = &.{ "/bin/sh", "-c", ": > \"$1\"", "sh", try std.Io.Dir.path.join(a, &.{ root, "after" }) } },
        });
        errdefer std.debug.print("{s}\n", .{failed.said});
        try std.testing.expect(failed.tally == null);
        for (case.said) |piece| try std.testing.expect(std.mem.find(u8, failed.said, piece) != null);
        try std.testing.expect(std.mem.find(u8, failed.said, "preflight: run after did not start: the job's time had run out before its turn\n") != null);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "after", .{}));
        // Far under the ten minutes the run would have taken, however slow the machine.
        try std.testing.expect(began.untilNow(io).raw.nanoseconds < 120 * std.time.ns_per_s);
    }
}

/// Replays `runs`, recorded in a directory of their own; what the replay reported, and its tally
/// or its error.
fn replayOf(a: std.mem.Allocator, dir: std.Io.Dir, runs: []const format.Recorded) !Replayed {
    return replayUntil(a, dir, null, runs);
}

const Replayed = struct { said: []const u8, tally: ?Tally };

/// `replayOf` in a job whose deadline is `until`, whole seconds since the epoch.
fn replayUntil(a: std.mem.Allocator, dir: std.Io.Dir, until: ?i64, runs: []const format.Recorded) !Replayed {
    const io = std.testing.io;
    try dir.createDirPath(io, format.directory ++ "/0/tests");
    for (runs, 0..) |run, order| {
        var text: std.Io.Writer.Allocating = .init(a);
        try strand.json.write(&text.writer, run, .{ .limits = .sized(std.math.maxInt(usize)) });
        try dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ format.directory, "0", "tests", try format.fileName(a, order) }), .data = text.written() });
    }
    var environ = try std.testing.environ.createMap(a);
    _ = environ.swapRemove("PREFLIGHT_SHARD");
    if (until) |seconds| try environ.put("PREFLIGHT_DEADLINE", try a.print("{d}", .{seconds})) else _ = environ.swapRemove("PREFLIGHT_DEADLINE");
    var said: std.Io.Writer.Allocating = .init(a);
    const c: src.Context = .{ .a = a, .io = io, .held = &said, .environ_map = &environ };
    const tally: ?Tally = replay(c, &environ, try std.Io.Dir.path.join(a, &.{ try dir.realPathFileAlloc(io, ".", a), format.directory, "0", "tests" })) catch |err| switch (err) {
        error.ReplayFailed => null,
        else => return err,
    };
    return .{ .said = said.written(), .tally = tally };
}

test "a replayed run that fails its checks shows what it wrote, its error output too" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const failed = try replayOf(a, tmp.dir, &.{.{
        .spec = .{ .name = "run example", .stdio = .check, .once = false, .exit = 0, .stdout_exact = &.{"done\n"} },
        .argv = &.{ "/bin/sh", "-c", "echo half; echo 'panic: index out of bounds' >&2; exit 3" },
    }});
    try std.testing.expect(failed.tally == null);
    for ([_][]const u8{ "preflight: run example: expected exit 0, got ", "its output is not the one expected:\ndone\n", "its output:\nhalf\n", "its error output:\npanic: index out of bounds\n", "preflight: run example failed\n" }) |piece| {
        errdefer std.debug.print("lacks {s}: {s}\n", .{ piece, failed.said });
        try std.testing.expect(std.mem.find(u8, failed.said, piece) != null);
    }
}

test "a replayed run reads the input it was recorded with, bytes or a file, and a failing one fails" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // Past what a pipe holds, and echoed: the input is written while the output is read.
    const long = try a.alloc(u8, 256 * 1024);
    @memset(long, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "input", .data = long });
    // Past what a record of any other kind holds, and past strand's own bound for a text.
    const many = try a.alloc(u8, 9 * 1024 * 1024);
    @memset(many, 'x');
    const file = try std.Io.Dir.path.join(a, &.{ root, "input" });
    const passed = try replayOf(a, tmp.dir, &.{
        .{ .spec = .{ .name = "run bytes", .stdio = .check, .once = false, .exit = 0, .stdin = "one\ntwo\n", .stdout_exact = &.{"one\ntwo\n"} }, .argv = &.{"/bin/cat"} },
        .{ .spec = .{ .name = "run many bytes", .stdio = .check, .once = false, .exit = 0, .stdin = many }, .argv = &.{ "/bin/sh", "-c", try a.print("test $(wc -c) -eq {d}", .{many.len}) } },
        .{ .spec = .{ .name = "run file", .stdio = .check, .once = false, .exit = 0, .stdout_exact = &.{long} }, .argv = &.{"/bin/cat"}, .stdin_file = file },
        // One that ends before it has read it all is no failure of the run's.
        .{ .spec = .{ .name = "run first", .stdio = .check, .once = false, .exit = 0 }, .argv = &.{ "/bin/sh", "-c", "exit 0" }, .stdin_file = file },
        .{ .spec = .{ .name = "run unchecked", .stdio = .inherit, .once = false, .stdin = "yes\n" }, .argv = &.{ "/bin/sh", "-c", "read answer; test \"$answer\" = yes" } },
    });
    errdefer std.debug.print("{s}\n", .{passed.said});
    try std.testing.expect(passed.tally != null);
    const failed = try replayOf(a, tmp.dir, &.{.{ .spec = .{ .name = "run unchecked", .stdio = .inherit, .once = false, .stdin = "no\n" }, .argv = &.{ "/bin/sh", "-c", "read answer; echo \"$answer\"; exit 4" } }});
    try std.testing.expect(failed.tally == null);
    try std.testing.expect(std.mem.find(u8, failed.said, "preflight: run unchecked: expected exit 0, got ") != null);
    try std.testing.expect(std.mem.find(u8, failed.said, "its output:\nno\n") != null);
}

test "a recorded run that cannot be run is named and fails the replay, once the runs after it ran" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const failed = try replayOf(a, tmp.dir, &.{
        .{ .spec = .{ .name = "run missing", .stdio = .check, .once = false, .exit = 0 }, .argv = &.{try std.Io.Dir.path.join(a, &.{ root, "no-such-program" })} },
        .{ .spec = .{ .name = "run second", .stdio = .check, .once = false, .exit = 0 }, .argv = &.{ "/bin/sh", "-c", ": > \"$1\"", "sh", try std.Io.Dir.path.join(a, &.{ root, "second" }) } },
    });
    try std.testing.expect(failed.tally == null);
    errdefer std.debug.print("{s}\n", .{failed.said});
    try std.testing.expect(std.mem.find(u8, failed.said, "preflight: run missing: could not be run (") != null);
    try std.testing.expect(std.mem.find(u8, failed.said, "preflight: 2 runs replayed (0 dealt to other shards), 0 tests, 0 skipped, 1 runs failed\n") != null);
    try tmp.dir.access(io, "second", .{});
}

test "a replayed run has the directories of the DLLs its program links on PATH, after the job's own" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    const recorded: format.Recorded = .{ .spec = .{ .name = "run tests", .stdio = .zig_test, .once = false }, .argv = &.{"tests"}, .libraries = &.{ "one", "two" } };
    try std.testing.expectEqualStrings(try a.print("one{c}two", .{std.Io.Dir.path.delimiter}), (try environment(a, &environ, recorded)).get("PATH").?);
    try environ.put("PATH", "bin");
    try std.testing.expectEqualStrings(try a.print("bin{c}one{c}two", .{ std.Io.Dir.path.delimiter, std.Io.Dir.path.delimiter }), (try environment(a, &environ, recorded)).get("PATH").?);
}
