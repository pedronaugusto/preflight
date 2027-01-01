//! `preflight measured`: the sizes ci/preflight.lock.json gives the planner, read from what a hosted
//! run's jobs took. Each job uploads its timings (`times.zig`): a line per step it ran, its
//! suite's place in the job, its seconds and whether its compile cache came cold, and a line
//! per test. A job's artifact names its tier and its plan's key (`timings-<tier>-<key>`), so
//! each line is read against the job the package's own plan makes, with the build's facts:
//! the leg a suite is (`Job.leg`, `Folded.leg`), the `shards` entry it is sized by
//! (`Job.sharded`). Only what a cold job took sizes a leg, a value or a suite: a step whose
//! compile cache was restored took less than a job must hold, and is named and left out, as a
//! failed one is. What is measured in part, a setup or a `shards` entry not every job of which,
//! in any tier, came cold, or the steps that passed of a leg or value not measured cold, is the
//! least a job must hold: it can raise a size and never lowers one. So is what a step the job's
//! time ran out on had taken (`times.Ran.cut`), and that is written where the lock has no size
//! for it: it may be the longest of all, and unmeasured it would weigh as the mean. A step the release's links are
//! dealt by (`steps_seconds`) is written at the least it took where nothing cold measured it: the
//! source checks restore the cache the default branch's saved, in a release's run too.
//! From the same lines it chooses the seed the shards' tests are dealt by (`shards_seed`, `Deal`),
//! and says how evenly that one and the one in force deal each suite.
//! A person runs it on a run's artifacts and commits what it writes; no run tunes itself.
const std = @import("std");
const aegis = @import("aegis");
const src = @import("source.zig");
const matrix = @import("matrix.zig");
const Lock = @import("lock.zig").Lock;
const times = @import("times.zig");
const dealt = @import("../dealt.zig");

/// A job's timings as `gh run download` leaves its artifact: `timings-<tier>-<key>/`, its steps
/// (`times.steps_file`) and its tests (`times.job_file`).
pub const Artifact = struct {
    tier: matrix.Tier,
    key: []const u8,
    steps: []const times.Ran,
    tests: []const times.Line,
};

/// A tier's jobs as the package's plan makes them.
pub const Plan = struct { tier: matrix.Tier, jobs: []const matrix.Job };

/// A measured value: a leg's or an option value's whole seconds, rounded up.
/// `cut`: among those a run measured in part, one the job's time ran out on.
pub const Entry = struct { name: []const u8, seconds: u64, cut: bool = false };

/// A `shards` entry measured: the fewest jobs its suite's share of its run fits in.
pub const Shard = struct { sharded: matrix.Job.Sharded, count: usize };

/// How a sharded suite's tests come out dealt: what those of its heaviest shard take over an even
/// share of all of them, in thousandths, 1000 where each shard takes the same. Each shard's times
/// are those of the runner it had, so it is as exact as the runners were alike.
pub const Deal = struct {
    /// The suite's, without its shard, and the first tier whose plan has it.
    name: []const u8,
    tier: matrix.Tier,
    shards: usize,
    /// By the seed in force, none where the lock has none.
    now: u64,
    /// By the one chosen (`Sizes.seed`); null where none was.
    chosen: ?u64 = null,
};

pub const Sizes = struct {
    /// What a job that holds Linux legs or option values, the jobs `setup_seconds` sizes, spends
    /// before its gate: the most one took, where every such job of the plans was measured cold
    /// or where that is past the size in force; null otherwise.
    setup: ?u64 = null,
    legs: []const Entry,
    /// The steps of the release's Linux jobs that hold links, by name (`matrix.measuredStep`).
    steps: []const Entry = &.{},
    options: []const Entry,
    shards: []const Shard,
    /// The seed whose worst deal over the package's sharded suites is the least, 0 where no seed's
    /// is less than none's; null, the one in force kept, where a suite was not measured whole.
    seed: ?u32 = null,
    deals: []const Deal = &.{},
    /// Each step, suite or size left out or held to a bound, and why.
    left: []const []const u8,
};

/// The artifact's tier and key from its directory's name, `timings-<tier>-<key>`; null for
/// any other directory.
pub fn named(name: []const u8) ?struct { tier: matrix.Tier, key: []const u8 } {
    const rest = if (std.mem.startsWith(u8, name, "timings-")) name["timings-".len..] else return null;
    const dash = std.mem.findScalar(u8, rest, '-') orelse return null;
    const tier = std.meta.stringToEnum(matrix.Tier, rest[0..dash]) orelse return null;
    if (rest.len == dash + 1) return null;
    return .{ .tier = tier, .key = rest[dash + 1 ..] };
}

/// Whether `step`'s seconds size a job: it passed, and its compile was cold or apart (its
/// suite replays or unpacks a compile of its own job's).
fn sizes(step: times.Ran) bool {
    return step.passed and (std.mem.eql(u8, step.cache, "cold") or std.mem.eql(u8, step.cache, "apart"));
}

/// The sizes `artifacts` measure against `plans`: each leg's and option value's seconds, the
/// most any cold run took, and each sharded suite's fewest jobs.
pub fn measure(a: std.mem.Allocator, inputs: matrix.Inputs, plans: []const Plan, artifacts: []const Artifact) !Sizes {
    var setup_took: u64 = 0;
    var legs: std.ArrayList(Entry) = .empty;
    var options: std.ArrayList(Entry) = .empty;
    // Those a run measured in part: what each took at the least.
    var legs_least: std.ArrayList(Entry) = .empty;
    var steps_taken: std.ArrayList(Entry) = .empty;
    var steps_least: std.ArrayList(Entry) = .empty;
    var options_least: std.ArrayList(Entry) = .empty;
    var left: std.ArrayList([]const u8) = .empty;
    var suites: std.ArrayList(Suite) = .empty;
    for (artifacts) |artifact| {
        const job = jobOf(plans, artifact) orelse {
            try left.append(a, try a.print("timings-{t}-{s}: no job of the package's {t} plan has that key (a run of another commit's plan)", .{ artifact.tier, artifact.key, artifact.tier }));
            continue;
        };
        const folded: []const matrix.Job.Folded = job.then orelse &.{};
        const deals = artifact.tier == .release and dealsLinks(plans);
        for (artifact.steps) |step| {
            const link_step = if (deals and step.value.len == 0 and step.suite <= folded.len) matrix.measuredStep(job, step.suite) else null;
            // The setup ended before the step began, whatever came of the step.
            if (step.setup) |before| if (sizedBySetup(job)) {
                setup_took = @max(setup_took, whole(before));
            };
            if (!sizes(step)) {
                try left.append(a, try a.print("{s}: {s}{s}{s}: {s}", .{ job.name, step.step, if (step.value.len == 0) "" else " ", step.value, if (step.cut) try a.print("cut off by the end of the job's time after {d} s, the least it takes", .{whole(step.seconds)}) else if (!step.passed) "failed" else if (step.cache.len == 0) "no compile cache named" else "its compile cache restored" }));
                if (!step.passed and !step.cut) continue;
                const least: Entry = .{ .name = step.value, .seconds = whole(step.seconds), .cut = step.cut };
                if (step.value.len != 0) try mostOf(a, &options_least, least);
                if (link_step) |name| try mostOf(a, &steps_least, .{ .name = name, .seconds = least.seconds, .cut = least.cut });
                continue;
            }
            const seconds = whole(step.seconds);
            if (link_step) |name| try most(a, &steps_taken, name, seconds);
            if (step.value.len != 0) {
                try most(a, &options, step.value, seconds);
                continue;
            }
            if (step.suite == 0) if (job.sharded) |sharded| try suites.append(a, .{
                .tier = artifact.tier,
                .name = matrix.baseName(job.name),
                .sharded = sharded,
                .seconds = step.seconds,
                .folded = foldedSeconds(artifact.steps, 1, withinEnd(folded, 0)),
                .setup = step.setup,
                .cold_setup = std.mem.eql(u8, step.setup_cache, "cold"),
                .tests = try testSeconds(a, artifact.tests, job.step),
                .compiled = compiledIn(artifact.tests, step),
            });
        }
        // Each leg with what runs within it, which follows it in the job to the next leg.
        var at: usize = 0;
        while (at <= folded.len) {
            const end = withinEnd(folded, at);
            defer at = end;
            const label = (if (at == 0) job.leg else folded[at - 1].leg) orelse continue;
            if (foldedSeconds(artifact.steps, at, end)) |seconds| {
                try most(a, &legs, label, whole(seconds));
            } else {
                try left.append(a, try a.print("{s}: {s}: a step of it, or one run within it, was not measured cold", .{ job.name, label }));
                const least = leastSeconds(artifact.steps, at, end);
                try mostOf(a, &legs_least, .{ .name = label, .seconds = whole(least.seconds), .cut = least.cut });
            }
        }
    }
    try raise(a, &legs, legs_least.items, inputs.lock.size("legs_seconds"), .left, &left);
    try raise(a, &steps_taken, steps_least.items, inputs.lock.size(matrix.steps_key), .written, &left);
    try raise(a, &options, options_least.items, inputs.lock.size("options_seconds"), .left, &left);
    const in_force = matrix.setupSeconds(inputs.lock);
    const took: ?u64 = if (setup_took > in_force or (setup_took != 0 and everySetupCold(plans, artifacts))) setup_took else null;
    if (took == null and setup_took != 0 and setup_took < in_force) try left.append(a, try a.print("setup_seconds: {d} kept, where the setups measured took {d}: a job it sizes was not measured cold", .{ in_force, setup_took }));
    if (took) |seconds| if (seconds > matrix.most_setup_seconds) try left.append(a, try a.print("setup_seconds: a job took {d} s before its gate, past the {d} a plan holds for it: {d} is written, and its jobs run past their size until its setup is shorter", .{ seconds, matrix.most_setup_seconds, matrix.most_setup_seconds }));
    const setup: ?u64 = if (took) |seconds| @min(seconds, matrix.most_setup_seconds) else null;
    // The sizes' budgets hold the setup written with them.
    var sized = inputs;
    if (setup) |seconds| sized.lock = try inputs.lock.with(a, matrix.setup_key, .{ .number = try a.print("{d}", .{seconds}) });
    const shards = try shardCounts(a, sized, plans, suites.items, &left);
    const by_seed = try dealsOf(a, inputs, plans, artifacts, shards, &left);
    return .{ .setup = setup, .legs = legs.items, .steps = steps_taken.items, .options = options.items, .shards = shards, .seed = by_seed.seed, .deals = by_seed.deals, .left = left.items };
}

