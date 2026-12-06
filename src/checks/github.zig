//! A read of GitHub's API with the job's token. Zig 0.17's http client keeps a request's
//! `privileged_headers` and never writes them (std/http/Client.zig writes `extra_headers`
//! alone), so a token given there never reached GitHub, and attest's and runners' reads went
//! without it: at the API's limit for an address, which a hosted runner shares, and blind to
//! a private repository. The token goes as the request's authorization header, and the read
//! follows no redirect, so it never reaches a host it was not given for.
const std = @import("std");

/// `url`'s answer, its body written to `body`: GET with `token` as a bearer, asking for
/// GitHub's JSON.
pub fn get(a: std.mem.Allocator, client: *std.http.Client, token: []const u8, url: []const u8, body: *std.Io.Writer) !std.http.Status {
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = body,
        .redirect_behavior = .not_allowed,
        .headers = .{
            .authorization = .{ .override = try a.print("Bearer {s}", .{token}) },
            .user_agent = .{ .override = "preflight" },
        },
        .extra_headers = &.{.{ .name = "Accept", .value = "application/vnd.github+json" }},
    });
    return result.status;
}
