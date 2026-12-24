//! The toolchain between a run's jobs, end to end with no network: the toolchain packed as one
//! tar (`carry.zig`) and unpacked by a job with each program executable and its runner's
//! programs on the path; the release's gzip readable as the release's asset; and the toolchain
//! job taking preflight's published toolchain from a fake Actions API (`published_fetch.zig`):
//! the newest unexpired artifact, its zip behind a redirect, the tar it holds.
const std = @import("std");
const hold = @import("hold");
const test_options = @import("test_options");
const seam = @import("input.zig");

fn program(a: std.mem.Allocator, built: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, built, a);
}

/// The runner the carry program puts on the path where this test runs.
const runner = switch (@import("builtin").target.os.tag) {
    .linux => if (@import("builtin").target.cpu.arch == .aarch64) "linux-arm" else "linux",
    .windows => if (@import("builtin").target.cpu.arch == .aarch64) "windows-arm" else "windows",
    else => if (@import("builtin").target.cpu.arch == .x86_64) "macos-intel" else "macos",
};

/// A toolchain as the toolchain job leaves it: this runner's programs, executable, beside a
/// note that is not.
fn toolchain(dir: std.Io.Dir, a: std.mem.Allocator) !void {
    const io = std.testing.io;
    try dir.createDirPath(io, try std.Io.Dir.path.join(a, &.{ "bin", runner }));
    for ([_][]const u8{ "preflight", "bay", "notes.txt" }) |name| {
        const path = try std.Io.Dir.path.join(a, &.{ "bin", runner, name });
        try dir.writeFile(io, .{ .sub_path = path, .data = name });
        if (!std.mem.endsWith(u8, name, ".txt")) try dir.setFilePermissions(io, path, .fromMode(0o755), .{});
    }
}

fn executable(dir: std.Io.Dir, path: []const u8) !bool {
    return (try dir.statFile(std.testing.io, path, .{})).permissions.toMode() & 0o111 != 0;
}

test "the toolchain travels as one tar: each program executable where a job unpacks it, its runner's programs on the job's path" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try toolchain(tmp.dir, a);
    const carry = try program(a, test_options.carry);
    const packed_run = try seam.build(a, io, .{ .argv = &.{ carry, "pack", "bin", "carried/toolchain.tar" }, .cwd = .{ .path = root } });
    try std.testing.expect(packed_run.term == .exited and packed_run.term.exited == 0);
    var env: std.process.Environ.Map = .init(a);
    const github_path = try std.Io.Dir.path.join(a, &.{ root, "github_path" });
    try env.put("GITHUB_PATH", github_path);
    const unpacked = try seam.build(a, io, .{ .argv = &.{ carry, "unpack", "carried/toolchain.tar", ".preflight-bin", "--path" }, .cwd = .{ .path = root }, .environ_map = &env });
    if (unpacked.term != .exited or unpacked.term.exited != 0) {
        std.debug.print("carry unpack: {s}\n", .{unpacked.stderr});
        return error.TestUnexpectedResult;
    }
    for ([_][]const u8{ "preflight", "bay" }) |name| try std.testing.expect(try executable(tmp.dir, try std.Io.Dir.path.join(a, &.{ ".preflight-bin", runner, name })));
    try std.testing.expect(!try executable(tmp.dir, try std.Io.Dir.path.join(a, &.{ ".preflight-bin", runner, "notes.txt" })));
    const on_path = try seam.file(io, tmp.dir, "github_path", a, .record);
    try std.testing.expectEqualStrings(try a.print("{s}\n", .{try tmp.dir.realPathFileAlloc(io, try std.Io.Dir.path.join(a, &.{ ".preflight-bin", runner }), a)}), on_path);
    // The release's asset: a gzip of one runner's programs, read as `zig fetch` reads it.
    const gz = try seam.build(a, io, .{ .argv = &.{ carry, "pack", try std.Io.Dir.path.join(a, &.{ "bin", runner }), "release/toolchain.tar.gz" }, .cwd = .{ .path = root } });
    try std.testing.expect(gz.term == .exited and gz.term.exited == 0);
    var reader: std.Io.Reader = .fixed(try seam.file(io, tmp.dir, "release/toolchain.tar.gz", a, .program));
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var gzip: std.compress.flate.Decompress = .init(&reader, .gzip, window);
    try tmp.dir.createDirPath(io, "fetched");
    var fetched = try tmp.dir.openDir(io, "fetched", .{});
    defer fetched.close(io);
    try std.tar.extract(io, fetched, &gzip.reader, .{});
    try std.testing.expect(try executable(tmp.dir, "fetched/preflight"));
    // A job given no tar fails, naming it.
    const none = try seam.build(a, io, .{ .argv = &.{ carry, "unpack", "absent.tar", "elsewhere" }, .cwd = .{ .path = root } });
    try std.testing.expect(none.term == .exited and none.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, none.stderr, "absent.tar") != null);
}