/// The seeds tried, from 0, none: of 256 the best leaves two to four shards of a suite of
/// thousands of tests within a few hundredths of even, and it holds for later runs, as the tests
/// that weigh do not change with the machine.
const seeds_tried = 256;

/// A suite its jobs divide, each of its tests with the most any run measured took over it, in
/// microseconds: whole numbers, so that their sums are the same in whatever order a machine
/// lists the artifacts.
const Divided = struct {
    name: []const u8,
    tier: matrix.Tier,
    /// The jobs it takes from here: the count measured with it, or the one in force.
    shards: usize,
    tests: []const Weighed,
    /// What the binaries no shard divides took (`Config.unsharded`): the first shard's, whatever
    /// the seed.
    first: u64,

    const Weighed = struct { name: []const u8, micros: u64 };

    /// `Deal`'s measure of `seed`.
    fn uneven(suite: Divided, a: std.mem.Allocator, seed: u32) !u64 {
        const taken = try a.alloc(u64, suite.shards);
        defer a.free(taken);
        @memset(taken, 0);
        taken[0] = suite.first;
        var total = suite.first;
        for (suite.tests) |each| {
            taken[dealt.shardOf(each.name, suite.shards, seed)] += each.micros;
            total += each.micros;
        }
        if (total == 0) return 1000;
        return @intCast((@as(u128, std.mem.max(u64, taken)) * suite.shards * 1000 + total / 2) / total); // safe: at most 1000 times the shards
    }
};

/// The seed that deals the suites of `plans` best and how each suite comes out: of those tried,
/// the one whose worst deal is the least, the smallest of several, so the same times choose the
/// same seed on every machine. One seed serves every host and count: a package's hosts are weighed
/// together, each suite in the shards it has. Only a run of every sharded suite whole chooses one,
/// as the suite not measured may be the one it deals worst; the others are said all the same.
fn dealsOf(a: std.mem.Allocator, inputs: matrix.Inputs, plans: []const Plan, artifacts: []const Artifact, shards: []const Shard, left: *std.ArrayList([]const u8)) !struct { seed: ?u32, deals: []const Deal } {
    var suites: std.ArrayList(Divided) = .empty;
    var every = true;
    for (plans, 0..) |each, at_plan| for (each.jobs, 0..) |job, at_job| {
        if (job.sharded == null and job.shard.len == 0) continue;
        const count = for (shards) |measured| {
            if (job.sharded) |entry| if (sameEntry(entry, measured.sharded)) break measured.count;
        } else shardIn(job).count;
        if (count < 2) continue;
        // Each suite once, at its first job in the first tier that has it.
        const again = for (plans[0 .. at_plan + 1], 0..) |earlier, i| {
            const until = if (i == at_plan) at_job else earlier.jobs.len;
            const found = for (earlier.jobs[0..until]) |other| {
                if (sameSuite(job, other)) break true;
            } else false;
            if (found) break true;
        } else false;
        if (again) continue;
        const suite = try divided(a, plans, artifacts, each.tier, job, count, left) orelse {
            every = false;
            continue;
        };
        try suites.append(a, suite);
    };
    const in_force = matrix.shardsSeed(inputs.lock);
    const deals = try a.alloc(Deal, suites.items.len);
    for (suites.items, deals) |suite, *deal| deal.* = .{ .name = suite.name, .tier = suite.tier, .shards = suite.shards, .now = try suite.uneven(a, in_force) };
    if (!every) return .{ .seed = null, .deals = deals };
    var chosen: u32 = 0;
    var least: u64 = std.math.maxInt(u64);
    for (0..seeds_tried) |tried| {
        const seed: u32 = @intCast(tried); // safe: below seeds_tried
        var worst: u64 = 0;
        for (suites.items) |suite| worst = @max(worst, try suite.uneven(a, seed));
        if (worst >= least) continue;
        least = worst;
        chosen = seed;
    }
    for (suites.items, deals) |suite, *deal| deal.chosen = try suite.uneven(a, chosen);
    return .{ .seed = chosen, .deals = deals };
}

/// Whether two jobs run the same tests, but for their shards: one suite, whatever its tier.
fn sameSuite(one: matrix.Job, other: matrix.Job) bool {
    return (other.sharded != null or other.shard.len != 0) and std.mem.eql(u8, matrix.baseName(one.name), matrix.baseName(other.name)) and std.mem.eql(u8, one.args, other.args) and shardIn(one).count == shardIn(other).count;
}

/// A planned job's shard, the whole of its suite where it names none.
fn shardIn(job: matrix.Job) dealt.Shard {
    return dealt.Shard.parse(job.shard) orelse .{ .index = 0, .count = 1 };
}

/// The suite `job` runs a shard of, from what each of its shards took in the runs measured; null,
/// and named, where one of them did not pass in any, or wrote no test's time.
fn divided(a: std.mem.Allocator, plans: []const Plan, artifacts: []const Artifact, tier: matrix.Tier, job: matrix.Job, count: usize, left: *std.ArrayList([]const u8)) !?Divided {
    const measured = try a.alloc(bool, shardIn(job).count);
    @memset(measured, false);
    var taken: std.array_hash_map.String(struct { binary: []const u8, test_name: []const u8, micros: u64 }) = .empty;
    // The binaries no shard divides: one of their tests ran where its name does not deal it.
    var whole_binaries: std.StringHashMapUnmanaged(void) = .empty;
    for (artifacts) |artifact| {
        const other = jobOf(plans, artifact) orelse continue;
        if (!sameSuite(job, other)) continue;
        const step = for (artifact.steps) |ran| {
            if (ran.suite == 0 and ran.value.len == 0) break ran;
        } else continue;
        // A run cut short did not say what the tests it left take.
        if (!step.passed) continue;
        for (artifact.tests) |line| {
            // Not a test of a package one of them builds, in a directory of its own.
            if (line.suite != 0 or !std.mem.eql(u8, line.step, step.step) or !src.samePath(rooted(line.directory), rooted(step.directory))) continue;
            measured[shardIn(other).index] = true;
            const binary = try a.print("{s}\x00{s}", .{ line.root, line.artifact });
            if (dealt.Shard.parse(line.shard)) |ran| if (dealt.shardOf(line.test_name, ran.count, ran.seed) != ran.index) try whole_binaries.put(a, binary, {});
            const entry = try taken.getOrPut(a, try a.print("{s}\x00{s}", .{ binary, line.test_name }));
            if (!entry.found_existing) entry.value_ptr.* = .{ .binary = binary, .test_name = line.test_name, .micros = 0 };
            entry.value_ptr.micros = @max(entry.value_ptr.micros, micros(line.seconds));
        }
    }
    const missing = std.mem.countScalar(bool, measured, false);
    if (missing != 0) {
        try left.append(a, try a.print("shards_seed: {s}, {t}: {d} of its {d} jobs passed with their tests' times; the seed in force is kept", .{ matrix.baseName(job.name), tier, measured.len - missing, measured.len }));
        return null;
    }
    var tests: std.ArrayList(Divided.Weighed) = .empty;
    var first: u64 = 0;
    for (taken.values()) |each| {
        if (whole_binaries.contains(each.binary)) first += each.micros else try tests.append(a, .{ .name = each.test_name, .micros = each.micros });
    }
    return .{ .name = matrix.baseName(job.name), .tier = tier, .shards = count, .tests = tests.items, .first = first };
}

/// A directory as a job's lines name it, the repository's root by either of its names.
fn rooted(directory: []const u8) []const u8 {
    return if (directory.len == 0) "." else directory;
}

/// The microseconds of a second.
const second_micros: f64 = @floatFromInt(@divExact(aegis.units.Unit.second.nanoseconds(), aegis.units.Unit.microsecond.nanoseconds()));

/// The `seconds` a test took, in whole microseconds: a sum of them is the same in any order.
fn micros(seconds: f64) u64 {
    return @intFromFloat(@round(@min(@max(seconds, 0), 1e6) * second_micros));
}

/// Whether the release among `plans` deals links by its steps' seconds (`matrix.dealsLinks`).
fn dealsLinks(plans: []const Plan) bool {
    for (plans) |each| if (each.tier == .release) return matrix.dealsLinks(each.jobs);
    return false;
}

/// Whether `setup_seconds` sizes `job`: one that holds Linux legs or option values. A job of
/// another kind or host says nothing of it: a Windows job's setup took 163 s where the Linux
/// legs' took 32.
fn sizedBySetup(job: matrix.Job) bool {
    return job.leg != null or std.mem.eql(u8, job.step, "ci-options");
}

/// Whether every job of `plans` that `setup_seconds` sizes has its setup among `artifacts`,
/// and cold: the one not measured may be the longest, as an options job's 142 s are beside a
/// legs job's 96.
fn everySetupCold(plans: []const Plan, artifacts: []const Artifact) bool {
    for (plans) |each| for (each.jobs) |job| {
        if (!sizedBySetup(job)) continue;
        const cold = for (artifacts) |artifact| {
            if (artifact.tier != each.tier or !std.mem.eql(u8, artifact.key, job.cache_key)) continue;
            for (artifact.steps) |step| {
                if (step.setup != null and std.mem.eql(u8, step.setup_cache, "cold")) break;
            } else continue;
            break true;
        } else false;
        if (!cold) return false;
    };
    return true;
}

