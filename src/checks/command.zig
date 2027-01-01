//! Running the commands a gate is made of: once, or retried with backoff
//! where the network may fail them.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const conduit = @import("conduit");
const src = @import("source.zig");
const held = @import("../held/toolchain.zig");
const tries = @import("../held/tries.zig");
const phases = @import("phases.zig");
const caches = @import("caches.zig");
const seam = @import("input.zig");
const own_options = @import("../own_options.zig");
const times = @import("times.zig");

/// Runs `argv` in the context's directory under preflight's bound (`Context.runChild`), named
/// `name` should the job's time run out, and fails unless it exits 0. Its output reaches this
/// process's streams.
pub fn execute(c: src.Context, name: []const u8, argv: []const []const u8) !void {
    if (!try c.runChild(.{ .name = name, .argv = argv, .cwd = c.childCwd(), .environ_map = c.environ_map })) return error.CommandFailed;
}

/// Builds run side by side (the release tier's cross job's): each worker takes the next build
/// until none is left, each with an allocator of its own, the caller's arena being one task's.
/// Each build runs in the context's directory under preflight's bound, timed as a phase; its
/// output reaches stderr whole once it ends (`Child.whole`), where the builds' lines would
/// interleave, and a build's failure is named once it ends. A build the system killed for memory
/// runs again alone once the others have ended, with the machine's memory to itself: one ended
/// by KILL, or one that failed while Linux's out-of-memory killer ended a process. It ends the
/// largest, which is a compiler the build started, and Zig's build says a step failed and exits. The workers report at once, so the context
/// holds no `held` writer, which is one task's.
pub const SideBySide = struct {
    /// A build: what its phase line names it, its command, the options that configure it, for
    /// which what it asks for is fetched before it runs (`fetchFor`; null fetches nothing), and the
    /// `-j` its command gives it, which it holds of the run's jobs while it runs.
    pub const Build = struct { label: []const u8, argv: []const []const u8, options: ?[]const []const u8 = null, jobs: u32 = 1 };

    c: src.Context,
    log: phases.Log,
    builds: []const Build,
    /// The jobs no running build holds. A build waits for its own while its worker holds `next`, so
    /// that the builds start in their order and none that asks for more is passed over by those
    /// that ask for less.
    free: std.Io.Semaphore = .{},
    /// The next build a worker takes, by index.
    next: aegis.BlockingGuarded(usize) = .init(0),
    /// How many failed.
    failed: aegis.Atomic(Builds) = .init(.fromRaw(0)),
    /// The builds the system killed, by index, `killed` of them: each runs again alone.
    again: []usize = &.{},
    killed: aegis.Atomic(Builds) = .init(.fromRaw(0)),
    /// Each build's seconds and whether it passed, by index, where the caller asks for them (as
    /// many as `builds`): a build the system killed, its run alone.
    ended: []Ended = &.{},
    /// Where Linux says how many processes its out-of-memory killer has ended.
    kernel_counts: []const u8 = "/proc/vmstat",

    /// `cut`: the job's time ran out on it (`times.cutOff`).
    pub const Ended = struct { seconds: f64 = 0, passed: bool = false, cut: bool = false };

    /// A count of builds, or a build's index.
    pub const Builds = aegis.units.Count(enum { builds }, usize);

    /// Runs the builds in their order, as many at once as `jobs` holds of theirs, this task one of
    /// the workers; fewer where the `Io` has no more to run at once. Then each build the system
    /// killed, one at a time. Fails once every build has ended, if any failed.
    pub fn run(side: *SideBySide, jobs: u32) !void {
        const io = side.c.io;
        for (side.builds) |build| aegis.assert.invariant(build.jobs >= 1 and build.jobs <= jobs, "a build asks for no more jobs than there are");
        side.free = .{ .permits = jobs };
        const at_once = @min(jobs, side.builds.len);
        side.again = try side.c.a.alloc(usize, side.builds.len);
        var group: std.Io.Group = .init;
        var workers: usize = 1;
        while (workers < at_once) : (workers += 1) group.concurrent(io, work, .{side}) catch |err| {
            // The builds still all run, on the workers there are.
            side.c.report("preflight: {d} builds at once of the {d} asked for ({t})\n", .{ workers, at_once, err });
            break;
        };
        work(side) catch |err| {
            group.cancel(io);
            return err;
        };
        try group.await(io);
        for (side.again[0..side.killed.load(.monotonic).raw()]) |index| {
            if (try side.one(side.c, index) == .done) continue;
            _ = taken(&side.failed);
            side.c.report("preflight: {s}: the system killed it alone too\n", .{side.builds[index].label});
        }
        const failed = side.failed.load(.monotonic);
        if (!failed.eql(.fromRaw(0))) {
            side.c.report("preflight: {d} of {d} builds failed\n", .{ failed.raw(), side.builds.len });
            return error.CommandFailed;
        }
    }

    fn work(side: *SideBySide) std.Io.Cancelable!void {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        var c = side.c;
        c.a = arena.allocator();
        while (true) {
            const index = try side.start(c.io) orelse return;
            defer for (0..side.builds[index].jobs) |_| side.free.post(c.io);
            if (try side.one(c, index) == .killed) {
                side.again[taken(&side.killed)] = index;
                c.report("preflight: {s}: the system killed it, or a process of the builds at once, for memory; it runs again alone once they end\n", .{side.builds[index].label});
            }
        }
    }

    /// The next build, by index, its jobs held; null where every build has started.
    fn start(side: *SideBySide, io: std.Io) std.Io.Cancelable!?usize {
        var next = try side.next.acquire(io);
        defer next.deinit(io);
        const index = next.value().*;
        if (index >= side.builds.len) return null;
        next.value().* = index + 1;
        for (0..side.builds[index].jobs) |_| try side.free.wait(io);
        return index;
    }

    /// Adds one to `cell`, and returns the count before.
    fn taken(cell: *aegis.Atomic(Builds)) usize {
        const before = cell.fetchAdd(.fromRaw(1), .monotonic) catch aegis.assert.never("no more builds than a usize counts");
        return before.raw();
    }

    /// Whether `build` passed, what it asks for fetched first. A build that would not be configured
    /// for the fetch runs all the same, and says why.
    fn fetchedAndRun(_: *SideBySide, c: src.Context, build: Build) !bool {
        if (build.options) |options| if (try fetchFor(c, options) == .unreached) return error.PackagesNotFetched;
        return c.runChild(.{ .name = build.label, .argv = build.argv, .cwd = c.childCwd(), .environ_map = c.environ_map, .whole = true });
    }

    /// Runs `build` as a phase: its failure is counted, but for a kill by the system, which the
    /// caller decides on.
    fn one(side: *SideBySide, c: src.Context, index: usize) std.Io.Cancelable!enum { done, killed } {
        const build = side.builds[index];
        // The build's tree at its most, with the jobs it ran at once, in the job's summary.
        var peak: ?src.Peak = null;
        var ended: ?conduit.Term = null;
        var measured = c;
        measured.peak = &peak;
        measured.ended = &ended;
        const killed_before = side.outOfMemory(c);
        const timer = phases.Timer.begin(c, build.label);
        defer timer.endWith(c, side.log, if (peak) |p| phases.Memory.sampled(p.tree, p.single, build.jobs) else null);
        const passed = side.fetchedAndRun(measured, build) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                _ = taken(&side.failed);
                c.report("preflight: {s}: failed ({t})\n", .{ build.label, err });
                return .done;
            },
        };
        if (side.ended.len != 0) {
            const took = timer.seconds(c);
            const until = if (c.environ_map) |environ| environ.get("PREFLIGHT_DEADLINE") else null;
            side.ended[index] = .{ .seconds = took, .passed = passed, .cut = !passed and times.cutOff(c.io, until, took) };
        }
        if (passed) return .done;
        // Windows' runs end by status, never by a signal.
        if (builtin.target.os.tag != .windows) if (ended) |term| if (term == .signal and term.signal == .KILL) return .killed;
        if (killed_before) |before| if (side.outOfMemory(c)) |now| if (now > before) return .killed;
        _ = taken(&side.failed);
        c.report("preflight: {s}: failed\n", .{build.label});
        return .done;
    }

    /// How many processes the kernel has ended for want of memory since it started (`oom_kill`);
    /// null where it does not say: no Linux, or one that hides it.
    fn outOfMemory(side: *const SideBySide, c: src.Context) ?u64 {
        const text = seam.file(c.io, c.directory(), side.kernel_counts, c.a, .settings) catch return null;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| if (std.mem.cutPrefix(u8, line, "oom_kill ")) |count| return std.fmt.parseInt(u64, count, 10) catch null;
        return null;
    }
};

