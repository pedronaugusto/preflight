//! The order a compile apart (`-Dci-compile-only`) starts its compiles in. Zig's build runner
//! starts ready steps in an order it shuffles by its seed, as many at once as `-j` says, so a
//! suite's compile, most of its job, began behind whichever others came first: relic's ReleaseSafe
//! suite took 8 of its Linux job's 13 minutes and began 4 to 5 minutes in, behind seventeen others,
//! and the same commit met its watchdog or not by the seed.
//!
//! The order is the package's to declare (`Config.compiles`), not measured: the compiles it names
//! `first` start at once, and the rest wait on one another in chains, the ones it names `then`
//! ahead, longest first. Each rest is in one chain, so no more of them than there are chains ever
//! run at once, and as the graph holds the bound, the job's `-j` (`jobs`) only has to be past it.
//! The tools a build runs to make what it compiles are in chains too (`holdRuns`): at that `-j`,
//! 64 of Cupola's shader compilers started at once and held 12 GB.
const std = @import("std");
const reach = @import("reach.zig");

/// The compiles a package orders, for the job that compiles its suite apart. Every other build
/// refuses a compile named here that the tests do not reach, and is otherwise as it was.
pub const Compiles = struct {
    /// The large ones, the suite's, which start as the job does: one or two, as each holds
    /// its memory beside the others'.
    first: []const *std.Build.Step.Compile = &.{},
    /// The longest of the rest, longest first. One named in neither follows them.
    then: []const *std.Build.Step.Compile = &.{},
};

/// The compiles a job runs at once: the cores of GitHub's hosted Linux and Windows runners.
const at_once = 4;
/// The chains the rest are in however many are named `first`: one more than a single chain, which
/// was longer than the suite (relic's rest, 11 minutes end to end).
const fewest_chains = 2;

/// The `-j` a compile apart's build is given: past the steps it ever has ready at once, so that a
/// suite's compile never waits for a slot a chain holds. Zig's default is the machine's cores less
/// one, and a step that becomes ready with none free runs on the thread that readied it, which
/// then readies nothing else until it ends.
pub const jobs = "-j64";

/// The option that makes a build a compile apart's, as a job's arguments give it.
const compile_only = "-Dci-compile-only=true";

/// `jobs` for a build given `options` that compiles its suite apart; null for any other, whose
/// `-j` is Zig's own.
pub fn jobsFor(options: []const u8) ?[]const u8 {
    var tokens = std.mem.tokenizeAny(u8, options, " \t\r\n");
    while (tokens.next()) |token| if (std.mem.eql(u8, token, compile_only)) return jobs;
    return null;
}

/// The compile each waits on beside its own dependencies, or null for one that starts as soon as
/// those let it. `needs` gives, for each compile, every compile it depends on, at any depth. One
/// that a `first` needs starts freely too. A compile that another of the rest needs is ahead of
/// it, whatever the order named, so the waits never close a loop. Caller owns the result.
pub fn waits(a: std.mem.Allocator, needs: []const []const usize, first: []const usize, then: []const usize) std.mem.Allocator.Error![]?usize {
    var placed = try a.alloc(bool, needs.len);
    defer a.free(placed);
    @memset(placed, false);
    for (first) |index| {
        placed[index] = true;
        for (needs[index]) |needed| placed[needed] = true;
    }
    var rest: std.ArrayList(usize) = .empty;
    defer rest.deinit(a);
    for (then) |index| try place(a, needs, placed, &rest, index);
    for (0..needs.len) |index| try place(a, needs, placed, &rest, index);

    const before = try a.alloc(?usize, needs.len);
    @memset(before, null);
    const chains = @max(fewest_chains, at_once -| first.len);
    // Dealt there and back, so that the chain given the longest of one pass is given the
    // shortest of the next.
    for (rest.items, 0..) |index, nth| {
        const pass = nth / chains;
        const along = nth % chains;
        if (pass == 0) continue;
        const back = chains - 1 - along;
        before[index] = rest.items[(pass - 1) * chains + back];
    }
    return before;
}

