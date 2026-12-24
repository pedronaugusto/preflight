//! One read over HTTP, held to a bound of its own in time and in size: Zig's client bounds
//! neither a connection nor a read, so one accepted and never answered waits for ever, and one
//! that never completes the system's connect timeout. What a check asks of a server (a release's
//! bytes, a listing of GitHub's API) goes through here.
const std = @import("std");
const aegis = @import("aegis");
const src = @import("source.zig");
const tries = @import("../held/tries.zig");

/// What is asked: a GET of `url`.
pub const Request = struct {
    url: []const u8,
    /// The most bytes the answer's body may hold; a longer one is `error.StreamTooLong`.
    most: usize,
    headers: std.http.Client.Request.Headers = .{},
    extra_headers: []const std.http.Header = &.{},
    redirects: std.http.Client.Request.RedirectBehavior = .init(3),
};

/// What the server said, its body whole, the context's allocator's.
pub const Answer = struct {
    status: std.http.Status,
    body: []const u8,
    /// How long the server asked to be left alone (`Retry-After`), where it said so in seconds.
    retry_after: ?std.Io.Duration = null,
};

/// What came of `fetchBody`: the body; `missing`, the server holding no such file (404), which no
/// retry changes; or what the last try said.
pub const Body = union(enum) { body: []const u8, missing, failed: []const u8 };

/// `url`'s whole body, of at most `most` bytes. A transfer that fails, a body cut short among
/// them, is tried again while `waits` has a wait, a server that refuses waited out as long as it
/// asks. Each retry is said, `lead` before it.
pub fn fetchBody(c: *src.Context, lead: []const u8, url: []const u8, most: usize, waits: *tries.Tries) !Body {
    while (true) {
        var failure: tries.Failure = .other;
        const said = failed: {
            const answer = fetch(c, .{ .url = url, .most = most }, quiet_limit) catch |err| {
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ConnectionRefused, error.ConnectionResetByPeer, error.HttpConnectionClosing, error.UnknownHostName, error.NameServerFailure => failure = .{ .refused = null },
                    else => {},
                }
                break :failed try c.a.print("{t}", .{err});
            };
            switch (answer.status) {
                .ok => return .{ .body = answer.body },
                .not_found => return .missing,
                else => {},
            }
            const status = @backingInt(answer.status);
            if (tries.refuses(status) or answer.retry_after != null) failure = .{ .refused = answer.retry_after };
            break :failed try c.a.print("answered {d}", .{status});
        };
        const wait = waits.next(failure) orelse return .{ .failed = said };
        c.report("{s}: {s} failed ({s}); try {d} in {f}\n", .{ lead, url, said, waits.failed() + 1, wait });
        try std.Io.sleep(c.io, wait, .awake);
    }
}

/// How long a read may receive nothing, its connection and its answer's head included, before
/// the try is ended. A transfer that moves is never ended: PortableGit is 60 MB.
pub const quiet_limit = aegis.units.Duration(.second, u32).literal("30s").toIoDuration();

/// What a read has received so far, which its watcher reads (`watchQuiet`).
const Received = aegis.units.Count(enum { bytes }, u64);

/// The answer to `request`, whole; `error.Timeout` once it has received nothing for `quiet`.
pub fn fetch(c: *const src.Context, request: Request, quiet: std.Io.Duration) anyerror!Answer {
    var received_so_far: aegis.Atomic(Received) = .init(.fromRaw(0));
    const Raced = union(enum) { fetched: anyerror!Answer, quiet: std.Io.Cancelable!void };
    var results: [2]Raced = undefined;
    var race: std.Io.Select(Raced) = .init(c.io, &results);
    defer race.cancelDiscard();
    race.concurrent(.fetched, read, .{ c, request, &received_so_far }) catch |err| switch (err) {
        // A run with no second unit of concurrency reads unwatched.
        error.ConcurrencyUnavailable => return read(c, request, null),
    };
    // Its own unit, never run in this one: inline, it would hold a read that ended for a quiet.
    race.concurrent(.quiet, watchQuiet, .{ c.io, &received_so_far, quiet }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => c.report("{s} is fetched unwatched: no unit of concurrency is free\n", .{request.url}),
    };
    return switch (try race.await()) {
        .fetched => |result| result,
        .quiet => error.Timeout,
    };
}

