//! The places a recorded run's paths are in (`replay.zig`). A compile job and the jobs that
//! replay its runs share no path but by chance: a Mac's suite compiles on Linux, whose checkout
//! and Zig are elsewhere, and a replaying job fetches no package. So a run is recorded with each
//! place by name, and the replay puts its own there: the caches the compile carries, the
//! package's checkout, preflight's own program, Zig and its library. Another package a run names
//! a file of is carried with the caches, as a replay's checkout has fetched none. A path in none
//! of these is nowhere a replay can be sure of, so recording it is refused.
//!
//! A path is in the place it leads to, however it is written: each is resolved before it is
//! matched. bay's development build takes the package as `../../.` from its own directory, so
//! Zig gives every path in it as `<package>/.zig-cache/bay/../../<path>`, which read as written
//! is in what a build makes.
const std = @import("std");
const builtin = @import("builtin");
const src = @import("source.zig");
const input = @import("input.zig");
const format = @import("../recorded.zig");
const path = std.Io.Dir.path;

/// What a build makes in a package's checkout, which no other job's checkout has.
const made = [_][]const u8{ format.package_cache, "zig-out", "zig-pkg", ".git" };
/// Where the compile carries the packages its runs name, beside the runs.
const carried = format.directory ++ "/packages";

pub const Roots = struct {
    /// The caches' root, which the compile carries and a replay unpacks.
    cache: []const u8,
    package: []const u8,
    /// The directory of this preflight's own programs (`programs`): the checks a build holds its
    /// sources to its rules with (`-Dci-checks`) and, in a hosted job, the toolchain beside them,
    /// preflight-vm and each test machine's first process among it (`vm.Programs`), which a
    /// machine's booted run names. Each job has them built for its machine; a package in a
    /// directory of its repository has them outside its checkout, in no other place.
    preflight: []const u8,
    /// Null where the job has none: only a run that names it needs it.
    zig: ?[]const u8 = null,
    zig_lib: ?[]const u8 = null,
    /// The other packages the recorded run names files of, each at its root: Zig's unpacked one,
    /// bay's copy of one, or a directory beside the package. A replay has none.
    packages: []const []const u8 = &.{},

    const Place = enum { cache, package, preflight, zig, zig_lib };

    fn at(roots: Roots, place: Place) ?[]const u8 {
        return switch (place) {
            inline else => |field| @field(roots, @tagName(field)),
        };
    }

    const Found = struct {
        root: []const u8,
        /// Null for one of `packages`.
        place: ?Place,
    };

    /// The deepest place `text` is written in, where one holds another (caches in a checkout).
    fn deepest(roots: Roots, text: []const u8) ?Found {
        var found: Found = .{ .root = "", .place = null };
        for (std.enums.values(Place)) |place| {
            const root = roots.at(place) orelse continue;
            if (root.len > found.root.len and under(root, text)) found = .{ .root = root, .place = place };
        }
        for (roots.packages) |root| if (root.len > found.root.len and under(root, text)) {
            found = .{ .root = root, .place = null };
        };
        return if (found.root.len == 0) null else found;
    }

    /// The place `text`, resolved, starts in; null for what a build makes in the package, which
    /// no other job's checkout has.
    fn within(roots: Roots, text: []const u8) ?Found {
        const found = roots.deepest(text) orelse return null;
        if (found.place == .package) {
            const rest = text[found.root.len..];
            if (rest.len == 0 or !separator(rest[0])) return found;
            // The counts a run writes anew, in the caches a replay has.
            if (under(format.counts_directory, rest[1..])) return .{ .root = text[0 .. found.root.len + 1 + format.package_cache.len], .place = .cache };
            for (made) |directory| if (under(directory, rest[1..])) return null;
        }
        return found;
    }

    /// `text` with each path in a place written from the place's name (`mark`), and one in
    /// another package from where the compile carries it, its root added to `named_packages`. What
    /// this writes has `/` on every system, as Windows reads it too and the replay may be another
    /// system's; what follows the place stays as the run wrote it, but for a path written
    /// through `.`, `..` or an empty name, which is written as it resolves.
    pub fn name(roots: Roots, io: std.Io, a: std.mem.Allocator, text: []const u8, given: Given, named_packages: *std.array_hash_map.String(void)) ![]const u8 {
        var named: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            if (!starts(text, i)) {
                try named.append(a, text[i]);
                i += 1;
                continue;
            }
            if (roots.indirect(text[i..], given)) |written| {
                const leads = try resolved(io, a, written);
                if (roots.within(leads)) |found| {
                    try put(a, &named, found, named_packages);
                    try named.appendSlice(a, leads[found.root.len..]);
                } else try named.appendSlice(a, written);
                i += written.len;
                continue;
            }
            const found = roots.within(text[i..]) orelse {
                try named.append(a, text[i]);
                i += 1;
                continue;
            };
            try put(a, &named, found, named_packages);
            i += found.root.len;
        }
        return named.items;
    }

    /// How an argument was given: as a path, the whole of it, or as text that may hold some.
    pub const Given = enum { path, text };

    /// The path `text` starts with, where it is whole and written through `.`, `..` or an empty
    /// name: read as written it may start in another place than it leads to. Null for any other.
    fn indirect(roots: Roots, text: []const u8, given: Given) ?[]const u8 {
        if (!path.isAbsolute(text) or (text.len > 1 and separator(text[1]))) return null;
        var end = text.len;
        if (given == .text) {
            // A place's own name may hold what ends a path in text, as a space does.
            end = if (roots.deepest(text)) |found| found.root.len else 0;
            while (end < text.len and (pathByte(text[end]) or separator(text[end]) or (builtin.target.os.tag == .windows and end == 1 and text[end] == ':'))) end += 1;
        }
        const written = text[0..end];
        var names = std.mem.splitAny(u8, written, separators);
        _ = names.first();
        while (names.next()) |part| {
            const last = names.peek() == null;
            if ((part.len == 0 and !last) or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return written;
        }
        return null;
    }

    fn put(a: std.mem.Allocator, named: *std.ArrayList(u8), found: Found, named_packages: *std.array_hash_map.String(void)) !void {
        if (found.place) |place| {
            try named.appendSlice(a, switch (place) {
                inline else => |known| mark(known),
            });
        } else {
            try named_packages.put(a, found.root, {});
            try named.appendSlice(a, try a.print("{s}/{s}", .{ comptime mark(.cache) ++ "/" ++ carried, try carriedName(a, found.root) }));
        }
    }

    /// `text`, as `name` wrote it, with this job's places.
    pub fn fill(roots: Roots, a: std.mem.Allocator, text: []const u8) ![]const u8 {
        var filled = text;
        inline for (comptime std.enums.values(Place)) |place| if (std.mem.find(u8, filled, mark(place)) != null) {
            filled = try std.mem.replaceOwned(u8, a, filled, mark(place), roots.at(place) orelse return error.NoZigForRun);
        };
        return filled;
    }
};

