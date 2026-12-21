//! A tag requires a commit that passed the release and the nightly tiers: `bay release` asks this
//! before it tags.
const std = @import("std");
const src = @import("source.zig");
const github = @import("github.zig");

/// The tiers whose successful runs, each with its proof artifact, stand together for a commit a
/// tag may name: the release tier and the heavy legs.
const proof_tiers = [_][]const u8{ "release", "nightly" };

/// Whether `artifact` is `tier`'s proof for commit `sha`: `preflight-<tier>-<sha>`.
fn proves(artifact: []const u8, tier: []const u8, sha: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, artifact, "preflight-") orelse return false;
    const named = std.mem.cutSuffix(u8, rest, sha) orelse return false;
    return named.len == tier.len + 1 and std.mem.startsWith(u8, named, tier) and named[tier.len] == '-';
}

/// The run whose artifact in GitHub's answer `found` is `tier`'s proof for `sha`: kept, made by a
/// run of the repository's own code at that commit (`github.ownRun`), and not by the run
/// `current`; null where none is.
fn provingRun(found: src.Value, tier: []const u8, sha: []const u8, current: ?i64) !?i64 {
    for (try src.items(src.get(found, "artifacts"))) |artifact| {
        const expired = src.get(artifact, "expired");
        if (expired == .boolean and expired.boolean) continue;
        const run_id = src.integer(src.get(src.get(artifact, "workflow_run"), "id")) orelse continue;
        if (current != null and run_id == current.?) continue;
        if (!proves(try src.string(src.get(artifact, "name"), ""), tier, sha)) continue;
        if (!github.ownRun(artifact, sha)) continue;
        return run_id;
    }
    return null;
}

pub fn run(c: src.Context, env: *const std.process.Environ.Map) !void {
    const repo = env.get("GITHUB_REPOSITORY") orelse return error.MissingRepository;
    const sha = env.get("GITHUB_SHA") orelse return error.MissingCommit;
    const token = env.get("GITHUB_TOKEN") orelse return error.MissingToken;
    // Inside a run, that run's own artifact is no proof; at a tag there is no run.
    const current: ?i64 = if (env.get("GITHUB_RUN_ID")) |id| std.fmt.parseInt(i64, id, 10) catch return error.MissingRun else null;
    var client: std.http.Client = .{ .allocator = c.a, .io = c.io };
    defer client.deinit();
    // The proof is named for the commit a tier tested, in whichever workflow file
    // the caller lives: one query per tier, by name.
    var missing: std.ArrayList([]const u8) = .empty;
    for (proof_tiers) |tier| {
        const name = try c.a.print("preflight-{s}-{s}", .{ tier, sha });
        const found = try get(c, &client, token, try c.a.print("https://api.github.com/repos/{s}/actions/artifacts?name={s}&per_page=100", .{ repo, name }));
        if (try provingRun(found, tier, sha, current)) |run_id| {
            c.report("{s} passed for {s}: run {d}\n", .{ name, sha, run_id });
        } else try missing.append(c.a, tier);
    }
    if (missing.items.len == 0) return;
    c.report("No successful {s} run recorded for exact commit {s}; dispatch it for this commit, and tag once the release and nightly runs are green.\n", .{ try std.mem.join(c.a, " or ", missing.items), sha });
    return error.NoSuccessfulReleaseRun;
}

fn get(c: src.Context, client: *std.http.Client, token: []const u8, url: []const u8) !src.Value {
    var output: std.Io.Writer.Allocating = .init(c.a);
    defer output.deinit();
    if (try github.get(c.a, client, token, url, &output.writer) != .ok) return error.GithubRequestFailed;
    return try src.parseValue(c.a, output.written());
}

test "a tag requires the release and nightly tiers' proofs, each named for its exact commit" {
    try std.testing.expect(proves("preflight-release-0f1e", "release", "0f1e"));
    try std.testing.expect(proves("preflight-nightly-0f1e", "nightly", "0f1e"));
    try std.testing.expect(!proves("preflight-nightly-0f1e", "release", "0f1e"));
    try std.testing.expect(!proves("preflight-ci-0f1e", "release", "0f1e"));
    try std.testing.expect(!proves("preflight-full-0f1e", "release", "0f1e"));
    try std.testing.expect(!proves("preflight-release-0f1e", "release", "other"));
    try std.testing.expect(!proves("preflight-release0f1e", "release", "0f1e"));
    try std.testing.expect(!proves("records-release-0f1e", "release", "0f1e"));
}

test "a tier's proof is a run of the repository's own code at the commit asked" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const foreign = "{\"name\":\"preflight-release-0f1e\",\"expired\":false,\"workflow_run\":{\"id\":9,\"repository_id\":1,\"head_repository_id\":2,\"head_sha\":\"0f1e\"}}";
    const elsewhere = "{\"name\":\"preflight-release-0f1e\",\"expired\":false,\"workflow_run\":{\"id\":8,\"repository_id\":1,\"head_repository_id\":1,\"head_sha\":\"beef\"}}";
    const own = "{\"name\":\"preflight-release-0f1e\",\"expired\":false,\"workflow_run\":{\"id\":7,\"repository_id\":1,\"head_repository_id\":1,\"head_sha\":\"0f1e\"}}";
    const both = try src.parseValue(a, "{\"artifacts\":[" ++ foreign ++ "," ++ elsewhere ++ "," ++ own ++ "]}");
    try std.testing.expectEqual(@as(?i64, 7), try provingRun(both, "release", "0f1e", null));
    try std.testing.expectEqual(@as(?i64, null), try provingRun(both, "nightly", "0f1e", null));
    // The run that asks is no proof of itself.
    try std.testing.expectEqual(@as(?i64, null), try provingRun(both, "release", "0f1e", 7));
    const foreign_alone = try src.parseValue(a, "{\"artifacts\":[" ++ foreign ++ "," ++ elsewhere ++ "]}");
    try std.testing.expectEqual(@as(?i64, null), try provingRun(foreign_alone, "release", "0f1e", null));
}