/// Returns once `count` has not moved for a whole `quiet`.
fn watchQuiet(io: std.Io, count: *const aegis.Atomic(Received), quiet: std.Io.Duration) std.Io.Cancelable!void {
    var seen = count.load(.monotonic);
    while (true) {
        try std.Io.sleep(io, quiet, .awake);
        const now = count.load(.monotonic);
        if (now == seen) return;
        seen = now;
    }
}

/// The answer to `request`, whole. Zig 0.17's content-length reader takes the connection's end
/// for the body's (std/http.zig `contentLengthStream` passes the connection's EndOfStream up,
/// which `streamRemaining` reads as the end), so a connection cut mid-body came back as a
/// shorter body, whole to `std.http.Client.fetch`, which its hash then refused as a pin it is
/// not: relic's release run 44118395187, 3 of 14 Windows shards on one URL and one pin. A body
/// shorter than its response states is the transfer's failure (`error.ShortBody`), its bytes
/// named. A chunked body states no length; GitHub's release downloads state theirs.
fn read(c: *const src.Context, request: Request, received_so_far: ?*aegis.Atomic(Received)) anyerror!Answer {
    var client: std.http.Client = .{ .allocator = c.a, .io = c.io };
    defer client.deinit();
    var headers = request.headers;
    // The bytes as the server keeps them, no encoding between: the length it states is theirs.
    headers.accept_encoding = .{ .override = "identity" };
    var sent = try client.request(.GET, try std.Uri.parse(request.url), .{ .redirect_behavior = request.redirects, .headers = headers, .extra_headers = request.extra_headers });
    defer sent.deinit();
    try sent.sendBodiless();
    var redirects: [8 * 1024]u8 = undefined;
    var response = sent.receiveHead(&redirects) catch |err| switch (err) {
        error.ReadFailed => return readFailure(&sent),
        else => |e| return e,
    };
    if (response.head.content_encoding != .identity) return error.UnsupportedCompressionMethod;
    // Read here: the head's bytes are the body's once it is read.
    const status = response.head.status;
    const stated = response.head.content_length;
    var retry_after: ?std.Io.Duration = null;
    var fields = response.head.iterateHeaders();
    while (fields.next()) |field| if (std.ascii.eqlIgnoreCase(field.name, "retry-after")) {
        retry_after = tries.retryAfter(field.value);
    };
    var output: std.Io.Writer.Allocating = .init(c.a);
    var transfer: [64]u8 = undefined;
    const body = response.reader(&transfer);
    // As `streamRemaining`, each read counted, for `fetch` to see the transfer move, and one
    // byte past the bound asked for, which says whether the body is longer.
    while (output.written().len <= request.most) {
        const moved = body.stream(&output.writer, .limited(request.most + 1 - output.written().len)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return readFailure(&sent),
            else => |e| return e,
        };
        if (received_so_far) |count| _ = count.fetchAdd(.fromRaw(moved), .monotonic) catch aegis.assert.never("no read receives more bytes than a u64 counts");
    } else return error.StreamTooLong;
    const received = output.written();
    if (stated) |length| if (received.len != length) {
        c.report("{s}: {d} of the {d} bytes its response states, where the connection ended\n", .{ request.url, received.len, length });
        return error.ShortBody;
    };
    return .{ .status = status, .body = received, .retry_after = retry_after };
}

/// Why a read of `sent`'s answer failed: a chunked body's own fault, else the connection's (reset,
/// cut in a TLS record, cancelled as `fetch` ends a quiet read), which Zig 0.17 keeps in the
/// connection alone.
fn readFailure(sent: *const std.http.Client.Request) anyerror {
    if (sent.reader.body_err) |err| return err;
    const connection = sent.connection orelse return error.ReadFailed;
    return connection.getReadError() orelse error.ReadFailed;
}

