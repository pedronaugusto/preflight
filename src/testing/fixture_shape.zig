//! `<sample> <directory> <root>`: writes the sample as the integration tests' fixtures take it
//! at `directory`, before the suite: its files, without the benchmarks and without the FreeBSD
//! machine's tests (a test root of their own, and a host program), which only the sample's
//! FreeBSD run reads; a manifest naming preflight at `root` and its shakedown; and `zig-pkg`
//! linked to preflight's own. Each fixture copies its files from here (integration.zig's
//! `fixture`), so a warm run of this directory compiles what a fixture's build compiles: the
//! suite's ThreadSanitizer warm run builds it, where the TSan test compiled it again.
const std = @import("std");
const ensign = @import("ensign");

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

/// The sample's files a fixture takes.
pub const files = [_][]const u8{ "build.zig", "src/sample.zig", "src/testing/cases.zig", "src/testing/hardened.zig", "ci/layers.zig", "ci/preflight.json", "glint.json", "ci/consumer.zig", "LICENSE", "README.md", "CHANGELOG.md" };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const args = ensign.parseOrExit(Arguments, init);
    const cwd = std.Io.Dir.cwd();
    var sample = try cwd.openDir(io, args.sample, .{});
    defer sample.close(io);
    var dir = try cwd.createDirPathOpen(io, args.directory, .{});
    defer dir.close(io);
    for ([_][]const u8{ "src/testing", "ci" }) |path| try dir.createDirPath(io, path);
    for (files) |path| {
        const text = try sample.readFileAlloc(io, path, a, .limited(1 << 20));
        const shaped = if (std.mem.eql(u8, path, "build.zig")) try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, text, ".bench = sampleBench(target, optimize),", ""), "    const handshake = machineSide(b, step, target, optimize);\n", "    const handshake: ?Handshake = null;\n") else text;
        try dir.writeFile(io, .{ .sub_path = path, .data = shaped });
    }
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
    dir.symLink(io, packages, "zig-pkg", .{ .is_directory = true }) catch |err| switch (err) {
        error.PathAlreadyExists, error.AccessDenied, error.PermissionDenied => {},
        else => return err,
    };
    // Said in the run's log before any test, on every system: whether each fixture's build
    // reads preflight's packages through a link or copies them (1.1 GB a fixture), which the
    // cleanup test also says, where a shard's deadline may come first.
    const kind = if (dir.statFile(io, "zig-pkg", .{ .follow_symlinks = false })) |stat| stat.kind else |err| switch (err) {
        error.FileNotFound => .unknown,
        else => return err,
    };
    std.log.info("the fixtures' zig-pkg on {t}: {s}", .{ @import("builtin").target.os.tag, if (kind == .sym_link) "a link to preflight's packages" else "no link, which this system refused: each fixture's build copies preflight's packages" });
}

/// A fixture's manifest: the sample's package, preflight at `relative`, and its shakedown.
pub fn manifest(a: std.mem.Allocator, relative: []const u8, url: []const u8, hash: []const u8) ![]const u8 {
    return a.print(".{{ .name = .preflight_sample, .version = \"0.0.0\", .minimum_zig_version = \"0.17.0\", .fingerprint = 0x5460136369dcf618, .paths = .{{ \"build.zig\", \"build.zig.zon\", \"src\", \"LICENSE\", \"README.md\", \"CHANGELOG.md\" }}, .dependencies = .{{ .preflight = .{{ .path = \"{f}\" }}, .shakedown = .{{ .url = \"{f}\", .hash = \"{f}\", .lazy = true }} }} }}", .{ std.zig.fmtString(relative), std.zig.fmtString(url), std.zig.fmtString(hash) });
}
