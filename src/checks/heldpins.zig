//! Each git pin of the manifest is held by a branch or a tag of its remote, not just fetchable
//! by its commit. A host serves a commit no ref holds for as long as it keeps it, and may
//! collect it at any time: a pin to such a commit builds today and fails to fetch after, in
//! every consumer at once. A branch deleted while it held a pin is such a gap. `preflight pin`,
//! the hosted `pinned` job's check, refuses one by name before anything is built.
//!
//! Each distinct remote is fetched once (several pins of one repository share it), commits only
//! (`--filter=tree:0`), into a bare repository of its own; a commit it does not hold, or one no
//! ref there contains, is not held. git is never let fetch the commit itself (`--no-lazy-fetch`):
//! a host serves it whether or not a ref holds it.
const std = @import("std");
const src = @import("source.zig");
const seam = @import("input.zig");

/// A dependency the manifest pins by git commit (`git+<remote>[?ref=<ref>]#<commit>`).
pub const Pin = struct { name: []const u8, remote: []const u8, commit: []const u8 };

/// The git pins of the manifest's `dependencies` and `dev_dependencies`, read with Zig's parser:
/// each entry whose `url` is a git URL naming a full commit.
pub fn pins(a: std.mem.Allocator, text: [:0]const u8) ![]const Pin {
    var tree = try std.zig.Ast.parse(a, text, .{ .mode = .zon });
    if (tree.errors.len != 0) return error.InvalidManifest;
    var found: std.ArrayList(Pin) = .empty;
    var buffer: [2]std.zig.Ast.Node.Index = undefined;
    const root = tree.nodeData(.root).node;
    const manifest = tree.fullStructInit(&buffer, root) orelse return error.InvalidManifest;
    for (manifest.ast.fields) |field| {
        const key = tree.tokenSlice(tree.firstToken(field) - 2);
        if (!std.mem.eql(u8, key, "dependencies") and !std.mem.eql(u8, key, "dev_dependencies")) continue;
        var dependencies_buffer: [2]std.zig.Ast.Node.Index = undefined;
        const dependencies = tree.fullStructInit(&dependencies_buffer, field) orelse continue;
        for (dependencies.ast.fields) |dependency| {
            const name = std.mem.trim(u8, tree.tokenSlice(tree.firstToken(dependency) - 2), "@\"");
            var entry_buffer: [2]std.zig.Ast.Node.Index = undefined;
            const entry = tree.fullStructInit(&entry_buffer, dependency) orelse continue;
            for (entry.ast.fields) |value| {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.firstToken(value) - 2), "url")) continue;
                const token = tree.firstToken(value);
                if (tree.tokenTag(token) != .string_literal) continue;
                const url = try std.zig.string_literal.parseAlloc(a, tree.tokenSlice(token));
                if (parse(url)) |pin| try found.append(a, .{ .name = name, .remote = pin.remote, .commit = pin.commit });
            }
        }
    }
    return found.items;
}

/// The remote and the commit of a git URL naming a full commit; null for any other URL (an
/// archive's, a ref that names no commit).
fn parse(url: []const u8) ?struct { remote: []const u8, commit: []const u8 } {
    if (!std.mem.startsWith(u8, url, "git+")) return null;
    const hash = std.mem.findScalarLast(u8, url, '#') orelse return null;
    const commit = url[hash + 1 ..];
    if (commit.len != 40) return null;
    for (commit) |byte| if (!std.ascii.isHex(byte)) return null;
    const end = std.mem.findScalar(u8, url[0..hash], '?') orelse hash;
    return .{ .remote = url["git+".len..end], .commit = commit };
}

/// Fails, by name, on each pin of the manifest at `manifest_path` that no branch or tag of its
/// remote holds; `work`, under the package's directory, is where each remote is fetched, removed
/// after.
pub fn check(c: *src.Context, manifest_path: []const u8, work: []const u8) !void {
    const text = try c.a.dupeSentinel(u8, try c.read(manifest_path), 0);
    const found = try pins(c.a, text);
    if (found.len == 0) return;
    const dir = c.directory();
    try dir.createDirPath(c.io, work);
    defer dir.deleteTree(c.io, work) catch |err| c.report("pin: {s} is left in the package ({t})\n", .{ work, err });
    var fetched: std.array_hash_map.String([]const u8) = .empty;
    var unheld: usize = 0;
    for (found) |pin| {
        const entry = try fetched.getOrPut(c.a, pin.remote);
        if (!entry.found_existing) {
            const bare = try std.Io.Dir.path.join(c.a, &.{ work, try c.a.print("{d}.git", .{fetched.count() - 1}) });
            const cloned = try git(c, &.{ "clone", "--quiet", "--bare", "--filter=tree:0", "--no-local", pin.remote, bare });
            if (!cloned.ok) {
                c.fail("pin: {s}: fetching {s}'s branches and tags: {s}", .{ pin.name, pin.remote, cloned.err });
                return error.UnheldPin;
            }
            entry.value_ptr.* = bare;
        }
        const bare = entry.value_ptr.*;
        const present = try git(c, &.{ "--no-lazy-fetch", "-C", bare, "cat-file", "-e", try c.a.print("{s}^{{commit}}", .{pin.commit}) });
        const holding = if (present.ok) try git(c, &.{ "--no-lazy-fetch", "-C", bare, "for-each-ref", "--count=1", "--format=%(refname)", "--contains", pin.commit, "refs/heads", "refs/tags" }) else present;
        if (present.ok and holding.ok and holding.out.len != 0) continue;
        c.fail("pin: {s} pins {s}, which no branch or tag of {s} holds; a host may collect such a commit at any time, so push a branch that holds it", .{ pin.name, pin.commit, pin.remote });
        unheld += 1;
    }
    if (unheld != 0) return error.UnheldPin;
    c.report("pin: {d} git pins of {s}, each held by a branch or tag of its remote ({d} fetched)\n", .{ found.len, manifest_path, fetched.count() });
}

