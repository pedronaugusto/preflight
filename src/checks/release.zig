//! What a release is checked against, by the gate before its jobs and by the lint on every
//! commit: the manifest's version is the CHANGELOG's newest release, and the CHANGELOG says
//! what changed in the package's public API since its last tag, breaking where the API diff
//! says so. bay releases (`bay release`); preflight only verifies, reading CHANGELOG.md with
//! bay's own reader of it.
const std = @import("std");
const aegis = @import("aegis");
const changelog = @import("changelog");
const src = @import("source.zig");
const seam = @import("input.zig");
const family = @import("../family.zig");
const zon = @import("../zon.zig");
const surface = @import("surface.zig");
const assembly = @import("glint/assembly.zig");

/// The package's version as `build.zig.zon` declares it: what a tag of the commit names.
pub fn declared(c: *src.Context) !std.SemanticVersion {
    var said: []const u8 = "";
    const version = versionIn(c, &said) catch |err| {
        if (err == error.InvalidManifest) c.fail("build.zig.zon:{s}", .{said});
        return err;
    };
    return changelog.parseVersion(version) orelse {
        c.fail("build.zig.zon: .version \"{s}\" is not major.minor.patch", .{version});
        return error.InvalidVersion;
    };
}

fn versionIn(c: *src.Context, said: *[]const u8) ![]const u8 {
    const manifest: zon.Manifest = try .init(c.a, try c.read("build.zig.zon"), said);
    return try manifest.string("version") orelse manifest.tree.refuse(manifest.tree.root(), "missing required field version");
}

/// The version `build.zig.zon` declares is the changelog's newest release:
/// what a tag of this commit names, which a fetch of it names itself by.
/// A release cut by hand that set one and not the other is refused here,
/// in every gate, before its tag is made or after (uplink 0.9.0 and 0.9.1
/// were tagged with the manifest at 0.8.7). A package that has released
/// nothing yet has nothing to match.
/// Whether the CHANGELOG is held to bay's format (`versionAgrees`, `changelogNamesChanges`): the
/// project releases with bay, or holds itself to the family's policy. Otherwise it is the
/// project's own, and preflight doesn't read it.
pub fn held(c: *const src.Context, policy: family.Policy) bool {
    return c.bay != null or policy == .family;
}

pub fn versionAgrees(c: *src.Context) !void {
    if (!try c.exists("CHANGELOG.md")) return;
    const newest = changelog.newestReleased(try c.read("CHANGELOG.md")) orelse return;
    const version = declared(c) catch |err| switch (err) {
        // It named its fix.
        error.InvalidVersion, error.InvalidManifest => return,
        else => return err,
    };
    if (version.order(newest) == .eq) return;
    c.fail("build.zig.zon: .version is {f} and CHANGELOG.md's newest release is {f}; a tag of this commit names the one the manifest declares, so set them to one release{s}", .{ version, newest, if (c.bay != null) " (`bay release` sets both)" else "" });
}

/// Each `?ref=v<major.minor.patch>` README.md gives of the package's own repository is the version
/// `build.zig.zon` declares: a reader installs from that line. The repository is the package's own
/// where it has the manifest's name (`ownRef`).
pub fn readmeAgrees(c: *src.Context) !void {
    if (!try c.exists("README.md")) return;
    const version = declared(c) catch |err| switch (err) {
        // It named its fix.
        error.InvalidVersion, error.InvalidManifest => return,
        else => return err,
    };
    var said: []const u8 = "";
    const name = nameIn(c, &said) catch |err| {
        if (err != error.InvalidManifest) return err;
        return c.fail("build.zig.zon:{s}", .{said});
    };
    var lines = std.mem.splitScalar(u8, try c.read("README.md"), '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        var rest = line;
        while (std.mem.find(u8, rest, ref_text)) |at| {
            const ref = rest[at + ref_text.len ..];
            if (ownRef(rest[0..at], ref, name)) |named| if (named.order(version) != .eq) {
                c.fail("README.md:{d}: names this package at v{f}, and build.zig.zon's .version is {f}: a reader installs from that line, so name v{f} there; where it is another repository's release (a fork's upstream), give its commit after it (`?ref=v{f}#<commit>`), which is not checked", .{ number, named, version, version, named });
            };
            rest = ref;
        }
    }
}

/// The package's name as `build.zig.zon` declares it, an enum literal or, as Zig once had it, a string.
fn nameIn(c: *src.Context, said: *[]const u8) ![]const u8 {
    const manifest: zon.Manifest = try .init(c.a, try c.read("build.zig.zon"), said);
    const field = try manifest.field("name") orelse return manifest.tree.refuse(manifest.tree.root(), "missing required field name");
    return try manifest.tree.enumLiteral(field) orelse try manifest.tree.string(field) orelse manifest.tree.refuse(field, "expected a name");
}

/// What comes before the version of a ref that names a release tag.
const ref_text = "?ref=v";

/// The version the text `ref`, after a `?ref=v`, gives, where the URL `before` ends in names the
/// repository of the package `name`: its path's last part, without `.git`, is the name, a `-` and a
/// `_` alike, for a manifest's name holds no `-`. Null for another repository, for a prerelease or
/// what is no version, and for a ref with its commit after it (`#`), which no commit that sets the
/// version can name. A fork's README so names its upstream's release, whose name is the fork's too.
fn ownRef(before: []const u8, ref: []const u8, name: []const u8) ?std.SemanticVersion {
    const url = if (std.mem.endsWith(u8, before, ".git")) before[0 .. before.len - ".git".len] else before;
    if (url.len <= name.len or url[url.len - name.len - 1] != '/') return null;
    for (url[url.len - name.len ..], name) |given, own| {
        if (given != own and !(given == '-' and own == '_')) return null;
    }
    var end: usize = 0;
    while (end < ref.len and (std.ascii.isAlphanumeric(ref[end]) or std.mem.findScalar(u8, ".+-", ref[end]) != null)) end += 1;
    if (end < ref.len and ref[end] == '#') return null;
    // A full stop after it ends the sentence.
    return changelog.parseVersion(std.mem.trimEnd(u8, ref[0..end], "."));
}

