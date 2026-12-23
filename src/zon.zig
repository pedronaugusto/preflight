//! ZON a package's files hold, as std's readers take it, and the lists a manifest pins packages in.
const std = @import("std");

/// The lists of a manifest that name what the package is developed with, which bay reads and Zig
/// does not, so a consumer never fetches a package in one: `.dev_dependencies`, the libraries its
/// tests and benchmarks compile against, and `.tools`, the programs and build helpers its
/// development build runs, each in a graph of its own.
pub const development_lists = [_][]const u8{ "dev_dependencies", "tools" };

/// Every list of a manifest that names packages: Zig's `.dependencies`, then `development_lists`.
/// What reads a manifest's pins reads these, so a list bay adds is added here alone.
pub const lists = [_][]const u8{"dependencies"} ++ development_lists;

/// Whether `list`, a field of a manifest, names packages the package is developed with.
pub fn development(list: []const u8) bool {
    for (development_lists) |each| if (std.mem.eql(u8, each, list)) return true;
    return false;
}

/// `text` as source for std's ZON readers, or null when it is not UTF-8. Zig
/// source is UTF-8, and std's literal parsing reads past a sequence cut short
/// (`'\xc3'` panics in `std.zig.parseCharLiteral`, Zig 0.17.0), so text that
/// is not is refused before std reads it.
pub fn source(a: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?[:0]const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    return try a.dupeSentinel(u8, text, 0);
}

test "the lists a package is developed with are every list but Zig's own" {
    for (lists, 0..) |list, i| try std.testing.expectEqual(i != 0, development(list));
    try std.testing.expect(!development("paths"));
}

test "text that is not UTF-8 is no source, and std's reader never sees it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(try source(arena.allocator(), ".{ .x = '\xc3' }") == null);
    try std.testing.expectEqualStrings(".{ .x = 'é' }", (try source(arena.allocator(), ".{ .x = 'é' }")).?);
}