test "a body shorter than its response states is a failed transfer, a whole one is the body, and one past the most asked for is refused" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const c: src.Context = .{ .a = arena.allocator(), .io = io };
    // Ten bytes stated each time: three sent before the connection ends, then all ten.
    for ([_]struct { []const u8, usize, anyerror![]const u8 }{ .{ "abc", 10, error.ShortBody }, .{ "abcdefghij", 10, "abcdefghij" }, .{ "abcdefghij", 9, error.StreamTooLong } }) |case| {
        const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
        var server = try address.listen(io, .{});
        defer server.deinit(io);
        var accepted: ?std.Io.net.Stream = null;
        const serving = try std.Thread.spawn(.{}, serve, .{ &server, case[0], &accepted });
        const url = try c.a.print("http://127.0.0.1:{d}/PortableGit.7z.exe", .{server.socket.address.getPort()});
        const fetched = read(&c, .{ .url = url, .most = case[1] }, null);
        serving.join();
        // Closed once the client is done: the request it sent is never read, and a close
        // with it unread would reset the connection under the response.
        if (accepted) |stream| stream.close(io);
        if (case[2]) |whole| {
            const answer = try fetched;
            try std.testing.expectEqual(std.http.Status.ok, answer.status);
            try std.testing.expectEqualStrings(whole, answer.body);
        } else |err| try std.testing.expectError(err, fetched);
    }
}

test "a read that receives nothing is ended once it has been quiet for its bound, and a whole one returns as it ends" {
    const heldpins = @import("heldpins.zig");
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const c: src.Context = .{ .a = arena.allocator(), .io = io };
    // A server that accepts and never answers: Zig's client waited on it for ever.
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var silent: heldpins.Silent = .{ .server = .init(try address.listen(io, .{})) };
    defer silent.server.deinit(io);
    var group: std.Io.Group = .init;
    try group.concurrent(io, heldpins.Silent.hold, .{ &silent, io });
    // The test's own deadline: unbounded, the read waits on the server for ever.
    try group.concurrent(io, heldpins.Silent.cut, .{ &silent, io, .fromSeconds(5) });
    defer {
        group.cancel(io);
        silent.closeHeld(io);
    }
    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    const url = try c.a.print("http://127.0.0.1:{d}/git-2.56.1.tar.xz", .{silent.server.borrow().socket.address.getPort()});
    try std.testing.expectError(error.Timeout, fetch(&c, .{ .url = url, .most = 10 }, .fromMilliseconds(300)));
    try std.testing.expect(started.durationTo(.now(io, .awake)).raw.nanoseconds < 3 * std.time.ns_per_s);
    // A whole body comes back as it ends, not a quiet later.
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var accepted: ?std.Io.net.Stream = null;
    const serving = try std.Thread.spawn(.{}, serve, .{ &server, "abcdefghij", &accepted });
    const whole_started: std.Io.Clock.Timestamp = .now(io, .awake);
    const whole = fetch(&c, .{ .url = try c.a.print("http://127.0.0.1:{d}/git.tar.xz", .{server.socket.address.getPort()}), .most = 10 }, .fromSeconds(10));
    serving.join();
    if (accepted) |stream| stream.close(io);
    try std.testing.expectEqualStrings("abcdefghij", (try whole).body);
    try std.testing.expect(whole_started.durationTo(.now(io, .awake)).raw.nanoseconds < 5 * std.time.ns_per_s);
}