/// The CHANGELOG against the package's public API since its last tag: a change to the surface
/// of `modules` (the modules the package exports, and its `build.zig`) needs an entry in
/// `[Unreleased]` or in a release made since, and a removed or changed public declaration a
/// breaking one (`### Breaking` or `### Removed`). Each failure names its fix. A package that
/// has released nothing has no surface to compare with; one whose release tag this clone
/// lacks fails (`lastTag`).
pub fn changelogNamesChanges(c: *src.Context, modules: []const surface.Module, builds: *Builds) !void {
    if (!try c.exists("CHANGELOG.md") or modules.len == 0) return;
    const tag = (lastTag(c, try c.read("CHANGELOG.md")) catch |err| switch (err) {
        error.HistoryUnreadable, error.ReleaseUnnamed => return,
        else => return err,
    }) orelse return;
    const since = changelog.parseVersion(std.mem.trimStart(u8, tag, "v"));
    var problem: changelog.Problem = .{ .line = 0, .what = "" };
    const said = changelog.changedSince(c.a, try c.read("CHANGELOG.md"), since, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoUnreleased => {
            c.fail("CHANGELOG.md: no `## [Unreleased]` section; add one, for what changes next", .{});
            return;
        },
        error.Malformed => {
            c.fail("CHANGELOG.md:{d}: {s}", .{ problem.line, problem.what });
            return;
        },
    };
    const breaking = try breakingSince(c.a, try c.read("CHANGELOG.md"), since);
    // Reported where it was found.
    const change = surfaceSince(c, tag, modules, builds, try movesIn(c.a, breaking)) catch |err| switch (err) {
        error.SurfaceUnreadable, error.HistoryUnreadable => return,
        // What the tag exported is unknown, as a package's with no release is: said once, and
        // the release after it, whose `build.zig` names its modules, is the next one compared.
        error.BaselineUnreadable => {
            c.report("preflight: " ++ unread_baseline ++ "; the changes since it are compared with nothing, as a package's that has released nothing are\n", .{ tag, literal_module, tag });
            return;
        },
        else => return err,
    };
    const gone = change.removed;
    if (gone.len != 0 and said != .breaking) {
        c.fail("CHANGELOG.md: since {s} the package removed or changed these public declarations, and no entry since says what breaks; name it under ### Breaking (`surface -- --since {s}` lists them):{s}", .{ tag, tag, try listed(c.a, gone) });
        return;
    }
    // Each one is named where it breaks, so the CHANGELOG tells a user every one: one entry
    // covered them all.
    var unnamed: std.ArrayList([]const u8) = .empty;
    for (gone) |line| if (!told(breaking, line, change.containers, modules)) try unnamed.append(c.a, line);
    if (unnamed.items.len != 0) {
        c.fail("CHANGELOG.md: since {s} the package removed or changed these public declarations, and no ### Breaking or ### Removed entry since names them; name each there in code form, with its container (`S.field`, `S.run`), a container that is gone by its own name alone (`S`), or one moved whole once, its old path and then its new one (`S`, now `new.S`):{s}", .{ tag, try listed(c.a, unnamed.items) });
        return;
    }
    if (said != .none) return;
    const added = change.added;
    if (added.len != 0) c.fail("CHANGELOG.md: since {s} the package added these public declarations or changed these constants, and [Unreleased] names nothing; say what they are under ### Added or ### Changed:{s}", .{ tag, try listed(c.a, added) });
}

/// Each release the newest tag recorded is as the tag recorded it: every `## [X.Y.Z]` section
/// of `CHANGELOG.md` at that tag, heading and body, is the one here. A released section is what
/// its Release says, so what changes after the tag goes under `[Unreleased]` (a rebase across
/// preflight's 0.21.1 cut put the next release's entries in 0.21.1's section, and nothing
/// failed). A package with no tag, or one below the repository's top, has no release to keep.
/// Where git cannot say (a tag that held no CHANGELOG, git failing), nothing is compared and
/// the report says so, with what git said: never a pass with nothing said.
pub fn releasesKept(c: *src.Context) !void {
    if (!try c.exists("CHANGELOG.md")) return;
    const prefix = try gitTold(c, &.{ "git", "rev-parse", "--show-prefix" }) orelse return;
    if (prefix.len != 0) return;
    const tag = newestOf(try gitTold(c, &.{ "git", "tag", "--list", "--merged", "HEAD", "v*" }) orelse return) orelse return;
    const then = try gitTold(c, &.{ "git", "show", try c.a.print("{s}:CHANGELOG.md", .{tag.name}) }) orelse return;
    const now = try c.read("CHANGELOG.md");
    var releases = releasesOf(then);
    while (releases.next()) |version| {
        const was = headingOf(then, version).?;
        const is = headingOf(now, version) orelse {
            c.fail("CHANGELOG.md: release {f}'s section, which tag {s} records, is gone; a released section stays as its tag recorded it", .{ version, tag.name });
            continue;
        };
        const same = std.mem.eql(u8, was.text, is.text) and std.mem.eql(u8, changelog.released(then, version).?, changelog.released(now, version).?);
        if (!same) c.fail("CHANGELOG.md:{d}: release {f}'s section is not the text tag {s} records; a released section is what its Release says, so restore it (`git show {s}:CHANGELOG.md`) and put what changed since under [Unreleased]", .{ is.line, version, tag.name, tag.name });
    }
}

/// What git wrote, trimmed, when it succeeded; null otherwise, reported as the released
/// sections not compared, with what git said.
fn gitTold(c: *src.Context, argv: []const []const u8) !?[]const u8 {
    const result = git(c.*, argv) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            c.report("CHANGELOG.md: released sections not compared with their tag: {s} did not run: {t}\n", .{ try std.mem.join(c.a, " ", argv), err });
            return null;
        },
    };
    if (succeeded(result)) return std.mem.trim(u8, result.stdout, " \r\n");
    c.report("CHANGELOG.md: released sections not compared with their tag: {s}: {s}\n", .{ try std.mem.join(c.a, " ", argv), std.mem.trim(u8, result.stderr, " \r\n") });
    return null;
}

const Tag = struct { name: []const u8, version: std.SemanticVersion };

/// The newest release tag (`v<version>`) of `names`, one a line, as `git tag --list` writes them.
fn newestOf(names: []const u8) ?Tag {
    var newest: ?Tag = null;
    var tags = std.mem.splitScalar(u8, names, '\n');
    while (tags.next()) |line| {
        const name = std.mem.trim(u8, line, " \r");
        if (!std.mem.startsWith(u8, name, "v")) continue;
        const version = changelog.parseVersion(name["v".len..]) orelse continue;
        if (newest == null or version.order(newest.?.version) == .gt) newest = .{ .name = name, .version = version };
    }
    return newest;
}

/// Release `version`'s heading in `text` (`## [X.Y.Z] - <date>`) and its line, from 1.
fn headingOf(text: []const u8, version: std.SemanticVersion) ?struct { text: []const u8, line: usize } {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        if (!std.mem.startsWith(u8, line, "## [")) continue;
        const end = std.mem.findScalar(u8, line, ']') orelse continue;
        const found = changelog.parseVersion(line["## [".len..end]) orelse continue;
        if (found.order(version) == .eq) return .{ .text = std.mem.trimEnd(u8, line, " \t\r"), .line = number };
    }
    return null;
}

/// The entries under `### Breaking` and `### Removed` in `[Unreleased]` and in each release
/// newer than `since`, as one text.
fn breakingSince(a: std.mem.Allocator, text: []const u8, since: ?std.SemanticVersion) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var in_range = false;
    var in_group = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "## [")) {
            const end = std.mem.findScalar(u8, line, ']') orelse line.len;
            const name = line["## [".len..end];
            in_range = if (std.mem.eql(u8, name, "Unreleased")) true else if (changelog.parseVersion(name)) |version| (since == null or version.order(since.?) == .gt) else false;
            in_group = false;
        } else if (std.mem.startsWith(u8, line, "### ")) {
            const heading = std.mem.trim(u8, line["### ".len..], " \t\r");
            in_group = std.mem.eql(u8, heading, "Breaking") or std.mem.eql(u8, heading, "Removed");
        } else if (in_range and in_group) {
            try out.writer.print("{s}\n", .{line});
        }
    }
    return out.toOwnedSlice();
}

/// The containers the entries of `breaking` say moved: two code spans one after the other in one
/// entry, the old path and the new. Which of the pairs are containers' the comparison knows.
fn movesIn(a: std.mem.Allocator, breaking: []const u8) ![]const surface.Move {
    var moves: std.ArrayList(surface.Move) = .empty;
    var rest = breaking;
    while (rest.len != 0) {
        const end = if (std.mem.find(u8, rest, "\n- ")) |at| at + 1 else rest.len;
        defer rest = rest[end..];
        var spans = std.mem.splitScalar(u8, rest[0..end], '`');
        _ = spans.next();
        var last: ?[]const u8 = null;
        while (spans.next()) |span| {
            // What follows the entry's last backtick, or one with no other, is prose.
            _ = spans.next() orelse break;
            const path = std.mem.trim(u8, span, " ");
            if (last) |from| if (from.len != 0 and path.len != 0) try moves.append(a, .{ .from = from, .to = path });
            last = path;
        }
    }
    return moves.items;
}

