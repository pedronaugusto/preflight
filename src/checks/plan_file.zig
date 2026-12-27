//! `ci/plan.json`: the jobs the package's hosted workflow runs, for a reader that is no
//! workflow's: what each tier runs, what of it is the same work in another tier, how many
//! runners it asks for at once, and the artifact that says a commit's run was green.
//! `generate` writes it with the caller, from the one plan (`matrix.plan`), and the lint and the
//! gate hold it to that plan. docs/plan.md describes it for readers; bay reads it at a commit
//! to know which runs prove a release.
const std = @import("std");
const strand = @import("strand");
const src = @import("source.zig");
const matrix = @import("matrix.zig");

/// The file, from the directory of the package it is of.
pub const path = "ci/plan.json";

/// Raised when a field is taken away or means something else; a field added keeps it.
pub const schema_version = 1;

/// The artifact a green run leaves (zig.yml's `proof` job), by its two fields.
pub const proof = "preflight-{tier}-{commit}";

/// The tiers whose green run proves something of a commit, in the order the file lists them. A
/// dispatched fuzz run is none: it leaves no proof.
const tiers = [_]matrix.Tier{ .ci, .release, .nightly };

pub const File = struct {
    schema_version: u32 = schema_version,
    /// The workflow's file, in `.github/workflows`.
    workflow: []const u8,
    proof: []const u8 = proof,
    tiers: []const Tier,

    pub const Tier = struct {
        name: []const u8,
        /// Whether the workflow runs the tier when dispatched with its name as the input `tier`.
        dispatch: bool = true,
        at_once: AtOnce,
        jobs: []const Job,
    };

    /// The most runners a run of the tier holds at once, on every system and on macOS.
    pub const AtOnce = struct { jobs: usize, macos: usize };

    pub const Job = struct {
        name: []const u8,
        os: []const u8,
        /// What the job does (`work`).
        work: []const u8,
    };
};

/// The plan of `inputs`, whose caller is the workflow named `workflow`, as the file holds it.
pub fn render(a: std.mem.Allocator, inputs: matrix.Inputs, workflow: []const u8) ![]const u8 {
    var planned: [tiers.len]File.Tier = undefined;
    for (tiers, &planned) |tier, *out| {
        const jobs = try matrix.plan(a, inputs, tier);
        const parts = try matrix.split(a, tier, jobs);
        var listed: std.ArrayList(File.Job) = .empty;
        inline for (@typeInfo(matrix.Split).@"struct".field_names) |kind| for (@field(parts, kind)) |job| {
            try listed.append(a, .{ .name = job.name, .os = job.label(), .work = try work(a, if (matrix.gateCheck(job)) "gate" else kind, job) });
        };
        out.* = .{
            .name = @tagName(tier),
            .at_once = .{ .jobs = matrix.heldAtOnce(tier, jobs, null), .macos = matrix.heldAtOnce(tier, jobs, .macos) },
            .jobs = listed.items,
        };
    }
    const file: File = .{ .workflow = workflow, .tiers = &planned };
    return std.mem.concat(a, u8, &.{ try src.writeJson(a, file, .{ .whitespace = .indent_2 }), "\n" });
}

/// What says how a job is shown or bounded, and nothing of what it does.
const unworked = [_][]const u8{ "name", "job_timeout", "cache_key" };

/// The SHA-256, in hex, of what `job` of the matrix `kind` (`matrix.Split`'s; a check of the
/// gate's is `gate` wherever it waits, as it does the same in each) does: the kind, a space, and its entry in the caller's matrix less `unworked` and the name of each step folded
/// into it, as canonical JSON (RFC 8785).
/// Two jobs of one `work` run the same step with the same arguments on the same machine, in
/// whichever tier, so one green is the other's.
fn work(a: std.mem.Allocator, kind: []const u8, job: matrix.Job) ![]const u8 {
    var entry = try src.parseValue(a, try src.writeJson(a, try matrix.matrixEntry(a, job), matrix.job_json));
    for (unworked) |name| entry = try src.without(a, entry, name);
    const folded = src.get(entry, "then");
    if (folded == .array) {
        const steps = try a.alloc(src.Value, folded.array.len);
        for (steps, folded.array) |*step, given| step.* = try src.without(a, given, "name");
        entry = try src.with(a, entry, "then", .{ .array = steps });
    }
    var text: std.Io.Writer.Allocating = .init(a);
    try text.writer.print("{s} ", .{kind});
    try strand.json.jcs.write(a, &text.writer, entry, .{});
    var hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text.written(), &hash, .{});
    return a.print("{x}", .{&hash});
}