/// A place's name in a recorded run. No argument or variable holds a zero byte, so none is
/// taken for one.
fn mark(comptime place: Roots.Place) []const u8 {
    return "\x00" ++ @tagName(place) ++ "\x00";
}

/// Whether `named` (`Roots.name`'s) is in a place from `start`.
pub fn placed(named: []const u8, start: usize) bool {
    return named.len > start and named[start] == 0;
}

/// What divides a path's names on this system.
const separators = if (builtin.target.os.tag == .windows) "/\\" else "/";

fn separator(byte: u8) bool {
    return std.mem.findScalar(u8, separators, byte) != null;
}

/// `written`, an absolute path, as the path it leads to, with no `.`, `..` or empty name, and
/// its last separator where it has one. `..` after a link leaves the directory the link leads
/// to, not the one that holds it, everywhere but on Windows, which resolves it as text.
fn resolved(io: std.Io, a: std.mem.Allocator, written: []const u8) ![]const u8 {
    const led = if (builtin.target.os.tag == .windows) null else try throughLinks(io, a, written);
    const plain = try path.resolveAlloc(a, &.{led orelse written});
    return if (separator(written[written.len - 1]) and !separator(plain[plain.len - 1])) std.mem.concat(a, u8, &.{ plain, "/" }) else plain;
}

/// `written` from where its last `..` leads, where a link before it leads that elsewhere than
/// its text does; null where they agree, or where this machine has no such directory.
fn throughLinks(io: std.Io, a: std.mem.Allocator, written: []const u8) !?[]const u8 {
    var up: []const u8 = "";
    var names = std.mem.splitScalar(u8, written, '/');
    while (names.next()) |part| if (std.mem.eql(u8, part, "..")) {
        up = written[0 .. names.index orelse written.len];
    };
    if (up.len == 0) return null;
    const real = try realOf(io, a, up) orelse return null;
    const read = try realOf(io, a, try path.resolveAlloc(a, &.{up})) orelse return null;
    if (std.mem.eql(u8, real, read)) return null;
    return try std.mem.concat(a, u8, &.{ real, "/", written[up.len..] });
}

