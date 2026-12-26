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
//!
//! A release (`preflight pin --release`, the release tier's, on a commit that releases the
//! package: `release.isReleasing`) pins each package at a release: by a tag,
//! `git+<remote>?ref=<tag>#<commit>`, whose commit is the tag's. A commit no tag names
//! is no release of its package, and a release that pins one ships what its dependency never
//! released (relic 0.30.0's head pinned parallax and shakedown by bare commits, each with a
//! released tag to take). On any other commit the release tier names each such pin and passes: a
//! base built on a package's unreleased work is proved there before that package is released, and
//! its own release is judged when it comes. An archive's pin is judged by its hash, as every build judges it.
//!
//! A fetch is bounded (`Patience`) and tried again, naming the remote each time: an unbounded one
//! waited curl's 300 s on a connection that never came, then failed the job on its first try
//! (conduit's pinned job 155522968217, aegis's remote).
const std = @import("std");
const aegis = @import("aegis");
const gantry = @import("gantry");
const zon = @import("../zon.zig");
const src = @import("source.zig");
const release = @import("release.zig");
const seam = @import("input.zig");
const command = @import("command.zig");
const tries = @import("../held/tries.zig");

/// How each remote is fetched: git's bound on a transfer, the run's on a tree that makes no
/// progress (a connection that never completes, which git leaves to curl's 300 s), and the waits
/// between the tries.
pub const Patience = struct {
    /// A transfer under 1 KiB/s for this long ends (git's `http.lowSpeedLimit`/`lowSpeedTime`),
    /// a connection accepted and never answered among them.
    low_speed_seconds: u32 = 30,
    /// An attempt whose tree uses no CPU time for this long ends, where the run is bounded.
    stall: std.Io.Duration = command.net_stall,
    /// The wait before each try after one the network did not refuse.
    backoff: []const std.Io.Duration = &command.backoff,
};

/// A dependency the manifest pins by git commit (`git+<remote>[?ref=<ref>]#<commit>`), with the
/// ref it names, if any.
pub const Pin = struct { name: []const u8, remote: []const u8, commit: []const u8, ref: ?[]const u8 = null };

/// The git pins of the manifest's lists (gantry's `manifests.zon_lists`, the overrides among
/// them: a revision one names is built), read with Zig's parser: each entry whose
/// `url` is a git URL naming a full commit.
pub fn pins(a: std.mem.Allocator, text: []const u8) ![]const Pin {
    var found: std.ArrayList(Pin) = .empty;
    for (try gitDependencies(a, text)) |pin| if (isCommit(pin.commit)) try found.append(a, pin);
    return found.items;
}

/// Every git URL of the manifest's lists (gantry's `manifests.zon_lists`), its fragment in
/// `commit` whether or not it names one (`#main` names a branch).
fn gitDependencies(a: std.mem.Allocator, text: []const u8) ![]const Pin {
    var said: []const u8 = "";
    const manifest: zon.Manifest = try .init(a, text, &said);
    const tree = &manifest.tree;
    var found: std.ArrayList(Pin) = .empty;
    for (gantry.manifests.zon_lists) |list| {
        const packages = try tree.entries(try manifest.field(list) orelse continue) orelse continue;
        for (packages) |package| {
            const all = try tree.fields(package.value) orelse continue;
            const url = try tree.string(try tree.field(all, "url") orelse continue) orelse continue;
            if (parse(url)) |pin| try found.append(a, .{ .name = package.name, .remote = pin.remote, .commit = pin.commit, .ref = pin.ref });
        }
    }
    return found.items;
}