/// The place in its job (`times.Ran.suite`) after the step at `at` and those that run within
/// it, which follow it to the job's next leg: another leg is no part of it, and the plan moves
/// it to a job of its own where the two no longer fit one.
fn withinEnd(folded: []const matrix.Job.Folded, at: usize) usize {
    var end = at + 1;
    while (end <= folded.len and folded[end - 1].leg == null) end += 1;
    return end;
}

/// The seconds the job's steps from `first` to before `end` took together, by their place in it
/// (`times.Ran.suite`); null where one is missing or was not measured cold.
fn foldedSeconds(steps: []const times.Ran, first: usize, end: usize) ?f64 {
    var total: f64 = 0;
    for (first..end) |place| {
        total += for (steps) |step| {
            if (step.suite == place and step.value.len == 0) break if (sizes(step)) step.seconds else return null;
        } else return null;
    }
    return total;
}

/// The seconds of those steps that passed, whatever their compile caches held, and of the one the
/// job's time ran out on: the least the leg they are takes.
fn leastSeconds(steps: []const times.Ran, first: usize, end: usize) struct { seconds: f64, cut: bool } {
    var total: f64 = 0;
    var cut = false;
    for (steps) |step| if ((step.passed or step.cut) and step.value.len == 0 and step.suite >= first and step.suite < end) {
        total += step.seconds;
        cut = cut or step.cut;
    };
    return .{ .seconds = total, .cut = cut };
}

/// Raises `entries`, the sizes measured cold, to what a run took at the `least`: a leg or value
/// measured cold holds that too, and one that was not is written only where the least is past its
/// committed size, in `section` of the lock. A restored compile cache makes a step
/// shorter, so what it took lowers nothing (ReleaseFast took 437 s
/// of a restored cache, 298 committed, and its job was cut). One with no committed size is
/// `unmeasured`: left so, or written at its least, as one the job's time ran out on always is.
fn raise(a: std.mem.Allocator, entries: *std.ArrayList(Entry), least: []const Entry, section: src.Value, unmeasured: enum { left, written }, left: *std.ArrayList([]const u8)) !void {
    for (least) |took| {
        const cold = for (entries.items) |entry| {
            if (std.mem.eql(u8, entry.name, took.name)) break true;
        } else false;
        if (!cold) {
            const committed = src.integer(src.get(section, took.name)) orelse {
                if (unmeasured == .left and !took.cut) continue;
                try left.append(a, try a.print("{s}: {d} is written, a lower bound: {s}", .{ took.name, took.seconds, if (took.cut) "the job's time ran out on it" else "its compile cache was restored, and cold it may take more" }));
                try most(a, entries, took.name, took.seconds);
                continue;
            };
            if (took.seconds <= committed) continue;
            try left.append(a, try a.print("{s}: what ran of it took {d} s, past the {d} committed: {d} is written, a lower bound, as the whole of it, cold, may take more", .{ took.name, took.seconds, committed, took.seconds }));
        }
        try most(a, entries, took.name, took.seconds);
    }
}

/// `seconds` in whole ones, rounded up, at least 1.
fn whole(seconds: f64) u64 {
    return @intFromFloat(@ceil(@max(seconds, 1)));
}

/// A sharded suite's job, measured.
const Suite = struct {
    tier: matrix.Tier,
    name: []const u8,
    sharded: matrix.Job.Sharded,
    /// Its step's.
    seconds: f64,
    /// Those of the steps that run within it (`withinEnd`); null where one was not measured
    /// cold.
    folded: ?f64,
    /// Its steps' before its gate, and whether nothing they restore came back.
    setup: ?f64,
    cold_setup: bool,
    /// Those a test of it ran in; null where the job wrote none of its tests' times.
    tests: ?f64,
    /// From its step's start to its last test binary's compile.
    compiled: f64,
};

fn sameEntry(one: matrix.Job.Sharded, other: matrix.Job.Sharded) bool {
    return one.mode == other.mode and std.mem.eql(u8, one.host, other.host);
}

/// Each `shards` entry a suite of which was measured, the fewest jobs that hold every suite it
/// sizes, in each tier's plan (`suiteCount`). An entry one of whose suites was not measured is
/// raised where a measured one needs more jobs than it gives, and never lowered: the suite not
/// measured may need them all. A host whose jobs `ci/workflow.json` counts is the package's own
/// choice: named where its suites need more, and never written.
fn shardCounts(a: std.mem.Allocator, inputs: matrix.Inputs, plans: []const Plan, suites: []const Suite, left: *std.ArrayList([]const u8)) ![]const Shard {
    var out: std.ArrayList(Shard) = .empty;
    for (suites, 0..) |suite, index| {
        // Each entry once, at its first suite's first job.
        const first = for (suites[0..index]) |earlier| {
            if (sameEntry(earlier.sharded, suite.sharded)) break false;
        } else true;
        if (!first) continue;
        var count: usize = 1;
        var every = true;
        for (plans) |each| for (each.jobs, 0..) |job, at| {
            if (!sameEntry(job.sharded orelse continue, suite.sharded)) continue;
            const name = matrix.baseName(job.name);
            // Each suite once, at its first job.
            const again = for (each.jobs[0..at]) |earlier| {
                if (earlier.sharded != null and std.mem.eql(u8, matrix.baseName(earlier.name), name)) break true;
            } else false;
            if (again) continue;
            if (try suiteCount(a, inputs, each, name, suites, left)) |needs| count = @max(count, needs) else every = false;
        };
        const given = try matrix.shardsOf(a, inputs, suite.sharded.host, suite.sharded.mode);
        if (src.get(src.get(inputs.config, "shards"), suite.sharded.host) != .null_value) {
            if (count > given) try left.append(a, try a.print("shards.{s}, {s}: ci/workflow.json gives {d}, and the suites measured need {d}: raise it there, or take the host out and the count is what is measured", .{ suite.sharded.host, matrix.title(suite.sharded.mode), given, count }));
            continue;
        }
        if (!every and count <= given) {
            if (count < given) try left.append(a, try a.print("shards.{s}, {s}: {d} kept, where the suites measured need {d}: a suite it sizes was not measured", .{ suite.sharded.host, matrix.title(suite.sharded.mode), given, count }));
            continue;
        }
        try out.append(a, .{ .sharded = suite.sharded, .count = count });
    }
    return out.items;
}

/// The fewest jobs the suite `name` of `plan`'s tier fits in, its compile counted in every job,
/// as each shard compiles the suite whole: the most a job spent with no test running, or until
/// its last test binary was compiled, as a build runs one binary's tests while it compiles the
/// next, and an even share of the seconds its jobs ran tests, within what the tier's job leaves
/// beside this host's own setup (`matrix.workSeconds`). A compile of another kind that runs
/// beside the tests from start to end is the one thing this cannot see. Null, and named, for a
/// suite a job of which was not measured cold or wrote no test's time, and one whose compile
/// alone is past the budget.
fn suiteCount(a: std.mem.Allocator, inputs: matrix.Inputs, plan: Plan, name: []const u8, suites: []const Suite, left: *std.ArrayList([]const u8)) !?usize {
    var measured: usize = 0;
    var outside: f64 = 0;
    var run: f64 = 0;
    var setup: f64 = 0;
    var cold = true;
    for (suites) |each| if (each.tier == plan.tier and std.mem.eql(u8, each.name, name)) {
        const tests = each.tests orelse {
            try left.append(a, try a.print("{s}, {t}: a job of it wrote no test's time", .{ name, plan.tier }));
            return null;
        };
        const folded = each.folded orelse {
            try left.append(a, try a.print("{s}, {t}: a step run within it was not measured cold", .{ name, plan.tier }));
            return null;
        };
        measured += 1;
        outside = @max(outside, @max(each.compiled, each.seconds - tests) + folded);
        setup = @max(setup, each.setup orelse 0);
        cold = cold and each.cold_setup;
        run += tests;
    };
    const planned = jobsNamed(plan, name);
    if (measured != planned) {
        try left.append(a, try a.print("{s}, {t}: {d} of its {d} jobs measured cold", .{ name, plan.tier, measured, planned }));
        return null;
    }
    // A setup some of which was restored is no less than the size in force.
    const before = if (cold) whole(setup) else @max(whole(setup), matrix.setupSeconds(inputs.lock));
    const budget: f64 = @floatFromInt(matrix.workSeconds(plan.tier, before));
    if (outside >= budget) {
        try left.append(a, try a.print("{s}: its compile and setup alone take {d:.0} s, past the {d:.0} s a {t} job gives its tests", .{ name, outside, budget, plan.tier }));
        return null;
    }
    return @intFromFloat(@max(1, @ceil(run / (budget - outside))));
}

/// The seconds a job's own suite (`step`, its first; a test line names it) had a test running:
/// its processes run tests side by side, so the time their tests cover together, not the sum
/// of what each took. Null where the job wrote none of its tests' times.
fn testSeconds(a: std.mem.Allocator, tests: []const times.Line, step: []const u8) !?f64 {
    var ran: std.ArrayList(Span) = .empty;
    for (tests) |line| if (line.suite == 0 and std.mem.eql(u8, line.step, step)) try ran.append(a, .{ .from = line.ended - line.seconds, .to = line.ended });
    if (ran.items.len == 0) return null;
    std.mem.sort(Span, ran.items, {}, Span.before);
    var total: f64 = 0;
    var covered = ran.items[0].from;
    for (ran.items) |span| {
        total += @max(0, span.to - @max(covered, span.from));
        covered = @max(covered, span.to);
    }
    return total;
}

