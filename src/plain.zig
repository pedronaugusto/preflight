//! A package's graph as plain `zig build` fetches it: each dependency's own
//! manifest, as published, with no selection over the pins. bay picks one
//! revision of each package for a build it runs; Zig takes every pin as
//! written, so two packages that pin a third at two revisions link both, and a
//! package that builds under bay breaks for a consumer that builds without it.
const std = @import("std");
const aegis = @import("aegis");
const input = @import("build/input.zig");
const nested = @import("nested.zig");

/// One revision of a package in the graph, and the package that pins it.
pub const Revision = struct { hash: []const u8, by: []const u8 };

/// A package the graph holds at more than one revision.
pub const Conflict = struct { package: []const u8, revisions: []const Revision };

/// What the walk found: the packages held at more than one revision, or a pin whose fetch failed.
pub const Found = union(enum) { conflicts: []const Conflict, fetch_failed: FetchFailure };

/// A pin `zig fetch` could not fetch: its url, how the fetch ended, and what it said on stderr.
pub const FetchFailure = struct { url: []const u8, term: std.process.Child.Term, stderr: []const u8 };

/// Where the walk finds each pinned package as published.
pub const Packages = struct {
    /// Zig's global cache, whose `p/<hash>.tar.gz` is the package as fetched (Zig 0.17's
    /// archive, its files under a top directory named by the hash): the caller's, which opens
    /// and closes it.
    global: aegis.own.Unowned(std.Io.Dir),
    /// The Zig that fetches a pin the cache lacks, or null to fetch nothing.
    zig: ?[]const u8 = null,
    /// preflight's bound program (`bound.zig`), each fetch run under it, ended once it makes no
    /// progress for `stall`; null runs a fetch with no bound but the job's.
    bound: ?[]const u8 = null,
    stall: Stall = fetch_stall,
    /// The environment each fetch runs in, or null for the caller's. Zig's fetch takes its proxy from
    /// `http_proxy`, `https_proxy` and `all_proxy` and reads no `no_proxy`, so a fetch from the
    /// machine itself under a caller's proxy goes to that proxy.
    environ: ?*const std.process.Environ.Map = null,
};

/// How long a fetch may make no progress (its processes use no CPU time) before it is ended:
/// Zig's fetch has no read timeout, so a download GitHub stops answering waits, silent, until the
/// job's time runs out (uplink's cold consumer, 60 minutes on a stalled read locally). The
/// fetch phase's attempts have the same (`checks/command.zig`'s `stall`).
pub const fetch_stall: Stall = .literal("60s");

/// A fetch's stall bound, in the nanoseconds the bound program reads.
pub const Stall = aegis.units.Duration(.nanosecond, u64);

/// The packages the graph of the package whose manifest is `root`, named
/// `name`, holds at more than one revision, but for those its `.coexist`
/// names on different lines. A lazy pin is followed only when it is fetched
/// already: a consumer fetches one only when its build asks for it. A pin whose fetch fails
/// ends the walk, named with what the fetch said.
pub fn conflicts(a: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8, packages: Packages) !Found {
    var seen: std.array_hash_map.String(std.ArrayList(Revision)) = .empty;
    var walked: std.array_hash_map.String(void) = .empty;
    var pending: std.ArrayList(struct { text: []const u8, by: []const u8 }) = .empty;
    try pending.append(a, .{ .text = root, .by = name });
    while (pending.pop()) |manifest| {
        for (try nested.pinsIn(a, manifest.text, &.{"dependencies"})) |pin| {
            const package = packageOf(pin.hash);
            const entry = try seen.getOrPut(a, package);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            const known = for (entry.value_ptr.items) |revision| {
                if (std.mem.eql(u8, revision.hash, pin.hash)) break true;
            } else false;
            if (!known) try entry.value_ptr.append(a, .{ .hash = pin.hash, .by = manifest.by });
            if ((try walked.getOrPut(a, pin.hash)).found_existing) continue;
            switch (try published(a, io, packages, pin)) {
                .manifest => |text| try pending.append(a, .{ .text = text, .by = labelOf(pin.hash) }),
                .none => {},
                .failed => |failure| return .{ .fetch_failed = failure },
            }
        }
    }
    const coexist = try nested.coexistIn(a, root);
    var found: std.ArrayList(Conflict) = .empty;
    for (seen.keys(), seen.values()) |package, revisions| {
        if (revisions.items.len < 2) continue;
        const allowed = for (coexist) |each| {
            if (std.mem.eql(u8, each, package)) break onDifferentLines(revisions.items);
        } else false;
        if (!allowed) try found.append(a, .{ .package = package, .revisions = revisions.items });
    }
    return .{ .conflicts = found.items };
}

/// Writes what `failure` says: the pin, how its fetch ended, what it printed.
pub fn describeFetch(w: *std.Io.Writer, failure: FetchFailure) std.Io.Writer.Error!void {
    try w.print("zig fetch {s} ", .{failure.url});
    switch (failure.term) {
        .exited => |code| try w.print("exited {d}", .{code}),
        .signal => |sig| try w.print("was ended by signal {t}", .{sig}),
        .stopped => |sig| try w.print("was stopped by signal {t}", .{sig}),
        .unknown => |code| try w.print("ended with status {d}", .{code}),
    }
    const said = std.mem.trim(u8, failure.stderr, " \t\r\n");
    if (said.len == 0) try w.writeAll(", printing nothing\n") else try w.print(":\n{s}\n", .{said});
}

