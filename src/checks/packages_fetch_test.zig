//! What a hosted job with none of preflight's programs yet fetches before it builds preflight
//! (`packages_fetch.zig`): the real Zig, a package whose lazy dependency a server here holds,
//! and the build after it with no server to ask.
const std = @import("std");
const test_options = @import("test_options");
const tries = @import("../held/tries.zig");
const seam = @import("input.zig");
const Fake = @import("carry_test.zig").Fake;
const LinkedCache = @import("../testing/linked_cache.zig").LinkedCache;
const offline = @import("../testing/offline.zig");

fn program(a: std.mem.Allocator, built: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, built, a);
}

/// A package's manifest, the fingerprint Zig asks of its name in it.
fn manifest(a: std.mem.Allocator, name: []const u8, dependencies: []const u8) ![]const u8 {
    const fingerprint = (@as(u64, std.hash.Crc32.hash(name)) << 32) | 7;
    return a.print(".{{ .name = .{s}, .version = \"0.1.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"0.17.0\", .dependencies = .{{{s}}}, .paths = .{{\"\"}} }}\n", .{ name, fingerprint, dependencies });
}

/// This process's environment with no proxy, and the run's own cache of Zig's, so the Zig a test
/// runs compiles no build runner of its own.
fn environment(a: std.mem.Allocator) !std.process.Environ.Map {
    var env = try std.testing.environ.createMap(a);
    for (offline.proxies ++ .{"PREFLIGHT_JOB_TIMEOUT"}) |name| _ = env.swapRemove(name);
    try env.put("ZIG_GLOBAL_CACHE_DIR", try program(a, test_options.zig_global_cache));
    return env;
}

test "the packages a build asks for are fetched before it, a failed try made again, and the build then runs with the network refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = try environment(a);
    // The dependency, its bytes this run's own: no store holds it yet.
    try tmp.dir.createDirPath(io, "lib");
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/build.zig.zon", .data = try manifest(a, "lib", "") });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/word.txt", .data = root });
    const zig = test_options.zig;
    // Hashed in a store of its own, which the build never reads.
    var apart = try env.clone(a);
    var store = try LinkedCache.init(a, io, tmp.dir, "apart", test_options.zig_global_cache);
    defer store.deinit(io);
    try apart.put("ZIG_GLOBAL_CACHE_DIR", store.path);
    const hashed = try seam.build(a, io, .{ .argv = &.{ zig, "fetch", "../lib" }, .cwd = .{ .path = try std.Io.Dir.path.join(a, &.{ root, "app" }) }, .environ_map = &apart });
    const hash = std.mem.trim(u8, hashed.stdout, " \r\n");
    try std.testing.expect(std.mem.startsWith(u8, hash, "lib-0.1.0-"));
    const archived = try seam.build(a, io, .{ .argv = &.{ try program(a, test_options.carry), "pack", "lib", "lib.tar.gz" }, .cwd = .{ .path = root } });
    try std.testing.expect(archived.term == .exited and archived.term.exited == 0);

    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    const url = try a.print("http://127.0.0.1:{d}/lib.tar.gz", .{server.socket.address.getPort()});
    try tmp.dir.writeFile(io, .{ .sub_path = "app/build.zig.zon", .data = try manifest(a, "app", try a.print(" .lib = .{{ .url = \"{s}\", .hash = \"{s}\", .lazy = true }} ", .{ url, hash })) });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/build.zig", .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const asked = b.option(bool, "word", "Install the dependency's word") orelse false;
        \\    if (!asked) return;
        \\    const lib = b.dependencyLazy("lib", .{}) catch return;
        \\    b.getInstallStep().dependOn(&b.addInstallFile(lib.path("word.txt"), "word.txt").step);
        \\}
        \\
    });
    const build = [_][]const u8{ "--build-file", "app/build.zig", "-Dword=true" };
    const fetcher = try program(a, test_options.packages_fetch);
    var seen: std.ArrayList([]const u8) = .empty;
    const fetched = fetched: {
        defer server.deinit(io);
        const answers = [_]Fake.Answer{ .{ .status = "503 Service Unavailable", .body = "" }, .{ .status = "200 OK", .content_type = "application/gzip", .body = try seam.file(io, tmp.dir, "lib.tar.gz", a, .program) } };
        const serving = try std.Thread.spawn(.{}, Fake.serve, .{ &server, &answers, &seen, a });
        defer serving.join();
        break :fetched try seam.build(a, io, .{ .argv = &([_][]const u8{ fetcher, "--zig", zig, "--wait", "0", "--" } ++ build), .cwd = .{ .path = root }, .environ_map = &env });
    };
    defer dropped(a, env.get("ZIG_GLOBAL_CACHE_DIR").?, hash);
    if (fetched.term != .exited or fetched.term.exited != 0) std.debug.print("{s}\n", .{fetched.stderr});
    try std.testing.expect(fetched.term == .exited and fetched.term.exited == 0);
    try std.testing.expect(std.mem.find(u8, fetched.stderr, "packages-fetch: try 2 in ") != null);
    try std.testing.expectEqual(@as(usize, 2), seen.items.len);
    // It built nothing.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "app/zig-out", .{}));

    // The server is gone, and whatever else is asked for is refused.
    try offline.refuse(&env);
    const ran = try seam.build(a, io, .{ .argv = &([_][]const u8{ zig, "build" } ++ build), .cwd = .{ .path = root }, .environ_map = &env });
    if (ran.term != .exited or ran.term.exited != 0) std.debug.print("{s}\n", .{ran.stderr});
    try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
    try std.testing.expectEqualStrings(root, try seam.file(io, tmp.dir, "app/zig-out/word.txt", a, .record));
}