/// How long the build of the package's own checks may make no progress (its processes use no CPU
/// time) before it is ended, named: a check that builds a consumer from an empty cache fetches inside its
/// nested build, where nothing of preflight's bounds the fetch, and Zig's fetch has no read
/// timeout (uplink's check-cold-consumer waited 60 minutes on a stalled GitHub read). A build
/// that compiles makes progress, however long it takes.
pub const extra_stall = Wait.literal("300s").toIoDuration();

/// Runs the build of the package's own checks `argv`, named `name`, ended once it stalls (`extra_stall`).
pub fn runExtra(c: src.Context, name: []const u8, argv: []const []const u8) !void {
    return within(c, name, argv, extra_stall);
}

/// Runs `argv` as `execute` does, ended as a failure once its tree makes no progress for `limit`.
pub fn within(c: src.Context, name: []const u8, argv: []const []const u8, limit: std.Io.Duration) !void {
    if (!try c.runChild(.{ .name = name, .argv = argv, .cwd = c.childCwd(), .environ_map = c.environ_map, .limit = limit })) return error.CommandFailed;
}

/// Whether a finished child exited with status 0.
pub fn succeeded(result: seam.Ran) bool {
    return conduit.succeeded(result.term);
}

/// A wait between attempts, in whole seconds.
const Wait = aegis.units.Duration(.second, u32);