const Published = union(enum) { manifest: []const u8, none, failed: FetchFailure };

/// The manifest of `pin` as published, fetched first when the cache lacks it and
/// the pin is not lazy; none when it is not there.
fn published(a: std.mem.Allocator, io: std.Io, packages: Packages, pin: nested.Pin) !Published {
    if (try cached(a, io, packages.global.get(), pin.hash)) |text| return .{ .manifest = text orelse return .none };
    const zig = packages.zig orelse return .none;
    if (pin.lazy) return .none;
    const fetch: []const []const u8 = &.{ zig, "fetch", pin.url };
    // Under the bound, a stalled fetch exits 1 and its stderr names the stall and the command.
    const argv = if (packages.bound) |bound|
        try std.mem.concat(a, []const u8, &.{ &.{ bound, try a.print("{d}", .{packages.stall.raw()}), "check-consumer's fetch", "--" }, fetch })
    else
        fetch;
    const fetched = try input.run(a, io, .{ .argv = argv, .environ_map = packages.environ }, .report);
    if (fetched.term != .exited or fetched.term.exited != 0) return .{ .failed = .{ .url = pin.url, .term = fetched.term, .stderr = fetched.stderr } };
    const text = try cached(a, io, packages.global.get(), pin.hash) orelse return error.FetchedPackageMissing;
    return .{ .manifest = text orelse return .none };
}

/// The manifest of the package `hash` in Zig's global cache `global`: null when the cache
/// lacks it, and a null manifest when its archive holds none (a package with no manifest pins
/// nothing). Zig 0.17 keeps a fetched package as `p/<hash>.tar.gz`, its files under a top
/// directory named `hash`, read here through the archive to the manifest alone.
fn cached(a: std.mem.Allocator, io: std.Io, global: std.Io.Dir, hash: []const u8) !??[]const u8 {
    const path = try std.Io.Dir.path.join(a, &.{ "p", try a.print("{s}.tar.gz", .{hash}) });
    const compressed = input.file(io, global, path, a, .package_archive) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    // std's gzip and tar, not warp's and hold's: this is build-script code, and Zig gives a build script no dependency's library modules.
    var source: std.Io.Reader = .fixed(compressed);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress: std.compress.flate.Decompress = .init(&source, .gzip, &window);
    var file_name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var link_name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var members: std.tar.Iterator = .init(&decompress.reader, .{ .file_name_buffer = &file_name, .link_name_buffer = &link_name });
    const wanted = try a.print("{s}/build.zig.zon", .{hash});
    while (try members.next()) |member| {
        if (member.kind != .file or !std.mem.eql(u8, member.name, wanted)) continue;
        if (member.size > manifest_limit) return error.ManifestTooLarge;
        var manifest: std.Io.Writer.Allocating = .init(a);
        try members.streamRemaining(member, &manifest.writer);
        return @as(?[]const u8, manifest.written());
    }
    return @as(?[]const u8, null);
}

/// The most a package's manifest in its archive holds that the walk reads, as a manifest on
/// disk (input's `.manifest`).
const manifest_limit = 1024 * 1024;

/// A package's name, from its hash: `name-version-digest`, a name holding no `-`. A package
/// whose manifest names none (a tarball with no `build.zig.zon`, as a grammar or a C library's
/// release is) Zig hashes as `N-V-<digest>`: it has no identity beside its bytes, so its whole
/// hash is its name, and no other pin is a revision of it.
fn packageOf(hash: []const u8) []const u8 {
    if (std.mem.startsWith(u8, hash, nameless)) return hash;
    return hash[0 .. std.mem.findScalar(u8, hash, '-') orelse hash.len];
}

/// How Zig's hash begins for a package whose manifest names no name and no version.
const nameless = "N-V-";

/// `name-version`, the hash without its digest.
fn labelOf(hash: []const u8) []const u8 {
    return hash[0 .. std.mem.findScalarLast(u8, hash, '-') orelse hash.len];
}

/// Whether no two revisions share a release line: the minor below 1.0, else the major.
fn onDifferentLines(revisions: []const Revision) bool {
    for (revisions, 0..) |x, i| for (revisions[i + 1 ..]) |y| {
        if (std.mem.eql(u8, line(x.hash), line(y.hash))) return false;
    };
    return true;
}

fn line(hash: []const u8) []const u8 {
    const label = labelOf(hash);
    const version = label[@min(label.len, packageOf(hash).len + 1)..];
    var parts = std.mem.splitScalar(u8, version, '.');
    const major = parts.next() orelse return version;
    if (!std.mem.eql(u8, major, "0")) return major;
    const minor = parts.next() orelse return version;
    return version[0 .. major.len + 1 + minor.len];
}