fn place(a: std.mem.Allocator, needs: []const []const usize, placed: []bool, rest: *std.ArrayList(usize), index: usize) std.mem.Allocator.Error!void {
    if (placed[index]) return;
    placed[index] = true;
    for (needs[index]) |needed| try place(a, needs, placed, rest, needed);
    try rest.append(a, index);
}

/// Leaves `step` (a compile job's `ci-test`) depending on its share, the `index`th of `count`
/// (from 0), of the compiles it depends on, and on none of the others': the suite's (`first`)
/// dealt one to a job, then `then`'s, then the rest, in turn, each job's next. A compile another
/// job is dealt that one of this job's needs is built here too. Relic's two ReleaseSafe suite
/// parts for the Mac peaked at 7.4 GB each, more with the cores LLVM had: both in one job and
/// the programs beside them are past a 16 GB runner, and one after the other past its minutes.
/// Which job each compile is dealt to, for the runs each records (`recording.Kept`).
pub fn deal(b: *std.Build, step: *std.Build.Step, named: Compiles, index: usize, count: usize) Share {
    var dealing: std.array_hash_map.Auto(*std.Build.Step, void) = .empty;
    for ([_][]const *std.Build.Step.Compile{ named.first, named.then }) |list| for (list) |compile| {
        for (step.dependencies.items) |dependency| if (dependency == &compile.step) {
            dealing.put(b.allocator, dependency, {}) catch @panic("OOM");
        };
    };
    for (step.dependencies.items) |dependency| if (dependency.cast(std.Build.Step.Compile) != null) {
        dealing.put(b.allocator, dependency, {}) catch @panic("OOM");
    };
    var owner: std.AutoHashMapUnmanaged(*std.Build.Step, usize) = .empty;
    for (dealing.keys(), 0..) |compile, nth| owner.put(b.allocator, compile, nth % count) catch @panic("OOM");
    var kept: std.ArrayList(*std.Build.Step) = .empty;
    for (step.dependencies.items) |dependency| {
        if (owner.get(dependency)) |job| if (job != index) continue;
        kept.append(b.allocator, dependency) catch @panic("OOM");
    }
    step.dependencies.clearRetainingCapacity();
    step.dependencies.appendSlice(b.allocator, kept.items) catch @panic("OOM");
    return .{ .index = index, .owner = owner };
}

/// A compile job's share of its suite's compiles (`deal`): its own index, from 0, and the job
/// each compile was dealt to.
pub const Share = struct {
    index: usize,
    owner: std.AutoHashMapUnmanaged(*std.Build.Step, usize),

    /// Whether the job records `run` of a test: one of a binary dealt to it, or, the first job,
    /// one of a binary dealt to none.
    pub fn records(kept: Share, producer: ?*std.Build.Step) bool {
        const job = if (producer) |step| kept.owner.get(step) orelse 0 else 0;
        return job == kept.index;
    }
};

/// Orders the compiles `step` depends on as `named` says (`waits`).
pub fn order(b: *std.Build, step: *std.Build.Step, named: Compiles) void {
    var compiles: std.array_hash_map.Auto(*std.Build.Step, void) = .empty;
    for (step.dependencies.items) |dependency| {
        if (dependency.cast(std.Build.Step.Compile) != null) compiles.put(b.allocator, dependency, {}) catch @panic("OOM");
    }
    const needs = b.allocator.alloc([]const usize, compiles.count()) catch @panic("OOM");
    for (compiles.keys(), needs) |compile, *needed| {
        var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
        var found: std.ArrayList(usize) = .empty;
        needsOf(b, compile, &compiles, &seen, &found);
        needed.* = found.items;
    }
    const before = waits(b.allocator, needs, indices(b, &compiles, named.first), indices(b, &compiles, named.then)) catch @panic("OOM");
    for (compiles.keys(), before) |compile, wait| if (wait) |index| compile.dependOn(compiles.keys()[index]);
}