/// The waits between attempts the network did not refuse: 5 s, then 10 s.
pub const backoff = [_]std.Io.Duration{ Wait.literal("5s").toIoDuration(), Wait.literal("10s").toIoDuration() };

/// How long an attempt of a fetch may make no progress (its tree uses no CPU time) before it is
/// ended and tried again: a fetch stalled on the network waits, silent, until the job's time
/// runs out (588 s in its fetch, where every
/// other job's took 15 to 33 s from the same packages).
pub const stall = stall_wait.toIoDuration();
const stall_wait = Wait.literal("60s");

/// How long an attempt that only waits on the network, a git's, may make no progress (its tree
/// uses no CPU time) before it is ended and tried again. git leaves a connection that never
/// completes to curl, whose own bound is 300 s: conduit's pinned job waited that
/// for aegis's remote in `preflight pin`, then failed red, on its first try.
pub const net_stall = net_stall_wait.toIoDuration();
const net_stall_wait = Wait.literal("30s");

/// How long the tries of a fetch may wait out a network that refuses them (`held.fetchSeconds`).
pub fn refusalsWithin(c: src.Context) !std.Io.Duration {
    return Wait.fromRaw(try held.fetchSeconds(if (c.environ_map) |environ| environ.get("PREFLIGHT_JOB_TIMEOUT") else null)).toIoDuration();
}

/// Runs `argv` for a fetch the network may fail or stall, again after each failure until the
/// waits are used (`tries.Tries`): up to three times, `backoff` between them on `c.io`, where an
/// attempt that makes no progress for `stall` fails; and for as long as `refusalsWithin` where
/// what it printed says the network refused it, counted again from each attempt that brought a
/// package, to half the job's time (`held.jobHalf`). Each retry names the command it runs again, and
/// the last says why there is none and how many packages are missing.
pub fn retry(c: src.Context, name: []const u8, argv: []const []const u8) !void {
    if (try tried(c, name, argv, .again) != .passed) return error.CommandFailed;
}

/// How a fetch's tries ended: `unreached` where the network never gave what it asked for or no try
/// ended of itself; `failed` and `undeclared` in the build's own word.
const Tried = enum { passed, unreached, failed, undeclared };

/// `retry`, and how it ended. `own`: what an attempt that ended of itself, no network having
/// refused it, is taken for: a failure as any other, tried again, or the build's own word, which
/// a second try would only hear again.
fn tried(c: src.Context, name: []const u8, argv: []const []const u8, own: enum { again, final }) !Tried {
    var waits: tries.Tries = .init(c.io, &backoff, try refusalsWithin(c));
    // Without an environment (the checks' own tests) no store is the run's, and no package counts.
    const cache = if (c.environ_map) |environ| of: {
        if (try held.jobHalf(c.io, environ.get("PREFLIGHT_JOB_TIMEOUT"), environ.get("PREFLIGHT_STARTED"))) |half| waits.last = std.Io.Timestamp.now(c.io, .awake).addDuration(half);
        // Nor where Zig names no store, as with no home: the build it runs says what it lacks.
        break :of caches.globalCache(c) catch |err| switch (err) {
            error.ZigEnvironmentFailed => null,
            else => |e| return e,
        };
    } else null;
    while (true) {
        var said: []const u8 = "";
        var errors: src.PrintedErrors = .{};
        var ended: ?conduit.Term = null;
        var at = c;
        at.ended = &ended;
        const before = if (cache) |path| tries.stored(c.io, path) else null;
        if (try at.runChild(.{ .name = name, .argv = argv, .cwd = c.childCwd(), .environ_map = c.environ_map, .limit = stall, .said = &said, .errors = &errors })) return .passed;
        const failure = tries.read(said);
        if (own == .final and failure == .other and ended != null and ended.? == .exited) return if (undeclares(said)) .undeclared else .failed;
        if (cache) |path| waits.brought(before, tries.stored(c.io, path));
        const whole = try std.mem.join(c.a, " ", argv);
        const wait = waits.next(failure) orelse {
            if (failure == .refused) c.report("preflight: {s} (`{s}`): the network refused it, and try {d} was its last: {f}{s}\n", .{ name, whole, waits.failed(), std.fmt.alt(waits, .writeStopped), try missing(c.a, errors.count) });
            return .unreached;
        };
        switch (failure) {
            .refused => c.report("preflight: {s} (`{s}`): the network refused it; try {d} in {f}\n", .{ name, whole, waits.failed() + 1, wait }),
            .other => c.report("preflight: {s} (`{s}`) failed or made no progress for {d} s; try {d} in {f}\n", .{ name, whole, stall_wait.raw(), waits.failed() + 1, wait }),
        }
        try std.Io.sleep(c.io, wait, .awake);
    }
}