const Ran = struct { ok: bool, out: []const u8, err: []const u8 };

fn git(c: *src.Context, args: []const []const u8) !Ran {
    const argv = try std.mem.concat(c.a, []const u8, &.{ &.{"git"}, args });
    const result = try seam.run(c.a, c.io, .{ .argv = argv, .cwd = c.childCwd(), .environ_map = c.environ_map }, .line);
    return .{ .ok = result.term == .exited and result.term.exited == 0, .out = std.mem.trim(u8, result.stdout, " \t\r\n"), .err = std.mem.trim(u8, result.stderr, " \t\r\n") };
}

test "a manifest's git pins are read by dependency, each with its remote and its commit; an archive or a ref is none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = try pins(a,
        \\.{
        \\    .name = .sample,
        \\    .dependencies = .{
        \\        .strand = .{ .url = "git+https://github.com/o/strand#05257ee04f565d8a9aa0b3ad69355119beff3262", .hash = "h" },
        \\        .@"two-words" = .{ .url = "git+https://github.com/o/two?ref=v0.2.0#0db3ec9e655576bb046cf21d2be41d67afb04452", .hash = "h" },
        \\        .archive = .{ .url = "https://example.com/a.tar.gz", .hash = "h" },
        \\        .branch = .{ .url = "git+https://github.com/o/b#main", .hash = "h" },
        \\        .local = .{ .path = ".." },
        \\    },
        \\    .dev_dependencies = .{
        \\        .preflight = .{ .url = "git+https://github.com/o/preflight#5c92696b4502200896531a098465ac54beb31015", .hash = "h" },
        \\    },
        \\}
    );
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try std.testing.expectEqualStrings("strand", found[0].name);
    try std.testing.expectEqualStrings("https://github.com/o/strand", found[0].remote);
    try std.testing.expectEqualStrings("two-words", found[1].name);
    try std.testing.expectEqualStrings("https://github.com/o/two", found[1].remote);
    try std.testing.expectEqualStrings("0db3ec9e655576bb046cf21d2be41d67afb04452", found[1].commit);
    try std.testing.expectEqualStrings("preflight", found[2].name);
}

test "a pin to a commit no branch or tag of its remote holds is refused by name, and one a branch holds passes" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    // The remote: `kept` on main, and `gone`, whose branch was deleted, as a pruned wip/ branch
    // that held a pin. The host still holds the commit; no ref does.
    try tmp.dir.createDirPath(io, "remote");
    try tmp.dir.createDirPath(io, "package");
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(try tmp.dir.openDir(io, "remote", .{})) };
    const identity: []const []const u8 = &.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false" };
    for ([_][]const []const u8{ &.{"init"}, &.{ "commit", "--allow-empty", "-m", "kept" }, &.{ "checkout", "-b", "gone" }, &.{ "commit", "--allow-empty", "-m", "gone" } }) |args| {
        const ran = try git(&c, try std.mem.concat(a, []const u8, &.{ identity, args }));
        if (!ran.ok) std.debug.print("{s}\n", .{ran.err});
        try std.testing.expect(ran.ok);
    }
    const gone = (try git(&c, &.{ "rev-parse", "HEAD" })).out;
    const kept = (try git(&c, &.{ "rev-parse", "main" })).out;
    for ([_][]const []const u8{ &.{ "checkout", "main" }, &.{ "branch", "-D", "gone" } }) |args| try std.testing.expect((try git(&c, args)).ok);
    c.dir = .of(try tmp.dir.openDir(io, "package", .{}));
    const remote = try a.print("file://{s}/remote", .{top});
    for ([_]struct { commit: []const u8, held: bool }{ .{ .commit = gone, .held = false }, .{ .commit = kept, .held = true } }) |case| {
        // A package pinning preflight by path, as preflight's own sample: the pin check reads its
        // other pins all the same.
        try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = try a.print(".{{ .name = .sample, .dependencies = .{{ .preflight = .{{ .path = \"..\" }}, .fixture = .{{ .url = \"git+{s}#{s}\", .hash = \"h\" }} }} }}", .{ remote, case.commit }) });
        c.errors = 0;
        const checked = check(&c, "build.zig.zon", ".zig-cache/preflight-pins");
        if (case.held) try checked else try std.testing.expectError(error.UnheldPin, checked);
        try std.testing.expectEqual(@as(usize, if (case.held) 0 else 1), c.errors);
    }
}