fn realOf(io: std.Io, a: std.mem.Allocator, name: []const u8) !?[]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, name, a) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        // No such directory here, or one this user may not read: its text is what there is.
        else => null,
    };
}

/// Whether `text` starts with the path `root` or one under it.
fn under(root: []const u8, text: []const u8) bool {
    if (root.len == 0 or text.len < root.len) return false;
    for (root, text[0..root.len]) |left, right| {
        if (separator(left) and separator(right)) continue;
        // Windows' paths are one whatever their case.
        if (if (builtin.target.os.tag == .windows) std.ascii.toLower(left) != std.ascii.toLower(right) else left != right) return false;
    }
    return text.len == root.len or separator(text[root.len]) or !pathByte(text[root.len]);
}

test "the counts of a package built in another cache are placed in the caches, and nothing else its build makes is placed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var packages: std.array_hash_map.String(void) = .empty;
    const counts = "--preflight-records=/w/relic/" ++ format.counts_directory;
    // A cache of its own place, shared with other packages, and the package's own.
    for ([_][]const u8{ "/shared", "/w/relic/.zig-cache" }) |cache| {
        const roots: Roots = .{ .cache = cache, .package = "/w/relic", .preflight = "/p/preflight" };
        const named = try roots.name(std.testing.io, a, counts, .text, &packages);
        try std.testing.expectEqualStrings("--preflight-records=" ++ comptime mark(.cache) ++ "/preflight-counts", named);
        const there: Roots = .{ .cache = "/job/caches", .package = "/job/relic", .preflight = "/p/preflight" };
        try std.testing.expectEqualStrings("--preflight-records=/job/caches/preflight-counts", try there.fill(a, named));
    }
    const apart: Roots = .{ .cache = "/shared", .package = "/w/relic", .preflight = "/p/preflight" };
    for ([_][]const u8{ "/w/relic/.zig-cache/preflight-counts-2", "/w/relic/.zig-cache/o/1", "/w/relic/zig-out" }) |other| {
        try std.testing.expect(apart.within(other) == null);
    }
    try std.testing.expectEqual(@as(usize, 0), packages.count());
}

test "a program beside preflight's own, in the toolchain's directory, is placed there when the package is a directory of its repository" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var packages: std.array_hash_map.String(void) = .empty;
    // The toolchain at the repository's root, the package in a directory of it: preflight-vm,
    // which a booted run names first, is in no place but preflight's.
    const compile: Roots = .{ .cache = "/opt/caches", .package = "/w/repo/packages/relic", .preflight = "/w/repo/.preflight-bin/linux" };
    const named = try compile.name(std.testing.io, a, "/w/repo/.preflight-bin/linux/preflight-vm", .text, &packages);
    try std.testing.expectEqualStrings(comptime mark(.preflight) ++ "/preflight-vm", named);
    const job: Roots = .{ .cache = "/job/caches", .package = "/job/repo/packages/relic", .preflight = "/job/repo/.preflight-bin/linux" };
    try std.testing.expectEqualStrings("/job/repo/.preflight-bin/linux/preflight-vm", try job.fill(a, named));
    try std.testing.expectEqual(@as(usize, 0), packages.count());
}

/// Whether `byte` goes on with a file's name, so that `/a/relic` does not hold `/a/relic-2`.
fn pathByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte >= 0x80 or std.mem.findScalar(u8, "._-+@~", byte) != null;
}

/// Whether a path may start at `i` of `text`: at its start, after what no file's name holds
/// (`--x=/a`, `/a:/b`), after an option's letters (`-I/a`) or a scheme (`file:///a`), and not
/// within a longer path, whose `/x/opt/zig` is none of `/opt/zig`.
fn starts(text: []const u8, i: usize) bool {
    var from = i;
    while (from > 0 and pathByte(text[from - 1])) from -= 1;
    const after_path = from > 0 and separator(text[from - 1]);
    if (from == i) return !after_path or std.mem.endsWith(u8, text[0..i], "://");
    return text[from] == '-' and !after_path;
}

