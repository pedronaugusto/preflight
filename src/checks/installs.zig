//! The install lines of a package's documentation: README.md and each Markdown page below `docs/`,
//! read from the package's directory. A line installs a release as `<repository>#v<x.y.z>`, which
//! Zig and bay both resolve to the tag, and a release moves it onto the version it makes (bay's
//! `src/page_lines.zig`, whose tests hold the same table of lines). `?ref=v<x.y.z>` alone is no
//! such line: Zig takes the head of the default branch and records it under the tag's name, so
//! `zig fetch --save …?ref=v0.25.1` pinned preflight's main, a release later.
const std = @import("std");
const changelog = @import("changelog");
const docs = @import("docs.zig");
const release = @import("release.zig");
const src = @import("source.zig");
const zon = @import("../zon.zig");

/// Holds each install line of the package's own repository, the one with the manifest's name, to the
/// version `build.zig.zon` declares, and refuses the form that does not install the release it
/// names where a command takes it: `zig fetch` of any repository, bay's of the package's own.
pub fn check(c: *src.Context) !void {
    const version = release.declared(c) catch |err| switch (err) {
        // It named its fix.
        error.InvalidVersion, error.InvalidManifest => return,
        else => return err,
    };
    var said: []const u8 = "";
    const name = nameIn(c, &said) catch |err| {
        if (err != error.InvalidManifest) return err;
        return c.fail("build.zig.zon:{s}", .{said});
    };
    const documents = try c.a.dupe([]const u8, try docs.documents(c.*));
    std.mem.sort([]const u8, documents, {}, before);
    for (documents) |document| {
        if (!std.mem.eql(u8, document, "README.md") and !std.mem.startsWith(u8, document, "docs/")) continue;
        var lines = std.mem.splitScalar(u8, try c.read(document), '\n');
        var number: usize = 1;
        while (lines.next()) |line| : (number += 1) checkLine(c, .{ .document = document, .number = number, .text = line }, name, version);
    }
}

fn before(_: void, one: []const u8, other: []const u8) bool {
    return std.mem.order(u8, one, other) == .lt;
}

const Line = struct { document: []const u8, number: usize, text: []const u8 };

fn checkLine(c: *src.Context, line: Line, name: []const u8, version: std.SemanticVersion) void {
    var from: usize = 0;
    while (std.mem.findPos(u8, line.text, from, "#v")) |at| {
        from = at + "#v".len;
        const named = releaseIn(line.text[from..]) orelse continue;
        if (named.order(version) == .eq or !isUrl(line.text[0..at]) or !isOwn(line.text[0..at], name)) continue;
        c.fail("{s}:{d}: installs this package at v{f}, and build.zig.zon's .version is {f}: name `#v{f}` there; where it is another repository's release (a fork's upstream), give its commit in the tag's place", .{ line.document, line.number, named, version, version });
    }
    from = 0;
    while (std.mem.findPos(u8, line.text, from, "?ref=v")) |at| {
        from = at + "?ref=v".len;
        const named = releaseIn(line.text[from..]) orelse continue;
        // A page that says what `?ref=` does names no repository before it: no command installs it.
        if (!isUrl(line.text[0..at])) continue;
        if (std.mem.find(u8, line.text, "zig fetch") != null) {
            c.fail("{s}:{d}: `zig fetch` takes the head of the default branch for `?ref=v{f}` and records it under that name: write `#v{f}`, which is the tag", .{ line.document, line.number, named, named });
        } else if (isOwn(line.text[0..at], name)) for ([_][]const u8{ "bay add", "bay install" }) |command| if (std.mem.find(u8, line.text, command) != null) {
            c.fail("{s}:{d}: `{s}` of this package names its release as `?ref=v{f}`, which a release does not move: write `#v{f}`", .{ line.document, line.number, command, named, named });
            break;
        };
    }
}

/// The package's name as `build.zig.zon` declares it, an enum literal or, as Zig once had it, a string.
fn nameIn(c: *src.Context, said: *[]const u8) ![]const u8 {
    const manifest: zon.Manifest = try .init(c.a, try c.read("build.zig.zon"), said);
    const field = try manifest.field("name") orelse return manifest.tree.refuse(manifest.tree.root(), "missing required field name");
    return try manifest.tree.enumLiteral(field) orelse try manifest.tree.string(field) orelse manifest.tree.refuse(field, "expected a name");
}

