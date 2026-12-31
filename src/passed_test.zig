//! The runner's file of what has passed, by the module name the gate gives every test, whose file
//! it is.
const std = @import("std");
const passed = @import("preflight_passed");
const Kept = passed.Kept;

const Clone = struct {
    tmp: std.testing.TmpDir,
    path: []const u8,

    fn init(a: std.mem.Allocator) !Clone {
        const tmp = std.testing.tmpDir(.{});
        return .{ .tmp = tmp, .path = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(std.testing.io, ".", a), "records", "tests.passed" }) };
    }

    fn run(clone: Clone, by: []const u8) !Kept {
        return .open(std.testing.io, clone.path, by);
    }

    /// What has passed, as the next run reads it, its names in order.
    fn expect(clone: Clone, a: std.mem.Allocator, wanted: []const u8) !void {
        const kept = try clone.run("reader");
        defer kept.close(std.testing.io);
        const done = try kept.done(std.testing.io, a);
        var names: std.ArrayList([]const u8) = .empty;
        var each = done.iterator();
        while (each.next()) |entry| try names.append(a, try a.print("{s} {t}", .{ entry.key_ptr.*, entry.value_ptr.* }));
        std.mem.sort([]const u8, names.items, {}, struct {
            fn before(_: void, left: []const u8, right: []const u8) bool {
                return std.mem.lessThan(u8, left, right);
            }
        }.before);
        try std.testing.expectEqualStrings(wanted, try std.mem.join(a, ", ", names.items));
    }
};

test "a test has passed where the last run to start it passed it, and a whole run begins with none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var clone: Clone = try .init(a);
    defer clone.tmp.cleanup();
    try clone.expect(a, "");
    const whole = try clone.run("whole");
    defer whole.close(io);
    try whole.begin(io);
    for ([_][]const u8{ "one", "two", "a \"name\"\nof two lines" }) |name| {
        try whole.say(io, .started, name);
        try whole.say(io, .passed, name);
    }
    try whole.say(io, .started, "elsewhere");
    try whole.say(io, .skipped, "elsewhere");
    try whole.say(io, .started, "fails");
    try clone.expect(a, "a \"name\"\nof two lines passed, elsewhere skipped, one passed, two passed");
    // A later run fails one, and crashes in another: neither has passed any more.
    const filtered = try clone.run("filtered");
    defer filtered.close(io);
    try filtered.say(io, .started, "one");
    try filtered.say(io, .started, "elsewhere");
    try clone.expect(a, "a \"name\"\nof two lines passed, two passed");
    try filtered.say(io, .passed, "one");
    try clone.expect(a, "a \"name\"\nof two lines passed, one passed, two passed");
    try whole.begin(io);
    try clone.expect(a, "");
}

test "of two runs at once the one that started a test last decides for it, whichever ends first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var clone: Clone = try .init(a);
    defer clone.tmp.cleanup();
    const earlier = try clone.run("earlier");
    defer earlier.close(io);
    const later = try clone.run("later");
    defer later.close(io);
    // The later one fails it, and the earlier one's pass comes after.
    try earlier.say(io, .started, "shared");
    try later.say(io, .started, "shared");
    try earlier.say(io, .passed, "shared");
    try clone.expect(a, "");
    // A whole run that begins the file anew beside another drops what it had said.
    try earlier.say(io, .started, "shared");
    try later.begin(io);
    try earlier.say(io, .passed, "shared");
    try clone.expect(a, "");
}

test "a line cut short spoils no other, and a process that ends badly after its tests leaves none passed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var clone: Clone = try .init(a);
    defer clone.tmp.cleanup();
    const run = try clone.run("run");
    defer run.close(io);
    try run.say(io, .started, "one");
    try run.say(io, .passed, "one");
    try run.file.writePositionalAll(io, "\n{\"by\":\"run\",\"word\":\"pas", try run.file.length(io));
    try run.say(io, .started, "two");
    try run.say(io, .passed, "two");
    try clone.expect(a, "one passed, two passed");
    // One that crashed in a test loses that test alone.
    try run.say(io, .started, "crashes");
    try run.spoil(io);
    try clone.expect(a, "one passed, two passed");
    try run.say(io, .ending, "");
    const other = try clone.run("other");
    defer other.close(io);
    try other.spoil(io);
    try clone.expect(a, "one passed, two passed");
    try run.spoil(io);
    try clone.expect(a, "");
}
