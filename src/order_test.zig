//! The shards' assignment, tested through the module the runner imports, so the tests run under
//! the runner they belong to.
const std = @import("std");
const order = @import("preflight_order");
const dealt = @import("dealt.zig");
const Shard = order.Shard;
const assign = order.assign;

test "a shard is i of n, one-based, and nothing else" {
    try std.testing.expectEqual(Shard{ .index = 1, .count = 5 }, try Shard.parse("2/5"));
    try std.testing.expectEqual(Shard.all, try Shard.parse(""));
    for ([_][]const u8{ "0/5", "6/5", "2", "a/b", "2/", "/5" }) |text| try std.testing.expectError(error.InvalidShard, Shard.parse(text));
}

test "a shard names the seed it is dealt by, in digits from 1, and the build helper reads each as the runner does" {
    try std.testing.expectEqual(Shard{ .index = 1, .count = 2, .seed = 17 }, try Shard.parse("2/2@17"));
    for ([_][]const u8{ "2/2@", "2/2@x", "2/2@0", "2/2@017", "2/2@+7", "2/2@1_7", "2/2@17@17", "2@17/2", "@17", "2/2@4294967296" }) |text| {
        try std.testing.expectError(error.InvalidShard, Shard.parse(text));
        try std.testing.expectEqual(null, dealt.Shard.parse(text));
    }
    for ([_][]const u8{ "1/1", "2/5", "2/2@17", "3/4@4294967295" }) |text| {
        const shard = try Shard.parse(text);
        const same = dealt.Shard.parse(text).?;
        try std.testing.expectEqual(shard, Shard{ .index = same.index, .count = same.count, .seed = same.seed });
    }
}

test "whatever the seed, every test is on one shard and in one part of it, the one the build helper deals its name to" {
    const gpa = std.testing.allocator;
    var names: [50][]const u8 = undefined;
    var buffers: [50][16]u8 = undefined;
    for (&names, &buffers, 0..) |*name, *buffer, i| name.* = try std.mem.print(buffer, "test.case {d}", .{i});
    var moved = false;
    for ([_]u32{ 0, 1, 17, 255, std.math.maxInt(u32) }) |seed| for ([_]usize{ 1, 2, 3, 4 }) |shards| {
        var seen: [names.len]u8 = @splat(0);
        for (0..shards) |index| for (0..3) |part| {
            const share = order.within(.{ .index = index, .count = shards, .seed = seed }, try Shard.init(part, 3), false).?;
            const selected = try order.assign(gpa, &names, share);
            defer gpa.free(selected);
            for (selected) |at| {
                seen[at] += 1;
                try std.testing.expectEqual(index, dealt.shardOf(names[at], shards, seed));
                moved = moved or index != dealt.shardOf(names[at], shards, 0);
            }
        };
        for (seen) |times| try std.testing.expectEqual(@as(u8, 1), times);
    };
    // The seed is what deals them.
    try std.testing.expect(moved);
}

test "every test runs on exactly one shard, by its name, whatever else the binary holds" {
    const a = std.testing.allocator;
    var names: [64][]const u8 = undefined;
    var storage: [64][16]u8 = undefined;
    for (&names, &storage, 0..) |*name, *bytes, i| name.* = try std.mem.print(bytes, "root.test.{d}", .{i});
    var seen: [64]u8 = @splat(0);
    var busy: usize = 0;
    for (0..4) |index| {
        const selected = try assign(a, &names, try Shard.init(index, 4));
        defer a.free(selected);
        if (selected.len != 0) busy += 1;
        for (selected, 0..) |test_index, n| {
            seen[test_index] += 1;
            // In index order, as the runner shuffles them after.
            if (n > 0) try std.testing.expect(selected[n - 1] < test_index);
        }
    }
    for (seen) |count| try std.testing.expectEqual(@as(u8, 1), count);
    try std.testing.expectEqual(@as(usize, 4), busy);
    // A test keeps its shard as another is added before it.
    const first = try assign(a, names[1..], try Shard.init(2, 4));
    defer a.free(first);
    const again = try assign(a, &names, try Shard.init(2, 4));
    defer a.free(again);
    try std.testing.expectEqual(first.len + @intFromBool(std.hash.Wyhash.hash(0, names[0]) % 4 == 2), again.len);
    for (first, again[again.len - first.len ..]) |x, y| try std.testing.expectEqual(x + 1, y);
}

