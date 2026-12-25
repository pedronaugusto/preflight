//! The bound on one test, and on each run `bounded.zig` bounds: a watch, on any `Io`'s awake
//! clock, that ends the run once its process tree has made no progress for its limit, or once
//! the hosted job's deadline comes. Progress is the tree's CPU time (`runner/cputime.zig`): a
//! tree that hangs (a deadlock, a wait nothing completes) uses none, and a slow machine's still
//! uses some, so a busy host never fails a live run, where a bound on its wall time did (three of
//! preflight's own integration tests at a load average of 70). A tree the machine gives next to
//! nothing (its processes niced, beside a load) is ready to run all the while, which a hung one
//! is not: time spent waiting for a processor is told from rest (`runnableFloor`). A tree that spins uses CPU time
//! without end, so a test is also given an amount of it to use (`Bound.work`): CPU time, not wall
//! time, since a machine that slows a test gives it less and never more.
const std = @import("std");
// Compiled into every package's test binaries: std alone, as order.zig.

/// Waits until `done` is set or `limit` has passed on `io`'s awake clock,
/// from when this is called. Returns whether the limit passed first. A wake
/// that leaves `done` unset waits on for what is left.
pub fn expired(io: std.Io, done: *std.Io.Event, limit: std.Io.Duration) bool {
    const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = limit, .clock = .awake });
    while (!done.isSet()) {
        if (std.Io.Clock.Timestamp.compare(.now(io, .awake), .gte, deadline)) return true;
        done.waitTimeout(io, .{ .deadline = deadline }) catch |err| switch (err) {
            // The deadline, or a wake that left the test running: the clock says which.
            error.Timeout => {},
            // Nothing but the watched test may end the watch.
            error.Canceled => return false,
        };
    }
    return false;
}

/// Less CPU time than this over a whole limit is no progress for a run that is not a test (a
/// build, a fetch): what a hung tree's reading moves by, the systems counting a process's time in
/// clock ticks (Linux's 10 ms, Windows' 15.6 ms). A fetch waiting on a slow network uses little
/// more, and is live.
pub const progress_floor: std.Io.Duration = .fromMilliseconds(50);

/// Less CPU time than this over a whole limit is no progress for a test: a tenth of the limit, a
/// tenth of one core's time through it. A hung test's process can use CPU time at a steady small
/// rate with nothing of the test running: ThreadSanitizer's runtime thread used 24 ms a second in
/// relic's hung concurrent tests, 2.4 % of a core, and a floor of 50 ms let that run until the job
/// was ended. A test a loaded machine slows still gets more than a tenth of a core over a limit:
/// at a load average of 70 on 13 cores, a runnable thread's share is 18 %.
pub fn testFloor(limit: std.Io.Duration) std.Io.Duration {
    return .fromNanoseconds(@max(@divTrunc(limit.nanoseconds, 10), progress_floor.nanoseconds));
}

/// Ready to run for this long within a limit, running or waiting for a processor, is progress
/// too: half the limit, and half a second at least, which the watch's own thread, ready for a
/// moment at each reading, does not come to under a short limit on a loaded machine. A test's niced children that needed 9.9 s of CPU time at a load average of
/// 55 to 85 used less than a tenth of the limit in it, and were ended twice as hung; a process
/// that works is ready nearly all the time, however little it gets. Not `testFloor`'s tenth: a hung
/// test's sanitizer thread, 2.4 % of a core, is ready for several times what it uses where every
/// processor is taken.
pub fn runnableFloor(limit: std.Io.Duration) std.Io.Duration {
    return .fromNanoseconds(@max(@divTrunc(limit.nanoseconds, 2), 500 * std.time.ns_per_ms));
}

/// What one run is given: how long its tree may make no progress, and what is left of its job
/// when the job's deadline comes sooner, so a job running out of time ends in the run it was
/// in, named, before the host cancels it unnamed.
pub const Bound = struct {
    /// How long the tree may make no progress; null bounds the run by the job's deadline alone.
    limit: ?std.Io.Duration,
    /// What is left of the job's time when the bound is taken; null outside a hosted job.
    job: ?std.Io.Duration,
    /// The CPU time the tree may use in all; null for a run whose work has no such bound (a build).
    /// Read only where there is a `limit`, whose samples it is counted over.
    work: ?std.Io.Duration = null,
    /// The CPU time the tree must use within a limit to make progress: `progress_floor`, or a
    /// test's `testFloor`.
    floor: std.Io.Duration = progress_floor,

    /// Whether the job's time had run out when the bound was taken.
    pub fn outOfTime(b: Bound) bool {
        return if (b.job) |left| left.nanoseconds == 0 else false;
    }
};

/// How long a run bounded by the job's deadline alone may make no progress where no job sets one, at
/// the desk: a nested build that hung there stood for ten hours. Three times what a run with a
/// bound of its own is given (`runs.default_limit`), so a run inside it ends first and is named.
pub const desk_limit: std.Io.Duration = .fromSeconds(900);