/// How many packages a refused fetch did without, for its last line: Zig prints an error at the
/// place in its manifest of each it did not get. Empty where none was read.
fn missing(a: std.mem.Allocator, errors: usize) ![]const u8 {
    if (errors == 0) return "";
    return a.print("; {d} package{s} still missing", .{ errors, if (errors == 1) "" else "s" });
}

/// Whether what a configure `said` is that the build does not declare preflight's options, which
/// `addCi` does: its `build` returned before that. Zig names each option refused, then each the
/// build has, and says this last line of the root's own options alone; a long list leaves only that
/// in what is kept of a run's output.
pub fn undeclares(said: []const u8) bool {
    const key = "invalid option: \"";
    var rest = said;
    while (std.mem.find(u8, rest, key)) |at| {
        rest = rest[at + key.len ..];
        if (!own_options.isOwn(rest[0 .. std.mem.findScalar(u8, rest, '"') orelse return false])) return false;
    }
    return std.mem.find(u8, said, "to access the help menu: zig build -h") != null;
}

/// Whether what a configure `said` is that the network refused it a package (`tries.read`).
pub fn refused(said: []const u8) bool {
    return tries.read(said) == .refused;
}

/// The option among `build_args`, a job's, that only a run at the desk takes
/// (`own_options.at_the_desk`); null where none is.
pub fn atTheDesk(build_args: []const u8) ?[]const u8 {
    var tokens = std.mem.tokenizeAny(u8, build_args, " \t\r\n");
    while (tokens.next()) |token| if (std.mem.startsWith(u8, token, "-D")) for (own_options.at_the_desk) |name| {
        if (std.mem.eql(u8, optionName(token), name)) return token;
    };
    return null;
}

test "a job's build arguments name the option only the desk takes, however it is given" {
    try std.testing.expectEqual(null, atTheDesk("-Doptimize=debug -Dci-workers=2 ci-unpassed"));
    try std.testing.expectEqualStrings("-Dci-unpassed", atTheDesk("-Doptimize=debug -Dci-unpassed").?);
    try std.testing.expectEqualStrings("-Dci-unpassed=true", atTheDesk("-Dci-unpassed=true -Dci-workers=2").?);
    try std.testing.expectEqualStrings("-Dci-repeat=30s", atTheDesk("-Dci-repeat=30s").?);
}

/// How a fetch for one more configuration of the build ended.
pub const Fetched = enum { fetched, unreached, unconfigured, undeclared };

fn fetchedAs(ended: Tried) Fetched {
    return switch (ended) {
        .passed => .fetched,
        .unreached => .unreached,
        .failed => .unconfigured,
        .undeclared => .undeclared,
    };
}

/// Fetches what the build asks for configured with `options`, each try bounded and the network's
/// refusals waited out (`retry`). `unreached` where the network never gave it, or no try ended;
/// `unconfigured` where the build itself refuses the options, which what configures it so says
/// where it matters. A build that returns for want of a lazy package before `addCi` declares none
/// of preflight's options yet, and Zig refuses an undeclared one before it fetches anything: the
/// package's own options go first there, then all of them; `undeclared` where they are undeclared
/// even then, every package there.
pub fn fetchFor(c: src.Context, options: []const []const u8) !Fetched {
    const whole = try listing(c, options);
    const first = try tried(c, "fetch", whole, .final);
    if (first != .undeclared) return fetchedAs(first);
    var package: std.ArrayList([]const u8) = .empty;
    for (options) |option| if (!own_options.isOwn(optionName(option))) try package.append(c.a, option);
    if (package.items.len == options.len) return .undeclared;
    c.report("preflight: fetch: the build declares preflight's options only once what it asks for before them is fetched, so its own go first\n", .{});
    const own = try tried(c, "fetch", try listing(c, package.items), .final);
    return fetchedAs(if (own == .passed) try tried(c, "fetch", whole, .final) else own);
}

fn listing(c: src.Context, options: []const []const u8) ![]const []const u8 {
    return c.buildOf(try std.mem.concat(c.a, []const u8, &.{ &.{"--list-steps"}, options }));
}

/// The name of an option `-D<name>[=value]`.
fn optionName(option: []const u8) []const u8 {
    const name = std.mem.cutPrefix(u8, option, "-D") orelse option;
    return name[0 .. std.mem.findScalar(u8, name, '=') orelse name.len];
}

/// The fetch a job makes: configure the build it runs and build nothing.
/// Zig fetches what that configuration asks for and no more, so a lazy
/// dependency only another job asks for is never fetched and its build
/// script never compiles here (a Zig it does not support cannot stop this
/// job's tests). The first pass takes no arguments: an option a lazy
/// dependency declares (`-Dci-lint`) is unknown until it is fetched, and Zig
/// refuses an unknown option before it fetches anything. The second takes
/// the job's, for what they ask for besides.
pub fn fetches(c: src.Context, build_args: []const u8) ![]const []const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    try words.append(c.a, "--list-steps");
    const bare = words.items.len;
    var tokens = std.mem.tokenizeAny(u8, build_args, " \t\r\n");
    while (tokens.next()) |token| try words.append(c.a, token);
    const first = try c.buildOf(words.items[0..bare]);
    if (words.items.len == bare) return c.a.dupe([]const []const u8, &.{first});
    return c.a.dupe([]const []const u8, &.{ first, try c.buildOf(words.items) });
}