/// The remote, the `ref` query and the fragment of a git URL; null for any other URL (an
/// archive's) and a git URL with no fragment.
fn parse(url: []const u8) ?struct { remote: []const u8, commit: []const u8, ref: ?[]const u8 } {
    if (!std.mem.startsWith(u8, url, "git+")) return null;
    const hash = std.mem.findScalarLast(u8, url, '#') orelse return null;
    const end = std.mem.findScalar(u8, url[0..hash], '?') orelse hash;
    var ref: ?[]const u8 = null;
    if (end < hash) {
        var query = std.mem.splitScalar(u8, url[end + 1 .. hash], '&');
        while (query.next()) |pair| if (std.mem.startsWith(u8, pair, "ref=")) {
            ref = pair["ref=".len..];
        };
    }
    return .{ .remote = url["git+".len..end], .commit = url[hash + 1 ..], .ref = ref };
}

/// Whether a URL's fragment is a full commit, which alone a fetch can verify.
fn isCommit(fragment: []const u8) bool {
    if (fragment.len != 40) return false;
    for (fragment) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

/// Fails, by name, on each pin of the manifest at `manifest_path` that no branch or tag of its
/// remote holds; `work`, under the package's directory, is where each remote is fetched, removed
/// after.
/// The release tier's (`released`) also names each git pin that is not at a tag it names, and
/// fails on it where the commit releases the package (`Bar`).
pub fn check(c: *src.Context, manifest_path: []const u8, work: []const u8, released: bool) !void {
    return checkWith(c, manifest_path, work, released, .{});
}

/// What a pin at no release of its package is to the commit checked: `held`, not looked at;
/// `named`, said and passed, as the package is not released from this commit; `released`, refused.
const Bar = enum {
    held,
    named,
    released,

    fn say(bar: Bar, c: *src.Context, comptime fmt: []const u8, args: anytype) void {
        if (bar == .released) c.fail(fmt, args) else c.report(fmt ++ "\n", args);
    }

    /// The end of a check that found `unreleased` pins at no release.
    fn end(bar: Bar, c: *src.Context, unreleased: usize) error{UnreleasedPin}!void {
        if (unreleased == 0) return;
        if (bar == .released) return error.UnreleasedPin;
        c.report("pin: {d} at no release, which this commit may pin and the package's own release may not\n", .{unreleased});
    }
};

/// The bar of the package whose manifest is `text`.
fn barOf(c: *src.Context, text: []const u8, released: bool) !Bar {
    if (!released) return .held;
    var said: []const u8 = "";
    const manifest: zon.Manifest = try .init(c.a, text, &said);
    const version = try manifest.string("version") orelse return .released;
    return if (try release.isReleasing(c, version)) .released else .named;
}

/// `check`, each remote fetched with `patience`.
pub fn checkWith(c: *src.Context, manifest_path: []const u8, work: []const u8, released: bool, patience: Patience) !void {
    const text = try c.read(manifest_path);
    const bar = try barOf(c, text, released);
    var unreleased: usize = 0;
    if (bar != .held) for (try gitDependencies(c.a, text)) |pin| {
        if (isCommit(pin.commit)) continue;
        bar.say(c, "pin: {s} pins {s} at {s}, no commit: a release pins each package at a tag and its commit, `git+{s}?ref=<tag>#<commit>`", .{ pin.name, pin.remote, pin.commit, pin.remote });
        unreleased += 1;
    };
    const found = try pins(c.a, text);
    if (found.len == 0) return bar.end(c, unreleased);
    const dir = c.directory();
    try dir.createDirPath(c.io, work);
    defer dir.deleteTree(c.io, work) catch |err| c.report("pin: {s} is left in the package ({t})\n", .{ work, err });
    var fetched: std.array_hash_map.String([]const u8) = .empty;
    var unheld: usize = 0;
    for (found) |pin| {
        const entry = try fetched.getOrPut(c.a, pin.remote);
        if (!entry.found_existing) {
            const bare = try std.Io.Dir.path.join(c.a, &.{ work, try c.a.print("{d}.git", .{fetched.count() - 1}) });
            if (!try clone(c, pin, bare, patience)) return error.UnheldPin;
            entry.value_ptr.* = bare;
        }
        const bare = entry.value_ptr.*;
        const present = try git(c, &.{ "-C", bare, "cat-file", "-e", pin.commit });
        // 1 is its word for an object the repository has not; any other failure is git's own.
        if (!present.ok and present.code != 1) return unread(c, pin, present);
        const holding = if (present.ok) try git(c, &.{ "-C", bare, "for-each-ref", "--count=1", "--format=%(refname)", "--contains", pin.commit, "refs/heads", "refs/tags" }) else present;
        if (present.ok and !holding.ok) return unread(c, pin, holding);
        if (holding.out.len == 0) {
            c.fail("pin: {s} pins {s}, which no branch or tag of {s} holds; a host may collect such a commit at any time, so push a branch that holds it", .{ pin.name, pin.commit, pin.remote });
            unheld += 1;
            continue;
        }
        if (bar != .held and !try atTag(c, bar, pin, bare)) unreleased += 1;
    }
    if (unheld != 0) return error.UnheldPin;
    try bar.end(c, unreleased);
    c.report("pin: {d} git pins of {s}, each held by a branch or tag of its remote{s} ({d} fetched)\n", .{ found.len, manifest_path, if (bar != .held and unreleased == 0) " and at the tag it names" else "", fetched.count() });
}

/// Whether `pin` names a tag of its remote (`?ref=<tag>`), fetched into `bare`, whose commit is
/// the pin's; says so by name otherwise, naming a tag at the pinned commit where there is one.
fn atTag(c: *src.Context, bar: Bar, pin: Pin, bare: []const u8) !bool {
    const ref = pin.ref orelse {
        const tags = try git(c, &.{ "-C", bare, "tag", "--points-at", pin.commit });
        if (!tags.ok) return unread(c, pin, tags);
        const first = std.mem.sliceTo(tags.out, '\n');
        if (first.len != 0) {
            bar.say(c, "pin: {s} pins {s} by commit alone; a release pins each package at a tag: {s} is at it, `git+{s}?ref={s}#{s}`", .{ pin.name, pin.commit, first, pin.remote, first, pin.commit });
        } else {
            bar.say(c, "pin: {s} pins {s} by commit alone, which no tag of {s} is at; a release pins each package at a released tag", .{ pin.name, pin.commit, pin.remote });
        }
        return false;
    };
    const tagged = try git(c, &.{ "-C", bare, "rev-parse", "--verify", "--quiet", try c.a.print("refs/tags/{s}^{{commit}}", .{ref}) });
    if (!tagged.ok and tagged.code != 1) return unread(c, pin, tagged);
    if (!tagged.ok) {
        bar.say(c, "pin: {s} pins {s} at {s}, which is no tag of {s}; a release pins each package at a released tag", .{ pin.name, pin.commit, ref, pin.remote });
        return false;
    }
    if (std.mem.eql(u8, tagged.out, pin.commit)) return true;
    bar.say(c, "pin: {s} pins {s} at tag {s}, which is at {s}: the pinned commit is not the release's", .{ pin.name, pin.commit, ref, tagged.out });
    return false;
}

/// `pin.remote`'s branches and tags fetched into `bare`, each try bounded by `patience`; false,
/// failed by name, once every try has failed. git's own words are the job's, above.
fn clone(c: *src.Context, pin: Pin, bare: []const u8, patience: Patience) !bool {
    const speed = try c.a.print("http.lowSpeedTime={d}", .{patience.low_speed_seconds});
    const argv: []const []const u8 = &.{ "git", "-c", "http.lowSpeedLimit=1024", "-c", speed, "clone", "--quiet", "--bare", "--filter=tree:0", "--no-local", pin.remote, bare };
    var waits: tries.Tries = .init(c.io, patience.backoff, try command.refusalsWithin(c.*));
    while (true) {
        // git refuses to clone into what an ended try left.
        try c.directory().deleteTree(c.io, bare);
        var said: []const u8 = "";
        if (try c.runChild(.{ .name = "pin", .argv = argv, .cwd = c.childCwd(), .environ_map = c.environ_map, .limit = patience.stall, .said = &said })) return true;
        const failure = tries.read(said);
        const wait = waits.next(failure) orelse {
            c.fail("pin: {s}: fetching {s}'s branches and tags failed {d} times (git's words above)", .{ pin.name, pin.remote, waits.failed() });
            return false;
        };
        c.report("pin: {s}: fetching {s} {s}; try {d} in {f}\n", .{ pin.name, pin.remote, if (failure == .refused) "was refused" else "failed, or stalled or slowed past its bound", waits.failed() + 1, wait });
        try std.Io.sleep(c.io, wait, .awake);
    }
}

/// Fails the pin on what git said of its remote's fetched branches and tags: what holds the
/// commit is not known, and nothing is said of the pin.
fn unread(c: *src.Context, pin: Pin, ran: Ran) error{GitFailed} {
    c.fail("pin: {s}: reading {s}'s branches and tags failed: {s}", .{ pin.name, pin.remote, if (ran.err.len != 0) ran.err else "git ended with no word" });
    return error.GitFailed;
}

/// How a git command ended: whether well, its exit code where it exited, and what it wrote.
const Ran = struct { ok: bool, code: ?u32, out: []const u8, err: []const u8 };

/// git, which looks for a commit in what `clone` fetched alone: told so in its environment, which
/// a git that has no such setting (before 2.45) leaves unread and fetches the commit by its name,
/// so a commit it has then is still held by no branch or tag.
fn git(c: *src.Context, args: []const []const u8) !Ran {
    const argv = try std.mem.concat(c.a, []const u8, &.{ &.{"git"}, args });
    var environ: ?std.process.Environ.Map = null;
    if (c.environ_map) |given| {
        environ = try given.clone(c.a);
        try environ.?.put("GIT_NO_LAZY_FETCH", "1");
    }
    const result = try seam.run(c.a, c.io, .{ .argv = argv, .cwd = c.childCwd(), .environ_map = if (environ) |*own| own else null }, .line);
    return .{ .ok = result.term == .exited and result.term.exited == 0, .code = if (result.term == .exited) result.term.exited else null, .out = std.mem.trim(u8, result.stdout, " \t\r\n"), .err = std.mem.trim(u8, result.stderr, " \t\r\n") };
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
        \\        .shakedown = .{ .url = "git+https://github.com/o/shakedown#163fb149437a6503855e782e047888e4e08ad7d2", .hash = "h" },
        \\    },
        \\    .tools = .{
        \\        .preflight = .{ .url = "git+https://github.com/o/preflight#5c92696b4502200896531a098465ac54beb31015", .hash = "h" },
        \\    },
        \\    .overrides = .{
        \\        .aegis = .{ .url = "git+https://github.com/o/aegis#924b6b5cab6dbb19d9431c65ee3f41fbaa74d9af", .hash = "h" },
        \\    },
        \\}
    );
    try std.testing.expectEqual(@as(usize, 5), found.len);
    try std.testing.expectEqualStrings("strand", found[0].name);
    try std.testing.expectEqualStrings("https://github.com/o/strand", found[0].remote);
    try std.testing.expectEqualStrings("two-words", found[1].name);
    try std.testing.expectEqualStrings("https://github.com/o/two", found[1].remote);
    try std.testing.expectEqualStrings("0db3ec9e655576bb046cf21d2be41d67afb04452", found[1].commit);
    try std.testing.expectEqualStrings("shakedown", found[2].name);
    try std.testing.expectEqualStrings("preflight", found[3].name);
    try std.testing.expectEqualStrings("aegis", found[4].name);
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
        const checked = check(&c, "build.zig.zon", ".zig-cache/preflight-pins", false);
        if (case.held) try checked else try std.testing.expectError(error.UnheldPin, checked);
        try std.testing.expectEqual(@as(usize, if (case.held) 0 else 1), c.errors);
    }
}