/// The path outside every place that `named`, an argument or variable given as text, names
/// where the compile's machine has it: another machine may not. Null for none.
pub fn stray(io: std.Io, named: []const u8) std.Io.Cancelable!?[]const u8 {
    for (0..named.len) |i| {
        if (!path.isAbsolute(named[i..]) or !starts(named, i)) continue;
        // What follows the path in the text, or, as a path may hold a space, none of it.
        var end = i;
        while (end < named.len and (pathByte(named[end]) or separator(named[end]) or (builtin.target.os.tag == .windows and end == i + 1 and named[end] == ':'))) end += 1;
        for ([_][]const u8{ named[i..], named[i..end] }) |outside| {
            // The root directory is every machine's.
            if (std.mem.trimEnd(u8, outside, "/\\").len < 2 or std.mem.findScalar(u8, outside, 0) != null) continue;
            std.Io.Dir.cwd().access(io, outside, .{}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                // There, and kept from this user: the compile's machine has it.
                error.AccessDenied, error.PermissionDenied => {},
                // This machine has no such path: text that only looks like one, as a route does.
                else => continue,
            };
            return outside;
        }
    }
    return null;
}

/// The directory the package at `root` is carried in: its own name, and its root's hash, as two
/// packages beside each other's may share one.
fn carriedName(a: std.mem.Allocator, root: []const u8) ![]const u8 {
    return a.print("{s}-{x}", .{ path.basename(root), std.hash.Wyhash.hash(0, root) });
}

/// Carries the package at `root`, but for what a build makes in it, with the caches at `cache`.
/// The runs are recorded side by side, so it is copied whole under a name of its own and put
/// in place at once; one another run put there first is the same.
pub fn carry(c: src.Context, cache: []const u8, root: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const to = try path.join(c.a, &.{ cache, carried, try carriedName(c.a, root) });
    if (cwd.access(c.io, to, .{})) |_| return else |err| if (err != error.FileNotFound) return err;
    var random: u64 = undefined;
    c.io.random(std.mem.asBytes(&random));
    const making = try c.a.print("{s}.{x}", .{ to, random });
    var from = try cwd.openDir(c.io, root, .{ .iterate = true });
    defer from.close(c.io);
    try cwd.createDirPath(c.io, making);
    var into = try cwd.openDir(c.io, making, .{});
    {
        defer into.close(c.io);
        var walker = try from.walkSelectively(c.a);
        defer walker.deinit();
        while (try walker.next(c.io)) |entry| switch (entry.kind) {
            .directory => {
                if (for (made) |directory| {
                    if (std.mem.eql(u8, entry.path, directory)) break true;
                } else false) continue;
                try into.createDirPath(c.io, entry.path);
                try walker.enter(c.io, entry);
            },
            .file => try from.copyFile(entry.path, into, entry.path, c.io, .{}),
            .sym_link => {
                var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                try into.symLink(c.io, try input.link(c.io, from, entry.path, &buffer), entry.path, .{});
            },
            else => {},
        };
    }
    cwd.rename(making, cwd, to, c.io) catch |err| {
        cwd.access(c.io, to, .{}) catch return err;
        try cwd.deleteTree(c.io, making);
    };
}

/// This job's places, for the runs recorded under `dir` (`<caches>/preflight-runs/<suite>/<kind>`).
pub fn here(c: src.Context, environ: *const std.process.Environ.Map, dir: []const u8) !Roots {
    const zig = try installed(c, environ);
    return .{
        .cache = cacheOf(dir),
        .package = try c.directory().realPathFileAlloc(c.io, ".", c.a),
        .preflight = try programs(c),
        .zig = zig,
        .zig_lib = if (zig) |program| try path.join(c.a, &.{ path.dirname(program).?, "lib" }) else null,
    };
}

/// The directory this preflight's program runs from, which holds the toolchain it came with.
pub fn programs(c: src.Context) ![]const u8 {
    const program = try std.process.executablePathAlloc(c.io, c.a);
    return path.dirname(program) orelse program;
}

/// The caches' root, of `dir` in it (`<caches>/preflight-runs/<suite>/<kind>`): the directory
/// that holds the runs' (`recorded.directory`); empty where `dir` is under none.
pub fn cacheOf(dir: []const u8) []const u8 {
    var at = dir;
    while (path.dirname(at)) |parent| : (at = parent) {
        if (std.mem.eql(u8, path.basename(at), format.directory)) return parent;
    }
    return "";
}

