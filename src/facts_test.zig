const std = @import("std");
const strand = @import("strand");
const builtin = @import("builtin");
const C = std.Build.Configuration;
const configuration = @import("gantry").zig_build;
const facts = @import("facts.zig");
const src = @import("checks/source.zig");
const test_options = @import("test_options");

pub fn seed(a: std.mem.Allocator) ![]const u8 {
    var wip: C.Wip = .init(a);
    defer wip.deinit();
    const name = try wip.addString("test");
    const deps = try wip.addExtra(C.Deps, .{ .steps = .{ .slice = &.{} } });
    const extended = try wip.addExtraErased(C.Step.TopLevel, .{ .description = name });
    try wip.steps.append(a, .{ .name = name, .owner = .root, .deps = deps, .max_rss = .none, .extended = @fromBackingInt(extended) });
    var writer: std.Io.Writer.Allocating = .init(a);
    defer writer.deinit();
    wip.write(&writer.writer, .{ .default_step = @fromBackingInt(0), .generated_files_len = 0, .poisoned = false }) catch return error.OutOfMemory;
    return a.dupe(u8, writer.written());
}

/// A configuration of `count` steps whose dependency lists lie over each other: each begins one
/// word after the one before it and ends where that one does, so what is read grows with the
/// square of what is held.
pub fn overlaid(a: std.mem.Allocator, count: u32) ![]const u8 {
    var wip: C.Wip = .init(a);
    defer wip.deinit();
    const name = try wip.addString("step");
    const extended = try wip.addExtraErased(C.Step.TopLevel, .{ .description = name });
    const lists: u32 = @intCast(wip.extra.items.len);
    for (0..count) |at| {
        // The length of its own list, and a dependency on the step of that number in those before.
        try wip.extra.append(a, @intCast(count - 1 - at));
        try wip.steps.append(a, .{ .name = name, .owner = .root, .deps = @fromBackingInt(@intCast(lists + at)), .max_rss = .none, .extended = @fromBackingInt(extended) });
    }
    var writer: std.Io.Writer.Allocating = .init(a);
    defer writer.deinit();
    wip.write(&writer.writer, .{ .default_step = @fromBackingInt(0), .generated_files_len = 0, .poisoned = false }) catch return error.OutOfMemory;
    return a.dupe(u8, writer.written());
}

test "the exported facts name the Zig that produced them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loaded = try configuration.load(a, try seed(a), .{});
    var out: std.Io.Writer.Allocating = .init(a);
    try facts.write(a, .{ .config = loaded, .path = "path" }, &out.writer);
    const parsed = try strand.json.parseLeaky(struct { protocol: u32, zig: []const u8 }, a, out.written(), .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(u32, 1), parsed.protocol);
    try std.testing.expectEqualStrings(builtin.zig_version_string, parsed.zig);
}

test "a bay that cannot locate the development build fails the read by name, with what it said" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    var held: std.Io.Writer.Allocating = .init(a);
    const c: src.Context = .{ .a = a, .io = std.testing.io, .environ_map = &env, .held = &held };
    const bay = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, test_options.fake_bay, a);
    try std.testing.expectError(error.BayLocateFailed, facts.developmentRoot(c, bay));
    try std.testing.expect(std.mem.find(u8, held.written(), "bay: no command or step named locate") != null);
    try std.testing.expect(std.mem.find(u8, held.written(), "a bay with `locate`") != null);
    // A bay that has it names the root.
    try env.put("FAKE_BAY_ROOT", "/root/of/the/development/build");
    try std.testing.expectEqualStrings("/root/of/the/development/build", try facts.developmentRoot(c, bay));
}