test "shard boundaries reject a zero count and an index past it" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidShard, assign(a, &.{"one"}, .{ .index = 1, .count = 1 }));
    try std.testing.expectError(error.InvalidShard, assign(a, &.{}, .{ .index = 0, .count = 0 }));
    const empty = try assign(a, &.{}, Shard.all);
    defer a.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    const whole = try assign(a, &.{ "a", "b" }, Shard.all);
    defer a.free(whole);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, whole);
}

test "an unsharded binary runs whole on shard 1/n and not at all on the others" {
    try std.testing.expectEqual(Shard.all, order.share(try Shard.init(0, 4), true).?);
    for (1..4) |index| try std.testing.expectEqual(null, order.share(try Shard.init(index, 4), true));
    // Unsharded and unsplit, or sharded as usual, a binary runs the share its shard names.
    try std.testing.expectEqual(Shard.all, order.share(.all, true).?);
    try std.testing.expectEqual(try Shard.init(2, 4), order.share(try Shard.init(2, 4), false).?);
}

test "a job's parts run its shard's tests, each in one part, and no test of another shard" {
    const gpa = std.testing.allocator;
    var names: [200][]const u8 = undefined;
    var buffers: [200][16]u8 = undefined;
    for (&names, &buffers, 0..) |*name, *buffer, i| name.* = try std.mem.print(buffer, "test.case {d}", .{i});
    for ([_]usize{ 1, 2, 3 }) |jobs| for ([_]usize{ 1, 2, 4 }) |parts| for (0..jobs) |job| {
        const shard = try Shard.init(job, jobs);
        const whole = try order.assign(gpa, &names, shard);
        defer gpa.free(whole);
        var seen: [names.len]u8 = @splat(0);
        for (0..parts) |part| {
            const share = order.within(shard, try Shard.init(part, parts), false).?;
            const selected = try order.assign(gpa, &names, share);
            defer gpa.free(selected);
            for (selected) |index| seen[index] += 1;
        }
        for (seen, 0..) |times, index| {
            const in_shard = std.mem.findScalar(usize, whole, index) != null;
            try std.testing.expectEqual(@as(u8, if (in_shard) 1 else 0), times);
        }
    };
}

test "an unsharded binary runs whole in its first part of shard 1/n, and in no other part" {
    try std.testing.expectEqual(Shard.all, order.within(try Shard.init(0, 3), try Shard.init(0, 4), true).?);
    for (1..4) |part| try std.testing.expectEqual(null, order.within(try Shard.init(0, 3), try Shard.init(part, 4), true));
    try std.testing.expectEqual(null, order.within(try Shard.init(1, 3), try Shard.init(0, 4), true));
    // One part is the job's shard itself.
    try std.testing.expectEqual(try Shard.init(1, 3), order.within(try Shard.init(1, 3), .all, false).?);
}

test "the build helper names a run's part with the runner's own argument" {
    try std.testing.expectEqualStrings(order.part_flag, @import("chosen.zig").flag);
    try std.testing.expectEqualStrings(order.records_flag, @import("chosen.zig").records_flag);
    try std.testing.expectEqualStrings(order.repeat_flag, @import("chosen.zig").repeat_flag);
    try std.testing.expectEqualStrings(order.repeat_seconds_flag, @import("chosen.zig").repeat_seconds_flag);
    try std.testing.expectEqualStrings(@import("preflight_results").flag, @import("chosen.zig").results_flag);
    try std.testing.expectEqualStrings(@import("preflight_passed").flag, @import("chosen.zig").passed_flag);
    try std.testing.expectEqualStrings(@import("preflight_passed").unpassed_flag, @import("chosen.zig").unpassed_flag);
}

test {
    _ = @import("passed_test.zig");
    _ = @import("results_test.zig");
    _ = @import("printed_test.zig");
}
