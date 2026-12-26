//! `<sample> <directory> <root>`: writes the sample as the integration tests' fixtures take it
//! at `directory`, before the suite: its files (`copy`), without the benchmarks and without the
//! FreeBSD machine's tests, which only the sample's FreeBSD run reads; a consumer that names
//! nothing of it; a manifest naming preflight at `root` and its shakedown; and `zig-pkg`
//! linked to preflight's own. Each fixture copies its files from here (integration.zig's
//! `fixture`), so a warm run of this directory compiles what a fixture's build compiles: the
//! suite's ThreadSanitizer warm run builds it, where the TSan test compiled it again.
const std = @import("std");
const ensign = @import("ensign");
const linked_cache = @import("linked_cache.zig");

const Arguments = struct {
    sample: []const u8,
    directory: []const u8,
    root: []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .name = "preflight-fixture-shape",
        .about = "Write the sample as every fixture takes it",
        .options = .{ .sample = .{ .positional = true, .hint = .directory }, .directory = .{ .positional = true, .hint = .directory }, .root = .{ .positional = true, .hint = .directory } },
    };
};

/// The sample's files no fixture takes: the FreeBSD machine's tests, a test root of their own, and
/// their host's program; and what the sample's own hosted jobs run, which a fixture says itself.
const left_out = [_][]const u8{ "src/testing/machine.zig", "ci/machine.zig", "ci/workflow.json", "ci/preflight.lock.json" };

/// Copies a fixture's files from `from`, the sample or the sample as shaped, to `to`: those at its
/// root, and `src` and `ci` whole but for `left_out`, so a file the sample gains is every
/// fixture's.
pub fn copy(io: std.Io, a: std.mem.Allocator, from: std.Io.Dir, to: std.Io.Dir) !void {
    var beside = from.iterate();
    while (try beside.next(io)) |entry| if (entry.kind == .file) try from.copyFile(entry.name, to, entry.name, io, .{});
    for ([_][]const u8{ "src", "ci" }) |directory| {
        var held = try from.openDir(io, directory, .{ .iterate = true });
        defer held.close(io);
        var walker = try held.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| if (entry.kind == .file) {
            const path = try std.Io.Dir.path.join(a, &.{ directory, entry.path });
            defer a.free(path);
            std.mem.replaceScalar(u8, path, '\\', '/');
            for (left_out) |left| {
                if (std.mem.eql(u8, path, left)) break;
            } else {
                if (std.Io.Dir.path.dirname(path)) |parent| try to.createDirPath(io, parent);
                try from.copyFile(path, to, path, io, .{});
            }
        };
    }
}

/// What `path` itself is, a link not followed; `unknown` where nothing is.
fn kindOf(io: std.Io, dir: std.Io.Dir, path: []const u8) !std.Io.File.Kind {
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .unknown,
        else => return err,
    };
    return stat.kind;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const args = ensign.parseOrExit(Arguments, init);
    const cwd = std.Io.Dir.cwd();
    var sample = try cwd.openDir(io, args.sample, .{ .iterate = true });
    defer sample.close(io);
    var dir = try cwd.createDirPathOpen(io, args.directory, .{});
    defer dir.close(io);
    // What an earlier run shaped goes: a file the sample dropped is no fixture's.
    for ([_][]const u8{ "src", "ci" }) |path| try dir.deleteTree(io, path);
    try copy(io, a, sample, dir);
    const text = try sample.readFileAlloc(io, "build.zig", a, .limited(1 << 20));
    try dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, text, ".bench = sampleBench(target, optimize),", ""), "    const handshake = machineSide(b, step, target, optimize);\n", "    const handshake: ?Handshake = null;\n") });
    // The sample's own consumer calls `sum`, which a fixture whose test writes the sample's source
    // anew need not have: a fixture's names nothing of it.
    try dir.writeFile(io, .{ .sub_path = "ci/consumer.zig", .data = "const sample = @import(\"preflight_sample\");\npub fn main() void {\n    _ = sample;\n}\n" });
    const root = try cwd.realPathFileAlloc(io, args.root, a);
    const at = try dir.realPathFileAlloc(io, ".", a);
    const relative = try std.Io.Dir.path.relativeAlloc(a, root, null, at, root);
    // The benchmarks take the package's own shakedown: preflight's pin, read from its manifest.
    const Pin = struct { url: []const u8, hash: []const u8 };
    const Manifest = struct { dev_dependencies: struct { shakedown: Pin } };
    const source = try cwd.readFileAllocOptions(io, try std.Io.Dir.path.join(a, &.{ root, "build.zig.zon" }), a, .limited(1 << 20), .of(u8), 0);
    var diagnostics: std.zon.parse.Diagnostics = .{ .errors = &.{} };
    const shakedown = (try std.zon.parse.fromSlice(Manifest, .{ .gpa = a, .arena = a, .source = source, .diagnostics = &diagnostics, .ignore_unknown_fields = true })).dev_dependencies.shakedown;
    try dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try manifest(a, relative, shakedown.url, shakedown.hash) });
    // Linked to preflight's packages, as a fixture's are (integration.zig's `linkPackages`).
    const packages = try std.Io.Dir.path.join(a, &.{ root, "zig-pkg" });
    try cwd.createDirPath(io, packages);
    // An earlier run's link goes first: it leads elsewhere once the tree is moved, and Windows,
    // which makes a link by opening its name, would follow it. A directory there is the copy of a
    // system without links, and stays.
    if (try kindOf(io, dir, "zig-pkg") == .sym_link) try linked_cache.unlink(io, dir, "zig-pkg");
    dir.symLink(io, packages, "zig-pkg", .{ .is_directory = true }) catch |err| switch (err) {
        error.PathAlreadyExists, error.AccessDenied, error.PermissionDenied => {},
        else => return err,
    };
    // Said in the run's log before any test, on every system: whether each fixture's build
    // reads preflight's packages through a link or copies them (1.1 GB a fixture), which the
    // cleanup test also says, where a shard's deadline may come first.
    std.log.info("the fixtures' zig-pkg on {t}: {s}", .{ @import("builtin").target.os.tag, if (try kindOf(io, dir, "zig-pkg") == .sym_link) "a link to preflight's packages" else "no link, which this system refused: each fixture's build copies preflight's packages" });
}

/// A fixture's manifest: the sample's package, preflight at `relative`, and its shakedown.
pub fn manifest(a: std.mem.Allocator, relative: []const u8, url: []const u8, hash: []const u8) ![]const u8 {
    return a.print(".{{ .name = .preflight_sample, .version = \"0.0.0\", .minimum_zig_version = \"0.17.0\", .fingerprint = 0x5460136369dcf618, .paths = .{{ \"build.zig\", \"build.zig.zon\", \"src\", \"LICENSE\", \"README.md\", \"CHANGELOG.md\" }}, .dependencies = .{{ .preflight = .{{ .path = \"{f}\" }}, .shakedown = .{{ .url = \"{f}\", .hash = \"{f}\", .lazy = true }} }} }}", .{ std.zig.fmtString(relative), std.zig.fmtString(url), std.zig.fmtString(hash) });
}