test "a pin is judged by a git that lacks the newer options, and git's own failure is told as that, not as a pin nobody holds" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const u8{ "remote", "package", "bin" }) |path| try tmp.dir.createDirPath(io, path);
    var environ = try std.testing.environ.createMap(a);
    const path = environ.get("PATH") orelse return error.SkipZigTest;
    // The machine's git, but for the options of its command itself: git 2.43 refuses
    // `--no-lazy-fetch` so. Where `broken` is there, it reads no ref.
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/git", .flags = .{ .permissions = .fromMode(0o755) }, .data = try a.print(
        \\#!/bin/sh
        \\for arg in "$@"; do
        \\    case "$arg" in
        \\        --no-lazy-fetch) echo "unknown option: $arg" >&2; exit 129 ;;
        \\        for-each-ref) if [ -e '{s}/broken' ]; then echo "fatal: the refs are damaged" >&2; exit 128; fi ;;
        \\    esac
        \\done
        \\PATH='{s}'
        \\exec git "$@"
        \\
    , .{ top, path }) });
    try environ.put("PATH", try a.print("{s}/bin:{s}", .{ top, path }));
    var said: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(try tmp.dir.openDir(io, "remote", .{})), .environ_map = &environ, .held = &said };
    const identity: []const []const u8 = &.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false" };
    for ([_][]const []const u8{ &.{"init"}, &.{ "commit", "--allow-empty", "-m", "kept" } }) |args| {
        const ran = try git(&c, try std.mem.concat(a, []const u8, &.{ identity, args }));
        if (!ran.ok) std.debug.print("{s}\n", .{ran.err});
        try std.testing.expect(ran.ok);
    }
    const kept = (try git(&c, &.{ "rev-parse", "main" })).out;
    c.dir = .of(try tmp.dir.openDir(io, "package", .{}));
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = try a.print(".{{ .name = .sample, .dependencies = .{{ .fixture = .{{ .url = \"git+file://{s}/remote#{s}\", .hash = \"h\" }} }} }}", .{ top, kept }) });
    try check(&c, "build.zig.zon", ".zig-cache/preflight-pins", false);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try tmp.dir.writeFile(io, .{ .sub_path = "broken", .data = "" });
    try std.testing.expectError(error.GitFailed, check(&c, "build.zig.zon", ".zig-cache/preflight-pins", false));
    try std.testing.expect(std.mem.find(u8, said.written(), "branches and tags failed: fatal: the refs are damaged") != null);
    try std.testing.expect(std.mem.find(u8, said.written(), "which no branch or tag of") == null);
}