/// Less CPU time than this over `desk_limit` is no progress: a hundredth of it. Such a run holds
/// nested builds, whose own watchers read their trees all the while: one uses half a millisecond a
/// second (macOS, 1,450 processes), three times `progress_floor` over a limit, and would keep a
/// hung run alive. A download that crawls, which uses next to none, has the whole limit.
pub const desk_floor: std.Io.Duration = .fromNanoseconds(@divExact(desk_limit.nanoseconds, 100));

/// How long a run that is no test may make no progress, and what it must use to make some, by the
/// limit it was given and the job's deadline.
pub fn progressOf(limit: ?std.Io.Duration, job_deadline: ?i64) struct { limit: ?std.Io.Duration, floor: std.Io.Duration } {
    if (limit == null and job_deadline == null) return .{ .limit = desk_limit, .floor = desk_floor };
    return .{ .limit = limit, .floor = progress_floor };
}

/// The CPU time a test may use, its processes' together, by how long it may make no progress:
/// ten minutes for the default two. A test past it spins, or is too large to be one test.
pub fn testWork(limit: std.Io.Duration) std.Io.Duration {
    return .fromNanoseconds(limit.nanoseconds *| 5);
}

/// How long before the job's deadline a run inside the job's build ends. The gate ends that build
/// at the deadline itself: a run given the same one was killed with it, its name unsaid.
pub const naming_s = 20;

/// The deadline of a run inside the job's build, by the job's own.
pub fn innerDeadline(job_deadline: ?i64) ?i64 {
    return (job_deadline orelse return null) -| naming_s;
}

/// How long before the job's deadline the runner's supervisor ends tests that did not end by their
/// own watchdog (`naming_s`), which is a thread of the tests' process: one stopped whole, or
/// stuck as it exits, has none. A worker's supervisor ends its tests before the dispatcher's
/// ends them all, and both before the replay or the gate ends the run.
pub const supervising_s = 10;
pub const worker_supervising_s = 15;

/// How long a supervisor gives its tests at the least, however late they started: their watchdog
/// names the first of them then, as one that did not start.
pub const supervised_least: std.Io.Duration = .fromSeconds(5);

/// How long a supervisor gives the tests it started now, by the job's deadline; null for a job
/// with none.
pub fn supervised(io: std.Io, job_deadline: ?i64, worker: bool) ?std.Io.Duration {
    const before: i64 = if (worker) worker_supervising_s else supervising_s;
    const left = bound(io, null, (job_deadline orelse return null) -| before).job orelse return null;
    return .fromNanoseconds(@max(left.nanoseconds, supervised_least.nanoseconds));
}

/// `job_deadline` is the job's, in seconds of `io`'s real clock, or null for a
/// job with none.
pub fn bound(io: std.Io, limit: ?std.Io.Duration, job_deadline: ?i64) Bound {
    const seconds = job_deadline orelse return .{ .limit = limit, .job = null };
    const now = std.Io.Clock.real.now(io).nanoseconds;
    const left = @as(i96, seconds) * std.time.ns_per_s - now;
    return .{ .limit = limit, .job = .fromNanoseconds(@max(left, 0)) };
}

/// How a watch ended.
pub const Ending = union(enum) {
    /// The run ended first.
    done,
    /// Its tree made no progress for the whole limit.
    stalled,
    /// Its tree used all the CPU time it was given: it spins.
    spun,
    /// It was running when the job's time ran out.
    job_ran_out,
    /// The job's time had run out before its turn: it never ran.
    not_started,
    /// Its tree's CPU time could not be read: a run whose progress is unknown is not let run on
    /// as if it made some.
    unread: anyerror,
};