test "an entry's code spans, each with the next, are what may have moved; no pair spans two entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const moves = try movesIn(arena.allocator(), "- `tree` is\n  `tree.engine`; see `docs`.\n- `gone` is no more.\n- plain\n");
    try std.testing.expectEqualDeep(@as([]const surface.Move, &.{ .{ .from = "tree", .to = "tree.engine" }, .{ .from = "tree.engine", .to = "docs" } }), moves);
}

/// Whether `breaking` names the declaration a surface line names, by its path below its module
/// (`pkg.S.run fn ...` is `S.run`), with the container that holds it. Below each module whose name
/// the line starts with: `pkg.http.Server.run` is `Server.run` of the module `pkg.http`, and
/// `http.Server.run` to one who writes the names from `pkg`.
fn namesDeclaration(breaking: []const u8, line: []const u8, modules: []const surface.Module) bool {
    const path = line[0 .. std.mem.findScalar(u8, line, ' ') orelse line.len];
    var below = false;
    for (modules) |module| {
        if (path.len <= module.name.len or !std.mem.startsWith(u8, path, module.name) or path[module.name.len] != '.') continue;
        below = true;
        if (namesCode(breaking, path[module.name.len + 1 ..], modules)) return true;
    }
    // A module the package no longer exports: its name has no dot of its own.
    return !below and namesCode(breaking, path[if (std.mem.findScalar(u8, path, '.')) |dot| dot + 1 else 0..], modules);
}

/// Whether `breaking` says that the declaration of the surface line `line` is gone or changed: it
/// names it, or the container of `gone` that held it, whose every declaration went with it.
fn told(breaking: []const u8, line: []const u8, gone: []const []const u8, modules: []const surface.Module) bool {
    if (namesDeclaration(breaking, line, modules)) return true;
    for (gone) |container| {
        if (surface.heldBy(line, container) and namesDeclaration(breaking, container, modules)) return true;
    }
    return false;
}

test "an entry that names a container that is gone covers what it held, and one that names a container still there does not" {
    const modules = [_]surface.Module{.{ .name = "pkg", .root = "src/root.zig" }};
    const entry = "- `Sim.Digests` is gone.\n";
    const gone = [_][]const u8{"pkg.Sim.Digests"};
    try std.testing.expect(told(entry, "pkg.Sim.Digests.of fn ( ) void", &gone, &modules));
    try std.testing.expect(told("- `Set(T)` is gone.\n", "pkg.Set().put fn ( ) void", &.{"pkg.Set()"}, &modules));
    // Still there, its method alone gone; another container of a longer name; not named at all.
    try std.testing.expect(!told(entry, "pkg.Sim.Digests.of fn ( ) void", &.{}, &modules));
    try std.testing.expect(!told(entry, "pkg.Sim.DigestsHeld.of fn ( ) void", &.{ "pkg.Sim.Digests", "pkg.Sim.DigestsHeld" }, &modules));
    try std.testing.expect(!told("- Digests are gone.\n", "pkg.Sim.Digests.of fn ( ) void", &gone, &modules));
}

/// Whether `text` names the declaration at `path` in code form: a code span holding the path
/// (`S.run`), its module's name before it (`pkg.S.run`), or either with its parameters after it
/// (`S.run(size: u32)`); a type function's container is named with its parameters as a reader
/// writes it (`Ring(T, N).head` for the surface's `Ring().head`). A word in prose is not a name:
/// `y` names no field `S.y`.
fn namesCode(text: []const u8, path: []const u8, modules: []const surface.Module) bool {
    if (path.len == 0) return false;
    var spans = std.mem.splitScalar(u8, text, '`');
    // The text before the first backtick is prose; then code and prose take turns.
    _ = spans.next();
    while (spans.next()) |span| {
        const named = std.mem.trim(u8, span, " ");
        if (spanNames(named, path)) return true;
        for (modules) |module| {
            if (named.len > module.name.len and std.mem.startsWith(u8, named, module.name) and named[module.name.len] == '.' and spanNames(named[module.name.len + 1 ..], path)) return true;
        }
        _ = spans.next() orelse break;
    }
    return false;
}

/// Whether a code span is `path`: the same names, each parameter list in the span standing for a
/// type function's `()` in the path, and one after the last name (a function's) read as none. The
/// span may leave a type function's out: `Ring.head` is the surface's `Ring().head`.
fn spanNames(span: []const u8, path: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < span.len) {
        if (span[i] != '(') {
            if (span[i] == '.' and std.mem.startsWith(u8, path[j..], "()")) j += 2;
            if (j == path.len or span[i] != path[j]) return false;
            i += 1;
            j += 1;
            continue;
        }
        var depth: usize = 0;
        while (i < span.len) : (i += 1) {
            if (span[i] == '(') depth += 1;
            if (span[i] == ')') {
                depth -= 1;
                if (depth == 0) break;
            }
        } else return false;
        i += 1;
        if (std.mem.startsWith(u8, path[j..], "()")) {
            j += 2;
        } else return j == path.len and i == span.len;
    }
    // A type function named without its parameters (`bounded.Budget`) is still it.
    return j == path.len or std.mem.eql(u8, path[j..], "()");
}

test "a declaration of a module named below another is named from either, whichever the build adds first" {
    const outer: surface.Module = .{ .name = "pkg", .root = "src/a.zig" };
    const inner: surface.Module = .{ .name = "pkg.http", .root = "src/http.zig" };
    const line = "pkg.http.Server.run fn ( ) void";
    for ([_][2]surface.Module{ .{ outer, inner }, .{ inner, outer } }) |modules| {
        try std.testing.expect(namesDeclaration("- `Server.run` is gone.\n", line, &modules));
        try std.testing.expect(namesDeclaration("- `http.Server.run` is gone.\n", line, &modules));
        try std.testing.expect(namesDeclaration("- `pkg.http.Server.run` is gone.\n", line, &modules));
        try std.testing.expect(!namesDeclaration("- `run` is gone.\n", line, &modules));
        try std.testing.expect(!namesDeclaration("- `tls.Server.run` is gone.\n", line, &modules));
    }
}

