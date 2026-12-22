//! A package's graph as plain `zig build` fetches it: each dependency's own
//! manifest, as published, with no selection over the pins. bay picks one
//! revision of each package for a build it runs; Zig takes every pin as
//! written, so two packages that pin a third at two revisions link both, and a
//! package that builds under bay breaks for a consumer that builds without it.
const std = @import("std");
const input = @import("build/input.zig");
const nested = @import("nested.zig");

/// One revision of a package in the graph, and the package that pins it.
pub const Revision = struct { hash: []const u8, by: []const u8 };

/// A package the graph holds at more than one revision.
pub const Conflict = struct { package: []const u8, revisions: []const Revision };

/// A pin the store lacks, and the package that pins it.
pub const Missing = struct { url: []const u8, hash: []const u8, by: []const u8 };

/// The graph as far as the store holds it: the packages it holds at more than one revision, and
/// the pins the store lacks, whose own pins are unread. One with a pin missing is not the whole
/// graph: `preflight fetch` (`checks/graph.zig`) fetches each and reads again until none is.
pub const Graph = struct { conflicts: []const Conflict, missing: []const Missing };

/// Reads the graph of the package whose manifest is `root`, named `name`, from the packages
/// `global`, Zig's global cache, holds as published, and fetches nothing. A conflict is a package
/// at more than one revision, but for those its `.coexist` names on different lines. A lazy pin
/// is followed only when the store holds it, and never missing: a consumer fetches one only when
/// its build asks for it.
pub fn read(a: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8, global: std.Io.Dir) !Graph {
    var seen: std.array_hash_map.String(std.ArrayList(Revision)) = .empty;
    var walked: std.array_hash_map.String(void) = .empty;
    var missing: std.array_hash_map.String(Missing) = .empty;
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
            if (walked.contains(pin.hash)) continue;
            switch (try stored(a, io, global, pin.hash)) {
                .manifest => |text| try pending.append(a, .{ .text = text, .by = labelOf(pin.hash) }),
                .bare => {},
                // Lazy here, it may yet be pinned eagerly by another.
                .absent => {
                    if (!pin.lazy and !missing.contains(pin.hash)) try missing.put(a, pin.hash, .{ .url = pin.url, .hash = pin.hash, .by = manifest.by });
                    continue;
                },
            }
            try walked.put(a, pin.hash, {});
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
    return .{ .conflicts = found.items, .missing = missing.values() };
}

/// A package as the store holds it: its manifest; none, where its hash names none (a package
/// with no manifest pins nothing); or the store lacks it.
pub const Stored = union(enum) { manifest: []const u8, bare, absent };

/// What Zig's global cache names the package `hash` it fetched, under its `p`.
pub fn archiveName(a: std.mem.Allocator, hash: []const u8) std.mem.Allocator.Error![]const u8 {
    return a.print("{s}.tar.gz", .{hash});
}

/// The package `hash` in Zig's global cache `global`. Zig 0.17 keeps a fetched package as
/// `p/<hash>.tar.gz`, its files under a top directory named `hash`, read here through the
/// archive to the manifest alone; one hashed without a name has no manifest, and is not read.
/// One hashed by name whose archive holds no manifest there is absent, never a package that
/// pins nothing: `zig fetch` run where no build.zig is keeps a tarball's own top directory in
/// the archive, and the package fetched again from the package's root is kept as it should be.
pub fn stored(a: std.mem.Allocator, io: std.Io, global: std.Io.Dir, hash: []const u8) !Stored {
    const path = try std.Io.Dir.path.join(a, &.{ "p", try archiveName(a, hash) });
    if (std.mem.startsWith(u8, hash, nameless)) {
        global.access(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return .absent,
            else => return err,
        };
        return .bare;
    }
    const compressed = input.file(io, global, path, a, .package_archive) catch |err| switch (err) {
        error.FileNotFound => return .absent,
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
        return .{ .manifest = manifest.written() };
    }
    return .absent;
}

test "a package hashed by name whose archive holds no manifest at its root is absent; one hashed without a name has none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const named = "outer-0.1.0-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const unnamed = nameless ++ "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    try std.testing.expectEqual(Stored.absent, try stored(a, io, tmp.dir, named));
    try std.testing.expectEqual(Stored.absent, try stored(a, io, tmp.dir, unnamed));
    // As `zig fetch` keeps a tarball fetched outside a build: its top directory under the hash.
    try testArchive(a, io, tmp.dir, named ++ "/outer", ".{ .name = .outer }");
    try tmp.dir.rename("p/" ++ named ++ "/outer.tar.gz", tmp.dir, "p/" ++ named ++ ".tar.gz", io);
    try std.testing.expectEqual(Stored.absent, try stored(a, io, tmp.dir, named));
    try testArchive(a, io, tmp.dir, named, ".{ .name = .outer }");
    try std.testing.expectEqualStrings(".{ .name = .outer }", (try stored(a, io, tmp.dir, named)).manifest);
    try testArchive(a, io, tmp.dir, unnamed, "");
    try std.testing.expectEqual(Stored.bare, try stored(a, io, tmp.dir, unnamed));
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

/// How long the digest that ends Zig's hash of a package is: 33 bytes as url-safe base64, whose
/// characters include `-`.
pub const digest_length = 44;