/// Watches a run until `done` is set, its tree makes no progress for `b.limit` or has used
/// `b.work`, or the job's time in `b` runs out. `reading.read()` gives the tree's CPU time as
/// `cpu` and its time spent waiting for a processor as `waited`, in nanoseconds, any counts that
/// grow as the tree works and waits; a count falling (a process left the tree with its time) is no
/// progress, and what it grows by from there is. Progress is `b.floor` of CPU time used since the
/// last progress, or `runnableFloor` of both together: a tree using it at a steady rate under
/// `b.floor` a limit never reaches it within one, and is ended once the limit has passed. Only CPU
/// time counts toward `b.work`.
pub fn watch(io: std.Io, done: *std.Io.Event, b: Bound, reading: anytype) Ending {
    if (b.outOfTime()) return .not_started;
    const start: std.Io.Clock.Timestamp = .now(io, .awake);
    const job_end: ?std.Io.Clock.Timestamp = if (b.job) |left| start.addDuration(.{ .raw = left, .clock = .awake }) else null;
    const limit = b.limit orelse {
        const left = b.job orelse unreachable; // a run with neither bound is not watched
        return if (expired(io, done, left)) .job_ran_out else .done;
    };
    // The reading before this one, the CPU time at the last progress, and what the tree was ready
    // to run for since it.
    var last = reading.read() catch |err| return .{ .unread = err };
    var mark: u64 = last.cpu;
    var ready: u64 = 0;
    var since = start;
    // What the tree used since the watch began: the rises between readings alone, a fall being a
    // process that left with its time.
    var used: u64 = 0;
    const every = sampling(limit);
    while (true) {
        var next: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = every, .clock = .awake });
        if (job_end) |end| if (std.Io.Clock.Timestamp.compare(end, .lt, next)) {
            next = end;
        };
        done.waitTimeout(io, .{ .deadline = next }) catch |err| switch (err) {
            // The sample's time, or a wake that left the run going: read either way.
            error.Timeout => {},
            // Nothing but the watched run may end the watch.
            error.Canceled => return .done,
        };
        if (done.isSet()) return .done;
        const now: std.Io.Clock.Timestamp = .now(io, .awake);
        if (job_end) |end| if (std.Io.Clock.Timestamp.compare(now, .gte, end)) return .job_ran_out;
        const read = reading.read() catch |err| return .{ .unread = err };
        const cpu: u64 = read.cpu;
        const ran = cpu -| last.cpu;
        used +|= ran;
        ready +|= ran +| (read.waited -| last.waited);
        last = read;
        if (b.work) |work| if (used >= work.nanoseconds) return .spun;
        if (cpu < mark) mark = cpu;
        if (cpu - mark >= b.floor.nanoseconds or ready >= runnableFloor(limit).nanoseconds) {
            mark = cpu;
            ready = 0;
            since = now;
            continue;
        }
        if (since.durationTo(now).raw.nanoseconds >= limit.nanoseconds) return .stalled;
    }
}

/// How often a watch reads its tree: an eighth of the limit, so a stall is ended within an
/// eighth of it past the limit, and at most once a second.
fn sampling(limit: std.Io.Duration) std.Io.Duration {
    return .fromNanoseconds(std.math.clamp(@divTrunc(limit.nanoseconds, 8), std.time.ns_per_ms, std.time.ns_per_s));
}

/// The job's deadline, as `PREFLIGHT_DEADLINE` holds it: whole seconds since
/// the epoch, or null where it is unset.
pub fn parseDeadline(text: ?[]const u8) error{InvalidDeadline}!?i64 {
    const value = text orelse return null;
    return std.fmt.parseInt(i64, value, 10) catch error.InvalidDeadline;
}

/// What a job does after its tests, before the host's limit: the caches'
/// save (zig.yml's `Save the caches`, two minutes at most), which runs
/// whatever the gate's outcome so that a job ended here still warms the next
/// run, and a minute for the steps after it.
pub const after_tests_s = 180;

/// What a job that saves nothing after its tests does then, before the host's
/// limit (`PREFLIGHT_SAVES=false`, zig.yml's ci jobs off the default branch:
/// a landing's and a pull request's, which save no cache): its steps' ends and
/// the runner's cleanup, 4 s in hull's ci job (49885131233), where a main
/// job's steps after its save took 15 s at the 99th of 575 and 63 s at most.
/// The 180 s a save needs cost hull's cold Linux job its tests (ci 49973723720).
pub const after_tests_unsaved_s = 60;

/// What `jobDeadline` fails with: a job that sets one of its start and limit
/// and not the other, either as no whole number, or `PREFLIGHT_SAVES` as
/// neither `true` nor `false`.
pub const JobDeadlineError = error{ IncompleteJobDeadline, InvalidJobStart, InvalidJobTimeout, InvalidJobSaves };

/// The hosted job's deadline, for `PREFLIGHT_DEADLINE`: when it started,
/// `PREFLIGHT_STARTED` seconds of the real clock, plus its limit,
/// `PREFLIGHT_JOB_TIMEOUT` minutes, less what it does after its tests:
/// `after_tests_unsaved_s` where `PREFLIGHT_SAVES` is `false`, else
/// `after_tests_s`; null outside a hosted job, which sets neither.
pub fn jobDeadline(env: *const std.process.Environ.Map) JobDeadlineError!?i64 {
    const started = env.get("PREFLIGHT_STARTED");
    const timeout = env.get("PREFLIGHT_JOB_TIMEOUT");
    if (started == null and timeout == null) return null;
    if (started == null or timeout == null) return error.IncompleteJobDeadline;
    const start = std.fmt.parseInt(i64, started.?, 10) catch return error.InvalidJobStart;
    const minutes = std.fmt.parseInt(i64, timeout.?, 10) catch return error.InvalidJobTimeout;
    // Checked: the values are the environment's, and an absurd one is refused, not wrapped.
    const limit = std.math.mul(i64, minutes, 60) catch return error.InvalidJobTimeout;
    const end = std.math.add(i64, start, limit) catch return error.InvalidJobTimeout;
    const saves = env.get("PREFLIGHT_SAVES") orelse "true";
    const after: i64 = if (std.mem.eql(u8, saves, "true")) after_tests_s else if (std.mem.eql(u8, saves, "false")) after_tests_unsaved_s else return error.InvalidJobSaves;
    return std.math.sub(i64, end, after) catch error.InvalidJobStart;
}