/// Whether the word `text` ends in is a repository's URL, `scheme://host/path` or git's
/// `[user@]host:path`, as bay reads one: a command that installs has one, and a release moves no
/// other word (`o/r#v1.1.9`).
fn isUrl(text: []const u8) bool {
    var start = text.len;
    while (start > 0 and (std.ascii.isAlphanumeric(text[start - 1]) or std.mem.findScalar(u8, "-._~:/@+%", text[start - 1]) != null)) start -= 1;
    const word = text[start..];
    const host, const path = if (std.mem.cut(u8, word, "://")) |parts| std.mem.cutScalar(u8, parts[1], '/') orelse return false else std.mem.cutScalar(u8, word, ':') orelse return false;
    return host.len != 0 and path.len != 0 and std.mem.findScalar(u8, host, '/') == null;
}

/// Whether the URL `text` ends in names the repository of the package `name`: its path's last part,
/// without `.git`, is the name, a `-` and a `_` alike, for a manifest's name holds no `-`. A fork's
/// upstream has the fork's name too, whatever its owner or host.
fn isOwn(text: []const u8, name: []const u8) bool {
    const url = std.mem.cutSuffix(u8, text, ".git") orelse text;
    if (url.len <= name.len or url[url.len - name.len - 1] != '/') return false;
    for (url[url.len - name.len ..], name) |given, own| {
        if (given != own and !(given == '-' and own == '_')) return false;
    }
    return true;
}

/// The release `text` starts with, `major.minor.patch`; null where it starts with none, or what
/// follows makes it another ref or a pin. A full stop that ends a sentence does not.
fn releaseIn(text: []const u8) ?std.SemanticVersion {
    var end: usize = 0;
    for (0..3) |part| {
        if (part != 0) {
            if (end == text.len or text[end] != '.') return null;
            end += 1;
        }
        const digits = end;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        if (end == digits) return null;
    }
    if (end < text.len) switch (text[end]) {
        '#', '/', '_', 'a'...'z', 'A'...'Z' => return null,
        '-', '+', '.' => if (end + 1 < text.len and std.ascii.isAlphanumeric(text[end + 1])) return null,
        else => {},
    };
    return changelog.parseVersion(text[0..end]);
}

/// What the check says of `text` as the README of the package `r` at 1.2.0.
fn saidOf(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .r, .version = \"1.2.0\", .paths = .{\"\"} }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = text });
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(tmp.dir), .held = &held };
    try check(&c);
    try std.testing.expectEqual(std.mem.count(u8, held.written(), "\n"), c.errors);
    return held.written();
}

test "every install line of the package's own repository is held to the version, in prose and in code, whatever form its URL has" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page =
        \\Install it with `bay install git+https://github.com/o/r#v{0s}`, or
        \\
        \\```sh
        \\zig fetch --save "git+https://github.com/o/r.git#v{0s}"
        \\```
        \\
        \\[over SSH](git+ssh://git@github.com:22/o/r#v{0s}), at git+https://GitHub.com/o/r#v{0s}.
        \\
    ;
    try std.testing.expectEqualStrings("", try saidOf(a, try a.print(page, .{"1.2.0"})));
    const old = try saidOf(a, try a.print(page, .{"1.1.9"}));
    for ([_]struct { []const u8, usize }{ .{ "README.md:1: installs this package at v1.1.9, and build.zig.zon's .version is 1.2.0: name `#v1.2.0` there", 1 }, .{ "README.md:4: ", 1 }, .{ "README.md:7: ", 2 }, .{ "README.md:", 4 } }) |line|
        try std.testing.expectEqual(line[1], std.mem.count(u8, old, line[0]));
}

test "another repository's install line stays, told by its name alone: a manifest does not say its owner or its host" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, bool }{
        .{ "git+https://github.com/o/other#v1.1.9", false },
        .{ "git+https://github.com/o/r/deeper#v1.1.9", false },
        .{ "git+https://github.com/o/not-r#v1.1.9", false },
        .{ "r#v1.1.9", false },
        // No URL: a release moves neither.
        .{ "o/r#v1.1.9", false },
        .{ "[what it was](docs/r#v1.1.9)", false },
        .{ "git@github.com:o/r#v1.1.9", true },
        // The rows that turn on the owner or the host, which bay reads of the remote and leaves.
        .{ "git+https://github.com/other/r#v1.1.9", true },
        .{ "git+https://example.org/o/r#v1.1.9", true },
    }) |row| {
        const line, const held = row;
        errdefer std.debug.print("{s}\n", .{line});
        try std.testing.expectEqual(held, (try saidOf(arena.allocator(), line)).len != 0);
    }
}