test "a breaking entry names a declaration in code form, with its container" {
    const modules = [_]surface.Module{ .{ .name = "pkg", .root = "src/a.zig" }, .{ .name = "build.zig", .root = "build.zig" } };
    try std.testing.expect(namesDeclaration("- `run` takes a size.\n", "pkg.run fn ( usize ) void", &modules));
    try std.testing.expect(namesDeclaration("- `S.x` is gone.\n", "pkg.S.x u32", &modules));
    try std.testing.expect(namesDeclaration("- `Config.bench` is gone.\n", "build.zig.Config.bench ?Bench", &modules));
    try std.testing.expect(namesDeclaration("- `T.y` is gone.\n", "gone.T.y u8", &modules));
    try std.testing.expect(!namesDeclaration("- `x` is gone.\n", "pkg.S.x u32", &modules));
    try std.testing.expect(namesCode("- `run` takes a size.\n", "run", &modules));
    try std.testing.expect(namesCode("- `run(size: u32)` takes a smaller size.\n", "run", &modules));
    try std.testing.expect(namesCode("- `pkg.S.x` is gone.\n", "S.x", &modules));
    // A prose word, a field named without its container, another container, a longer name.
    try std.testing.expect(!namesCode("- The x axis is gone; run it again.\n", "S.x", &modules));
    try std.testing.expect(!namesCode("- `x` is gone.\n", "S.x", &modules));
    try std.testing.expect(!namesCode("- `T.S.x` is gone.\n", "S.x", &modules));
    try std.testing.expect(!namesCode("- `runner` takes a size.\n", "run", &modules));
    // The text between two spans is prose.
    try std.testing.expect(!namesCode("- `a` and run and `b`.\n", "run", &modules));
    // A type function's container, named with its parameters as a reader writes it: a surface
    // line names it `Ring()`.
    try std.testing.expect(namesDeclaration("- `bounded.Ring(T, N).head` is gone.\n", "pkg.bounded.Ring().head field: usize", &modules));
    try std.testing.expect(namesCode("- `bounded.Ring(T, N).head` is `aegis_head`.\n", "bounded.Ring().head", &modules));
    try std.testing.expect(namesCode("- `pkg.bounded.Ring(T, N).head` is gone.\n", "bounded.Ring().head", &modules));
    try std.testing.expect(namesCode("- `bounded.Budget(Repr)` requires less.\n", "bounded.Budget()", &modules));
    try std.testing.expect(namesCode("- `int.Checked(Repr).shl(amount: u4)` takes a narrower amount.\n", "int.Checked().shl", &modules));
    try std.testing.expect(namesCode("- `Lent(T)` is gone.\n", "Lent", &modules));
    try std.testing.expect(namesCode("- `bounded.Budget` requires less.\n", "bounded.Budget()", &modules));
    // Or without them, as a sentence names a member; a longer name is another container still.
    try std.testing.expect(namesCode("- `bounded.Ring.head` is `aegis_head`.\n", "bounded.Ring().head", &modules));
    try std.testing.expect(namesCode("- `pkg.flat.Flat.Builder.set(field, value)` can fail.\n", "flat.Flat().Builder.set", &modules));
    try std.testing.expect(namesCode("- `a.Outer.Inner(T).x` is gone.\n", "a.Outer().Inner().x", &modules));
    try std.testing.expect(!namesCode("- `bounded.Ring.head` is gone.\n", "bounded.RingBuffer().head", &modules));
    try std.testing.expect(!namesCode("- `bounded.Ring.` is gone.\n", "bounded.Ring()", &modules));
    // Another container's field, or the container where its field is meant, is no name of it.
    try std.testing.expect(!namesCode("- `bounded.Ring(T, N)` is gone.\n", "bounded.Ring().head", &modules));
    try std.testing.expect(!namesCode("- `bounded.RingBuffer(T).head` is gone.\n", "bounded.Ring().head", &modules));
    const text = "# Changelog\n\n## [Unreleased]\n\n### Breaking\n\n- `a` is gone.\n\n### Added\n\n- `b`.\n\n## [0.2.0] - 2026-02-01\n\n### Removed\n\n- `c`.\n\n## [0.1.0] - 2026-01-01\n\n### Breaking\n\n- `d`.\n";
    const said = try breakingSince(std.testing.allocator, text, changelog.parseVersion("0.1.0"));
    defer std.testing.allocator.free(said);
    for ([_][]const u8{ "a", "c" }) |name| try std.testing.expect(namesCode(said, name, &modules));
    for ([_][]const u8{ "b", "d" }) |name| try std.testing.expect(!namesCode(said, name, &modules));
}

/// Each of `lines` on a line of its own, every one: what the CHANGELOG must name is read from
/// the refusal, and one that kept some back took a run for every few of them.
fn listed(a: std.mem.Allocator, lines: []const []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    for (lines) |line| try out.writer.print("\n  {s}", .{line});
    return out.written();
}

test "a refusal names every declaration the CHANGELOG leaves out, however many" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lines: [360][]const u8 = undefined;
    for (&lines, 0..) |*line, i| line.* = try a.print("pkg.f{d} fn () void", .{i});
    const text = try listed(a, &lines);
    try std.testing.expectEqual(lines.len, std.mem.count(u8, text, "\n  pkg.f"));
    try std.testing.expect(std.mem.endsWith(u8, text, "\n  pkg.f359 fn () void"));
}

fn git(c: src.Context, argv: []const []const u8) !seam.Ran {
    return seam.runReport(c.a, c.io, .{ .argv = argv, .cwd = c.childCwd(), .environ_map = c.environ_map }, .text);
}

fn succeeded(result: seam.Ran) bool {
    return result.term == .exited and result.term.exited == 0;
}

/// The release tag the surface is compared with: the newest `v<version>` tag in the commit's
/// history, whatever `CHANGELOG.md` (`text`) says, for git records what was released and the
/// text may say otherwise. The tags are the releases of the package at the repository's top;
/// one below it (a sample, a fixture) has none. A commit that releases, before its tag is made,
/// is so compared with the release before. The text must name that release (`## [X.Y.Z]`): the
/// entries since it are what the comparison reads, and a text naming no release that resolves
/// to a tag fails, as does one naming a release while history holds no tag. Null before the
/// first release (neither a tag nor a release) and on the commit that makes it. A shallow clone
/// and git failing fail too, reported: each would compare the surface with nothing, which
/// passes (a clone fetched without tags passed so).
pub fn lastTag(c: *src.Context, text: []const u8) !?[]const u8 {
    const shallow = try must(c, &.{ "git", "rev-parse", "--is-shallow-repository" });
    if (std.mem.eql(u8, shallow, "true")) {
        c.fail("git: this clone is shallow, so the last release tag may be missing from its history: fetch it whole (`git fetch --unshallow`)", .{});
        return error.HistoryUnreadable;
    }
    // The `v*` tags are the releases of the package at the repository's top: one below it (a
    // sample, a fixture) has none of its own.
    const below = (try must(c, &.{ "git", "rev-parse", "--show-prefix" })).len != 0;
    var releases = releasesOf(text);
    const tag = newestOf(if (below) "" else try must(c, &.{ "git", "tag", "--list", "--merged", "HEAD", "v*" })) orelse {
        const named = releases.next() orelse return null;
        // The commit that makes the first release, before its tag: Unreleased empty, one release.
        var problem: changelog.Problem = .{ .line = 0, .what = "" };
        const releasing = if (changelog.unreleased(c.a, text, &problem)) |section| section.empty() else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // changelogNamesChanges reports what is wrong with it.
            error.NoUnreleased, error.Malformed => false,
        };
        if (releasing and releases.next() == null) return null;
        c.fail("git: CHANGELOG.md's release {f} has no tag v{f} in this clone's history, so the surface has nothing to be compared with: fetch the tags (`git fetch --tags`)", .{ named, named });
        return error.HistoryUnreadable;
    };
    while (releases.next()) |release| if (release.order(tag.version) == .eq) return tag.name;
    c.fail("CHANGELOG.md: the newest release tag in this commit's history is {s}, and no `## [{f}] - <date>` heading names it, so what changed since cannot be read; record each release under its version", .{ tag.name, tag.version });
    return error.ReleaseUnnamed;
}

/// Whether the commit is a release of the package, or a fix on one before its tag: the CHANGELOG's
/// newest release is `version`, the manifest's, nothing waits under [Unreleased], and no commit
/// before this one has the tag. Any other commit is on its way to a release. A CHANGELOG missing
/// or malformed, or a version that is none, answers true: what a release is held to holds there.
pub fn isReleasing(c: *src.Context, version: []const u8) !bool {
    if (!try c.exists("CHANGELOG.md")) return true;
    const text = try c.read("CHANGELOG.md");
    const named = changelog.parseVersion(version) orelse return true;
    var problem: changelog.Problem = .{ .line = 0, .what = "" };
    const waiting = changelog.unreleased(c.a, text, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoUnreleased, error.Malformed => return true,
    };
    var releases = releasesOf(text);
    const newest = releases.next() orelse return false;
    if (!waiting.empty() or newest.order(named) != .eq) return false;
    // A package below the repository's top has no tag of its own (`lastTag`).
    if ((try must(c, &.{ "git", "rev-parse", "--show-prefix" })).len != 0) return true;
    const tag = try c.a.print("v{f}", .{named});
    if ((try must(c, &.{ "git", "tag", "--list", tag })).len == 0) return true;
    return (try must(c, &.{ "git", "tag", "--list", "--points-at", "HEAD", tag })).len != 0;
}

