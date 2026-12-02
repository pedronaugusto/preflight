//! A gzip file decoded whole into memory, every member: the machines' kernels, initramfs and
//! modules, and FreeBSD's image layers, through warp's inflate, the family's codec.
const std = @import("std");
const warp = @import("warp");

/// The decoded bytes of `compressed`, at most `limit` of them.
pub fn decompress(gpa: std.mem.Allocator, compressed: []const u8, limit: std.Io.Limit) ![]u8 {
    var input: std.Io.Reader = .fixed(compressed);
    const options: warp.Inflate.Options = .{ .accept = .gzip };
    var buffer: [(1 << 15) + 4096]u8 = undefined;
    var reader: warp.Inflate.Reader = try .init(&input, &buffer, options);
    return reader.interface.allocRemaining(gpa, limit) catch |err| switch (err) {
        // The stream's own error says why, where it was the stream's.
        error.ReadFailed => return reader.err() orelse err,
        else => return err,
    };
}

test "a gzip file decodes whole, its members one after another, and past the limit is refused" {
    const gpa = std.testing.allocator;
    var repeated: std.ArrayList(u8) = .empty;
    defer repeated.deinit(gpa);
    for (0..64) |_| try repeated.appendSlice(gpa, "a machine's kernel, its modules and its layers, ");
    const text = repeated.items;
    var compressor: warp.Compressor = try .init(gpa, .{});
    defer compressor.deinit();
    const once = try gpa.alloc(u8, warp.Compressor.bound(text.len, .{ .container = .gzip }));
    defer gpa.free(once);
    const n = try compressor.compress(text, once, .{ .container = .gzip });
    const twice = try std.mem.concat(gpa, u8, &.{ once[0..n], once[0..n] });
    defer gpa.free(twice);
    const back = try decompress(gpa, twice, .limited(2 * text.len));
    defer gpa.free(back);
    try std.testing.expectEqualStrings(text, back[0..text.len]);
    try std.testing.expectEqualStrings(text, back[text.len..]);
    try std.testing.expectError(error.StreamTooLong, decompress(gpa, twice, .limited(text.len)));
    try std.testing.expectError(error.InvalidStream, decompress(gpa, "not gzip", .unlimited));
}