/// Takes the test's package out of the run's store, where no other build asks for it.
fn dropped(a: std.mem.Allocator, global: []const u8, hash: []const u8) void {
    const path = std.Io.Dir.path.join(a, &.{ global, "p", a.print("{s}.tar.gz", .{hash}) catch return }) catch return;
    std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch return;
}

test "the words a refused fetch is told by are the running Zig's own" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const env = try seam.build(a, io, .{ .argv = &.{ test_options.zig, "env" } });
    try std.testing.expect(env.term == .exited and env.term.exited == 0);
    // `.lib_dir = "<path>",`, of the Zig that fetches.
    const from = (std.mem.find(u8, env.stdout, ".lib_dir = ") orelse return error.TestUnexpectedResult) + ".lib_dir = ".len;
    const end = std.mem.findPos(u8, env.stdout, from, ",\n") orelse return error.TestUnexpectedResult;
    const lib = try std.zig.string_literal.parseAlloc(a, env.stdout[from..end]);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, try std.Io.Dir.path.join(a, &.{ lib, "compiler", "Maker", "Fetch.zig" }), a, .unlimited);
    for (tries.zig_words ++ .{tries.zig_status}) |words| {
        errdefer std.debug.print("Zig no longer says `{s}`\n", .{words});
        try std.testing.expect(std.mem.find(u8, text, try a.print("\"{s}{{", .{words})) != null);
    }
}

test "a fetch that fails every try says so, with Zig's own words" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = try environment(a);
    const ran = try seam.build(a, io, .{ .argv = &.{ try program(a, test_options.packages_fetch), "--zig", test_options.zig, "--wait", "0", "--", "--build-file", "absent/build.zig" }, .cwd = .{ .path = root }, .environ_map = &env });
    try std.testing.expect(ran.term == .exited and ran.term.exited == 1);
    try std.testing.expect(std.mem.find(u8, ran.stderr, "packages-fetch: try 3 in ") != null);
    const last = std.mem.find(u8, ran.stderr, "packages-fetch: the packages preflight's build asks for could not be fetched, 3 tries (the most there may be): ") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, ran.stderr[last..], "absent") != null);
}