/// The releases `CHANGELOG.md` records, newest first: its `## [X.Y.Z]` headings.
fn releasesOf(text: []const u8) Releases {
    return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
}

const Releases = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    fn next(r: *Releases) ?std.SemanticVersion {
        while (r.lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "## [")) continue;
            const end = std.mem.findScalar(u8, line, ']') orelse continue;
            return changelog.parseVersion(line["## [".len..end]) orelse continue;
        }
        return null;
    }
};

/// What git wrote, trimmed, when it succeeded; else what it said is reported, and the
/// history is unreadable.
fn must(c: *src.Context, argv: []const []const u8) ![]const u8 {
    const result = try git(c.*, argv);
    if (succeeded(result)) return std.mem.trim(u8, result.stdout, " \r\n");
    c.fail("{s}: {s}", .{ try std.mem.join(c.a, " ", argv), std.mem.trim(u8, result.stderr, " \r\n") });
    return error.HistoryUnreadable;
}

/// The public surface's change since `tag`, each module read where `tag`'s `build.zig` rooted
/// it, so a module moved or gone is compared too. `configured` is what the configured build
/// exports now (`modulesSince`), and `builds` its modules, which a facade is read through. What a
/// container of `moves` holds unchanged at its new path is no change.
pub fn surfaceSince(c: *src.Context, tag: []const u8, configured: []const surface.Module, builds: *Builds, moves: []const surface.Move) !surface.Change {
    const modules = try modulesSince(c, tag, configured);
    var then = try surfaceAt(c, tag, modules.then, builds);
    defer then.deinit();
    var now: surface.Reading = try .init(c.a, c.a, c.io, modules.now, Tree{ .c = c }, builds);
    defer now.deinit();
    return surface.compare(c.a, &then, &now, moves);
}

/// The `addModule` the public surface reads a module from: its name and its root as literals.
pub const literal_module = "`b.addModule(\"name\", .{ .root_source_file = b.path(\"src/root.zig\") })`";

/// What a tag whose `build.zig` names a module or its root through other than a literal gives:
/// formatted with its tag, `literal_module` and its tag again.
pub const unread_baseline = "build.zig at {s} names a module or its root through other than a literal ({s}), so what {s} exported is unknown";

/// The modules the package exported at `tag` and exports now, each read from its `build.zig`
/// (`surface.declaredModules`). Each module the configured build exports must be one the text
/// says, or the text is not the whole of it, and the tag's cannot be read from its text either.
fn modulesSince(c: *src.Context, tag: []const u8, configured: []const surface.Module) !struct { then: []const surface.Module, now: []const surface.Module } {
    const now = try surface.declaredModules(c.a, try c.read("build.zig")) orelse {
        c.fail("build.zig: an `addModule` names its module or its root through other than a literal ({s}), so what {s} exported cannot be read beside it", .{ literal_module, tag });
        return error.SurfaceUnreadable;
    };
    for (configured) |module| {
        for (now) |said| {
            if (std.mem.eql(u8, said.name, module.name) and std.mem.eql(u8, said.root, module.root)) break;
        } else {
            c.fail("build.zig exports {s} (rooted at {s}) where no `addModule` in it says so ({s}), so what {s} exported cannot be read from its text", .{ module.name, module.root, literal_module, tag });
            return error.SurfaceUnreadable;
        }
    }
    const text = try (Revision{ .c = c, .name = tag }).read(c.a, "build.zig") orelse return .{ .then = &.{}, .now = now };
    // A tag whose `build.zig` names a module through other than a literal (strand-schema's
    // v0.1.0, through a helper) can never be read, and each release after it is compared with
    // it: failing here would refuse every one. Its callers say so (`unread_baseline`).
    const then = try c.a.dupe(surface.Module, try surface.declaredModules(c.a, text) orelse return error.BaselineUnreadable);
    // A module is the one of its name, wherever its root was.
    for (then) |*module| for (now) |said| {
        if (std.mem.eql(u8, said.name, module.name) and !std.mem.eql(u8, said.root, module.root)) module.built = said.root;
    };
    return .{ .then = then, .now = now };
}

/// The configured build's modules, which the public surface reads a facade through: known
/// already (the lint's), or configured by `configure` the first time a surface imports a
/// module, once for every surface read after.
pub const Builds = struct {
    c: ?*src.Context = null,
    known: ?assembly.Build = null,
    configure: ?*const fn (*src.Context) anyerror!assembly.Build = null,

    pub fn get(builds: *Builds) !assembly.Build {
        if (builds.known) |known| return known;
        const configure = builds.configure orelse return .{};
        builds.known = try configure(builds.c.?); // safe: a configuring Builds is made with its context
        return builds.known.?;
    }
};

/// The working tree's public surface, a facade read through the modules `builds` gives.
pub fn surfaceOf(c: *src.Context, modules: []const surface.Module, builds: *Builds) ![]const []const u8 {
    return surface.list(c.a, c.a, c.io, modules, Tree{ .c = c }, builds);
}

/// The public surface at `revision`, its files read there and a facade read through the
/// modules the configured build binds now: what a module's name means is the build's, and a
/// revision's build is not configured here.
fn surfaceAt(c: *src.Context, revision: []const u8, modules: []const surface.Module, builds: *Builds) !surface.Reading {
    var files: ?std.StringHashMapUnmanaged(void) = null;
    return .init(c.a, c.a, c.io, modules, Revision{ .c = c, .name = revision, .files = &files }, builds);
}

/// The package's files as the working tree holds them.
pub const Tree = struct {
    c: *const src.Context,

    pub fn read(tree: Tree, a: std.mem.Allocator, path: []const u8) !?[]const u8 {
        if (!try tree.c.exists(path)) return null;
        return try a.dupe(u8, try tree.c.read(path));
    }
};

/// The package's files as a revision holds them. A file the revision does not hold is null; git
/// failing otherwise is an error, reported, never a file that is not there.
pub const Revision = struct {
    c: *src.Context,
    name: []const u8,
    /// The revision's files, from the package's directory, listed by one git run on the first
    /// read, where a surface reads hundreds; null asks git of each file.
    files: ?*?std.StringHashMapUnmanaged(void) = null,

    pub fn read(at: Revision, a: std.mem.Allocator, path: []const u8) !?[]const u8 {
        if (at.files) |known| {
            if (known.* == null) {
                var tree: std.StringHashMapUnmanaged(void) = .empty;
                // `-z`: a name git would quote in a line (`café.zig`) is as it is.
                var names = std.mem.splitScalar(u8, try must(at.c, &.{ "git", "ls-tree", "-r", "-z", "--name-only", at.name }), 0);
                while (names.next()) |each| if (each.len != 0) try tree.put(at.c.a, each, {});
                known.* = tree;
            }
            if (!known.*.?.contains(path)) return null;
        } else if ((try must(at.c, &.{ "git", "ls-tree", "--name-only", at.name, "--", path })).len == 0) return null;
        const result = try git(at.c.*, &.{ "git", "show", try a.print("{s}:./{s}", .{ at.name, path }) });
        if (!succeeded(result)) {
            at.c.fail("git show {s}:./{s}: {s}", .{ at.name, path, std.mem.trim(u8, result.stderr, " \r\n") });
            return error.HistoryUnreadable;
        }
        return result.stdout;
    }
};

// Tests ------------------------------------------------------------------

/// The changelog check with no build to read a facade through: the fixtures import no module.
fn changelogUnbound(c: *src.Context, modules: []const surface.Module) !void {
    var builds: Builds = .{};
    return changelogNamesChanges(c, modules, &builds);
}