test "a job's work is what it does: its name, its minutes and its cache's key change none of it, and its arguments, its machine and its matrix each do" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const job: matrix.Job = .{ .os = "ubuntu-latest", .name = "test", .args = "-Doptimize=debug", .zig = "0.17.1", .cache_key = "a", .compile_key = "b" };
    const same = try work(a, "gate", job);
    try std.testing.expectEqual(64, same.len);
    var shown = job;
    shown.name = "test (ubuntu-latest, Debug)";
    shown.job_timeout = 20;
    shown.cache_key = "c";
    try std.testing.expectEqualStrings(same, try work(a, "gate", shown));
    // The leg it is sized by is the plan's, and no part of the entry.
    shown.leg = "ReleaseSafe";
    try std.testing.expectEqualStrings(same, try work(a, "gate", shown));
    // A folded step's name is how it is shown, too, and the step what it does.
    var links = job;
    links.then = &.{.{ .directory = "", .step = "ci-link", .name = "link x86_64-linux-musl" }};
    var unnamed = job;
    unnamed.then = &.{.{ .directory = "", .step = "ci-link" }};
    try std.testing.expectEqualStrings(try work(a, "gate", unnamed), try work(a, "gate", links));
    try std.testing.expect(!std.mem.eql(u8, same, try work(a, "gate", links)));
    var released = job;
    released.args = "-Doptimize=safe";
    try std.testing.expect(!std.mem.eql(u8, same, try work(a, "gate", released)));
    var elsewhere = job;
    elsewhere.os = "macos-latest";
    try std.testing.expect(!std.mem.eql(u8, same, try work(a, "gate", elsewhere)));
    try std.testing.expect(!std.mem.eql(u8, same, try work(a, "compiled", job)));
    // A check does the same beside the compiles, in the tiers that have it there, as in the gate.
    const listed = try strand.json.parseLeaky(File, a, try render(a, try matrix.parseJson(a, "{\"sdk_targets\":[],\"compile_timeout_minutes\":19,\"options_seconds\":{\"x=true\":60}}"), "ci.yml"), .{});
    var options: [2][]const u8 = undefined;
    for (&options, listed.tiers[0..2]) |*out, tier| out.* = for (tier.jobs) |each| {
        if (std.mem.eql(u8, each.name, "options")) break each.work;
    } else return error.TestExpectedOptions;
    try std.testing.expectEqualStrings(options[0], options[1]);
}

test "the file lists each tier's jobs with what the tier holds at once, the more of a suite's compiles and its jobs beside the gate's" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try matrix.parseJson(a, "{\"targets\":[\"x86_64-linux-gnu\"],\"sdk_targets\":[],\"compile_timeout_minutes\":19}");
    const text = try render(a, inputs, "ci-pkg.yml");
    try std.testing.expect(std.mem.startsWith(u8, text, "{\n  \"schema_version\": 1,\n  \"workflow\": \"ci-pkg.yml\",\n  \"proof\": \"preflight-{tier}-{commit}\",\n  \"tiers\": [\n    {\n      \"name\": \"ci\",\n      \"dispatch\": true,\n      \"at_once\": {\n"));
    try std.testing.expect(std.mem.endsWith(u8, text, "\n}\n"));
    const file = try strand.json.parseLeaky(File, a, text, .{});
    try std.testing.expectEqual(tiers.len, file.tiers.len);
    for (tiers, file.tiers) |tier, listed| {
        const jobs = try matrix.plan(a, inputs, tier);
        const parts = try matrix.split(a, tier, jobs);
        try std.testing.expect(parts.compile.len != 0);
        try std.testing.expectEqualStrings(@tagName(tier), listed.name);
        try std.testing.expectEqual(jobs.len, listed.jobs.len);
        try std.testing.expectEqual(parts.gate.len + @max(parts.compile.len, parts.compiled.len), listed.at_once.jobs);
        try std.testing.expect(listed.at_once.macos < listed.at_once.jobs);
        // In the order of the caller's matrices: the gate's, where the tier leaves it any, the
        // compiles, what follows them.
        try std.testing.expectEqual(tier == .ci, parts.gate.len != 0);
        if (parts.gate.len != 0) try std.testing.expectEqualStrings(parts.gate[0].name, listed.jobs[0].name);
        try std.testing.expectEqualStrings(parts.compile[0].name, listed.jobs[parts.gate.len].name);
        try std.testing.expectEqualStrings(parts.compiled[0].name, listed.jobs[parts.gate.len + parts.compile.len].name);
    }
}

test "the release tier's jobs a ci run already did are told by their work, and its source checks at the release bar are its own" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try strand.json.parseLeaky(File, a, try render(a, try matrix.parseJson(a, "{}"), "ci.yml"), .{});
    const ci = file.tiers[0].jobs;
    var shared: usize = 0;
    var lint: usize = 0;
    for (file.tiers[1].jobs) |job| {
        const again = for (ci) |other| {
            if (std.mem.eql(u8, other.work, job.work)) break true;
        } else false;
        if (std.mem.eql(u8, job.name, "test (ubuntu-latest, Debug)")) {
            shared += 1;
            try std.testing.expect(again);
        }
        if (std.mem.eql(u8, job.name, "source checks")) {
            lint += 1;
            try std.testing.expect(!again);
        }
    }
    try std.testing.expectEqual(1, shared);
    try std.testing.expectEqual(1, lint);
}
