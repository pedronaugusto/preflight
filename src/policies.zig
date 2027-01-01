//! The policy a project holds itself to, which it opts into with `"policy": "strict"` in
//! `ci/preflight.json`. Under it glint's profile `strict` is a floor no rule goes below, and
//! beside it stand the hardened profile on shakedown's quarantine, a fuzz target for every
//! parser, ReleaseSafe releases, bay's CHANGELOG and shakedown's benchmark comparison. It is
//! for any project. Without it preflight adapts to what the project has.
const std = @import("std");

pub const Policy = enum { adapt, strict };

/// The key of `ci/preflight.json` that names the policy.
pub const key = "policy";

/// The refusal of a value that names no policy, for the command to report.
pub const refusal = "policy: the one policy is \"strict\" (`\"policy\": \"strict\"` in ci/preflight.json); without the key preflight adapts to the project";

/// The policy `value` names: none when it is absent, else `strict`. Anything else is
/// refused, so a misspelt policy can't quietly hold a project to none. `value` is std's JSON
/// value where the build runner reads the configuration, which builds every package and keeps
/// std, and strand's where preflight's programs read it.
pub fn of(value: anytype) error{UnknownPolicy}!Policy {
    if (value == .string) return if (std.mem.eql(u8, value.string, "strict")) .strict else error.UnknownPolicy;
    const absent = switch (@TypeOf(value)) {
        std.json.Value => value == .null,
        else => value == .null_value,
    };
    return if (absent) .adapt else error.UnknownPolicy;
}

test "no policy adapts, `strict` is the strict one, and anything else is refused" {
    try std.testing.expectEqual(Policy.adapt, try of(@as(std.json.Value, .null)));
    try std.testing.expectEqual(Policy.strict, try of(@as(std.json.Value, .{ .string = "strict" })));
    try std.testing.expectError(error.UnknownPolicy, of(@as(std.json.Value, .{ .string = "strcit" })));
    try std.testing.expectError(error.UnknownPolicy, of(@as(std.json.Value, .{ .bool = true })));
    // Read by preflight's programs, with strand's value: the same.
    const strand_value = @import("strand").json.Value;
    try std.testing.expectEqual(Policy.adapt, try of(@as(strand_value, .null_value)));
    try std.testing.expectEqual(Policy.strict, try of(@as(strand_value, .{ .string = "strict" })));
    try std.testing.expectError(error.UnknownPolicy, of(@as(strand_value, .{ .boolean = true })));
}