/// The fake Actions API, test code: one connection per answer, in order; each request's line
/// and whether it carried the token kept for the test to read. It answers JSON in gzip where the
/// request takes it, as GitHub's does. One with bytes `unsent` states them after its body and
/// holds the connection until the client leaves it.
pub const Fake = struct {
    pub const Answer = struct { status: []const u8, body: []const u8, location: []const u8 = "", content_type: []const u8 = "", unsent: usize = 0 };

    pub fn serve(server: *std.Io.net.Server, answers: []const Answer, seen: *std.ArrayList([]const u8), gpa: std.mem.Allocator) !void {
        const io = std.testing.io;
        for (answers) |answer| {
            const stream = try server.accept(io);
            defer stream.close(io);
            var in: [4096]u8 = undefined;
            var reader = stream.reader(io, &in);
            var line: ?[]const u8 = null;
            var bearer = false;
            var gzip = false;
            while (true) {
                const header = std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
                if (header.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(header, "accept-encoding:") and std.mem.find(u8, header, "gzip") != null) gzip = true;
                if (line == null) line = try gpa.dupe(u8, header) else if (std.ascii.eqlIgnoreCase(header, "authorization: Bearer t")) bearer = true;
            }
            try seen.append(gpa, try gpa.print("{s}{s}", .{ line.?, if (bearer) " (token)" else "" }));
            var out: [256]u8 = undefined;
            var writer = stream.writer(io, &out);
            gzip = gzip and std.mem.startsWith(u8, answer.body, "{");
            const body = if (gzip) try gzipped(gpa, answer.body) else answer.body;
            try writer.interface.print("HTTP/1.1 {s}\r\ncontent-length: {d}\r\nconnection: close\r\n", .{ answer.status, body.len + answer.unsent });
            if (gzip) try writer.interface.writeAll("content-encoding: gzip\r\n");
            if (answer.content_type.len > 0) try writer.interface.print("content-type: {s}\r\n", .{answer.content_type});
            if (answer.location.len > 0) try writer.interface.print("location: {s}\r\n", .{answer.location});
            try writer.interface.print("\r\n{s}", .{body});
            try writer.interface.flush();
            if (answer.unsent == 0) {
                try stream.shutdown(io, .send);
                continue;
            }
            // A client that leaves mid-body may reset the connection: either way it left.
            if (reader.interface.discardRemaining()) |_| {} else |err| switch (err) {
                error.ReadFailed => {},
            }
        }
    }

    fn gzipped(gpa: std.mem.Allocator, body: []const u8) ![]const u8 {
        var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096);
        var compress: std.compress.flate.Compress = try .init(&out.writer, try gpa.alloc(u8, std.compress.flate.max_window_len), .gzip, .default);
        try compress.writer.writeAll(body);
        try compress.finish();
        return out.written();
    }

    /// `answers` served to the toolchain job's program asking for `name`: its outcome, its
    /// GITHUB_OUTPUT and the requests the API saw.
    fn take(gpa: std.mem.Allocator, root: []const u8, answers: []const Answer) !struct { seam.Ran, []const u8, []const []const u8 } {
        return takeNamed(gpa, root, answers, "toolchain-abc-linux", &.{});
    }

    /// `take`, for the artifact `name`, with `extra` after the program's own arguments.
    fn takeNamed(gpa: std.mem.Allocator, root: []const u8, answers: []const Answer, name: []const u8, extra: []const []const u8) !struct { seam.Ran, []const u8, []const []const u8 } {
        const io = std.testing.io;
        const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
        var server = try address.listen(io, .{});
        defer server.deinit(io);
        var seen: std.ArrayList([]const u8) = .empty;
        const serving = try std.Thread.spawn(.{}, serve, .{ &server, answers, &seen, gpa });
        var env: std.process.Environ.Map = .init(gpa);
        const output = try std.Io.Dir.path.join(gpa, &.{ root, "output" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = output, .data = "" });
        try env.put("GITHUB_OUTPUT", output);
        try env.put("GH_TOKEN", "t");
        const api = try gpa.print("http://127.0.0.1:{d}", .{server.socket.address.getPort()});
        const argv = try std.mem.concat(gpa, []const u8, &.{ &.{ try program(gpa, test_options.published_fetch), name, "abc", ".preflight-bin", "--api", api }, extra });
        const ran = try seam.build(gpa, io, .{ .argv = argv, .cwd = .{ .path = root }, .environ_map = &env });
        serving.join();
        return .{ ran, try seam.file(io, std.Io.Dir.cwd(), output, gpa, .record), seen.items };
    }
};