/// The job's Zig: `ZIG`, or the first on its path; null where it has none.
fn installed(c: src.Context, environ: *const std.process.Environ.Map) !?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    const given = environ.get("ZIG") orelse "";
    if (path.isAbsolute(given)) return cwd.realPathFileAlloc(c.io, given, c.a) catch null;
    var dirs = std.mem.tokenizeScalar(u8, environ.get("PATH") orelse "", path.delimiter);
    while (dirs.next()) |dir| {
        const program = try path.join(c.a, &.{ dir, if (builtin.target.os.tag == .windows) "zig.exe" else "zig" });
        return cwd.realPathFileAlloc(c.io, program, c.a) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            // No Zig in this directory of the path: the next may hold it.
            else => continue,
        };
    }
    return null;
}

test "the caches' root of a suite's recorded runs is the directory that holds the runs', whatever the suite" {
    try std.testing.expectEqualStrings("/opt/caches", cacheOf("/opt/caches/preflight-runs/0/tests"));
    try std.testing.expectEqualStrings("/opt/caches", cacheOf("/opt/caches/preflight-runs/2/setup"));
    try std.testing.expectEqualStrings("", cacheOf("/opt/caches/runs/0/tests"));
}

test "a recorded path is written from the place it is in and filled with another job's, and one in no place is stray" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's macOS suite, compiled on Linux.
    const linux: Roots = .{ .cache = "/opt/caches", .package = "/home/runner/work/relic/relic", .preflight = "/home/runner/work/_temp/preflight", .zig = "/opt/zig/zig", .zig_lib = "/opt/zig/lib", .packages = &.{ "/home/runner/work/relic/relic/zig-pkg/dep-1.0.0-abc", "/home/runner/work/relic/relic/.zig-cache/bay/forks/tool-2.0.0-def" } };
    const mac: Roots = .{ .cache = "/opt/caches", .package = "/Users/runner/work/relic/relic", .preflight = "/Users/runner/work/_temp/preflight", .zig = "/Users/runner/zig/zig", .zig_lib = "/Users/runner/zig/lib" };
    var packages: std.array_hash_map.String(void) = .empty;
    for ([_][2][]const u8{
        .{ "/opt/caches/local/o/ab/test", "/opt/caches/local/o/ab/test" },
        .{ "--config=/home/runner/work/relic/relic/ci/x.json", "--config=/Users/runner/work/relic/relic/ci/x.json" },
        .{ "/home/runner/work/relic/relic", "/Users/runner/work/relic/relic" },
        .{ "/home/runner/work/_temp/preflight", "/Users/runner/work/_temp/preflight" },
        .{ "/opt/zig/zig", "/Users/runner/zig/zig" },
        .{ "/opt/zig/lib/std", "/Users/runner/zig/lib/std" },
        .{ "/home/runner/work/relic/relic/zig-pkg/dep-1.0.0-abc/data", try a.print("/opt/caches/preflight-runs/packages/{s}/data", .{try carriedName(a, linux.packages[0])}) },
        .{ "/home/runner/work/relic/relic/.zig-cache/bay/forks/tool-2.0.0-def/x.zig", try a.print("/opt/caches/preflight-runs/packages/{s}/x.zig", .{try carriedName(a, linux.packages[1])}) },
        // What a build made in the compile's checkout is in no other.
        .{ "/home/runner/work/relic/relic/zig-pkg/other-1.0.0/data", "/home/runner/work/relic/relic/zig-pkg/other-1.0.0/data" },
        .{ "/home/runner/work/relic/relic/zig-out", "/home/runner/work/relic/relic/zig-out" },
        .{ "-I/opt/zig/lib:/opt/caches/x file:///opt/zig/lib", "-I/Users/runner/zig/lib:/opt/caches/x file:///Users/runner/zig/lib" },
        // A longer path that ends as a place does.
        .{ "/mnt/opt/zig/lib/std", "/mnt/opt/zig/lib/std" },
        .{ "--at=/mnt//opt/zig/lib", "--at=/mnt//opt/zig/lib" },
        // Another directory whose name only starts as the checkout's does.
        .{ "/home/runner/work/relic/relic-2/x", "/home/runner/work/relic/relic-2/x" },
        .{ "plain", "plain" },
    }) |case| {
        const named = try linux.name(std.testing.io, a, case[0], .text, &packages);
        try std.testing.expectEqualStrings(case[1], try mac.fill(a, named));
    }
    try std.testing.expectEqualDeep(linux.packages, packages.keys());
    const named = try linux.name(std.testing.io, a, "--zig=/opt/zig/zig", .text, &packages);
    try std.testing.expect(placed(named, "--zig=".len));
    try std.testing.expectError(error.NoZigForRun, (Roots{ .cache = "/c", .package = "/p", .preflight = "/f" }).fill(a, named));
    // Text given as an argument: a path this machine has, in no place, is refused; what only
    // looks like one, a route, is text.
    const here_is = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", a);
    try std.testing.expectEqualStrings(here_is, (try stray(std.testing.io, try a.print("--at={s}", .{here_is}))).?);
    try std.testing.expectEqualStrings(here_is, (try stray(std.testing.io, try a.print("-L{s},end", .{here_is}))).?);
    try std.testing.expectEqual(null, try stray(std.testing.io, "/no/such/route"));
    try std.testing.expectEqual(null, try stray(std.testing.io, "/"));
    try std.testing.expectEqual(null, try stray(std.testing.io, named));
}

