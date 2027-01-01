//! A sharded hosted job's runs that its shards cannot divide, each dealt to one shard. A test
//! binary's tests are divided between a job's shards at run time, by their names
//! (`order.assign`); a run that is no test binary's (an example, a contract program, a check
//! made of a command) holds nothing to divide, so every shard compiled and ran it whole:
//! relic's net contract compiled on each of its macOS shards, and on shard 1 its watchdog
//! ended the job compiling it. Each such run now runs on one shard, by its
//! name, and the other shards' `ci-test` leaves it out, its compile with it. `preflight run`
//! names the job's shard (`-Dci-shard=i/n`, or `i/n@seed`, its `PREFLIGHT_SHARD`), an option and not the
//! environment: Zig's configuration cache keeps what a build reads of the environment.
//!
//! Only the graph is cut: every compile left is the one every shard builds, so a suite compiled
//! apart (`-Dci-compile-only`, no shard) holds each shard's whole.
const std = @import("std");
const reach = @import("reach.zig");
const Run = std.Build.Step.Run;

/// The build option naming a sharded job's shard: `preflight run`'s, from `PREFLIGHT_SHARD`.
pub const option = "ci-shard";

/// What a shard's text is, for a message that refuses another.
pub const form = "a shard is i/n, from 1/n to n/n, or i/n@seed, the seed a whole number from 1";

/// A job's shard, `index` of `count`, from zero, and the seed its run deals by, 0 for none:
/// `order.Shard`, which the tests' runner holds and no other module imports (order_test.zig
/// holds the two alike).
pub const Shard = struct {
    index: usize,
    count: usize,
    seed: u32 = 0,

    /// `i/n`, 1 <= i <= n, or `i/n@seed`; null for anything else.
    pub fn parse(text: []const u8) ?Shard {
        const at = std.mem.findScalar(u8, text, '@') orelse text.len;
        const seed = if (at == text.len) 0 else seedOf(text[at + 1 ..]) orelse return null;
        const named = text[0..at];
        const slash = std.mem.findScalar(u8, named, '/') orelse return null;
        const number = std.fmt.parseUnsigned(usize, named[0..slash], 10) catch return null;
        const count = std.fmt.parseUnsigned(usize, named[slash + 1 ..], 10) catch return null;
        if (number == 0 or number > count) return null;
        return .{ .index = number - 1, .count = count, .seed = seed };
    }
};

/// The seed a shard's text names after its `@`: a whole number from 1, in digits alone and with no
/// zero before them, so a deal is written in one way. Null for anything else.
pub fn seedOf(text: []const u8) ?u32 {
    if (text.len == 0 or text[0] == '0') return null;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseUnsigned(u32, text, 10) catch null;
}

/// The shard of `count` a test or a run named `name` is dealt to with `seed`: its name hashed, so
/// every shard deals the same, and a run keeps its shard as others come and go.
pub fn shardOf(name: []const u8, count: usize, seed: u32) usize {
    return @intCast(std.hash.Wyhash.hash(seed, name) % count);
}

/// The runs under `tests` that another shard than `shard` runs, which `ci-test` here leaves out.
/// Read before any walk of the tests changes their runs (the runner's, the machines'). A run is
/// dealt when `tests` reaches it through steps that only group others (`b.step`'s), and it runs
/// no test binary, waits for none and makes nothing another step reads: a run a test, a compile
/// or an install reaches is something it needs, a run that waits for a test's holds that test,
/// whose tests every shard has a share of, and a run that writes a file or captures its output
/// makes what another step may take.
pub fn away(b: *std.Build, tests: *std.Build.Step, shard: ?Shard) std.AutoHashMapUnmanaged(*std.Build.Step, void) {
    var found: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    const job = shard orelse return found;
    if (job.count <= 1) return found;
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    visit(b, tests, job, &found, &seen);
    return found;
}