test "a release pins each package at a tag whose commit is the pin's, naming each pin that is not; outside a release a held commit passes" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    // The remote: v1.0.0 tagged (annotated) at `released`, and `later` on main past it, no tag's.
    try tmp.dir.createDirPath(io, "remote");
    try tmp.dir.createDirPath(io, "package");
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(try tmp.dir.openDir(io, "remote", .{})) };
    const identity: []const []const u8 = &.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false" };
    for ([_][]const []const u8{ &.{"init"}, &.{ "commit", "--allow-empty", "-m", "released" }, &.{ "tag", "-a", "v1.0.0", "-m", "v1.0.0" }, &.{ "commit", "--allow-empty", "-m", "later" } }) |args| {
        const ran = try git(&c, try std.mem.concat(a, []const u8, &.{ identity, args }));
        if (!ran.ok) std.debug.print("{s}\n", .{ran.err});
        try std.testing.expect(ran.ok);
    }
    const released = (try git(&c, &.{ "rev-parse", "v1.0.0^{commit}" })).out;
    const later = (try git(&c, &.{ "rev-parse", "main" })).out;
    c.dir = .of(try tmp.dir.openDir(io, "package", .{}));
    const remote = try a.print("file://{s}/remote", .{top});
    const Case = struct { url: []const u8, release: bool, says: ?[]const u8 };
    var said: std.Io.Writer.Allocating = .init(a);
    c.held = &said;
    for ([_]Case{
        // At the tag, its commit the tag's: a release's pin.
        .{ .url = try a.print("git+{s}?ref=v1.0.0#{s}", .{ remote, released }), .release = true, .says = null },
        // A bare commit, even one a tag is at: named, with the tag to take.
        .{ .url = try a.print("git+{s}#{s}", .{ remote, released }), .release = true, .says = "by commit alone" },
        // A commit past every tag (relic 0.30.0's parallax pin).
        .{ .url = try a.print("git+{s}#{s}", .{ remote, later }), .release = true, .says = "which no tag of" },
        // A branch named as the ref, and a tag that is not at the pinned commit.
        .{ .url = try a.print("git+{s}?ref=main#{s}", .{ remote, later }), .release = true, .says = "at main, which is no tag of" },
        .{ .url = try a.print("git+{s}?ref=v1.0.0#{s}", .{ remote, later }), .release = true, .says = "at tag v1.0.0, which is at" },
        // A branch as the fragment: no commit at all.
        .{ .url = try a.print("git+{s}#main", .{remote}), .release = true, .says = "at main, no commit" },
        // Outside a release, a commit a branch holds passes, tagged or not.
        .{ .url = try a.print("git+{s}#{s}", .{ remote, later }), .release = false, .says = null },
    }) |case| {
        said.clearRetainingCapacity();
        // An archive is judged by its hash, release or not.
        try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = try a.print(".{{ .name = .sample, .dependencies = .{{ .archive = .{{ .url = \"https://example.com/a.tar.gz\", .hash = \"h\" }} }}, .dev_dependencies = .{{ .fixture = .{{ .url = \"{s}\", .hash = \"h\" }} }} }}", .{case.url}) });
        c.errors = 0;
        const checked = check(&c, "build.zig.zon", ".zig-cache/preflight-pins", case.release);
        if (case.says == null) {
            try checked;
            try std.testing.expectEqual(@as(usize, 0), c.errors);
        } else {
            try std.testing.expectError(error.UnreleasedPin, checked);
            try std.testing.expectEqual(@as(usize, 1), c.errors);
            try std.testing.expect(std.mem.find(u8, said.written(), case.says.?) != null);
        }
    }
    // A tool is released as any other pin is.
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = try a.print(".{{ .name = .sample, .tools = .{{ .fixture = .{{ .url = \"git+{s}#{s}\", .hash = \"h\" }} }} }}", .{ remote, later }) });
    said.clearRetainingCapacity();
    c.errors = 0;
    try std.testing.expectError(error.UnreleasedPin, check(&c, "build.zig.zon", ".zig-cache/preflight-pins", true));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    // The bare pin at a tagged commit names the tag to pin it by.
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = try a.print(".{{ .name = .sample, .dependencies = .{{ .fixture = .{{ .url = \"git+{s}#{s}\", .hash = \"h\" }} }} }}", .{ remote, released }) });
    said.clearRetainingCapacity();
    c.errors = 0;
    try std.testing.expectError(error.UnreleasedPin, check(&c, "build.zig.zon", ".zig-cache/preflight-pins", true));
    try std.testing.expect(std.mem.find(u8, said.written(), try a.print("v1.0.0 is at it, `git+{s}?ref=v1.0.0#{s}`", .{ remote, released })) != null);
}