test "builds side by side each run, never more at once than the workers; a failure fails the run once every build has ended, and a build the system kills runs again alone" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Each build says how many builds were running as it started, holds a moment, and ends.
    const counted = [_][]const u8{ "/bin/sh", "-c", "touch running.$$; ls running.* | wc -l >> seen; sleep 0.2; rm running.$$; echo >> done" };
    var builds: [6]SideBySide.Build = @splat(.{ .label = "a build", .argv = &counted });
    var side: SideBySide = .{ .c = .{ .a = a, .io = io, .dir = .of(tmp.dir) }, .log = .{}, .builds = &builds };
    try side.run(2);
    const seen = try tmp.dir.readFileAlloc(io, "seen", a, .limited(1 << 10));
    var lines = std.mem.tokenizeScalar(u8, seen, '\n');
    var starts: usize = 0;
    while (lines.next()) |line| : (starts += 1) {
        const running = try std.fmt.parseUnsigned(usize, std.mem.trim(u8, line, " \t"), 10);
        try std.testing.expect(running >= 1 and running <= 2);
    }
    try std.testing.expectEqual(builds.len, starts);
    // A build that holds three of four jobs leaves one build beside it, and those after it wait for
    // no more than theirs.
    try tmp.dir.deleteFile(io, "seen");
    var wide = builds;
    wide[0].jobs = 3;
    wide[0].argv = &.{ "/bin/sh", "-c", "touch wide; sleep 0.6; rm wide" };
    for (wide[1..]) |*build| build.argv = &.{ "/bin/sh", "-c", "touch running.$$; if [ -e wide ]; then ls running.* | wc -l >> seen; fi; sleep 0.1; rm running.$$" };
    var dealt: SideBySide = .{ .c = .{ .a = a, .io = io, .dir = .of(tmp.dir) }, .log = .{}, .builds = &wide };
    try dealt.run(4);
    var beside = std.mem.tokenizeScalar(u8, try tmp.dir.readFileAlloc(io, "seen", a, .limited(1 << 10)), '\n');
    while (beside.next()) |line| try std.testing.expectEqualStrings("1", std.mem.trim(u8, line, " \t"));
    try std.testing.expectEqual(4, dealt.free.permits);
    // One build fails: the others still run, and the run fails with one counted.
    try tmp.dir.deleteFile(io, "done");
    builds[1].argv = &.{ "/bin/sh", "-c", "exit 1" };
    var failing: SideBySide = .{ .c = .{ .a = a, .io = io, .dir = .of(tmp.dir) }, .log = .{}, .builds = &builds };
    try std.testing.expectError(error.CommandFailed, failing.run(2));
    try std.testing.expectEqual(@as(usize, 1), failing.failed.load(.monotonic).raw());
    try std.testing.expectEqual(builds.len - 1, std.mem.count(u8, try tmp.dir.readFileAlloc(io, "done", a, .limited(1 << 10)), "\n"));
    // One build the system kills, as its out-of-memory killer would: it runs again alone, after
    // the others, and passing then, the run passes.
    try tmp.dir.deleteFile(io, "done");
    builds[1].argv = &.{ "/bin/sh", "-c", "if [ -e killed ]; then ls running.* 2> /dev/null | wc -l > alone; echo >> done; else touch killed; kill -KILL $$; fi" };
    var killed: SideBySide = .{ .c = .{ .a = a, .io = io, .dir = .of(tmp.dir) }, .log = .{}, .builds = &builds };
    try killed.run(2);
    try std.testing.expectEqual(@as(usize, 1), killed.killed.load(.monotonic).raw());
    try std.testing.expectEqual(@as(usize, 0), killed.failed.load(.monotonic).raw());
    try std.testing.expectEqual(builds.len, std.mem.count(u8, try tmp.dir.readFileAlloc(io, "done", a, .limited(1 << 10)), "\n"));
    try std.testing.expectEqualStrings("0", std.mem.trim(u8, try tmp.dir.readFileAlloc(io, "alone", a, .limited(64)), " \t\n"));
    // Killed alone too, it fails the run.
    builds[1].argv = &.{ "/bin/sh", "-c", "kill -KILL $$" };
    var again: SideBySide = .{ .c = .{ .a = a, .io = io, .dir = .of(tmp.dir) }, .log = .{}, .builds = &builds };
    try std.testing.expectError(error.CommandFailed, again.run(2));
    try std.testing.expectEqual(@as(usize, 1), again.failed.load(.monotonic).raw());
    // A compiler it started killed for memory: the build itself exits, as Zig's does, and the
    // kernel's count alone says why. It too runs again alone.
    try tmp.dir.deleteFile(io, "killed");
    try tmp.dir.writeFile(io, .{ .sub_path = "vmstat", .data = "nr_free_pages 9\noom_kill 3\noom_kill_x 1\n" });
    builds[1].argv = &.{ "/bin/sh", "-c", "if [ -e killed ]; then exit 0; fi; touch killed; printf 'nr_free_pages 1\\noom_kill 4\\n' > vmstat.next; mv vmstat.next vmstat; exit 1" };
    var starved: SideBySide = .{ .c = .{ .a = a, .io = io, .dir = .of(tmp.dir) }, .log = .{}, .builds = &builds, .kernel_counts = "vmstat" };
    try starved.run(2);
    try std.testing.expect(starved.killed.load(.monotonic).raw() >= 1);
    // One that fails with no such kill is a failure, and runs once.
    builds[1].argv = &.{ "/bin/sh", "-c", "exit 1" };
    var plain: SideBySide = .{ .c = .{ .a = a, .io = io, .dir = .of(tmp.dir) }, .log = .{}, .builds = &builds, .kernel_counts = "vmstat" };
    try std.testing.expectError(error.CommandFailed, plain.run(2));
    try std.testing.expectEqual(@as(usize, 0), plain.killed.load(.monotonic).raw());
}