/// The seconds from the start of a job's own suite's step to the last compile of a test binary
/// that ran in it; 0 where every one was there before it.
fn compiledIn(tests: []const times.Line, step: times.Ran) f64 {
    var latest: f64 = 0;
    for (tests) |line| if (line.suite == 0 and std.mem.eql(u8, line.step, step.step)) if (line.compiled) |at| {
        latest = @max(latest, at - (step.ended - step.seconds));
    };
    return @min(latest, step.seconds);
}

/// When a test ran, seconds since the epoch.
const Span = struct {
    from: f64,
    to: f64,

    fn before(_: void, one: Span, other: Span) bool {
        return one.from < other.from;
    }
};

fn jobOf(plans: []const Plan, artifact: Artifact) ?matrix.Job {
    for (plans) |each| if (each.tier == artifact.tier) for (each.jobs) |job| {
        if (std.mem.eql(u8, job.cache_key, artifact.key)) return job;
    };
    return null;
}

fn jobsNamed(plan: Plan, name: []const u8) usize {
    var count: usize = 0;
    for (plan.jobs) |job| {
        if (job.sharded != null and std.mem.eql(u8, matrix.baseName(job.name), name)) count += 1;
    }
    return count;
}

/// Keeps the most seconds measured for `name`.
fn most(a: std.mem.Allocator, entries: *std.ArrayList(Entry), name: []const u8, seconds: u64) !void {
    return mostOf(a, entries, .{ .name = name, .seconds = seconds });
}

/// `most`, cut off where the job's time ran out on it in any run.
fn mostOf(a: std.mem.Allocator, entries: *std.ArrayList(Entry), given: Entry) !void {
    for (entries.items) |*entry| if (std.mem.eql(u8, entry.name, given.name)) {
        entry.seconds = @max(entry.seconds, given.seconds);
        entry.cut = entry.cut or given.cut;
        return;
    };
    try entries.append(a, given);
}

/// The lock of `inputs` with `sizes` in it: each measured leg, step
/// and option value in `legs_seconds`, `steps_seconds` and `options_seconds`, every other entry kept; each
/// measured `shards` entry, a host's count a number where every mode the plans run it in
/// takes the same, else by mode, a mode of one job left out, and a host all of one job gone;
/// and the seed chosen, none where that is 0.
pub fn apply(a: std.mem.Allocator, inputs: matrix.Inputs, plans: []const Plan, sizes_: Sizes) !Lock {
    var out = inputs.lock;
    if (sizes_.setup) |seconds| out = try out.with(a, matrix.setup_key, .{ .number = try a.print("{d}", .{seconds}) });
    out = try withEntries(a, out, "legs_seconds", sizes_.legs);
    out = try withEntries(a, out, matrix.steps_key, sizes_.steps);
    out = try withEntries(a, out, "options_seconds", sizes_.options);
    if (sizes_.seed) |seed| out = try out.with(a, matrix.seed_key, if (seed == 0) .null_value else .{ .number = try a.print("{d}", .{seed}) });
    if (sizes_.shards.len == 0) return out;
    var shards = inputs.lock.size("shards");
    if (shards != .object) shards = .{ .object = &.{} };
    for (sizes_.shards) |measured| {
        // Every mode the plans run this host's suites in, each its count.
        var modes: std.ArrayList(matrix.Mode) = .empty;
        for (plans) |each| for (each.jobs) |job| {
            try modeOf(a, &modes, job.sharded, measured.sharded.host);
            // A leg folded into another's job runs its suite there.
            for (job.then orelse &.{}) |folded| try modeOf(a, &modes, folded.sharded, measured.sharded.host);
        };
        var counts: std.ArrayList(usize) = .empty;
        for (modes.items) |mode| {
            const given = for (sizes_.shards) |each| {
                if (std.mem.eql(u8, each.sharded.host, measured.sharded.host) and each.sharded.mode == mode) break each.count;
            } else try matrix.shardsOf(a, inputs, measured.sharded.host, mode);
            try counts.append(a, given);
        }
        const alike = std.mem.allEqual(usize, counts.items, counts.items[0]);
        const entry: ?src.Value = if (alike and counts.items[0] == 1) null else if (alike) .{ .number = try a.print("{d}", .{counts.items[0]}) } else by_mode: {
            var members: std.ArrayList(src.Member) = .empty;
            for (modes.items, counts.items) |mode, count| if (count != 1) try members.append(a, .{ .key = matrix.title(mode), .value = .{ .number = try a.print("{d}", .{count}) } });
            break :by_mode .{ .object = members.items };
        };
        shards = if (entry) |value| try src.with(a, shards, measured.sharded.host, value) else try src.without(a, shards, measured.sharded.host);
    }
    return out.with(a, "shards", if (shards.object.len == 0) .null_value else shards);
}

/// Adds the mode of `sharded`, a suite's `shards` entry, to `modes` where it is `host`'s and not
/// there yet.
fn modeOf(a: std.mem.Allocator, modes: *std.ArrayList(matrix.Mode), sharded: ?matrix.Job.Sharded, host: []const u8) !void {
    const entry = sharded orelse return;
    if (!std.mem.eql(u8, entry.host, host)) return;
    if (std.mem.findScalar(matrix.Mode, modes.items, entry.mode) == null) try modes.append(a, entry.mode);
}

/// What `measured` writes: `sizes`, or the seed alone with why the rest is `refused`.
pub const Written = struct { sizes: Sizes, refused: ?anyerror = null };

/// `sizes_` where every tier's plan takes them (`accepted`). Where one refuses them, the seed alone,
/// chosen again for the shards each suite keeps: it deals tests and adds no job to any plan.
pub fn writable(a: std.mem.Allocator, inputs: matrix.Inputs, plans: []const Plan, artifacts: []const Artifact, sizes_: Sizes) !Written {
    accepted(a, inputs, plans, sizes_) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            // What this choice leaves out, `sizes_` has said.
            var said: std.ArrayList([]const u8) = .empty;
            const alone = try dealsOf(a, inputs, plans, artifacts, &.{}, &said);
            return .{ .sizes = .{ .legs = &.{}, .options = &.{}, .shards = &.{}, .seed = alone.seed, .deals = alone.deals, .left = sizes_.left }, .refused = err };
        },
    };
    return .{ .sizes = sizes_ };
}

/// Refuses `sizes` whose plan is refused in any tier of `plans`, the lock with them in it
/// (`matrix.problem` says why): a leg a longer setup leaves no job for, or more jobs than
/// `at_most` gives a tier. They are never written, as every command plans the file first, this one too, and a
/// person splits the leg or the suite.
fn accepted(a: std.mem.Allocator, inputs: matrix.Inputs, plans: []const Plan, sizes_: Sizes) !void {
    var sized = inputs;
    sized.lock = try apply(a, inputs, plans, sizes_);
    for (plans) |each| _ = try matrix.plan(a, sized, each.tier);
}

fn withEntries(a: std.mem.Allocator, lock: Lock, key: []const u8, entries: []const Entry) !Lock {
    if (entries.len == 0) return lock;
    var section = lock.size(key);
    if (section != .object) section = .{ .object = &.{} };
    for (entries) |entry| section = try src.with(a, section, entry.name, .{ .number = try a.print("{d}", .{entry.seconds}) });
    return lock.with(a, key, section);
}

/// The inputs of a plan as one JSON object, for the tests: `matrix.parseJson`, its `shards` the
/// lock's, measured, and none chosen in `ci/workflow.json`.
fn inputsOf(a: std.mem.Allocator, text: []const u8) !matrix.Inputs {
    var inputs = try matrix.parseJson(a, text);
    inputs.lock = try inputs.lock.with(a, "shards", src.get(inputs.config, "shards"));
    inputs.config = try src.without(a, inputs.config, "shards");
    return inputs;
}

test "an artifact's directory names its tier and its job's key" {
    const given = named("timings-release-0a1b2c3d").?;
    try std.testing.expectEqual(matrix.Tier.release, given.tier);
    try std.testing.expectEqualStrings("0a1b2c3d", given.key);
    for ([_][]const u8{ "timings-release-", "timings-spring-0a1b", "compiled-linux-0a1b-1", "timings-ci" }) |other| try std.testing.expect(named(other) == null);
}

