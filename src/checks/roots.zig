//! The places a recorded run's paths are in (`replay.zig`). A compile job and the jobs that
//! replay its runs share no path but by chance: a Mac's suite compiles on Linux, whose checkout
//! and Zig are elsewhere, and a replaying job fetches no package. So a run is recorded with each
//! place by name, and the replay puts its own there: the caches the compile carries, the
//! package's checkout, preflight's own program, Zig and its library. Another package a run names
//! a file of is carried with the caches, as a replay's checkout has fetched none. A path in none
//! of these is nowhere a replay can be sure of, so recording it is refused.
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
    /// This preflight's own program, which a build holds its sources to its rules with
    /// (`-Dci-checks`): each job has one built for its machine.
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

    /// The place `text` starts in, the deepest where one holds another (caches in a checkout).
    fn within(roots: Roots, text: []const u8) ?Found {
        var found: Found = .{ .root = "", .place = null };
        for (std.enums.values(Place)) |place| {
            const root = roots.at(place) orelse continue;
            if (root.len > found.root.len and under(root, text)) found = .{ .root = root, .place = place };
        }
        for (roots.packages) |root| if (root.len > found.root.len and under(root, text)) {
            found = .{ .root = root, .place = null };
        };
        if (found.root.len == 0) return null;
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
    /// system's; what follows the place stays as the run wrote it.
    pub fn name(roots: Roots, a: std.mem.Allocator, text: []const u8, named_packages: *std.array_hash_map.String(void)) ![]const u8 {
        var named: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            const found = (if (starts(text, i)) roots.within(text[i..]) else null) orelse {
                try named.append(a, text[i]);
                i += 1;
                continue;
            };
            if (found.place) |place| {
                try named.appendSlice(a, switch (place) {
                    inline else => |known| mark(known),
                });
            } else {
                try named_packages.put(a, found.root, {});
                try named.appendSlice(a, try a.print("{s}/{s}", .{ comptime mark(.cache) ++ "/" ++ carried, try carriedName(a, found.root) }));
            }
            i += found.root.len;
        }
        return named.items;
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

fn separator(byte: u8) bool {
    return byte == '/' or (builtin.target.os.tag == .windows and byte == '\\');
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
        const named = try roots.name(a, counts, &packages);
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

/// This job's places, for the runs recorded under `dir` (`<caches>/preflight-runs/<kind>`).
pub fn here(c: src.Context, environ: *const std.process.Environ.Map, dir: []const u8) !Roots {
    const zig = try installed(c, environ);
    return .{
        .cache = cacheOf(dir),
        .package = try c.directory().realPathFileAlloc(c.io, ".", c.a),
        .preflight = try std.process.executablePathAlloc(c.io, c.a),
        .zig = zig,
        .zig_lib = if (zig) |program| try path.join(c.a, &.{ path.dirname(program).?, "lib" }) else null,
    };
}

/// The caches' root, of `dir` in it: `<caches>/preflight-runs/<kind>`.
pub fn cacheOf(dir: []const u8) []const u8 {
    return path.dirname(path.dirname(dir) orelse "") orelse "";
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
        const named = try linux.name(a, case[0], &packages);
        try std.testing.expectEqualStrings(case[1], try mac.fill(a, named));
    }
    try std.testing.expectEqualDeep(linux.packages, packages.keys());
    const named = try linux.name(a, "--zig=/opt/zig/zig", &packages);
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