/// Whether `run` makes a file another step reads: it names an output.
pub fn makes(run: *const std.Build.Step.Run) bool {
    for (run.argv.items) |arg| switch (arg) {
        .output_file, .output_file_dep, .output_directory => return true,
        else => {},
    };
    return false;
}

/// Puts the runs under `roots`, the steps a compile job may build, that make a file in chains,
/// each waiting on the one ahead: no more than `at_once` of a step's own run at once. Only runs
/// under the same of `roots` share a chain, so that building one step never runs what only
/// another needs. A run that names no output and has none captured is a test's or a check's,
/// which the job records or leaves out by what it waits on (`recording.zig`).
pub fn holdRuns(b: *std.Build, roots: []const *std.Build.Step) void {
    var walked: std.array_hash_map.Auto(*std.Build.Step, Place) = .empty;
    for (roots, 0..) |root, nth| for (root.dependencies.items) |dependency| {
        _ = walk(b, dependency, @as(Roots, 1) << @intCast(nth), &walked);
    };
    var steps: std.ArrayList(*std.Build.Step) = .empty;
    var places: std.ArrayList(Place) = .empty;
    for (walked.keys(), walked.values()) |step, place_of| if (step.cast(std.Build.Step.Run)) |run| if (makes(run) or run.captured_stdout != null or run.captured_stderr != null) {
        steps.append(b.allocator, step) catch @panic("OOM");
        places.append(b.allocator, place_of) catch @panic("OOM");
    };
    const before = runWaits(b.allocator, places.items) catch @panic("OOM");
    for (steps.items, before) |step, wait| if (wait) |index| step.dependOn(steps.items[index]);
}

/// A bit for each of `holdRuns`' roots.
const Roots = u8;

/// Where a step is in the graph: past every step it depends on (`level`), and under which roots.
const Place = struct { level: usize, under: Roots };

/// Places `step` and all it waits on, through a module too, under `root`, each after what it
/// needs; its level.
fn walk(b: *std.Build, step: *std.Build.Step, root: Roots, walked: *std.array_hash_map.Auto(*std.Build.Step, Place)) usize {
    if (walked.get(step)) |known| if (known.under & root != 0) return known.level;
    var level: usize = 0;
    for (reach.from(b, step)) |dependency| level = @max(level, walk(b, dependency, root, walked) + 1);
    const entry = walked.getOrPut(b.allocator, step) catch @panic("OOM");
    entry.value_ptr.* = .{ .level = level, .under = root | if (entry.found_existing) entry.value_ptr.under else 0 };
    return level;
}

/// The run each waits on, or null for one that starts as soon as its own dependencies let it. A
/// run waits only on one of its own level or below, and of its own level on one listed ahead, so
/// the waits never close a loop, and one that needs nothing built never waits for one that does.
/// Caller owns the result.
fn runWaits(a: std.mem.Allocator, runs: []const Place) std.mem.Allocator.Error![]?usize {
    const order_of = try a.alloc(usize, runs.len);
    defer a.free(order_of);
    for (order_of, 0..) |*slot, index| slot.* = index;
    std.mem.sort(usize, order_of, runs, struct {
        fn before(all: []const Place, one: usize, other: usize) bool {
            return all[one].level < all[other].level;
        }
    }.before);
    const before = try a.alloc(?usize, runs.len);
    errdefer a.free(before);
    const Chains = struct { last: [at_once]?usize = @splat(null), next: usize = 0 };
    var chains: std.AutoHashMapUnmanaged(Roots, Chains) = .empty;
    defer chains.deinit(a);
    for (order_of) |index| {
        const entry = try chains.getOrPut(a, runs[index].under);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const own = entry.value_ptr;
        before[index] = own.last[own.next];
        own.last[own.next] = index;
        own.next = (own.next + 1) % at_once;
    }
    return before;
}