test "the toolchain job takes preflight's newest unexpired toolchain of the commit, its zip behind a redirect, each program executable; none published leaves nothing" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // preflight's own run's artifact: the toolchain's tar, in the zip GitHub serves it as.
    try toolchain(tmp.dir, a);
    const carried = try seam.build(a, io, .{ .argv = &.{ try program(a, test_options.carry), "pack", "bin", "toolchain.tar" }, .cwd = .{ .path = root } });
    try std.testing.expect(carried.term == .exited and carried.term.exited == 0);
    var zip: std.Io.Writer.Allocating = .init(a);
    var writer: hold.zip.Writer = .init(a, &zip.writer, .{});
    try writer.add(.{ .entry = .{ .name = "toolchain.tar" }, .method = .stored }, try seam.file(io, tmp.dir, "toolchain.tar", a, .program));
    try writer.finish("");
    // Listed first and not taken: one of another repository's code, one of another commit, one
    // that names no run, and an expired one.
    const refused = "{\"id\":9,\"name\":\"toolchain-abc-linux\",\"expired\":false,\"workflow_run\":{\"id\":2,\"repository_id\":3,\"head_repository_id\":4,\"head_sha\":\"abc\"}},{\"id\":8,\"name\":\"toolchain-abc-linux\",\"expired\":false,\"workflow_run\":{\"id\":3,\"repository_id\":3,\"head_repository_id\":3,\"head_sha\":\"abd\"}},{\"id\":6,\"name\":\"toolchain-abc-linux\",\"expired\":false},{\"id\":5,\"name\":\"toolchain-abc-linux\",\"expired\":true,\"workflow_run\":{\"id\":1,\"repository_id\":3,\"head_repository_id\":3,\"head_sha\":\"abc\"}}";
    const listing = "{\"total_count\":5,\"artifacts\":[" ++ refused ++ ",{\"id\":7,\"name\":\"toolchain-abc-linux\",\"expired\":false,\"workflow_run\":{\"id\":1,\"repository_id\":3,\"head_repository_id\":3,\"head_sha\":\"abc\"}}]}";
    {
        const ran, const output, const seen = try Fake.take(a, root, &.{
            .{ .status = "200 OK", .body = listing },
            .{ .status = "302 Found", .body = "", .location = "/blob/7" },
            .{ .status = "200 OK", .body = zip.written() },
        });
        if (ran.term != .exited or ran.term.exited != 0) {
            std.debug.print("published-fetch: {s}\n", .{ran.stderr});
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqualStrings("found=true\n", output);
        try std.testing.expectEqual(@as(usize, 3), seen.len);
        try std.testing.expectEqualStrings("GET /repos/pedronaugusto/preflight/actions/artifacts?name=toolchain-abc-linux&per_page=100 HTTP/1.1 (token)", seen[0]);
        try std.testing.expectEqualStrings("GET /repos/pedronaugusto/preflight/actions/artifacts/7/zip HTTP/1.1 (token)", seen[1]);
        try std.testing.expect(std.mem.startsWith(u8, seen[2], "GET /blob/7 HTTP/1.1"));
        for ([_][]const u8{ "preflight", "bay" }) |name| try std.testing.expect(try executable(tmp.dir, try std.Io.Dir.path.join(a, &.{ ".preflight-bin", runner, name })));
        // What it was made of is gone.
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".preflight-bin.partial", .{}));
    }
    // None of its own unexpired: nothing taken and nothing left, so the job builds it.
    {
        const ran, const output, _ = try Fake.take(a, root, &.{.{ .status = "200 OK", .body = "{\"total_count\":4,\"artifacts\":[" ++ refused ++ "]}" }});
        try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
        try std.testing.expectEqualStrings("found=false\n", output);
        // Said as what it is, and not as a failure to take one.
        try std.testing.expectEqualStrings("published-fetch: no published toolchain-abc-linux; building it\n", ran.stderr);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".preflight-bin", .{}));
    }
}