test "a fetch is retried twice, after 5 s and then 10 s, on the context's clock" {
    const Clock = @import("shakedown").Clock;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var clock: Clock = .init(std.testing.io, .{});
    // Every attempt fails at once, run by no process: the clock is the waits' alone.
    const Failing = struct {
        fn run(_: src.Context, _: src.Child) anyerror!bool {
            return false;
        }
    };
    const c: src.Context = .{ .a = arena.allocator(), .io = clock.io(), .bound = &Failing.run };
    const start = clock.read(.awake);
    const Attempt = struct {
        result: anyerror!void = {},
        const Self = @This();
        fn run(context: src.Context, attempt: *Self) void {
            attempt.result = retry(context, "fetch", &.{ "zig", "fetch" });
        }
    };
    var attempt: Attempt = .{};
    const thread = try std.Thread.spawn(.{}, Attempt.run, .{ c, &attempt });
    const barrier: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
    var waited: i96 = 0;
    for (backoff) |wait| {
        try clock.awaitArmed(1, barrier);
        waited += wait.nanoseconds;
        try std.testing.expectEqual(start.nanoseconds + waited, clock.nextDeadline().?.raw.nanoseconds);
        clock.advance(wait);
    }
    thread.join();
    try std.testing.expectError(error.CommandFailed, attempt.result);
    try std.testing.expectEqual(null, clock.nextDeadline());
}

test "a fetch the network refused waits longer than its short waits, on the context's clock, and is tried until it is let in" {
    const Clock = @import("shakedown").Clock;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var clock: Clock = .init(std.testing.io, .{});
    const Refusing = struct {
        var calls: usize = 0;
        /// Refused four times, one more than the short waits allow, as Zig says it.
        fn run(_: src.Context, child: src.Child) anyerror!bool {
            calls += 1;
            if (calls == 5) return true;
            child.said.?.* = "build.zig.zon:9:20: error: unable to discover remote git server capabilities: ProtocolError\n";
            return false;
        }
    };
    Refusing.calls = 0;
    var held_text: std.Io.Writer.Allocating = .init(arena.allocator());
    const c: src.Context = .{ .a = arena.allocator(), .io = clock.io(), .bound = &Refusing.run, .held = &held_text };
    const Attempt = struct {
        result: anyerror!void = {},
        fn run(context: src.Context, attempt: *@This()) void {
            attempt.result = retry(context, "fetch", &.{ "zig", "build", "--list-steps" });
        }
    };
    var attempt: Attempt = .{};
    const thread = try std.Thread.spawn(.{}, Attempt.run, .{ c, &attempt });
    const barrier: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
    for ([_]i64{ 10, 20, 40, 80 }) |least| {
        try clock.awaitArmed(1, barrier);
        const wait: std.Io.Duration = .{ .nanoseconds = clock.nextDeadline().?.raw.nanoseconds - clock.read(.awake).nanoseconds };
        try std.testing.expect(wait.toSeconds() >= least and wait.toMilliseconds() <= 2 * least * 1000);
        clock.advance(wait);
    }
    thread.join();
    try attempt.result;
    try std.testing.expectEqual(@as(usize, 5), Refusing.calls);
    try std.testing.expect(std.mem.find(u8, held_text.written(), "(`zig build --list-steps`): the network refused it; try 5 in ") != null);
}