test "a cold run's legs, option values and sharded suites size the plan; a warm or failed step is named and left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try inputsOf(a, "{\"zig\":\"0.17.1\",\"hardened\":true,\"legs_seconds\":{\"coverage\":250},\"shards\":{\"windows\":2}}");
    const release = try matrix.plan(a, inputs, .release);
    const plans = [_]Plan{.{ .tier = .release, .jobs = release }};
    // The legs' seconds given, the release tier folds its three legs into one job.
    const folded = for (release) |job| {
        if (job.then != null and job.leg != null) break job;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ReleaseSafe", folded.leg.?);
    try std.testing.expectEqualStrings("ReleaseFast", folded.then.?[0].leg.?);
    try std.testing.expectEqualStrings("hardened", folded.then.?[1].leg.?);
    const windows = for (release) |job| {
        if (std.mem.startsWith(u8, job.name, "test (windows-latest") and std.mem.endsWith(u8, job.name, "1/2")) break job;
    } else return error.TestUnexpectedResult;
    const windows_2 = for (release) |job| {
        if (std.mem.startsWith(u8, job.name, "test (windows-latest") and std.mem.endsWith(u8, job.name, "2/2")) break job;
    } else return error.TestUnexpectedResult;
    const artifacts = [_]Artifact{
        .{
            .tier = .release,
            .key = folded.cache_key,
            .tests = &.{},
            .steps = &.{
                .{ .suite = 0, .step = "ci-test", .args = folded.args, .seconds = 198.2, .passed = true, .cache = "cold", .setup = 141.3, .setup_cache = "cold" },
                // A warm leg took less than a job must hold.
                .{ .suite = 1, .step = "ci-test", .args = folded.then.?[0].args, .seconds = 40, .passed = true, .cache = "warm" },
                .{ .suite = 2, .step = "hardened", .args = folded.then.?[1].args, .seconds = 287.5, .passed = true, .cache = "cold" },
            },
        },
        // Windows' two jobs: 300 s outside the tests at most, 1400 s of tests in all.
        .{ .tier = .release, .key = windows.cache_key, .tests = &.{
            .{ .step = "ci-test", .directory = ".", .test_name = "a", .seconds = 700, .ended = 1700, .compiled = null, .status = "pass", .root = "", .artifact = "", .shard = "1/2", .part = "" },
        }, .steps = &.{.{ .suite = 0, .step = "ci-test", .args = windows.args, .seconds = 1000, .passed = true, .cache = "cold" }} },
        .{ .tier = .release, .key = windows_2.cache_key, .tests = &.{
            .{ .step = "ci-test", .directory = ".", .test_name = "b", .seconds = 700, .ended = 1700, .compiled = null, .status = "pass", .root = "", .artifact = "", .shard = "2/2", .part = "" },
        }, .steps = &.{.{ .suite = 0, .step = "ci-test", .args = windows_2.args, .seconds = 950, .passed = true, .cache = "cold" }} },
        .{ .tier = .release, .key = "gone", .tests = &.{}, .steps = &.{} },
    };
    const measured = try measure(a, inputs, &plans, &artifacts);
    try std.testing.expectEqual(@as(usize, 2), measured.legs.len);
    try std.testing.expectEqualStrings("ReleaseSafe", measured.legs[0].name);
    try std.testing.expectEqual(@as(u64, 199), measured.legs[0].seconds);
    try std.testing.expectEqual(@as(u64, 288), measured.legs[1].seconds);
    // 1400 s of tests in shares of the 563 s a release job leaves beside the 300 its build spends
    // outside them and its own 337, its 142 s measured setup among them: three jobs.
    const windows_shard = for (measured.shards) |each| {
        if (std.mem.eql(u8, each.sharded.host, "windows")) break each;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), windows_shard.count);
    try std.testing.expect(std.mem.find(u8, try std.mem.join(a, "\n", measured.left), "Linux release legs (ReleaseSafe, ReleaseFast, hardened): ci-test: its compile cache restored") != null);
    try std.testing.expect(std.mem.find(u8, try std.mem.join(a, "\n", measured.left), "timings-release-gone: no job") != null);
    const written = try apply(a, inputs, &plans, measured);
    try std.testing.expectEqualStrings("{\"legs_seconds\":{\"coverage\":250,\"ReleaseSafe\":199,\"hardened\":288},\"shards\":{\"windows\":3},\"setup_seconds\":142}", try src.writeJson(a, written.measured, .{}));
    try std.testing.expectEqual(@as(?u64, 142), measured.setup);
}

/// A test's line, its body `seconds` long up to `ended`, of a binary compiled at `compiled`.
fn testLine(name: []const u8, seconds: f64, ended: f64, compiled: ?f64) times.Line {
    return .{ .step = "ci-test", .directory = ".", .test_name = name, .seconds = seconds, .ended = ended, .compiled = compiled, .status = "pass", .root = "", .artifact = "", .shard = "", .part = "" };
}

/// A job's own suite's line, `seconds` long from 1000 s on the clock.
fn suiteLine(seconds: f64, setup: ?f64, setup_cache: []const u8) times.Ran {
    return .{ .suite = 0, .step = "ci-test", .args = "", .seconds = seconds, .ended = 1000 + seconds, .passed = true, .cache = "cold", .setup = setup, .setup_cache = setup_cache };
}

/// `job`'s artifact, its suite 100 s long after a setup of `setup` seconds.
fn setupArtifact(a: std.mem.Allocator, out: *std.ArrayList(Artifact), tier: matrix.Tier, job: matrix.Job, setup: f64, setup_cache: []const u8) !void {
    try out.append(a, .{ .tier = tier, .key = job.cache_key, .steps = try a.dupe(times.Ran, &.{suiteLine(100, setup, setup_cache)}), .tests = &.{} });
}

/// `tier`'s jobs of the suite whose name starts with `name`, each with the same lines.
fn suiteArtifacts(a: std.mem.Allocator, out: *std.ArrayList(Artifact), plan: Plan, name: []const u8, step: times.Ran, tests: []const times.Line) !void {
    const before = out.items.len;
    for (plan.jobs) |job| if (job.sharded != null and std.mem.startsWith(u8, job.name, name)) try out.append(a, .{ .tier = plan.tier, .key = job.cache_key, .steps = try a.dupe(times.Ran, &.{step}), .tests = tests });
    if (out.items.len == before) return error.TestUnexpectedResult;
}

/// The artifacts of `plan`'s suite whose name starts with `name`, each job's the tests of `lines`
/// its shard is dealt, as a run of it writes them, and `also`, a binary no shard divides, on the
/// first.
fn dealtArtifacts(a: std.mem.Allocator, out: *std.ArrayList(Artifact), plan: Plan, name: []const u8, lines: []const times.Line, also: []const times.Line) !void {
    const before = out.items.len;
    for (plan.jobs) |job| if (job.sharded != null and std.mem.startsWith(u8, job.name, name)) {
        const shard = shardIn(job);
        var tests: std.ArrayList(times.Line) = .empty;
        for (lines) |line| if (dealt.shardOf(line.test_name, shard.count, shard.seed) == shard.index) try tests.append(a, line);
        if (shard.index == 0) for (also) |line| {
            var whole_binary = line;
            whole_binary.artifact = "whole";
            try tests.append(a, whole_binary);
        };
        for (tests.items) |*line| line.shard = job.shard;
        try out.append(a, .{ .tier = plan.tier, .key = job.cache_key, .steps = try a.dupe(times.Ran, &.{suiteLine(300, null, "")}), .tests = tests.items });
    };
    if (out.items.len == before) return error.TestUnexpectedResult;
}

fn windowsCount(measured: Sizes) ?usize {
    for (measured.shards) |each| if (std.mem.eql(u8, each.sharded.host, "windows")) return each.count;
    return null;
}

test "tests that run side by side count the seconds they cover, and a compile beside them is every shard's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try inputsOf(a, "{\"zig\":\"0.17.1\",\"shards\":{\"windows\":1}}");
    const plan: Plan = .{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) };
    // 100 s of compile, then four processes of 500 s each side by side: 600 s of wall, one job's.
    var beside: std.ArrayList(Artifact) = .empty;
    try suiteArtifacts(a, &beside, plan, "test (windows-latest", suiteLine(600, null, ""), &.{
        testLine("a", 500, 1600, 1100), testLine("b", 500, 1600, 1100), testLine("c", 500, 1600, 1100), testLine("d", 500, 1600, 1100),
    });
    try std.testing.expectEqual(@as(?usize, 1), windowsCount(try measure(a, inputs, &.{plan}, beside.items)));
    // One binary's tests from the start, the next compiled beside them until 300 s: 600 s of
    // tests in shares of the 555 s that a job gives beside those 300.
    var compiled: std.ArrayList(Artifact) = .empty;
    try suiteArtifacts(a, &compiled, plan, "test (windows-latest", suiteLine(600, null, ""), &.{
        testLine("a", 300, 1300, 1000), testLine("b", 300, 1600, 1300),
    });
    try std.testing.expectEqual(@as(?usize, 2), windowsCount(try measure(a, inputs, &.{plan}, compiled.items)));
    // A binary there before the step, a restored compile's, takes none of it.
    try std.testing.expectEqual(@as(f64, 0), compiledIn(&.{testLine("a", 300, 1300, 900)}, suiteLine(600, null, "")));
    // A job that wrote no test's time sizes nothing.
    var silent: std.ArrayList(Artifact) = .empty;
    try suiteArtifacts(a, &silent, plan, "test (windows-latest", suiteLine(600, null, ""), &.{});
    const unsized = try measure(a, inputs, &.{plan}, silent.items);
    try std.testing.expectEqual(@as(?usize, null), windowsCount(unsized));
    try std.testing.expect(std.mem.find(u8, try std.mem.join(a, "\n", unsized.left), "a job of it wrote no test's time") != null);
}