test "a toolchain job joins the Maker preflight's run compiled on its runner kind to the toolchain it holds, and a miss leaves the toolchain as it was" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // The toolchain the job holds already.
    try tmp.dir.createDirPath(io, ".preflight-bin/" ++ runner);
    try tmp.dir.writeFile(io, .{ .sub_path = ".preflight-bin/" ++ runner ++ "/preflight", .data = "checks", .flags = .{ .permissions = .fromMode(0o755) } });
    // The published Maker, laid out under the runner's directory as `preflight maker carry` lays it out.
    try tmp.dir.createDirPath(io, "made/" ++ runner ++ "/zig-maker/o/1f");
    try tmp.dir.writeFile(io, .{ .sub_path = "made/" ++ runner ++ "/zig-maker/o/1f/maker", .data = "maker", .flags = .{ .permissions = .fromMode(0o755) } });
    try tmp.dir.writeFile(io, .{ .sub_path = "made/" ++ runner ++ "/zig-maker.machine", .data = "0123456789abcdef\nthis machine\n" });
    const carried = try seam.build(a, io, .{ .argv = &.{ try program(a, test_options.carry), "pack", "made", "toolchain.tar" }, .cwd = .{ .path = root } });
    try std.testing.expect(carried.term == .exited and carried.term.exited == 0);
    var zip: std.Io.Writer.Allocating = .init(a);
    var writer: hold.zip.Writer = .init(a, &zip.writer, .{});
    try writer.add(.{ .entry = .{ .name = "toolchain.tar" }, .method = .stored }, try seam.file(io, tmp.dir, "toolchain.tar", a, .program));
    try writer.finish("");
    {
        const ran, const output, _ = try Fake.takeNamed(a, root, &.{
            .{ .status = "200 OK", .body = "{\"total_count\":1,\"artifacts\":[{\"id\":9,\"expired\":false,\"workflow_run\":{\"id\":1,\"repository_id\":3,\"head_repository_id\":3,\"head_sha\":\"abc\"}}]}" },
            .{ .status = "302 Found", .body = "", .location = "/blob/9" },
            .{ .status = "200 OK", .body = zip.written() },
        }, "zig-maker-abc-linux", &.{"--keep"});
        if (ran.term != .exited or ran.term.exited != 0) std.debug.print("{s}\n", .{ran.stderr});
        try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
        try std.testing.expectEqualStrings("found=true\n", output);
        // Joined: the toolchain's program as it was, the Maker beside it, executable.
        try std.testing.expectEqualStrings("checks", try seam.file(io, tmp.dir, ".preflight-bin/" ++ runner ++ "/preflight", a, .record));
        try std.testing.expect(try executable(tmp.dir, ".preflight-bin/" ++ runner ++ "/zig-maker/o/1f/maker"));
        try tmp.dir.access(io, ".preflight-bin/" ++ runner ++ "/zig-maker.machine", .{});
    }
    // None published: the toolchain stays, and the jobs compile their own.
    {
        const ran, const output, _ = try Fake.takeNamed(a, root, &.{.{ .status = "200 OK", .body = "{\"total_count\":0,\"artifacts\":[]}" }}, "zig-maker-abd-linux", &.{"--keep"});
        try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
        try std.testing.expectEqualStrings("found=false\n", output);
        try std.testing.expectEqualStrings("published-fetch: no published zig-maker-abd-linux; the jobs compile their own\n", ran.stderr);
        try std.testing.expectEqualStrings("checks", try seam.file(io, tmp.dir, ".preflight-bin/" ++ runner ++ "/preflight", a, .record));
    }
}