test "a refused fetch that brought a package has its time again, to half the job's and no further, and the line that gives up says which bound ended it and what is missing" {
    const Clock = @import("shakedown").Clock;
    // Refused with a package more in the store each time, as a fetch of hundreds on a network that
    // cuts some of them, or with none; let in at the try `passes`.
    const Fetching = struct {
        var store: std.Io.Dir = undefined;
        var takes: std.Io.Duration = undefined;
        var brings: bool = undefined;
        var passes: usize = undefined;
        var calls: usize = 0;
        fn run(c: src.Context, child: src.Child) anyerror!bool {
            calls += 1;
            try std.Io.sleep(c.io, takes, .awake);
            if (calls == passes) return true;
            if (brings) try store.writeFile(c.io, .{ .sub_path = try c.a.print("package-{d}.tar.gz", .{calls}), .data = "" });
            const said = "build.zig.zon:9:20: error: unable to unpack tarball to temporary directory: ReadFailed\n";
            child.said.?.* = said;
            _ = child.errors.?.read(said);
            return false;
        }
    };
    const Attempt = struct {
        result: anyerror!void = {},
        fn run(context: src.Context, attempt: *@This()) void {
            attempt.result = retry(context, "fetch", &.{ "zig", "build", "--list-steps" });
        }
    };
    const why = "the network refused it, and try ";
    for ([_]struct { job: ?[]const u8, takes: i64, brings: bool, passes: usize, calls: usize, said: ?[]const u8 }{
        // The first try takes all but ten of its 300 s, less than the shortest wait.
        .{ .job = null, .takes = 290, .brings = true, .passes = 3, .calls = 3, .said = null },
        .{ .job = null, .takes = 290, .brings = false, .passes = 3, .calls = 1, .said = why ++ "1 was its last: no time for another in the 300 s they have without a package; 1 package still missing\n" },
        // A job of ten minutes: 150 s from each package, and never past the job's fifth minute.
        .{ .job = "10", .takes = 145, .brings = true, .passes = 9, .calls = 2, .said = why ++ "2 was its last: no time for another in half the job's limit, where they end whatever they bring; 1 package still missing\n" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "p");
        Fetching.store = try tmp.dir.openDir(std.testing.io, "p", .{});
        defer Fetching.store.close(std.testing.io);
        Fetching.takes = .fromSeconds(case.takes);
        Fetching.brings = case.brings;
        Fetching.passes = case.passes;
        Fetching.calls = 0;
        var environ: std.process.Environ.Map = .init(a);
        try environ.put("ZIG_GLOBAL_CACHE_DIR", try tmp.dir.realPathFileAlloc(std.testing.io, ".", a));
        if (case.job) |minutes| try environ.put("PREFLIGHT_JOB_TIMEOUT", minutes);
        var clock: Clock = .init(std.testing.io, .{});
        var held_text: std.Io.Writer.Allocating = .init(a);
        const c: src.Context = .{ .a = a, .io = clock.io(), .bound = &Fetching.run, .environ_map = &environ, .held = &held_text };
        var attempt: Attempt = .{};
        const thread = try std.Thread.spawn(.{}, Attempt.run, .{ c, &attempt });
        const barrier: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
        // Each try's own time, and each wait between two.
        for (0..2 * case.calls - 1) |_| {
            try clock.awaitArmed(1, barrier);
            clock.advance(.{ .nanoseconds = clock.nextDeadline().?.raw.nanoseconds - clock.read(.awake).nanoseconds });
        }
        thread.join();
        errdefer std.debug.print("{s}", .{held_text.written()});
        try std.testing.expectEqual(case.calls, Fetching.calls);
        if (case.said) |said| {
            try std.testing.expectError(error.CommandFailed, attempt.result);
            try std.testing.expect(std.mem.endsWith(u8, held_text.written(), said));
        } else try attempt.result;
    }
}

test "the fetch configures the job's build, first with no options, then with its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const passes = try fetches(.{ .a = arena.allocator(), .io = std.testing.io }, " -Doptimize=debug\t-Dci-lint=false\n");
    try std.testing.expectEqual(@as(usize, 2), passes.len);
    try std.testing.expectEqual(@as(usize, 3), passes[0].len);
    try std.testing.expectEqualStrings("--list-steps", passes[0][2]);
    try std.testing.expectEqual(@as(usize, 5), passes[1].len);
    try std.testing.expectEqualStrings("-Dci-lint=false", passes[1][4]);
    try std.testing.expectEqual(@as(usize, 1), (try fetches(.{ .a = arena.allocator(), .io = std.testing.io }, "")).len);
}

