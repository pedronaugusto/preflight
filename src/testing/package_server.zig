//! Packages a test serves to Zig over HTTP on this machine, each a lazy dependency of its fixture:
//! the first requests for one are refused where the test says so, as by a network that fails, and every
//! one is counted.
const std = @import("std");
const seam = @import("../checks/input.zig");
const LinkedCache = @import("linked_cache.zig").LinkedCache;

pub const PackageServer = struct {
    a: std.mem.Allocator,
    io: std.Io,
    server: std.Io.net.Server,
    packages: std.ArrayList(Package) = .empty,
    thread: ?std.Thread = null,

    pub const Package = struct { name: []const u8, hash: []const u8, archive: []const u8, refusals: usize, asked: usize = 0 };

    /// The programs a package is made with: Zig, which names its hash, and the carry program, which packs it.
    pub const Tools = struct { zig: []const u8, carry: []const u8, global_cache: []const u8 };

    pub fn init(a: std.mem.Allocator, io: std.Io) !PackageServer {
        const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
        return .{ .a = a, .io = io, .server = try address.listen(io, .{}) };
    }

    /// Makes the package `name` under `dir`, an empty directory of the test's own, and its dependency
    /// for a manifest: its file `word.txt` holds `word`, the run's own, so no store has the
    /// package yet. Its first `refusals` requests are turned away.
    pub fn add(s: *PackageServer, dir: std.Io.Dir, tools: Tools, name: []const u8, word: []const u8, refusals: usize) ![]const u8 {
        const io = s.io;
        try dir.createDirPath(io, name);
        try dir.createDirPath(io, "asks");
        const fingerprint = (@as(u64, std.hash.Crc32.hash(name)) << 32) | 7;
        try dir.writeFile(io, .{ .sub_path = try s.a.print("{s}/build.zig", .{name}), .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" });
        try dir.writeFile(io, .{ .sub_path = try s.a.print("{s}/build.zig.zon", .{name}), .data = try s.a.print(".{{ .name = .{s}, .version = \"0.1.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"0.17.0\", .dependencies = .{{}}, .paths = .{{\"\"}} }}\n", .{ name, fingerprint }) });
        try dir.writeFile(io, .{ .sub_path = try s.a.print("{s}/word.txt", .{name}), .data = word });
        const root = try dir.realPathFileAlloc(io, ".", s.a);
        // Hashed in a store of its own, which no build reads.
        var env = try std.testing.environ.createMap(s.a);
        var store = try LinkedCache.init(s.a, io, dir, try s.a.print("{s}-store", .{name}), tools.global_cache);
        defer store.deinit(io);
        try env.put("ZIG_GLOBAL_CACHE_DIR", store.path);
        const hashed = try seam.build(s.a, io, .{ .argv = &.{ tools.zig, "fetch", try s.a.print("../{s}", .{name}) }, .cwd = .{ .path = try std.Io.Dir.path.join(s.a, &.{ root, "asks" }) }, .environ_map = &env });
        const hash = std.mem.trim(u8, hashed.stdout, " \r\n");
        if (!std.mem.startsWith(u8, hash, name)) return error.PackageNotHashed;
        const file = try s.a.print("{s}.tar.gz", .{name});
        const packed_as = try seam.build(s.a, io, .{ .argv = &.{ tools.carry, "pack", name, file }, .cwd = .{ .path = root } });
        if (packed_as.term != .exited or packed_as.term.exited != 0) return error.PackageNotPacked;
        try s.packages.append(s.a, .{ .name = name, .hash = hash, .archive = try seam.file(io, dir, file, s.a, .program), .refusals = refusals });
        return s.a.print(".{s} = .{{ .url = \"http://127.0.0.1:{d}/{s}\", .hash = \"{s}\", .lazy = true }}", .{ name, s.server.socket.address.getPort(), file, hash });
    }

    /// Serves what was added until `stop`; the server must not move from here on.
    pub fn start(s: *PackageServer) !void {
        s.thread = try std.Thread.spawn(.{}, serve, .{s});
    }

    /// Ends the serving; a later request is refused, as no one listens.
    pub fn stop(s: *PackageServer) void {
        if (s.thread) |thread| {
            const stream = s.server.socket.address.connect(s.io, .{ .mode = .stream }) catch |err| std.debug.panic("a test's own server took no connection: {t}", .{err});
            stream.close(s.io);
            thread.join();
        }
        s.server.deinit(s.io);
        s.* = undefined;
    }

    /// How often each package was asked for.
    pub fn asked(s: *const PackageServer, name: []const u8) usize {
        for (s.packages.items) |package| if (std.mem.eql(u8, package.name, name)) return @atomicLoad(usize, &package.asked, .monotonic);
        return 0;
    }

    fn serve(s: *PackageServer) void {
        // A connection that says nothing is `stop`'s: Zig's says what it asks for.
        while (s.answer() catch |err| std.debug.panic("a test's own server failed: {t}", .{err})) {}
    }

    fn answer(s: *PackageServer) !bool {
        const stream = try s.server.accept(s.io);
        defer stream.close(s.io);
        var in: [4096]u8 = undefined;
        var reader = stream.reader(s.io, &in);
        const request = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return false,
            else => return err,
        };
        const wanted = for (s.packages.items) |*package| {
            if (std.mem.find(u8, request, try s.a.print("/{s}.tar.gz ", .{package.name})) != null) break package;
        } else null;
        while (std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n").len != 0) {}
        const before = if (wanted) |package| @atomicRmw(usize, &package.asked, .Add, 1, .monotonic) else 0;
        var out: [256]u8 = undefined;
        var writer = stream.writer(s.io, &out);
        const status, const body = if (wanted) |package| if (before < package.refusals) .{ "503 Service Unavailable", "" } else .{ "200 OK", package.archive } else .{ "404 Not Found", "" };
        try writer.interface.print("HTTP/1.1 {s}\r\ncontent-length: {d}\r\nconnection: close\r\ncontent-type: application/gzip\r\n\r\n{s}", .{ status, body.len, body });
        try writer.interface.flush();
        try stream.shutdown(s.io, .send);
        return true;
    }
};