// A package in a temporary directory with a git history of its own, away from the user's git configuration.
const Fixture = struct {
    /// The test's temporary directory, which the test owns and cleans up (`std.testing.tmpDir`).
    dir: aegis.own.Unowned(std.Io.Dir),
    env: std.process.Environ.Map,
    arena: std.heap.ArenaAllocator,
    /// What a failed decision reports, kept here so that a passing test prints nothing.
    held: std.Io.Writer.Allocating,

    fn init(dir: std.Io.Dir, version: []const u8) !*Fixture {
        const f = try std.testing.allocator.create(Fixture);
        f.arena = .init(std.testing.allocator);
        f.held = .init(std.testing.allocator);
        f.dir = .of(dir);
        f.env = try std.testing.environ.createMap(f.arena.allocator());
        try f.env.put("GIT_CONFIG_NOSYSTEM", "1");
        try f.env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try f.env.put("HOME", try f.dir.get().realPathFileAlloc(std.testing.io, ".", f.arena.allocator()));
        try f.write("build.zig.zon", try f.arena.allocator().print(".{{\n    .name = .pkg,\n    .version = \"{s}\",\n    .paths = .{{ \"build.zig\", \"build.zig.zon\", \"src\", \"CHANGELOG.md\" }},\n}}\n", .{version}));
        try f.write("build.zig", "pub fn build(b: *@import(\"std\").Build) void {\n    _ = b.addModule(\"pkg\", .{ .root_source_file = b.path(\"src/a.zig\") });\n}\n");
        try f.write("src/a.zig", "pub const a = 1;\n");
        try f.write("bench/b.zig", "pub const b = 1;\n");
        try f.write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - 2026-01-01\n\n- First.\n\n[Unreleased]: https://github.com/o/r/compare/v0.1.0...HEAD\n[0.1.0]: https://github.com/o/r/releases/tag/v0.1.0\n");
        try f.git(&.{ "init", "-q", "-b", "main" });
        try f.commit("First");
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.held.deinit();
        f.arena.deinit();
        std.testing.allocator.destroy(f);
    }

    fn write(f: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.Io.Dir.path.dirname(path)) |dir| try f.dir.get().createDirPath(std.testing.io, dir);
        try f.dir.get().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn git(f: *Fixture, args: []const []const u8) !void {
        const a = f.arena.allocator();
        const argv = try std.mem.concat(a, []const u8, &.{ &.{ "git", "-c", "user.name=Preflight", "-c", "user.email=preflight@example.invalid", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false" }, args });
        const result = try seam.runReport(a, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = f.dir.get() }, .environ_map = &f.env }, .text);
        if (!succeeded(result)) return error.FixtureGitFailed;
    }

    fn commit(f: *Fixture, message: []const u8) !void {
        try f.git(&.{ "add", "-A" });
        try f.git(&.{ "commit", "-q", "-m", message });
    }

    fn context(f: *Fixture) src.Context {
        return .{ .a = f.arena.allocator(), .io = std.testing.io, .dir = f.dir, .environ_map = &f.env, .held = &f.held };
    }

    fn read(f: *Fixture, path: []const u8) ![]const u8 {
        return seam.file(std.testing.io, f.dir.get(), path, f.arena.allocator(), .record);
    }

    fn unreleased(f: *Fixture, body: []const u8) !void {
        const text = try f.arena.allocator().print("# Changelog\n\n## [Unreleased]\n\n{s}\n## [0.1.0] - 2026-01-01\n\n- First.\n\n[Unreleased]: https://github.com/o/r/compare/v0.1.0...HEAD\n[0.1.0]: https://github.com/o/r/releases/tag/v0.1.0\n", .{body});
        try f.write("CHANGELOG.md", text);
    }
};

test "the declared version is read from the manifest" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir, "2.0.7");
    defer f.deinit();
    var c = f.context();
    try std.testing.expectEqual(std.SemanticVersion{ .major = 2, .minor = 0, .patch = 7 }, try declared(&c));
    try f.write("build.zig.zon", ".{ .name = .pkg, .version = \"2.0\", .paths = .{\"\"} }\n");
    try std.testing.expectError(error.InvalidVersion, declared(&c));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
}

test "a manifest and a CHANGELOG at different releases are refused, naming both" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir, "0.1.1");
    defer f.deinit();
    var c = f.context();
    try versionAgrees(&c);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), ".version is 0.1.1 and CHANGELOG.md's newest release is 0.1.0") != null);
}

test "the README's refs of the package's own repository are the declared version; another's, a prerelease and a pinned commit are left alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir, "0.2.0");
    defer f.deinit();
    try f.write("build.zig.zon", ".{ .name = .my_pkg, .version = \"0.2.0\", .paths = .{\"\"} }\n");
    // No README, and one that names no ref: nobody has to have one.
    var none = f.context();
    try readmeAgrees(&none);
    try f.write("README.md", "# my-pkg\n");
    try readmeAgrees(&none);
    try f.write("README.md",
        \\`zig fetch --save git+https://github.com/o/my-pkg?ref=v0.2.0`, or `git+https://github.com/o/my_pkg.git?ref=v0.2.0`.
        \\Install https://github.com/o/my-pkg?ref=v0.2.0.
        \\Others: https://github.com/o/pkg?ref=v0.1.0 https://github.com/o/not-my-pkg?ref=v0.1.0 https://github.com/my-pkg/b?ref=v0.1.0
        \\Not a release: https://github.com/o/my-pkg?ref=main https://github.com/o/my-pkg?ref=v0.1.0-rc.1 https://github.com/o/my-pkg?ref=vX.Y.Z
        \\Pinned: https://github.com/o/my-pkg?ref=v0.1.0#0123456789012345678901234567890123456789
        \\
    );
    try readmeAgrees(&none);
    try std.testing.expectEqual(@as(usize, 0), none.errors);
    var c = f.context();
    try f.write("README.md", "# my-pkg\n\n`https://github.com/o/my-pkg?ref=v0.1.0` or `https://github.com/o/my-pkg.git?ref=v0.2.0`.\nThen https://github.com/o/my-pkg?ref=v0.1.9.\n");
    try readmeAgrees(&c);
    try std.testing.expectEqual(@as(usize, 2), c.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "README.md:3: names this package at v0.1.0, and build.zig.zon's .version is 0.2.0") != null);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "give its commit after it (`?ref=v0.1.0#<commit>`), which is not checked") != null);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "README.md:4: names this package at v0.1.9") != null);
}

const package_modules = [_]surface.Module{.{ .name = "pkg", .root = "src/a.zig" }};

/// A package tagged v0.1.0 whose `src/a.zig`, its module's root, declares `run`.
/// A package tagged v0.1.0, in `dir`, which the calling test owns.
fn tagged(dir: std.Io.Dir) !*Fixture {
    const f = try Fixture.init(dir, "0.1.0");
    try f.write("src/a.zig", "pub const a = 1;\npub fn run(size: usize) void { _ = size; }\n");
    try f.commit("Run");
    try f.git(&.{ "tag", "v0.1.0" });
    return f;
}