/// Adds to `found` each of `compiles` that `step` waits on, at any depth, through a module too: a
/// wait set against one it passed over would close a loop.
fn needsOf(b: *std.Build, step: *std.Build.Step, compiles: *const std.array_hash_map.Auto(*std.Build.Step, void), seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void), found: *std.ArrayList(usize)) void {
    for (reach.from(b, step)) |dependency| {
        const entry = seen.getOrPut(b.allocator, dependency) catch @panic("OOM");
        if (entry.found_existing) continue;
        if (compiles.getIndex(dependency)) |index| found.append(b.allocator, index) catch @panic("OOM");
        needsOf(b, dependency, compiles, seen, found);
    }
}

/// Where each of `named` is among `compiles`. One that is not there is `refuse`'s to name.
fn indices(b: *std.Build, compiles: *const std.array_hash_map.Auto(*std.Build.Step, void), named: []const *std.Build.Step.Compile) []const usize {
    var found: std.ArrayList(usize) = .empty;
    for (named) |compile| if (compiles.getIndex(&compile.step)) |index| found.append(b.allocator, index) catch @panic("OOM");
    return found.items;
}

/// Fails `tests` for each compile `named` orders that `reached`, the steps under the tests, does
/// not hold, and each it names twice: the compile job would order nothing by it.
pub fn refuse(b: *std.Build, tests: *std.Build.Step, named: Compiles, reached: *const std.AutoHashMapUnmanaged(*std.Build.Step, void)) void {
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    for ([_][]const *std.Build.Step.Compile{ named.first, named.then }) |list| {
        for (list) |compile| {
            const entry = seen.getOrPut(b.allocator, &compile.step) catch @panic("OOM");
            if (entry.found_existing) {
                tests.dependOn(&b.addFail(b.fmt("compiles: {s} is named twice; name each compile once, in first or in then", .{compile.name})).step);
            } else if (!reached.contains(&compile.step)) {
                tests.dependOn(&b.addFail(b.fmt("compiles: the tests do not reach {s}, so the job that compiles them never builds it; leave it out", .{compile.name})).step);
            }
        }
    }
}

/// Every compile `index` waits on, its own needs and the chains', at any depth.
fn closure(needs: []const []const usize, before: []const ?usize, index: usize, into: []bool) error{Loop}!void {
    return follow(needs, before, index, into, needs.len);
}

fn follow(needs: []const []const usize, before: []const ?usize, index: usize, into: []bool, left: usize) error{Loop}!void {
    // A path longer than there are compiles passes one twice.
    if (left == 0) return error.Loop;
    if (before[index]) |wait| {
        into[wait] = true;
        try follow(needs, before, wait, into, left - 1);
    }
    for (needs[index]) |needed| {
        into[needed] = true;
        try follow(needs, before, needed, into, left - 1);
    }
}

test "no other compile starts ahead of the suite's but the first of each chain, whatever the compiles need of one another" {
    const a = std.testing.allocator;
    var random = std.Random.DefaultPrng.init(std.testing.random_seed);
    const rng = random.random();
    for (0..2000) |_| {
        var storage: [9][9]usize = undefined;
        var needs_buffer: [9][]const usize = undefined;
        const count = rng.intRangeAtMost(usize, 1, needs_buffer.len);
        // A graph with no loop: under a shuffled numbering, each compile needs only lower ones,
        // and all that those need.
        var numbering: [9]usize = undefined;
        for (numbering[0..count], 0..) |*slot, index| slot.* = index;
        rng.shuffle(usize, numbering[0..count]);
        for (numbering[0..count], 0..) |compile, nth| {
            var needed: [9]bool = @splat(false);
            for (numbering[0..nth]) |lower| if (rng.uintLessThan(u8, 5) == 0) {
                needed[lower] = true;
                for (needs_buffer[lower]) |deeper| needed[deeper] = true;
            };
            var length: usize = 0;
            for (needed, 0..) |is, index| if (is) {
                storage[compile][length] = index;
                length += 1;
            };
            needs_buffer[compile] = storage[compile][0..length];
        }
        const needs = needs_buffer[0..count];
        var named: [9]usize = undefined;
        for (named[0..count], 0..) |*slot, index| slot.* = index;
        rng.shuffle(usize, named[0..count]);
        const firsts = rng.intRangeAtMost(usize, 0, @min(count, 3));
        const first = named[0..firsts];
        const then = named[firsts..rng.intRangeAtMost(usize, firsts, count)];
        const before = try waits(a, needs, first, then);
        defer a.free(before);

        // What a suite's compile needs is no part of the rest.
        var free: [9]bool = @splat(false);
        for (first) |index| {
            free[index] = true;
            for (needs[index]) |needed| free[needed] = true;
        }
        var starting: usize = 0;
        var followed: [9]bool = @splat(false);
        for (0..count) |index| {
            var all: [9]bool = @splat(false);
            try closure(needs, before, index, &all);
            if (free[index]) {
                // Nothing it does not itself need is ahead of it.
                try std.testing.expectEqual(@as(?usize, null), before[index]);
                for (all[0..count], 0..) |is, other| if (is) try std.testing.expect(std.mem.findScalar(usize, needs[index], other) != null);
            } else if (before[index]) |wait| {
                // A chain is a line through the rest: no two wait on one.
                try std.testing.expect(!free[wait] and !followed[wait]);
                followed[wait] = true;
            } else starting += 1;
        }
        try std.testing.expect(starting <= @max(fewest_chains, at_once -| first.len));
    }
}