test "the seed chosen deals every suite's tests evenly in the shards it has, is the same whatever order the runs come in, and is kept where a suite was not measured whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "{\"zig\":\"0.17.1\",\"shards\":{\"windows\":2,\"macos\":3}SEED}";
    const inputs = try matrix.parseJson(a, try std.mem.replaceOwned(u8, a, text, "SEED", ""));
    const plan: Plan = .{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) };
    // Forty tests, a few of them most of the time, as a suite's are.
    var lines: std.ArrayList(times.Line) = .empty;
    for (0..40) |i| try lines.append(a, testLine(try a.print("suite.test.case {d}", .{i}), if (i % 8 == 0) 9.5 else 0.25, 1100, null));
    var artifacts: std.ArrayList(Artifact) = .empty;
    try dealtArtifacts(a, &artifacts, plan, "test (windows-latest", lines.items, &.{});
    // The Mac's alone missing: Windows' deal is said, and no seed chosen by it.
    const part = try measure(a, inputs, &.{plan}, artifacts.items);
    try std.testing.expectEqual(@as(?u32, null), part.seed);
    try std.testing.expectEqual(@as(usize, 1), part.deals.len);
    try std.testing.expectEqual(@as(?u64, null), part.deals[0].chosen);
    try std.testing.expect(std.mem.find(u8, try std.mem.join(a, "\n", part.left), "0 of its 3 jobs passed with their tests' times; the seed in force is kept") != null);
    try dealtArtifacts(a, &artifacts, plan, "test (macos-latest", lines.items, &.{});
    const measured = try measure(a, inputs, &.{plan}, artifacts.items);
    const seed = measured.seed orelse return error.TestUnexpectedResult;
    try std.testing.expect(seed != 0);
    try std.testing.expectEqual(@as(usize, 2), measured.deals.len);
    // Five tests of 9.5 s and 35 of 0.25: three of the long on one of two shards at the least, and
    // two on one of three.
    for (measured.deals) |deal| {
        const long: u64 = if (deal.shards == 2) 3 else 2;
        try std.testing.expect(deal.chosen.? >= long * 9500 * deal.shards * 1000 / 56250);
        try std.testing.expect(deal.chosen.? < (long + 1) * 9500 * deal.shards * 1000 / 56250);
    }
    var worst: [2]u64 = .{ 0, 0 };
    for (measured.deals) |deal| worst = .{ @max(worst[0], deal.now), @max(worst[1], deal.chosen.?) };
    try std.testing.expect(worst[1] < worst[0]);
    // The runs listed the other way round choose the same.
    std.mem.reverse(Artifact, artifacts.items);
    try std.testing.expectEqual(@as(?u32, seed), (try measure(a, inputs, &.{plan}, artifacts.items)).seed);
    // Written, it is in every shard's text, no job's name or key, and a run dealt by it measures the
    // same seed again.
    var written = inputs;
    written.lock = try apply(a, inputs, &.{plan}, measured);
    try std.testing.expectEqualStrings(try a.print("{d}", .{seed}), written.lock.size(matrix.seed_key).number);
    const again: Plan = .{ .tier = .release, .jobs = try matrix.plan(a, written, .release) };
    for (plan.jobs, again.jobs) |before, after| {
        try std.testing.expectEqualStrings(before.cache_key, after.cache_key);
        try std.testing.expectEqualStrings(before.name, after.name);
        try std.testing.expectEqualStrings(if (before.shard.len == 0) "" else try a.print("{s}@{d}", .{ before.shard, seed }), after.shard);
    }
    var later: std.ArrayList(Artifact) = .empty;
    try dealtArtifacts(a, &later, again, "test (windows-latest", lines.items, &.{});
    try dealtArtifacts(a, &later, again, "test (macos-latest", lines.items, &.{});
    const kept = try measure(a, written, &.{again}, later.items);
    try std.testing.expectEqual(@as(?u32, seed), kept.seed);
    for (kept.deals) |deal| try std.testing.expectEqual(@as(?u64, deal.now), deal.chosen);
}

test "sizes a tier's plan refuses are not written, and the seed is, chosen for the shards each suite keeps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try inputsOf(a, "{\"zig\":\"0.17.1\",\"hardened\":true,\"shards\":{\"windows\":2},\"legs_seconds\":{\"coverage\":100}}");
    const plans = [_]Plan{.{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) }};
    var lines: std.ArrayList(times.Line) = .empty;
    for (0..40) |i| try lines.append(a, testLine(try a.print("suite.test.case {d}", .{i}), if (i % 8 == 0) 9.5 else 0.25, 1100, null));
    var artifacts: std.ArrayList(Artifact) = .empty;
    try dealtArtifacts(a, &artifacts, plans[0], "test (windows-latest", lines.items, &.{});
    var alone: std.ArrayList([]const u8) = .empty;
    const in_two = try dealsOf(a, inputs, &plans, artifacts.items, &.{}, &alone);
    const seed = in_two.seed orelse return error.TestUnexpectedResult;
    try std.testing.expect(seed != 0);
    // A leg no job holds, measured with a count of Windows' shards that would go in with it.
    const legs = [_]Entry{.{ .name = "coverage", .seconds = 5000 }};
    const shards = for (plans[0].jobs) |job| {
        if (job.sharded) |entry| if (std.mem.eql(u8, entry.host, "windows")) break [_]Shard{.{ .sharded = entry, .count = 5 }};
    } else return error.TestUnexpectedResult;
    const in_five = try dealsOf(a, inputs, &plans, artifacts.items, &shards, &alone);
    try std.testing.expect(in_five.seed.? != seed);
    const refused = try writable(a, inputs, &plans, artifacts.items, .{ .legs = &legs, .options = &.{}, .shards = &shards, .seed = in_five.seed, .deals = in_five.deals, .left = &.{} });
    try std.testing.expectEqual(@as(?anyerror, error.LegPastEveryJob), refused.refused);
    try std.testing.expectEqual(@as(?u32, seed), refused.sizes.seed);
    const written = try apply(a, inputs, &plans, refused.sizes);
    try std.testing.expectEqualStrings(try a.print("{d}", .{seed}), written.size(matrix.seed_key).number);
    for ([_][]const u8{ "legs_seconds", "shards" }) |key| try std.testing.expectEqualStrings(try src.writeJson(a, inputs.lock.size(key), .{}), try src.writeJson(a, written.size(key), .{}));
    // Sizes every plan takes are written whole.
    const taken = try writable(a, inputs, &plans, artifacts.items, .{ .legs = &.{.{ .name = "coverage", .seconds = 120 }}, .options = &.{}, .shards = &.{}, .seed = seed, .left = &.{} });
    try std.testing.expectEqual(@as(?anyerror, null), taken.refused);
    try std.testing.expectEqual(@as(usize, 1), taken.sizes.legs.len);
}

test "a binary no shard divides weighs on the first shard, whatever the seed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try matrix.parseJson(a, "{\"zig\":\"0.17.1\",\"shards\":{\"windows\":2}}");
    const plan: Plan = .{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) };
    // Names dealt to both shards: `a` to the second of two, `b` to the first.
    try std.testing.expectEqual(@as(usize, 1), dealt.shardOf("a", 2, 0));
    try std.testing.expectEqual(@as(usize, 0), dealt.shardOf("b", 2, 0));
    var artifacts: std.ArrayList(Artifact) = .empty;
    try dealtArtifacts(a, &artifacts, plan, "test (windows-latest", &.{ testLine("a", 10, 1100, null), testLine("b", 10, 1100, null) }, &.{ testLine("a", 10, 1100, null), testLine("b", 10, 1100, null) });
    const measured = try measure(a, inputs, &.{plan}, artifacts.items);
    // 20 s on the first shard whatever deals the rest: both others on the second, 40 s in halves.
    // Seed 1 is the first to do so.
    try std.testing.expectEqual(@as(?u32, 1), measured.seed);
    try std.testing.expectEqual(@as(u64, 1500), measured.deals[0].now);
    try std.testing.expectEqual(@as(?u64, 1000), measured.deals[0].chosen);
}

test "a count ci/workflow.json chooses is named where the suites measured need more, and never written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try matrix.parseJson(a, "{\"zig\":\"0.17.1\",\"shards\":{\"windows\":1}}");
    const plan: Plan = .{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) };
    var artifacts: std.ArrayList(Artifact) = .empty;
    try suiteArtifacts(a, &artifacts, plan, "test (windows-latest", suiteLine(600, null, ""), &.{
        testLine("a", 300, 1300, 1000), testLine("b", 300, 1600, 1300),
    });
    const measured = try measure(a, inputs, &.{plan}, artifacts.items);
    try std.testing.expectEqual(@as(?usize, null), windowsCount(measured));
    try std.testing.expect(std.mem.find(u8, try std.mem.join(a, "\n", measured.left), "ci/workflow.json gives 1, and the suites measured need 2") != null);
    try std.testing.expectEqual(.null_value, std.meta.activeTag((try apply(a, inputs, &.{plan}, measured)).size("shards")));
}

test "a shards entry two tiers' suites share is lowered only where both were measured, and raised by either" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try inputsOf(a, "{\"zig\":\"0.17.1\",\"shards\":{\"linux\":2}}");
    const plans = [_]Plan{
        .{ .tier = .ci, .jobs = try matrix.plan(a, inputs, .ci) },
        .{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) },
    };
    // An entry both tiers' plans size a suite by.
    const shared, const names = find: for (plans[0].jobs) |job| {
        const entry = job.sharded orelse continue;
        for (plans[1].jobs) |other| if (other.sharded) |also| if (sameEntry(entry, also)) break :find .{ entry, [2][]const u8{ matrix.baseName(job.name), matrix.baseName(other.name) } };
    } else return error.TestUnexpectedResult;
    const countOf = struct {
        fn of(measured: Sizes, entry: matrix.Job.Sharded) ?usize {
            for (measured.shards) |each| if (sameEntry(each.sharded, entry)) return each.count;
            return null;
        }
    }.of;
    const short = [_]times.Line{testLine("a", 50, 1150, 1100)};
    const long = [_]times.Line{testLine("a", 900, 2000, 1100)};
    // The release tier's alone fits in one job: ci's may not.
    var one: std.ArrayList(Artifact) = .empty;
    try suiteArtifacts(a, &one, plans[1], names[1], suiteLine(150, null, ""), &short);
    const kept = try measure(a, inputs, &plans, one.items);
    try std.testing.expectEqual(@as(?usize, null), countOf(kept, shared));
    try std.testing.expect(std.mem.find(u8, try std.mem.join(a, "\n", kept.left), "2 kept, where the suites measured need 1") != null);
    // Both measured, both fit in one.
    try suiteArtifacts(a, &one, plans[0], names[0], suiteLine(150, null, ""), &short);
    try std.testing.expectEqual(@as(?usize, 1), countOf(try measure(a, inputs, &plans, one.items), shared));
    // The release tier's alone needs more: two jobs of 900 s of tests in shares of 755.
    var more: std.ArrayList(Artifact) = .empty;
    try suiteArtifacts(a, &more, plans[1], names[1], suiteLine(1000, null, ""), &long);
    try std.testing.expectEqual(@as(?usize, 3), countOf(try measure(a, inputs, &plans, more.items), shared));
}