fn visit(b: *std.Build, step: *std.Build.Step, job: Shard, found: *std.AutoHashMapUnmanaged(*std.Build.Step, void), seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void)) void {
    for (step.dependencies.items) |child| {
        const entry = seen.getOrPut(b.allocator, child) catch @panic("OOM");
        if (entry.found_existing) continue;
        if (child.cast(Run)) |run| {
            var waited: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
            if (runsOnce(run) and shardOf(child.name, job.count, job.seed) != job.index and !waitsForTests(b, child, &waited)) found.put(b.allocator, child, {}) catch @panic("OOM");
        } else if (child.tag == .top_level) visit(b, child, job, found, seen);
    }
}

/// Whether `step` reaches a run of a test binary, one that makes a source of a program it runs too.
fn waitsForTests(b: *std.Build, step: *std.Build.Step, waited: *std.AutoHashMapUnmanaged(*std.Build.Step, void)) bool {
    for (reach.from(b, step)) |child| {
        if ((waited.getOrPut(b.allocator, child) catch @panic("OOM")).found_existing) continue;
        if (child.cast(Run)) |run| if (testRun(run)) return true;
        if (waitsForTests(b, child, waited)) return true;
    }
    return false;
}

/// Whether `run` runs a test binary.
pub fn testRun(run: *const Run) bool {
    return run.argv.items.len != 0 and run.argv.items[0] == .artifact and run.argv.items[0].artifact.artifact.kind == .@"test";
}

/// Whether `run` holds nothing a job's shards divide, and makes nothing another step reads.
pub fn runsOnce(run: *const Run) bool {
    if (testRun(run)) return false;
    if (run.captured_stdout != null or run.captured_stderr != null) return false;
    for (run.argv.items) |arg| switch (arg) {
        .output_file, .output_directory => return false,
        else => {},
    };
    return true;
}

/// `step` depends on what `tests` depends on, less the runs in `away`: a step that groups
/// others and reaches one of them is taken apart into what it groups.
pub fn dependOnDealt(b: *std.Build, step: *std.Build.Step, tests: *std.Build.Step, away_runs: *const std.AutoHashMapUnmanaged(*std.Build.Step, void)) void {
    for (tests.dependencies.items) |dependency| {
        if (away_runs.contains(dependency)) continue;
        if (dependency.tag == .top_level and reaches(dependency, away_runs)) {
            dependOnDealt(b, step, dependency, away_runs);
        } else step.dependOn(dependency);
    }
}

fn reaches(group: *std.Build.Step, away_runs: *const std.AutoHashMapUnmanaged(*std.Build.Step, void)) bool {
    for (group.dependencies.items) |dependency| {
        if (away_runs.contains(dependency)) return true;
        if (dependency.tag == .top_level and reaches(dependency, away_runs)) return true;
    }
    return false;
}

test "a shard is i/n, one-based, with the seed it is dealt by or none, and nothing else" {
    try std.testing.expectEqual(Shard{ .index = 1, .count = 3 }, Shard.parse("2/3").?);
    try std.testing.expectEqual(Shard{ .index = 0, .count = 1 }, Shard.parse("1/1").?);
    try std.testing.expectEqual(Shard{ .index = 1, .count = 2, .seed = 17 }, Shard.parse("2/2@17").?);
    for ([_][]const u8{ "", "0/3", "4/3", "2", "a/3", "2/", "2/2@", "2/2@x", "2/2@0", "2/2@017", "2/2@+7", "2/2@1_7", "2/2@17@17", "2@17/2", "2/2@4294967296" }) |text| try std.testing.expectEqual(@as(?Shard, null), Shard.parse(text));
}

test "every shard deals a run to the same one, and some shard takes each" {
    for ([_][]const u8{ "run relic-net-contract", "run usage", "run example" }) |name| {
        for ([_]u32{ 0, 17 }) |seed| {
            const at = shardOf(name, 3, seed);
            try std.testing.expect(at < 3);
            try std.testing.expectEqual(at, shardOf(name, 3, seed));
        }
    }
}
