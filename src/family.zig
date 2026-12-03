//! The family's policy, which a project opts into with `"policy": "family"` in
//! `ci/preflight.json`. Under it preflight holds the project to the family's bar: the
//! hardened profile on shakedown's quarantine, rules only raised, ReleaseSafe releases,
//! bay's CHANGELOG and shakedown's benchmark comparison. Without it preflight adapts to
//! what the project has, as a stranger's tool does.
const std = @import("std");

pub const Policy = enum { adapt, family };

/// The key of `ci/preflight.json` that names the policy.
pub const key = "policy";

/// The refusal of a value that names no policy, for the command to report.
pub const refusal = "policy: the one policy is \"family\" (`\"policy\": \"family\"` in ci/preflight.json); without the key preflight adapts to the project";

/// The policy `value` names: none when it is absent, else `family`. Anything else is
/// refused, so a misspelt policy can't quietly hold a project to none. `value` is std's JSON
/// value where the build runner reads the configuration, which builds every package and keeps
/// std, and strand's where preflight's programs read it.
pub fn of(value: anytype) error{UnknownPolicy}!Policy {
    if (value == .string) return if (std.mem.eql(u8, value.string, "family")) .family else error.UnknownPolicy;
    const absent = switch (@TypeOf(value)) {
        std.json.Value => value == .null,
        else => value == .null_value,
    };
    return if (absent) .adapt else error.UnknownPolicy;
}

test "no policy adapts, `family` is the family's, and anything else is refused" {
    try std.testing.expectEqual(Policy.adapt, try of(@as(std.json.Value, .null)));
    try std.testing.expectEqual(Policy.family, try of(@as(std.json.Value, .{ .string = "family" })));
    try std.testing.expectError(error.UnknownPolicy, of(@as(std.json.Value, .{ .string = "famliy" })));
    try std.testing.expectError(error.UnknownPolicy, of(@as(std.json.Value, .{ .bool = true })));
    // Read by preflight's programs, with strand's value: the same.
    const strand_value = @import("strand").json.Value;
    try std.testing.expectEqual(Policy.adapt, try of(@as(strand_value, .null_value)));
    try std.testing.expectEqual(Policy.family, try of(@as(strand_value, .{ .string = "family" })));
    try std.testing.expectError(error.UnknownPolicy, of(@as(strand_value, .{ .boolean = true })));
}