test "the setup written is the Linux legs' and options jobs', lowered by cold ones alone and never past what a plan takes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try inputsOf(a, "{\"zig\":\"0.17.1\",\"hardened\":true}");
    const plan: Plan = .{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) };
    const Case = struct { seconds: f64, cache: []const u8, given: ?u64 = null, written: ?u64 };
    for ([_]Case{
        .{ .seconds = 96, .cache = "cold", .written = 96 },
        .{ .seconds = 96, .cache = "warm", .written = null },
        .{ .seconds = 170, .cache = "warm", .written = 170 },
        .{ .seconds = 170, .cache = "warm", .given = 200, .written = null },
        .{ .seconds = 170, .cache = "cold", .given = 200, .written = 170 },
        .{ .seconds = 340, .cache = "cold", .written = 300 },
    }) |case| {
        var given = inputs;
        if (case.given) |seconds| given.lock = try inputs.lock.with(a, matrix.setup_key, .{ .number = try a.print("{d}", .{seconds}) });
        var artifacts: std.ArrayList(Artifact) = .empty;
        for (plan.jobs) |job| if (job.leg != null) try setupArtifact(a, &artifacts, .release, job, case.seconds, case.cache);
        try std.testing.expect(artifacts.items.len != 0);
        // Another host's setup, longer, sizes its own suite and no Linux job.
        try suiteArtifacts(a, &artifacts, plan, "test (windows-latest", suiteLine(600, 181, "cold"), &.{testLine("a", 500, 1600, 1100)});
        const measured = try measure(a, given, &.{plan}, artifacts.items);
        try std.testing.expectEqual(case.written, measured.setup);
        var written = given;
        written.lock = try apply(a, given, &.{plan}, measured);
        _ = try matrix.plan(a, written, .release);
        try std.testing.expectEqual(case.seconds > matrix.most_setup_seconds, std.mem.find(u8, try std.mem.join(a, "\n", measured.left), "past the 300 a plan holds") != null);
    }
}

test "a leg's seconds are its own and those of what runs within it, and a leg one of them measured warm is left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // aegis's: a check of its own within the hardened run, which one job of the legs holds.
    const inputs = try inputsOf(a,
        \\{"zig":"0.17.1","hardened":true,"legs_seconds":{"ReleaseSafe":200,"ReleaseFast":100},"jobs":[
        \\ {"name":"Contracts","step":"contracts","tiers":["release"],"setup":false,"within":"hardened"}]}
    );
    const plan: Plan = .{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) };
    const job = for (plan.jobs) |job| {
        if (job.leg != null and job.then != null) break job;
    } else return error.TestUnexpectedResult;
    const steps = try a.alloc(times.Ran, job.then.?.len + 1);
    steps[0] = suiteLine(200, 96, "cold");
    var hardened: usize = 0;
    var contracts: usize = 0;
    for (job.then.?, steps[1..], 1..) |folded, *step, place| {
        const contract = std.mem.eql(u8, folded.step, "contracts");
        if (contract) contracts = place;
        if (folded.leg) |leg| if (std.mem.eql(u8, leg, "hardened")) {
            hardened = place;
        };
        step.* = .{ .suite = place, .step = folded.step, .args = folded.args, .seconds = if (contract) 120 else 300, .passed = true, .cache = "cold" };
    }
    try std.testing.expectEqual(hardened + 1, contracts);
    const legOf = struct {
        fn of(measured: Sizes, name: []const u8) ?u64 {
            for (measured.legs) |each| if (std.mem.eql(u8, each.name, name)) return each.seconds;
            return null;
        }
    }.of;
    const measured = try measure(a, inputs, &.{plan}, &.{.{ .tier = .release, .key = job.cache_key, .steps = steps, .tests = &.{} }});
    try std.testing.expectEqual(@as(?u64, 200), legOf(measured, "ReleaseSafe"));
    try std.testing.expectEqual(@as(?u64, 420), legOf(measured, "hardened"));
    // The check within it warm: the leg is no longer measured whole.
    steps[contracts].cache = "warm";
    const partly = try measure(a, inputs, &.{plan}, &.{.{ .tier = .release, .key = job.cache_key, .steps = steps, .tests = &.{} }});
    try std.testing.expectEqual(@as(?u64, null), legOf(partly, "hardened"));
    try std.testing.expectEqual(@as(?u64, 200), legOf(partly, "ReleaseSafe"));
    try std.testing.expect(std.mem.find(u8, try std.mem.join(a, "\n", partly.left), "hardened: a step of it, or one run within it, was not measured cold") != null);
}

test "what passed of a leg or an option value not measured cold raises a committed size it ran past, and lowers none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { took: f64, cache: []const u8 = "warm", passed: bool = true, written: ?u64 };
    for ([_]Case{
        .{ .took = 436.2, .written = 437 },
        .{ .took = 298, .written = null },
        .{ .took = 120, .written = null },
        .{ .took = 436.2, .passed = false, .written = null },
        // Measured cold, the size is what it took.
        .{ .took = 120, .cache = "cold", .written = 120 },
    }) |case| {
        const inputs = try inputsOf(a, "{\"zig\":\"0.17.1\",\"legs_seconds\":{\"ReleaseSafe\":298},\"options_seconds\":{\"x=true\":298,\"y=true\":null}}");
        const plan: Plan = .{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) };
        const legs = for (plan.jobs) |job| {
            if (job.leg) |leg| if (std.mem.eql(u8, leg, "ReleaseSafe")) break job;
        } else return error.TestUnexpectedResult;
        const values = for (plan.jobs) |job| {
            if (std.mem.eql(u8, job.step, "ci-options")) break job;
        } else return error.TestUnexpectedResult;
        const measured = try measure(a, inputs, &.{plan}, &.{
            .{ .tier = .release, .key = legs.cache_key, .tests = &.{}, .steps = &.{.{ .suite = 0, .step = "ci-test", .args = legs.args, .seconds = case.took, .passed = case.passed, .cache = case.cache }} },
            .{
                .tier = .release,
                .key = values.cache_key,
                .tests = &.{},
                .steps = &.{
                    .{ .suite = 0, .step = "ci-options", .args = "", .value = "x=true", .seconds = case.took, .passed = case.passed, .cache = case.cache },
                    // Never measured, a value has no size a restored cache's seconds could be past.
                    .{ .suite = 0, .step = "ci-options", .args = "", .value = "y=true", .seconds = 500, .passed = true, .cache = "warm" },
                },
            },
        });
        errdefer std.debug.print("{d} s, {s}: {s}\n", .{ case.took, case.cache, std.mem.join(a, "\n", measured.left) catch "" });
        for ([_][]const Entry{ measured.legs, measured.options }) |entries| {
            if (case.written) |seconds| {
                try std.testing.expectEqual(@as(usize, 1), entries.len);
                try std.testing.expectEqual(seconds, entries[0].seconds);
            } else try std.testing.expectEqual(@as(usize, 0), entries.len);
        }
    }
    // One the job's time ran out on is written with what it had taken, though nothing sized it
    // before, unless a cold run or its committed size says more.
    for ([_]struct { committed: []const u8, written: []const u8 }{
        .{ .committed = "null", .written = "{\"x=true\":498}" },
        .{ .committed = "300", .written = "{\"x=true\":498}" },
        .{ .committed = "600", .written = "{\"x=true\":600}" },
    }) |case| {
        const inputs = try inputsOf(a, try a.print("{{\"zig\":\"0.17.1\",\"options_seconds\":{{\"x=true\":{s}}}}}", .{case.committed}));
        const plans = [_]Plan{.{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) }};
        const values = for (plans[0].jobs) |job| {
            if (std.mem.eql(u8, job.step, "ci-options")) break job;
        } else return error.TestUnexpectedResult;
        const measured = try measure(a, inputs, &plans, &.{.{ .tier = .release, .key = values.cache_key, .tests = &.{}, .steps = &.{.{ .suite = 0, .step = "options", .args = "", .value = "x=true", .seconds = 497.3, .passed = false, .cut = true, .cache = "cold" }} }});
        try std.testing.expectEqualStrings(case.written, try src.writeJson(a, (try apply(a, inputs, &plans, measured)).size("options_seconds"), .{}));
        try std.testing.expect(std.mem.find(u8, try std.mem.join(a, "\n", measured.left), "cut off by the end of the job's time after 498 s, the least it takes") != null);
    }
    // A cold run's seconds are raised by a restored one's that took longer.
    var entries: std.ArrayList(Entry) = .empty;
    var left: std.ArrayList([]const u8) = .empty;
    try most(a, &entries, "coverage", 250);
    try raise(a, &entries, &.{.{ .name = "coverage", .seconds = 280 }}, .null_value, .left, &left);
    try std.testing.expectEqual(@as(u64, 280), entries.items[0].seconds);
}