test "no more tools run at once than the runner has cores, and none waits on one past it or under other steps" {
    const a = std.testing.allocator;
    var random = std.Random.DefaultPrng.init(std.testing.random_seed);
    const rng = random.random();
    for (0..500) |_| {
        var buffer: [40]Place = undefined;
        const runs = buffer[0..rng.uintAtMost(usize, buffer.len)];
        for (runs) |*run| run.* = .{ .level = rng.uintLessThan(usize, 5), .under = rng.intRangeAtMost(Roots, 1, 3) };
        const before = try runWaits(a, runs);
        defer a.free(before);
        var starting: [4]usize = @splat(0);
        var followed: [buffer.len]bool = @splat(false);
        for (runs, before, 0..) |run, wait, index| if (wait) |on| {
            try std.testing.expectEqual(run.under, runs[on].under);
            try std.testing.expect(runs[on].level < run.level or (runs[on].level == run.level and on < index));
            try std.testing.expect(!followed[on]);
            followed[on] = true;
        } else {
            starting[run.under] += 1;
        };
        for (starting) |count| try std.testing.expect(count <= at_once);
    }
}

test "a compile apart's build is given its jobs, and every other build Zig's own" {
    try std.testing.expectEqualStrings(jobs, jobsFor("-Doptimize=safe -Dci-lint=false -Dci-compile-only=true").?);
    for ([_][]const u8{ "", "-Dci-lint=false", "-Dci-compile-only=false" }) |options| try std.testing.expectEqual(@as(?[]const u8, null), jobsFor(options));
}

test "the rest are dealt in the order named, the longest of one pass beside the shortest of the next" {
    const a = std.testing.allocator;
    const none: [7][]const usize = @splat(&.{});
    // Two suites, then 5 and 2 as named, then the others as the build made them: 5, 4 and 6 in one
    // chain, 2 and 3 in the other.
    const before = try waits(a, &none, &.{ 0, 1 }, &.{ 5, 2 });
    defer a.free(before);
    try std.testing.expectEqualSlices(?usize, &.{ null, null, null, 2, 5, null, 4 }, before);
}

test "a compile another of the rest needs is ahead of it, and one the suite needs waits on nothing" {
    const a = std.testing.allocator;
    // 0 is the suite and needs 1; 2 is named before 3, which it needs.
    const needs = [_][]const usize{ &.{1}, &.{}, &.{3}, &.{}, &.{} };
    const before = try waits(a, &needs, &.{0}, &.{2});
    defer a.free(before);
    try std.testing.expectEqualSlices(?usize, &.{ null, null, null, null, null }, before);
    const two = try waits(a, &needs, &.{ 0, 1 }, &.{2});
    defer a.free(two);
    try std.testing.expectEqualSlices(?usize, &.{ null, null, null, null, 2 }, two);
}