test "a fetch for one more configuration ends at the build's own word, waits out the network, and gives a build that returns before addCi its own options first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Build = struct {
        const Answer = struct { said: []const u8 = "", passes: bool = false, ended: ?u8 = 1 };
        var answers: []const Answer = &.{};
        var ran: [4][]const u8 = undefined;
        var calls: usize = 0;
        fn run(c: src.Context, child: src.Child) anyerror!bool {
            const answer = answers[calls];
            ran[calls] = try std.mem.join(c.a, " ", child.argv[3..]);
            calls += 1;
            child.said.?.* = answer.said;
            c.ended.?.* = if (answer.ended) |code| .{ .exited = if (answer.passes) 0 else code } else null;
            return answer.passes;
        }
    };
    const own = "-Dtarget=x86_64-windows";
    const all = "-Dci-lint=false " ++ own;
    const undeclared = "error: invalid option: \"ci-lint\"\ninfo: available option: \"target\": \ninfo: to access the help menu: zig build -h\n";
    for ([_]struct { []const Build.Answer, Fetched, []const []const u8 }{
        .{ &.{.{ .passes = true }}, .fetched, &.{all} },
        // Its own refusal is heard once.
        .{ &.{.{ .said = "error: no such system\n" }}, .unconfigured, &.{all} },
        .{ &.{ .{ .said = undeclared }, .{ .passes = true }, .{ .passes = true } }, .fetched, &.{ all, own, all } },
        .{ &.{ .{ .said = undeclared }, .{ .passes = true }, .{ .said = undeclared } }, .undeclared, &.{ all, own, all } },
        .{ &.{ .{ .said = undeclared }, .{ .said = "error: no such system\n" } }, .unconfigured, &.{ all, own } },
    }) |case| {
        const answers, const ended, const ran = case;
        Build.answers = answers;
        Build.calls = 0;
        var held_text: std.Io.Writer.Allocating = .init(arena.allocator());
        const c: src.Context = .{ .a = arena.allocator(), .io = std.testing.io, .bound = &Build.run, .held = &held_text };
        try std.testing.expectEqual(ended, try fetchFor(c, &.{ "-Dci-lint=false", own }));
        try std.testing.expectEqual(ran.len, Build.calls);
        for (ran, Build.ran[0..ran.len]) |expected, given| try std.testing.expectEqualStrings(expected, given);
    }
}

test "a build that returns before addCi is told by the options Zig says it does not declare, preflight's alone" {
    const last = "info: to access the help menu: zig build -h\n";
    for ([_]struct { []const u8, bool }{
        .{ "error: invalid option: \"ci-lint\"\nerror: invalid option: \"ci-bound\"\n" ++ last, true },
        // The end of a long list, as a run's bound keeps it.
        .{ "info: available option: \"target\": \n" ++ last, true },
        // An option of the package's own, or one a dependency does not declare.
        .{ "error: invalid option: \"ci-lint\"\nerror: invalid option: \"word\"\n" ++ last, false },
        .{ "info: available option: \"target\": \nerror: invalid option: \"word\"\n", false },
        .{ "error: no such system\n", false },
    }) |case| try std.testing.expectEqual(case[1], undeclares(case[0]));
}

test "each attempt of a fetch is bounded by the stall limit, and one that ends there is tried again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Bound = struct {
        var limits: [8]?std.Io.Duration = undefined;
        var calls: usize = 0;
        /// The bound ending each attempt at its limit, as a stalled fetch is ended.
        fn stalled(_: src.Context, child: src.Child) anyerror!bool {
            limits[calls] = child.limit;
            calls += 1;
            return false;
        }
    };
    Bound.calls = 0;
    var clock: @import("shakedown").Clock = .init(std.testing.io, .{});
    const c: src.Context = .{ .a = arena.allocator(), .io = clock.io(), .bound = Bound.stalled };
    const Attempt = struct {
        result: anyerror!void = {},
        fn run(context: src.Context, attempt: *@This()) void {
            attempt.result = retry(context, "fetch", &.{ "zig", "build", "--list-steps" });
        }
    };
    var attempt: Attempt = .{};
    const thread = try std.Thread.spawn(.{}, Attempt.run, .{ c, &attempt });
    const barrier: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
    for (backoff) |wait| {
        try clock.awaitArmed(1, barrier);
        clock.advance(wait);
    }
    thread.join();
    try std.testing.expectError(error.CommandFailed, attempt.result);
    try std.testing.expectEqual(backoff.len + 1, Bound.calls);
    for (Bound.limits[0..Bound.calls]) |limit| try std.testing.expectEqual(stall.nanoseconds, limit.?.nanoseconds);
}

test "the build of the package's own checks is bounded by its stall limit, and fails where the bound ends it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Bound = struct {
        var limit: ?std.Io.Duration = null;
        var name: []const u8 = "";
        /// The bound ending the build at its limit, as a stalled fetch inside it is ended.
        fn stalled(_: src.Context, child: src.Child) anyerror!bool {
            limit = child.limit;
            name = child.name;
            return false;
        }
    };
    const c: src.Context = .{ .a = arena.allocator(), .io = std.testing.io, .bound = Bound.stalled };
    try std.testing.expectError(error.CommandFailed, runExtra(c, "zig build check-cold-consumer", &.{ "zig", "build", "check-cold-consumer" }));
    try std.testing.expectEqual(extra_stall.nanoseconds, Bound.limit.?.nanoseconds);
    try std.testing.expectEqualStrings("zig build check-cold-consumer", Bound.name);
}
