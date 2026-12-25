//! What is left of a hosted job's time: its deadline is `PREFLIGHT_DEADLINE`, whole seconds of the
//! real clock since the epoch. In the checks' own units; the runner and the gate read theirs with
//! std alone (`watchdog.zig`), which a file of the checks cannot import: in their tests it is the
//! runner's.
const std = @import("std");
const aegis = @import("aegis");
const budget = @import("budget.zig");

const Deadline = aegis.units.Instant(std.Io.Clock.real, .second, i64);
const Now = aegis.units.Instant(std.Io.Clock.real, .nanosecond, i96);

/// What is left until the deadline `text` holds; null where it is unset, outside a hosted job, and
/// none left once it has passed.
pub fn left(io: std.Io, text: ?[]const u8) !?budget.Span {
    const seconds = std.fmt.parseInt(i64, text orelse return null, 10) catch return error.InvalidDeadline;
    const end = Deadline.fromRaw(seconds).convert(.nanosecond, i96, .exact);
    const now = try Now.fromIoTimestamp(.now(io, .real), .exact);
    const remaining = now.saturatingDurationTo(end);
    if (remaining.compare(.fromRaw(0)) != .gt) return .fromRaw(0);
    // Longer than a span holds is the longest one.
    return budget.Span.fromIoDuration(remaining.toIoDuration(), .down) catch .fromRaw(std.math.maxInt(u64));
}

test "a job's time left is none once its deadline has passed, unbounded where none is set, and refused where it is no whole seconds" {
    const io = std.testing.io;
    try std.testing.expectEqual(@as(?budget.Span, null), try left(io, null));
    try std.testing.expectEqual(@as(?budget.Span, .fromRaw(0)), try left(io, "1"));
    try std.testing.expect((try left(io, "4102444800")).?.compare(.literal("1h")) == .gt);
    try std.testing.expectError(error.InvalidDeadline, left(io, "soon"));
}