test "a published Maker that cannot be taken whole leaves the toolchain exactly as it was, and nothing beside it" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, ".preflight-bin/" ++ runner);
    try tmp.dir.writeFile(io, .{ .sub_path = ".preflight-bin/" ++ runner ++ "/preflight", .data = "checks", .flags = .{ .permissions = .fromMode(0o755) } });
    const carry = try program(a, test_options.carry);
    // A Maker, and one published with a program the toolchain holds already.
    for ([_][]const u8{ "made", "clash" }) |from| {
        try tmp.dir.createDirPath(io, try std.Io.Dir.path.join(a, &.{ from, runner, "zig-maker" }));
        try tmp.dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ from, runner, "zig-maker", "maker" }), .data = "maker" });
        try tmp.dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ from, runner, "zig-maker.machine" }), .data = "0123456789abcdef\nthis machine\n" });
        if (std.mem.eql(u8, from, "clash")) try tmp.dir.writeFile(io, .{ .sub_path = "clash/" ++ runner ++ "/preflight", .data = "another" });
        const carried = try seam.build(a, io, .{ .argv = &.{ carry, "pack", from, try a.print("{s}.tar", .{from}) }, .cwd = .{ .path = root } });
        try std.testing.expect(carried.term == .exited and carried.term.exited == 0);
    }
    const tar = try seam.file(io, tmp.dir, "made.tar", a, .program);
    const zipped = try zipOf(a, tar);
    for ([_]struct { what: []const u8, zip: []const u8 }{
        .{ .what = "a zip cut short", .zip = zipped[0 .. zipped.len / 2] },
        .{ .what = "a tar cut short", .zip = try zipOf(a, tar[0 .. 512 + 2]) },
        .{ .what = "a program the toolchain holds", .zip = try zipOf(a, try seam.file(io, tmp.dir, "clash.tar", a, .program)) },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.what});
        const ran, const output, _ = try Fake.takeNamed(a, root, &.{
            .{ .status = "200 OK", .body = "{\"total_count\":1,\"artifacts\":[{\"id\":9,\"expired\":false,\"workflow_run\":{\"id\":1,\"repository_id\":3,\"head_repository_id\":3,\"head_sha\":\"abc\"}}]}" },
            .{ .status = "302 Found", .body = "", .location = "/blob/9" },
            .{ .status = "200 OK", .body = case.zip },
        }, "zig-maker-abc-linux", &.{"--keep"});
        try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
        try std.testing.expectEqualStrings("found=false\n", output);
        try std.testing.expect(std.mem.startsWith(u8, ran.stderr, "published-fetch: zig-maker-abc-linux could not be taken ("));
        // The toolchain's one program, and no file or directory of the Maker's.
        var bin = try tmp.dir.openDir(io, ".preflight-bin", .{ .iterate = true });
        defer bin.close(io);
        var walker = try bin.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            errdefer std.debug.print("{s}\n", .{entry.path});
            try std.testing.expect(std.mem.eql(u8, entry.path, runner) or std.mem.eql(u8, entry.path, runner ++ std.Io.Dir.path.sep_str ++ "preflight"));
        }
        try std.testing.expectEqualStrings("checks", try seam.file(io, tmp.dir, ".preflight-bin/" ++ runner ++ "/preflight", a, .record));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".preflight-bin.partial", .{}));
    }
}

test "a published toolchain whose download stops moving is given up at its bound, and the job builds its own" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // The zip's first bytes arrive, the rest of what the answer states never does.
    const ran, const output, const seen = try Fake.takeNamed(a, root, &.{
        .{ .status = "200 OK", .body = "{\"total_count\":1,\"artifacts\":[{\"id\":9,\"expired\":false,\"workflow_run\":{\"id\":1,\"repository_id\":3,\"head_repository_id\":3,\"head_sha\":\"abc\"}}]}" },
        .{ .status = "302 Found", .body = "", .location = "/blob/9" },
        .{ .status = "200 OK", .body = "PK", .unsent = 1024 },
    }, "toolchain-abc-linux", &.{ "--limit", "3" });
    errdefer std.debug.print("{s}", .{ran.stderr});
    try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
    try std.testing.expectEqualStrings("found=false\n", output);
    try std.testing.expectEqualStrings("published-fetch: toolchain-abc-linux could not be taken (Timeout); building it\n", ran.stderr);
    try std.testing.expectEqual(@as(usize, 3), seen.len);
}

/// `tar` in a zip, as GitHub serves the artifact that holds it.
fn zipOf(a: std.mem.Allocator, tar: []const u8) ![]const u8 {
    var zip: std.Io.Writer.Allocating = .init(a);
    var writer: hold.zip.Writer = .init(a, &zip.writer, .{});
    try writer.add(.{ .entry = .{ .name = "toolchain.tar" }, .method = .stored }, tar);
    try writer.finish("");
    return zip.written();
}