test "a changed public declaration needs a breaking entry, in [Unreleased] or in a release since the tag" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tagged(tmp.dir);
    defer f.deinit();
    try f.write("src/a.zig", "pub const a = 1;\npub fn run(size: u32) void { _ = size; }\n");
    try f.unreleased("### Changed\n\n- A smaller size.\n");
    try f.commit("Change");
    var c = f.context();
    try changelogUnbound(&c, &package_modules);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "pkg.run fn ( usize ) void") != null);
    try f.unreleased("### Breaking\n\n- `run` takes a `u32`.\n");
    var said = f.context();
    try changelogUnbound(&said, &package_modules);
    try std.testing.expectEqual(@as(usize, 0), said.errors);
    // Released and not yet tagged, as `bay release` gates it: the release says it.
    try f.write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.2.0] - 2026-03-04\n\n### Breaking\n\n- `run` takes a `u32`.\n\n## [0.1.0] - 2026-01-01\n\n- First.\n");
    var released = f.context();
    try changelogUnbound(&released, &package_modules);
    try std.testing.expectEqual(@as(usize, 0), released.errors);
}

test "a declaration this Zig respells is the one the tag had: both sides read as Z011 migrates them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir, "0.1.0");
    defer f.deinit();
    // shuttle's and reactor's public fields, typed by the target, respelt by `bay fix`.
    try f.write("src/a.zig", "const builtin = @import(\"builtin\");\npub const Context = struct { bounds: if (builtin.os.tag == .windows) u32 else void };\npub const supported = switch (builtin.cpu.arch) {\n    .x86_64, .aarch64 => true,\n    else => false,\n};\n");
    try f.commit("Context");
    try f.git(&.{ "tag", "v0.1.0" });
    try f.write("src/a.zig", "const builtin = @import(\"builtin\");\npub const Context = struct { bounds: if (builtin.target.os.tag == .windows) u32 else void };\npub const supported = switch (builtin.target.cpu.arch) {\n    .x86_64, .aarch64 => true,\n    else => false,\n};\n");
    try f.unreleased("### Changed\n\n- Zig 0.17's spellings.\n");
    try f.commit("Respell");
    var c = f.context();
    try changelogUnbound(&c, &package_modules);
    if (c.errors != 0) std.debug.print("{s}\n", .{f.held.written()});
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    // A change the respelling does not explain still needs its entry.
    try f.write("src/a.zig", "const builtin = @import(\"builtin\");\npub const Context = struct { bounds: if (builtin.target.os.tag == .windows) u64 else void };\npub const supported = switch (builtin.target.cpu.arch) {\n    .x86_64, .aarch64 => true,\n    else => false,\n};\n");
    var changed = f.context();
    try changelogUnbound(&changed, &package_modules);
    try std.testing.expectEqual(@as(usize, 1), changed.errors);
}

test "an added public declaration needs an entry; one that only adds needs no breaking one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tagged(tmp.dir);
    defer f.deinit();
    try f.write("src/a.zig", "pub const a = 1;\npub fn run(length: usize) void { _ = length; }\npub fn more() void {}\n");
    try f.commit("More");
    var c = f.context();
    try changelogUnbound(&c, &package_modules);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "added these public declarations") != null);
    try f.unreleased("### Added\n\n- `more`.\n");
    var said = f.context();
    try changelogUnbound(&said, &package_modules);
    try std.testing.expectEqual(@as(usize, 0), said.errors);
}

test "a change inside a function, and a package with no tag, need nothing; an entry under no group is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tagged(tmp.dir);
    defer f.deinit();
    try f.write("src/a.zig", "pub const a = 1;\npub fn run(size: usize) void { _ = size + 1; }\n");
    try f.commit("Inside");
    var c = f.context();
    try changelogUnbound(&c, &package_modules);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try f.unreleased("- Loose.\n");
    var loose = f.context();
    try changelogUnbound(&loose, &package_modules);
    try std.testing.expectEqual(@as(usize, 1), loose.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "CHANGELOG.md:5: an entry under no group") != null);
    var fresh_tmp = std.testing.tmpDir(.{});
    defer fresh_tmp.cleanup();
    const fresh = try Fixture.init(fresh_tmp.dir, "0.1.0");
    defer fresh.deinit();
    try fresh.write("src/a.zig", "pub fn gone() void {}\n");
    var untagged = fresh.context();
    try changelogUnbound(&untagged, &package_modules);
    try std.testing.expectEqual(@as(usize, 0), untagged.errors);
}

test "a module moved or gone since the tag is compared where the tag's build rooted it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tagged(tmp.dir);
    defer f.deinit();
    // The module's root moves, and `run` with it is gone.
    try f.write("src/b.zig", "pub const a = 1;\n");
    try f.write("build.zig", "pub fn build(b: *@import(\"std\").Build) void {\n    _ = b.addModule(\"pkg\", .{ .root_source_file = b.path(\"src/b.zig\") });\n}\n");
    try f.unreleased("### Changed\n\n- The root is b.zig.\n");
    try f.commit("Move");
    const moved = [_]surface.Module{.{ .name = "pkg", .root = "src/b.zig" }};
    var c = f.context();
    try changelogUnbound(&c, &moved);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "pkg.run fn ( usize ) void") != null);
    // The module no longer exported at all: each of its lines is gone.
    try f.write("build.zig", "pub fn build(_: *@import(\"std\").Build) void {}\n");
    try f.commit("Drop");
    var dropped = f.context();
    try changelogUnbound(&dropped, &.{.{ .name = "build.zig", .root = "build.zig" }});
    try std.testing.expectEqual(@as(usize, 1), dropped.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "pkg.a const") != null);
    // A module the configured build exports and the text does not say cannot be compared.
    var unsaid = f.context();
    try changelogUnbound(&unsaid, &package_modules);
    try std.testing.expectEqual(@as(usize, 1), unsaid.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "where no `addModule` in it says so") != null);
}

test "a file whose name git quotes is read at the tag as any other" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tagged(tmp.dir);
    defer f.deinit();
    try f.write("src/a.zig", "pub const drinks = @import(\"caf\u{e9}.zig\");\n");
    try f.write("src/caf\u{e9}.zig", "pub fn kept() void {}\npub fn gone() void {}\n");
    try f.commit("Named so");
    try f.git(&.{ "tag", "v0.1.1" });
    try f.write("src/caf\u{e9}.zig", "pub fn kept() void {}\n");
    var c = f.context();
    var builds: Builds = .{};
    const change = try surfaceSince(&c, "v0.1.1", &package_modules, &builds, &.{});
    try std.testing.expectEqual(@as(usize, 1), change.removed.len);
    try std.testing.expect(std.mem.find(u8, change.removed[0], "gone") != null);
    try std.testing.expectEqual(@as(usize, 0), change.added.len);
}

test "a release whose tag the clone lacks fails; a commit that releases is compared with the release before" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tagged(tmp.dir);
    defer f.deinit();
    // Work after 0.1.0 in a clone without its tag: the removal would pass unseen (review-1029 M7).
    try f.write("src/a.zig", "pub const a = 1;\n");
    try f.unreleased("### Fixed\n\n- x.\n");
    try f.commit("Remove run");
    try f.git(&.{ "tag", "-d", "v0.1.0" });
    var lacking = f.context();
    try changelogUnbound(&lacking, &package_modules);
    try std.testing.expectEqual(@as(usize, 1), lacking.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "release 0.1.0 has no tag v0.1.0 in this clone's history") != null);
    // The commit that releases 0.2.0, before its tag is made, is compared with 0.1.0's.
    try f.git(&.{ "tag", "v0.1.0", "HEAD~1" });
    try f.write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.2.0] - 2026-02-01\n\n### Fixed\n\n- x.\n\n## [0.1.0] - 2026-01-01\n\n- First.\n");
    try f.commit("Release v0.2.0");
    var releasing = f.context();
    try changelogUnbound(&releasing, &package_modules);
    try std.testing.expectEqual(@as(usize, 1), releasing.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "since v0.1.0 the package removed or changed") != null);
}