test "a branch, a commit, a prerelease, a build and a version not given stay" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "https://h/o/r",
        "https://h/o/r#main",
        "https://h/o/r#v1",
        "https://h/o/r#v1.1",
        "https://h/o/r#vX.Y.Z",
        "https://h/o/r#v1.1.9-rc.1",
        "https://h/o/r#v1.1.9+build",
        "https://h/o/r#v1.1.9.4",
        "https://h/o/r#v1.1.9x",
        "https://h/o/r#v1.1.9/fixes",
        "https://h/o/r#0123456789012345678901234567890123456789",
        "https://h/o/r?ref=v1.1.9#0123456789012345678901234567890123456789",
    }) |line| {
        errdefer std.debug.print("{s}\n", .{line});
        try std.testing.expectEqualStrings("", try saidOf(arena.allocator(), line));
    }
}

test "a command that names a release by `?ref=` is refused, zig fetch's of any repository and bay's of the package's own; a record that is no command stays" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, []const u8 }{
        .{ "zig fetch --save git+https://h/o/other?ref=v0.3.0", "README.md:1: `zig fetch` takes the head of the default branch for `?ref=v0.3.0` and records it under that name: write `#v0.3.0`, which is the tag\n" },
        .{ "`zig fetch --save git+https://h/o/r?ref=v1.2.0`.", "README.md:1: `zig fetch` takes the head of the default branch for `?ref=v1.2.0` and records it under that name: write `#v1.2.0`, which is the tag\n" },
        .{ "bay add --tool git+https://h/o/r?ref=v1.2.0", "README.md:1: `bay add` of this package names its release as `?ref=v1.2.0`, which a release does not move: write `#v1.2.0`\n" },
        .{ "bay install git+https://h/o/r.git?ref=v1.1.9", "README.md:1: `bay install` of this package names its release as `?ref=v1.1.9`, which a release does not move: write `#v1.1.9`\n" },
        .{ "Never run `zig fetch --save https://h/o/r?ref=v1.2.0` for it.", "README.md:1: `zig fetch` takes the head of the default branch for `?ref=v1.2.0` and records it under that name: write `#v1.2.0`, which is the tag\n" },
        .{ "zig fetch --save \"git+https://h/o/other?ref=v0.3.0\"", "README.md:1: `zig fetch` takes the head of the default branch for `?ref=v0.3.0` and records it under that name: write `#v0.3.0`, which is the tag\n" },
        .{ "`zig fetch --save` takes [the release](git+https://h/o/r?ref=v1.2.0).", "README.md:1: `zig fetch` takes the head of the default branch for `?ref=v1.2.0` and records it under that name: write `#v1.2.0`, which is the tag\n" },
        // A page that says what the form does, with no repository before it.
        .{ "and `zig fetch --save` of `?ref=v1.2.0` pins the default branch's head under that name. A", "" },
        .{ "`zig fetch` records r?ref=v1.2.0, and o/r?ref=v1.2.0 in its manifest", "" },
        // bay pins the tag in both forms, and another package's release moves no line here.
        .{ "bay add git+https://h/o/other?ref=v0.3.0", "" },
        .{ "zig fetch --save git+https://h/o/other?ref=main", "" },
        .{ "zig fetch --save git+https://h/o/other?ref=v0.3.0#0123456789012345678901234567890123456789", "" },
        .{ "\"url\": \"git+https://h/o/r?ref=v1.1.9\", \"ref\": \"6600e60\"", "" },
    }) |row| try std.testing.expectEqualStrings(row[1], try saidOf(a, row[0]));
}

test "each page below docs is held as the README is, and no other Markdown" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "docs/guide");
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .my_pkg, .version = \"0.2.0\", .paths = .{\"\"} }\n" });
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(tmp.dir), .held = &held };
    // No page at all: nobody has to have one.
    try check(&c);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    for ([_][]const u8{ "docs/start.md", "docs/guide/bay.md", "CHANGELOG.md", "README.md" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "\nhttps://h/o/my-pkg#v0.1.0\n" });
    try check(&c);
    try std.testing.expectEqual(@as(usize, 3), c.errors);
    var from: usize = 0;
    for ([_][]const u8{ "README.md:2: ", "docs/guide/bay.md:2: ", "docs/start.md:2: " }) |path| from = std.mem.findPos(u8, held.written(), from, path) orelse return error.TestExpectedPage;
}