test "the steps the release's links are dealt by are sized by name, at the least where only a warm run measured them, and no job of another kind's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try inputsOf(a, "{\"zig\":\"0.17.1\",\"targets\":[\"x86_64-netbsd\",\"x86_64-openbsd\"],\"steps_seconds\":{\"lint-types\":90,\"past 4 GiB\":400},\"jobs\":[{\"name\":\"past 4 GiB\",\"step\":\"test-suite\",\"tiers\":[\"release\"],\"within\":\"source checks\"}]}");
    const plans = [_]Plan{.{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) }};
    var artifacts: std.ArrayList(Artifact) = .empty;
    for (plans[0].jobs) |job| {
        // The snippets' cache came cold, the source checks' from the default branch.
        const cache: []const u8 = if (std.mem.eql(u8, job.name, "documented snippets")) "cold" else "warm";
        const steps = try a.alloc(times.Ran, matrix.stepCount(job));
        for (steps, 0..) |*step, place| step.* = .{ .suite = place, .step = if (place == 0) job.step else job.then.?[place - 1].step, .args = "", .seconds = @floatFromInt(100 + 10 * place), .passed = true, .cache = cache };
        try artifacts.append(a, .{ .tier = .release, .key = job.cache_key, .steps = steps, .tests = &.{} });
    }
    const measured = try measure(a, inputs, &plans, artifacts.items);
    const written = try apply(a, inputs, &plans, measured);
    // The links are dealt to the snippets, as the source checks hold the longest step. Cold, each
    // step of them is written; warm, one never measured is, and none is lowered.
    try std.testing.expectEqualStrings("{\"lint-types\":110,\"past 4 GiB\":400,\"documented snippets\":100,\"link x86_64-netbsd\":120,\"link x86_64-openbsd\":130,\"source checks\":100}", try src.writeJson(a, written.size(matrix.steps_key), .{}));
    try std.testing.expect(std.mem.find(u8, try std.mem.join(a, "\n", measured.left), "source checks: 100 is written, a lower bound: its compile cache was restored, and cold it may take more") != null);
    // One the job's time ran out on is written with what it had taken: not measured, it would
    // weigh as the mean, and it may be the longest.
    const checked = for (plans[0].jobs) |job| {
        if (std.mem.eql(u8, job.name, "source checks")) break job;
    } else return error.TestUnexpectedResult;
    const cut = try measure(a, inputs, &plans, &.{.{ .tier = .release, .key = checked.cache_key, .tests = &.{}, .steps = &.{.{ .suite = 0, .step = checked.step, .args = "", .seconds = 497.3, .passed = false, .cut = true, .cache = "cold" }} }});
    try std.testing.expectEqual(@as(usize, 1), cut.steps.len);
    try std.testing.expectEqualStrings("source checks", cut.steps[0].name);
    try std.testing.expectEqual(@as(u64, 498), cut.steps[0].seconds);
    try std.testing.expect(std.mem.find(u8, try std.mem.join(a, "\n", cut.left), "source checks: 498 is written, a lower bound: the job's time ran out on it") != null);
    // A release that deals no link sizes none of them.
    const without = try inputsOf(a, "{\"zig\":\"0.17.1\",\"targets\":[\"x86_64-linux-gnu\"]}");
    const alone = [_]Plan{.{ .tier = .release, .jobs = try matrix.plan(a, without, .release) }};
    const snippets = for (alone[0].jobs) |job| {
        if (std.mem.eql(u8, job.name, "documented snippets")) break job;
    } else return error.TestUnexpectedResult;
    const none = try measure(a, without, &alone, &.{.{ .tier = .release, .key = snippets.cache_key, .tests = &.{}, .steps = &.{.{ .suite = 0, .step = "snippets", .args = "", .seconds = 9, .passed = true, .cache = "cold" }} }});
    try std.testing.expectEqual(@as(usize, 0), none.steps.len);
}

test "a suite's jobs hold its compile and what runs within it, and no other leg of its job" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { within: []const u8, cache: []const u8 = "cold", count: ?usize };
    for ([_]Case{
        // 100 s of compile and 400 of tests, and hardened after them, a leg the plan moves to a
        // job of its own where the two do not fit one: one job, however hardened was measured.
        .{ .within = "hardened", .count = 1 },
        .{ .within = "hardened", .cache = "warm", .count = 1 },
        // A check of 450 s within the suite stays with it: 400 s in shares of 305.
        .{ .within = "test (ubuntu-latest, ReleaseSafe)", .count = 2 },
        .{ .within = "test (ubuntu-latest, ReleaseSafe)", .cache = "warm", .count = null },
    }) |case| {
        const inputs = try inputsOf(a, try a.print(
            \\{{"zig":"0.17.1","hardened":true,"jobs":[
            \\ {{"name":"Contracts","step":"contracts","tiers":["release"],"setup":false,"within":"{s}"}}]}}
        , .{case.within}));
        const plan: Plan = .{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) };
        const job = for (plan.jobs) |job| {
            if (job.leg) |leg| if (std.mem.eql(u8, leg, "ReleaseSafe")) break job;
        } else return error.TestUnexpectedResult;
        // The one job holds the suite, hardened, and the check within one of them.
        try std.testing.expectEqual(@as(usize, 2), job.then.?.len);
        const steps = try a.alloc(times.Ran, 3);
        steps[0] = suiteLine(500, 40, "warm");
        for (job.then.?, steps[1..], 1..) |folded, *step, place| step.* = .{ .suite = place, .step = folded.step, .args = folded.args, .seconds = 450, .passed = true, .cache = case.cache };
        const measured = try measure(a, inputs, &.{plan}, &.{.{ .tier = .release, .key = job.cache_key, .steps = steps, .tests = &.{testLine("a", 400, 1500, 1100)} }});
        const count = for (measured.shards) |each| {
            if (sameEntry(each.sharded, job.sharded.?)) break each.count;
        } else null;
        try std.testing.expectEqual(case.count, count);
    }
}

test "a cold setup beside a warm one, or one not measured, lowers nothing, and sizes a plan refuses are refused before they are written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // No leg measured: the nightly's four fold into two jobs.
    const inputs = try inputsOf(a, "{\"zig\":\"0.17.1\",\"hardened\":true}");
    const plan: Plan = .{ .tier = .nightly, .jobs = try matrix.plan(a, inputs, .nightly) };
    var legs: std.ArrayList(matrix.Job) = .empty;
    for (plan.jobs) |job| if (job.leg != null) try legs.append(a, job);
    try std.testing.expectEqual(@as(usize, 2), legs.items.len);
    const Case = struct { first: f64, second: ?f64, cache: []const u8 = "cold", written: ?u64 };
    for ([_]Case{
        .{ .first = 96, .second = 90, .written = 96 },
        .{ .first = 96, .second = 90, .cache = "warm", .written = null },
        .{ .first = 96, .second = null, .written = null },
        // Past the 150 in force, one alone raises it.
        .{ .first = 170, .second = null, .written = 170 },
    }) |case| {
        var artifacts: std.ArrayList(Artifact) = .empty;
        try setupArtifact(a, &artifacts, .nightly, legs.items[0], case.first, "cold");
        if (case.second) |seconds| try setupArtifact(a, &artifacts, .nightly, legs.items[1], seconds, case.cache);
        const measured = try measure(a, inputs, &.{plan}, artifacts.items);
        try std.testing.expectEqual(case.written, measured.setup);
        try std.testing.expectEqual(case.written == null, std.mem.find(u8, try std.mem.join(a, "\n", measured.left), "setup_seconds: 150 kept, where the setups measured took 96") != null);
    }
    // The legs' jobs all cold say nothing of the release tier's options job, which no run here measured.
    const listed = try inputsOf(a, "{\"zig\":\"0.17.1\",\"hardened\":true,\"options_seconds\":{\"mode=small\":100}}");
    const tiers = [_]Plan{ .{ .tier = .nightly, .jobs = try matrix.plan(a, listed, .nightly) }, .{ .tier = .release, .jobs = try matrix.plan(a, listed, .release) } };
    var cold: std.ArrayList(Artifact) = .empty;
    var options: usize = 0;
    for (tiers) |tier| for (tier.jobs) |job| {
        if (std.mem.eql(u8, job.step, "ci-options")) options += 1;
        if (job.leg != null) try setupArtifact(a, &cold, tier.tier, job, 96, "cold");
    };
    try std.testing.expect(options != 0);
    try std.testing.expectEqual(@as(?u64, null), (try measure(a, listed, &tiers, cold.items)).setup);
    for (tiers) |tier| for (tier.jobs) |job| if (std.mem.eql(u8, job.step, "ci-options")) {
        try setupArtifact(a, &cold, tier.tier, job, 142, "cold");
    };
    try std.testing.expectEqual(@as(?u64, 142), (try measure(a, listed, &tiers, cold.items)).setup);
    // A leg of 850 s fits beside a setup of 150 and not beside one of 200.
    const given = try inputsOf(a, "{\"zig\":\"0.17.1\",\"hardened\":true,\"legs_seconds\":{\"coverage\":850}}");
    const tight: Plan = .{ .tier = .nightly, .jobs = try matrix.plan(a, given, .nightly) };
    try accepted(a, given, &.{tight}, .{ .setup = 155, .legs = &.{}, .options = &.{}, .shards = &.{}, .left = &.{} });
    try std.testing.expectError(error.LegPastEveryJob, accepted(a, given, &.{tight}, .{ .setup = 200, .legs = &.{}, .options = &.{}, .shards = &.{}, .left = &.{} }));
    try std.testing.expect(std.mem.find(u8, matrix.problem, "coverage takes 850 s, past the 805 s a job gives its legs") != null);
}

test "a count measured for some modes is not written for one whose suite runs in another leg's job" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try inputsOf(a, "{\"zig\":\"0.17.1\",\"shards\":{\"linux\":{\"Debug\":2}},\"legs_seconds\":{\"ReleaseSafe\":300,\"ReleaseFast\":100,\"coverage\":100}}");
    const plans = [_]Plan{
        .{ .tier = .ci, .jobs = try matrix.plan(a, inputs, .ci) },
        .{ .tier = .release, .jobs = try matrix.plan(a, inputs, .release) },
        .{ .tier = .nightly, .jobs = try matrix.plan(a, inputs, .nightly) },
    };
    // The release tier's ReleaseFast suite is a job of no plan's: it runs after ReleaseSafe's.
    for (plans) |each| for (each.jobs) |job| if (job.sharded) |own| if (std.mem.eql(u8, own.host, "linux")) try std.testing.expect(own.mode != .fast);
    const written = try apply(a, inputs, &plans, .{ .setup = null, .legs = &.{}, .options = &.{}, .shards = &.{.{ .sharded = .{ .host = "linux", .mode = .safe }, .count = 2 }}, .left = &.{} });
    try std.testing.expectEqualStrings("{\"linux\":{\"Debug\":2,\"ReleaseSafe\":2}}", try src.writeJson(a, written.size("shards"), .{}));
}
