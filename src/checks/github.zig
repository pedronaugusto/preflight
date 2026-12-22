//! A read of GitHub's API with the job's token. Zig 0.17's http client keeps a request's
//! `privileged_headers` and never writes them (std/http/Client.zig writes `extra_headers`
//! alone), so a token given there never reached GitHub, and attest's and runners' reads went
//! without it: at the API's limit for an address, which a hosted runner shares, and blind to
//! a private repository. The token goes as the request's authorization header, and the read
//! follows no redirect, so it never reaches a host it was not given for.
const std = @import("std");
const src = @import("source.zig");
const transfer = @import("transfer.zig");

/// The most bytes of an answer: a page of a hundred of a run's jobs is a few hundred KB.
const answer_max = 4 * 1024 * 1024;

/// `url`'s answer: GET with `token` as a bearer, asking for GitHub's JSON; `error.Timeout` once
/// it has received nothing for `quiet`.
pub fn get(c: *const src.Context, token: []const u8, url: []const u8, quiet: std.Io.Duration) !transfer.Answer {
    return transfer.fetch(c, .{
        .url = url,
        .most = answer_max,
        .redirects = .not_allowed,
        .headers = .{
            .authorization = .{ .override = try c.a.print("Bearer {s}", .{token}) },
            .user_agent = .{ .override = "preflight" },
        },
        .extra_headers = &.{.{ .name = "Accept", .value = "application/vnd.github+json" }},
    }, quiet);
}

/// Whether `artifact`, one GitHub's API lists for a repository, was uploaded by a run of that
/// repository's own code, at `commit` where one is given: its run's `head_repository_id` is the
/// `repository_id`, and its `head_sha` the commit. A run that does not say is refused.
pub fn ownRun(artifact: src.Value, commit: ?[]const u8) bool {
    const made = src.get(artifact, "workflow_run");
    const repository = src.integer(src.get(made, "repository_id")) orelse return false;
    const head = src.integer(src.get(made, "head_repository_id")) orelse return false;
    if (repository != head) return false;
    const sha = commit orelse return true;
    const at = src.get(made, "head_sha");
    return at == .string and std.mem.eql(u8, at.string, sha);
}

test "an artifact is the repository's own only where its run says its code is, at the commit asked" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { json: []const u8, own: bool, at_commit: bool };
    for ([_]Case{
        .{ .json = "{\"workflow_run\":{\"repository_id\":1,\"head_repository_id\":1,\"head_sha\":\"0f1e\"}}", .own = true, .at_commit = true },
        .{ .json = "{\"workflow_run\":{\"repository_id\":1,\"head_repository_id\":1,\"head_sha\":\"beef\"}}", .own = true, .at_commit = false },
        .{ .json = "{\"workflow_run\":{\"repository_id\":1,\"head_repository_id\":1}}", .own = true, .at_commit = false },
        .{ .json = "{\"workflow_run\":{\"repository_id\":1,\"head_repository_id\":2,\"head_sha\":\"0f1e\"}}", .own = false, .at_commit = false },
        // A run that names one repository of the two, or neither, and no run at all.
        .{ .json = "{\"workflow_run\":{\"repository_id\":1,\"head_repository_id\":null,\"head_sha\":\"0f1e\"}}", .own = false, .at_commit = false },
        .{ .json = "{\"workflow_run\":{\"head_repository_id\":1,\"head_sha\":\"0f1e\"}}", .own = false, .at_commit = false },
        .{ .json = "{\"workflow_run\":null}", .own = false, .at_commit = false },
        .{ .json = "{}", .own = false, .at_commit = false },
    }) |case| {
        const artifact = try src.parseValue(a, case.json);
        try std.testing.expectEqual(case.own, ownRun(artifact, null));
        try std.testing.expectEqual(case.at_commit, ownRun(artifact, "0f1e"));
    }
}