test "the release tier refuses a pin at no release on a commit that releases the package, names it on any other, and refuses one nobody holds on both" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const identity: []const []const u8 = &.{ "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false" };
    for ([_][]const u8{ "remote", "package" }) |name| try tmp.dir.createDirPath(io, name);
    var said: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(try tmp.dir.openDir(io, "remote", .{})), .held = &said };
    for ([_][]const []const u8{ &.{"init"}, &.{ "commit", "--allow-empty", "-m", "unreleased" } }) |args| try std.testing.expect((try git(&c, try std.mem.concat(a, []const u8, &.{ identity, args }))).ok);
    const commit = (try git(&c, &.{ "rev-parse", "HEAD" })).out;
    c.dir = .of(try tmp.dir.openDir(io, "package", .{}));
    for ([_][]const []const u8{ &.{"init"}, &.{ "commit", "--allow-empty", "-m", "first" } }) |args| try std.testing.expect((try git(&c, try std.mem.concat(a, []const u8, &.{ identity, args }))).ok);
    const release_1 = "## [0.1.0] - 2026-01-01\n\n### Added\n\n- First.\n";
    const release_2 = "## [0.2.0] - 2026-02-01\n\n### Added\n\n- Second.\n\n" ++ release_1;
    const Case = struct { version: []const u8, changelog: []const u8, tag: enum { none, before, here } = .none, refused: bool };
    for ([_]Case{
        // The commit that releases 0.2.0, and the same once its tag is made.
        .{ .version = "0.2.0", .changelog = "\n" ++ release_2, .refused = true },
        .{ .version = "0.2.0", .changelog = "\n" ++ release_2, .tag = .here, .refused = true },
        // Work since: with an entry, and with none, past the tag.
        .{ .version = "0.2.0", .changelog = "\n### Fixed\n\n- A fault.\n\n" ++ release_2, .refused = false },
        .{ .version = "0.2.0", .changelog = "\n" ++ release_2, .tag = .before, .refused = false },
        // Before the first release, and a version no release has yet.
        .{ .version = "0.1.0", .changelog = "", .refused = false },
        .{ .version = "0.2.0", .changelog = "\n" ++ release_1, .refused = false },
    }) |case| {
        errdefer std.debug.print("{s}, tag {t}, changelog:\n{s}\nsaid:\n{s}\n", .{ case.version, case.tag, case.changelog, said.written() });
        try tmp.dir.writeFile(io, .{ .sub_path = "package/CHANGELOG.md", .data = try a.print("# Changelog\n\n## [Unreleased]\n{s}", .{case.changelog}) });
        if (case.tag != .none) try std.testing.expect((try git(&c, try std.mem.concat(a, []const u8, &.{ identity, &.{ "tag", "-f", "v0.2.0", "HEAD" } }))).ok);
        if (case.tag == .before) try std.testing.expect((try git(&c, try std.mem.concat(a, []const u8, &.{ identity, &.{ "commit", "--allow-empty", "-m", "since" } }))).ok);
        defer if (case.tag != .none) std.debug.assert((git(&c, &.{ "tag", "-d", "v0.2.0" }) catch unreachable).ok);
        for ([_]struct { commit: []const u8, held: bool }{ .{ .commit = commit, .held = true }, .{ .commit = "0123456789abcdef0123456789abcdef01234567", .held = false } }) |pinned| {
            try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = try a.print(".{{ .name = .sample, .version = \"{s}\", .dependencies = .{{ .fixture = .{{ .url = \"git+file://{s}/remote#{s}\", .hash = \"h\" }} }} }}", .{ case.version, top, pinned.commit }) });
            said.clearRetainingCapacity();
            c.errors = 0;
            const checked = check(&c, "build.zig.zon", ".zig-cache/preflight-pins", true);
            if (!pinned.held) {
                try std.testing.expectError(error.UnheldPin, checked);
                continue;
            }
            if (case.refused) try std.testing.expectError(error.UnreleasedPin, checked) else try checked;
            try std.testing.expectEqual(@as(usize, @intFromBool(case.refused)), c.errors);
            // Named on both.
            try std.testing.expect(std.mem.find(u8, said.written(), "pin: fixture pins") != null);
        }
    }
}