test "a path is in the place it leads to, however it is written: through bay's own directory in the package, out of a place, or through a link" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    // relic's ci 49775577887: bay's development build has the package as `../../.`.
    const compile: Roots = .{ .cache = "/opt/caches", .package = "/w/my relic", .preflight = "/w/preflight", .packages = &.{"/w/my relic/zig-pkg/dep-1.0.0-abc"} };
    const job: Roots = .{ .cache = "/job/caches", .package = "/job/relic", .preflight = "/job/preflight" };
    const dep = try a.print("/job/caches/preflight-runs/packages/{s}", .{try carriedName(a, compile.packages[0])});
    var packages: std.array_hash_map.String(void) = .empty;
    for ([_][2][]const u8{
        .{ "/w/my relic/.zig-cache/bay/../../.zig-cache/preflight-counts", "/job/caches/preflight-counts" },
        .{ "/w/my relic/.zig-cache/bay/../../src/x.zig", "/job/relic/src/x.zig" },
        .{ "/w/my relic/.zig-cache/bay/../../.", "/job/relic" },
        .{ "/w/my relic/.zig-cache/bay/../../data/", "/job/relic/data/" },
        .{ "/w/my relic/./src//x.zig", "/job/relic/src/x.zig" },
        .{ "/w/my relic/.zig-cache/bay/../../zig-pkg/dep-1.0.0-abc/data", try a.print("{s}/data", .{dep}) },
        .{ "/w/other/../preflight", "/job/preflight" },
        // Names that hold dots and lead nowhere else are as written.
        .{ "/w/my relic/src/..x/...", "/job/relic/src/..x/..." },
    }) |case| {
        // Given whole, then as text with what may stand around a path.
        const whole = try compile.name(io, a, case[0], .path, &packages);
        try std.testing.expect(placed(whole, 0));
        try expectPath(a, case[1], try job.fill(a, whole));
        const text = try compile.name(io, a, try a.print("--at={s},end", .{case[0]}), .text, &packages);
        try expectPath(a, try a.print("--at={s},end", .{case[1]}), try job.fill(a, text));
    }
    try std.testing.expectEqualDeep(compile.packages, packages.keys());
    // One that leads out of every place, or to what a build makes, is in none, whatever it
    // starts in: it stays as written, for its refusal to name.
    for ([_][]const u8{ "/w/my relic/../other/x", "/opt/caches/../x", "/w/my relic/src/../zig-out/x", "/w/my relic//.zig-cache/o/1" }) |outside| {
        for (std.enums.values(Roots.Given)) |given| try std.testing.expectEqualStrings(outside, try compile.name(io, a, outside, given, &packages));
    }
    if (builtin.target.os.tag == .windows) return;
    // `..` after a link leaves what it leads to: `package/link/../x` is `away/x`, in no place.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "package/src", "away/in" }) |sub| try tmp.dir.createDirPath(io, sub);
    try tmp.dir.symLink(io, "../away/in", "package/link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../package/src", "away/back", .{ .is_directory = true });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const linked: Roots = .{ .cache = "/opt/caches", .package = try path.join(a, &.{ root, "package" }), .preflight = "/w/preflight" };
    const out = try path.join(a, &.{ root, "package/link/../x" });
    try std.testing.expectEqualStrings(out, try linked.name(io, a, out, .path, &packages));
    const back = try linked.name(io, a, try path.join(a, &.{ root, "away/back/../x" }), .path, &packages);
    try std.testing.expectEqualStrings("/job/relic/x", try job.fill(a, back));
}

/// Two paths alike but for the separator: what resolves one on Windows writes `\`.
fn expectPath(a: std.mem.Allocator, expected: []const u8, actual: []const u8) !void {
    const slashed = try a.dupe(u8, actual);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, slashed, '\\', '/');
    try std.testing.expectEqualStrings(expected, slashed);
}