test "the newest tag in history is the base whatever the headings say, and a CHANGELOG must name it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tagged(tmp.dir);
    defer f.deinit();
    try f.write("src/a.zig", "pub const a = 1;\n");
    // Headings that name no release resolving to the tag: without brackets, with a v, or none
    // (review-1029b N8). Each would leave the removal unseen.
    for ([_][]const u8{
        "# Changelog\n\n## [Unreleased]\n\n### Fixed\n\n- x.\n\n## 0.1.0 - 2026-01-01\n\n- First.\n",
        "# Changelog\n\n## [Unreleased]\n\n### Fixed\n\n- x.\n\n## [v0.1.0] - 2026-01-01\n\n- First.\n",
        "# Changelog\n\n## [Unreleased]\n\n### Fixed\n\n- x.\n",
    }) |text| {
        f.held.clearRetainingCapacity();
        try f.write("CHANGELOG.md", text);
        var c = f.context();
        try changelogUnbound(&c, &package_modules);
        try std.testing.expectEqual(@as(usize, 1), c.errors);
        try std.testing.expect(std.mem.find(u8, f.held.written(), "the newest release tag in this commit's history is v0.1.0, and no `## [0.1.0] - <date>` heading names it") != null);
    }
    // A heading for a release never tagged does not move the base: the removal since v0.1.0 is
    // still seen.
    f.held.clearRetainingCapacity();
    try f.write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.3.0] - 2026-03-01\n\n### Fixed\n\n- x.\n\n## [0.1.0] - 2026-01-01\n\n- First.\n");
    try f.commit("Remove run");
    var untagged = f.context();
    try changelogUnbound(&untagged, &package_modules);
    try std.testing.expectEqual(@as(usize, 1), untagged.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "since v0.1.0 the package removed or changed") != null);
    // A package below the repository's top, as a sample is, has no tags of its own: the
    // repository's are its top package's.
    f.held.clearRetainingCapacity();
    for ([_][]const u8{ "build.zig", "build.zig.zon", "src/a.zig" }) |path| try f.write(try f.arena.allocator().print("sample/{s}", .{path}), try f.read(path));
    try f.write("sample/CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n### Added\n\n- A sample.\n");
    try f.commit("Sample");
    var sample = f.context();
    const sample_dir = try f.dir.get().openDir(std.testing.io, "sample", .{});
    defer sample_dir.close(std.testing.io);
    sample.dir = .of(sample_dir);
    try changelogUnbound(&sample, &package_modules);
    try std.testing.expectEqual(@as(usize, 0), sample.errors);
}

test "a tag whose build.zig names its module through a helper is no baseline: said once, its changes since compared with nothing; the working tree's still names its modules by literals" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir, "0.1.0");
    defer f.deinit();
    // strand-schema's v0.1.0: its module's options from a helper.
    const helper = "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    _ = b.addModule(\"pkg\", options(b));\n}\nfn options(b: *std.Build) std.Build.Module.CreateOptions {\n    return .{ .root_source_file = b.path(\"src/a.zig\") };\n}\n";
    try f.write("build.zig", helper);
    try f.write("src/a.zig", "pub const a = 1;\npub fn run(size: usize) void { _ = size; }\n");
    try f.commit("Run");
    try f.git(&.{ "tag", "v0.1.0" });
    // Its literal build.zig now, and `run` gone with no entry: nothing to compare it with.
    try f.write("build.zig", "pub fn build(b: *@import(\"std\").Build) void {\n    _ = b.addModule(\"pkg\", .{ .root_source_file = b.path(\"src/a.zig\") });\n}\n");
    try f.write("src/a.zig", "pub const a = 1;\n");
    try f.commit("Literal");
    var c = f.context();
    try changelogUnbound(&c, &package_modules);
    if (c.errors != 0) std.debug.print("{s}\n", .{f.held.written()});
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    const said = f.held.written();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, "build.zig at v0.1.0 names a module or its root through other than a literal"));
    try std.testing.expect(std.mem.find(u8, said, "compared with nothing") != null);
    // The working tree's own build.zig through a helper is still refused.
    f.held.clearRetainingCapacity();
    try f.write("build.zig", helper);
    var helped = f.context();
    try changelogUnbound(&helped, &package_modules);
    try std.testing.expectEqual(@as(usize, 1), helped.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "build.zig: an `addModule` names its module or its root through other than a literal") != null);
}

test "a shallow clone and a failing git are errors, never a surface compared with nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tagged(tmp.dir);
    defer f.deinit();
    const origin = try f.dir.get().realPathFileAlloc(std.testing.io, ".", f.arena.allocator());
    try f.git(&.{ "clone", "--quiet", "--depth", "1", try f.arena.allocator().print("file://{s}", .{origin}), "shallow" });
    var shallow = f.context();
    const shallow_dir = try f.dir.get().openDir(std.testing.io, "shallow", .{});
    defer shallow_dir.close(std.testing.io);
    shallow.dir = .of(shallow_dir);
    try changelogUnbound(&shallow, &package_modules);
    try std.testing.expectEqual(@as(usize, 1), shallow.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "this clone is shallow") != null);
    var c = f.context();
    var unconfigured: Builds = .{};
    try std.testing.expectError(error.HistoryUnreadable, surfaceSince(&c, "v9.9.9", &package_modules, &unconfigured, &.{}));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
}

test "a released section stays as its tag recorded it; [Unreleased] and a release cut since may change" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tagged(tmp.dir);
    defer f.deinit();
    const kept = "# Changelog\n\n## [Unreleased]\n\n## [0.2.0] - 2026-02-01\n\n### Added\n\n- New.\n\n## [0.1.0] - 2026-01-01\n\n- First.\n\n[Unreleased]: https://github.com/o/r/compare/v0.2.0...HEAD\n[0.2.0]: https://github.com/o/r/releases/tag/v0.2.0\n[0.1.0]: https://github.com/o/r/releases/tag/v0.1.0\n";
    try f.unreleased("### Added\n\n- New.\n");
    var c = f.context();
    try releasesKept(&c);
    try f.write("CHANGELOG.md", kept);
    try releasesKept(&c);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    // The next release's entries put under the tagged one, as a rebase across its cut did.
    try f.write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - 2026-01-01\n\n- First.\n\n### Added\n\n- New.\n\n[Unreleased]: https://github.com/o/r/compare/v0.1.0...HEAD\n[0.1.0]: https://github.com/o/r/releases/tag/v0.1.0\n");
    try releasesKept(&c);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "CHANGELOG.md:5: release 0.1.0's section is not the text tag v0.1.0 records") != null);
    // Its date changed.
    try f.write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - 2026-01-02\n\n- First.\n");
    try releasesKept(&c);
    try std.testing.expectEqual(@as(usize, 2), c.errors);
    // Its section gone.
    try f.write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n");
    try releasesKept(&c);
    try std.testing.expectEqual(@as(usize, 3), c.errors);
    try std.testing.expect(std.mem.find(u8, f.held.written(), "release 0.1.0's section, which tag v0.1.0 records, is gone") != null);
}

test "with no tag nothing is compared, said nothing; a tag that held no CHANGELOG is said, with git's reason" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir, "0.1.0");
    defer f.deinit();
    try f.write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - 2026-01-09\n\n- Other.\n");
    var c = f.context();
    try releasesKept(&c);
    try std.testing.expectEqualStrings("", f.held.written());
    try f.git(&.{ "rm", "-q", "-f", "CHANGELOG.md" });
    try f.commit("No changelog");
    try f.git(&.{ "tag", "v0.1.0" });
    try f.write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - 2026-01-09\n\n- Other.\n");
    try releasesKept(&c);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    // Said, with git's reason: nothing passes unsaid.
    try std.testing.expect(std.mem.find(u8, f.held.written(), "CHANGELOG.md: released sections not compared with their tag: git show v0.1.0:CHANGELOG.md: ") != null);
}