test "a network that answers nothing is tried again and ends the fetch at its bound, named, whatever its tries have left" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // the stand-in for a stalled zig is a shell script
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // A network that answers nothing stalls the build that asks for packages, not the blank one
    // that compiles Zig's Maker and asks for none.
    try tmp.dir.writeFile(io, .{ .sub_path = "stalled", .data = "#!/bin/sh\ncase \"$*\" in *packages-fetch-maker*) exit 0;; esac\nexec sleep 60\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const began = std.Io.Timestamp.now(io, .awake);
    const ran = try seam.build(a, io, .{ .argv = &.{ try program(a, test_options.packages_fetch), "--zig", try std.Io.Dir.path.join(a, &.{ root, "stalled" }), "--within", "3", "--wait", "0", "--", "--build-file", "build.zig" }, .cwd = .{ .path = root } });
    const took = began.durationTo(.now(io, .awake));
    try std.testing.expect(ran.term == .exited and ran.term.exited == 1);
    try std.testing.expect(std.mem.find(u8, ran.stderr, "could not be fetched, 2 tries (no time for another in the 3 s they have without a package): no answer in ") != null);
    // One stalled zig alone would have run for 60 s.
    try std.testing.expect(took.toSeconds() < 30);
}

test "a try that brought a package gives the next all of the tries' time again" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // the stand-in for zig is a shell script
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // Each try takes five of the eight seconds the tries have together: the first brings a package
    // and is refused another, and the three seconds it left are too few for the second.
    try tmp.dir.writeFile(io, .{ .sub_path = "slow", .data =
        \\#!/bin/sh
        \\case "$*" in *packages-fetch-maker*) exit 0;; esac
        \\sleep 5
        \\if [ -f "$ZIG_GLOBAL_CACHE_DIR/p/one.tar.gz" ]; then exit 0; fi
        \\mkdir -p "$ZIG_GLOBAL_CACHE_DIR/p"; touch "$ZIG_GLOBAL_CACHE_DIR/p/one.tar.gz"
        \\echo "build.zig.zon:9:20: error: unable to unpack tarball to temporary directory: ReadFailed" >&2
        \\exit 1
        \\
    , .flags = .{ .permissions = .fromMode(0o755) } });
    var env = try environment(a);
    try env.put("ZIG_GLOBAL_CACHE_DIR", try std.Io.Dir.path.join(a, &.{ root, "global" }));
    const ran = try seam.build(a, io, .{ .argv = &.{ try program(a, test_options.packages_fetch), "--zig", try std.Io.Dir.path.join(a, &.{ root, "slow" }), "--limit", "8", "--within", "8", "--wait", "0", "--", "--build-file", "build.zig" }, .cwd = .{ .path = root }, .environ_map = &env });
    errdefer std.debug.print("{s}\n", .{ran.stderr});
    try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
    try std.testing.expect(std.mem.find(u8, ran.stderr, "packages-fetch: try 2 in ") != null);
}

test "Zig's Maker is compiled before the tries and outside their limit: a cold first build longer than a try's limit fetches" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // the stand-in for zig is a shell script
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // A zig whose first build compiles its Maker, longer than a try may take, and keeps it only
    // once that build ends, as Zig does; a build that finds it made answers at once (warp's ci
    // 50080053531: a Windows toolchain job's tries each ran out compiling it, and kept nothing).
    const made = try std.Io.Dir.path.join(a, &.{ root, "maker-made" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cold", .data = try a.print("#!/bin/sh\nif [ ! -f '{s}' ]; then sleep 4; touch '{s}'; fi\nexit 0\n", .{ made, made }), .flags = .{ .permissions = .fromMode(0o755) } });
    const ran = try seam.build(a, io, .{ .argv = &.{ try program(a, test_options.packages_fetch), "--zig", try std.Io.Dir.path.join(a, &.{ root, "cold" }), "--limit", "2", "--within", "20", "--wait", "0", "--", "--build-file", "build.zig" }, .cwd = .{ .path = root } });
    if (ran.term != .exited or ran.term.exited != 0) std.debug.print("{s}\n", .{ran.stderr});
    try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
    // The first try fetched: no try ran out.
    try std.testing.expect(std.mem.find(u8, ran.stderr, "no answer") == null);
    try tmp.dir.access(io, "maker-made", .{});
    // The blank build is gone.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".zig-cache/packages-fetch-maker", .{}));
}

test "the tries' budget starts once Zig's Maker is compiled: a slow compile leaves the tries all of it, and a try with no answer is made again and fetches" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // the stand-in for zig is a shell script
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // preflight's ci 50426510644: a macOS toolchain job's Maker compile took 94 s of its 150, its
    // first try no answer in the 56 s left, and no second try was made. Here the Maker takes 3 s
    // of a 4 s budget; the first try gets no answer, the second fetches at once.
    const asked = try std.Io.Dir.path.join(a, &.{ root, "asked" });
    try tmp.dir.writeFile(io, .{ .sub_path = "slow", .data = try a.print(
        \\#!/bin/sh
        \\case "$*" in *packages-fetch-maker*) sleep 3; exit 0;; esac
        \\if [ ! -f '{s}' ]; then touch '{s}'; exec sleep 60; fi
        \\exit 0
        \\
    , .{ asked, asked }), .flags = .{ .permissions = .fromMode(0o755) } });
    const ran = try seam.build(a, io, .{ .argv = &.{ try program(a, test_options.packages_fetch), "--zig", try std.Io.Dir.path.join(a, &.{ root, "slow" }), "--limit", "2", "--within", "4", "--wait", "0", "--", "--build-file", "build.zig" }, .cwd = .{ .path = root } });
    if (ran.term != .exited or ran.term.exited != 0) std.debug.print("{s}\n", .{ran.stderr});
    try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
    try std.testing.expect(std.mem.find(u8, ran.stderr, "packages-fetch: no answer in 2 s\npackages-fetch: try 2 in ") != null);
}