test "a remote that accepts and never answers fails its pin by name in seconds: each try bounded, each retry naming the remote" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // conduit's pinned job 155522968217: aegis's remote never answered, and the unbounded clone
    // waited curl's 300 s, then failed the job on its first try.
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var silent: Silent = .{ .server = .init(try address.listen(io, .{})) };
    defer silent.server.deinit(io);
    var group: std.Io.Group = .init;
    try group.concurrent(io, Silent.hold, .{ &silent, io });
    // The test's own deadline: unbounded, a try waits on the remote for ever.
    try group.concurrent(io, Silent.cut, .{ &silent, io, .fromSeconds(12) });
    defer {
        group.cancel(io);
        silent.closeHeld(io);
    }
    const remote = try a.print("http://127.0.0.1:{d}/aegis", .{silent.server.borrow().socket.address.getPort()});
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try a.print(".{{ .name = .sample, .dependencies = .{{ .aegis = .{{ .url = \"git+{s}#0123456789abcdef0123456789abcdef01234567\", .hash = \"h\" }} }} }}\n", .{remote}) });
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(tmp.dir), .held = &held };
    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    const patience: Patience = .{ .low_speed_seconds = 1, .stall = .fromSeconds(5), .backoff = &.{.fromMilliseconds(50)} };
    try std.testing.expectError(error.UnheldPin, checkWith(&c, "build.zig.zon", ".zig-cache/preflight-pins", false, patience));
    const took = started.durationTo(.now(io, .awake)).raw;
    const said = held.written();
    errdefer std.debug.print("took {d} ms:\n{s}\n", .{ @divTrunc(took.nanoseconds, std.time.ns_per_ms), said });
    try std.testing.expect(took.nanoseconds < 10 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    // Both tries reached the remote: a dead answer, not a refused connection, ended each.
    try std.testing.expectEqual(@as(usize, 2), silent.accepted.load(.acquire).raw());
    try std.testing.expect(std.mem.find(u8, said, try a.print("pin: aegis: fetching {s} failed, or stalled or slowed past its bound; try 2 in 50ms\n", .{remote})) != null);
    try std.testing.expect(std.mem.find(u8, said, try a.print("pin: aegis: fetching {s}'s branches and tags failed 2 times", .{remote})) != null);
}

