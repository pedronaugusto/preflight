//! The plain graph's fetch (`plain.zig`) of a pin the global cache lacks: one that cannot be
//! fetched ends the walk named, with what `zig fetch` said.
const std = @import("std");
const test_options = @import("test_options");
const plain = @import("../plain.zig");

test "a pin no fetch reaches ends the walk naming its url, how zig fetch ended and what it said" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const url = "file:///nonexistent/preflight-fetch-test/unreachable.tar.gz";
    const root = ".{ .name = .bay, .dependencies = .{ .gone = .{ .url = \"" ++ url ++ "\", .hash = \"gone-0.1.0-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\" } } }";
    const found = try plain.conflicts(a, std.testing.io, root, "bay", .{ .global = .of(tmp.dir), .zig = test_options.zig });
    const failure = found.fetch_failed;
    try std.testing.expectEqualStrings(url, failure.url);
    try std.testing.expect(failure.term == .exited and failure.term.exited != 0);
    try std.testing.expect(std.mem.trim(u8, failure.stderr, " \n").len != 0);
    var text: std.Io.Writer.Allocating = .init(a);
    try plain.describeFetch(&text.writer, failure);
    try std.testing.expect(std.mem.startsWith(u8, text.written(), "zig fetch " ++ url ++ " exited "));
    try std.testing.expect(std.mem.find(u8, text.written(), failure.stderr[0..@min(failure.stderr.len, 20)]) != null);
}

test "a fetch from a server that takes the connection and never answers is ended at its stall bound, named with its url" {
    const builtin = @import("builtin");
    // The bound's watchdog reads the tree's CPU time, which it reads on Linux and macOS.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Listening is all it does: the system completes the connection, the request is read by no
    // one, and no byte is ever answered, as a download GitHub stops answering.
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try a.print("http://127.0.0.1:{d}/stalled.tar.gz", .{server.socket.address.getPort()});
    const root = try a.print(".{{ .name = .bay, .dependencies = .{{ .stalled = .{{ .url = \"{s}\", .hash = \"stalled-0.1.0-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\" }} }} }}", .{url});
    const bound = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.bound, a);
    // The server is this machine's: a proxy the caller sets (Zig's fetch reads no `no_proxy`)
    // would answer the fetch itself, and no stall would be seen.
    var environ = try std.testing.environ.createMap(a);
    for ([_][]const u8{ "http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" }) |name| _ = environ.swapRemove(name);
    const found = try plain.conflicts(a, io, root, "bay", .{ .global = .of(tmp.dir), .zig = test_options.zig, .bound = bound, .stall = .literal("2s"), .environ = &environ });
    const failure = found.fetch_failed;
    try std.testing.expectEqualStrings(url, failure.url);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, failure.term);
    var text: std.Io.Writer.Allocating = .init(a);
    try plain.describeFetch(&text.writer, failure);
    try std.testing.expect(std.mem.startsWith(u8, text.written(), try a.print("zig fetch {s} exited 1:", .{url})));
    try std.testing.expect(std.mem.find(u8, text.written(), "`check-consumer's fetch` made no progress for 2s") != null);
    try std.testing.expect(std.mem.find(u8, text.written(), try a.print("it runs {s} fetch {s}", .{ test_options.zig, url })) != null);
}
