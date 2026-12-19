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
//! A fetch is bounded (`Patience`) and tried again, naming the remote each time: an unbounded one
//! waited curl's 300 s on a connection that never came, then failed the job on its first try
//! (conduit's pinned job 155522968217, aegis's remote).
const std = @import("std");
const aegis = @import("aegis");
const src = @import("source.zig");
const seam = @import("input.zig");
const command = @import("command.zig");

/// How each remote is fetched: git's bound on a transfer, the run's on a tree that makes no
/// progress (a connection that never completes, which git leaves to curl's 300 s), and the waits
/// between the tries.
pub const Patience = struct {
    /// A transfer under 1 KiB/s for this long ends (git's `http.lowSpeedLimit`/`lowSpeedTime`),
    /// a connection accepted and never answered among them.
    low_speed_seconds: u32 = 30,
    /// An attempt whose tree uses no CPU time for this long ends, where the run is bounded.
    stall: std.Io.Duration = command.net_stall,
    /// The wait before each try after the first.
    backoff: []const std.Io.Duration = &command.backoff,
};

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
    return checkWith(c, manifest_path, work, .{});
}

/// `check`, each remote fetched with `patience`.
pub fn checkWith(c: *src.Context, manifest_path: []const u8, work: []const u8, patience: Patience) !void {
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
            if (!try clone(c, pin, bare, patience)) return error.UnheldPin;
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

/// `pin.remote`'s branches and tags fetched into `bare`, each try bounded by `patience`; false,
/// failed by name, once every try has failed. git's own words are the job's, above.
fn clone(c: *src.Context, pin: Pin, bare: []const u8, patience: Patience) !bool {
    const speed = try c.a.print("http.lowSpeedTime={d}", .{patience.low_speed_seconds});
    const argv: []const []const u8 = &.{ "git", "-c", "http.lowSpeedLimit=1024", "-c", speed, "clone", "--quiet", "--bare", "--filter=tree:0", "--no-local", pin.remote, bare };
    const tries = patience.backoff.len + 1;
    for (0..tries) |attempt| {
        // git refuses to clone into what an ended try left.
        try c.directory().deleteTree(c.io, bare);
        command.within(c.*, "pin", argv, patience.stall) catch |err| {
            if (attempt + 1 == tries) {
                c.fail("pin: {s}: fetching {s}'s branches and tags failed {d} times ({t}; git's words above)", .{ pin.name, pin.remote, tries, err });
                return false;
            }
            c.report("pin: {s}: fetching {s} failed, or stalled or slowed past its bound; retry {d}/{d}\n", .{ pin.name, pin.remote, attempt + 2, tries });
            try std.Io.sleep(c.io, patience.backoff[attempt], .awake);
            continue;
        };
        return true;
    }
    unreachable;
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
    try std.testing.expectError(error.UnheldPin, checkWith(&c, "build.zig.zon", ".zig-cache/preflight-pins", patience));
    const took = started.durationTo(.now(io, .awake)).raw;
    const said = held.written();
    errdefer std.debug.print("took {d} ms:\n{s}\n", .{ @divTrunc(took.nanoseconds, std.time.ns_per_ms), said });
    try std.testing.expect(took.nanoseconds < 10 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    // Both tries reached the remote: a dead answer, not a refused connection, ended each.
    try std.testing.expectEqual(@as(usize, 2), silent.accepted.load(.acquire).raw());
    try std.testing.expect(std.mem.find(u8, said, try a.print("pin: aegis: fetching {s} failed, or stalled or slowed past its bound; retry 2/2\n", .{remote})) != null);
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
