//! The plan file this repository holds, `ci/plan.json`, is the plan of the sample its own gate
//! runs: the example of the format docs/plan.md describes, which a reader of it tests against.
const std = @import("std");
const plan_file = @import("plan_file.zig");
const own = @import("workflow_test.zig");

test "the plan of the sample is ci/plan.json" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs, _ = try own.ownInputs(a);
    try std.testing.expectEqualStrings(try own.read(a, plan_file.path), try plan_file.render(a, inputs, "ci.yml"));
}