/// Writes what `conflicts` found, a line each: the package, each revision and who pins it.
pub fn describe(w: *std.Io.Writer, found: []const Conflict) std.Io.Writer.Error!void {
    for (found) |conflict| {
        try w.print("{s} is in the graph plain zig builds at {d} revisions:", .{ conflict.package, conflict.revisions.len });
        for (conflict.revisions, 0..) |revision, i| try w.print("{s} {s}, pinned by {s}", .{ if (i == 0) "" else ";", labelOf(revision.hash), revision.by });
        try w.writeAll(". bay builds one; a consumer building without bay links each: pin one revision throughout\n");
    }
}

/// The package `hash` as Zig 0.17 keeps one it fetched in the global cache `global`:
/// `p/<hash>.tar.gz`, a gzip of a tar whose files are under a top directory named `hash`, here
/// its manifest alone.
fn testArchive(a: std.mem.Allocator, io: std.Io, global: std.Io.Dir, hash: []const u8, manifest: []const u8) !void {
    var tar: std.Io.Writer.Allocating = .init(a);
    var archive: std.tar.Writer = .{ .underlying_writer = &tar.writer };
    try archive.writeFileBytes(try a.print("{s}/build.zig.zon", .{hash}), manifest, .{});
    try archive.finishPedantically();
    var gzip: std.Io.Writer.Allocating = .init(a);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var raw: std.compress.flate.Compress.Raw = try .init(&gzip.writer, &window, .gzip);
    try raw.writer.writeAll(tar.written());
    try raw.finish();
    try global.createDirPath(io, "p");
    try global.writeFile(io, .{ .sub_path = try a.print("p/{s}.tar.gz", .{hash}), .data = gzip.written() });
}

test "two packages that pin a third at two revisions are a conflict; one revision, or two lines it names to coexist, are not" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const digest = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const aegis4 = "aegis-0.1.4-" ++ digest;
    const aegis5 = "aegis-0.1.5-" ++ digest;
    const ensign = "ensign-0.2.1-" ++ digest;
    for ([_][2][]const u8{
        .{ ensign, ".{ .name = .ensign, .dependencies = .{ .aegis = .{ .url = \"git+https://e.invalid/aegis#4\", .hash = \"" ++ aegis4 ++ "\" } } }" },
        .{ aegis4, ".{ .name = .aegis }" },
        .{ aegis5, ".{ .name = .aegis }" },
    }) |package| try testArchive(a, io, tmp.dir, package[0], package[1]);
    // As Zig 0.17 keeps them: archives alone, no package unpacked.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "p/" ++ ensign, .{}));
    const root = ".{ .name = .bay, .dependencies = .{ .aegis = .{ .url = \"git+https://e.invalid/aegis#5\", .hash = \"" ++ aegis5 ++ "\" }, .ensign = .{ .url = \"git+https://e.invalid/ensign#1\", .hash = \"" ++ ensign ++ "\" } } }";
    const found = (try conflicts(a, io, root, "bay", .{ .global = .of(tmp.dir) })).conflicts;
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("aegis", found[0].package);
    var text: std.Io.Writer.Allocating = .init(a);
    try describe(&text.writer, found);
    try std.testing.expectEqualStrings("aegis is in the graph plain zig builds at 2 revisions: aegis-0.1.5, pinned by bay; aegis-0.1.4, pinned by ensign-0.2.1. bay builds one; a consumer building without bay links each: pin one revision throughout\n", text.written());
    const agreeing = try std.mem.replaceOwned(u8, a, root, aegis5, aegis4);
    try std.testing.expectEqual(@as(usize, 0), (try conflicts(a, io, agreeing, "bay", .{ .global = .of(tmp.dir) })).conflicts.len);
    // 0.1.4 and 0.1.5 are one line, so naming aegis to coexist does not allow them.
    const named = try std.mem.replaceOwned(u8, a, root, ".name = .bay,", ".name = .bay, .coexist = .{.aegis},");
    try std.testing.expectEqual(@as(usize, 1), (try conflicts(a, io, named, "bay", .{ .global = .of(tmp.dir) })).conflicts.len);
}

test "packages with no name of their own are each their own, never revisions of one another" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // ztreesitter pins each of its 309 grammars, a tarball with no manifest, so: N-V-<digest>.
    const root = ".{ .name = .ztreesitter, .dependencies = .{ .grammar_ada = .{ .url = \"https://e.invalid/ada.tar.gz\", .hash = \"N-V-__8AAFeLLgAMlZ-oww89rYNC9Nmju4xIKFv_2fXpFMpv\", .lazy = true }, .grammar_agda = .{ .url = \"https://e.invalid/agda.tar.gz\", .hash = \"N-V-__8AAB_8-AAdv1t_0ySFOohSHocj4babI8q-67vFrmBA\", .lazy = true } } }";
    try std.testing.expectEqual(@as(usize, 0), (try conflicts(a, std.testing.io, root, "ztreesitter", .{ .global = .of(tmp.dir) })).conflicts.len);
    try std.testing.expectEqualStrings("aegis", packageOf("aegis-0.1.5-AAAA"));
    try std.testing.expectEqualStrings("N-V-__8AAFeLLgAM", packageOf("N-V-__8AAFeLLgAM"));
}