test "a transfer that stops part way through its body is quiet for its bound and then ended, and one reset there has failed" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const c: src.Context = .{ .a = arena.allocator(), .io = io };
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    // Three of the ten bytes stated, and the connection left open: the read ended there took the
    // body's own error for the connection's, which it had none of, and panicked.
    {
        var server = try address.listen(io, .{});
        defer server.deinit(io);
        var accepted: ?std.Io.net.Stream = null;
        const serving = try std.Thread.spawn(.{}, respond, .{ &server, "abc", &accepted });
        const stalled = fetch(&c, .{ .url = try c.a.print("http://127.0.0.1:{d}/git.tar.xz", .{server.socket.address.getPort()}), .most = 10 }, .fromMilliseconds(300));
        serving.join();
        if (accepted) |stream| stream.close(io);
        try std.testing.expectError(error.Timeout, stalled);
    }
    // Closed once the client has the three bytes, its request never read: Linux resets the
    // connection, another system may end it.
    const Closing = struct {
        fn serve(server: *std.Io.net.Server, received: *const aegis.Atomic(Received)) !void {
            var accepted: ?std.Io.net.Stream = null;
            defer if (accepted) |stream| stream.close(std.testing.io);
            try respond(server, "abc", &accepted);
            for (0..1000) |_| {
                if (received.load(.monotonic).raw() == 3) return;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
            }
        }
    };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var received: aegis.Atomic(Received) = .init(.fromRaw(0));
    const serving = try std.Thread.spawn(.{}, Closing.serve, .{ &server, &received });
    const reset = read(&c, .{ .url = try c.a.print("http://127.0.0.1:{d}/git.tar.xz", .{server.socket.address.getPort()}), .most = 10 }, &received);
    serving.join();
    if (reset) |_| return error.TestExpectedError else |err| switch (err) {
        error.ConnectionResetByPeer => {},
        error.ShortBody => try std.testing.expect(@import("builtin").target.os.tag != .linux),
        else => return err,
    }
}

/// One response that states ten bytes and sends `body`, then ends its side of the connection:
/// the client reads the body to that end. The connection is `accepted`, for the test to close.
/// Test support, `heldgit.zig`'s too.
pub fn serve(server: *std.Io.net.Server, body: []const u8, accepted: *?std.Io.net.Stream) !void {
    try respond(server, body, accepted);
    try accepted.*.?.shutdown(std.testing.io, .send);
}

/// `serve`'s response alone, its side of the connection left open.
fn respond(server: *std.Io.net.Server, body: []const u8, accepted: *?std.Io.net.Stream) !void {
    const io = std.testing.io;
    const stream = try server.accept(io);
    accepted.* = stream;
    var out: [256]u8 = undefined;
    var writer = stream.writer(io, &out);
    try writer.interface.print("HTTP/1.1 200 OK\r\ncontent-length: 10\r\nconnection: close\r\n\r\n{s}", .{body});
    try writer.interface.flush();
}

test "how long a server asks to be left alone is read with its refusal" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const c: src.Context = .{ .a = arena.allocator(), .io = io };
    const Refusal = struct {
        fn serve(server: *std.Io.net.Server, accepted: *?std.Io.net.Stream) !void {
            const stream = try server.accept(io);
            accepted.* = stream;
            var out: [256]u8 = undefined;
            var writer = stream.writer(io, &out);
            try writer.interface.writeAll("HTTP/1.1 429 Too Many Requests\r\ncontent-length: 4\r\nRetry-After: 45\r\nconnection: close\r\n\r\nlate");
            try writer.interface.flush();
            try stream.shutdown(io, .send);
        }
    };
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var accepted: ?std.Io.net.Stream = null;
    const serving = try std.Thread.spawn(.{}, Refusal.serve, .{ &server, &accepted });
    const answered = read(&c, .{ .url = try c.a.print("http://127.0.0.1:{d}/git.tar.xz", .{server.socket.address.getPort()}), .most = 64 }, null);
    serving.join();
    if (accepted) |stream| stream.close(io);
    const answer = try answered;
    try std.testing.expectEqual(std.http.Status.too_many_requests, answer.status);
    try std.testing.expectEqualStrings("late", answer.body);
    try std.testing.expectEqual(@as(i64, 45), answer.retry_after.?.toSeconds());
}