/// A server that accepts each connection and never answers it, holding it open until the test's
/// own deadline (`cut`), past which it closes each one it holds: code with no bound of its own
/// then fails the test, by its time, rather than hanging it.
pub const Silent = struct {
    server: aegis.own.Server,
    held: [8]aegis.own.Stream = undefined,
    accepted: aegis.Atomic(Connections) = .init(.fromRaw(0)),
    closed: usize = 0,

    /// The connections the server took, and the index of the next.
    pub const Connections = aegis.units.Count(enum { connections }, usize);

    pub fn hold(s: *Silent, io: std.Io) std.Io.Cancelable!void {
        // The one writer of `accepted`: it counts here, and says each count once its stream is held.
        for (&s.held, 1..) |*slot, count| {
            slot.* = .init(s.server.borrowMut().accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                // Nothing more to hold: the test reads how many it took.
                else => return,
            });
            s.accepted.store(.fromRaw(count), .release);
        }
    }

    /// Past `deadline`, closes every connection held, and each one after as it comes.
    pub fn cut(s: *Silent, io: std.Io, deadline: std.Io.Duration) std.Io.Cancelable!void {
        try std.Io.sleep(io, deadline, .awake);
        while (true) {
            s.closeHeld(io);
            try std.Io.sleep(io, aegis.units.Duration(.millisecond, u32).literal("100ms").toIoDuration(), .awake);
        }
    }

    /// Closes what is held and not yet closed: the cutter's, and the test's once both are canceled.
    pub fn closeHeld(s: *Silent, io: std.Io) void {
        const accepted = s.accepted.load(.acquire).raw();
        for (s.held[s.closed..accepted]) |*stream| stream.deinit(io);
        s.closed = accepted;
    }
};