/// `name-version`, the hash without its digest and the `-` before it.
fn labelOf(hash: []const u8) []const u8 {
    return if (hash.len > digest_length) hash[0 .. hash.len - digest_length - 1] else hash;
}

test "a revision is named by its package's name and version, whatever characters its digest holds" {
    for ([_][]const u8{ "rsxouvGhCAD_-g4V2I9sq2lY_uNA5M3zBHIw7uX4WfWt", "-sxouvGhCADDzg4V2I9sq2lYDuNA5M3zBHIw7uX4WfW-", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" }) |digest| {
        var buffer: [128]u8 = undefined;
        try std.testing.expectEqualStrings("aegis-0.1.5", labelOf(try std.mem.print(&buffer, "aegis-0.1.5-{s}", .{digest})));
        // A version's own `-` is the version's.
        try std.testing.expectEqualStrings("aegis-0.2.0-dev.3", labelOf(try std.mem.print(&buffer, "aegis-0.2.0-dev.3-{s}", .{digest})));
    }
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

/// Writes the graph's conflicts, a line each: the package, each revision and who pins it.
pub fn describe(w: *std.Io.Writer, found: []const Conflict) std.Io.Writer.Error!void {
    for (found) |conflict| {
        try w.print("{s} is in the graph plain zig builds at {d} revisions:", .{ conflict.package, conflict.revisions.len });
        for (conflict.revisions, 0..) |revision, i| try w.print("{s} {s}, pinned by {s}", .{ if (i == 0) "" else ";", labelOf(revision.hash), revision.by });
        try w.writeAll(". bay builds one; a consumer building without bay links each: pin one revision throughout\n");
    }
}

/// Writes each pin the store lacks, a line each: its url, its hash and who pins it.
pub fn describeMissing(w: *std.Io.Writer, missing: []const Missing) std.Io.Writer.Error!void {
    for (missing) |pin| try w.print("{s} ({s}), pinned by {s}, is not in Zig's package store\n", .{ pin.url, pin.hash, pin.by });
}

/// The package `hash` as Zig 0.17 keeps one it fetched in the global cache `global`:
/// `p/<hash>.tar.gz`, a gzip of a tar whose files are under a top directory named `hash`, here
/// its manifest alone. The store's own tests' (`checks/caches.zig`, `checks/fetch_test.zig`) too.
pub fn testArchive(a: std.mem.Allocator, io: std.Io, global: std.Io.Dir, hash: []const u8, manifest: []const u8) !void {
    var tar: std.Io.Writer.Allocating = .init(a);
    var archive: std.tar.Writer = .{ .underlying_writer = &tar.writer };
    try archive.writeFileBytes(try a.print("{s}/build.zig.zon", .{hash}), manifest, .{});
    try archive.finishPedantically();
    var gzip: std.Io.Writer.Allocating = .init(a);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var raw: std.compress.flate.Compress.Raw = try .init(&gzip.writer, &window, .gzip);
    try raw.writer.writeAll(tar.written());
    try raw.finish();
    const path = try std.Io.Dir.path.join(a, &.{ "p", try archiveName(a, hash) });
    try global.createDirPath(io, std.Io.Dir.path.dirname(path).?); // safe: under p
    try global.writeFile(io, .{ .sub_path = path, .data = gzip.written() });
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
    const found = (try read(a, io, root, "bay", tmp.dir)).conflicts;
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("aegis", found[0].package);
    var text: std.Io.Writer.Allocating = .init(a);
    try describe(&text.writer, found);
    try std.testing.expectEqualStrings("aegis is in the graph plain zig builds at 2 revisions: aegis-0.1.5, pinned by bay; aegis-0.1.4, pinned by ensign-0.2.1. bay builds one; a consumer building without bay links each: pin one revision throughout\n", text.written());
    const agreeing = try std.mem.replaceOwned(u8, a, root, aegis5, aegis4);
    try std.testing.expectEqual(@as(usize, 0), (try read(a, io, agreeing, "bay", tmp.dir)).conflicts.len);
    // 0.1.4 and 0.1.5 are one line, so naming aegis to coexist does not allow them.
    const named = try std.mem.replaceOwned(u8, a, root, ".name = .bay,", ".name = .bay, .coexist = .{.aegis},");
    try std.testing.expectEqual(@as(usize, 1), (try read(a, io, named, "bay", tmp.dir)).conflicts.len);
}

test "packages with no name of their own are each their own, never revisions of one another" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // ztreesitter pins each of its 309 grammars, a tarball with no manifest, so: N-V-<digest>.
    const root = ".{ .name = .ztreesitter, .dependencies = .{ .grammar_ada = .{ .url = \"https://e.invalid/ada.tar.gz\", .hash = \"N-V-__8AAFeLLgAMlZ-oww89rYNC9Nmju4xIKFv_2fXpFMpv\", .lazy = true }, .grammar_agda = .{ .url = \"https://e.invalid/agda.tar.gz\", .hash = \"N-V-__8AAB_8-AAdv1t_0ySFOohSHocj4babI8q-67vFrmBA\", .lazy = true } } }";
    try std.testing.expectEqual(@as(usize, 0), (try read(a, std.testing.io, root, "ztreesitter", tmp.dir)).conflicts.len);
    try std.testing.expectEqualStrings("aegis", packageOf("aegis-0.1.5-AAAA"));
    try std.testing.expectEqualStrings("N-V-__8AAFeLLgAM", packageOf("N-V-__8AAFeLLgAM"));
}
