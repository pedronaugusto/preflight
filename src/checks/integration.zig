const std = @import("std");
const aegis = @import("aegis");
const builtin = @import("builtin");
const root = @import("test_options").root;
/// The Zig the build runs, which these tests run too: a machine need have none on its path.
const zig_exe = @import("test_options").zig;
/// The preflight the hosted job built of this commit (`-Dci-checks`), where the run holds it.
const held_checks = @import("test_options").checks;
const command = @import("command.zig");
const glint_check = @import("glint.zig");
const campaign = @import("campaign.zig");
const coverage = @import("coverage.zig");
const src = @import("source.zig");
const seam = @import("input.zig");
const dealt = @import("../dealt.zig");
const times = @import("times.zig");
const strand = @import("strand");
const hold = @import("hold");
const linked_cache = @import("../testing/linked_cache.zig");
const PackageServer = @import("../testing/package_server.zig").PackageServer;
const offline = @import("../testing/offline.zig");
const fixture_shape = @import("../testing/fixture_shape.zig");
const paths = @import("paths.zig");
const test_order = @import("preflight_order");

fn fixture(a: std.mem.Allocator, dir: std.Io.Dir) !void {
    const io = std.testing.io;
    // The sample as the suite's warm run shaped it (src/testing/fixture_shape.zig): without the
    // benchmarks and the FreeBSD machine's tests, and built there by a warm run, so a fixture's
    // build finds what it compiles compiled.
    var shaped = try std.Io.Dir.cwd().openDir(io, @import("test_options").fixture_shape, .{ .iterate = true });
    defer shaped.close(io);
    try fixture_shape.copy(io, a, shaped, dir);
    const fixture_root = try dir.realPathFileAlloc(io, ".", a);
    defer a.free(fixture_root);
    // `root` is the build's path to preflight, relative to where the tests run.
    const package_root = try std.Io.Dir.cwd().realPathFileAlloc(io, root, a);
    defer a.free(package_root);
    const relative = try std.Io.Dir.path.relativeAlloc(a, package_root, null, fixture_root, package_root);
    defer a.free(relative);
    // The benchmarks take the package's own shakedown: preflight's pin, read from its manifest, so it never drifts.
    const shakedown = try shakedownPin(a);
    const manifest = try fixture_shape.manifest(a, relative, shakedown.url, shakedown.hash);
    defer a.free(manifest);
    try dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = manifest });
    try linkPackages(a, dir, package_root);
}

/// Writes `lines` at the end of the fixture's `build`, after its `addCi`: what reads or joins the
/// steps preflight made. A program of the package belongs before that call.
fn afterGate(a: std.mem.Allocator, dir: std.Io.Dir, lines: []const u8) !void {
    const build = try seam.packageFile(std.testing.io, dir, "build.zig", a);
    const call = std.mem.find(u8, build, "preflight.addCi(") orelse return error.TestExpectedGate;
    const end = (std.mem.findPos(u8, build, call, "\n}\n") orelse return error.TestExpectedGate) + 1;
    try dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data = try std.mem.concat(a, u8, &.{ build[0..end], lines, build[end..] }) });
}

/// Links the fixture's `zig-pkg` to preflight's own. Zig copies every package a build uses into
/// its package's `zig-pkg`, preflight's whole tree of them (1.1 GB) for each fixture, and builds
/// each again from the copy: seven of a fixture's first build's seconds on a Mac at rest, in
/// every test that builds one, which made the macOS suite's jobs overrun.
/// Linked, a package is fetched once and compiled once: Zig writes each package under a name of
/// its own and renames it to its hash, so builds fetching into the link at once do not race.
/// The fixture's cleanup (`deleteTree`) removes the link and not what it names, which a test
/// asserts on every system. Where the system refuses a link, the fixture copies as before.
fn linkPackages(a: std.mem.Allocator, dir: std.Io.Dir, package_root: []const u8) !void {
    const io = std.testing.io;
    const packages = try std.Io.Dir.path.join(a, &.{ package_root, "zig-pkg" });
    defer a.free(packages);
    // A package fetched into the link lands in preflight's own directory: it has to exist.
    try std.Io.Dir.cwd().createDirPath(io, packages);
    dir.symLink(io, packages, "zig-pkg", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => {},
        else => return err,
    };
}

test "a fixture's cleanup removes its link to the packages and leaves the packages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    // A tree of its own behind the link, so what the cleanup must not delete is the test's.
    var owner = std.testing.tmpDir(.{});
    defer owner.cleanup();
    try owner.dir.createDirPath(io, "zig-pkg/dep-0.0.0-sentinel/src");
    try owner.dir.writeFile(io, .{ .sub_path = "zig-pkg/dep-0.0.0-sentinel/src/root.zig", .data = "pub const kept = true;\n" });
    const owner_root = try owner.dir.realPathFileAlloc(io, ".", a);
    var linked = std.testing.tmpDir(.{});
    try linkPackages(a, linked.dir, owner_root);
    try linked.dir.access(io, "zig-pkg/dep-0.0.0-sentinel/src/root.zig", .{});
    // What the system made of the link (a directory link, or a junction), which the line below says.
    const kind = (try linked.dir.statFile(io, "zig-pkg", .{ .follow_symlinks = false })).kind;
    linked.cleanup();
    try owner.dir.access(io, "zig-pkg/dep-0.0.0-sentinel/src/root.zig", .{});
    // A fixture's own `zig-pkg`, each package a link, and a package the test writes there.
    var own = std.testing.tmpDir(.{});
    try linkPackages(a, own.dir, owner_root);
    try ownPackages(a, own.dir, owner_root);
    try own.dir.access(io, "zig-pkg/dep-0.0.0-sentinel/src/root.zig", .{});
    try own.dir.createDirPath(io, "zig-pkg/third-party");
    try own.dir.writeFile(io, .{ .sub_path = "zig-pkg/third-party/value.zig", .data = "const value = 1;\n" });
    own.cleanup();
    try owner.dir.access(io, "zig-pkg/dep-0.0.0-sentinel/src/root.zig", .{});
    try std.testing.expectError(error.FileNotFound, owner.dir.access(io, "zig-pkg/third-party", .{}));
    // And preflight's own, behind every fixture's link: a fixture made and cleaned up leaves
    // each of its packages.
    const package_root = try std.Io.Dir.cwd().realPathFileAlloc(io, root, a);
    var packages = try std.Io.Dir.cwd().openDir(io, try std.Io.Dir.path.join(a, &.{ package_root, "zig-pkg" }), .{ .iterate = true });
    defer packages.close(io);
    const before = try entries(a, packages);
    var made = std.testing.tmpDir(.{});
    try fixture(a, made.dir);
    made.cleanup();
    const after = try entries(a, packages);
    try std.testing.expectEqual(before.len, after.len);
    for (before, after) |x, y| try std.testing.expectEqualStrings(x, y);
    // Said in the run's log on every system, Windows's above all, where deleting through a
    // directory link was unproven: the evidence is this line, not the test's silence.
    std.debug.print("preflight: a fixture's cleanup on {t}: its zig-pkg a {t}, which the cleanup removed, leaving every package behind it ({d} of preflight's)\n", .{ builtin.target.os.tag, kind, after.len });
}

/// The names in `dir`, sorted.
fn entries(a: std.mem.Allocator, dir: std.Io.Dir) ![][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(std.testing.io)) |entry| try names.append(a, try a.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, lessThan);
    return names.items;
}

/// Gives the fixture a `zig-pkg` of its own in place of the link to preflight's, for a test
/// that writes into it: what it writes stays the fixture's. Each package in it is a link to the
/// one under `package_root`, so Zig finds them all and copies none (1.1 GB: 25 s of the test on
/// the Mac, more on a hosted runner); the cleanup unlinks each, as it does the whole link.
fn ownPackages(a: std.mem.Allocator, dir: std.Io.Dir, package_root: []const u8) !void {
    const io = std.testing.io;
    try linked_cache.unlink(std.testing.io, dir, "zig-pkg");
    try dir.createDir(io, "zig-pkg", .default_dir);
    var held = try std.Io.Dir.cwd().openDir(io, try std.Io.Dir.path.join(a, &.{ package_root, "zig-pkg" }), .{ .iterate = true });
    defer held.close(io);
    var packages = held.iterate();
    while (try packages.next(io)) |entry| {
        const target = try std.Io.Dir.path.join(a, &.{ package_root, "zig-pkg", entry.name });
        dir.symLink(io, target, try std.Io.Dir.path.join(a, &.{ "zig-pkg", entry.name }), .{ .is_directory = true }) catch |err| switch (err) {
            // No links here: Zig copies the packages, as it would without any.
            error.AccessDenied, error.PermissionDenied => return,
            else => return err,
        };
    }
}

const Pin = struct { url: []const u8, hash: []const u8 };

/// What preflight's own manifest says of `Manifest`'s fields.
fn ownManifest(comptime Manifest: type, a: std.mem.Allocator) !Manifest {
    const path = try std.Io.Dir.path.join(a, &.{ root, "build.zig.zon" });
    const text = try seam.packageFile(std.testing.io, std.Io.Dir.cwd(), path, a);
    var diagnostics: std.zon.parse.Diagnostics = .{ .errors = &.{} };
    return std.zon.parse.fromSlice(Manifest, .{ .gpa = a, .arena = a, .source = try a.dupeSentinel(u8, text, 0), .diagnostics = &diagnostics, .ignore_unknown_fields = true });
}

/// The shakedown preflight's own manifest pins as a dev dependency.
fn shakedownPin(a: std.mem.Allocator) !Pin {
    return (try ownManifest(struct { dev_dependencies: struct { shakedown: Pin } }, a)).dev_dependencies.shakedown;
}

fn run(a: std.mem.Allocator, dir: std.Io.Dir) !seam.Ran {
    return seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{"check-imports"}), .cwd = .{ .dir = .of(dir) } });
}

test "structure runner rejects undeclared imports, production reaching tests and duplicate layer owners" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const valid = try run(a, tmp.dir);
    if (valid.term != .exited or valid.term.exited != 0) std.debug.print("{s}", .{valid.stderr});
    try std.testing.expect(valid.term == .exited and valid.term.exited == 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "const unknown = @import(\"undeclared_fixture\");\n" });
    const unknown = try run(a, tmp.dir);
    try std.testing.expect(unknown.term == .exited and unknown.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, unknown.stderr, "named dependencies") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "pub const cases = @import(\"testing/cases.zig\");\n" });
    const reaches = try run(a, tmp.dir);
    try std.testing.expect(reaches.term == .exited and reaches.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, reaches.stderr, "production reaches tests: src/sample.zig -> src/testing/cases.zig") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "test {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "glint.json", .data = "{\"profile\":\"strict\",\"test_support\":[\"src/other/**\"]}\n" });
    const configured = try run(a, tmp.dir);
    try std.testing.expect(configured.term == .exited and configured.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, configured.stderr, "src/testing/cases.zig: source has no named layer") != null);
    try fixtureLayers(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "test {}\n" });
    const duplicate = try run(a, tmp.dir);
    try std.testing.expect(duplicate.term == .exited and duplicate.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, duplicate.stderr, "multiple layers") != null);
}

test "an option the build passes a dependency that the dependency does not declare fails the tests' step by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A dependency that declares `declared`; the build passes it `gone` too, as strand's legs
    // passed -Dschema after it went, which Zig only logs.
    try tmp.dir.createDirPath(io, "dep");
    try tmp.dir.writeFile(io, .{ .sub_path = "dep/build.zig.zon", .data = ".{ .name = .dep, .version = \"0.0.0\", .fingerprint = 0xf810543092f01d53, .paths = .{\"\"} }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dep/build.zig", .data = "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    _ = b.option(bool, \"declared\", \"an option it declares\") orelse false;\n}\n" });
    const manifest = try tmp.dir.readFileAlloc(io, "build.zig.zon", a, .limited(1 << 16));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try std.mem.replaceOwned(u8, a, manifest, ".dependencies = .{ ", ".dependencies = .{ .dep = .{ .path = \"dep\" }, ") });
    const build = try tmp.dir.readFileAlloc(io, "build.zig", a, .limited(1 << 20));
    try std.testing.expect(std.mem.find(u8, build, "    preflight.addCi(b, b, .{") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, build, "    preflight.addCi(b, b, .{", "    _ = b.dependency(\"dep\", .{ .declared = true, .gone = true });\n    preflight.addCi(b, b, .{") });
    const result = try buildFixture(a, tmp.dir, &.{ "test", "-Dci-lint=false" });
    const said = "the build passes the dependency dep the option `gone`, which dep does not declare (Zig only logs it, and builds on): drop it";
    if (result.term != .exited or result.term.exited == 0 or std.mem.find(u8, result.stderr, said) == null) {
        std.debug.print("expected the tests' step to fail, saying:\n{s}\nstderr:\n{s}\n", .{ said, result.stderr });
        return error.TestUnexpectedResult;
    }
    // The option it declares is never named.
    try std.testing.expect(std.mem.find(u8, result.stderr, "the option `declared`") == null);
}

test "-Dci-lint=false leaves out glint's lint alone: an import of the tests from production still fails the tests' step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // It compiles, so only the declared structure catches it: production reaching a test file.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "pub const cases = @import(\"testing/cases.zig\");\ntest {}\n" });
    // Formatted, so the formatting check passes and the structure check is the one to answer.
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(command.succeeded(formatted));
    const result = try buildFixture(a, tmp.dir, &.{ "test", "-Dci-lint=false" });
    try std.testing.expect(result.term == .exited and result.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, result.stderr, "production reaches tests: src/sample.zig -> src/testing/cases.zig") != null);
}

test "arguments after `--` to the tests are refused by name, never a whole run in their place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    for ([_][]const u8{ "test", "ci-test" }) |step| {
        const result = try buildFixture(a, tmp.dir, &.{ step, "-Dci-lint=false", "--", "--test-filter", "one" });
        try std.testing.expect(result.term == .exited and result.term.exited != 0);
        const refusal = "the tests take no arguments after `--` (given: --test-filter one): Zig filters tests as it compiles them; name them with -Dtest-filter=NAME";
        if (std.mem.find(u8, result.stderr, refusal) == null) std.debug.print("{s}\n", .{result.stderr});
        try std.testing.expect(std.mem.find(u8, result.stderr, refusal) != null);
    }
}

test "structure runner walks every configured source root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.createDirPath(io, "lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "glint.json", .data = "{\"profile\":\"strict\",\"sources\":[\"src\",\"lib\"]}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/foo.zig", .data = "pub const helper = @import(\"foo_test.zig\");\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/foo_test.zig", .data = "test {}\n" });
    const input = try std.Io.Dir.path.join(a, &.{ root, "sample/ci/layers.zig" });
    const text = try std.Io.Dir.cwd().readFileAlloc(io, input, a, .limited(1024 * 1024));
    const layered = try std.mem.replaceOwned(u8, a, text, "&.{\"src/sample.zig\"}", "&.{ \"src/sample.zig\", \"lib/foo.zig\" }");
    try std.testing.expect(!std.mem.eql(u8, text, layered));
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/layers.zig", .data = layered });
    const result = try run(a, tmp.dir);
    try std.testing.expect(result.term == .exited and result.term.exited != 0);
    if (std.mem.find(u8, result.stderr, "production reaches tests: lib/foo.zig -> lib/foo_test.zig") == null) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(std.mem.find(u8, result.stderr, "production reaches tests: lib/foo.zig -> lib/foo_test.zig") != null);
}

fn fixtureLayers(a: std.mem.Allocator, dir: std.Io.Dir) !void {
    const input = try std.Io.Dir.path.join(a, &.{ root, "sample/ci/layers.zig" });
    const text = try seam.packageFile(std.testing.io, std.Io.Dir.cwd(), input, a);
    const changed = try std.mem.replaceOwned(u8, a, text, ".{ .name = \"sample\", .patterns = &.{\"src/sample.zig\"} }", ".{ .name = \"sample\", .patterns = &.{\"src/sample.zig\"} }, .{ .name = \"again\", .patterns = &.{\"src/*.zig\"} }");
    try dir.writeFile(std.testing.io, .{ .sub_path = "ci/layers.zig", .data = changed });
}

test "format checks owned sources and ignores extracted dependency packages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(formatted.term == .exited and formatted.term.exited == 0);
    try ownPackages(a, tmp.dir, try std.Io.Dir.cwd().realPathFileAlloc(io, root, a));
    try tmp.dir.createDirPath(io, "zig-pkg/third-party");
    try tmp.dir.writeFile(io, .{ .sub_path = "zig-pkg/third-party/value.zig", .data = "const value=1;\n" });
    // A build of its own under a checked directory, such as a conformance
    // build with a manifest of its own, keeps its packages and outputs beside
    // it: neither is the repository's source, to format or to read for casts.
    const foreign = "pub fn at(address: usize) *const u8 {\nreturn @ptrFromInt(address);\n}\n";
    for ([_][]const u8{ "conformance/zig-pkg/third-party", "conformance/zig-out/generated", "conformance/.zig-cache/o" }) |path| {
        try tmp.dir.createDirPath(io, path);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ path, "value.zig" }), .data = foreign });
    }
    // An example ships nowhere: the danger rules hold the sources (in them the same conversion
    // is P007's site, which the strict policy's gate test fails).
    try tmp.dir.createDir(io, "examples", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "examples/value.zig", .data = "pub fn at(address: usize) *const u8 {\n    return @ptrFromInt(address);\n}\n" });
    const valid = try buildFixture(a, tmp.dir, &.{"lint"});
    if (valid.term != .exited or valid.term.exited != 0) std.debug.print("{s}", .{valid.stderr});
    try std.testing.expect(valid.term == .exited and valid.term.exited == 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "test {}\nconst value=1;\n" });
    // Without glint, which the format check runs before.
    const invalid = try buildFixture(a, tmp.dir, &.{ "lint", "-Dci-lint=false" });
    try std.testing.expect(invalid.term == .exited and invalid.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, invalid.stderr, "non-conforming formatting") != null);
}

test "lint reads each module shape a build makes: options naming paths, an embedded root, a name bound to two files, a negative fixture, copied roots, a runner of the package's own, translate-c's and a Run step's outputs, and a harness owed no run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // One build of every shape, read by one lint: each shape a test of its own compiled a build
    // runner and ran a lint of its own, and seven of them were a minute of a hosted shard.
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n",
        \\    // An options module whose options name paths, and a module rooted in a file the build embeds.
        \\    const options = b.addOptions();
        \\    options.addOptionPath("data", b.path("README.md"));
        \\    options.addOption(u32, "count", 3);
        \\    module.addOptions("options", options);
        \\    const listing = b.createModule(.{ .root_source_file = b.addWriteFiles().add("listing.zig", "pub const names = [_][]const u8{\"a\"};\n") });
        \\    module.addImport("listing", listing);
        \\    // The test module and a second module over the same root, each binding `dep` to its own file.
        \\    const first = b.createModule(.{ .root_source_file = b.path("src/first.zig") });
        \\    module.addImport("dep", first);
        \\    const other = b.createModule(.{ .root_source_file = module.root_source_file, .target = module.resolved_target, .imports = &.{
        \\        .{ .name = "dep", .module = b.createModule(.{ .root_source_file = b.path("src/second.zig") }) },
        \\        .{ .name = "options", .module = options.createModule() },
        \\        .{ .name = "listing", .module = listing },
        \\    } });
        \\    b.getInstallStep().dependOn(&b.addTest(.{ .root_module = other }).step);
        \\    // A ci/ fixture that must not compile (cloak's ci/weak_options.zig): its compilation is a
        \\    // step of the build expecting the error, never a `zig build-exe` a tool runs by hand.
        \\    const negative = b.addObject(.{ .name = "negative", .root_module = b.createModule(.{ .root_source_file = b.path("ci/negative.zig"), .target = module.resolved_target, .imports = &.{.{ .name = "preflight_sample", .module = module }} }) });
        \\    negative.expect_errors = .{ .contains = "refused by design" };
        \\    b.getInstallStep().dependOn(&negative.step);
        \\    b.step("negative", "The negative fixture's compile, expecting its error").dependOn(&negative.step);
        \\    // ensign's second aegis: a dependency's sources copied to another path, a module of their own.
        \\    const copies = b.addWriteFiles();
        \\    const copied_dir = copies.addCopyDirectory(b.path("src"), "copy", .{ .include_extensions = &.{".zig"} });
        \\    const copied_file = copies.addCopyFile(b.path("src/first.zig"), "one/first.zig");
        \\    const copy_reader = b.addObject(.{ .name = "copy-reader", .root_module = b.createModule(.{ .root_source_file = b.path("ci/reads_copy.zig"), .target = module.resolved_target, .imports = &.{
        \\        .{ .name = "copied", .module = b.createModule(.{ .root_source_file = copied_dir.path(b, "sample.zig"), .target = module.resolved_target }) },
        \\        .{ .name = "single", .module = b.createModule(.{ .root_source_file = copied_file, .target = module.resolved_target }) },
        \\    } }) });
        \\    b.getInstallStep().dependOn(&copy_reader.step);
        \\    // reactor's bench/v11/runner.zig and preflight's src/runner.zig: a file Zig compiles as a
        \\    // test's runner, reaching the modules the test's root module binds.
        \\    const measured = b.addTest(.{ .name = "measured", .root_module = b.createModule(.{ .root_source_file = b.path("src/sample.zig"), .target = module.resolved_target, .imports = &.{
        \\        .{ .name = "harness", .module = b.createModule(.{ .root_source_file = b.path("ci/harness.zig"), .target = module.resolved_target }) },
        \\        .{ .name = "options", .module = options.createModule() },
        \\        .{ .name = "listing", .module = listing },
        \\        .{ .name = "dep", .module = first },
        \\    } }) });
        \\    measured.root_module.addAnonymousImport("std_runner", .{ .root_source_file = b.graph.path(.zig_lib, "compiler/test_runner.zig") });
        \\    measured.test_runner = .{ .path = b.path("ci/runner.zig"), .mode = .simple };
        \\    b.getInstallStep().dependOn(&measured.step);
        \\    // hull's sdl and vt (translate-c) and ghostty_themes (a host tool's output): bytes that
        \\    // exist only after a build step runs, so the configuration holds none to read.
        \\    const defs = b.addTranslateC(.{ .root_source_file = b.path("ci/defs.h"), .target = module.resolved_target.?, .optimize = .debug }).createModule();
        \\    const tool = b.addExecutable(.{ .name = "table-tool", .root_module = b.createModule(.{ .root_source_file = b.path("ci/tool.zig"), .target = b.graph.host }) });
        \\    const table = b.addRunArtifact(tool).addOutputFileArg2("table.zig", .{});
        \\    const made_reader = b.addObject(.{ .name = "made-reader", .root_module = b.createModule(.{ .root_source_file = b.path("ci/reads_made.zig"), .target = module.resolved_target, .imports = &.{
        \\        .{ .name = "defs", .module = defs },
        \\        .{ .name = "table", .module = b.createModule(.{ .root_source_file = table }) },
        \\    } }) });
        \\    b.getInstallStep().dependOn(&made_reader.step);
        \\    // reactor's bench/v11: a suite its own runner drives at bench time, compiled by check alone.
        \\    const harness = b.addTest(.{ .name = "harness", .root_module = b.createModule(.{ .root_source_file = b.path("ci/suite.zig"), .target = module.resolved_target }) });
        \\    harness.test_runner = .{ .path = b.path("ci/harness_runner.zig"), .mode = .simple };
        \\    b.getInstallStep().dependOn(&harness.step);
        \\    const tests = b.addTest(.{ .root_module = module });
        \\
    );
    const source = try aegis.own.readFile(io, tmp.dir, "src/sample.zig", a, .fromRaw(1024 * 1024));
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ source, "\ntest \"reads both\" {\n    _ = @import(\"options\").data;\n    _ = @import(\"options\").count;\n    _ = @import(\"listing\").names;\n}\ntest \"reads either\" {\n    _ = @import(\"dep\").value;\n}\n" }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/first.zig", .data = "pub const value: u32 = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/second.zig", .data = "pub const value: u32 = 2;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/negative.zig", .data = "const sample = @import(\"preflight_sample\");\ncomptime {\n    _ = sample;\n    @compileError(\"refused by design\");\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/reads_copy.zig", .data = "const copied = @import(\"copied\");\nconst single = @import(\"single\");\ncomptime {\n    _ = copied;\n    _ = single;\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/harness.zig", .data = "pub const rounds: u32 = 3;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/runner.zig", .data = "const builtin = @import(\"builtin\");\nconst harness = @import(\"harness\");\npub const std_runner = @import(\"std_runner\");\npub fn main() void {\n    for (0..harness.rounds) |_| {\n        for (builtin.test_functions) |test_fn| test_fn.func() catch |err| @panic(@errorName(err));\n    }\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/defs.h", .data = "#define ANSWER 42\nint add(int a, int b);\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/tool.zig", .data = "const std = @import(\"std\");\npub fn main(init: std.process.Init) !void {\n    const args = try init.minimal.args.toSlice(init.arena.allocator());\n    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = \"pub const rows: u32 = 3;\\n\" });\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/reads_made.zig", .data = "const defs = @import(\"defs\");\nconst table = @import(\"table\");\ncomptime {\n    _ = defs.ANSWER;\n    _ = table.rows;\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/suite.zig", .data = "test \"measured\" {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/harness_runner.zig", .data = "const builtin = @import(\"builtin\");\npub fn main() void {\n    for (builtin.test_functions) |test_fn| test_fn.func() catch |err| @panic(@errorName(err));\n}\n" });
    // The builds of the CI's targets each name a generated root by its own step index: one text
    // is one module across them.
    const workflow = try aegis.own.readFile(io, std.Io.Dir.cwd(), try std.Io.Dir.path.join(a, &.{ root, "sample", "ci", "workflow.json" }), a, .fromRaw(1024 * 1024));
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = workflow });
    // The layer check takes the generated and bound modules as the package's own named
    // dependencies, and the two bound files as its sources.
    try edit(a, tmp.dir, "ci/layers.zig", ".except_targets = &.{ \"std\", \"builtin\" }", ".except_targets = &.{ \"std\", \"builtin\", \"options\", \"listing\", \"dep\" }");
    try edit(a, tmp.dir, "ci/layers.zig", "&.{\"src/sample.zig\"} }", "&.{ \"src/sample.zig\", \"src/first.zig\", \"src/second.zig\" } }");
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(formatted.term == .exited and formatted.term.exited == 0);
    // The build holds the negative fixture's error as the one it expects. The other shapes are
    // read, never built, as their packages' lints read them.
    const built = try buildFixture(a, tmp.dir, &.{"negative"});
    if (built.term != .exited or built.term.exited != 0) std.debug.print("{s}", .{built.stderr});
    try std.testing.expect(built.term == .exited and built.term.exited == 0);
    const linted = try buildFixture(a, tmp.dir, &.{"lint"});
    if (linted.term != .exited or linted.term.exited != 0) std.debug.print("{s}", .{linted.stderr});
    try std.testing.expect(linted.term == .exited and linted.term.exited == 0);
    for ([_][]const u8{ "names no module", "no module of this build compiles it", "never run" }) |refusal| {
        if (std.mem.find(u8, linted.stderr, refusal) != null) std.debug.print("the lint said \"{s}\":\n{s}", .{ refusal, linted.stderr });
        try std.testing.expectEqual(null, std.mem.find(u8, linted.stderr, refusal));
    }
}

test "glint reads the public surface from the package's exported roots: a type reached through a private alias is no part of it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const source = try aegis.own.readFile(io, tmp.dir, "src/sample.zig", a, .fromRaw(1024 * 1024));
    // The exported root leaks a private type; the helper, reached through a private alias, is
    // the package's alone, so its `pub` is no surface.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ source, "\nconst helper = @import(\"helper.zig\");\nconst Private = struct { x: u8 };\npub const Leak = struct { inner: Private };\npub fn shown() u8 {\n    const kept: helper.Shown = .{ .inner = .{ .y = 1 } };\n    return kept.inner.y;\n}\n" }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/helper.zig", .data = "const Hidden = struct { y: u8 };\npub const Shown = struct { inner: Hidden };\n" });
    try edit(a, tmp.dir, "ci/layers.zig", "&.{\"src/sample.zig\"} }", "&.{ \"src/sample.zig\", \"src/helper.zig\" } }");
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(formatted.term == .exited and formatted.term.exited == 0);
    const linted = try buildFixture(a, tmp.dir, &.{"lint"});
    const leak = std.mem.find(u8, linted.stderr, "src/sample.zig") != null and std.mem.find(u8, linted.stderr, "private type 'Private'") != null;
    if (!leak or std.mem.find(u8, linted.stderr, "private type 'Hidden'") != null) std.debug.print("{s}", .{linted.stderr});
    try std.testing.expect(leak);
    try std.testing.expectEqual(null, std.mem.find(u8, linted.stderr, "private type 'Hidden'"));
}

test "lint decides a typed ban's site from the build's compiled roots, and counts a site no root holds as not reached" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const source = try aegis.own.readFile(io, tmp.dir, "src/sample.zig", a, .fromRaw(1024 * 1024));
    // A pointer conversion the public surface reaches: the roots the build compiles hold it, so
    // P007 decides it, a finding the strict policy fails.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ source, "\npub fn view(p: *u8) *u32 {\n    return @ptrCast(@alignCast(p));\n}\n" }) });
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(formatted.term == .exited and formatted.term.exited == 0);
    const reached = try buildFixture(a, tmp.dir, &.{"lint"});
    const decided = std.mem.find(u8, reached.stderr, "P007: src/sample.zig:") != null;
    if (!decided or std.mem.find(u8, reached.stderr, "not reached") != null) std.debug.print("{s}", .{reached.stderr});
    try std.testing.expect(decided);
    try std.testing.expect(reached.term != .exited or reached.term.exited != 0);
    // The program's other files hold sites no root reaches: the count before the next edit.
    const before = notReached(reached.stderr, "P007");
    // The same conversion in a function nothing calls: no root holds it, so the lint counts it
    // and judges nothing of it.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ source, "\nfn unused(p: *u8) *u32 {\n    return @ptrCast(@alignCast(p));\n}\n" }) });
    const reformatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(reformatted.term == .exited and reformatted.term.exited == 0);
    const unreached = try buildFixture(a, tmp.dir, &.{"lint"});
    const counted = notReached(unreached.stderr, "P007") == before + 1;
    if (!counted or std.mem.find(u8, unreached.stderr, "P007: src/sample.zig:") != null) std.debug.print("{s}", .{unreached.stderr});
    try std.testing.expect(counted);
    try std.testing.expectEqual(null, std.mem.find(u8, unreached.stderr, "P007: src/sample.zig:"));
}

test "lint-types reads the everyday systems' code alone and says at its end which it left; at the release bar it decides every system's: a module only Windows' build adds, one only a Mac's does, named for arm64 alone, and a branch only Windows compiles, each named with its system; a system with none is named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A module only Windows' build holds and one only a Mac's does, as a package's Metal code is none
    // of its Linux build's: what is wrong in one passed, unseen, on every host. A branch every build
    // holds and Windows' alone compiles, and a tool built for Windows alone.
    const Site = struct { path: []const u8, system: std.Target.Os.Tag, right: []const u8, wrong: []const u8 };
    const sites = [_]Site{
        .{ .path = "src/port.zig", .system = .windows, .right = "/// Opens the port.\npub fn open() void {}\n", .wrong = "/// Opens the port.\npub fn open() void {\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n" ++ conversion },
        .{ .path = "src/metal.zig", .system = .macos, .right = "/// Opens the device.\npub fn open() void {}\n", .wrong = "/// Opens the device.\npub fn open() void {\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n" ++ conversion },
        .{ .path = "src/branch.zig", .system = .windows, .right = "/// Runs what this system has.\npub fn run() void {}\n", .wrong = "/// Runs what this system has.\npub fn run() void {\n    if (@import(\"builtin\").target.os.tag != .windows) return;\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n" ++ conversion },
        .{ .path = "src/port_tool.zig", .system = .windows, .right = "pub fn main() void {}\n", .wrong = "pub fn main() void {\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n" ++ conversion },
    };
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    if (target.result.os.tag == .macos) _ = b.addModule("metal", .{ .root_source_file = b.path("src/metal.zig"), .target = target, .optimize = .debug });
        \\    if (target.result.os.tag == .windows) _ = b.addModule("port", .{ .root_source_file = b.path("src/port.zig"), .target = target, .optimize = .debug });
        \\    _ = b.addModule("branch", .{ .root_source_file = b.path("src/branch.zig"), .target = target, .optimize = .debug });
        \\    b.step("port-tool", "A tool for Windows alone").dependOn(&b.addExecutable(.{ .name = "port-tool", .root_module = b.createModule(.{ .root_source_file = b.path("src/port_tool.zig"), .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows }), .optimize = .debug }) }).step);
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"targets\": [\"x86_64-linux-gnu\", \"x86_64-windows-gnu\", {\"target\": \"aarch64-macos\", \"cpu\": \"apple_m1\"}, \"wasm32-freestanding\"], \"systems\": [\"x86_64-linux\", \"x86_64-windows\", \"aarch64-macos\"]}\n" });
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(formatted.term == .exited and formatted.term.exited == 0);
    // Wrong at first in the code of the systems an everyday lint leaves alone: it passes, and its last
    // word names them, not as code no host reads, which the tool built for Windows alone would be.
    var left: std.ArrayList([]const u8) = .empty;
    for (sites) |site| {
        const everyday_reads = std.mem.findScalar(std.Target.Os.Tag, &glint_check.everyday_systems, site.system) != null;
        try tmp.dir.writeFile(io, .{ .sub_path = site.path, .data = if (everyday_reads) site.right else site.wrong });
    }
    for ([_]std.Target.Os.Tag{ .windows, .macos }) |system| {
        if (std.mem.findScalar(std.Target.Os.Tag, &glint_check.everyday_systems, system) == null) try left.append(a, @tagName(system));
    }
    const everyday = try buildFixture(a, tmp.dir, &.{"lint-types"});
    {
        errdefer std.debug.print("{s}", .{everyday.stderr});
        try std.testing.expect(command.succeeded(everyday));
        try std.testing.expectEqual(null, std.mem.find(u8, everyday.stderr, "P007: src/"));
        try std.testing.expectEqual(null, std.mem.find(u8, everyday.stderr, "typed on no host"));
        const said: usize = if (left.items.len == 0) 0 else 1;
        try std.testing.expectEqual(said, std.mem.count(u8, everyday.stderr, "is read at the release tier's bar"));
        if (said != 0) {
            const waiting = try a.print("lint: the code of {s} alone is read at the release tier's bar, not here: lint -Dci-release reads it\n", .{try std.mem.join(a, ", ", left.items)});
            const at = std.mem.find(u8, everyday.stderr, waiting) orelse return error.TestExpectedSystems;
            try std.testing.expectEqual(null, std.mem.findPos(u8, everyday.stderr, at + waiting.len, "lint: "));
        }
    }
    // Wrong in each system's: the release bar's lint names every one, an everyday one those it reads.
    for (sites) |site| try tmp.dir.writeFile(io, .{ .sub_path = site.path, .data = site.wrong });
    if (left.items.len != 2) {
        const reading = try buildFixture(a, tmp.dir, &.{"lint-types"});
        errdefer std.debug.print("{s}", .{reading.stderr});
        for (sites) |site| {
            const everyday_reads = std.mem.findScalar(std.Target.Os.Tag, &glint_check.everyday_systems, site.system) != null;
            try std.testing.expectEqual(everyday_reads, std.mem.find(u8, reading.stderr, try a.print("P007: {s}:", .{site.path})) != null);
        }
        try std.testing.expect(!command.succeeded(reading));
    }
    const types = try buildFixture(a, tmp.dir, &.{ "lint-types", "-Dci-release" });
    errdefer std.debug.print("{s}", .{types.stderr});
    try std.testing.expectEqual(null, std.mem.find(u8, types.stderr, "is read at the release tier's bar"));
    for (sites) |site| {
        const at = std.mem.find(u8, types.stderr, try a.print("P007: {s}:", .{site.path})) orelse return error.TestExpectedFinding;
        const line = types.stderr[at .. std.mem.findScalarPos(u8, types.stderr, at, '\n') orelse types.stderr.len];
        try std.testing.expect(std.mem.endsWith(u8, line, try a.print(" (on {t})", .{site.system})));
    }
    // A bare machine's: no x86_64 one was asked for.
    try std.testing.expect(std.mem.find(u8, types.stderr, "lint: the code of freestanding alone has no types: glint reads x86_64 code, and no x86_64 machine runs it\n") != null);
    try std.testing.expect(types.term != .exited or types.term.exited != 0);
}

test "lint-types decides a tool the host chooses the target of only where the host is x86_64 Linux, names it elsewhere, and makes no graph again for it; one built for a named other system is no root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try kernelSources(a, tmp.dir);
    // Two tools for the host, each built on the kernel its build picks by the host's
    // architecture, as warp's are: one as an arm64 Mac's host resolves it (a native query, its
    // result arm64 macOS on every host here), one as a hosted x86_64 Linux runner's does.
    // 0.23.1 made the Mac's graph again for x86_64 Linux, which imports the arm kernel into x86
    // code: "no module named 'kernel_x86'", on every host here.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/mac_tool.zig", .data = try std.mem.concat(a, u8, &.{ kernel_import, "\npub fn main() void {\n    kernel.run();\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n", conversion }) });
    // A consumer's tool for the Mac's host, built on a dependency whose own build picks its
    // kernel by the target it is given (ztreesitter's, on warp): the dependency's graph is the
    // host's as well, and 0.23.1 made it again for x86_64 Linux with the arm kernel in it.
    try dependencyKernels(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/mac_consumer.zig", .data = try std.mem.concat(a, u8, &.{ "const kernels = @import(\"kernels\");\n\npub fn main() void {\n    kernels.run();\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n", conversion }) });
    // A program the build names macOS for, which builds for no other system: no root on any host.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/app.zig", .data = try std.mem.concat(a, u8, &.{ "comptime {\n    if (@import(\"builtin\").target.os.tag != .macos) @compileError(\"the app builds for macOS only\");\n}\n\npub fn main() void {\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n", conversion }) });
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const mac: std.Build.ResolvedTarget = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .macos });
        \\    const linux: std.Build.ResolvedTarget = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux });
        \\    b.step("mac-tool", "A tool for an arm64 Mac's host").dependOn(&kernelTool(b, "mac-tool", "src/mac_tool.zig", .{ .query = .{}, .result = mac.result }).step);
        \\    const mac_host: std.Build.ResolvedTarget = .{ .query = .{}, .result = mac.result };
        \\    const consumer = b.createModule(.{ .root_source_file = b.path("src/mac_consumer.zig"), .target = mac_host, .optimize = .debug });
        \\    consumer.addImport("kernels", b.dependency("kernels", .{ .target = mac_host }).module("kernels"));
        \\    b.step("mac-consumer", "A tool for an arm64 Mac's host, on a dependency").dependOn(&b.addExecutable(.{ .name = "mac-consumer", .root_module = consumer }).step);
        \\    b.step("linux-tool", "A tool for an x86_64 Linux host").dependOn(&kernelTool(b, "linux-tool", "src/tool.zig", .{ .query = .{}, .result = linux.result }).step);
        \\    b.step("app", "An app for macOS").dependOn(&b.addExecutable(.{ .name = "app", .root_module = b.createModule(.{ .root_source_file = b.path("src/app.zig"), .target = mac, .optimize = .debug }) }).step);
        \\
    );
    try appendKernelTool(a, tmp.dir);
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(formatted.term == .exited and formatted.term.exited == 0);
    const types = try buildFixture(a, tmp.dir, &.{"lint-types"});
    // The x86_64 Linux host's tool is a root on every host: its kernel's site decided.
    const decided = std.mem.find(u8, types.stderr, "P007: src/kernel_x86.zig:") != null;
    // The Mac's tool is left out and named, its graph never made again: no site of it decided.
    const named = std.mem.find(u8, types.stderr, "lint: 2 host-chosen tool roots (mac-consumer, mac-tool) are typed only on an x86_64-linux host; preflight.toolTarget(b) types them everywhere") != null;
    const mac_tool = std.mem.find(u8, types.stderr, "P007: src/mac_tool.zig") != null or std.mem.find(u8, types.stderr, "P007: src/mac_consumer.zig") != null or std.mem.find(u8, types.stderr, "no module named") != null;
    // Neither the app's site decided nor its compile refused: no root compiled it.
    const app = std.mem.find(u8, types.stderr, "P007: src/app.zig") != null or std.mem.find(u8, types.stderr, "macOS only") != null;
    if (!decided or !named or mac_tool or app) std.debug.print("{s}", .{types.stderr});
    try std.testing.expect(decided and named and !mac_tool and !app);
    try std.testing.expect(types.term != .exited or types.term.exited != 0);
}

test "lint-types decides a tool built for toolTarget, and a check program of addCheck, on every host, through the graph its build makes for x86_64 Linux; a root it generates is refused by name where it cannot run; toolTarget is the host's without the roots' option" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try kernelSources(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/check.zig", .data = try std.mem.concat(a, u8, &.{ "pub fn main() void {\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n", conversion }) });
    // Every configuring but the roots' (`zig build -h` here, the lint's own of the jobs) panics
    // where toolTarget is anything but the host's own value.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const tool_target = preflight.toolTarget(b);
        \\    if (!b.user_input_options.contains("ci-roots-target") and !(tool_target.query.eql(b.graph.host.query) and std.mem.eql(u8, std.mem.asBytes(&tool_target.result), std.mem.asBytes(&b.graph.host.result)))) @panic("toolTarget is not the host's without -Dci-roots-target");
        \\    b.step("tool", "A tool for toolTarget").dependOn(&kernelTool(b, "tool", "src/tool.zig", tool_target).step);
        \\    _ = preflight.addCheck(b, b, "check-own", "src/check.zig");
        \\
    );
    try appendKernelTool(a, tmp.dir);
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(formatted.term == .exited and formatted.term.exited == 0);
    const help = try buildFixture(a, tmp.dir, &.{"-h"});
    if (help.term != .exited or help.term.exited != 0) std.debug.print("{s}", .{help.stderr});
    try std.testing.expect(help.term == .exited and help.term.exited == 0);
    const types = try buildFixture(a, tmp.dir, &.{"lint-types"});
    // The tool's graph is x86_64 Linux's on every host: kernel_x86's site decided, none left out.
    // So is the check program's, which addCheck builds.
    const decided = std.mem.find(u8, types.stderr, "P007: src/kernel_x86.zig:") != null and std.mem.find(u8, types.stderr, "P007: src/check.zig:") != null;
    const left_out = std.mem.find(u8, types.stderr, "host-chosen tool root") != null or std.mem.find(u8, types.stderr, "no module named") != null;
    if (!decided or left_out) std.debug.print("{s}", .{types.stderr});
    try std.testing.expect(decided and !left_out);
    try std.testing.expect(types.term != .exited or types.term.exited != 0);
    // A generator built for toolTarget, whose output is a module of a program of the package's.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/generator.zig", .data = "const std = @import(\"std\");\n\npub fn main(init: std.process.Init) !void {\n    const args = try init.minimal.args.toSlice(init.arena.allocator());\n    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = \"pub const answer: u32 = 42;\\n\" });\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/uses.zig", .data = try std.mem.concat(a, u8, &.{ "const generated = @import(\"generated\");\n\npub fn main() void {\n    var byte: u8 = 0;\n    _ = view(&byte);\n    _ = generated.answer;\n}\n", conversion }) });
    try edit(a, tmp.dir, "build.zig", "    b.step(\"tool\", \"A tool for toolTarget\")",
        \\    const generator = b.addExecutable(.{ .name = "generator", .root_module = b.createModule(.{ .root_source_file = b.path("src/generator.zig"), .target = tool_target, .optimize = .debug }) });
        \\    const uses = b.createModule(.{ .root_source_file = b.path("src/uses.zig"), .target = target, .optimize = .debug });
        \\    uses.addImport("generated", b.createModule(.{ .root_source_file = b.addRunArtifact(generator).addOutputFileArg("generated.zig"), .target = target, .optimize = .debug }));
        \\    b.step("uses", "A program built on generated source").dependOn(&b.addExecutable(.{ .name = "uses", .root_module = uses }).step);
        \\    b.step("tool", "A tool for toolTarget")
    );
    const generating = try buildFixture(a, tmp.dir, &.{"lint-types"});
    const used = std.mem.find(u8, generating.stderr, "P007: src/uses.zig:") != null;
    const refused = std.mem.find(u8, generating.stderr, "running generator, built for x86_64-linux for the types roots (toolTarget); it can't run on this") != null;
    const linux_host = builtin.target.cpu.arch == .x86_64 and builtin.target.os.tag == .linux;
    if (linux_host) {
        // An x86_64 Linux host runs the generator: the root it feeds is compiled and decided.
        if (!used or refused) std.debug.print("the x86_64-linux host's branch, where the generator runs and its root is decided:\n{s}", .{generating.stderr});
        try std.testing.expect(used and !refused);
    } else {
        // Any other host cannot run it: the roots are refused by name, before anything is decided.
        if (used or !refused) std.debug.print("the {t}-{t} host's branch, where the generator cannot run and the roots are refused by name:\n{s}", .{ builtin.target.cpu.arch, builtin.target.os.tag, generating.stderr });
        try std.testing.expect(!used and refused);
    }
    try std.testing.expect(generating.term != .exited or generating.term.exited != 0);
}

test "the compiled roots hold a program of the package from another instance of it than the lint's: decided where it is built for x86_64 Linux, named where another host chose its target; a package of the same name at another root is none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const program = try std.mem.concat(a, u8, &.{ "pub fn main() void {\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n", conversion });
    for ([_][]const u8{ "src/linux_tool.zig", "src/mac_tool.zig", "src/named_tool.zig", "src/tree_tool.zig" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = program });
    // A program whose file holds what a build script calls too, which Zig compiles only where the
    // root names the build's packages.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/linux_tool.zig", .data = try std.mem.concat(a, u8, &.{ program, "\npub fn wire(b: *@import(\"std\").Build) void {\n    _ = b.dependency(\"tool\", .{});\n}\n" }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/stray.zig", .data = try std.mem.concat(a, u8, &.{ "test \"stray\" {\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n", conversion }) });
    // Another package, of the same name.
    try tmp.dir.createDirPath(io, "twin/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "twin/src/tool.zig", .data = program });
    try tmp.dir.writeFile(io, .{ .sub_path = "twin/build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "twin/build.zig.zon", .data = ".{ .name = .preflight_sample, .version = \"0.0.0\", .minimum_zig_version = \"0.17.0\", .fingerprint = 0x546013632b7c91e4, .paths = .{\"\"} }\n" });
    // Developed with bay, as riverrun is: its development build asks for the package twice, and
    // takes the tools' files from the second, one as `dependency.path` names it and one as the
    // package's own build does. Each tool is the host's, one as an x86_64 Linux host resolves it
    // and one as an arm64 Mac's, so every host here sees both.
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    _ = b.addModule("preflight_sample", .{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
        \\}
        \\
        \\pub fn dev(b: *std.Build, tools: type) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const package = b.dependency("preflight_sample", .{ .target = target, .optimize = optimize });
        \\    const step = b.step("test", "Run the sample tests");
        \\    const tested = b.addTest(.{ .root_module = package.module("preflight_sample") });
        \\    step.dependOn(&b.addRunArtifact(tested).step);
        \\    const second = b.dependency("preflight_sample", .{ .target = target, .optimize = .small });
        \\    if (second.builder == package.builder) @panic("one instance of the package");
        \\    const linux = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux });
        \\    const mac = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .macos });
        \\    const built = b.step("tools", "The package's tools");
        \\    built.dependOn(&tool(b, "linux-tool", second.path("src/linux_tool.zig"), linux.result).step);
        \\    built.dependOn(&tool(b, "mac-tool", second.builder.path("src/mac_tool.zig"), mac.result).step);
        \\    built.dependOn(&tool(b, "twin-tool", b.dependency("twin", .{}).path("src/tool.zig"), mac.result).step);
        \\    // A tool only a module needs, tests of steps other than the tests', and another target's.
        \\    const named = b.addOptions();
        \\    named.addOptionPath("program", tool(b, "named-tool", second.path("src/named_tool.zig"), linux.result).getEmittedBin());
        \\    tested.root_module.addOptions("named", named);
        \\    built.dependOn(&b.addTest(.{ .name = "properties", .root_module = b.createModule(.{ .root_source_file = package.path("src/stray.zig"), .target = target, .optimize = optimize }) }).step);
        \\    built.dependOn(&b.addTest(.{ .name = "release-tests", .root_module = b.createModule(.{ .root_source_file = package.path("src/sample.zig"), .target = target, .optimize = .fast }) }).step);
        \\    built.dependOn(&b.addExecutable(.{ .name = "wasm-tool", .root_module = b.createModule(.{ .root_source_file = package.path("src/linux_tool.zig"), .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }), .optimize = .debug }) }).step);
        \\    // One only a test machine is given.
        \\    const tree = b.addWriteFiles();
        \\    _ = tree.addCopyFile(tool(b, "tree-tool", second.path("src/tree_tool.zig"), linux.result).getEmittedBin(), "bin/tree-tool");
        \\    tools.preflight.addCi(b, package.builder, .{ .tests = step, .vm_trees = .{ .riscv64 = &.{tree.getDirectory()} } });
        \\}
        \\
        \\fn tool(b: *std.Build, name: []const u8, root: std.Build.LazyPath, host: std.Target) *std.Build.Step.Compile {
        \\    return b.addExecutable(.{ .name = name, .root_module = b.createModule(.{ .root_source_file = root, .target = .{ .query = .{}, .result = host }, .optimize = .debug }) });
        \\}
        \\
    });
    const manifest = try seam.packageFile(io, tmp.dir, "build.zig.zon", a);
    // bay builds with the Zig the manifest names, which is to be the one preflight was built with.
    const current = try std.mem.replaceOwned(u8, a, manifest, ".minimum_zig_version = \"0.17.0\"", ".minimum_zig_version = \"" ++ builtin.zig_version_string ++ "\"");
    try std.testing.expect(!std.mem.eql(u8, manifest, current));
    const wired = try std.mem.replaceOwned(u8, a, current, ".dependencies = .{", ".dependencies = .{}, .dev_dependencies = .{ .twin = .{ .path = \"twin\" },");
    try std.testing.expect(!std.mem.eql(u8, current, wired));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try std.mem.replaceOwned(u8, a, wired, ", .lazy = true", "") });
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(command.succeeded(formatted));
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    _ = env.swapRemove("GITHUB_STEP_SUMMARY");
    try env.put("ZIG_LOCAL_CACHE_DIR", try std.Io.Dir.path.join(a, &.{ try std.Io.Dir.cwd().realPathFileAlloc(io, root, a), ".zig-cache", @import("suite_options").fixture_cache }));
    const bay = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").bay, a);
    // The preflight this run built, so the development build compiles none of its own.
    const checks = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    const types = try seam.build(a, io, .{ .argv = &.{ bay, "dev", "lint-types", try a.print("-Dci-checks={s}", .{checks}) }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    errdefer std.debug.print("{s}", .{types.stderr});
    try std.testing.expect(std.mem.find(u8, types.stderr, "P007: src/linux_tool.zig:") != null);
    try std.testing.expect(std.mem.find(u8, types.stderr, "lint: 1 host-chosen tool root (mac-tool) is typed only on an x86_64-linux host") != null);
    try std.testing.expectEqual(null, std.mem.find(u8, types.stderr, "P007: src/mac_tool.zig:"));
    for ([_][]const u8{ "P007: src/named_tool.zig:", "P007: src/tree_tool.zig:", "P007: src/stray.zig:", "typed on no host: wasm-tool (src/linux_tool.zig, wasm32-wasi)", "other modules, options or filters: release-tests (src/sample.zig)" }) |said| try std.testing.expect(std.mem.find(u8, types.stderr, said) != null);
    try std.testing.expect(!command.succeeded(types));
}

/// A pointer conversion glint's P007 decides from a compiled root's types.
const conversion = "\nfn view(p: *u8) *u32 {\n    return @ptrCast(@alignCast(p));\n}\n";

/// The kernel a tool imports, the one its build picks by the target's architecture.
const kernel_import = "const kernel = if (@import(\"builtin\").cpu.arch == .x86_64) @import(\"kernel_x86\") else @import(\"kernel_arm\");\n";

/// The kernels a tool's build picks between by architecture (`kernelTool`), the x86 one with a
/// site a compiled root decides, and a tool built on them.
fn kernelSources(a: std.mem.Allocator, dir: std.Io.Dir) !void {
    const io = std.testing.io;
    try dir.writeFile(io, .{ .sub_path = "src/kernel_x86.zig", .data = try std.mem.concat(a, u8, &.{ "pub fn run() void {\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n", conversion }) });
    try dir.writeFile(io, .{ .sub_path = "src/kernel_arm.zig", .data = "pub fn run() void {}\n" });
    try dir.writeFile(io, .{ .sub_path = "src/tool.zig", .data = try std.mem.concat(a, u8, &.{ kernel_import, "\npub fn main() void {\n    kernel.run();\n}\n" }) });
}

/// A dependency at `kernels/`, `kernels` in the fixture's manifest, whose build picks the kernel
/// its module imports by the target it is given, as warp's build does, its x86 kernel with a
/// site a compiled root decides.
fn dependencyKernels(a: std.mem.Allocator, dir: std.Io.Dir) !void {
    const io = std.testing.io;
    try dir.createDirPath(io, "kernels");
    try dir.writeFile(io, .{ .sub_path = "kernels/build.zig.zon", .data = ".{ .name = .kernels, .version = \"0.0.0\", .minimum_zig_version = \"0.17.0\", .fingerprint = 0x5a5767f11d2c3b4a, .paths = .{\"\"} }\n" });
    try dir.writeFile(io, .{ .sub_path = "kernels/build.zig", .data =
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const kernel = if (target.result.cpu.arch == .x86_64) "kernel_x86" else "kernel_arm";
        \\    const module = b.addModule("kernels", .{ .root_source_file = b.path("kernels.zig"), .target = target, .optimize = .debug });
        \\    module.addImport(kernel, b.createModule(.{ .root_source_file = b.path(b.fmt("{s}.zig", .{kernel})), .target = target, .optimize = .debug }));
        \\}
        \\
    });
    try dir.writeFile(io, .{ .sub_path = "kernels/kernels.zig", .data = "const kernel = if (@import(\"builtin\").cpu.arch == .x86_64) @import(\"kernel_x86\") else @import(\"kernel_arm\");\n\npub fn run() void {\n    kernel.run();\n}\n" });
    try dir.writeFile(io, .{ .sub_path = "kernels/kernel_x86.zig", .data = try std.mem.concat(a, u8, &.{ "pub fn run() void {\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n", conversion }) });
    try dir.writeFile(io, .{ .sub_path = "kernels/kernel_arm.zig", .data = "pub fn run() void {}\n" });
    try edit(a, dir, "build.zig.zon", ".dependencies = .{ ", ".dependencies = .{ .kernels = .{ .path = \"kernels\" }, ");
}

/// Adds to the fixture's build.zig `kernelTool`: a tool whose module imports the kernel its
/// build picks by `target`'s architecture, as warp's build picks its kernels.
fn appendKernelTool(a: std.mem.Allocator, dir: std.Io.Dir) !void {
    const io = std.testing.io;
    const text = try seam.packageFile(io, dir, "build.zig", a);
    try dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.concat(a, u8, &.{
        text,
        \\
        \\fn kernelTool(b: *std.Build, name: []const u8, root: []const u8, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
        \\    const kernel = if (target.result.cpu.arch == .x86_64) "kernel_x86" else "kernel_arm";
        \\    const module = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = .debug });
        \\    module.addImport(kernel, b.createModule(.{ .root_source_file = b.path(b.fmt("src/{s}.zig", .{kernel})), .target = target, .optimize = .debug }));
        \\    return b.addExecutable(.{ .name = name, .root_module = module });
        \\}
        \\
    }) });
}

test "the lint's halves divide it: lint-types compiles the roots and decides glint's sites alone, and lint -Dci-lint=false runs every other check and compiles no root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const source = try aegis.own.readFile(io, tmp.dir, "src/sample.zig", a, .fromRaw(1024 * 1024));
    // A site only the types half decides: a pointer conversion a compiled root holds (P007).
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ source, "\npub fn view(p: *u8) *u32 {\n    return @ptrCast(@alignCast(p));\n}\n" }) });
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(formatted.term == .exited and formatted.term.exited == 0);
    const types = try buildFixture(a, tmp.dir, &.{"lint-types"});
    const decided = std.mem.find(u8, types.stderr, "P007: src/sample.zig:") != null;
    // None of the source half: neither its checks nor the hosted jobs' configures.
    const sourced = std.mem.find(u8, types.stderr, "phase namespace layout") != null or std.mem.find(u8, types.stderr, "the hosted jobs' configured builds") != null;
    if (!decided or sourced) std.debug.print("{s}", .{types.stderr});
    try std.testing.expect(decided and !sourced);
    try std.testing.expect(types.term != .exited or types.term.exited != 0);
    const rest = try buildFixture(a, tmp.dir, &.{ "lint", "-Dci-lint=false" });
    // Every other check ran, timed, and no root was compiled for glint, which never ran.
    const ran = std.mem.find(u8, rest.stderr, "phase namespace layout") != null and std.mem.find(u8, rest.stderr, "preflight: phase the hosted jobs' configured builds") != null;
    const typed = std.mem.find(u8, rest.stderr, "phase compiled roots") != null or std.mem.find(u8, rest.stderr, "P007: src/sample.zig:") != null;
    if (!ran or typed or rest.term != .exited or rest.term.exited != 0) std.debug.print("{s}", .{rest.stderr});
    try std.testing.expect(ran and !typed);
    try std.testing.expect(rest.term == .exited and rest.term.exited == 0);
}

test "the compiled roots compile a test two steps share once, and a test of a module the build makes again alike" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const before = try compiledRoots(a, tmp.dir);
    // The same tests again under the tests step: the module the step tests, and one the build
    // makes alike to it.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize }) })).step);
        \\
    );
    try std.testing.expectEqual(before, try compiledRoots(a, tmp.dir));
}

test "the lint reads each part of a suite its build splits by a text option, and names a test it reads as another's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Two test programs of one root, which the text alone tells apart, and the second made again.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    for ([_][]const u8{ "first", "second", "second" }, 0..) |part, at| {
        \\        const chosen = b.addOptions();
        \\        chosen.addOption([]const u8, "name", part);
        \\        const split = b.createModule(.{ .root_source_file = b.path("src/split.zig"), .target = target, .optimize = optimize });
        \\        split.addOptions("part", chosen);
        \\        step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = b.fmt("part-{d}", .{at}), .root_module = split })).step);
        \\    }
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "src/split.zig", .data = "test {\n    if (comptime @import(\"std\").mem.eql(u8, @import(\"part\").name, \"second\")) _ = @import(\"second.zig\");\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/second.zig", .data = "test \"second\" {\n    var byte: u8 = 0;\n    _ = view(&byte);\n}\n" ++ conversion });
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(command.succeeded(formatted));
    const types = try buildFixture(a, tmp.dir, &.{"lint-types"});
    errdefer std.debug.print("{s}", .{types.stderr});
    try std.testing.expect(!command.succeeded(types));
    try std.testing.expect(std.mem.find(u8, types.stderr, "P007: src/second.zig:") != null);
    try std.testing.expect(std.mem.find(u8, types.stderr, "part-2 (src/split.zig) as part-1") != null);
    try std.testing.expect(std.mem.find(u8, types.stderr, "part-1 (src/split.zig) as ") == null);
}

test "the compiled roots wait on no program a test's options name: each path option compiles as a placeholder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A test whose options name a program that compiles and never links: a build that waits on
    // the program fails at its link.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/unlinked.zig", .data = "extern fn preflight_nowhere() void;\npub fn main() void {\n    preflight_nowhere();\n}\n" });
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const unlinked = b.addExecutable(.{ .name = "unlinked", .root_module = b.createModule(.{ .root_source_file = b.path("src/unlinked.zig"), .target = target, .optimize = optimize }) });
        \\    const paths = b.addOptions();
        \\    paths.addOptionPath("program", unlinked.getEmittedBin());
        \\    const runs_program = b.createModule(.{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
        \\    runs_program.addOptions("paths", paths);
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = runs_program })).step);
        \\
    );
    // The roots build: the test's, its module's API and the program's, none waiting on its link.
    _ = try compiledRoots(a, tmp.dir);
}

test "a compiled root and an API doc hold their modules' Zig alone: no library, object, C or framework they link is built or looked for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // As hull's tests link eight C libraries, one of which (harfbuzz's) Zig's own ELF linker
    // never finished reading, so its lint never ended. Nothing the sample links can be built or
    // found, its own C among it: a compile that waits for any of it, or is given it, fails.
    try tmp.dir.createDirPath(io, "src/native");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/native/broken.c", .data = "#error a compile that links nothing waited for a library\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/native/own.c", .data = "#error a compile that links nothing was given its module's C\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/native/prebuilt.a", .data = "no archive\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/binding.zig", .data = "extern fn native_answer() c_int;\nextern fn own_answer() c_int;\nconst naming = @import(\"naming\");\npub fn answer() c_int {\n    return native_answer() + own_answer() + naming.shared_answer();\n}\n" });
    // It names the library its importer links, and links nothing itself.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/naming.zig", .data = "pub extern \"nowhere\" fn shared_answer() c_int;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/bound.zig", .data = "const binding = @import(\"binding\");\ntest \"the library answers\" {\n    _ = binding.answer();\n}\n" });
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const native = b.addLibrary(.{ .name = "native", .linkage = .static, .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }) });
        \\    native.root_module.addCSourceFile(.{ .file = b.path("src/native/broken.c") });
        \\    const part = b.addObject(.{ .name = "part", .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }) });
        \\    part.root_module.addCSourceFile(.{ .file = b.path("src/native/broken.c") });
        \\    const binding = b.addModule("binding", .{ .root_source_file = b.path("src/binding.zig"), .target = target, .optimize = optimize, .link_libc = true });
        \\    binding.addCSourceFile(.{ .file = b.path("src/native/own.c") });
        \\    binding.linkLibrary(native);
        \\    binding.addObject(part);
        \\    binding.addObjectFile(b.path("src/native/prebuilt.a"));
        \\    binding.addImport("naming", b.createModule(.{ .root_source_file = b.path("src/naming.zig"), .target = target, .optimize = optimize }));
        \\    binding.linkSystemLibrary("nowhere", .{});
        \\    binding.linkFramework("Nowhere", .{});
        \\    // The test's module links nothing itself: the one it imports does.
        \\    const bound = b.createModule(.{ .root_source_file = b.path("src/bound.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "binding", .module = binding }} });
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = bound })).step);
        \\
    );
    _ = try compiledRoots(a, tmp.dir);
    _ = try compiledRootsWith(a, tmp.dir, &.{"-Dci-roots-together=true"});
    // The docs publish files git tracks alone.
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "/.zig-cache/\n/zig-pkg\n" });
    try fixtureGit(a, tmp.dir, &.{ "init", "-q" });
    try fixtureGit(a, tmp.dir, &.{ "add", "-A" });
    const docs = try buildFixture(a, tmp.dir, &.{"ci-api-docs"});
    if (!command.succeeded(docs)) std.debug.print("{s}\n", .{docs.stderr});
    try std.testing.expect(command.succeeded(docs));
}

test "the compiled API roots reach a type function's instance as a type: its methods compile where called, as some refuse its arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const source = try tmp.dir.readFileAlloc(io, "src/sample.zig", a, .limited(1 << 20));
    // Two public instances whose methods refuse their arguments where Zig analyzes them: a map
    // whose context holds state, so `init`, `put` and the rest cannot infer it (a package's
    // set of names, folded or not), and a cell whose `add` refuses a type with no arithmetic
    // (as `aegis.Atomic(E).fetchAdd` refuses an enum). Neither method is called, so neither is
    // analyzed in a program; naming each, as the root did, failed its compile.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{
        source,
        \\
        \\pub const Names = std.HashMapUnmanaged([]const u8, void, NameContext, std.hash_map.default_max_load_percentage);
        \\pub const NameContext = struct {
        \\    fold: bool,
        \\    pub fn hash(c: NameContext, key: []const u8) u64 {
        \\        _ = c;
        \\        return std.hash.Wyhash.hash(0, key);
        \\    }
        \\    pub fn eql(c: NameContext, x: []const u8, y: []const u8) bool {
        \\        _ = c;
        \\        return std.mem.eql(u8, x, y);
        \\    }
        \\};
        \\
        \\pub fn Cell(comptime T: type) type {
        \\    return struct {
        \\        value: T,
        \\        pub fn add(cell: *@This(), n: T) void {
        \\            if (@typeInfo(T) != .int) @compileError("add needs a type with arithmetic");
        \\            cell.value += n;
        \\        }
        \\    };
        \\}
        \\pub const Raised = enum(u8) { no, yes };
        \\pub const Flag = Cell(Raised);
        \\
    }) });
    _ = try compiledRoots(a, tmp.dir);
}

test "the compiled API roots share a compile where their files are apart: programs that each make their own copy of a module compile it once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const together = [_][]const u8{"-Dci-roots-together=true"};
    const before = try compiledRootsWith(a, tmp.dir, &together);
    const apart = try compiledRoots(a, tmp.dir);
    // Programs that each make their own copy of one library, beside each other, as relic's
    // helpers and examples each make their own relic: the copies alike are one module, so the
    // programs join the sample's compile, its files none of theirs.
    try tmp.dir.createDirPath(io, "src/tools");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/lib.zig", .data = "pub fn twice(n: u32) u32 {\n    return n * 2;\n}\n" });
    for ([_][]const u8{ "one", "two", "three", "four" }) |name| {
        // The last two each import one file by path, which one compile cannot hold for both.
        const shared = if (std.mem.eql(u8, name, "three") or std.mem.eql(u8, name, "four")) "pub const shared = @import(\"shared.zig\");\n" else "";
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("src/tools/{s}.zig", .{name}), .data = try a.print("pub const lib = @import(\"lib\");\n{s}pub fn main() void {{}}\n", .{shared}) });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "src/tools/shared.zig", .data = "pub fn answer() u32 {\n    return 42;\n}\n" });
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    for ([_][]const u8{ "one", "two", "three", "four" }) |tool| {
        \\        const copy = b.createModule(.{ .root_source_file = b.path("src/lib.zig"), .target = target, .optimize = optimize });
        \\        step.dependOn(&b.addExecutable(.{ .name = tool, .root_module = b.createModule(.{ .root_source_file = b.path(b.fmt("src/tools/{s}.zig", .{tool})), .target = target, .optimize = optimize, .imports = &.{.{ .name = "lib", .module = copy }} }) }).step);
        \\    }
        \\
    );
    // The sample's API is two compiles, its module's and its hardened tests', a test build's: one,
    // two and three join the first, and four, which reaches the file three reaches, is one of its
    // own. Had it joined three's, Zig would refuse the compile ("files must belong to only one
    // module"); in the tests' it would be compiled as a test build, which no build of it is.
    try std.testing.expectEqual(before + 1, try compiledRootsWith(a, tmp.dir, &together));
    // Without the lint's option, a compile each, as a build that never lints keeps them.
    try std.testing.expectEqual(apart + 4, try compiledRoots(a, tmp.dir));
}

test "the compiled roots reach the package's own module as it is: a module an import reaches back, with a flag of its own, is never made again over its file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // As aegis's tests run in its own module, with shakedown importing it back and its thread
    // sanitizer set off: the API docs' compile made the module again over its file, without
    // the flag, so the roots held two modules of src/root.zig ("file exists in modules
    // 'reached0' and 'aegis'").
    try tmp.dir.writeFile(io, .{ .sub_path = "src/back.zig", .data = "pub const sample = @import(\"preflight_sample\");\n" });
    const source = try tmp.dir.readFileAlloc(io, "src/sample.zig", a, .limited(1 << 20));
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ source, "\npub const back = @import(\"back\");\n" }) });
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n",
        \\    const tests = b.addTest(.{ .root_module = module });
        \\    module.sanitize_thread = false;
        \\    const back = b.createModule(.{ .root_source_file = b.path("src/back.zig"), .target = target, .optimize = optimize });
        \\    back.addImport("preflight_sample", module);
        \\    module.addImport("back", back);
        \\
    );
    _ = try compiledRootsWith(a, tmp.dir, &.{"-Dci-roots-together=true"});
}

test "the compiled roots join the step a build gives glint its own roots by, none in another's place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const alone = try compiledRoots(a, tmp.dir);
    // As glint's `addCompiledRoots` leaves the step: its first root, numbered 0.
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n",
        \\    const tests = b.addTest(.{ .root_module = module });
        \\    const own = b.step("compiled-roots", "The package's own roots");
        \\    own.dependOn(&b.addInstallFileWithDir(b.addWriteFiles().add("own.o", "own"), .{ .custom = "compiled-roots" }, "0-own.o").step);
        \\
    );
    try std.testing.expectEqual(alone + 1, try compiledRoots(a, tmp.dir));
}

test "two lints of one package at once each read compiled roots of their own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The step of the roots waits, in the lint told to, until the other lint has ended.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/wait.zig", .data =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    const io = init.io;
        \\    if (init.environ_map.get("SAMPLE_WAITS") == null) return;
        \\    const cwd = std.Io.Dir.cwd();
        \\    try cwd.writeFile(io, .{ .sub_path = "started", .data = "" });
        \\    for (0..12000) |_| {
        \\        if (cwd.access(io, "go", .{})) |_| return else |_| try std.Io.sleep(io, .fromMilliseconds(20), .awake);
        \\    }
        \\    return error.NeverTold;
        \\}
        \\
    });
    // As glint's `addCompiledRoots` leaves the step, before the gate joins it.
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n",
        \\    const tests = b.addTest(.{ .root_module = module });
        \\    const waits = b.addRunArtifact(b.addExecutable(.{ .name = "wait", .root_module = b.createModule(.{ .root_source_file = b.path("ci/wait.zig"), .target = b.graph.host }) }));
        \\    waits.setCwd(b.path("."));
        \\    waits.has_side_effects = true;
        \\    b.step("compiled-roots", "The package's own roots").dependOn(&waits.step);
        \\
    );
    const format = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(command.succeeded(format));
    var second_env = try std.testing.environ.createMap(a);
    defer second_env.deinit();
    _ = second_env.swapRemove("GITHUB_STEP_SUMMARY");
    try second_env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    var first_env = try second_env.clone(a);
    defer first_env.deinit();
    try first_env.put("SAMPLE_WAITS", "true");
    const argv = try fixtureBuild(a, &.{"lint-types"});
    // The waiting lint allocates on its own thread, so not from this test's arena.
    var apart = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer apart.deinit();
    var waiting = try io.concurrent(buildThenTell, .{ apart.allocator(), io, seam.Command{ .argv = argv, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &first_env }, tmp.dir });
    defer if (waiting.cancel(io)) |_| {} else |_| {};
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(240), .clock = .awake });
    while (true) {
        if (tmp.dir.access(io, "started", .{})) |_| break else |err| if (err != error.FileNotFound) return err;
        if (tmp.dir.access(io, "ended", .{})) |_| {
            std.debug.print("{s}\n", .{(try waiting.await(io)).stderr});
            return error.FirstNeverReachedItsRoots;
        } else |err| if (err != error.FileNotFound) return err;
        if (std.Io.Clock.Timestamp.compare(.now(io, .awake), .gte, deadline)) return error.FirstNeverStarted;
        try std.Io.sleep(io, .fromMilliseconds(20), .awake);
    }
    // A file beside the waiting lint's roots: there while they are.
    const roots = try rootsOf(a, tmp.dir);
    try std.testing.expectEqual(1, roots.len);
    const beside = try std.Io.Dir.path.join(a, &.{ roots[0], "beside" });
    try tmp.dir.writeFile(io, .{ .sub_path = beside, .data = "" });
    const second = try seam.build(a, io, .{ .argv = argv, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &second_env });
    const kept = tmp.dir.access(io, beside, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
    const first = try waiting.await(io);
    for ([_]seam.Ran{ first, second }) |result| {
        if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
        try std.testing.expect(command.succeeded(result));
    }
    try kept;
    // Each removed its own.
    try std.testing.expectEqual(0, (try rootsOf(a, tmp.dir)).len);
}

/// `seam.build`, and the file `ended` in `dir` once it has.
fn buildThenTell(a: std.mem.Allocator, io: std.Io, build: seam.Command, dir: std.Io.Dir) !seam.Ran {
    const ran = seam.build(a, io, build);
    try dir.writeFile(io, .{ .sub_path = "ended", .data = "" });
    return ran;
}

/// The directories in the cache of the package `dir` that a lint installs its compiled roots in.
fn rootsOf(a: std.mem.Allocator, dir: std.Io.Dir) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ ".zig-cache", ".zig-cache/tmp" }) |parent| {
        var held = dir.openDir(std.testing.io, parent, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer held.close(std.testing.io);
        var listed = held.iterate();
        while (try listed.next(std.testing.io)) |entry| if (entry.kind == .directory and std.mem.startsWith(u8, entry.name, "compiled-roots")) try found.append(a, try std.Io.Dir.path.join(a, &.{ parent, entry.name }));
    }
    return found.items;
}

test "the compiled roots compile a module that links libc with libc: the module's own flags, never a copy's without them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // As conduit's module links libc and its root refuses to compile without it: the API docs'
    // copy of the module dropped `link_libc`, and the root compiled from it failed ("conduit
    // requires libc on POSIX").
    const source = try tmp.dir.readFileAlloc(io, "src/sample.zig", a, .limited(1 << 20));
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ source, "\ncomptime {\n    if (!@import(\"builtin\").link_libc) @compileError(\"the sample needs libc\");\n}\n" }) });
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n",
        \\    const tests = b.addTest(.{ .root_module = module });
        \\    module.link_libc = true;
        \\
    );
    _ = try compiledRootsWith(a, tmp.dir, &.{"-Dci-roots-together=true"});
}

test "the compiled roots keep the libc a module has through a library it links alone, at any depth, and give a program without libc none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // As a program that has libc through its package's own C library: no module of its own asks for
    // it, and Zig links it for the whole compile. The roots leave the library out, and said of
    // `std.c.getenv` that libc must be asked for. The library here has it through another in turn.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/binding.zig", .data = "const std = @import(\"std\");\n\npub fn home() bool {\n    return std.c.getenv(\"HOME\") != null;\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/reader.zig", .data = "pub fn main() void {\n    _ = @import(\"binding\").home();\n}\n" });
    // One with no libc in the build, whose code says so: it shares no compile with one that has it.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/alone.zig", .data = "comptime {\n    if (@import(\"builtin\").link_libc) @compileError(\"the program links no libc\");\n}\n\npub fn main() void {}\n" });
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const inner = b.addLibrary(.{ .name = "inner", .linkage = .static, .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }) });
        \\    const outer = b.addLibrary(.{ .name = "outer", .linkage = .static, .root_module = b.createModule(.{ .target = target, .optimize = optimize }) });
        \\    outer.root_module.linkLibrary(inner);
        \\    const binding = b.createModule(.{ .root_source_file = b.path("src/binding.zig"), .target = target, .optimize = optimize });
        \\    binding.linkLibrary(outer);
        \\    const reader = b.createModule(.{ .root_source_file = b.path("src/reader.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "binding", .module = binding }} });
        \\    b.installArtifact(b.addExecutable(.{ .name = "reader", .root_module = reader }));
        \\    b.installArtifact(b.addExecutable(.{ .name = "alone", .root_module = b.createModule(.{ .root_source_file = b.path("src/alone.zig"), .target = target, .optimize = optimize }) }));
        \\
    );
    _ = try compiledRoots(a, tmp.dir);
    _ = try compiledRootsWith(a, tmp.dir, &.{"-Dci-roots-together=true"});
}

test "the compiled API roots name a test file's declarations in a test build, where alone its code compiles, and a program's in none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A test file with a public helper nothing calls here, as one another test file imports: no
    // build but a test's holds it, and `std.testing.io` is a compile error in any other.
    const helper = "const std = @import(\"std\");\n\npub fn pause() !void {\n    try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);\n}\n\ntest \"one\" {}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "src/device_test.zig", .data = helper });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/tool.zig", .data = "pub fn main() void {\n    if (@import(\"builtin\").is_test) @compileError(\"a program is no test\");\n}\n" });
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "device", .root_module = b.createModule(.{ .root_source_file = b.path("src/device_test.zig"), .target = target, .optimize = optimize }) })).step);
        \\    b.installArtifact(b.addExecutable(.{ .name = "tool", .root_module = b.createModule(.{ .root_source_file = b.path("src/tool.zig"), .target = target, .optimize = optimize }) }));
        \\
    );
    _ = try compiledRoots(a, tmp.dir);
    _ = try compiledRootsWith(a, tmp.dir, &.{"-Dci-roots-together=true"});
    // The helper is compiled there, and not left out: what is wrong in it fails the roots.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/device_test.zig", .data = try std.mem.concat(a, u8, &.{ helper, "\npub fn named() void {\n    if (@import(\"builtin\").is_test) @compileError(\"named in a test build\");\n}\n" }) });
    const built = try buildFixture(a, tmp.dir, &.{ "compiled-roots", "-Dtarget=x86_64-linux", "--prefix", "roots" });
    errdefer std.debug.print("{s}", .{built.stderr});
    try std.testing.expect(!command.succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "error: named in a test build") != null);
}

test "lint-types names each system whose code does not all compile, with its first error: a note where ci/workflow.json names no such x86_64 target, and the lint's end where it does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/metal.zig", .data = "comptime {\n    @compileError(\"only an arm64 Mac draws\");\n}\n" });
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    if (target.result.os.tag == .macos) _ = b.addModule("metal", .{ .root_source_file = b.path("src/metal.zig"), .target = target, .optimize = .debug });
        \\
    );
    const first = "The first error: ";
    for ([_]struct { workflow: []const u8, passes: bool, said: []const u8 }{
        .{ .workflow = "{\"systems\": [\"x86_64-linux\", \"aarch64-macos\"]}\n", .passes = true, .said = "lint: some code of macos alone has no types, " },
        .{ .workflow = "{\"targets\": [\"x86_64-macos\"], \"systems\": [\"x86_64-linux\", \"aarch64-macos\"]}\n", .passes = false, .said = "lint: the package does not all compile for macos on x86_64, " },
    }) |expected| {
        try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = expected.workflow });
        const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
        try std.testing.expect(formatted.term == .exited and formatted.term.exited == 0);
        const types = try buildFixture(a, tmp.dir, &.{ "lint-types", "-Dci-release" });
        errdefer std.debug.print("{s}", .{types.stderr});
        const at = std.mem.find(u8, types.stderr, expected.said) orelse return error.TestExpectedSystem;
        const line = types.stderr[at .. std.mem.findScalarPos(u8, types.stderr, at, '\n') orelse types.stderr.len];
        const why = line[(std.mem.find(u8, line, first) orelse return error.TestExpectedError) + first.len ..];
        try std.testing.expect(std.mem.find(u8, why, "metal.zig:2:5: error: only an arm64 Mac draws") != null);
        try std.testing.expectEqual(expected.passes, command.succeeded(types));
    }
}

test "the compiled API roots never share a compile between two modules of one written file: steps alike write one file, which Zig refuses two modules of a compile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Two programs, each with its own module written alike by a step of its own, each module
    // with an include path, as ztreesitter's grammars link their C: two modules, never alike,
    // whose one file Zig's cache writes once ("file exists in modules 'grammars' and
    // 'grammars0'" where the programs' API roots shared a compile).
    try tmp.dir.createDirPath(io, "src/tools");
    for ([_][]const u8{ "one", "two" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("src/tools/{s}.zig", .{name}), .data = "pub const grammars = @import(\"grammars\");\npub fn main() void {}\n" });
    }
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    for ([_][]const u8{ "one", "two" }) |tool| {
        \\        const grammars = b.createModule(.{ .root_source_file = b.addWriteFiles().add("grammars.zig", "pub const list = [_]u8{};\n"), .target = target, .optimize = optimize });
        \\        grammars.addIncludePath(b.path("src"));
        \\        step.dependOn(&b.addExecutable(.{ .name = tool, .root_module = b.createModule(.{ .root_source_file = b.path(b.fmt("src/tools/{s}.zig", .{tool})), .target = target, .optimize = optimize, .imports = &.{.{ .name = "grammars", .module = grammars }} }) }).step);
        \\    }
        \\
    );
    _ = try compiledRootsWith(a, tmp.dir, &.{"-Dci-roots-together=true"});
}

/// How many objects the fixture's `compiled-roots` step installs, configured for
/// x86_64 Linux as the lint configures it.
fn compiledRoots(a: std.mem.Allocator, dir: std.Io.Dir) !usize {
    return compiledRootsWith(a, dir, &.{});
}

/// `compiledRoots` with build options `options` too.
fn compiledRootsWith(a: std.mem.Allocator, dir: std.Io.Dir, options: []const []const u8) !usize {
    const io = std.testing.io;
    const prefix = try dir.realPathFileAlloc(io, ".", a);
    const installed = try std.Io.Dir.path.join(a, &.{ prefix, "roots" });
    const argv = try std.mem.concat(a, []const u8, &.{ &.{ "compiled-roots", "-Dtarget=x86_64-linux" }, options, &.{ "--prefix", installed } });
    const built = try buildFixture(a, dir, argv);
    if (built.term != .exited or built.term.exited != 0) std.log.err("the compiled roots did not build; it printed:\n{s}", .{built.stderr});
    try std.testing.expect(built.term == .exited and built.term.exited == 0);
    var roots = try dir.openDir(io, "roots/compiled-roots", .{ .iterate = true });
    defer roots.close(io);
    var count: usize = 0;
    var listing = roots.iterate();
    while (try listing.next(io)) |entry| count += @intFromBool(entry.kind == .file);
    try dir.deleteTree(io, "roots");
    return count;
}

test "the compiled roots hold no module the package exports for another target: one for this host and one for another CPU are left out and named, and a build for no x86_64 system is refused by name before a root compiles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    for ([_][]const u8{ "src/hosted.zig", "src/wide.zig" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "/// How many bytes a word has.\npub fn width() usize {\n    return @sizeOf(usize);\n}\n" });
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    _ = b.addModule("hosted", .{ .root_source_file = b.path("src/hosted.zig"), .target = b.graph.host, .optimize = .debug });
        \\    _ = b.addModule("wide", .{ .root_source_file = b.path("src/wide.zig"), .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux }), .optimize = .debug });
        \\
    );
    // On an x86_64 Linux host the host's module is the configured system's, and read.
    const linux_host = builtin.target.cpu.arch == .x86_64 and builtin.target.os.tag == .linux;
    const types = try buildFixture(a, tmp.dir, &.{"lint-types"});
    {
        errdefer std.debug.print("the lint:\n{s}\n", .{types.stderr});
        try std.testing.expect(command.succeeded(types));
        try std.testing.expect(std.mem.find(u8, types.stderr, "typed on no host: wide (src/wide.zig, aarch64-linux)") != null);
        try std.testing.expectEqual(!linux_host, std.mem.find(u8, types.stderr, "lint: 1 host-chosen tool root (hosted) is typed only on an x86_64-linux host") != null);
    }
    // The step by itself: for this host's own code, and for another CPU's.
    const refused = "compiled-roots: a root is x86_64 code of one system, the code glint reads, and this build is for another CPU or, with no -Dtarget, for this ";
    for ([_]struct { target: []const []const u8, roots: bool }{
        .{ .target = &.{"-Dtarget=x86_64-linux"}, .roots = true },
        .{ .target = &.{}, .roots = linux_host },
        .{ .target = &.{"-Dtarget=aarch64-linux"}, .roots = false },
    }) |given| {
        const made = try buildFixture(a, tmp.dir, try std.mem.concat(a, []const u8, &.{ &.{ "compiled-roots", "--prefix", "roots" }, given.target }));
        errdefer std.debug.print("the step with {any}:\n{s}\n", .{ given.target, made.stderr });
        try std.testing.expectEqual(given.roots, command.succeeded(made));
        try std.testing.expectEqual(!given.roots, std.mem.find(u8, made.stderr, refused) != null);
        if (given.roots) try tmp.dir.access(io, "roots/compiled-roots", .{}) else try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "roots/compiled-roots", .{}));
        try tmp.dir.deleteTree(io, "roots");
    }
}

test "a prebuilt preflight lists what the API roots leave unnamed in one cached run for the roots that reach the same files, and again when a source changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    const given: []const []const u8 = if (held_checks == null) &.{try a.print("-Dci-checks={s}", .{program})} else &.{};
    const argv = try fixtureBuild(a, try std.mem.concat(a, []const u8, &.{ &.{ "compiled-roots", "-Dtarget=x86_64-linux", "--prefix", "roots", "--summary", "all" }, given }));
    const job: seam.Command = .{ .argv = argv, .cwd = .{ .dir = .of(tmp.dir) } };
    // Two modules over one file, in two modes: two API roots that reach the same files.
    const made_first = "const tests = b.addTest(.{ .root_module = module });\n";
    try edit(a, tmp.dir, "build.zig", made_first, made_first ++
        \\    for ([_]std.lang.Optimize{ .debug, .safe }) |mode| _ = b.addModule(b.fmt("twin_{t}", .{mode}), .{ .root_source_file = b.path("src/twin.zig"), .target = target, .optimize = mode });
        \\
    );
    var first = true;
    for ([_][]const u8{ "first_poisoned", "second_poisoned" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = "src/twin.zig", .data = try a.print("/// Gone.\npub const {s} = @compileError(\"gone\");\n", .{name}) });
        // Listed anew, or the API root would name the declaration and not compile.
        const made = try seam.build(a, io, job);
        errdefer std.debug.print("{s}", .{made.stderr});
        try std.testing.expect(command.succeeded(made));
        // One listing between the two, which the summary names again at the second; every other
        // root's files are its own, and once made its listing is cached.
        try std.testing.expectEqual(1, std.mem.count(u8, made.stderr, "(poisoned.zig) ("));
        const listed = std.mem.count(u8, made.stderr, "(poisoned.zig) success");
        try std.testing.expect(if (first) listed >= 1 else listed == 1);
        first = false;
        // Zig's cache trusts no time as new as its own entry, and compares the file's contents
        // instead; for a file given as an argument Zig 0.17.1 compares them with nothing
        // (`checkInputPath`, lib/std/Build/Cache.zig) and runs the step again. So a listing given
        // the options file this build wrote may run once more, to the same names, and the build
        // after that finds every listing done.
        const listed_again = "(poisoned.zig) success";
        const after = try seam.build(a, io, job);
        errdefer std.debug.print("{s}", .{after.stderr});
        try std.testing.expect(command.succeeded(after));
        const again = if (std.mem.find(u8, after.stderr, listed_again) == null) after else try seam.build(a, io, job);
        errdefer std.debug.print("{s}", .{again.stderr});
        try std.testing.expect(command.succeeded(again));
        // Where one runs even so: what its depfile told Zig's cache, and whether each file it
        // names is there.
        if (std.mem.find(u8, again.stderr, listed_again) != null) std.debug.print("{s}", .{try listings(a, io, try tmp.dir.realPathFileAlloc(io, ".", a))});
        try std.testing.expectEqual(0, std.mem.count(u8, again.stderr, listed_again));
        try std.testing.expect(std.mem.find(u8, again.stderr, "(poisoned.zig) cached") != null);
    }
}

/// Each depfile a listing of the fixture at `at` wrote in the fixtures' cache, and whether each
/// file it names exists: what the cache reads to take the listing as done.
fn listings(a: std.mem.Allocator, io: std.Io, at: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var outputs = try std.Io.Dir.cwd().openDir(io, try std.Io.Dir.path.join(a, &.{ try fixtureCache(a), "o" }), .{ .iterate = true });
    defer outputs.close(io);
    var each = outputs.iterate();
    while (try each.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const text = seam.packageFile(io, outputs, try std.Io.Dir.path.join(a, &.{ entry.name, "poisoned.d" }), a) catch |err| switch (err) {
            // An output of another step: no listing.
            error.FileNotFound => continue,
            else => return err,
        };
        if (std.mem.find(u8, text, at) == null) continue;
        try out.writer.print("o/{s}/poisoned.d:\n{s}\n", .{ entry.name, text });
        var lines = std.mem.splitScalar(u8, text, '\n');
        _ = lines.first();
        while (lines.next()) |line| {
            const path = std.mem.trim(u8, std.mem.trimEnd(u8, line, " \\\r"), " ");
            if (path.len == 0) continue;
            if (std.Io.Dir.cwd().statFile(io, path, .{})) |stat| {
                try out.writer.print("  {s}: {d} bytes\n", .{ path, stat.size });
            } else |err| try out.writer.print("  {s}: {t}\n", .{ path, err });
        }
    }
    return out.written();
}

/// How many sites of `rule` the lint said no compiled root holds, 0 where it named none.
fn notReached(stderr: []const u8, rule: []const u8) usize {
    const said = "preflight: glint: not reached (no compiled root holds them): ";
    const start = (std.mem.find(u8, stderr, said) orelse return 0) + said.len;
    const line = stderr[start .. std.mem.findScalarPos(u8, stderr, start, '\n') orelse stderr.len];
    var counts = std.mem.splitSequence(u8, line, ", ");
    while (counts.next()) |count| {
        var parts = std.mem.splitScalar(u8, count, ' ');
        if (!std.mem.eql(u8, parts.first(), rule)) continue;
        return std.fmt.parseInt(usize, parts.rest(), 10) catch 0;
    }
    return 0;
}

test "lint refuses by name a build with no target option, which cannot compile the tests for x86_64-linux" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The build compiles for the host alone: no -Dtarget configures it for x86_64-linux.
    try edit(a, tmp.dir, "build.zig", "b.standardTargetOptions(.{})", "b.graph.host");
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(formatted.term == .exited and formatted.term.exited == 0);
    const linted = try buildFixture(a, tmp.dir, &.{"lint"});
    const refused = std.mem.find(u8, linted.stderr, "lint: glint's types come from the tests compiled for each system the package declares (the build configured with -Dtarget=x86_64-linux, and so on), and the build declares no target option: declare one with `b.standardTargetOptions(.{})` and build the tests for it") != null;
    if (!refused) std.debug.print("{s}", .{linted.stderr});
    try std.testing.expect(refused);
    try std.testing.expect(linted.term != .exited or linted.term.exited != 0);
}

test "lint names once a selected file no module of the build compiles, where it imports a module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Built by some other build, as a test machine's first process is: none of this one's modules.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/elsewhere.zig", .data = "const other = @import(\"other\");\nconst more = @import(\"more\");\npub fn f() u32 {\n    return other.value + more.value;\n}\n" });
    // Declared to the layer check, which runs first, so what fails is glint's reading of it.
    try edit(a, tmp.dir, "ci/layers.zig", ".except_targets = &.{ \"std\", \"builtin\" }", ".except_targets = &.{ \"std\", \"builtin\", \"other\", \"more\" }");
    try edit(a, tmp.dir, "ci/layers.zig", "&.{\"src/sample.zig\"} }", "&.{ \"src/sample.zig\", \"src/elsewhere.zig\" } }");
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(formatted.term == .exited and formatted.term.exited == 0);
    const linted = try buildFixture(a, tmp.dir, &.{"lint"});
    try std.testing.expect(linted.term == .exited and linted.term.exited != 0);
    const said = "src/elsewhere.zig: no module of this build compiles it, so `other` and every module it imports have no binding to read";
    if (std.mem.find(u8, linted.stderr, said) == null) std.debug.print("{s}", .{linted.stderr});
    // Once for the file, naming its cause; glint refuses each import it could not read beside it.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, linted.stderr, said));
}

test "the lint reads each target's build with the options its entry gives: a module only those add is read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const made = "const tests = b.addTest(.{ .root_module = module });\n";
    try edit(a, tmp.dir, "build.zig", made, made ++
        \\    if (b.option(bool, "extra", "Build the extra module") orelse false) {
        \\        const extra = b.createModule(.{ .root_source_file = b.path("src/extra.zig"), .target = target, .optimize = optimize });
        \\        extra.addImport("preflight_sample", module);
        \\        b.getInstallStep().dependOn(&b.addObject(.{ .name = "extra", .root_module = extra }).step);
        \\    }
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "src/extra.zig", .data = "const sample = @import(\"preflight_sample\");\n\npub fn twice(n: u32) u32 {\n    return sample.sum(n, n);\n}\n" });
    try edit(a, tmp.dir, "ci/layers.zig", "&.{\"src/sample.zig\"} }", "&.{ \"src/sample.zig\", \"src/extra.zig\" } }");
    try edit(a, tmp.dir, "ci/layers.zig", ".except_targets = &.{ \"std\", \"builtin\" }", ".except_targets = &.{ \"std\", \"builtin\", \"preflight_sample\" }");
    // Every option value the build declares is listed, measured or not, as the lint requires.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/preflight.lock.json", .data = "{\"schema_version\": 1, \"measured\": {\"options_seconds\": {\"extra=true\": null, \"extra=false\": null}}}" });
    // With no target that asks for it, the file is no build's; with one, it is that build's.
    for ([_]struct { []const u8, usize }{
        .{ "{\"targets\": [\"x86_64-linux-musl\"]}\n", 1 },
        .{ "{\"targets\": [{\"target\": \"x86_64-linux-musl\", \"args\": [\"-Dextra=true\"]}]}\n", 0 },
    }) |case| {
        const workflow, const refused = case;
        try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = workflow });
        const linted = try lintFixture(a, tmp.dir);
        errdefer std.debug.print("{s}{s}", .{ workflow, linted.stderr });
        try std.testing.expect(std.mem.find(u8, linted.stderr, "could not be configured") == null);
        try std.testing.expectEqual(refused, std.mem.count(u8, linted.stderr, "src/extra.zig: no module of this build compiles it"));
    }
}

test "the lint fails where the build for a system the package runs on cannot be configured, and names the key for one that system alone builds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{\"systems\": [\"x86_64-linux\", \"aarch64-macos\", \"x86_64-windows\", \"x86_64-macos\"]}\n" });
    try edit(a, tmp.dir, "build.zig", "    preflight.addCi(b, b, .{", refused_elsewhere ++ "    preflight.addCi(b, b, .{");
    const linted = try lintFixture(a, tmp.dir);
    errdefer std.debug.print("{s}\n", .{linted.stderr});
    try std.testing.expect(!command.succeeded(linted));
    try std.testing.expect(std.mem.find(u8, linted.stderr, "lint: the build for " ++ elsewhere ++ ", a system the package runs on, could not be configured") != null);
    try std.testing.expect(std.mem.find(u8, linted.stderr, "{\"target\": \"" ++ elsewhere ++ "\", \"built_on\": \"" ++ elsewhere ++ "\"}") != null);
}

test "the lint judges the package and not a run's selection: under -Dsuite=quick it reads the build at the package's defaults and reports as it does without" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // relic's quick suite: an option of the package's selecting the tests a run builds, whose
    // quick selection leaves out a test root, and the file of the package's only it compiles.
    try edit(a, tmp.dir, "build.zig",
        \\    const step = b.step("test", "Run the sample tests");
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    b.step("check", "Compile the sample").dependOn(&tests.step);
        \\
    ,
        \\    const step = b.step("test", "Run the sample tests");
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const check = b.step("check", "Compile the sample");
        \\    check.dependOn(&tests.step);
        \\    if ((b.option(enum { whole, quick }, "suite", "The tests a run selects") orelse .whole) == .whole) {
        \\        const whole = b.createModule(.{ .root_source_file = b.path("src/whole.zig"), .target = target, .optimize = optimize });
        \\        whole.addImport("preflight_sample", module);
        \\        const whole_tests = b.addTest(.{ .name = "whole", .root_module = whole });
        \\        step.dependOn(&b.addRunArtifact(whole_tests).step);
        \\        check.dependOn(&whole_tests.step);
        \\    }
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "src/whole.zig", .data = "const std = @import(\"std\");\nconst sample = @import(\"preflight_sample\");\n\ntest \"the whole suite's sum\" {\n    try std.testing.expectEqual(7, sample.sum(3, 4));\n}\n" });
    try edit(a, tmp.dir, "ci/layers.zig", "&.{\"src/sample.zig\"} }", "&.{ \"src/sample.zig\", \"src/whole.zig\" } }");
    try edit(a, tmp.dir, "ci/layers.zig", ".except_targets = &.{ \"std\", \"builtin\" }", ".except_targets = &.{ \"std\", \"builtin\", \"preflight_sample\" }");
    // Every option value the build declares is listed, measured or not, as the lint requires.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/preflight.lock.json", .data = "{\"schema_version\": 1, \"measured\": {\"options_seconds\": {\"suite=whole\": null, \"suite=quick\": null}}}" });
    const whole = try lintFixture(a, tmp.dir);
    if (!command.succeeded(whole)) std.debug.print("{s}", .{whole.stderr});
    try std.testing.expect(command.succeeded(whole));
    // The quick run's lint read a build whose roots leave src/whole.zig out: glint found it in
    // no module, and the lint failed a package the whole run passes.
    const quick = try lintFixtureWith(a, tmp.dir, &.{"-Dsuite=quick"});
    if (!command.succeeded(quick)) std.debug.print("{s}", .{quick.stderr});
    try std.testing.expect(command.succeeded(quick));
    try std.testing.expect(std.mem.find(u8, quick.stderr, "no module of this build compiles it") == null);
    try std.testing.expectEqualStrings(try findingLines(a, whole.stderr), try findingLines(a, quick.stderr));
}

/// What a lint reports of the package: its output less the phases' timings and the lines that name
/// a build silent for a while, which differ between runs.
fn findingLines(a: std.mem.Allocator, output: []const u8) ![]const u8 {
    var kept: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, output, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "phase") != null) continue;
        if (std.mem.find(u8, line, "` has printed nothing for ") != null) continue;
        try kept.appendSlice(a, line);
        try kept.append(a, '\n');
    }
    return kept.items;
}

test "the namespace layout leaves out a file the build roots a module at: a directory of module roots needs no entry, files it imports still do" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // spectra's kernels: a module each, built with the CPU features its instructions need,
    // imported by its module's name, sharing a directory and a name's prefix and no namespace.
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n",
        \\    module.addImport("kernel_wide", b.createModule(.{ .root_source_file = b.path("src/kernels/x86_wide.zig"), .target = target }));
        \\    module.addImport("kernel_narrow", b.createModule(.{ .root_source_file = b.path("src/kernels/x86_narrow.zig"), .target = target }));
        \\    const tests = b.addTest(.{ .root_module = module });
        \\
    );
    try tmp.dir.createDirPath(io, "src/kernels");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/kernels/x86_wide.zig", .data = "pub const lanes: u32 = 32;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/kernels/x86_narrow.zig", .data = "pub const lanes: u32 = 16;\n" });
    const source = try aegis.own.readFile(io, tmp.dir, "src/sample.zig", a, .fromRaw(1024 * 1024));
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ source, "\ntest \"each kernel's lanes\" {\n    try @import(\"std\").testing.expect(@import(\"kernel_wide\").lanes > @import(\"kernel_narrow\").lanes);\n}\n" }) });
    try edit(a, tmp.dir, "ci/layers.zig", ".except_targets = &.{ \"std\", \"builtin\" }", ".except_targets = &.{ \"std\", \"builtin\", \"kernel_wide\", \"kernel_narrow\" }");
    try edit(a, tmp.dir, "ci/layers.zig", "&.{\"src/sample.zig\"} }", "&.{ \"src/sample.zig\", \"src/kernels/*.zig\" } }");
    // Without glint: the layout is a check beside it, which needs none of its compiled roots.
    const roots = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    if (!command.succeeded(roots)) std.debug.print("{s}", .{roots.stderr});
    try std.testing.expect(command.succeeded(roots));
    // Two files the wide kernel imports by path are a namespace of that directory's, as before.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/kernels/x86_wide.zig", .data = "pub const lanes: u32 = @import(\"scan.zig\").width + @import(\"table.zig\").width;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/kernels/scan.zig", .data = "pub const width: u32 = 16;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/kernels/table.zig", .data = "pub const width: u32 = 16;\n" });
    const members = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    try std.testing.expect(!command.succeeded(members));
    if (std.mem.find(u8, members.stderr, "src/kernels: namespace has 2 files; give it one adjacent kernels.zig entry") == null) std.debug.print("{s}", .{members.stderr});
    try std.testing.expect(std.mem.find(u8, members.stderr, "src/kernels: namespace has 2 files; give it one adjacent kernels.zig entry") != null);
    // Under the directory's own name the root is its entry.
    try tmp.dir.rename("src/kernels/x86_wide.zig", tmp.dir, "src/kernels/kernels.zig", io);
    try edit(a, tmp.dir, "build.zig", "src/kernels/x86_wide.zig", "src/kernels/kernels.zig");
    const entry = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    if (std.mem.find(u8, entry.stderr, "namespace has") != null) std.debug.print("{s}", .{entry.stderr});
    try std.testing.expect(std.mem.find(u8, entry.stderr, "namespace has") == null);
    try std.testing.expect(command.succeeded(entry));
}

test "a run of the tests that is no test and never ends is ended at its bound, failing by its step and command, one that makes a module's source too; a bound naming no run is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // An example the tests run that never ends, as blackbox's example spun 45 hours.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const hang = b.addExecutable(.{ .name = "hang", .root_module = b.createModule(.{ .root_source_file = b.path("src/hang.zig"), .target = target }) });
        \\    const spins = b.addRunArtifact(hang);
        \\    spins.addArg("--spin");
        \\    step.dependOn(&spins.step);
        \\
    );
    try edit(a, tmp.dir, "build.zig", "        .tests = step,\n", "        .tests = step,\n        .run_bounds = &.{.{ .step = \"run exe hang\", .limit = .fromSeconds(2), .reason = \"the bound under test\" }},\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/hang.zig", .data =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    try std.Io.File.stderr().writeStreamingAll(init.io, "spinning on the example's last step\n");
        \\    while (true) try init.io.sleep(.fromSeconds(1), .awake);
        \\}
        \\
    });
    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    const hung = try buildFixture(a, tmp.dir, &.{ "test", "-Dci-lint=false" });
    const took = started.untilNow(io).raw;
    // 2000 ms, or that times a sanitizer's or an emulator's slowdown, as the tests' bound.
    const named = "preflight: watchdog: `run exe hang` made no progress for ";
    // The command as it ran: the program by its file's name, which on Windows ends in `.exe`.
    const spun = if (builtin.target.os.tag == .windows) "hang.exe --spin" else "hang --spin";
    const last = "its last line: spinning on the example's last step";
    const said = !command.succeeded(hung) and for ([_][]const u8{ named, "; it runs ", spun, last }) |part| {
        if (std.mem.find(u8, hung.stderr, part) == null) break false;
    } else true;
    // What the run said, whenever it is not what the test expects.
    if (!said) std.debug.print("{s}", .{hung.stderr});
    try std.testing.expect(!command.succeeded(hung));
    try std.testing.expect(std.mem.find(u8, hung.stderr, named) != null);
    try std.testing.expect(std.mem.find(u8, hung.stderr, "; it runs ") != null);
    try std.testing.expect(std.mem.find(u8, hung.stderr, spun) != null);
    try std.testing.expect(std.mem.find(u8, hung.stderr, last) != null);
    // Ended at its bound, not the test's watchdog's.
    try std.testing.expect(took.toSeconds() < 240);
    // A generator, which the tests wait for by a module's source alone.
    const generates = "    tests.root_module.addAnonymousImport(\"spun\", .{ .root_source_file = spins.addOutputFileArg(\"spun.zig\") });\n";
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&spins.step);\n", generates);
    try edit(a, tmp.dir, "build.zig", ".step = \"run exe hang\"", ".step = \"run exe hang (spun.zig)\"");
    const generator = try buildFixture(a, tmp.dir, &.{ "test", "-Dci-lint=false" });
    const ended = !command.succeeded(generator) and std.mem.find(u8, generator.stderr, "preflight: watchdog: `run exe hang (spun.zig)` made no progress for ") != null;
    if (!ended) std.debug.print("{s}", .{generator.stderr});
    try std.testing.expect(ended);
    // A bound that names no run would change nothing, silently: it is refused by name.
    try edit(a, tmp.dir, "build.zig", ".step = \"run exe hang (spun.zig)\"", ".step = \"run exe gone\"");
    try edit(a, tmp.dir, "build.zig", generates, "");
    const stale = try buildFixture(a, tmp.dir, &.{ "test", "-Dci-lint=false" });
    const refused = "run_bounds: `run exe gone` names no run of the tests step that is no test";
    if (command.succeeded(stale) or std.mem.find(u8, stale.stderr, refused) == null) std.debug.print("{s}", .{stale.stderr});
    try std.testing.expect(!command.succeeded(stale));
    try std.testing.expect(std.mem.find(u8, stale.stderr, refused) != null);
}

test "lint reads the configured graph as the build wrote it: identical to the graph with the bound off, the bound program in none of it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A run of the tests the bound puts its program before, in every configuration but the reading's.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const tool = b.addExecutable(.{ .name = "tool", .root_module = b.createModule(.{ .root_source_file = b.path("src/tool.zig"), .target = target }) });
        \\    step.dependOn(&b.addRunArtifact(tool).step);
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "src/tool.zig", .data = "pub fn main() void {}\n" });
    var read: [3][]const u8 = undefined;
    for ([_][]const []const u8{ &.{}, &.{"-Dci-bound=false"}, &.{"-Dci-bound=true"} }, &read) |options, *graph| {
        const argv = try std.mem.concat(a, []const u8, &.{ try fixtureBuild(a, &.{ "facts", "--" }), options });
        const result = try seam.build(a, io, .{ .argv = argv, .cwd = .{ .dir = .of(tmp.dir) } });
        if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
        try std.testing.expect(command.succeeded(result));
        // The graph, without the options the reading was asked for, which it records first.
        const steps = std.mem.find(u8, result.stdout, "\"steps\":") orelse return error.NoSteps;
        graph.* = result.stdout[steps..];
    }
    try std.testing.expectEqualStrings(read[1], read[0]);
    try std.testing.expect(std.mem.find(u8, read[0], "preflight-bound") == null);
    try std.testing.expect(std.mem.find(u8, read[0], "run exe tool") != null);
    // Configured with the bound, as every run is, the graph holds its program.
    try std.testing.expect(std.mem.find(u8, read[2], "preflight-bound") != null);
}

test "the lint takes a bound that names a run of the tests, in the graph read with no bound program in it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const example = b.addExecutable(.{ .name = "example", .root_module = b.createModule(.{ .root_source_file = b.path("ci/example.zig"), .target = target }) });
        \\    step.dependOn(&b.addRunArtifact(example).step);
        \\
    );
    try edit(a, tmp.dir, "build.zig", "        .tests = step,\n", "        .tests = step,\n        .run_bounds = &.{.{ .step = \"run exe example\", .limit = .fromSeconds(900), .reason = \"the bound under test\" }},\n");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/example.zig", .data = "pub fn main() void {}\n" });
    // A job that builds the tests: the lint reads the graph it configures, and what it refuses there.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{\"jobs\": [{\"name\": \"the tests\", \"step\": \"ci\", \"os\": [\"ubuntu-latest\"], \"tiers\": [\"ci\"], \"args\": [\"-Dci-lint=false\"]}]}\n" });
    const result = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(std.mem.find(u8, result.stderr, "names no run of the tests step") == null);
    try std.testing.expect(command.succeeded(result));
}

/// preflight's pins a test machine is made of: its kernel, its image and its own Zig.
const MachinePins = struct {
    alpine_riscv64: Pin,
    alpine_riscv64_rootfs: Pin,
    freebsd_amd64_kernel: Pin,
    freebsd_amd64_notoolchain: Pin,
    zig_riscv64_linux_0_17_0: Pin,
    zig_riscv64_linux_0_17_1: Pin,
    zig_x86_64_freebsd_0_17_0: Pin,
    zig_x86_64_freebsd_0_17_1: Pin,
};

test "the lint configures the nightly machines' jobs and asks for none of a machine's packages: no kernel, image or Zig of its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Zig's global cache with what it compiled and every package but the machines': Zig unpacks
    // a lazy package it finds there whether or not a build asks for it, so one that holds a
    // machine's says nothing of what the lint asked for.
    const pins = (try ownManifest(struct { dependencies: MachinePins }, a)).dependencies;
    var machines: [@typeInfo(MachinePins).@"struct".field_names.len][]const u8 = undefined;
    inline for (@typeInfo(MachinePins).@"struct".field_names, 0..) |name, index| machines[index] = @field(pins, name).hash;
    var bare = std.testing.tmpDir(.{});
    defer bare.cleanup();
    const global = @import("test_options").zig_global_cache;
    var cache = try linked_cache.LinkedCache.init(a, io, bare.dir, "cache", global);
    defer cache.deinit(io);
    // Without links the packages are copied from the global cache this test takes away.
    if (!cache.linked) return error.SkipZigTest;
    try cache.linkPackages(a, io, global, &machines);
    // The fixture's packages are preflight's but the machines', and but the machines' host side's
    // codecs (warp, hold), which a configure on a host the toolchain carries no preflight-vm for
    // compiles: preflight's own packages hold them only once some build has unpacked them there,
    // so the test passed or failed by which test ran first (Windows).
    try fixture(a, tmp.dir);
    try ownPackages(a, tmp.dir, try std.Io.Dir.cwd().realPathFileAlloc(io, root, a));
    for (machines) |hash| try linked_cache.unlink(std.testing.io, tmp.dir, try std.Io.Dir.path.join(a, &.{ "zig-pkg", hash }));
    const codecs = (try ownManifest(struct { dependencies: struct { warp: Pin, hold: Pin } }, a)).dependencies;
    for ([_][]const u8{ codecs.warp.hash, codecs.hold.hash }) |hash| try linked_cache.unlink(std.testing.io, tmp.dir, try std.Io.Dir.path.join(a, &.{ "zig-pkg", hash }));
    const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(command.succeeded(formatted));
    // And no network: a build that asks for a machine's package fails.
    var env = try std.testing.environ.createMap(a);
    try offline.refuse(&env);
    _ = env.swapRemove("GITHUB_STEP_SUMMARY");
    try env.put("ZIG_GLOBAL_CACHE_DIR", cache.path);
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    const linted = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "lint", "-Dci-lint=false" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    errdefer std.debug.print("{s}\n", .{linted.stderr});
    try std.testing.expect(std.mem.find(u8, linted.stderr, "fetching lazy dependency") == null);
    try std.testing.expect(command.succeeded(linted));
    try std.testing.expect(std.mem.find(u8, linted.stderr, "preflight: phase the hosted jobs' configured builds") != null);
}

test "a job whose step holds the lint fetches first what each build the lint configures asks for: the lint then runs with no network" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var asking = try Asking.init(a, 1) orelse return error.SkipZigTest;
    defer asking.deinit();
    // The source checks' job, as the hosted setup fetches for it.
    try asking.env.put("STEP", "lint");
    try asking.env.put("BUILD_ARGS", "-Dci-lint=false");
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    const fetched = try seam.build(a, io, .{ .argv = &.{ program, "fetch", "--zig-exe", zig_exe }, .cwd = .{ .dir = .of(asking.tmp.borrow().dir) }, .environ_map = &asking.env });
    errdefer std.debug.print("the fetch:\n{s}\n{s}\n", .{ fetched.stdout, fetched.stderr });
    const asked = asking.asked();
    asking.close();
    try offline.refuse(&asking.env);
    const linted = try asking.lint();
    errdefer std.debug.print("the lint:\n{s}\n", .{linted.stderr});
    try std.testing.expect(std.mem.find(u8, linted.stderr, "fetching lazy dependency") == null);
    try std.testing.expect(command.succeeded(linted));
    try std.testing.expect(command.succeeded(fetched));
    try std.testing.expect(std.mem.find(u8, fetched.stderr, "the network refused it; try 2 in ") != null);
    try std.testing.expectEqual(@as(struct { usize, usize }, .{ 2, 1 }), asked);
}

test "the lint alone fetches what another system's build or another job's asks for, and names a build that returns before addCi with every package there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var asking = try Asking.init(a, 1) orelse return error.SkipZigTest;
    defer asking.deinit();
    const linted = try asking.lint();
    errdefer std.debug.print("{s}\n", .{linted.stderr});
    try std.testing.expect(command.succeeded(linted));
    try std.testing.expectEqual(@as(struct { usize, usize }, .{ 2, 1 }), asking.asked());
    // With no package missing, that build still returns there.
    try edit(a, asking.tmp.borrow().dir, "build.zig", "b.getInstallStep().dependOn(&b.addInstallFile(foreign.path(\"word.txt\"), \"foreign.txt\").step);", "_ = foreign;\n        return;");
    const early = try asking.lint();
    errdefer std.debug.print("returning early:\n{s}\n", .{early.stderr});
    try std.testing.expect(!command.succeeded(early));
    try std.testing.expect(std.mem.find(u8, early.stderr, "lint: the build for " ++ Asking.foreign_system.name ++ " declares none of preflight's options") != null);
    try std.testing.expect(std.mem.find(u8, early.stderr, "built_on") == null);
}

/// A fixture with two lazy packages its own build never asks for, served on this machine to a
/// package store of the test's own: `optional`, which another job's option asks for, and `foreign`,
/// which the build for `foreign_system` does, returning before `addCi` until it is there, so that build
/// declares none of preflight's options yet.
const Asking = struct {
    a: std.mem.Allocator,
    tmp: Scratch,
    /// The packages as made, and Zig's global cache with what the run compiled.
    made: Scratch,
    bare: Scratch,
    cache: linked_cache.LinkedCache,
    server: *PackageServer,
    serving: bool = true,
    env: std.process.Environ.Map,

    /// A system that is never this host's: a package its own host's build asks for is every
    /// consumer's there, and the consumer check refuses it.
    const foreign_system: struct { tag: std.Target.Os.Tag, name: []const u8 } = if (builtin.target.os.tag == .windows)
        .{ .tag = .macos, .name = "aarch64-macos" }
    else
        .{ .tag = .windows, .name = "x86_64-windows" };

    /// A test's directory, removed once with all in it.
    const Scratch = aegis.own.OwnedIo(std.testing.TmpDir, removed);

    fn removed(scratch: *std.testing.TmpDir, _: std.Io) void {
        scratch.cleanup();
    }

    /// Null where the system refused the links the store is made of. `optional` is refused its
    /// first `refusals` times.
    fn init(a: std.mem.Allocator, refusals: usize) !?Asking {
        const io = std.testing.io;
        const global = @import("test_options").zig_global_cache;
        var bare = std.testing.tmpDir(.{});
        errdefer bare.cleanup();
        var cache = try linked_cache.LinkedCache.init(a, io, bare.dir, "cache", global);
        if (!cache.linked) {
            cache.deinit(io);
            bare.cleanup();
            return null;
        }
        errdefer cache.deinit(io);
        try cache.linkPackages(a, io, global, &.{});
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try fixture(a, tmp.dir);
        try ownPackages(a, tmp.dir, try std.Io.Dir.cwd().realPathFileAlloc(io, root, a));
        var made = std.testing.tmpDir(.{});
        errdefer made.cleanup();
        const word = try made.dir.realPathFileAlloc(io, ".", a);
        const tools: PackageServer.Tools = .{ .zig = zig_exe, .carry = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").carry, a), .global_cache = global };
        const server = try a.create(PackageServer);
        server.* = try .init(a, io);
        errdefer server.stop();
        const optional = try server.add(made.dir, tools, "optional", word, refusals);
        const foreign = try server.add(made.dir, tools, "foreign", word, 0);
        try edit(a, tmp.dir, "build.zig.zon", ".dependencies = .{", try a.print(".dependencies = .{{ {s}, {s},", .{ optional, foreign }));
        try edit(a, tmp.dir, "build.zig", "    preflight.addCi(b, b, .{",
            \\    if (b.option(bool, "word", "Install the optional package's word") orelse false) {
            \\        const optional = b.dependencyLazy("optional", .{}) catch return;
            \\        b.getInstallStep().dependOn(&b.addInstallFile(optional.path("word.txt"), "word.txt").step);
            \\    }
            \\    if (target.result.os.tag == .foreign_system) {
            \\        const foreign = b.dependencyLazy("foreign", .{}) catch return;
            \\        b.getInstallStep().dependOn(&b.addInstallFile(foreign.path("word.txt"), "foreign.txt").step);
            \\    }
            \\    preflight.addCi(b, b, .{
        );
        try edit(a, tmp.dir, "build.zig", ".foreign_system", "." ++ @tagName(foreign_system.tag));
        try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"systems\": [\"x86_64-linux\", \"aarch64-macos\", \"x86_64-windows\"], \"jobs\": [{\"name\": \"worded\", \"step\": \"check\", \"os\": [\"ubuntu-latest\"], \"tiers\": [\"ci\"], \"args\": [\"-Dword=true\"]}]}\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "ci/preflight.lock.json", .data = "{\"schema_version\": 1, \"measured\": {\"options_seconds\": {\"word=true\": null, \"word=false\": null}}}" });
        const formatted = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
        try std.testing.expect(command.succeeded(formatted));
        var env = try std.testing.environ.createMap(a);
        for (offline.proxies ++ .{ "PREFLIGHT_JOB_TIMEOUT", "PREFLIGHT_PACKAGES_RESTORED", "GITHUB_STEP_SUMMARY" }) |name| _ = env.swapRemove(name);
        try env.put("ZIG_GLOBAL_CACHE_DIR", cache.path);
        try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
        try server.start();
        return .{ .a = a, .tmp = .init(tmp), .made = .init(made), .bare = .init(bare), .cache = cache, .server = server, .env = env };
    }

    /// The lint's source half over the fixture.
    fn lint(asking: *Asking) !seam.Ran {
        return seam.build(asking.a, std.testing.io, .{ .argv = try fixtureBuild(asking.a, &.{ "lint", "-Dci-lint=false" }), .cwd = .{ .dir = .of(asking.tmp.borrow().dir) }, .environ_map = &asking.env });
    }

    /// How often `optional` and `foreign` were asked for.
    fn asked(asking: *const Asking) struct { usize, usize } {
        return .{ asking.server.asked("optional"), asking.server.asked("foreign") };
    }

    fn close(asking: *Asking) void {
        if (asking.serving) asking.server.stop();
        asking.serving = false;
    }

    fn deinit(asking: *Asking) void {
        asking.close();
        asking.cache.deinit(std.testing.io);
        asking.made.deinit(std.testing.io);
        asking.tmp.deinit(std.testing.io);
        asking.bare.deinit(std.testing.io);
    }
};

/// The one Zig cache the fixtures' builds of this binary share (build.zig's `fixtures_cache` or
/// `beside_cache`): each fixture is a fresh directory, and a
/// cache of its own would build preflight's checks, its runner and its tools from cold, about
/// a minute each time. Zig's cache is content-addressed and safe to share; what a fixture
/// writes for itself (its timing records) stays in its own directory.
fn fixtureCache(a: std.mem.Allocator) ![]const u8 {
    return std.Io.Dir.path.join(a, &.{ root, ".zig-cache", @import("suite_options").fixture_cache });
}

/// A fixture's build command: Zig's `build` in the fixtures' cache with `args`, handed the
/// preflight the hosted job built of this commit where the run holds one (`-Dci-checks`), which
/// the fixture's gate then runs in place of compiling its checks, as a package's hosted job
/// does. At hand nothing is handed, and the gate compiles them. The option goes before a `--`,
/// past which the arguments are the program's.
fn fixtureBuild(a: std.mem.Allocator, args: []const []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ zig_exe, "build", "--cache-dir", try fixtureCache(a) });
    const end = for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) break i;
    } else args.len;
    try argv.appendSlice(a, args[0..end]);
    if (held_checks) |path| try argv.append(a, try a.print("-Dci-checks={s}", .{path}));
    try argv.appendSlice(a, args[end..]);
    return argv.items;
}

/// Runs a fixture's build (`fixtureBuild`) in `dir`. The builds a step of it starts itself (`check`'s
/// of the other targets) are in the fixtures' cache too, which they are told of by the environment:
/// Zig hands a step none of its own `--cache-dir`, and each compiled its runner, its build script
/// and its tools from cold in the fixture's own directory.
fn buildFixture(a: std.mem.Allocator, dir: std.Io.Dir, args: []const []const u8) !seam.Ran {
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    return seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, args), .cwd = .{ .dir = .of(dir) }, .environ_map = &env });
}

fn lintFixture(a: std.mem.Allocator, dir: std.Io.Dir) !seam.Ran {
    return lintFixtureWith(a, dir, &.{});
}

/// The fixture's lint with build options `options` after the step.
fn lintFixtureWith(a: std.mem.Allocator, dir: std.Io.Dir, options: []const []const u8) !seam.Ran {
    const format = try seam.build(a, std.testing.io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(dir) } });
    if (!command.succeeded(format)) return error.FixtureFormatFailed;
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    _ = env.swapRemove("GITHUB_STEP_SUMMARY");
    // The builds the lint starts (its reading of the configured graph, the package's own checks) share
    // the fixtures' cache as the lint's own build does, so the build script and the tools it
    // compiled are found there, not compiled again from cold in the fixture's own cache.
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    const argv = try std.mem.concat(a, []const u8, &.{ try fixtureBuild(a, &.{"lint"}), options });
    return seam.build(a, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = .of(dir) }, .environ_map = &env });
}

/// The marker every fixture test that wants its run seen prints first (`std.debug.print`).
const ran_marker = "preflight-ran ";

/// The tests a run's output says ran, in the order they ran: each line its test printed
/// `ran_marker` on, the test's own name after it.
fn ranOrder(a: std.mem.Allocator, output: []const u8) ![][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, output, "\r\n");
    while (lines.next()) |line| {
        const at = std.mem.find(u8, line, ran_marker) orelse continue;
        try names.append(a, std.mem.trim(u8, line[at + ran_marker.len ..], " "));
    }
    return names.items;
}

/// `count` tests named `prefix` and a number, each printing `ran_marker` and its name.
fn markedTests(a: std.mem.Allocator, prefix: []const u8, from: usize, count: usize) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(a);
    for (from..from + count) |i| try text.writer.print("test \"{s}-{d}\" {{\n    @import(\"std\").debug.print(\"{s}{s}-{d}\\n\", .{{}});\n}}\n", .{ prefix, i, ran_marker, prefix, i });
    return text.written();
}

test "the sample's tests shuffle reproducibly with an explicit seed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data = try markedTests(a, "order", 0, 16) });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    const argv: []const []const u8 = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=1" });
    var orders: [3][]const u8 = undefined;
    for (&orders, [_][]const u8{ "42", "42", "43" }) |*order, seed| {
        try env.put("PREFLIGHT_TEST_SEED", seed);
        const result = try seam.build(a, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
        if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
        try std.testing.expect(command.succeeded(result));
        const ran = try ranOrder(a, result.stderr);
        try std.testing.expectEqual(@as(usize, 16), ran.len);
        order.* = try std.mem.join(a, "\n", ran);
    }
    try std.testing.expectEqualStrings(orders[0], orders[1]);
    try std.testing.expect(!std.mem.eql(u8, orders[0], orders[2]));
}

/// Keeps the user's and the system's git configuration out of a test's
/// git: no hook, signing key or alias of theirs runs on a fixture.
fn withoutUserGit(env: *std.process.Environ.Map) !void {
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
}

fn fixtureGit(a: std.mem.Allocator, dir: std.Io.Dir, args: []const []const u8) !void {
    const argv = try std.mem.concat(a, []const u8, &.{ &.{ "git", "-c", "user.name=Preflight", "-c", "user.email=preflight@example.invalid" }, args });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try withoutUserGit(&env);
    const result = try seam.build(a, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = .of(dir) }, .environ_map = &env });
    if (result.term != .exited or result.term.exited != 0) return error.FixtureGitFailed;
}

test "a red lint and a failing unit test are each reported: the suite runs whatever the lint gives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A debug print the lint gates (P005), and a unit test that fails.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data = "const std = @import(\"std\");\npub fn work() void {\n    std.debug.print(\"hi\", .{});\n}\ntest \"the sample's own check\" {\n    try std.testing.expect(false);\n}\n" });
    const format = try seam.build(a, std.testing.io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    if (!command.succeeded(format)) return error.FixtureFormatFailed;
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    _ = env.swapRemove("GITHUB_STEP_SUMMARY");
    // The builds the lint starts are in the fixtures' cache (`buildFixture`).
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    const result = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{"test"}), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (std.mem.find(u8, result.stderr, "P005") == null or std.mem.find(u8, result.stderr, "the sample's own check") == null) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(result.term == .exited and result.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, result.stderr, "P005") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "the sample's own check") != null);
}

/// Whether the lint failed on rule `id` at `site` (`file:line:`): a failing finding's line
/// starts with its rule, a reported one's with `glint: `.
fn failedAt(output: []const u8, id: []const u8, site: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, output, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, id) and std.mem.startsWith(u8, line[id.len..], ": ") and std.mem.startsWith(u8, line[id.len + 2 ..], site)) return true;
    }
    return false;
}

test "the strict policy fails each gated finding at its site: a debug print (P005), runtime safety switched off, a shipped ban's old escape form and a pointer made of an integer (P007), a deprecated std function (Z011)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Each finding on a line of its own, read by one lint: a lint each was a build and a run of
    // the checks apiece, on a fixture whose sources alone differed.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\pub fn work() void {
        \\    std.debug.print("hi", .{});
        \\}
        \\pub fn unchecked() void {
        \\    @setRuntimeSafety(false);
        \\}
        \\pub fn old() ?usize {
        \\    return std.mem.indexOfScalar(u8, "x", 'x');
        \\}
        \\pub fn view(p: *u8) *u32 {
        \\    return @ptrCast(@alignCast(p)); // aegis: boundary(A019): the kernel wrote a u32 there
        \\}
        \\pub fn at(address: usize) *const u8 {
        \\    return @ptrFromInt(address);
        \\}
        \\test {}
        \\
    });
    const result = try lintFixture(a, tmp.dir);
    const sites = [_][2][]const u8{ .{ "P005", "src/sample.zig:3:" }, .{ "P007", "src/sample.zig:6:" }, .{ "Z011", "src/sample.zig:9:" }, .{ "P007", "src/sample.zig:12:" }, .{ "P007", "src/sample.zig:15:" } };
    for (sites) |site| if (!failedAt(result.stderr, site[0], site[1])) std.debug.print("the lint did not fail on {s} at {s}; it printed:\n{s}\n", .{ site[0], site[1], result.stderr });
    for (sites) |site| try std.testing.expect(failedAt(result.stderr, site[0], site[1]));
    try std.testing.expect(!command.succeeded(result));
}

test "the sample's clean code passes the gate, beside a style rule reported at its site and a shipped ban's site a suppression names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const source = try seam.packageFile(io, tmp.dir, "src/sample.zig", a);
    const lines = std.mem.count(u8, source, "\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{
        source,
        \\pub const BadName = 1;
        \\pub fn view(p: *u8) *u32 {
        \\    return @ptrCast(@alignCast(p)); // glint-ignore: P007 -- the kernel wrote a u32 there
        \\}
        \\
    }) });
    const result = try lintFixture(a, tmp.dir);
    if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    // The style finding is reported where it is, and fails nothing.
    const style = try a.print("glint: Z006: src/sample.zig:{d}:", .{lines + 1});
    if (std.mem.find(u8, result.stderr, style) == null) std.debug.print("the lint reported no {s}; it printed:\n{s}\n", .{ style, result.stderr });
    try std.testing.expect(std.mem.find(u8, result.stderr, style) != null);
}

test "a project's compiled glint rules run in its lint beside glint's, at the level its configuration names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // One rule, a finding at each file's first token: as little of glint's rule context as a
    // rule can read. Kept in the fixtures' cache, at one path, so the lint program compiled
    // with it is compiled once and found there after.
    const rules = try std.Io.Dir.path.join(a, &.{ try fixtureCache(a), "project-rules", "rules.zig" });
    try std.Io.Dir.cwd().createDirPath(io, std.Io.Dir.path.dirname(rules).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = rules, .data =
        \\const glint = @import("glint");
        \\const own: glint.Rule = @fromBackingInt(1000);
        \\fn check(context: *glint.RuleContext) glint.RuleContext.Error!void {
        \\    try context.at(own, 0, "preflight-project-rule-marker");
        \\}
        \\pub const rules: []const glint.ProjectRule = &.{.{ .definition = .{ .id = own, .name = "OWN_RULE", .group = .family_policy, .purpose = "marks each file it reads" }, .check = check }};
        \\
    });
    try edit(a, tmp.dir, "build.zig", ".tests = step,", try a.print(".tests = step,\n        .lint_rules = b.createModule(.{{ .root_source_file = b.graph.cwdRelativePath(\"{f}\") }}),", .{std.zig.fmtString(rules)}));
    // A finding by default: the lint fails on it.
    const found = try lintFixture(a, tmp.dir);
    if (command.succeeded(found) or std.mem.find(u8, found.stderr, "OWN_RULE") == null) std.debug.print("{s}\n", .{found.stderr});
    try std.testing.expect(!command.succeeded(found));
    try std.testing.expect(std.mem.find(u8, found.stderr, "preflight-project-rule-marker") != null);
    // Off by its name, in the strict policy too: the lint passes, and the rule says nothing.
    const document = "{\"profile\": \"strict\", \"rules\": [{\"id\": \"{s}\", \"level\": \"off\"}]}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "glint.json", .data = try std.mem.replaceOwned(u8, a, document, "{s}", "OWN_RULE") });
    const off = try lintFixture(a, tmp.dir);
    if (!command.succeeded(off)) std.debug.print("{s}\n", .{off.stderr});
    try std.testing.expect(command.succeeded(off));
    try std.testing.expect(std.mem.find(u8, off.stderr, "preflight-project-rule-marker") == null);
    // A name no rule of the run has is refused, as ever.
    try tmp.dir.writeFile(io, .{ .sub_path = "glint.json", .data = try std.mem.replaceOwned(u8, a, document, "{s}", "OWN_RULX") });
    const misspelt = try lintFixture(a, tmp.dir);
    try std.testing.expect(!command.succeeded(misspelt));
    if (std.mem.find(u8, misspelt.stderr, "`OWN_RULX` is neither a rule this run has nor a package in it that declares a ban") == null) std.debug.print("{s}\n", .{misspelt.stderr});
    try std.testing.expect(std.mem.find(u8, misspelt.stderr, "`OWN_RULX` is neither a rule this run has nor a package in it that declares a ban") != null);
    // The program that ran them is the lint alone: what every other command needs is not in it, and
    // one asked for is refused by its name, before any of its work.
    try afterGate(a, tmp.dir, "    if (lintProgram(&b.top_level_steps.get(\"lint-types\").?.step)) |program| b.step(\"lint-program\", \"Install the program of the lint\").dependOn(&b.addInstallArtifact(program, .{}).step);\n");
    const script = try tmp.dir.readFileAlloc(io, "build.zig", a, .limited(1 << 20));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.concat(a, u8, &.{
        script,
        \\
        \\fn lintProgram(step: *std.Build.Step) ?*std.Build.Step.Compile {
        \\    if (step.cast(std.Build.Step.Compile)) |compile| if (std.mem.eql(u8, compile.name, "preflight-lint")) return compile;
        \\    for (step.dependencies.items) |needed| if (lintProgram(needed)) |program| return program;
        \\    return null;
        \\}
        \\
    }) });
    const installed = try buildFixture(a, tmp.dir, &.{"lint-program"});
    if (!command.succeeded(installed)) std.debug.print("{s}\n", .{installed.stderr});
    try std.testing.expect(command.succeeded(installed));
    const program = try tmp.dir.realPathFileAlloc(io, "zig-out/bin/preflight-lint" ++ comptime builtin.target.exeFileExt(), a);
    for ([_][]const u8{ "test-arguments", "unsharded", "runners" }) |name| {
        const refused = try seam.build(a, io, .{ .argv = &.{ program, name }, .cwd = .{ .dir = .of(tmp.dir) } });
        errdefer std.debug.print("{s}: {s}\n", .{ name, refused.stderr });
        try std.testing.expect(!command.succeeded(refused));
        try std.testing.expect(std.mem.find(u8, refused.stderr, try a.print("preflight: `{s}` is no command of this program, which is the lint alone", .{name})) != null);
    }
    // A sentence of the API docs' command.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, program, a, .limited(1 << 28));
    try std.testing.expectEqual(null, std.mem.find(u8, bytes, "no API docs to publish"));
}

test "a key ci/preflight.json does not hold fails the lint by name, with where it belongs or the nearest key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/preflight.json", .data = "{\"policy\": \"strict\", \"hardened\": true, \"sources\": [\"src\"], \"test_dependancies\": []}\n" });
    const result = try lintFixture(a, tmp.dir);
    try std.testing.expect(result.term == .exited and result.term.exited != 0);
    for ([_][]const u8{ "ci/preflight.json: `hardened` is not a key of this file: `hardened` belongs in ci/workflow.json", "ci/preflight.json: `sources` is not a key of this file: `sources` belongs in glint.json", "ci/preflight.json: `test_dependancies` is not a key of this file; the nearest key is `test_dependencies`" }) |said| {
        if (std.mem.find(u8, result.stderr, said) == null) {
            std.log.err("the lint did not say:\n{s}\nit printed:\n{s}", .{ said, result.stderr });
            return error.TestUnexpectedResult;
        }
    }
}

test "a check that runs a step the lint sits under, or that the build has no step for, is refused by name before any runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // `test` holds the lint beside the tests, so the lint would run itself again, as cloak's did;
    // `after` runs it too, a step the build adds once preflight's are there.
    try afterGate(a, tmp.dir, "    b.step(\"after\", \"The lint, by another name\").dependOn(&b.top_level_steps.get(\"lint\").?.step);\n");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/preflight.json", .data = "{\"policy\": \"strict\", \"checks\": [\"test\", \"after\", \"gone\", \"check-imports\"]}\n" });
    const refused = try lintFixture(a, tmp.dir);
    try std.testing.expect(!command.succeeded(refused));
    for ([_][]const u8{
        "ci/preflight.json: checks: the step `test` runs the lint, which runs the checks",
        "ci/preflight.json: checks: the step `after` runs the lint, which runs the checks",
        "ci/preflight.json: checks: the build has no step `gone`",
    }) |said| if (std.mem.find(u8, refused.stderr, said) == null) {
        std.debug.print("expected the lint to say:\n{s}\nstderr:\n{s}\n", .{ said, refused.stderr });
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(std.mem.find(u8, refused.stderr, "checks: the step `check-imports`") == null);
    // The refusal comes before the checks, which never run.
    try std.testing.expect(std.mem.find(u8, refused.stderr, " build test after gone check-imports") == null);
}

test "the steps `checks` names and the consumer check are one build after the lint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // `check-imports` runs the structure check alone: no lint under it, so the check runs and
    // passes. Not `check`, which starts a build for each of the ci tier's seven targets, each
    // compiling the tests for its target, inside this test's bound: work that is not what it
    // tests, which ran it past 300 s on a busy machine.
    // Named twice, it is one build's step.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/preflight.json", .data = "{\"policy\": \"strict\", \"checks\": [\"check-imports\", \"check-imports\"]}\n" });
    // The consumer check is named nowhere: the lint runs it where the build has it.
    const beside = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    errdefer std.debug.print("{s}\n", .{beside.stderr});
    try std.testing.expect(command.succeeded(beside));
    // A passing lint prints each stage's phase, and the checks' build its own, after it.
    const layout = std.mem.find(u8, beside.stderr, "preflight: phase namespace layout: ") orelse return error.TestExpectedLayoutPhase;
    const own = std.mem.find(u8, beside.stderr, " build check-imports check-consumer: ") orelse return error.TestExpectedChecksPhase;
    try std.testing.expect(layout < own);
    try std.testing.expectEqual(1, std.mem.count(u8, beside.stderr, " build check-imports check-consumer: "));
}

test "the lint fails on each program and test a build declares after addCi, by name, and on none declared before it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/late_tool.zig", .data = "pub fn main() void {}\n\ntest \"a late test\" {}\n" });
    // `writes` is needed by the source of a module alone: Zig puts it under the program that
    // imports the module once `build` has returned, and `addCi` is to have seen it all the same.
    try edit(a, tmp.dir, "build.zig", "    preflight.addCi(b, b, .{",
        \\    const early = b.addExecutable(.{ .name = "early-tool", .root_module = b.createModule(.{ .root_source_file = b.path("ci/late_tool.zig"), .target = b.graph.host, .optimize = .debug }) });
        \\    const writes = b.addExecutable(.{ .name = "writes", .root_module = b.createModule(.{ .root_source_file = b.path("ci/late_tool.zig"), .target = b.graph.host, .optimize = .debug }) });
        \\    early.root_module.addAnonymousImport("table", .{ .root_source_file = b.addRunArtifact(writes).addOutputFileArg("table.zig") });
        \\    b.step("early", "A program of the package's").dependOn(&early.step);
        \\    preflight.addCi(b, b, .{
    );
    const named = "lint: call addCi last in the build";
    const last = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    {
        errdefer std.debug.print("{s}\n", .{last.stderr});
        try std.testing.expectEqual(null, std.mem.find(u8, last.stderr, named));
        try std.testing.expect(command.succeeded(last));
    }
    const consumer = "    preflight.addConsumerCheck(b, b, .{ .package = \"preflight_sample\", .program = b.path(\"ci/consumer.zig\") });\n";
    try edit(a, tmp.dir, "build.zig", consumer, "");
    try afterGate(a, tmp.dir,
        \\    const late = b.createModule(.{ .root_source_file = b.path("ci/late_tool.zig"), .target = b.graph.host, .optimize = .debug });
        \\    const tool = b.step("late", "A program declared after addCi, and its test");
        \\    tool.dependOn(&b.addExecutable(.{ .name = "late-tool", .root_module = late }).step);
        \\    tool.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "late-test", .root_module = late })).step);
        \\
    ++ consumer);
    const refused = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    errdefer std.debug.print("{s}\n", .{refused.stderr});
    try std.testing.expect(!command.succeeded(refused));
    const at = std.mem.find(u8, refused.stderr, named) orelse return error.TestExpectedLate;
    const line = refused.stderr[at .. std.mem.findScalarPos(u8, refused.stderr, at, '\n') orelse refused.stderr.len];
    for ([_][]const u8{ "late-tool (ci/late_tool.zig)", "late-test (ci/late_tool.zig)", "consumer-program (ci/consumer.zig)" }) |name| try std.testing.expect(std.mem.find(u8, line, name) != null);
    for ([_][]const u8{ "early-tool", "writes (" }) |name| try std.testing.expectEqual(null, std.mem.find(u8, line, name));
}

test "the build of the lint's checks takes the preflight the lint's was given, and compiles none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // `check-consumer` runs preflight's program (`fetch-consumer`), which a build not given one
    // compiles: three minutes of every hosted source checks job.
    // `holds-preflight` fails where this build would compile it, and compiles nothing itself.
    try edit(a, tmp.dir, "build.zig", "    preflight.addConsumerCheck(b, b, .{ .package = \"preflight_sample\", .program = b.path(\"ci/consumer.zig\") });\n",
        \\    preflight.addConsumerCheck(b, b, .{ .package = "preflight_sample", .program = b.path("ci/consumer.zig") });
        \\    const holds = b.step("holds-preflight", "Fail where check-consumer compiles preflight");
        \\    // None in the consumer's build of the package, which has none of preflight's steps.
        \\    if (b.top_level_steps.get("check-consumer")) |checked| if (compilesPreflight(&checked.step)) holds.dependOn(&b.addFail("check-consumer compiles preflight").step);
        \\
    );
    const script = try tmp.dir.readFileAlloc(io, "build.zig", a, .limited(1 << 20));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.concat(a, u8, &.{
        script,
        \\
        \\fn compilesPreflight(step: *std.Build.Step) bool {
        \\    if (step.cast(std.Build.Step.Compile)) |compile| if (std.mem.eql(u8, compile.name, "preflight-checks")) return true;
        \\    for (step.dependencies.items) |needed| if (compilesPreflight(needed)) return true;
        \\    return false;
        \\}
        \\
    }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/preflight.json", .data = "{\"policy\": \"strict\", \"checks\": [\"holds-preflight\"]}\n" });
    // The step sees a compile where there is one: the same build, given no preflight.
    const compiling = try seam.build(a, io, .{ .argv = &.{ zig_exe, "build", "--cache-dir", try fixtureCache(a), "holds-preflight" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(!command.succeeded(compiling));
    try std.testing.expect(std.mem.find(u8, compiling.stderr, "check-consumer compiles preflight") != null);
    // A run that holds a preflight gives it to every fixture's build already (`fixtureBuild`).
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    const given: []const []const u8 = if (held_checks == null) &.{try a.print("-Dci-checks={s}", .{program})} else &.{};
    const held = try lintFixtureWith(a, tmp.dir, given);
    if (!command.succeeded(held)) std.debug.print("{s}\n", .{held.stderr});
    try std.testing.expect(command.succeeded(held));
    try std.testing.expect(std.mem.find(u8, held.stderr, " build holds-preflight check-consumer: ") != null);
}

/// A target one system alone builds (`built_on`), which is not this one, and what
/// ci/workflow.json says of it.
const elsewhere = if (builtin.target.os.tag == .macos and builtin.target.cpu.arch == .x86_64) "aarch64-macos" else "x86_64-macos";
const elsewhere_config = "\"systems\": [\"x86_64-linux\", \"aarch64-macos\", \"x86_64-windows\", \"x86_64-macos\"], \"targets\": [{\"target\": \"" ++ elsewhere ++ "\", \"built_on\": \"" ++ elsewhere ++ "\", \"args\": [\"-Dalone=true\"]}]";
/// A build that cannot be configured for it here, as one that needs that system's SDK cannot.
const refused_said = "configured where its system is not";
const refused_elsewhere = "    if (std.mem.startsWith(u8, target.result.zigTriple(b.allocator) catch @panic(\"OOM\"), \"" ++ elsewhere ++ "\")) @panic(\"" ++ refused_said ++ "\");\n";

test "the lint refuses what a tier's hosted job would refuse: a step the build fails by name, a step it has none of, an option it does not declare, and one it takes once given twice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // As ladar's ci-fuzz was refused on its hosted run, and on no machine before it.
    const build = try tmp.dir.readFileAlloc(io, "build.zig", a, .limited(1 << 20));
    try std.testing.expect(std.mem.find(u8, build, "    preflight.addCi(b, b, .{") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, build, "    preflight.addCi(b, b, .{", "    b.step(\"refused\", \"A step the build refuses\").dependOn(&b.addFail(\"refused: the properties are not written with shakedown\").step);\n    preflight.addCi(b, b, .{") });
    // And options no build declares: one every suite job takes, one a job of the package's own
    // takes (an option the build dropped, its legs left passing it, as strand's `-Dschema`).
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{" ++ elsewhere_config ++ ", \"build_args\": [\"-Ddropped=true\"], \"jobs\": [{\"name\": \"refusing\", \"step\": \"refused\", \"os\": [\"ubuntu-latest\"], \"tiers\": [\"ci\"]}, {\"name\": \"stepless\", \"step\": \"gone\", \"os\": [\"ubuntu-latest\"], \"tiers\": [\"nightly\"]}, {\"name\": \"legacy\", \"step\": \"check\", \"os\": [\"ubuntu-latest\"], \"tiers\": [\"release\"], \"args\": [\"-Dschema=true\", \"-Dci-lint=true\", \"-Dci-lint=false\"]}, {\"name\": \"sizes\", \"step\": \"chek-sizes\", \"tiers\": [\"release\"], \"within\": \"documented snippets\"}]}\n" });
    // A target this system does not build: its options are read, its build is not configured.
    try edit(a, tmp.dir, "build.zig", "    preflight.addCi(b, b, .{", refused_elsewhere ++ "    preflight.addCi(b, b, .{");
    const result = try lintFixture(a, tmp.dir);
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, refused_said) == null);
    for ([_][]const u8{
        "lint: " ++ elsewhere ++ " is built on " ++ elsewhere ++ " alone",
        // An Intel Mac has macOS' roots of its own, whoever builds Apple silicon's.
        if (builtin.target.os.tag == .macos and builtin.target.cpu.arch == .x86_64) "" else "lint: the code of macos alone has no types on this host: ci/workflow.json has it built on " ++ elsewhere ++ " alone",
        "passes -Dalone=true, which the build does not declare, so its configure refuses it; drop it from ci/workflow.json's target " ++ elsewhere ++ "'s args",
        "builds `refused`, which the build refuses: refused: the properties are not written with shakedown",
        "lint: the ci tier's job `refusing",
        "lint: the nightly tier's job `stepless",
        "runs the step `gone`, which the build",
        "lint: the release tier's job `documented snippets` runs the step `chek-sizes`, which the build",
        "passes -Ddropped=true, which the build does not declare, so its configure refuses it; drop it from ci/workflow.json's build_args",
        "lint: the release tier's job `legacy` passes -Dschema=true, which the build does not declare, so its configure refuses it; drop it from ci/workflow.json's job legacy's args",
        "lint: the release tier's job `legacy` passes -Dci-lint=true and -Dci-lint=false, an option the build takes once, so its configure refuses them; give it in one place of ci/workflow.json",
    }) |said| if (std.mem.find(u8, result.stderr, said) == null) {
        std.debug.print("expected the lint to say:\n{s}\nstderr:\n{s}\n", .{ said, result.stderr });
        return error.TestUnexpectedResult;
    };
}

test "the lint refuses on every host a test run that a suite compiled apart cannot replay, and none where no suite is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const captured = b.addSystemCommand(&.{"true"});
        \\    captured.setName("the run captured");
        \\    _ = captured.captureStdOut(.{});
        \\    step.dependOn(&captured.step);
        \\    const stopped = b.addSystemCommand(&.{"true"});
        \\    stopped.setName("the run stopped");
        \\    stopped.addCheck(.{ .expect_term = .{ .signal = .ABRT } });
        \\    step.dependOn(&stopped.step);
        \\
    );
    const refused = [_][]const u8{
        "the run captured: a suite compiled apart replays its runs with no Zig, and this one captures its output for another step",
        "the run stopped: a suite compiled apart replays its runs with no Zig, and this one expects a signal, which no replay checks",
    };
    for ([_]struct { []const u8, bool }{ .{ "{\"compile_timeout_minutes\": 19}\n", true }, .{ "{}\n", false } }) |case| {
        const config, const apart = case;
        try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = config });
        const linted = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
        errdefer std.debug.print("{s}: {s}\n", .{ config, linted.stderr });
        for (refused) |said| try std.testing.expectEqual(apart, std.mem.find(u8, linted.stderr, said) != null);
        if (apart) try std.testing.expect(!command.succeeded(linted));
    }
}

test "the lint configures a hosted job's build with every value it gives a list option, its own step's and those of a build within it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The step stands only where both values came, as a package that builds what the list names.
    try edit(a, tmp.dir, "build.zig", "    preflight.addCi(b, b, .{",
        \\    const configurations = b.option([]const []const u8, "configuration", "A configuration to build, repeated") orelse &.{};
        \\    const listed = b.step("listed", "Build the configurations given");
        \\    if (configurations.len != 2) listed.dependOn(&b.addFail(b.fmt("listed: {d} configurations, not 2", .{configurations.len})).step);
        \\    const within = b.addSystemCommand(&.{ "again", "--step", "listed", "--build-arg", "-Dconfiguration=c", "--build-arg", "-Dconfiguration=d" });
        \\    b.step("within", "Build the configurations in a build within this one").dependOn(&within.step);
        \\    preflight.addCi(b, b, .{
    );
    const jobs = "{{\"jobs\": [{{\"name\": \"listing\", \"step\": \"listed\", \"os\": [\"ubuntu-latest\"], \"tiers\": [\"ci\"], \"args\": [\"-Dconfiguration=a\"{s}]}}, {{\"name\": \"nesting\", \"step\": \"within\", \"os\": [\"ubuntu-latest\"], \"tiers\": [\"ci\"], \"args\": [\"-Dconfiguration=a\"]}}]}}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = try a.print(jobs, .{", \"-Dconfiguration=b\""}) });
    const both = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    errdefer std.debug.print("{s}\n", .{both.stderr});
    try std.testing.expect(std.mem.find(u8, both.stderr, "configurations, not 2") == null);
    // One value is one, and refused: the steps above were read.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = try a.print(jobs, .{""}) });
    const one = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    errdefer std.debug.print("with one value:\n{s}\n", .{one.stderr});
    try std.testing.expect(!command.succeeded(one));
    try std.testing.expect(std.mem.find(u8, one.stderr, "lint: the ci tier's job `listing") != null);
    try std.testing.expect(std.mem.find(u8, one.stderr, "listed: 1 configurations, not 2") != null);
    try std.testing.expect(std.mem.find(u8, one.stderr, "job `nesting") == null);
}

test "a package whose suites compile apart lints on a machine of another architecture than its runners', whose CPU the plan names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The plan gives its x86_64 runners' suites `-Dcpu=x86_64_v3`, a CPU no aarch64 Mac has.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{\"compile_timeout_minutes\": 19}" });
    const formatted = try seam.build(a, std.testing.io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(command.succeeded(formatted));
    const result = try buildFixture(a, tmp.dir, &.{ "lint", "-Dci-lint=false" });
    errdefer std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(std.mem.find(u8, result.stderr, "unknown CPU") == null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "preflight: phase the hosted jobs' configured builds") != null);
    try std.testing.expect(command.succeeded(result));
}

test "the lint holds the build to the jobs generate plans: a macOS job of the package's own in ci fits beside its macOS suite, its links on Linux where its build links no framework" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // visor's shape: a job of its own on macOS in ci, and a build that links no framework, which
    // generate reads there. Planned from the file as written, its macOS links stayed on the Mac's runners
    // and its ci was refused past its two, where generate fitted it.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data =
        \\{"targets": ["x86_64-linux-gnu", "x86_64-macos", "aarch64-macos"], "at_most": {"ci": {"jobs": 8, "macos": 2}},
        \\ "jobs": [{"name": "conformance", "step": "ci", "os": ["ubuntu-latest", "macos-latest"], "tiers": ["ci", "nightly"], "args": ["-Dci-lint=false"]}]}
        \\
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/preflight.lock.json", .data = "{\"schema_version\": 1, \"measured\": {\"legs_seconds\": {\"ReleaseSafe\": 60, \"ReleaseFast\": 60, \"hardened\": 60, \"coverage\": 60}}}" });
    const result = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    if (!command.succeeded(result)) {
        std.log.err("the lint refused what generate fits:\n{s}", .{result.stderr});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.find(u8, result.stderr, "TooManyJobs") == null);
}

test "ci-check compiles the package, a program only a step of its own runs among it, and none of preflight's own program, which the steps its check holds run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The sample has a `check` of its own, which preflight's compiles of the other targets and of
    // the options' values join: each of warp's 19 cross builds compiled preflight so.
    // `holds-program` fails by what `ci-check` depends on, and compiles none of it.
    // The tools, each on a step of its own, are more than the list of `ci-check`'s objects has
    // room for as it is walked: one object each, and none of an object.
    const consumer = "    preflight.addConsumerCheck(b, b, .{ .package = \"preflight_sample\", .program = b.path(\"ci/consumer.zig\") });\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/held_tool.zig", .data = "pub fn main() void {}\n" });
    try edit(a, tmp.dir, "build.zig", "    preflight.addCi(b, b, .{",
        \\    const tools = 64;
        \\    for (0..tools) |index| {
        \\        const tool = b.addExecutable(.{ .name = b.fmt("held-tool-{d}", .{index}), .root_module = b.createModule(.{ .root_source_file = b.path("ci/held_tool.zig"), .target = b.graph.host, .optimize = .fast }) });
        \\        b.step(b.fmt("held-tool-{d}", .{index}), "Run a tool").dependOn(&b.addRunArtifact(tool).step);
        \\    }
        \\    preflight.addCi(b, b, .{
    );
    try afterGate(a, tmp.dir,
        \\    const holds = b.step("holds-program", "Fail where ci-check compiles preflight's program, or check runs none");
        \\    if (compiles(&b.top_level_steps.get("ci-check").?.step)) holds.dependOn(&b.addFail("ci-check compiles preflight").step);
        \\    if (!compiles(&b.top_level_steps.get("check").?.step)) holds.dependOn(&b.addFail("check runs no preflight").step);
        \\    var objects: usize = 0;
        \\    for (b.top_level_steps.get("ci-check").?.step.dependencies.items) |held| if (held.cast(std.Build.Step.Compile)) |compile| if (compile.root_module.root_source_file) |file| {
        \\        // A module keeps its root's path as the host writes one.
        \\        if (file == .src_path and std.mem.eql(u8, file.src_path.sub_path, b.graph.dupePath("ci/held_tool.zig"))) objects += 1;
        \\    };
        \\    if (objects != tools) holds.dependOn(&b.addFail(b.fmt("ci-check compiles {d} objects of {d} tools", .{ objects, tools })).step);
        \\
    );
    const script = try tmp.dir.readFileAlloc(io, "build.zig", a, .limited(1 << 20));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.concat(a, u8, &.{
        script,
        \\
        \\fn compiles(step: *std.Build.Step) bool {
        \\    if (step.cast(std.Build.Step.Compile)) |compile| if (std.mem.eql(u8, compile.name, "preflight-checks")) return true;
        \\    for (step.dependencies.items) |needed| if (compiles(needed)) return true;
        \\    return false;
        \\}
        \\
    }) });
    // Given no preflight, as a build at hand and each of `check`'s own is.
    const held = try seam.build(a, io, .{ .argv = &.{ zig_exe, "build", "--cache-dir", try fixtureCache(a), "holds-program" }, .cwd = .{ .dir = .of(tmp.dir) } });
    if (!command.succeeded(held)) std.debug.print("{s}\n", .{held.stderr});
    try std.testing.expect(command.succeeded(held));
    // A tool on a step of its own that no longer compiles fails `ci-check`, at its own file; one
    // for another system is that system's to compile.
    try edit(a, tmp.dir, "build.zig", "const tools = 64;", "const tools = 0;");
    // So does one whose file the build names on the package's dependency, as a development build does.
    // `std.renamed_since` is a name Zig looks for only where it analyzes `main`.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/other_tool.zig", .data = "pub fn main() void {}\n" });
    for ([_][]const u8{ "ci/stale_named_tool.zig", "ci/stale_shared_tool.zig" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "const std = @import(\"std\");\n\npub fn main() void {\n    std.renamed_since();\n}\n\ntest \"apart\" {}\n" });
    for ([_][]const u8{ "ci/stale_tool.zig", "ci/stale_dependency_tool.zig" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "pub fn main() void {\n    renamed_since();\n}\n" });
    try edit(a, tmp.dir, "build.zig", consumer, consumer ++
        \\    for ([_][]const u8{ "stale-tool", "other-tool" }, [_]std.Build.ResolvedTarget{ b.graph.host, b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }) }) |name, tool_target| {
        \\        const tool = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{ .root_source_file = b.path("ci/stale_tool.zig"), .target = tool_target, .optimize = .fast }) });
        \\        b.step(name, "Run a tool").dependOn(&b.addRunArtifact(tool).step);
        \\    }
        \\    const package = b.allocator.create(std.Build.Dependency) catch @panic("OOM");
        \\    package.* = .{ .builder = b };
        \\    const named = b.addExecutable(.{ .name = "dependency-tool", .root_module = b.createModule(.{ .root_source_file = package.path("ci/stale_dependency_tool.zig"), .target = b.graph.host, .optimize = .fast }) });
        \\    b.step("dependency-tool", "Run a tool").dependOn(&b.addRunArtifact(named).step);
        \\    // One only a module of another target's program needs, which no object here builds, and the
        \\    // program of a module whose tests the suite runs.
        \\    const paths = b.addOptions();
        \\    paths.addOptionPath("program", b.addExecutable(.{ .name = "named-tool", .root_module = b.createModule(.{ .root_source_file = b.path("ci/stale_named_tool.zig"), .target = b.graph.host, .optimize = .fast }) }).getEmittedBin());
        \\    const other = b.addExecutable(.{ .name = "path-tool", .root_module = b.createModule(.{ .root_source_file = b.path("ci/other_tool.zig"), .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }), .optimize = .debug }) });
        \\    other.root_module.addOptions("paths", paths);
        \\    b.step("path-tool", "A program").dependOn(&other.step);
        \\    const shared = b.createModule(.{ .root_source_file = b.path("ci/stale_shared_tool.zig"), .target = b.graph.host, .optimize = .debug });
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "shared-tests", .root_module = shared })).step);
        \\    b.step("shared-tool", "Run a tool").dependOn(&b.addExecutable(.{ .name = "shared-tool", .root_module = shared }).step);
        \\
    );
    const stale = try seam.build(a, io, .{ .argv = &.{ zig_exe, "build", "--cache-dir", try fixtureCache(a), "ci-check" }, .cwd = .{ .dir = .of(tmp.dir) } });
    errdefer std.debug.print("{s}\n", .{stale.stderr});
    try std.testing.expect(!command.succeeded(stale));
    try std.testing.expect(std.mem.find(u8, stale.stderr, "ci" ++ std.Io.Dir.path.sep_str ++ "stale_tool.zig:2:5: error: use of undeclared identifier 'renamed_since'") != null);
    try std.testing.expect(std.mem.find(u8, stale.stderr, "ci" ++ std.Io.Dir.path.sep_str ++ "stale_dependency_tool.zig:2:5: error: use of undeclared identifier 'renamed_since'") != null);
    for ([_][]const u8{ "ci" ++ std.Io.Dir.path.sep_str ++ "stale_named_tool.zig:4:8: error:", "ci" ++ std.Io.Dir.path.sep_str ++ "stale_shared_tool.zig:4:8: error:" }) |at| try std.testing.expect(std.mem.find(u8, stale.stderr, at) != null);
    try std.testing.expect(std.mem.find(u8, stale.stderr, "stale-tool") != null);
    try std.testing.expect(std.mem.find(u8, stale.stderr, "other-tool") == null);
}

test "a program for this machine that imports the package's modules is no part of ci-check for another target, and the consumer's program is built for the target its modules are" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // visor's shape, on its release run: the consumer's program reaches a call into
    // Windows' ntdll, which a root for another system cannot import. The call alone goes unnoticed
    // where the machine's code is position independent, and another processor's shows in std alone,
    // so each root compares its system and processor with its module's.
    const sample = try tmp.dir.readFileAlloc(io, "src/sample.zig", a, .limited(1 << 20));
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{
        sample,
        \\
        \\/// The system this module is built for, and the processor.
        \\pub const system = @import("builtin").target.os.tag;
        \\pub const processor = @import("builtin").target.cpu.arch;
        \\
        \\/// Closes nothing, by Windows' own library.
        \\pub fn close() void {
        \\    if (system == .windows) @import("std").os.windows.CloseHandle(@import("std").os.windows.INVALID_HANDLE_VALUE);
        \\}
        \\
    }) });
    const program =
        \\const sample = @import("preflight_sample");
        \\
        \\comptime {
        \\    if (@import("builtin").target.os.tag != sample.system) @compileError("a root for one system over a module for another");
        \\    if (@import("builtin").target.cpu.arch != sample.processor) @compileError("a root for one processor over a module for another");
        \\}
        \\
        \\pub fn main() void {
        \\    sample.close();
        \\}
        \\
    ;
    for ([_][]const u8{ "ci/consumer.zig", "ci/sample_tool.zig" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = program });
    try edit(a, tmp.dir, "build.zig", "    preflight.addCi(b, b, .{",
        \\    const tool = b.createModule(.{ .root_source_file = b.path("ci/sample_tool.zig"), .target = b.graph.host, .optimize = .debug });
        \\    tool.addImport("preflight_sample", module);
        \\    b.step("sample-tool", "Run a tool over the package").dependOn(&b.addExecutable(.{ .name = "sample-tool", .root_module = tool }).step);
        \\    preflight.addCi(b, b, .{
    );
    try afterGate(a, tmp.dir,
        \\    // The program as `check-consumer` compiles it, without the consumers' builds beside it.
        \\    const alone = b.step("consumer-alone", "Compile the consumer's program");
        \\    if (b.top_level_steps.get("check-consumer")) |check| for (check.step.dependencies.items) |held| if (held.cast(std.Build.Step.Compile) != null) alone.dependOn(held);
        \\    // How many of the two `ci-check` compiles.
        \\    var compiled: usize = 0;
        \\    if (b.top_level_steps.get("ci-check")) |check| for (check.step.dependencies.items) |held| if (held.cast(std.Build.Step.Compile)) |compile| if (compile.root_module.root_source_file) |file| if (file == .src_path) for ([_][]const u8{ "ci/consumer.zig", "ci/sample_tool.zig" }) |path| {
        \\        if (std.mem.eql(u8, file.src_path.sub_path, b.graph.dupePath(path))) compiled += 1;
        \\    };
        \\    b.step("compiled-programs", "Fail, saying how many").dependOn(&b.addFail(b.fmt("ci-check compiles {d} programs", .{compiled})).step);
        \\
    );
    // This system on another processor, and another system, whichever this machine is.
    const processor = if (builtin.target.cpu.arch == .x86_64) "aarch64" else "x86_64";
    const same_system = switch (builtin.target.os.tag) {
        .macos => "macos",
        .windows => "windows-gnu",
        else => "linux-gnu",
    };
    const other_system = if (builtin.target.os.tag == .windows) "-Dtarget=x86_64-linux-gnu" else "-Dtarget=x86_64-windows-gnu";
    for ([_][]const u8{ "-Dtarget=" ++ processor ++ "-" ++ same_system, other_system }) |other| {
        const checked = try buildFixture(a, tmp.dir, &.{ "ci-check", "consumer-alone", other });
        if (!command.succeeded(checked)) std.debug.print("{s}: {s}\n", .{ other, checked.stderr });
        try std.testing.expect(command.succeeded(checked));
    }
    // A package that links two libraries, and two more given as files: no object for Windows holds
    // two of either.
    try edit(a, tmp.dir, "build.zig", "    const tool = b.createModule(.{ .root_source_file = b.path(\"ci/sample_tool.zig\")",
        \\    for ([_][]const u8{ "one", "two", "three", "four" }, 0..) |name, at| {
        \\        const library = b.addLibrary(.{ .name = name, .linkage = .static, .root_module = b.createModule(.{ .target = target, .optimize = optimize }) });
        \\        library.root_module.addCSourceFile(.{ .file = b.path(b.fmt("src/{s}.c", .{name})) });
        \\        if (at < 2) module.linkLibrary(library) else module.addObjectFile(library.getEmittedBin());
        \\    }
        \\    const tool = b.createModule(.{ .root_source_file = b.path("ci/sample_tool.zig")
    );
    for ([_][]const u8{ "one", "two", "three", "four" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = try a.print("src/{s}.c", .{name}), .data = try a.print("int {s}(void) {{ return 1; }}\n", .{name}) });
    for ([_][]const []const u8{ &.{"consumer-alone"}, &.{ "ci-check", "consumer-alone", "-Dtarget=x86_64-windows-gnu" } }) |steps| {
        const linked = try buildFixture(a, tmp.dir, steps);
        if (!command.succeeded(linked)) std.debug.print("two libraries, {s}: {s}\n", .{ steps[steps.len - 1], linked.stderr });
        try std.testing.expect(command.succeeded(linked));
    }
    // This machine's own check still compiles both.
    const here = try buildFixture(a, tmp.dir, &.{"compiled-programs"});
    if (std.mem.find(u8, here.stderr, "ci-check compiles 2 programs") == null) std.debug.print("{s}\n", .{here.stderr});
    try std.testing.expect(std.mem.find(u8, here.stderr, "ci-check compiles 2 programs") != null);
}

test "a manifest whose version is not the changelog's newest release fails the lint by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A release cut by hand that wrote the changelog and left the manifest.
    try edit(a, tmp.dir, "CHANGELOG.md", "## [Unreleased]\n", "## [Unreleased]\n\n## [0.1.0] - 2026-10-21\n\n### Added\n\n- The sample.\n");
    const result = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    try std.testing.expect(result.term == .exited and result.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, result.stderr, "build.zig.zon: .version is 0.0.0 and CHANGELOG.md's newest release is 0.1.0") != null);
}

test "a package with a release behind it passes the lint: the module its build exports is the one its build.zig names, on every host" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "CHANGELOG.md", "## [Unreleased]\n", "## [Unreleased]\n\n## [0.1.0] - 2026-10-21\n");
    try edit(a, tmp.dir, "build.zig.zon", ".version = \"0.0.0\"", ".version = \"0.1.0\"");
    try fixtureGit(a, tmp.dir, &.{ "init", "--quiet", "--initial-branch=main" });
    try fixtureGit(a, tmp.dir, &.{ "add", "build.zig", "build.zig.zon", "src", "ci", "LICENSE", "README.md", "CHANGELOG.md" });
    try fixtureGit(a, tmp.dir, &.{ "commit", "--quiet", "-m", "Release v0.1.0" });
    try fixtureGit(a, tmp.dir, &.{ "tag", "v0.1.0" });
    // Without glint: the release check compares the surface with the last tag's.
    const result = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
}

/// The fixture with no shakedown among its dependencies.
fn withoutShakedown(a: std.mem.Allocator, dir: std.Io.Dir) !void {
    const shakedown = try shakedownPin(a);
    try edit(a, dir, "build.zig.zon", try a.print(", .shakedown = .{{ .url = \"{f}\", .hash = \"{f}\", .lazy = true }}", .{ std.zig.fmtString(shakedown.url), std.zig.fmtString(shakedown.hash) }), "");
}

/// The fixture as a stranger's project: its configuration names no policy, its glint.json no
/// profile.
fn adapting(dir: std.Io.Dir) !void {
    try dir.writeFile(std.testing.io, .{ .sub_path = "ci/preflight.json", .data = "{}\n" });
    try dir.writeFile(std.testing.io, .{ .sub_path = "glint.json", .data = "{}\n" });
}

test "a test the default build compiles ReleaseFast passes the lint, and a program it installs ReleaseFast fails it by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const anchor = "    b.step(\"check\", \"Compile the sample\").dependOn(&tests.step);\n";
    // The suite again in ReleaseFast, compiled by the default build, as shuttle's is: it ships nothing.
    try edit(a, tmp.dir, "build.zig", anchor, anchor ++
        \\    const fast = b.addTest(.{ .name = "sample-fast", .root_module = b.createModule(.{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = .fast }) });
        \\    b.getInstallStep().dependOn(&fast.step);
        \\
    );
    // Without glint, here and below: the build's own check refuses the artifact.
    const compiled = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    if (!command.succeeded(compiled)) std.debug.print("{s}\n", .{compiled.stderr});
    try std.testing.expect(command.succeeded(compiled));
    try tmp.dir.createDirPath(std.testing.io, "tool");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "tool/main.zig", .data = "pub fn main() void {}\n" });
    try edit(a, tmp.dir, "build.zig", anchor, anchor ++
        \\    b.installArtifact(b.addExecutable(.{ .name = "sample-tool", .root_module = b.createModule(.{ .root_source_file = b.path("tool/main.zig"), .target = target, .optimize = .fast }) }));
        \\
    );
    const installed = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    try std.testing.expect(!command.succeeded(installed));
    try std.testing.expect(std.mem.find(u8, installed.stderr, "release: sample-tool is installed fast although no mode was chosen") != null);
    // The suite again in another mode is named as read once, which refuses nothing.
    try std.testing.expect(std.mem.find(u8, installed.stderr, "release: sample-fast") == null);
}

test "a program the package's build installs ReleaseFast fails the lint of its development build, and passes once Config.release_fast names it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // As bay lays a development build out: a root of its own under the package, which has the
    // package as a dependency, so the package's build runs on a builder of its own.
    try tmp.dir.createDirPath(io, "development");
    var development = try tmp.dir.openDir(io, "development", .{});
    defer development.close(io);
    const manifest = try seam.packageFile(io, tmp.dir, "build.zig.zon", a);
    const package_root = try std.Io.Dir.cwd().realPathFileAlloc(io, root, a);
    const relative = try std.Io.Dir.path.relativeAlloc(a, package_root, null, try development.realPathFileAlloc(io, ".", a), package_root);
    const shakedown = try shakedownPin(a);
    try development.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try a.print(".{{ .name = .development, .version = \"0.0.0\", .minimum_zig_version = \"0.17.0\", .fingerprint = 0xc0d6212a5c1d3a27, .paths = .{{\"\"}}, .dependencies = .{{ .preflight_sample = .{{ .path = \"..\" }}, .preflight = .{{ .path = \"{f}\" }}, .shakedown = .{{ .url = \"{f}\", .hash = \"{f}\", .lazy = true }} }} }}", .{ std.zig.fmtString(relative), std.zig.fmtString(shakedown.url), std.zig.fmtString(shakedown.hash) }) });
    try linkPackages(a, development, package_root);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try a.print("{s}.dependencies = .{{}} }}", .{manifest[0 .. std.mem.find(u8, manifest, ".dependencies = ") orelse return error.TestUnexpectedResult]}) });
    try tmp.dir.createDirPath(io, "tool");
    try tmp.dir.writeFile(io, .{ .sub_path = "tool/main.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    _ = b.addModule("preflight_sample", .{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
        \\    b.installArtifact(b.addExecutable(.{ .name = "sample-tool", .root_module = b.createModule(.{ .root_source_file = b.path("tool/main.zig"), .target = target, .optimize = .fast }) }));
        \\}
        \\
    });
    // `refusals`: what the lint refuses as the build is configured, and nothing it runs.
    const gate_build =
        \\const std = @import("std");
        \\const preflight = @import("preflight");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const package = b.dependency("preflight_sample", .{ .target = target, .optimize = optimize });
        \\    const step = b.step("test", "Run the sample tests");
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = package.module("preflight_sample") })).step);
        \\    preflight.addCi(b, package.builder, .{ .tests = step });
        \\    const refusals = b.step("refusals", "What the lint refuses of the build");
        \\    for (b.top_level_steps.get("lint").?.step.dependencies.items) |needed| if (needed.cast(std.Build.Step.Fail) != null) refusals.dependOn(needed);
        \\}
        \\
    ;
    try development.writeFile(io, .{ .sub_path = "build.zig", .data = gate_build });
    const refused = try buildFixture(a, development, &.{"refusals"});
    errdefer std.debug.print("{s}\n", .{refused.stderr});
    try std.testing.expect(!command.succeeded(refused));
    try std.testing.expect(std.mem.find(u8, refused.stderr, "release: sample-tool is installed fast although no mode was chosen") != null);
    // The caller chose a mode, by either of Zig's ways to: what is installed is its own.
    for ([_][]const u8{ "-Doptimize=fast", "--release=fast" }) |choice| {
        const chosen = try buildFixture(a, development, &.{ "refusals", choice });
        if (!command.succeeded(chosen)) std.debug.print("{s}: {s}\n", .{ choice, chosen.stderr });
        try std.testing.expect(command.succeeded(chosen));
    }
    try edit(a, development, "build.zig", ".{ .tests = step }", ".{ .tests = step, .release_fast = &.{.{ .artifact = \"sample-tool\", .reason = \"measured\" }} }");
    const named = try buildFixture(a, development, &.{"refusals"});
    if (!command.succeeded(named)) std.debug.print("{s}\n", .{named.stderr});
    try std.testing.expect(command.succeeded(named));
}

test "without the strict policy a shipped ban only reports, in a release's run too, the CHANGELOG is the project's own, a program installed ReleaseFast is its choice, and a policy misspelt is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try adapting(tmp.dir);
    // Each on one fixture, read by one lint, as the strict policy refuses each (the tests
    // before): a shipped ban, a pointer made of an integer (P007);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "pub fn at(address: usize) *const u8 {\n    return @ptrFromInt(address);\n}\ntest {}\n" });
    // a CHANGELOG that is not bay's to read here;
    try edit(a, tmp.dir, "CHANGELOG.md", "## [Unreleased]\n", "## [Unreleased]\n\n## [0.1.0] - 2026-10-21\n\n### Added\n\n- The sample.\n");
    // and a program the build installs ReleaseFast.
    const anchor = "    b.step(\"check\", \"Compile the sample\").dependOn(&tests.step);\n";
    try tmp.dir.createDirPath(io, "tool");
    try tmp.dir.writeFile(io, .{ .sub_path = "tool/main.zig", .data = "pub fn main() void {}\n" });
    try edit(a, tmp.dir, "build.zig", anchor, anchor ++
        \\    b.installArtifact(b.addExecutable(.{ .name = "sample-tool", .root_module = b.createModule(.{ .root_source_file = b.path("tool/main.zig"), .target = target, .optimize = .fast }) }));
        \\
    );
    // The ban reported, and nothing failing.
    const adapted = try lintFixture(a, tmp.dir);
    if (!command.succeeded(adapted) or std.mem.find(u8, adapted.stderr, "P007") == null) std.debug.print("{s}\n", .{adapted.stderr});
    try std.testing.expect(command.succeeded(adapted));
    try std.testing.expect(std.mem.find(u8, adapted.stderr, "P007") != null);
    try std.testing.expect(!failedAt(adapted.stderr, "P007", "src/sample.zig:2:"));
    // The release tier fails on no more than the project's profile does.
    const release = try lintFixtureWith(a, tmp.dir, &.{"-Dci-release"});
    if (!command.succeeded(release) or std.mem.find(u8, release.stderr, "P007") == null) std.debug.print("{s}\n", .{release.stderr});
    try std.testing.expect(command.succeeded(release));
    try std.testing.expect(std.mem.find(u8, release.stderr, "P007") != null);
    try std.testing.expect(!failedAt(release.stderr, "P007", "src/sample.zig:2:"));
    // A policy misspelt is refused by name, never read as none.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/preflight.json", .data = "{\"policy\": \"strcit\"}\n" });
    const misspelt = try lintFixture(a, tmp.dir);
    try std.testing.expect(!command.succeeded(misspelt));
    try std.testing.expect(std.mem.find(u8, misspelt.stderr, "the one policy is \"strict\"") != null);
}

test "hosted output appends to existing records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "output", .data = "kept=yes\n" });
    const output = try tmp.dir.realPathFileAlloc(io, "output", a);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("GITHUB_OUTPUT", output);
    _ = env.swapRemove("GITHUB_STEP_SUMMARY");
    // The held checks, as every fixture build takes them: the claim is the program's, and
    // preflight's root build compiled it from cold in the fixtures' cache for it, two minutes
    // of a hosted shard.
    const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{"setup"}), .cwd = .{ .path = root }, .environ_map = &env });
    if (result.term != .exited or result.term.exited != 0) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(result.term == .exited and result.term.exited == 0);
    const text = try tmp.dir.readFileAlloc(io, "output", a, .limited(1024 * 1024));
    try std.testing.expect(std.mem.startsWith(u8, text, "kept=yes\nglobal="));
}

test "compiled caches never skip a second CI execution" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\test "runs each time" {
        \\    const std = @import("std");
        \\    const io = std.testing.io;
        \\    const file = try std.Io.Dir.cwd().createFile(io, "executions", .{ .truncate = false, .read = true });
        \\    defer file.close(io);
        \\    var buffer: [32]u8 = undefined;
        \\    var writer = file.writer(io, &buffer);
        \\    writer.pos = (try file.stat(io)).size;
        \\    try writer.interface.writeByte('x');
        \\    try writer.interface.flush();
        \\}
        \\
    });
    const format = try seam.build(a, io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(format.term == .exited and format.term.exited == 0);
    for (0..2) |_| {
        const result = try buildFixture(a, tmp.dir, &.{ "ci", "-Dci-lint=false" });
        if (result.term != .exited or result.term.exited != 0) std.debug.print("{s}", .{result.stderr});
        try std.testing.expect(result.term == .exited and result.term.exited == 0);
        if (tmp.dir.access(io, "executions", .{})) |_| {} else |_| std.debug.print("{s}", .{result.stderr});
    }
    try std.testing.expectEqualStrings("xx", try tmp.dir.readFileAlloc(io, "executions", a, .limited(32)));
}

test "compile-only test graph builds foreign binaries without executing failing tests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data = "test \"must not run\" { return error.ExecutedCompileOnlyTest; }\n" });
    const result = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dtarget=x86_64-windows-gnu" });
    if (result.term != .exited or result.term.exited != 0) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(result.term == .exited and result.term.exited == 0);
}

test "the semantic check catches an error only a target's or a mode's analysis reaches, and emits nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // As the review's probe: an error in a Windows branch and one in a ReleaseSmall branch,
    // which no compile for another target or mode analyzes.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const builtin = @import("builtin");
        \\fn windowsOnly() u32 {
        \\    if (builtin.os.tag == .windows) {
        \\        const wrong: u32 = "an error only Windows compiles";
        \\        return wrong;
        \\    }
        \\    return 1;
        \\}
        \\fn smallOnly() u32 {
        \\    if (builtin.mode == .small) {
        \\        const wrong: u8 = 300;
        \\        return wrong;
        \\    }
        \\    return 2;
        \\}
        \\pub fn run() u32 {
        \\    return windowsOnly() + smallOnly();
        \\}
        \\test "run" {
        \\    _ = run();
        \\}
        \\
    });
    const Case = struct { target: []const u8, optimize: []const u8, err: ?[]const u8 };
    for ([_]Case{
        .{ .target = "x86_64-linux-gnu", .optimize = "debug", .err = null },
        // Zig names the file as the system writes it.
        .{ .target = "x86_64-windows-gnu", .optimize = "debug", .err = "src" ++ std.Io.Dir.path.sep_str ++ "sample.zig:4:28: error: expected type 'u32'" },
        .{ .target = "x86_64-linux-gnu", .optimize = "small", .err = "src" ++ std.Io.Dir.path.sep_str ++ "sample.zig:11:27: error: type 'u8' cannot represent integer value '300'" },
    }) |case| {
        const result = try buildFixture(a, tmp.dir, &.{ "ci-check", try a.print("-Dtarget={s}", .{case.target}), try a.print("-Doptimize={s}", .{case.optimize}), "-Dci-lint=false", "-Dci-semantic=true", "--verbose" });
        if (case.err) |expected| {
            if (command.succeeded(result) or std.mem.find(u8, result.stderr, expected) == null) std.debug.print("{s} {s}:\n{s}\n", .{ case.target, case.optimize, result.stderr });
            try std.testing.expect(!command.succeeded(result));
            try std.testing.expect(std.mem.find(u8, result.stderr, expected) != null);
        } else {
            if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
            try std.testing.expect(command.succeeded(result));
        }
        // Each object is analyzed, none emitted: every compile of the sample says so.
        var compiles: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, result.stderr, '\n');
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, " build-obj ") == null and std.mem.find(u8, line, " test-obj ") == null) continue;
            // The path as the system writes it, quoted on Windows: `src\\sample.zig`.
            if (std.mem.find(u8, line, "src/sample.zig") == null and std.mem.find(u8, line, "src\\\\sample.zig") == null) continue;
            compiles += 1;
            try std.testing.expect(std.mem.find(u8, line, "-fno-emit-bin") != null);
            try std.testing.expect(std.mem.find(u8, line, "-femit-bin") == null);
        }
        try std.testing.expect(compiles > 0);
    }
}

test "the cross job's checks take the preflight that runs them, and compile none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Each check says, failing, how many compiles of preflight's program its graph holds.
    const script = try tmp.dir.readFileAlloc(io, "build.zig", a, .limited(1 << 20));
    const end = std.mem.find(u8, script, "\n}\n") orelse return error.TestExpectedBuildEnd;
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.concat(a, u8, &.{
        script[0 .. end + 1],
        \\    const check = &b.top_level_steps.get("ci-check").?.step;
        \\    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
        \\    const said = b.addFail(b.fmt("ci-check compiles {d} preflight", .{preflights(b, &seen, check)}));
        \\    b.step("preflights", "Say what ci-check compiles of preflight").dependOn(&said.step);
        \\    check.dependOn(&said.step);
        \\}
        \\
        \\fn preflights(b: *std.Build, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void), step: *std.Build.Step) usize {
        \\    if ((seen.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) return 0;
        \\    var count: usize = 0;
        \\    if (step.cast(std.Build.Step.Compile)) |compile| {
        \\        if (std.mem.eql(u8, compile.name, "preflight-checks")) count += 1;
        \\        // The build makes a compile wait on its modules' generated files once configured.
        \\        for (compile.root_module.getGraph().modules) |module| if (module.root_source_file) |file| file.addStepDependencies(step);
        \\    }
        \\    for (step.dependencies.items) |needed| count += preflights(b, seen, needed);
        \\    return count;
        \\}
        \\
        ,
        script[end + 3 ..],
    }) });
    // The count sees a compile where there is one: the same check, given no preflight.
    const alone = try seam.build(a, io, .{ .argv = &.{ zig_exe, "build", "--cache-dir", try fixtureCache(a), "preflights", "-Dci-lint=false", "-Dci-semantic=true" }, .cwd = .{ .dir = .of(tmp.dir) } });
    errdefer std.debug.print("{s}\n", .{alone.stderr});
    try std.testing.expect(std.mem.find(u8, alone.stderr, "ci-check compiles 1 preflight") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"targets\":[\"x86_64-linux-gnu\"]}" });
    const crossed = try crossJob(a, tmp.dir, "x86_64-linux-gnu");
    errdefer std.debug.print("{s}\n", .{crossed.stderr});
    // The Debug check and the ReleaseSmall one.
    try std.testing.expectEqual(0, std.mem.count(u8, crossed.stderr, "ci-check compiles 1 preflight"));
    for ([_][]const u8{ "check x86_64-linux-gnu", "check ReleaseSmall x86_64-linux-gnu" }) |label| try std.testing.expect(std.mem.find(u8, crossed.stderr, label) != null);
    try std.testing.expect(std.mem.count(u8, crossed.stderr, "ci-check compiles 0 preflight") >= 2);
}

/// The release tier's cross job over the package in `dir`, checking `targets`, as its hosted
/// job runs it.
fn crossJob(a: std.mem.Allocator, dir: std.Io.Dir, targets: []const u8) !seam.Ran {
    const io = std.testing.io;
    const fixture_root = try dir.realPathFileAlloc(io, ".", a);
    const owner = try std.Io.Dir.cwd().realPathFileAlloc(io, root, a);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("BUILD_ARGS", "");
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_TARGETS", targets);
    try env.put("GITHUB_WORKSPACE", fixture_root);
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    try env.put("STEP", "preflight-cross-release");
    return seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "--build-file", try std.Io.Dir.path.join(a, &.{ owner, "build.zig" }), try a.print("-Drepo-root={s}", .{fixture_root}), "run" }), .cwd = .{ .dir = .of(dir) }, .environ_map = &env });
}

test "the semantic check compiles each C source of a target once, in Debug, and none beside a check that does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A library of C alone, whose header the module's own C reads, and which the build installs.
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n",
        \\    const vendored = b.addLibrary(.{ .name = "vendored", .linkage = .static, .root_module = b.createModule(.{ .target = target, .optimize = optimize }) });
        \\    vendored.root_module.addCSourceFiles(.{ .files = &.{ "src/c/one.c", "src/c/two.c" } });
        \\    vendored.installHeader(b.path("src/c/vendored.h"), "vendored.h");
        \\    b.installArtifact(vendored);
        \\    module.linkLibrary(vendored);
        \\    module.addCSourceFile(.{ .file = b.path("src/c/own.c") });
        \\    module.addCSourceFile(.{ .file = b.path("src/c/beside.c") });
        \\    const tests = b.addTest(.{ .root_module = module });
        \\
    );
    try tmp.dir.createDirPath(io, "src/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/c/vendored.h", .data = "int one(int x);\nint two(int x);\n" });
    // A module that reads libc's headers and leaves libc to what imports it, as Zig lets it.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const inner = b.createModule(.{ .root_source_file = b.path("src/inner.zig"), .target = target, .optimize = optimize });
        \\    inner.addCSourceFile(.{ .file = b.path("src/c/heap.c") });
        \\    step.dependOn(&b.addTest(.{ .name = "inner", .root_module = b.createModule(.{ .root_source_file = b.path("src/inner_test.zig"), .target = target, .optimize = optimize, .link_libc = true, .imports = &.{.{ .name = "inner", .module = inner }} }) }).step);
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "src/inner.zig", .data = "pub extern fn heap(n: usize) ?*anyopaque;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/inner_test.zig", .data = "test \"heap\" {\n    _ = @import(\"inner\").heap(1);\n}\n" });
    // Each fails where it is not compiled in Debug.
    const debug = "#ifdef NDEBUG\n#error \"not in Debug\"\n#endif\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "src/c/one.c", .data = debug ++ "int one(int x) { return x + 1; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/c/two.c", .data = debug ++ "int two(int x) { return x + 2; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/c/own.c", .data = debug ++ "#include <vendored.h>\nint own(int x) { return one(x) + two(x); }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/c/beside.c", .data = debug ++ "int beside(int x) { return x + 3; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/c/heap.c", .data = debug ++ "#include <stdlib.h>\nvoid *heap(size_t n) { return malloc(n); }\n" });
    for ([_][]const u8{ "x86_64-linux-gnu", "x86_64-windows-gnu" }) |target| {
        const base = [_][]const u8{ "ci-check", try a.print("-Dtarget={s}", .{target}), "-Dci-lint=false", "-Dci-semantic=true", "--verbose" };
        for ([_]struct { args: []const []const u8, compiles: usize }{
            .{ .args = &.{"-Doptimize=debug"}, .compiles = 1 },
            .{ .args = &.{"-Doptimize=small"}, .compiles = 1 },
            .{ .args = &.{ "-Doptimize=small", "-Dci-sources=false" }, .compiles = 0 },
        }) |case| {
            const result = try buildFixture(a, tmp.dir, try std.mem.concat(a, []const u8, &.{ &base, case.args }));
            errdefer std.debug.print("{s} {s}:\n{s}\n", .{ target, case.args[0], result.stderr });
            try std.testing.expect(command.succeeded(result));
            const files = [_][]const u8{ "one.c", "two.c", "own.c", "beside.c", "heap.c" };
            for (files) |file| {
                var compiles: usize = 0;
                var lines = std.mem.tokenizeScalar(u8, result.stderr, '\n');
                while (lines.next()) |line| {
                    if (std.mem.find(u8, line, " build-obj ") == null and std.mem.find(u8, line, " test-obj ") == null) continue;
                    if (std.mem.find(u8, line, file) != null) compiles += 1;
                }
                errdefer std.debug.print("{s}: {d} compiles\n", .{ file, compiles });
                try std.testing.expectEqual(case.compiles, compiles);
            }
            // The library's object and one for each module's own; a COFF compile holds one source.
            var objects: usize = 0;
            var commands = std.mem.tokenizeScalar(u8, result.stderr, '\n');
            while (commands.next()) |line| {
                if (std.mem.find(u8, line, " build-obj ") == null) continue;
                // By name, as above: Windows quotes each path.
                for (files) |file| if (std.mem.find(u8, line, file) != null) {
                    objects += 1;
                    break;
                };
            }
            const each: usize = if (std.mem.find(u8, target, "windows") != null) 5 else 3;
            try std.testing.expectEqual(case.compiles * each, objects);
        }
    }
    // An error in the module's own C still fails the check that compiles it.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/c/own.c", .data = "#error \"broken C\"\n" });
    const broken = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dtarget=x86_64-linux-gnu", "-Dci-lint=false", "-Dci-semantic=true" });
    try std.testing.expect(!command.succeeded(broken));
    try std.testing.expect(std.mem.find(u8, broken.stderr, "broken C") != null);
}

test "a file a dependency's build generates is made once, whichever of the build's steps reach it: two instances of the dependency compile one source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A C library whose source its own build generates, as ztypeset patches HarfBuzz's.
    try tmp.dir.createDirPath(io, "grown");
    try tmp.dir.writeFile(io, .{ .sub_path = "grown/build.zig.zon", .data = ".{ .name = .preflight_sample, .version = \"0.0.0\", .minimum_zig_version = \"0.17.0\", .fingerprint = 0x546013632b7c91e4, .paths = .{\"\"} }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "grown/build.zig", .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const grow = b.addExecutable(.{ .name = "grow", .root_module = b.createModule(.{ .root_source_file = b.path("grow.zig"), .target = b.graph.host, .optimize = .debug }) });
        \\    const library = b.addLibrary(.{ .name = "grown", .linkage = .static, .root_module = b.createModule(.{ .target = target, .optimize = optimize }) });
        \\    library.root_module.addCSourceFile(.{ .file = b.addRunArtifact(grow).addOutputFileArg("grown.c") });
        \\    b.installArtifact(library);
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "grown/grow.zig", .data =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
        \\    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = "int grown(void) { return 7; }\n" });
        \\}
        \\
    });
    try edit(a, tmp.dir, "build.zig.zon", ".dependencies = .{", ".dependencies = .{ .grown = .{ .path = \"grown\" },");
    // The tests link one instance, and a program of the package's, which no test reaches, another.
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n",
        \\    module.linkLibrary(b.dependency("grown", .{ .target = target, .optimize = .debug }).artifact("grown"));
        \\    const user = b.addExecutable(.{ .name = "user", .root_module = b.createModule(.{ .root_source_file = b.path("src/user.zig"), .target = target, .optimize = optimize }) });
        \\    user.root_module.linkLibrary(b.dependency("grown", .{ .target = target, .optimize = .safe }).artifact("grown"));
        \\    b.installArtifact(user);
        \\    const tests = b.addTest(.{ .root_module = module });
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "src/user.zig", .data = "extern fn grown() c_int;\npub fn main() void {\n    _ = grown();\n}\n" });
    const result = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dtarget=x86_64-linux-gnu", "-Doptimize=debug", "-Dci-lint=false", "-Dci-semantic=true", "--verbose" });
    errdefer std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    // Each instance has its compile, and both read one file: Zig takes the second as done.
    var sources: std.array_hash_map.String(void) = .empty;
    var compiles: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, result.stderr, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, " build-obj ") == null) continue;
        var args = std.mem.tokenizeAny(u8, line, " '\"");
        while (args.next()) |arg| if (std.mem.endsWith(u8, arg, "grown.c")) {
            try sources.put(a, arg, {});
            compiles += 1;
        };
    }
    try std.testing.expectEqual(2, compiles);
    try std.testing.expectEqual(1, sources.count());
}

test "the cross check gives a module's C libc where every compile of the module links it: a public module's own compile does only where the module says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const Case = struct { file: []const u8, include: []const u8, flag: []const u8 };
    for ([_]Case{
        .{ .file = "heap.c", .include = "stdlib.h", .flag = "link_libc" },
        .{ .file = "heap.cpp", .include = "cstddef", .flag = "link_libcpp" },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try fixture(a, tmp.dir);
        // The module's tests link the library, and the module, which a consumer imports, does not.
        // The C library beside it gets the library from the one it links alone.
        try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n", try std.mem.concat(a, u8, &.{
            "    step.dependOn(&b.addRunArtifact(tests).step);\n",
            "    const inner = b.addModule(\"inner\", .{ .root_source_file = b.path(\"src/inner.zig\"), .target = target, .optimize = optimize });\n",
            "    inner.addCSourceFile(.{ .file = b.path(\"src/c/",
            case.file,
            "\") });\n",
            "    step.dependOn(&b.addTest(.{ .name = \"inner\", .root_module = b.createModule(.{ .root_source_file = b.path(\"src/inner_test.zig\"), .target = target, .optimize = optimize, .",
            case.flag,
            " = true, .imports = &.{.{ .name = \"inner\", .module = inner }} }) }).step);\n",
            "    const base = b.addLibrary(.{ .name = \"base\", .linkage = .static, .root_module = b.createModule(.{ .target = target, .optimize = optimize, .",
            case.flag,
            " = true }) });\n",
            "    base.root_module.addCSourceFile(.{ .file = b.path(\"src/c/base.c\") });\n",
            "    const over = b.addLibrary(.{ .name = \"over\", .linkage = .static, .root_module = b.createModule(.{ .target = target, .optimize = optimize }) });\n",
            "    over.root_module.addCSourceFile(.{ .file = b.path(\"src/c/over_",
            case.file,
            "\") });\n",
            "    over.root_module.linkLibrary(base);\n",
            "    b.installArtifact(over);\n",
        }));
        try tmp.dir.createDirPath(io, "src/c");
        try tmp.dir.writeFile(io, .{ .sub_path = "src/inner.zig", .data = "pub const size = 1;\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "src/inner_test.zig", .data = "test \"inner\" {\n    _ = @import(\"inner\").size;\n}\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "src/c/base.c", .data = "int base(int x) { return x + 1; }\n" });
        const source = try a.print("#include <{s}>\nint heap(int x) {{ return x + (int)sizeof(size_t); }}\n", .{case.include});
        for ([_][]const u8{ "", "over_" }) |prefix| try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.concat(a, u8, &.{ "src/c/", prefix, case.file }), .data = source });
        for ([_]bool{ false, true }) |says| {
            if (says) try edit(a, tmp.dir, "build.zig", "    inner.addCSourceFile(", try a.print("    inner.{s} = true;\n    inner.addCSourceFile(", .{case.flag}));
            for ([_][]const u8{ "x86_64-linux-gnu", "x86_64-windows-gnu" }) |target| {
                const result = try buildFixture(a, tmp.dir, &.{ "ci-check", try a.print("-Dtarget={s}", .{target}), "-Doptimize=debug", "-Dci-lint=false", "-Dci-semantic=true" });
                errdefer std.debug.print("{s} {s}, the module {s}:\n{s}\n", .{ target, case.file, if (says) "links it" else "does not", result.stderr });
                try std.testing.expectEqual(says, command.succeeded(result));
                // The module's source alone is refused, for the header its tests alone would find.
                const missing = try a.print("'{s}' file not found", .{case.include});
                try std.testing.expectEqual(@as(usize, @intFromBool(!says)), std.mem.count(u8, result.stderr, missing));
                try std.testing.expect(std.mem.find(u8, result.stderr, "over_heap") == null or says);
            }
        }
    }
}

test "the semantic check analyzes each public module's API: a public function nothing calls, refused on one target, fails that target's check alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A module's object analyzes what its root reaches, and no test calls
    // `windowsHandle`, so the cross job passed a library whose consumer's Windows build failed.
    const refused =
        \\const builtin = @import("builtin");
        \\pub fn windowsHandle() u32 {
        \\    if (builtin.os.tag == .windows) @compileError("no Windows handle in this library");
        \\    return 1;
        \\}
        \\test "run" {}
        \\
    ;
    const Case = struct { source: []const u8, target: []const u8, fails: bool };
    for ([_]Case{
        .{ .source = refused, .target = "x86_64-windows-gnu", .fails = true },
        .{ .source = refused, .target = "x86_64-linux-gnu", .fails = false },
        // Without the refusal, Windows passes: the failure is the API root's analysis of it.
        .{ .source = "pub fn windowsHandle() u32 {\n    return 1;\n}\ntest \"run\" {}\n", .target = "x86_64-windows-gnu", .fails = false },
    }) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = case.source });
        const result = try buildFixture(a, tmp.dir, &.{ "ci-check", try a.print("-Dtarget={s}", .{case.target}), "-Doptimize=debug", "-Dci-lint=false", "-Dci-semantic=true" });
        const named = std.mem.find(u8, result.stderr, "no Windows handle in this library") != null;
        if (command.succeeded(result) == case.fails or named != case.fails) std.debug.print("{s}:\n{s}\n", .{ case.target, result.stderr });
        try std.testing.expectEqual(case.fails, !command.succeeded(result));
        try std.testing.expectEqual(case.fails, named);
    }
}

test "the semantic check passes a freestanding target: the API root is an object and the tests are named by a runner that needs no system, both analyzed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // cloak's wasm32-freestanding check: the API root compiled as a test's object held Zig's
    // test runner, and the package's tests held preflight's, whose threaded Io, stdout and
    // process arguments std has none of with no system, whatever the package declares.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\pub const Counter = struct {
        \\    count: u32 = 0,
        \\    pub fn add(c: *Counter, n: u32) void {
        \\        c.count += n;
        \\    }
        \\};
        \\pub fn twice(n: u32) u32 {
        \\    return n * 2;
        \\}
        \\
    });
    for ([_][]const u8{ "debug", "small" }) |optimize| {
        const result = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dtarget=wasm32-freestanding", try a.print("-Doptimize={s}", .{optimize}), "-Dci-lint=false", "-Dci-semantic=true" });
        if (!command.succeeded(result)) std.debug.print("{s}:\n{s}\n", .{ optimize, result.stderr });
        try std.testing.expect(command.succeeded(result));
    }
    // Its tests are analyzed for the target all the same, by a runner that needs no system: one
    // refused there fails the check.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\pub fn twice(n: u32) u32 {
        \\    return n * 2;
        \\}
        \\test "twice" {
        \\    if (@import("builtin").os.tag == .freestanding) @compileError("a test analyzed with no system");
        \\    _ = twice(2);
        \\}
        \\
    });
    const refused = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dtarget=wasm32-freestanding", "-Doptimize=debug", "-Dci-lint=false", "-Dci-semantic=true" });
    if (command.succeeded(refused) or std.mem.find(u8, refused.stderr, "a test analyzed with no system") == null) std.debug.print("{s}\n", .{refused.stderr});
    try std.testing.expect(!command.succeeded(refused));
    try std.testing.expect(std.mem.find(u8, refused.stderr, "a test analyzed with no system") != null);
}

test "ci-check compiles an exported module that names no target for the tests' target, its C among it, and the lint reads it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // As most libraries export theirs: a root file alone, whose target is its importer's.
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n",
        \\    const plain = b.addModule("sample_plain", .{ .root_source_file = b.path("src/plain.zig") });
        \\    plain.addCSourceFiles(.{ .files = &.{ "src/one.c", "src/two.c" } });
        \\    const tests = b.addTest(.{ .root_module = module });
        \\
    );
    try edit(a, tmp.dir, "ci/layers.zig", "&.{\"src/sample.zig\"} }", "&.{ \"src/sample.zig\", \"src/plain.zig\" } }");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/one.c", .data = "int sample_one(void) { return 1; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/two.c", .data = "int sample_two(void) { return 2; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/plain.zig", .data =
        \\const builtin = @import("builtin");
        \\
        \\pub fn handle() u32 {
        \\    if (builtin.target.os.tag == .windows) @compileError("no Windows handle in this module");
        \\    return 1;
        \\}
        \\
    });
    const linted = try lintFixture(a, tmp.dir);
    if (!command.succeeded(linted)) std.debug.print("{s}\n", .{linted.stderr});
    try std.testing.expect(command.succeeded(linted));
    // Its docs are preflight's own program, whose target the package has no say in.
    try std.testing.expect(std.mem.find(u8, linted.stderr, "docs_sample_plain") == null);
    for ([_]struct { args: []const []const u8, fails: bool }{
        .{ .args = &.{"-Dtarget=x86_64-windows-gnu"}, .fails = false },
        .{ .args = &.{ "-Dtarget=x86_64-linux-gnu", "-Dci-semantic=true" }, .fails = false },
        // The target asked for, which the module never named: a public function nothing calls fails there.
        .{ .args = &.{ "-Dtarget=x86_64-windows-gnu", "-Dci-semantic=true" }, .fails = true },
    }) |case| {
        const result = try buildFixture(a, tmp.dir, try std.mem.concat(a, []const u8, &.{ &.{ "ci-check", "-Doptimize=debug", "-Dci-lint=false" }, case.args }));
        errdefer std.debug.print("{s}:\n{s}\n", .{ case.args[0], result.stderr });
        try std.testing.expectEqual(case.fails, !command.succeeded(result));
        try std.testing.expectEqual(case.fails, std.mem.find(u8, result.stderr, "no Windows handle in this module") != null);
    }
}

test "the semantic check leaves unnamed a public declaration a target conditional refuses with a @compileError branch, so the target it refuses passes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // conduit's `Child.waitTree` written as a target-limited declaration: on the target that
    // refuses it the API root must not name it, in each way a conditional writes the refusal.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const builtin = @import("builtin");
        \\fn handle() u32 {
        \\    return 1;
        \\}
        \\pub const off_windows = if (builtin.os.tag == .windows) @compileError("no Windows handle in this library") else handle;
        \\pub const on_posix = if (builtin.os.tag != .windows) handle else @compileError("no Windows handle in this library");
        \\pub const by_os = switch (builtin.os.tag) {
        \\    .windows => @compileError("no Windows handle in this library"),
        \\    else => handle,
        \\};
        \\test "run" {}
        \\
    });
    const result = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dtarget=x86_64-windows-gnu", "-Doptimize=debug", "-Dci-lint=false", "-Dci-semantic=true" });
    if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
}

test "check analyzes the builds the hardened, fuzzing, ThreadSanitizer and coverage runs make: a file two modules of the hardened build hold fails it, where the plain build passes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // shakedown's (df14904): a test module imports a file by path, and its graph holds
    // a `shakedown` that imports it too. The plain build never analyzes that `shakedown`; the
    // hardened build's runner imports it as its quarantine, and Zig refuses the file's two
    // modules. No `check` analyzed the hardened build, so only the hardened job failed.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/shared.zig", .data = "pub const word = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/quarantine.zig", .data = "pub const alloc = @import(\"real\").alloc;\npub const shared = @import(\"shared.zig\");\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/own.zig", .data = "const shared = @import(\"shared.zig\");\ntest \"shared\" {\n    try @import(\"std\").testing.expectEqual(1, shared.word);\n}\n" });
    const run_line = "step.dependOn(&b.addRunArtifact(tests).step);\n";
    try edit(a, tmp.dir, "build.zig", run_line, run_line ++
        \\    if (b.lazyDependency("shakedown", .{ .target = target, .optimize = optimize })) |shakedown| {
        \\        const quarantine = b.createModule(.{ .root_source_file = b.path("src/quarantine.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "real", .module = shakedown.module("shakedown") }} });
        \\        const own = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/own.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "shakedown", .module = quarantine }} }) });
        \\        step.dependOn(&b.addRunArtifact(own).step);
        \\    }
        \\
    );
    const plain = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dci-lint=false" });
    if (!command.succeeded(plain)) std.debug.print("{s}\n", .{plain.stderr});
    try std.testing.expect(command.succeeded(plain));
    const result = try buildFixture(a, tmp.dir, &.{ "check", "-Dci-lint=false" });
    // Zig names the file with the host's separator (`src\shared.zig` on Windows).
    const named = std.mem.find(u8, result.stderr, "shared.zig:1:1: error: file exists in modules") != null and std.mem.find(u8, result.stderr, "preflight_quarantine") != null;
    if (command.succeeded(result) or !named) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(named);
}

test "check holds the builds it analyzes side by side to the jobs of the build it is in, where the package has a check of its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The sample's `check` is its own, which preflight's builds join. In a package of that shape,
    // `check` under a -j that fits the machine's memory ran out of it, each of these builds taking a job per CPU.
    // A source of the tests a program writes, which says the jobs it was told in the builds
    // `check` analyzes.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/says.zig", .data = "const std = @import(\"std\");\n\npub fn main(init: std.process.Init) !void {\n    const args = try init.minimal.args.toSlice(init.arena.allocator());\n    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = \"\" });\n    std.debug.print(\"told: {s} {s}\\n\", .{ args[2], init.environ_map.get(\"PREFLIGHT_JOBS\") orelse \"none\" });\n}\n" });
    const run_line = "step.dependOn(&b.addRunArtifact(tests).step);\n";
    try edit(a, tmp.dir, "build.zig", run_line, run_line ++
        \\    const says = b.addRunArtifact(b.addExecutable(.{ .name = "says", .root_module = b.createModule(.{ .root_source_file = b.path("src/says.zig"), .target = b.graph.host, .optimize = .debug }) }));
        \\    tests.root_module.addAnonymousImport("said", .{ .root_source_file = says.addOutputFileArg("said.zig") });
        \\    says.addArg(if (b.user_input_options.contains("ci-coverage") or b.user_input_options.contains("ci-hardened")) "again" else "first");
        \\    says.has_side_effects = true;
        \\
    );
    const result = try buildFixture(a, tmp.dir, &.{ "check", "-Dci-lint=false", "-j1" });
    errdefer std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    // The coverage build and, where the host runs them, the hardened ones.
    try std.testing.expect(std.mem.count(u8, result.stderr, "told: again 1\n") >= 2);
    try std.testing.expectEqual(std.mem.count(u8, result.stderr, "told: again 1\n"), std.mem.count(u8, result.stderr, "told: again "));
}

test "the compile check reaches the code a consumer's libc build selects, where Zig ships the target's libc" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Only a build with libc compiles the broken branch, as visor 0.5.7's
    // `std.c.getpid` on Windows was.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data =
        \\const builtin = @import("builtin");
        \\pub fn id() u32 {
        \\    if (builtin.link_libc) return undefined_in_libc_builds;
        \\    return 1;
        \\}
        \\test "id" {
        \\    _ = id();
        \\}
        \\
    });
    const result = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dtarget=x86_64-windows-gnu", "-Dci-lint=false" });
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "use of undeclared identifier 'undefined_in_libc_builds'") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "-libc") != null);
}

test "the compile check compiles a module's assembly sources for COFF, each to an object of its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // cloak's shape: preprocessed `.S` files beside a Zig root, each including a header from an
    // include path and reading a -D flag; the tests take the module as their root, and an
    // installed program imports it.
    const build = try tmp.dir.readFileAlloc(io, "build.zig", a, .limited(1024 * 1024));
    const sourced = try std.mem.replaceOwned(u8, a, build, "    const tests = b.addTest(.{ .root_module = module });",
        \\    module.addIncludePath(b.path("src/asm"));
        \\    const abi = if (target.result.os.tag == .windows) "-DWINDOWS_ABI=1" else "-DWINDOWS_ABI=0";
        \\    for ([_][]const u8{ "src/asm/one.S", "src/asm/two.S" }) |file| module.addCSourceFile(.{ .file = b.path(file), .flags = &.{abi}, .language = .assembly_with_preprocessor });
        \\    b.installArtifact(b.addExecutable(.{ .name = "user", .root_module = b.createModule(.{ .root_source_file = b.path("src/user.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "sample", .module = module }} }) }));
        \\    const tests = b.addTest(.{ .root_module = module });
    );
    try std.testing.expect(!std.mem.eql(u8, build, sourced));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = sourced });
    try tmp.dir.createDirPath(io, "src/asm");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/asm/names.h", .data = "#define ONE sample_one\n#define TWO sample_two\n" });
    for ([_][2][]const u8{ .{ "src/asm/one.S", "ONE" }, .{ "src/asm/two.S", "TWO" } }) |source| {
        try tmp.dir.writeFile(io, .{ .sub_path = source[0], .data = try a.print("#include \"names.h\"\n    .data\n    .globl {s}\n{s}:\n    .long WINDOWS_ABI\n", .{ source[1], source[1] }) });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "src/user.zig", .data = "const sample = @import(\"sample\");\npub fn main() void {\n    _ = sample;\n}\n" });
    // Emitted, and analyzed alone as the release tier's cross job checks a target: a compile
    // that emits no object still merges its sources' into it.
    for ([_][]const u8{ "-Dci-semantic=false", "-Dci-semantic=true" }) |semantic| {
        const result = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dtarget=x86_64-windows-gnu", "-Dci-lint=false", semantic });
        if (!command.succeeded(result)) std.debug.print("{s}: {s}\n", .{ semantic, result.stderr });
        try std.testing.expect(command.succeeded(result));
    }
}

test "the compile check compiles a C library of several sources and no Zig root for COFF, its first source its own object's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // ztreesitter's shape: a grammar's parser and scanner as one C library, linked by the module.
    const build = try tmp.dir.readFileAlloc(io, "build.zig", a, .limited(1024 * 1024));
    const sourced = try std.mem.replaceOwned(u8, a, build, "    const tests = b.addTest(.{ .root_module = module });",
        \\    const grammar = b.addLibrary(.{ .name = "grammar", .linkage = .static, .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }) });
        \\    grammar.root_module.addCSourceFiles(.{ .files = &.{ "src/c/parser.c", "src/c/scanner.c" } });
        \\    module.linkLibrary(grammar);
        \\    const tests = b.addTest(.{ .root_module = module });
    );
    try std.testing.expect(!std.mem.eql(u8, build, sourced));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = sourced });
    try tmp.dir.createDirPath(io, "src/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/c/parser.c", .data = "int grammar_parse(int x) { return x + 1; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/c/scanner.c", .data = "int grammar_scan(int x) { return x * 2; }\n" });
    const result = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dtarget=x86_64-windows-gnu", "-Dci-lint=false" });
    if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
}

test "the compile check compiles an installed C library of several sources and no Zig root for COFF, which the tests step depends on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // zrecast's shape: a C library no module links, installed, and built by the tests step.
    const build = try tmp.dir.readFileAlloc(io, "build.zig", a, .limited(1024 * 1024));
    const sourced = try std.mem.replaceOwned(u8, a, build, "    const step = b.step(\"test\", \"Run the sample tests\");",
        \\    const lib = b.addLibrary(.{ .name = "crepro", .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }) });
        \\    lib.root_module.addCSourceFiles(.{ .files = &.{ "src/one.c", "src/two.c" } });
        \\    b.installArtifact(lib);
        \\    const step = b.step("test", "Run the sample tests");
        \\    step.dependOn(&lib.step);
    );
    try std.testing.expect(!std.mem.eql(u8, build, sourced));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = sourced });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/one.c", .data = "int one(int x) { return x + 1; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/two.c", .data = "int two(int x) { return x * 2; }\n" });
    const result = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dtarget=x86_64-windows-gnu", "-Dci-lint=false" });
    if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
}

test "check compiles the tests for every target of the ci tier, where a test behind another system's branch fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Only Windows compiles the broken body, as a Linux-only test body of reactor 0.8.6 was
    // compiled nowhere on a Mac until the hosted run.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data =
        \\const builtin = @import("builtin");
        \\pub fn id() u32 {
        \\    return 1;
        \\}
        \\test "id" {
        \\    if (builtin.os.tag == .windows) @compileError("a body only Windows compiles");
        \\    _ = id();
        \\}
        \\
    });
    // One another system alone builds is named, and not configured.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{" ++ elsewhere_config ++ "}\n" });
    try edit(a, tmp.dir, "build.zig", "    preflight.addCi(b, b, .{", refused_elsewhere ++ "    preflight.addCi(b, b, .{");
    const result = try buildFixture(a, tmp.dir, &.{ "check", "-Dci-lint=false" });
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "targets: " ++ elsewhere ++ " is built on " ++ elsewhere ++ " alone") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, refused_said) == null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "a body only Windows compiles") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "x86_64-windows") != null);
}

test "check leaves no object in the cache, compiles none again while nothing changes, and every build after it finds or makes what it reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"targets\":[\"x86_64-windows-gnu\"]}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/unread.zig", .data = "pub export fn unread() u32 {\n    return 1;\n}\npub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/reader.zig", .data = "const program = @embedFile(\"program\");\npub fn main() void {\n    if (program.len == 0) unreachable;\n}\n" });
    try edit(a, tmp.dir, "build.zig", "    preflight.addCi(b, b, .{",
        \\    const unread: std.Build.Module.CreateOptions = .{ .root_source_file = b.path("ci/unread.zig"), .target = target, .optimize = optimize };
        \\    const unread_program = b.addExecutable(.{ .name = "unread-sample", .root_module = b.createModule(unread) });
        \\    b.step("unread-program", "Run it").dependOn(&b.addRunArtifact(unread_program).step);
        \\    const unread_object = b.addObject(.{ .name = "unread-sample", .root_module = b.createModule(unread) });
        \\    b.step("unread-object", "Install it").dependOn(&b.addInstallFile(unread_object.getEmittedBin(), "unread-sample.o").step);
        \\    // A build whose option has a program embed the one nothing read before.
        \\    if (b.option(bool, "unread-read", "Embed it") orelse false) {
        \\        const reader = b.addExecutable(.{ .name = "unread-reader", .root_module = b.createModule(.{ .root_source_file = b.path("ci/reader.zig"), .target = target, .optimize = optimize }) });
        \\        reader.root_module.addAnonymousImport("program", .{ .root_source_file = unread_program.getEmittedBin() });
        \\        b.step("unread-reader", "Run it").dependOn(&b.addRunArtifact(reader).step);
        \\    }
        \\    preflight.addCi(b, b, .{
    );
    for ([_]bool{ false, true }) |again| {
        const checked = try buildFixture(a, tmp.dir, &.{ "check", "-Dci-lint=false", "--summary", "all" });
        if (!command.succeeded(checked)) std.debug.print("{s}\n", .{checked.stderr});
        try std.testing.expect(command.succeeded(checked));
        // The build here and the one of the other target both compile it, and both say so; what
        // Zig names a second time in one build is "(reused)", whatever it did the first.
        var said: usize = 0;
        var lines = std.mem.splitScalar(u8, checked.stderr, '\n');
        while (lines.next()) |line| if (std.mem.find(u8, line, "compile obj unread-sample-checked ") != null) {
            if (std.mem.find(u8, line, "(reused)") != null) continue;
            said += 1;
            if (!again or std.mem.find(u8, line, " cached") != null) continue;
            std.debug.print("{s}\n", .{line});
            return error.CompiledAgain;
        };
        try std.testing.expectEqual(@as(usize, 2), said);
        try std.testing.expectEqualStrings("", try cachedObject(a, "unread-sample-checked"));
        // By hand after it: the package's own compiles of the same source, and a build in which a
        // program reads what nothing read, for this machine and for the other target.
        for ([_][]const []const u8{
            &.{ "unread-object", "-Dci-lint=false" },
            &.{ "unread-program", "-Dci-lint=false" },
            &.{ "ci-check", "-Dci-lint=false", "-Dunread-read=true" },
            &.{ "ci-check", "-Dci-lint=false", "-Dunread-read=true", "-Dtarget=x86_64-windows-gnu" },
            &.{ "unread-reader", "-Dci-lint=false", "-Dunread-read=true" },
        }) |args| {
            const after = try buildFixture(a, tmp.dir, args);
            if (!command.succeeded(after)) std.debug.print("{s}: {s}\n", .{ args[0], after.stderr });
            try std.testing.expect(command.succeeded(after));
        }
    }
}

/// The path, in the fixtures' cache, of an object named `name` for any system; empty for none.
fn cachedObject(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    const io = std.testing.io;
    var made = try std.Io.Dir.cwd().openDir(io, try std.Io.Dir.path.join(a, &.{ try fixtureCache(a), "o" }), .{ .iterate = true });
    defer made.close(io);
    var folders = made.iterate();
    while (try folders.next(io)) |folder| for ([_][]const u8{ "o", "obj" }) |extension| {
        const object = try a.print("{s}{c}{s}.{s}", .{ folder.name, std.Io.Dir.path.sep, name, extension });
        made.access(io, object, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        return object;
    };
    return "";
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

test "shards split the tests once between them by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try markedTests(a, "case", 0, 12) });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    _ = env.swapRemove("PREFLIGHT_SHARD");
    const argv: []const []const u8 = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false" });
    const whole = try seam.build(a, io, .{ .argv = argv, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(whole)) std.debug.print("{s}\n", .{whole.stderr});
    try std.testing.expect(command.succeeded(whole));
    const all = try ranOrder(a, whole.stderr);
    try std.testing.expectEqual(@as(usize, 12), all.len);
    std.mem.sort([]const u8, all, {}, lessThan);
    // By a seed, each shard runs the tests whose names it deals it, and no other.
    for (0..3) |shard| {
        try env.put("PREFLIGHT_SHARD", try a.print("{d}/3@17", .{shard + 1}));
        const result = try seam.build(a, io, .{ .argv = argv, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
        if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
        try std.testing.expect(command.succeeded(result));
        const names = try ranOrder(a, result.stderr);
        std.mem.sort([]const u8, names, {}, lessThan);
        var its: std.ArrayList([]const u8) = .empty;
        for (all) |name| if (dealt.shardOf(try a.print("sample.test.{s}", .{name}), 3, 17) == shard) try its.append(a, name);
        try std.testing.expectEqualStrings(try std.mem.join(a, "\n", its.items), try std.mem.join(a, "\n", names));
    }
    var seen: std.ArrayList([]const u8) = .empty;
    for (1..4) |shard| {
        try env.put("PREFLIGHT_SHARD", try a.print("{d}/3", .{shard}));
        // The same shard twice runs the same tests: the split is the names', not the run's.
        var runs: [2][]const u8 = undefined;
        for (&runs) |*run_names| {
            const result = try seam.build(a, io, .{ .argv = argv, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
            if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
            try std.testing.expect(command.succeeded(result));
            const names = try ranOrder(a, result.stderr);
            std.mem.sort([]const u8, names, {}, lessThan);
            run_names.* = try std.mem.join(a, "\n", names);
            if (run_names == &runs[0]) try seen.appendSlice(a, names);
        }
        try std.testing.expectEqualStrings(runs[0], runs[1]);
    }
    std.mem.sort([]const u8, seen.items, {}, lessThan);
    try std.testing.expectEqual(all.len, seen.items.len);
    for (all, seen.items) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
}

test "a sharded job runs each run that holds no test on one shard, and its other shards leave it out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A program each run of which leaves a mark named for it: four runs of it under the tests,
    // three grouped by a step of their own and one beside the tests' binary.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/once.zig", .data =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
        \\    var bytes: [8]u8 = undefined;
        \\    init.io.random(&bytes);
        \\    const name = try std.fmt.allocPrint(init.arena.allocator(), "{s}-{x}", .{ args[1], std.mem.readInt(u64, &bytes, .little) });
        \\    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = name, .data = "" });
        \\}
        \\
    });
    try tmp.dir.createDirPath(io, "marks");
    const marked = try tmp.dir.realPathFileAlloc(io, "marks", a);
    const runs = try a.print(
        \\    const once = b.addExecutable(.{{ .name = "once", .root_module = b.createModule(.{{ .root_source_file = b.path("src/once.zig"), .target = target }}) }});
        \\    const examples = b.step("examples", "Runs that hold no test");
        \\    for ([_][]const u8{{ "alpha", "beta", "gamma", "delta" }}, 0..) |name, index| {{
        \\        const run = b.addRunArtifact(once);
        \\        run.setName(b.fmt("run {{s}}", .{{name}}));
        \\        run.addArg(name);
        \\        run.setCwd(.{{ .cwd_relative = "{f}" }});
        \\        (if (index == 3) step else examples).dependOn(&run.step);
        \\    }}
        \\    step.dependOn(examples);
        \\    preflight.addCi(b, b, .{{
    , .{std.zig.fmtString(marked)});
    const build = try tmp.dir.readFileAlloc(io, "build.zig", a, .limited(1024 * 1024));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, build, "    preflight.addCi(b, b, .{\n", try a.print("{s}\n", .{runs})) });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    _ = env.swapRemove("PREFLIGHT_SHARD");
    const names = [_][]const u8{ "alpha", "beta", "gamma", "delta" };
    // Whole, every run runs once; then a job of two shards, each with its shard named as
    // `preflight run` names it, runs each once between them.
    for ([_]?usize{ null, 1, 2 }) |shard| {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ "ci-test", "-Dci-lint=false" });
        if (shard) |number| {
            try env.put("PREFLIGHT_SHARD", try a.print("{d}/2@17", .{number}));
            try args.append(a, try a.print("-Dci-shard={d}/2@17", .{number}));
        }
        const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, args.items), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
        if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
        try std.testing.expect(command.succeeded(result));
        if (shard == null or shard.? == 2) {
            var dir = try tmp.dir.openDir(io, "marks", .{ .iterate = true });
            defer dir.close(io);
            var counts: [names.len]usize = @splat(0);
            var listing = dir.iterate();
            while (try listing.next(io)) |entry| for (names, &counts) |name, *count| {
                if (std.mem.startsWith(u8, entry.name, name) and entry.name[name.len] == '-') count.* += 1;
            };
            for (counts) |count| try std.testing.expectEqual(@as(usize, 1), count);
            try tmp.dir.deleteTree(io, "marks");
            try tmp.dir.createDirPath(io, "marks");
        }
    }
    // A shard that is not i/n is refused by name.
    const refused = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false", "-Dci-shard=3/2" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    try std.testing.expect(!command.succeeded(refused));
    try std.testing.expect(std.mem.find(u8, refused.stderr, "-Dci-shard=3/2: a shard is i/n") != null);
}

test "a hosted run's runner writes each slow test and its binary's time to its progress file as they end, and every test's time to its timings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "const std = @import(\"std\");\ntest \"takes its time\" {\n    try std.testing.io.sleep(.fromMilliseconds(1200), .awake);\n}\ntest \"is quick\" {}\n" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    for ([_]struct { workers: []const u8, said: []const u8 }{
        .{ .workers = "-Dci-workers=1", .said = ": 2 tests in " },
        .{ .workers = "-Dci-workers=2", .said = ": 2 tests across 2 workers in " },
    }) |how| {
        for ([_][]const u8{ "progress", "timings" }) |directory| {
            try tmp.dir.deleteTree(io, directory);
            try tmp.dir.createDirPath(io, directory);
        }
        try env.put("PREFLIGHT_PROGRESS", try tmp.dir.realPathFileAlloc(io, "progress", a));
        try env.put(times.variable, try tmp.dir.realPathFileAlloc(io, "timings", a));
        const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false", how.workers }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
        if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
        try std.testing.expect(command.succeeded(result));
        var progress = try tmp.dir.openDir(io, "progress", .{ .iterate = true });
        defer progress.close(io);
        var files = progress.iterate();
        var text: std.ArrayList(u8) = .empty;
        while (try files.next(io)) |entry| try text.appendSlice(a, try progress.readFileAlloc(io, entry.name, a, .limited(64 * 1024)));
        // The slow test by name, the quick one only in its binary's line.
        try std.testing.expect(std.mem.find(u8, text.items, "takes its time: 1.") != null);
        try std.testing.expect(std.mem.find(u8, text.items, "is quick") == null);
        if (std.mem.find(u8, text.items, how.said) == null) std.debug.print("{s}: the progress holds:\n{s}\n", .{ how.workers, text.items });
        try std.testing.expect(std.mem.find(u8, text.items, how.said) != null);
        try std.testing.expect(std.mem.find(u8, text.items, "the 1 under a second") != null);
        // Every test's time, the quick one's too, each a line the job's gather takes.
        var timings_dir = try tmp.dir.openDir(io, "timings", .{ .iterate = true });
        defer timings_dir.close(io);
        var timed: std.Io.Writer.Allocating = .init(a);
        var timing_files = timings_dir.iterate();
        while (try timing_files.next(io)) |entry| try times.joined(a, &timed.writer, try timings_dir.readFileAlloc(io, entry.name, a, .limited(64 * 1024)), "ci-test", 0, ".");
        var slow: ?f64 = null;
        var quick: ?f64 = null;
        var lines = std.mem.tokenizeScalar(u8, timed.written(), '\n');
        while (lines.next()) |line| {
            const each = try strand.json.parseLeaky(times.Line, a, line, .{});
            try std.testing.expectEqualStrings("pass", each.status);
            if (std.mem.endsWith(u8, each.test_name, "takes its time")) slow = each.seconds;
            if (std.mem.endsWith(u8, each.test_name, "is quick")) quick = each.seconds;
        }
        if (slow == null or quick == null) std.debug.print("the timings lack a test; they hold:\n{s}\n", .{timed.written()});
        // Over a second, as the count above says of it: Windows ends a sleep at a tick of its timer,
        // which can be a little under the 1.2 s asked for by the runner's finer clock.
        try std.testing.expect(slow.? >= 1.0);
        try std.testing.expect(quick.? < 1.0);
    }
}

test "a hosted run's runner names a test that runs on, and one its watchdog ends, in its progress file while the build holds their output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", ".tests = step", ".tests = step, .test_timeout = .{ .bound = .{ .limit = .fromSeconds(1), .reason = \"the watchdog under test\" } }");
    // One uses CPU time for longer than the limit, and less than a test may use in all, beside a
    // program it started that only waits, and passes; one uses none and is ended. A limit of 300 ms ended the first on a loaded machine,
    // which gave it under 50 ms of CPU time in one.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\test "works on" {
        \\    const waits: []const []const u8 = if (@import("builtin").target.os.tag == .windows) &.{ "ping", "-n", "31", "127.0.0.1" } else &.{ "sleep", "31" };
        \\    var waiting = try std.process.spawn(std.testing.io, .{ .argv = waits, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        \\    defer waiting.kill(std.testing.io);
        \\    const started: std.Io.Clock.Timestamp = .now(std.testing.io, .awake);
        \\    while (started.untilNow(std.testing.io).raw.nanoseconds < 3 * std.time.ns_per_s) {}
        \\}
        \\test "hangs" {
        \\    try std.Io.sleep(std.testing.io, .fromSeconds(30), .awake);
        \\}
        \\
    });
    try tmp.dir.createDirPath(io, "progress");
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("PREFLIGHT_PROGRESS", try tmp.dir.realPathFileAlloc(io, "progress", a));
    const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    try std.testing.expect(!command.succeeded(result));
    var directory = try tmp.dir.openDir(io, "progress", .{ .iterate = true });
    defer directory.close(io);
    var files = directory.iterate();
    var text: std.ArrayList(u8) = .empty;
    while (try files.next(io)) |entry| try text.appendSlice(a, try directory.readFileAlloc(io, entry.name, a, .limited(64 * 1024)));
    for ([_][]const u8{ "works on: still running after ", "works on: 3.", "hangs made no progress for 1s", " in ones that have ended; ", "--preflight-supervised=", if (builtin.target.os.tag == .windows) "-n 31 127.0.0.1" else " MiB: sleep 31\n" }) |said| if (std.mem.find(u8, text.items, said) == null) {
        std.debug.print("the progress file lacks \"{s}\"; it holds:\n{s}\nand the build said:\n{s}", .{ said, text.items, result.stderr });
        return error.TestExpectedProgress;
    };
}

/// Five tests, each taking a while and marking the process it ran in: a file named by a number
/// each process draws once, in the directory `SAMPLE_MARKS` names.
const marking_sample =
    \\const std = @import("std");
    \\var drawn: ?u64 = null;
    \\fn mark() !void {
    \\    try std.testing.io.sleep(.fromMilliseconds(400), .awake);
    \\    if (drawn == null) {
    \\        var bytes: [8]u8 = undefined;
    \\        std.testing.io.random(&bytes);
    \\        drawn = std.mem.readInt(u64, &bytes, .little);
    \\    }
    \\    var env = try std.testing.environ.createMap(std.testing.allocator);
    \\    defer env.deinit();
    \\    var dir = try std.Io.Dir.openDirAbsolute(std.testing.io, env.get("SAMPLE_MARKS") orelse return error.NoMarks, .{});
    \\    defer dir.close(std.testing.io);
    \\    var name: [16]u8 = undefined;
    \\    try dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&name, "{x:0>16}", .{drawn.?}), .data = "" });
    \\}
    \\test "one" { try mark(); }
    \\test "two" { try mark(); }
    \\test "three" { try mark(); }
    \\test "four" { try mark(); }
    \\test "five" { try mark(); }
    \\
;

/// The processes the marking sample's tests ran in: the marks in `dir`.
fn marks(dir: std.Io.Dir, path: []const u8) !usize {
    var marked = try dir.openDir(std.testing.io, path, .{ .iterate = true });
    defer marked.close(std.testing.io);
    var found: usize = 0;
    var listing = marked.iterate();
    while (try listing.next(std.testing.io)) |_| found += 1;
    return found;
}

test "a hosted job's tests are dispatched to a worker per core, each the next test as it is free, counted once; the desk's run in one process, or in as many as -Dci-workers says" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = marking_sample });
    const cores = std.Thread.getCpuCount() catch 1;
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    const Case = struct { name: []const u8, args: []const []const u8 = &.{}, hosted: bool = false, most: usize };
    for ([_]Case{
        .{ .name = "asked", .args = &.{"-Dci-workers=1"}, .most = 1 },
        .{ .name = "two", .args = &.{"-Dci-workers=2"}, .most = 2 },
        // Neither the desk nor a job goes by the build's -j.
        .{ .name = "desk", .args = &.{"-j2"}, .most = 1 },
        .{ .name = "hosted", .args = &.{"-j1"}, .hosted = true, .most = cores },
        .{ .name = "hosted-asked", .args = &.{"-Dci-workers=1"}, .hosted = true, .most = 1 },
    }) |case| {
        try tmp.dir.createDirPath(io, case.name);
        try env.put("SAMPLE_MARKS", try tmp.dir.realPathFileAlloc(io, case.name, a));
        if (case.hosted) try env.put("PREFLIGHT_JOB", "linux") else _ = env.swapRemove("PREFLIGHT_JOB");
        const ran = try seam.build(a, io, .{ .argv = try fixtureBuild(a, try std.mem.concat(a, []const u8, &.{ &.{ "ci-test", "-Dci-lint=false", "--summary", "all" }, case.args })), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
        errdefer std.debug.print("{s}: {s}\n", .{ case.name, ran.stderr });
        try std.testing.expect(command.succeeded(ran));
        // One run of the binary to the build, its five tests counted once.
        try std.testing.expect(std.mem.find(u8, ran.stderr, "5 pass (5 total)") != null);
        const processes = try marks(tmp.dir, case.name);
        try std.testing.expect(processes <= case.most);
        if (case.most == 1 or cores > 1) try std.testing.expect(processes >= @min(2, case.most));
    }
}

/// A sample whose tests read a path the run gives them (`--preflight-env`), each from the
/// process it runs in: absolute, and the file the build made there.
const given_sample =
    \\const std = @import("std");
    \\fn given() !void {
    \\    var env = try std.testing.environ.createMap(std.testing.allocator);
    \\    defer env.deinit();
    \\    const path = env.get("SAMPLE_GIVEN") orelse return error.NotGiven;
    \\    try std.testing.expect(std.fs.path.isAbsolute(path));
    \\    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .unlimited);
    \\    defer std.testing.allocator.free(text);
    \\    try std.testing.expectEqualStrings("made by the build\n", text);
    \\}
    \\test "one" { try given(); }
    \\test "two" { try given(); }
    \\test "three" { try given(); }
    \\test "four" { try given(); }
    \\
;

test "a path the run gives the tests (--preflight-env) is in their environment, absolute, in one process and in each worker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = given_sample });
    // relic's helper programs: a path only the build knows once it has made it, which the
    // run hands the tests, so their compile does not wait on it.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    const run = b.addRunArtifact(tests);
        \\    run.addPrefixedFileArg("--preflight-env=SAMPLE_GIVEN=", b.addWriteFiles().add("given.txt", "made by the build\n"));
        \\    step.dependOn(&run.step);
        \\
    );
    for ([_][]const []const u8{ &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=1", "--summary", "all" }, &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=4", "--summary", "all" } }) |args| {
        const ran = try buildFixture(a, tmp.dir, args);
        if (!command.succeeded(ran)) std.debug.print("{s}\n", .{ran.stderr});
        try std.testing.expect(command.succeeded(ran));
        try std.testing.expect(std.mem.find(u8, ran.stderr, "4 pass (4 total)") != null);
    }
}

/// A sample whose tests each read every path the run gives them, `GIVEN_0` and on, from the
/// process they run in. The count of them comes before it (`const count = 8;`).
const every_given_sample =
    \\const std = @import("std");
    \\fn given() !void {
    \\    var env = try std.testing.environ.createMap(std.testing.allocator);
    \\    defer env.deinit();
    \\    for (0..count) |index| {
    \\        var name: [32]u8 = undefined;
    \\        const path = env.get(try std.mem.print(&name, "GIVEN_{d}", .{index})) orelse return error.NotGiven;
    \\        try std.testing.expect(std.fs.path.isAbsolute(path));
    \\        try std.testing.expect(std.mem.endsWith(u8, path, "helper"));
    \\    }
    \\}
    \\test "one" { try given(); }
    \\test "two" { try given(); }
    \\test "three" { try given(); }
    \\test "four" { try given(); }
    \\
;

test "a run gives its tests as many and as long arguments as the system takes, in one process and in each worker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const plain = "    step.dependOn(&b.addRunArtifact(tests).step);\n";
    // A handful of long paths, as a package's helper programs have: Windows reads a command line
    // into several times its own length. Then many short ones, whose list alone is longer than the
    // line on every system.
    const long = "a-directory-of-the-build/whose-name-is-as-long-as-one-of-a-cache/and-another-below-it-of-the-same-length/";
    const shapes = [_]struct { count: usize, path: []const u8 }{ .{ .count = 8, .path = long ++ "helper" }, .{ .count = 600, .path = "helper" } };
    var before: []const u8 = plain;
    for (shapes) |shape| {
        const giving = try a.print(
            \\    const run = b.addRunArtifact(tests);
            \\    for (0..{d}) |index| run.addArg(b.fmt("--preflight-env=GIVEN_{{d}}={s}", .{{index}}));
            \\    step.dependOn(&run.step);
            \\
        , .{ shape.count, shape.path });
        try edit(a, tmp.dir, "build.zig", before, giving);
        before = giving;
        try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try a.print("const count = {d};\n{s}", .{ shape.count, every_given_sample }) });
        for ([_][]const []const u8{ &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=1", "--summary", "all" }, &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=4", "--summary", "all" } }) |args| {
            const ran = try buildFixture(a, tmp.dir, args);
            if (!command.succeeded(ran)) std.debug.print("{d} arguments: {s}\n", .{ shape.count, ran.stderr });
            try std.testing.expect(command.succeeded(ran));
            try std.testing.expect(std.mem.find(u8, ran.stderr, "4 pass (4 total)") != null);
        }
    }
}

test "a test module the build gives no mode is run and counted as the Debug one Zig compiles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const unset = b.createModule(.{ .root_source_file = b.path("src/unset.zig"), .target = target });
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "unset", .root_module = unset })).step);
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "src/unset.zig", .data = "test \"in Debug\" {\n    if (@import(\"builtin\").mode != .debug) return error.TestUnexpectedResult;\n}\ntest \"skipped\" {\n    return error.SkipZigTest;\n}\n" });
    const ran = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    errdefer std.debug.print("{s}\n", .{ran.stderr});
    try std.testing.expect(command.succeeded(ran));
    // Its record is there and read.
    const said = try seam.packageFile(io, tmp.dir, ".zig-cache/preflight-counts/summary.txt", a);
    try std.testing.expect(std.mem.find(u8, said, "preflight: skipped: unset.test.skipped (") != null);
}

test "the count after a run names each test that skipped itself, in one process and from workers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data =
        \\test "runs" {}
        \\test "needs a GPU" { return error.SkipZigTest; }
        \\test "runs too" {}
        \\test "needs root" { return error.SkipZigTest; }
        \\
    });
    for ([_][]const []const u8{ &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=1" }, &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=4" } }) |args| {
        const ran = try buildFixture(a, tmp.dir, args);
        if (!command.succeeded(ran)) std.debug.print("{s}\n", .{ran.stderr});
        try std.testing.expect(command.succeeded(ran));
        const said = try seam.packageFile(std.testing.io, tmp.dir, ".zig-cache/preflight-counts/summary.txt", a);
        errdefer std.debug.print("{s}\n", .{said});
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, said, "preflight: skipped: "));
        for ([_][]const u8{ "sample.test.needs a GPU", "sample.test.needs root" }) |skipped| try std.testing.expect(std.mem.find(u8, said, try a.print("preflight: skipped: {s} (", .{skipped})) != null);
    }
    // Each shard names its own.
    var env = try std.testing.environ.createMap(a);
    var named: usize = 0;
    for ([_][]const u8{ "1/2", "2/2" }) |shard| {
        try env.put("PREFLIGHT_SHARD", shard);
        const ran = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
        if (!command.succeeded(ran)) std.debug.print("{s}\n", .{ran.stderr});
        try std.testing.expect(command.succeeded(ran));
        named += std.mem.count(u8, try seam.packageFile(std.testing.io, tmp.dir, ".zig-cache/preflight-counts/summary.txt", a), "preflight: skipped: ");
    }
    try std.testing.expectEqual(@as(usize, 2), named);
}

/// A sample whose tests start a program the build compiled, found by the path the run gives
/// them (`--preflight-env`, relic's helpers), and a run of another program that starts it, by the
/// path the build puts in its arguments.
const replayed_sample =
    \\const std = @import("std");
    \\fn helper() !void {
    \\    var env = try std.testing.environ.createMap(std.testing.allocator);
    \\    defer env.deinit();
    \\    const path = env.get("SAMPLE_HELPER") orelse return error.NotGiven;
    \\    const ran = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{path} });
    \\    defer std.testing.allocator.free(ran.stdout);
    \\    defer std.testing.allocator.free(ran.stderr);
    \\    try std.testing.expectEqualStrings("helper ran\n", ran.stdout);
    \\}
    \\test "one" { try helper(); }
    \\test "two" { try helper(); }
    \\test "three" { try helper(); }
    \\
;

const replayed_helper =
    \\const std = @import("std");
    \\pub fn main(init: std.process.Init) !void {
    \\    var buffer: [64]u8 = undefined;
    \\    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    \\    try out.interface.writeAll("helper ran\n");
    \\    try out.interface.flush();
    \\}
    \\
;

const replayed_caller =
    \\const std = @import("std");
    \\pub fn main(init: std.process.Init) !void {
    \\    const a = init.arena.allocator();
    \\    const args = try init.minimal.args.toSlice(a);
    \\    const ran = try std.process.run(a, init.io, .{ .argv = &.{args[1]} });
    \\    var buffer: [64]u8 = undefined;
    \\    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    \\    try out.interface.writeAll(ran.stdout);
    \\    try out.interface.flush();
    \\}
    \\
;

/// The replayed package's build, developed with bay: what it ships is `build`'s, and `dev` wires
/// its tests, a run that names a program, one that names another's, and one that reads files.
const replayed_build =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const optimize = b.standardOptimizeOption(.{});
    \\    _ = b.addModule("preflight_sample", .{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
    \\}
    \\
    \\pub fn dev(b: *std.Build, tools: type) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const optimize = b.standardOptimizeOption(.{});
    \\    const package = b.dependency("preflight_sample", .{ .target = target, .optimize = optimize });
    \\    const step = b.step("test", "Run the sample tests");
    \\    // relic's helpers: its macOS shard 2/2 compiled the programs its run names
    \\    // for 3.5 minutes before its tests, as the compile carried none of them.
    \\    const helper = b.addExecutable(.{ .name = "sample-helper", .root_module = b.createModule(.{ .root_source_file = package.path("src/testing/helper.zig"), .target = target, .optimize = optimize }) });
    \\    const caller = b.addExecutable(.{ .name = "sample-caller", .root_module = b.createModule(.{ .root_source_file = package.path("src/testing/caller.zig"), .target = target, .optimize = optimize }) });
    \\    const run = b.addRunArtifact(b.addTest(.{ .root_module = package.module("preflight_sample") }));
    \\    run.addPrefixedFileArg("--preflight-env=SAMPLE_HELPER=", helper.getEmittedBin());
    \\    step.dependOn(&run.step);
    \\    const calls = b.addRunArtifact(caller);
    \\    calls.addArtifactArg(helper);
    \\    calls.expectStdOutEqual("helper ran\n");
    \\    step.dependOn(&calls.step);
    \\    const reader = b.addExecutable(.{ .name = "sample-reader", .root_module = b.createModule(.{ .root_source_file = package.path("src/testing/reader.zig"), .target = target, .optimize = optimize }) });
    \\    const reads = b.addRunArtifact(reader);
    \\    reads.addFileArg(package.path("ci/given.txt"));
    \\    reads.addFileArg(b.dependency("shakedown", .{}).path("build.zig"));
    \\    reads.setCwd(package.path("ci"));
    \\    reads.expectStdOutEqual("read\n");
    \\    step.dependOn(&reads.step);
    \\    // Inputs past what Linux takes as one argument, and past what macOS takes as all of them.
    \\    const counter = b.addExecutable(.{ .name = "sample-counter", .root_module = b.createModule(.{ .root_source_file = package.path("src/testing/counter.zig"), .target = target, .optimize = optimize }) });
    \\    for ([_]usize{ 128 * 1024 + 1, 1024 * 1024 + 1 }) |size| {
    \\        const text = b.allocator.alloc(u8, size) catch @panic("OOM");
    \\        @memset(text, 'x');
    \\        const counts = b.addRunArtifact(counter);
    \\        counts.setStdIn(.{ .bytes = text });
    \\        counts.expectStdOutEqual(b.fmt("{d}\n", .{size}));
    \\        step.dependOn(&counts.step);
    \\    }
    \\    tools.preflight.addCi(b, package.builder, .{ .tests = step });
    \\}
    \\
;

/// Reads the files it is given and `given.txt` where it runs.
const replayed_reader =
    \\const std = @import("std");
    \\pub fn main(init: std.process.Init) !void {
    \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
    \\    const cwd = std.Io.Dir.cwd();
    \\    for (args[1..]) |path| try cwd.access(init.io, path, .{});
    \\    try cwd.access(init.io, "given.txt", .{});
    \\    try std.Io.File.stdout().writeStreamingAll(init.io, "read\n");
    \\}
    \\
;

/// Writes how many bytes its input holds.
const replayed_counter =
    \\const std = @import("std");
    \\pub fn main(init: std.process.Init) !void {
    \\    var buffer: [4096]u8 = undefined;
    \\    var input = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    \\    // Not `discardRemaining`: for a pipe std leaves out of its answer what is in the buffer as the input ends.
    \\    var size: usize = 0;
    \\    while (true) {
    \\        var part: [1024]u8 = undefined;
    \\        const taken = try input.interface.readSliceShort(&part);
    \\        size += taken;
    \\        if (taken < part.len) break;
    \\    }
    \\    try std.Io.File.stdout().writeStreamingAll(init.io, try init.arena.allocator().print("{d}\n", .{size}));
    \\}
    \\
;

/// The fixtures' warm cache as the compile cache under a caches' root, `carried`: a compile that
/// carries its caches records no path outside them. A cold one where the system allows no link.
fn warmCarried(a: std.mem.Allocator, carried: std.Io.Dir) ![]const u8 {
    const io = std.testing.io;
    carried.symLink(io, try std.Io.Dir.cwd().realPathFileAlloc(io, try fixtureCache(a), a), "local", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => {},
        else => return err,
    };
    return std.Io.Dir.path.join(a, &.{ try carried.realPathFileAlloc(io, ".", a), "local" });
}

/// The command line of the run recorded at `sub_path` in the caches' root `carried`, its paths
/// in the caches there (`checks/roots.zig`).
fn recordedArgv(a: std.mem.Allocator, carried: std.Io.Dir, sub_path: []const u8) ![]const []const u8 {
    const io = std.testing.io;
    const Recorded = struct { argv: []const []const u8 };
    const recorded = try std.json.parseFromSliceLeaky(Recorded, a, try seam.file(io, carried, sub_path, a, .record), .{ .ignore_unknown_fields = true });
    const argv = try a.alloc([]const u8, recorded.argv.len);
    for (argv, recorded.argv) |*arg, named| arg.* = try std.mem.replaceOwned(u8, a, named, "\x00cache\x00", try carried.realPathFileAlloc(io, ".", a));
    return argv;
}

/// The files under `sub` of `dir`, by path, sorted: what a cache holds, to see that a job wrote none.
fn filesUnder(a: std.mem.Allocator, dir: std.Io.Dir, sub: []const u8) ![]const []const u8 {
    const io = std.testing.io;
    var cache = try dir.openDir(io, sub, .{ .iterate = true });
    defer cache.close(io);
    var walker = try cache.walk(a);
    defer walker.deinit();
    var files: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| if (entry.kind == .file) try files.append(a, try a.dupe(u8, entry.path));
    std.mem.sort([]const u8, files.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    return files.items;
}

/// `environ`'s `PATH` without each directory that holds a Zig: a job that installed none.
fn pathWithoutZig(a: std.mem.Allocator, environ: *std.process.Environ.Map) !void {
    const io = std.testing.io;
    for (environ.keys()) |name| if (std.ascii.eqlIgnoreCase(name, "PATH")) {
        var kept: std.ArrayList(u8) = .empty;
        var dirs = std.mem.tokenizeScalar(u8, environ.get(name).?, std.Io.Dir.path.delimiter);
        while (dirs.next()) |dir| {
            const zig = try std.Io.Dir.path.join(a, &.{ dir, if (builtin.target.os.tag == .windows) "zig.exe" else "zig" });
            const holds_zig = if (std.Io.Dir.cwd().access(io, zig, .{})) |_| true else |err| switch (err) {
                error.Canceled => return err,
                // A directory of the path need not be there, nor be one this user reads.
                else => false,
            };
            if (holds_zig) continue;
            if (kept.items.len != 0) try kept.append(a, std.Io.Dir.path.delimiter);
            try kept.appendSlice(a, dir);
        }
        try environ.put(name, kept.items);
        return;
    };
}

test "a suite job replays its compile's runs with no Zig: the tests, a program their run names by path and one another run names in its arguments, from the caches the compile carried" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = replayed_sample });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/helper.zig", .data = replayed_helper });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/caller.zig", .data = replayed_caller });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/reader.zig", .data = replayed_reader });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/counter.zig", .data = replayed_counter });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/given.txt", .data = "given" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{}" });
    // Developed with bay, as every package of the family is: its development build has the
    // package as `../..` from its own directory, so each path in it goes through there and back
    // (which refused the first).
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = replayed_build });
    const manifest = try seam.packageFile(io, tmp.dir, "build.zig.zon", a);
    const wired = try std.mem.replaceOwned(u8, a, manifest, ".dependencies = ", ".dependencies = .{}, .dev_dependencies = ");
    try std.testing.expect(!std.mem.eql(u8, manifest, wired));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try std.mem.replaceOwned(u8, a, wired, ", .lazy = true", "") });
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    // The caches' root, as a hosted compile and its jobs hold it: the package's compile cache
    // under it, carried whole; Zig's global cache stays the run's, as it holds nothing a run reads.
    var carried = std.testing.tmpDir(.{});
    defer carried.cleanup();
    const cache_root = try carried.dir.realPathFileAlloc(io, ".", a);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    for ([_][]const u8{ "PREFLIGHT_SHARD", "PREFLIGHT_REPLAY", "PREFLIGHT_RECORD", "GITHUB_STEP_SUMMARY", "GITHUB_ENV", "GITHUB_OUTPUT" }) |name| _ = env.swapRemove(name);
    try env.put("STEP", "ci-test");
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_CACHE_ROOT", cache_root);
    // The compile job: everything the tests run compiled, none of it run, each run recorded.
    var compile = try env.clone(a);
    try compile.put("BUILD_ARGS", "-Dci-lint=false -Dci-compile-only=true");
    try compile.put("PREFLIGHT_RECORD", "true");
    try compile.put("BAY", try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").bay, a));
    try compile.put("ZIG_LOCAL_CACHE_DIR", try std.Io.Dir.path.join(a, &.{ cache_root, "local" }));
    // A hosted job, which prints the build it runs.
    try compile.put("PREFLIGHT_JOB", "compile-sample");
    const compiled = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &compile });
    const ran = std.mem.find(u8, try std.mem.concat(a, u8, &.{ compiled.stdout, compiled.stderr }), "preflight: runs ");
    if (!command.succeeded(compiled) or ran == null) std.debug.print("{s}\n{s}\n", .{ compiled.stdout, compiled.stderr });
    try std.testing.expect(command.succeeded(compiled));
    // Past the steps it has ready, so that the suite's compile waits for no slot (compiling.zig).
    const line = std.mem.sliceTo((try std.mem.concat(a, u8, &.{ compiled.stdout, compiled.stderr }))[ran.?..], '\n');
    try std.testing.expect(std.mem.find(u8, line, " -Dci-compile-only=true -j64 ") != null);
    // Carried as a hosted run carries it: packed, and unpacked into a root that held nothing.
    var moved = std.testing.tmpDir(.{});
    defer moved.cleanup();
    const archive_dir = try moved.dir.realPathFileAlloc(io, ".", a);
    const archive = try std.Io.Dir.path.join(a, &.{ archive_dir, "compiled-sample-1.tar" });
    const packed_root = try seam.build(a, io, .{ .argv = &.{ program, "compiled", "pack", "--root", cache_root, "--out", archive } });
    try std.testing.expect(command.succeeded(packed_root));
    for ([_][]const u8{ "local", "preflight-runs" }) |sub| try carried.dir.deleteTree(io, sub);
    const unpacked = try seam.build(a, io, .{ .argv = &.{ program, "compiled", "unpack", "--from", archive_dir, "--root", cache_root } });
    if (!command.succeeded(unpacked)) std.debug.print("{s}\n", .{unpacked.stderr});
    try std.testing.expect(command.succeeded(unpacked));
    const carried_files = try filesUnder(a, carried.dir, "local");
    // The job's checkout, elsewhere than the compile's (a Mac's, whose suite Linux compiles), with
    // no package fetched into it; the compile's is gone.
    var checkout = std.testing.tmpDir(.{ .iterate = true });
    defer checkout.cleanup();
    {
        var kept = try tmp.dir.openDir(io, ".", .{ .iterate = true });
        defer kept.close(io);
        var walker = try kept.walkSelectively(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| switch (entry.kind) {
            .directory => if (!std.mem.eql(u8, entry.basename, ".zig-cache") and !std.mem.eql(u8, entry.basename, "zig-pkg")) {
                try checkout.dir.createDirPath(io, entry.path);
                try walker.enter(io, entry);
            },
            .file => try kept.copyFile(entry.path, checkout.dir, entry.path, io, .{}),
            else => {},
        };
    }
    for ([_][]const u8{ "src", "ci" }) |sub| try tmp.dir.deleteTree(io, sub);
    // The suite's job, as a Windows shard on a CPU the run's Maker was not built for: no Zig on
    // its path or named by ZIG, and a global cache with no Maker in it. Any build it started
    // would need both, and fail.
    var job = try env.clone(a);
    try job.put("BUILD_ARGS", "-Dci-lint=false");
    try job.put("PREFLIGHT_REPLAY", "true");
    try job.put("ZIG", try std.Io.Dir.path.join(a, &.{ archive_dir, "no-zig", "zig" }));
    try carried.dir.createDirPath(io, "empty-global");
    try job.put("ZIG_GLOBAL_CACHE_DIR", try std.Io.Dir.path.join(a, &.{ cache_root, "empty-global" }));
    try pathWithoutZig(a, &job);
    // A hosted job's temporary directory, where it gathers each test's time.
    try carried.dir.createDirPath(io, "runner-temp");
    try job.put("RUNNER_TEMP", try std.Io.Dir.path.join(a, &.{ cache_root, "runner-temp" }));
    // Its first step began 40 s ago, in a job of 20 minutes.
    try job.put("PREFLIGHT_STARTED", try a.print("{d}", .{@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s) - 40}));
    try job.put("PREFLIGHT_JOB_TIMEOUT", "20");
    const replayed = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(checkout.dir) }, .environ_map = &job });
    const said = try std.mem.concat(a, u8, &.{ replayed.stdout, replayed.stderr });
    const whole = command.succeeded(replayed) and std.mem.find(u8, said, " runs replayed (0 dealt to other shards), ") != null and std.mem.find(u8, said, ", 0 runs failed\n") != null and std.mem.find(u8, said, ", 0 tests, ") == null;
    if (!whole) std.debug.print("{s}\n", .{said});
    try std.testing.expect(whole);
    // Each replayed test's time, in the job's timings, by the step that replayed it.
    const job_times = try carried.dir.readFileAlloc(io, "runner-temp/" ++ times.job_directory ++ "/" ++ times.job_file, a, .limited(1024 * 1024));
    var timed_lines = std.mem.tokenizeScalar(u8, job_times, '\n');
    var timed_count: usize = 0;
    while (timed_lines.next()) |timed_line| {
        const each = try strand.json.parseLeaky(times.Line, a, timed_line, .{});
        try std.testing.expectEqualStrings("ci-test", each.step);
        try std.testing.expect(each.test_name.len != 0);
        // Its binary was compiled before the test ran, which the archive's file times keep, both
        // in seconds since the epoch, the clock the job's steps are on.
        const built = each.compiled orelse return error.TestUnexpectedResult;
        const now = @as(f64, @floatFromInt(std.Io.Clock.real.now(io).nanoseconds)) / std.time.ns_per_s;
        try std.testing.expect(built <= each.ended - each.seconds + 1 and each.ended <= now + 1 and built > now / 2);
        timed_count += 1;
    }
    if (timed_count == 0) std.debug.print("the job's timings hold no test:\n{s}\n{s}\n", .{ job_times, said });
    try std.testing.expect(timed_count != 0);
    // The suite's own line, with the job's steps before it, as a job that builds writes it.
    const job_steps = try carried.dir.readFileAlloc(io, "runner-temp/" ++ times.job_directory ++ "/" ++ times.steps_file, a, .limited(1024 * 1024));
    const own_step = try strand.json.parseLeaky(times.Ran, a, std.mem.trimEnd(u8, job_steps, "\n"), .{});
    try std.testing.expectEqual(@as(usize, 0), own_step.suite);
    try std.testing.expect((own_step.setup orelse return error.TestUnexpectedResult) >= 39);
    // A sharded job that fails names the build that runs its tests at the desk, its seed in it.
    try job.put("PREFLIGHT_SHARD", "2/2@17");
    try job.put("PREFLIGHT_CACHE_ROOT", archive_dir);
    const failed = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(checkout.dir) }, .environ_map = &job });
    try std.testing.expect(!command.succeeded(failed));
    const repeated = std.mem.find(u8, failed.stderr, "preflight: the same tests at the desk: PREFLIGHT_SHARD=2/2@17 ") orelse {
        std.debug.print("{s}\n{s}\n", .{ failed.stdout, failed.stderr });
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(std.mem.endsWith(u8, std.mem.sliceTo(failed.stderr[repeated..], '\n'), " ci-test -Dci-lint=false -Dci-shard=2/2@17"));
    // No build ran: the local cache holds the files the unpack left and no other, where a
    // configure or a compile writes its own.
    try std.testing.expectEqualDeep(carried_files, try filesUnder(a, carried.dir, "local"));
}

test "the Linux legs' job replays each leg its compiles recorded, the hardened and coverage legs' too, with no Zig, and a leg that fails fails the job once the others ran" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = replayed_sample });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/helper.zig", .data = replayed_helper });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/caller.zig", .data = replayed_caller });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/reader.zig", .data = replayed_reader });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/counter.zig", .data = replayed_counter });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/given.txt", .data = "given" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{}" });
    // The hardened profile, whose leg runs the tests again hardened; the coverage leg is every
    // package's.
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, replayed_build, ".{ .tests = step }", ".{ .tests = step, .hardened = .{ .fuzz_step = null } }") });
    const manifest = try seam.packageFile(io, tmp.dir, "build.zig.zon", a);
    const wired = try std.mem.replaceOwned(u8, a, manifest, ".dependencies = ", ".dependencies = .{}, .dev_dependencies = ");
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try std.mem.replaceOwned(u8, a, wired, ", .lazy = true", "") });
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    var carried = std.testing.tmpDir(.{});
    defer carried.cleanup();
    const cache_root = try carried.dir.realPathFileAlloc(io, ".", a);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    for ([_][]const u8{ "PREFLIGHT_SHARD", "PREFLIGHT_REPLAY", "PREFLIGHT_RECORD", "PREFLIGHT_RECORD_SUITE", "PREFLIGHT_THEN", "GITHUB_STEP_SUMMARY", "GITHUB_ENV", "GITHUB_OUTPUT" }) |name| _ = env.swapRemove(name);
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_CACHE_ROOT", cache_root);
    // The job's suites as the plan folds them: its own, then each leg, each compiled apart in a
    // job of its own and recorded under its place in the job.
    const legs = [_][]const u8{ "ci-test", "hardened", "ci-coverage" };
    for (legs, 0..) |step, suite| {
        var compile = try env.clone(a);
        try compile.put("STEP", step);
        try compile.put("BUILD_ARGS", "-Dci-lint=false -Dci-compile-only=true");
        try compile.put("PREFLIGHT_RECORD", "true");
        try compile.put("PREFLIGHT_RECORD_SUITE", try a.print("{d}", .{suite}));
        try compile.put("BAY", try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").bay, a));
        try compile.put("ZIG_LOCAL_CACHE_DIR", try std.Io.Dir.path.join(a, &.{ cache_root, "local" }));
        const compiled = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &compile });
        if (!command.succeeded(compiled)) std.debug.print("{s}\n{s}\n", .{ compiled.stdout, compiled.stderr });
        try std.testing.expect(command.succeeded(compiled));
        // Each leg's runs under its own place, none over another's.
        try carried.dir.access(io, try a.print("preflight-runs/{d}/tests/00000.json", .{suite}), .{});
    }
    // Carried as a hosted run carries them, and unpacked into a root that held nothing.
    var moved = std.testing.tmpDir(.{});
    defer moved.cleanup();
    const archive_dir = try moved.dir.realPathFileAlloc(io, ".", a);
    const archive = try std.Io.Dir.path.join(a, &.{ archive_dir, "compiled-legs-1.tar" });
    const packed_root = try seam.build(a, io, .{ .argv = &.{ program, "compiled", "pack", "--root", cache_root, "--out", archive } });
    try std.testing.expect(command.succeeded(packed_root));
    for ([_][]const u8{ "local", "preflight-runs" }) |sub| try carried.dir.deleteTree(io, sub);
    const unpacked = try seam.build(a, io, .{ .argv = &.{ program, "compiled", "unpack", "--from", archive_dir, "--root", cache_root } });
    if (!command.succeeded(unpacked)) std.debug.print("{s}\n", .{unpacked.stderr});
    try std.testing.expect(command.succeeded(unpacked));
    const carried_files = try filesUnder(a, carried.dir, "local");
    // The job's checkout, with no cache and no package extracted into it.
    var checkout = std.testing.tmpDir(.{ .iterate = true });
    defer checkout.cleanup();
    {
        var kept = try tmp.dir.openDir(io, ".", .{ .iterate = true });
        defer kept.close(io);
        var walker = try kept.walkSelectively(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| switch (entry.kind) {
            .directory => if (!std.mem.eql(u8, entry.basename, ".zig-cache") and !std.mem.eql(u8, entry.basename, "zig-pkg")) {
                try checkout.dir.createDirPath(io, entry.path);
                try walker.enter(io, entry);
            },
            .file => try kept.copyFile(entry.path, checkout.dir, entry.path, io, .{}),
            else => {},
        };
    }
    // The legs' job: no Zig on its path or named by ZIG, so any build it started would fail.
    var job = try env.clone(a);
    try job.put("STEP", "ci-test");
    try job.put("BUILD_ARGS", "-Dci-lint=false");
    try job.put("PREFLIGHT_REPLAY", "true");
    try job.put("PREFLIGHT_THEN",
        \\[{"directory":"","step":"hardened","args":"-Dci-lint=false","setup":false},{"directory":"","step":"ci-coverage","args":"-Dci-lint=false","setup":false}]
    );
    try job.put("ZIG", try std.Io.Dir.path.join(a, &.{ archive_dir, "no-zig", "zig" }));
    try carried.dir.createDirPath(io, "empty-global");
    try job.put("ZIG_GLOBAL_CACHE_DIR", try std.Io.Dir.path.join(a, &.{ cache_root, "empty-global" }));
    try pathWithoutZig(a, &job);
    const replayed = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(checkout.dir) }, .environ_map = &job });
    const said = try std.mem.concat(a, u8, &.{ replayed.stdout, replayed.stderr });
    // Each of the three replayed, every run passing; the coverage leg's report written.
    const whole = command.succeeded(replayed) and std.mem.count(u8, said, ", 0 runs failed\n") == legs.len and std.mem.find(u8, said, "coverage: ") != null;
    if (!whole) std.debug.print("{s}\n", .{said});
    try std.testing.expect(whole);
    try checkout.dir.access(io, ".zig-cache/preflight-pages/coverage.txt", .{});
    // No build ran: the local cache holds the files the unpack left and no other, where a
    // configure or a compile writes its own.
    try std.testing.expectEqualDeep(carried_files, try filesUnder(a, carried.dir, "local"));
    // The hardened leg's recording gone: it fails by name, and the coverage leg after it runs
    // and reports all the same.
    try carried.dir.deleteTree(io, "preflight-runs/1");
    try checkout.dir.deleteTree(io, ".zig-cache/preflight-pages");
    const broken = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(checkout.dir) }, .environ_map = &job });
    const told = try std.mem.concat(a, u8, &.{ broken.stdout, broken.stderr });
    const named = !command.succeeded(broken) and std.mem.find(u8, told, "preflight: hardened -Dci-lint=false failed (NoRecordedRuns)") != null and std.mem.count(u8, told, ", 0 runs failed\n") == legs.len - 1;
    if (!named) std.debug.print("{s}\n", .{told});
    try std.testing.expect(named);
    try checkout.dir.access(io, ".zig-cache/preflight-pages/coverage.txt", .{});
}

test "the ThreadSanitizer job replays the runs its compile recorded, with no Zig, as a suite job does, where its step is the tests and where it is a step of the package's own" {
    // Where Zig ships ThreadSanitizer's runtime (`hardened.sanitized`).
    if ((builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) or (builtin.target.cpu.arch != .x86_64 and builtin.target.cpu.arch != .aarch64)) return error.SkipZigTest;
    // The package names a step of its own for ThreadSanitizer, holding a run of the tests, or
    // not: parley's `unit` compiled apart recorded `ci-test`'s runs, which
    // the ThreadSanitizer run's build never ran, and its job found none to replay.
    for ([_]bool{ false, true }) |own_step| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try fixture(a, tmp.dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = replayed_sample });
        try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/helper.zig", .data = replayed_helper });
        try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/caller.zig", .data = replayed_caller });
        try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/reader.zig", .data = replayed_reader });
        try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/counter.zig", .data = replayed_counter });
        try tmp.dir.writeFile(io, .{ .sub_path = "ci/given.txt", .data = "given" });
        try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{}" });
        const profile = if (own_step) ".{ .fuzz_step = null, .tsan_step = \"unit\" }" else ".{ .fuzz_step = null }";
        const configured = try std.mem.replaceOwned(u8, a, replayed_build, ".{ .tests = step }", try a.print(".{{ .tests = step, .hardened = {s} }}", .{profile}));
        const unit = "    step.dependOn(&run.step);\n    const unit = b.step(\"unit\", \"Run the sample's unit tests\");\n    unit.dependOn(&run.step);\n";
        try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = if (own_step) try std.mem.replaceOwned(u8, a, configured, "    step.dependOn(&run.step);\n", unit) else configured });
        const manifest = try seam.packageFile(io, tmp.dir, "build.zig.zon", a);
        const wired = try std.mem.replaceOwned(u8, a, manifest, ".dependencies = ", ".dependencies = .{}, .dev_dependencies = ");
        try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try std.mem.replaceOwned(u8, a, wired, ", .lazy = true", "") });
        const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
        var carried = std.testing.tmpDir(.{});
        defer carried.cleanup();
        const cache_root = try carried.dir.realPathFileAlloc(io, ".", a);
        var env = try std.testing.environ.createMap(a);
        defer env.deinit();
        for ([_][]const u8{ "PREFLIGHT_SHARD", "PREFLIGHT_REPLAY", "PREFLIGHT_RECORD", "PREFLIGHT_RECORD_SUITE", "PREFLIGHT_THEN", "GITHUB_STEP_SUMMARY", "GITHUB_ENV", "GITHUB_OUTPUT" }) |name| _ = env.swapRemove(name);
        try env.put("PREFLIGHT_SETUP", "false");
        try env.put("PREFLIGHT_CACHE_ROOT", cache_root);
        try env.put("STEP", "hardened-tsan");
        var compile = try env.clone(a);
        try compile.put("BUILD_ARGS", "-Dci-lint=false -Dci-compile-only=true");
        try compile.put("PREFLIGHT_RECORD", "true");
        try compile.put("BAY", try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").bay, a));
        try compile.put("ZIG_LOCAL_CACHE_DIR", try std.Io.Dir.path.join(a, &.{ cache_root, "local" }));
        const compiled = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &compile });
        if (!command.succeeded(compiled)) std.debug.print("{s}\n{s}\n", .{ compiled.stdout, compiled.stderr });
        try std.testing.expect(command.succeeded(compiled));
        try carried.dir.access(io, "preflight-runs/0/tests/00000.json", .{});
        var moved = std.testing.tmpDir(.{});
        defer moved.cleanup();
        const archive_dir = try moved.dir.realPathFileAlloc(io, ".", a);
        const archive = try std.Io.Dir.path.join(a, &.{ archive_dir, "compiled-tsan-1.tar" });
        const packed_root = try seam.build(a, io, .{ .argv = &.{ program, "compiled", "pack", "--root", cache_root, "--out", archive } });
        try std.testing.expect(command.succeeded(packed_root));
        for ([_][]const u8{ "local", "preflight-runs" }) |sub| try carried.dir.deleteTree(io, sub);
        const unpacked = try seam.build(a, io, .{ .argv = &.{ program, "compiled", "unpack", "--from", archive_dir, "--root", cache_root } });
        if (!command.succeeded(unpacked)) std.debug.print("{s}\n", .{unpacked.stderr});
        try std.testing.expect(command.succeeded(unpacked));
        const carried_files = try filesUnder(a, carried.dir, "local");
        var checkout = std.testing.tmpDir(.{ .iterate = true });
        defer checkout.cleanup();
        try copyCheckout(a, tmp.dir, checkout.dir);
        // The job: no Zig on its path or named by ZIG, so any build it started would fail.
        var job = try env.clone(a);
        try job.put("BUILD_ARGS", "-Dci-lint=false");
        try job.put("PREFLIGHT_REPLAY", "true");
        try job.put("ZIG", try std.Io.Dir.path.join(a, &.{ archive_dir, "no-zig", "zig" }));
        try carried.dir.createDirPath(io, "empty-global");
        try job.put("ZIG_GLOBAL_CACHE_DIR", try std.Io.Dir.path.join(a, &.{ cache_root, "empty-global" }));
        try pathWithoutZig(a, &job);
        const replayed = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(checkout.dir) }, .environ_map = &job });
        const said = try std.mem.concat(a, u8, &.{ replayed.stdout, replayed.stderr });
        const whole = command.succeeded(replayed) and std.mem.find(u8, said, ", 0 runs failed\n") != null and std.mem.find(u8, said, ", 0 tests, ") == null;
        if (!whole) std.debug.print("{s}\n", .{said});
        try std.testing.expect(whole);
        // No build ran: the local cache holds the files the unpack left and no other, where a
        // configure or a compile writes its own.
        try std.testing.expectEqualDeep(carried_files, try filesUnder(a, carried.dir, "local"));
    }
}

/// The package in `from` as a job checks it out into `to`: no cache, no package extracted.
fn copyCheckout(a: std.mem.Allocator, from: std.Io.Dir, to: std.Io.Dir) !void {
    const io = std.testing.io;
    var kept = try from.openDir(io, ".", .{ .iterate = true });
    defer kept.close(io);
    var walker = try kept.walkSelectively(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => if (!std.mem.eql(u8, entry.basename, ".zig-cache") and !std.mem.eql(u8, entry.basename, "zig-pkg")) {
            try to.createDirPath(io, entry.path);
            try walker.enter(io, entry);
        },
        .file => try kept.copyFile(entry.path, to, entry.path, io, .{}),
        else => {},
    };
}

/// The fixture's tests beside six programs they run, with `compiles` as its order.
fn orderedFixture(a: std.mem.Allocator, dir: std.Io.Dir, compiles: []const u8) !void {
    try fixture(a, dir);
    try dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/helper.zig", .data = "pub fn main() void {}\n" });
    try edit(a, dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    var helpers: [6]*std.Build.Step.Compile = undefined;
        \\    for (&helpers, 0..) |*helper, nth| {
        \\        helper.* = b.addExecutable(.{ .name = b.fmt("helper-{d}", .{nth}), .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/helper.zig"), .target = target, .optimize = optimize }) });
        \\        if (nth != 5) step.dependOn(&b.addRunArtifact(helper.*).step);
        \\    }
        \\
    );
    try edit(a, dir, "build.zig", "        .tests = step,\n", try a.print("        .tests = step,\n        .compiles = {s},\n", .{compiles}));
}

test "a compile apart's build starts the suite's compile at once, no more others beside it than it has chains, and four of the tools it runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try orderedFixture(a, tmp.dir, ".{ .first = &.{tests}, .then = &.{ helpers[3], helpers[1] } }");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/tool.zig", .data =
        \\const std = @import("std");
        \\
        \\pub fn main(init: std.process.Init) !void {
        \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
        \\    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = "" });
        \\}
        \\
    });
    try edit(a, tmp.dir, "build.zig", "    var helpers: [6]",
        \\    const tool = b.addExecutable(.{ .name = "tool", .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/tool.zig"), .target = b.graph.host }) });
        \\    for (0..12) |nth| {
        \\        const made = b.addRunArtifact(tool);
        \\        _ = made.addOutputFileArg(b.fmt("made-{d}", .{nth}));
        \\        tests.step.dependOn(&made.step);
        \\    }
        \\    var helpers: [6]
    );
    // The build reads its own graph as the gate left it, which is what Zig's build runner starts
    // steps from, in whatever order its seed gives those that are ready.
    try afterGate(a, tmp.dir,
        \\    if (b.user_input_options.contains("ci-compile-only")) {
        \\        var others: usize = 0;
        \\        var starting: usize = 0;
        \\        for (b.top_level_steps.get("ci-test").?.step.dependencies.items) |dependency| {
        \\            const compile = dependency.cast(std.Build.Step.Compile) orelse continue;
        \\            var waits: usize = 0;
        \\            for (dependency.dependencies.items) |on| waits += @intFromBool(on.cast(std.Build.Step.Compile) != null);
        \\            if (compile == tests) {
        \\                if (waits != 0) @panic("the suite's compile waits on another");
        \\                var tools: usize = 0;
        \\                var ready: usize = 0;
        \\                for (dependency.dependencies.items) |on| if (on.cast(std.Build.Step.Run) != null) {
        \\                    tools += 1;
        \\                    for (on.dependencies.items) |ahead| {
        \\                        if (ahead.cast(std.Build.Step.Run) != null) break;
        \\                    } else ready += 1;
        \\                };
        \\                if (tools != 12) @panic("the suite's compile lacks the tools it runs");
        \\                if (ready != 4) @panic("more of the tools start at once than the runner has cores");
        \\                continue;
        \\            }
        \\            if (std.mem.eql(u8, compile.name, "tool")) continue;
        \\            others += 1;
        \\            starting += @intFromBool(waits == 0);
        \\            if ((compile == helpers[3] or compile == helpers[1]) and waits != 0) @panic("the longest of the rest are not ahead");
        \\        }
        \\        if (others < 5) @panic("the compile apart lacks the tests' programs");
        \\        if (starting > 3) @panic("more compiles start beside the suite's than there are chains");
        \\        std.debug.print("graph read: {d} others\\n", .{others});
        \\    }
        \\
    );
    const compiled = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false", "-Dci-compile-only=true", "-j64" }), .cwd = .{ .dir = .of(tmp.dir) } });
    const whole = command.succeeded(compiled) and std.mem.find(u8, compiled.stderr, "graph read: ") != null;
    if (!whole) std.debug.print("{s}\n", .{compiled.stderr});
    try std.testing.expect(whole);
}

test "a tool whose program is made of what another tool writes is held behind it in a compile apart, one that only a module needs among the four" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/tool.zig", .data =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
        \\    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = "" });
        \\}
        \\
    });
    // The suite's compile names four runs of `late` ahead of the run that makes a source of it,
    // and needs four more by its module alone.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    var tools: [2]*std.Build.Step.Compile = undefined;
        \\    for (&tools, [_][]const u8{ "early", "late" }) |*tool, name| tool.* = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/tool.zig"), .target = b.graph.host }) });
        \\    const source = b.addRunArtifact(tools[0]);
        \\    tools[1].root_module.addAnonymousImport("made", .{ .root_source_file = source.addOutputFileArg("made.zig") });
        \\    var late: [8]*std.Build.Step.Run = undefined;
        \\    for (&late, 0..) |*run, nth| {
        \\        run.* = b.addRunArtifact(tools[1]);
        \\        const written = run.*.addOutputFileArg(b.fmt("late-{d}.zig", .{nth}));
        \\        if (nth < 4) tests.step.dependOn(&run.*.step) else tests.root_module.addAnonymousImport(b.fmt("late-{d}", .{nth}), .{ .root_source_file = written });
        \\    }
        \\    tests.step.dependOn(&source.step);
        \\
    );
    try afterGate(a, tmp.dir,
        \\    if (b.user_input_options.contains("ci-compile-only")) {
        \\        var free: usize = 0;
        \\        for (late) |run| for (run.step.dependencies.items) |ahead| {
        \\            if (ahead.cast(std.Build.Step.Run) != null) break;
        \\        } else {
        \\            free += 1;
        \\        };
        \\        std.debug.print("graph read: {d} held by none\\n", .{free});
        \\    }
        \\
    );
    const compiled = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false", "-Dci-compile-only=true", "-j64" }), .cwd = .{ .dir = .of(tmp.dir) } });
    // Four chains, the source's run at the head of one.
    const whole = command.succeeded(compiled) and std.mem.find(u8, compiled.stderr, "graph read: 3 held by none") != null;
    if (!whole) std.debug.print("{s}\n", .{compiled.stderr});
    try std.testing.expect(whole);
}

test "a compile apart orders a program that makes a module's source ahead of the test that imports it, and takes one named that only a module needs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/maker.zig", .data =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
        \\    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = "pub const one = 1;\n" });
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/made.zig", .data =
        \\const std = @import("std");
        \\test "what the two programs wrote" {
        \\    try std.testing.expectEqual(@import("maker").one, @import("shaper").one);
        \\}
        \\
    });
    // Three tests, one for each chain: a program ordered behind them waits on one of them,
    // whichever chain it is in. The tests' step needs `maker` itself too, and `shaper` by the
    // tests' modules alone.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    var made: [3]*std.Build.Step.Compile = undefined;
        \\    for (&made, 0..) |*one, nth| one.* = b.addTest(.{ .name = b.fmt("made-{d}", .{nth}), .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/made.zig"), .target = target, .optimize = optimize }) });
        \\    var programs: [2]*std.Build.Step.Compile = undefined;
        \\    for (&programs, [_][]const u8{ "maker", "shaper" }) |*program, name| {
        \\        program.* = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/maker.zig"), .target = b.graph.host }) });
        \\        for (made) |one| one.root_module.addAnonymousImport(name, .{ .root_source_file = b.addRunArtifact(program.*).addOutputFileArg("made.zig") });
        \\    }
        \\    for (made) |one| step.dependOn(&b.addRunArtifact(one).step);
        \\    step.dependOn(&programs[0].step);
        \\
    );
    const behind = ".then = &.{ made[0], made[1], made[2], programs[0] }";
    try edit(a, tmp.dir, "build.zig", "        .tests = step,\n", "        .tests = step,\n        .compiles = .{ .first = &.{tests}, " ++ behind ++ " },\n");
    const argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false", "-Dci-compile-only=true", "-j64" });
    const direct = try seam.build(a, io, .{ .argv = argv, .cwd = .{ .dir = .of(tmp.dir) } });
    if (!command.succeeded(direct)) std.debug.print("{s}\n", .{direct.stderr});
    try std.testing.expect(command.succeeded(direct));
    try edit(a, tmp.dir, "build.zig", behind, ".then = &.{ programs[1], made[0] }");
    try afterGate(a, tmp.dir,
        \\    if (b.user_input_options.contains("ci-compile-only")) {
        \\        var ordered = false;
        \\        for (b.top_level_steps.get("ci-test").?.step.dependencies.items) |on| ordered = ordered or on == &programs[1].step;
        \\        std.debug.print("graph read: shaper {s}\\n", .{if (ordered) "ordered" else "left out"});
        \\    }
        \\
    );
    const by_module = try seam.build(a, io, .{ .argv = argv, .cwd = .{ .dir = .of(tmp.dir) } });
    const whole = command.succeeded(by_module) and std.mem.find(u8, by_module.stderr, "graph read: shaper ordered") != null;
    if (!whole) std.debug.print("{s}\n", .{by_module.stderr});
    try std.testing.expect(whole);
}

test "a program whose module's source a test's run makes is run by every shard, as one that waits for a test is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const says = b.addTest(.{ .name = "says", .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/says.zig"), .target = target }) });
        \\    const reader = b.addExecutable(.{ .name = "reader", .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/reader.zig"), .target = target }) });
        \\    reader.root_module.addAnonymousImport("said", .{ .root_source_file = b.addRunArtifact(says).addOutputFileArg("said.zig") });
        \\    const reading = b.addRunArtifact(reader);
        \\    step.dependOn(&reading.step);
        \\
    );
    // The graph each shard is given says it; nothing of it is built.
    try afterGate(a, tmp.dir,
        \\    var held = false;
        \\    for (b.top_level_steps.get("ci-test").?.step.dependencies.items) |on| held = held or on == &reading.step;
        \\    std.debug.print("graph read: reader {s}\\n", .{if (held) "held" else "left out"});
        \\    _ = b.step("graph", "Nothing but the graph");
        \\
    );
    for ([_][]const u8{ "1/2", "2/2" }) |shard| {
        const read = try buildFixture(a, tmp.dir, &.{ "graph", "-Dci-lint=false", try a.print("-Dci-shard={s}", .{shard}) });
        const whole = command.succeeded(read) and std.mem.find(u8, read.stderr, "graph read: reader held") != null;
        if (!whole) std.debug.print("{s}: {s}\n", .{ shard, read.stderr });
        try std.testing.expect(whole);
    }
}

/// The record files a compile job of the ordered fixture writes, its share `part` (`i/n`, or
/// null for the whole suite), by name, and how many of them run a program named `helper`.
fn recordedShare(a: std.mem.Allocator, dir: std.Io.Dir, part: ?[]const u8, helper: []const u8) !struct { names: []const []const u8, helpers: usize } {
    const io = std.testing.io;
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    var carried = std.testing.tmpDir(.{});
    defer carried.cleanup();
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    for ([_][]const u8{ "PREFLIGHT_SHARD", "PREFLIGHT_REPLAY", "GITHUB_STEP_SUMMARY", "GITHUB_ENV", "GITHUB_OUTPUT" }) |name| _ = env.swapRemove(name);
    try env.put("STEP", "ci-test");
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_CACHE_ROOT", try carried.dir.realPathFileAlloc(io, ".", a));
    try env.put("PREFLIGHT_RECORD", "true");
    try env.put("BUILD_ARGS", if (part) |share| try a.print("-Dci-lint=false -Dci-compile-only=true -Dci-compile-part={s}", .{share}) else "-Dci-lint=false -Dci-compile-only=true");
    try env.put("ZIG_LOCAL_CACHE_DIR", try warmCarried(a, carried.dir));
    const compiled = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(dir) }, .environ_map = &env });
    if (!command.succeeded(compiled)) {
        std.log.err("the compile job of share {s} failed:\n{s}\n{s}", .{ part orelse "whole", compiled.stdout, compiled.stderr });
        return error.TestCompileFailed;
    }
    var names: std.ArrayList([]const u8) = .empty;
    var helpers: usize = 0;
    var runs = try carried.dir.openDir(io, "preflight-runs/0/tests", .{ .iterate = true });
    defer runs.close(io);
    var listing = runs.iterate();
    while (try listing.next(io)) |entry| {
        try names.append(a, try a.dupe(u8, entry.name));
        // The program is the run's first argument that names it, after the bound that wraps it,
        // by its name without the system's executable suffix: Windows names it helper-0.exe
        // (preflight's nightly counted none there).
        for (try recordedArgv(a, carried.dir, try std.Io.Dir.path.join(a, &.{ "preflight-runs/0/tests", entry.name }))) |arg| {
            const name = std.Io.Dir.path.basename(arg);
            if (std.mem.eql(u8, if (std.mem.endsWith(u8, name, builtin.target.exeFileExt())) name[0 .. name.len - builtin.target.exeFileExt().len] else name, helper)) {
                helpers += 1;
                break;
            }
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.less);
    return .{ .names = names.items, .helpers = helpers };
}

test "a suite compiled in two jobs deals its binaries one to each and the rest in turn, each recording its own binaries' runs, and the two every run of the suite's once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Two suite binaries, as relic's two ReleaseSafe parts: one to each job.
    try orderedFixture(a, tmp.dir, ".{ .first = &.{ tests, helpers[0] }, .then = &.{ helpers[3], helpers[1] } }");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{}" });
    const whole = try recordedShare(a, tmp.dir, null, "helper-0");
    const first = try recordedShare(a, tmp.dir, "1/2", "helper-0");
    const second = try recordedShare(a, tmp.dir, "2/2", "helper-0");
    try std.testing.expect(first.names.len != 0 and second.names.len != 0);
    try std.testing.expectEqual(whole.names.len, first.names.len + second.names.len);
    for (whole.names) |name| {
        var held: usize = 0;
        for ([_][]const []const u8{ first.names, second.names }) |share| for (share) |other| {
            held += @intFromBool(std.mem.eql(u8, name, other));
        };
        try std.testing.expectEqual(@as(usize, 1), held);
    }
    // The second suite binary, helper-0, is the second job's: its run is recorded there alone.
    try std.testing.expectEqual(@as(usize, 1), whole.helpers);
    try std.testing.expectEqual(@as(usize, 0), first.helpers);
    try std.testing.expectEqual(@as(usize, 1), second.helpers);
}

test "the ThreadSanitizer run's build deals the compiles of the step it runs, the package's own or the tests, each to one of its compile jobs" {
    if ((builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) or (builtin.target.cpu.arch != .x86_64 and builtin.target.cpu.arch != .aarch64)) return error.SkipZigTest;
    for ([_]struct { given: []const u8, step: []const u8, compiles: []const u8 }{
        .{ .given = "unit", .step = "unit", .compiles = "helper-0 helper-1 test" },
        // preflight's own program counts the tests: a compile of theirs where the build is given none built.
        .{ .given = "test", .step = "ci-test", .compiles = "helper-0 helper-1 helper-2 helper-3 helper-4 " ++ (if (held_checks == null) "preflight-checks " else "") ++ "test" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try orderedFixture(a, tmp.dir, ".{ .first = &.{ tests, helpers[0] } }");
        try edit(a, tmp.dir, "build.zig", ".hardened = .{ .fuzz_step = \"profile-tests\", .tsan_step = \"profile-tests\"", try a.print(".hardened = .{{ .fuzz_step = null, .tsan_step = \"{s}\"", .{case.given}));
        try edit(a, tmp.dir, "build.zig", "    var helpers: [6]",
            \\    const unit = b.step("unit", "Run the unit tests and two programs");
            \\    unit.dependOn(&b.addRunArtifact(tests).step);
            \\    var helpers: [6]
        );
        try edit(a, tmp.dir, "build.zig", "        if (nth != 5)", "        if (nth < 2) unit.dependOn(&b.addRunArtifact(helper.*).step);\n        if (nth != 5)");
        // Configured alone: what the run's build makes of the step it is given to build.
        try afterGate(a, tmp.dir, try a.print(
            \\    for (b.top_level_steps.get("{s}").?.step.dependencies.items) |dependency| {{
            \\        if (dependency.cast(std.Build.Step.Compile)) |compile| std.debug.print("dealt {{s}}\n", .{{compile.name}});
            \\    }}
            \\    _ = b.step("nothing", "Build nothing");
            \\
        , .{case.step}));
        var shares: [2]std.ArrayList([]const u8) = @splat(.empty);
        for (&shares, 1..) |*share, number| {
            const configured = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{ "nothing", "-Dci-lint=false", "-Dci-hardened=true", "-Dci-tsan=true", "-Dci-compile-only=true", try a.print("-Dci-compile-part={d}/2", .{number}) }), .cwd = .{ .dir = .of(tmp.dir) } });
            if (!command.succeeded(configured)) std.debug.print("{s}\n", .{configured.stderr});
            try std.testing.expect(command.succeeded(configured));
            var lines = std.mem.splitScalar(u8, configured.stderr, '\n');
            while (lines.next()) |line| if (std.mem.startsWith(u8, line, "dealt ")) try share.append(a, std.mem.trimEnd(u8, line["dealt ".len..], "\r"));
        }
        // Every compile of the step, each in one share alone.
        const all = try std.mem.concat(a, []const u8, &.{ shares[0].items, shares[1].items });
        std.mem.sort([]const u8, all, {}, struct {
            fn before(_: void, one: []const u8, other: []const u8) bool {
                return std.mem.lessThan(u8, one, other);
            }
        }.before);
        try std.testing.expectEqualStrings(case.compiles, try std.mem.join(a, " ", all));
        // The suite's two binaries, one to each.
        for (shares, [_][]const u8{ "test", "helper-0" }) |share, binary| {
            for (share.items) |name| {
                if (std.mem.eql(u8, name, binary)) break;
            } else return error.TestExpectedSuiteBinary;
        }
    }
}

test "a compile the order names that the tests do not reach, or that it names twice, fails the tests by its name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try orderedFixture(a, tmp.dir, ".{ .first = &.{tests}, .then = &.{ helpers[5], helpers[1], helpers[1] } }");
    const refused = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false" }), .cwd = .{ .dir = .of(tmp.dir) } });
    const named = !command.succeeded(refused) and std.mem.find(u8, refused.stderr, "compiles: the tests do not reach helper-5") != null and std.mem.find(u8, refused.stderr, "compiles: helper-1 is named twice") != null;
    if (!named) std.debug.print("{s}\n", .{refused.stderr});
    try std.testing.expect(named);
}

test "a compile refuses a run that names a path no suite's job is sure to have, by the run and the path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/helper.zig", .data = replayed_helper });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{}" });
    // Files of this machine's alone, one given as a path and one as text.
    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    const root_path = try outside.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const u8{ "as-path", "as-text" }) |name| try outside.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    const given = try std.Io.Dir.path.join(a, &.{ root_path, "as-path" });
    const written = try std.Io.Dir.path.join(a, &.{ root_path, "as-text" });
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n", try a.print(
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const helper = b.addExecutable(.{{ .name = "sample-helper", .root_module = b.createModule(.{{ .root_source_file = b.path("src/testing/helper.zig"), .target = target, .optimize = optimize }}) }});
        \\    const strays = b.addRunArtifact(helper);
        \\    strays.addFileArg(.{{ .cwd_relative = "{f}" }});
        \\    strays.addArg("--file={f}");
        \\    step.dependOn(&strays.step);
        \\
    , .{ std.zig.fmtString(given), std.zig.fmtString(written) }));
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    var carried = std.testing.tmpDir(.{});
    defer carried.cleanup();
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    for ([_][]const u8{ "PREFLIGHT_SHARD", "PREFLIGHT_REPLAY", "GITHUB_STEP_SUMMARY", "GITHUB_ENV", "GITHUB_OUTPUT" }) |name| _ = env.swapRemove(name);
    try env.put("STEP", "ci-test");
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_CACHE_ROOT", try carried.dir.realPathFileAlloc(io, ".", a));
    try env.put("PREFLIGHT_RECORD", "true");
    try env.put("BUILD_ARGS", "-Dci-lint=false -Dci-compile-only=true");
    try env.put("ZIG_LOCAL_CACHE_DIR", try warmCarried(a, carried.dir));
    const compiled = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    const said = try std.mem.concat(a, u8, &.{ compiled.stdout, compiled.stderr });
    for ([_][]const u8{ given, written }) |path| {
        const refusal = try a.print("names {s}, which is in none of the places a suite's job has", .{path});
        if (std.mem.find(u8, said, refusal) == null) std.debug.print("{s}\n", .{said});
        try std.testing.expect(std.mem.find(u8, said, refusal) != null);
    }
    try std.testing.expect(!command.succeeded(compiled));
}

test "a compile for another machine records the setup step's program and the tests of it built for the machine its tests run on, not the compiling one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/helper.zig", .data = replayed_helper });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"setup_step\": \"sample-setup\"}" });
    // relic's ci-setup: built for the build's own machine (`b.graph.host`), which a Mac's
    // compile on Linux is not. Recorded as built, the Mac's replay would start a Linux program.
    // Its tests come first, and still the machine is the one the options name.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    const setup_tool = b.addExecutable(.{ .name = "sample-setup", .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/helper.zig"), .target = b.graph.host, .optimize = .debug }) });
        \\    const setup_run = b.addRunArtifact(setup_tool);
        \\    setup_run.addPassthruArgs();
        \\    b.step("sample-setup", "The sample's tools").dependOn(&setup_run.step);
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "sample-setup-tests", .root_module = setup_tool.root_module })).step);
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\
    );
    // A machine of another system than this one, and the first bytes its programs start with.
    const other: struct { target: []const u8, magic: []const u8 } = if (builtin.target.os.tag == .linux)
        .{ .target = "x86_64-macos", .magic = "\xcf\xfa\xed\xfe" }
    else
        .{ .target = "x86_64-linux-musl", .magic = "\x7fELF" };
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    var carried = std.testing.tmpDir(.{});
    defer carried.cleanup();
    const cache_root = try carried.dir.realPathFileAlloc(io, ".", a);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    for ([_][]const u8{ "PREFLIGHT_SHARD", "PREFLIGHT_REPLAY", "GITHUB_STEP_SUMMARY", "GITHUB_ENV", "GITHUB_OUTPUT" }) |name| _ = env.swapRemove(name);
    try env.put("STEP", "ci-test");
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_CACHE_ROOT", cache_root);
    try env.put("PREFLIGHT_RECORD", "true");
    try env.put("BUILD_ARGS", try a.print("-Dci-lint=false -Dci-compile-only=true -Dtarget={s}", .{other.target}));
    // Nothing is carried: the fixtures' cache, warm.
    try env.put("ZIG_LOCAL_CACHE_DIR", try warmCarried(a, carried.dir));
    const compiled = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(compiled)) std.debug.print("{s}\n{s}\n", .{ compiled.stdout, compiled.stderr });
    try std.testing.expect(command.succeeded(compiled));
    var programs: std.ArrayList([]const u8) = .empty;
    try programs.append(a, (try recordedArgv(a, carried.dir, "preflight-runs/0/setup/00000.json"))[0]);
    // The package's tests and its setup program's: each a test binary's own run.
    var runs = try carried.dir.openDir(io, "preflight-runs/0/tests", .{ .iterate = true });
    defer runs.close(io);
    var listing = runs.iterate();
    while (try listing.next(io)) |entry| {
        const name = try std.Io.Dir.path.join(a, &.{ "preflight-runs/0/tests", entry.name });
        if (std.mem.find(u8, try seam.file(io, carried.dir, name, a, .record), "\"zig_test\"") != null) try programs.append(a, (try recordedArgv(a, carried.dir, name))[0]);
    }
    try std.testing.expectEqual(3, programs.items.len);
    for (programs.items) |started| {
        var head: [4]u8 = undefined;
        const file = try std.Io.Dir.cwd().openFile(io, started, .{});
        defer file.close(io);
        var reader = file.reader(io, &.{});
        try reader.interface.readSliceAll(&head);
        if (!std.mem.eql(u8, other.magic, &head)) std.debug.print("{s} starts {x}, not {s}'s {x}\n", .{ started, head, other.target, other.magic });
        try std.testing.expectEqualSlices(u8, other.magic, &head);
    }
}

/// A machine's host side, as `preflight-vm` is: `image <out>` makes its image, `run <image>
/// <program>...` would boot it and run the program inside; `cpu` says the CPU it is built for.
const machine_helper =
    \\const std = @import("std");
    \\pub fn main(init: std.process.Init) !void {
    \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
    \\    if (std.mem.eql(u8, args[1], "image")) try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = "image" });
    \\    if (std.mem.eql(u8, args[1], "cpu")) try std.Io.File.stdout().writeStreamingAll(init.io, @import("builtin").cpu.model.name);
    \\}
    \\
;

test "a compile for a machine's target records its run on the runner that boots it: the machine's host side for the runner, the image made in the compile, the tests as built" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/machine.zig", .data = machine_helper });
    // A run as `vm.zig`'s Machine.wrap makes one: the host side, built for the build's own
    // machine, its command and the image a run of it makes, then the tests built for the
    // machine. (Machine.wrap puts it in front of preflight's own run of the tests, inside addCi.)
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    const machine_tool = b.addExecutable(.{ .name = "sample-vm", .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/machine.zig"), .target = b.graph.host, .optimize = .debug }) });
        \\    const make_image = b.addRunArtifact(machine_tool);
        \\    make_image.addArg("image");
        \\    const image = make_image.addOutputFileArg("image");
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const booted = b.addRunArtifact(machine_tool);
        \\    booted.addArg("run");
        \\    booted.addFileArg(image);
        \\    booted.addArtifactArg(tests);
        \\    step.dependOn(&booted.step);
        \\
    );
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    var carried = std.testing.tmpDir(.{});
    defer carried.cleanup();
    const cache_root = try carried.dir.realPathFileAlloc(io, ".", a);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    for ([_][]const u8{ "PREFLIGHT_SHARD", "PREFLIGHT_REPLAY", "GITHUB_STEP_SUMMARY", "GITHUB_ENV", "GITHUB_OUTPUT" }) |name| _ = env.swapRemove(name);
    try env.put("STEP", "ci-test");
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_CACHE_ROOT", cache_root);
    try env.put("PREFLIGHT_RECORD", "true");
    // riscv64 Linux, which only a machine runs here (`vm.machineFor`).
    try env.put("BUILD_ARGS", "-Dci-lint=false -Dci-compile-only=true -Dtarget=riscv64-linux-musl");
    // Nothing is carried: the fixtures' cache, warm.
    try env.put("ZIG_LOCAL_CACHE_DIR", try warmCarried(a, carried.dir));
    const compiled = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(compiled)) std.debug.print("{s}\n{s}\n", .{ compiled.stdout, compiled.stderr });
    try std.testing.expect(command.succeeded(compiled));
    // The booted run among the recorded ones, and no run of the image's own: the compile made it.
    var runs = try carried.dir.openDir(io, "preflight-runs/0/tests", .{ .iterate = true });
    defer runs.close(io);
    var it = runs.iterate();
    // A run but the tests' own is started under preflight's bound (`preflight-bound <ns> <name>
    // -- <argv>`).
    var booted: ?[]const []const u8 = null;
    while (try it.next(io)) |entry| {
        const argv = try recordedArgv(a, carried.dir, try std.Io.Dir.path.join(a, &.{ "preflight-runs/0/tests", entry.name }));
        const start = for (argv, 0..) |arg, index| {
            if (std.mem.eql(u8, arg, "--")) break index + 1;
        } else continue;
        // The image's own run is none of them: only the booted run starts the host side.
        if (std.mem.find(u8, argv[start], "sample-vm") != null) {
            try std.testing.expectEqualStrings("run", argv[start + 1]);
            booted = argv[start..];
        }
    }
    const recorded = booted orelse return error.TestExpectedBootedRun;
    // The host side for the runner, built again for its baseline CPU, which every runner of the
    // kind has: not riscv64's, and not this machine's own CPU.
    const said = try seam.build(a, io, .{ .argv = &.{ recorded[0], "cpu" } });
    try std.testing.expect(command.succeeded(said));
    try std.testing.expectEqualStrings(std.Target.Cpu.baseline(builtin.target.cpu.arch, builtin.target.os).model.name, said.stdout);
    // The image, made by the compile, in the caches carried.
    try std.testing.expectEqualStrings("image", try seam.file(io, std.Io.Dir.cwd(), recorded[2], a, .record));
    // The tests as built, for riscv64 (ELF e_machine 0xf3), which the machine runs.
    const elf = try seam.header(std.elf.Elf64.Ehdr, io, std.Io.Dir.cwd(), recorded[3]) orelse return error.TestExpectedProgram;
    try std.testing.expectEqualSlices(u8, std.elf.MAGIC, &elf.ident.magic);
    try std.testing.expectEqual(std.elf.EM.RISCV, elf.machine);
}

test "a run the tests' run waits for and reads nothing of, though it names an output, runs in the compile job and fails it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A check that names a stamp so that Zig caches it: the tests' run waits for it by its step.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/stamp.zig", .data =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
        \\    if (std.mem.eql(u8, args[1], "fails")) return error.TheCheckFailed;
        \\    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = "checked" });
        \\}
        \\
    });
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    const checker = b.addRunArtifact(b.addExecutable(.{ .name = "sample-stamp", .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/stamp.zig"), .target = b.graph.host }) }));
        \\    checker.addArg("passes");
        \\    _ = checker.addOutputFileArg("stamp");
        \\    const checked = b.addRunArtifact(tests);
        \\    checked.step.dependOn(&checker.step);
        \\    step.dependOn(&checked.step);
        \\
    );
    // In the build's cache, as a hosted job's: a run's paths are written from that place.
    const recorded = try std.Io.Dir.path.join(a, &.{ try std.Io.Dir.cwd().realPathFileAlloc(io, try fixtureCache(a), a), "preflight-runs", &tmp.sub_path });
    defer std.Io.Dir.cwd().deleteTree(io, recorded) catch |err| std.debug.panic("the fixtures' cache keeps a test's recorded runs: {t}", .{err});
    const argv: []const []const u8 = &.{ "ci-test", "-Dci-lint=false", "-Dci-compile-only=true", try a.print("-Dci-recorded={s}", .{recorded}) };
    const passed = try buildFixture(a, tmp.dir, argv);
    if (!command.succeeded(passed)) std.debug.print("{s}", .{passed.stderr});
    try std.testing.expect(command.succeeded(passed));
    try edit(a, tmp.dir, "build.zig", "checker.addArg(\"passes\");", "checker.addArg(\"fails\");");
    const failed = try buildFixture(a, tmp.dir, argv);
    if (command.succeeded(failed) or std.mem.find(u8, failed.stderr, "TheCheckFailed") == null) std.debug.print("{s}", .{failed.stderr});
    try std.testing.expect(!command.succeeded(failed));
    try std.testing.expect(std.mem.find(u8, failed.stderr, "TheCheckFailed") != null);
}

test "a replayed Windows test finds the DLL its build made, in the caches" {
    // Elsewhere a program names its libraries by their paths, and needs no `PATH`.
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/linked.zig", .data = "export fn answered() u32 {\n    return 42;\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/links.zig", .data =
        \\extern fn answered() u32;
        \\test "the library answers" {
        \\    try @import("std").testing.expectEqual(42, answered());
        \\}
        \\
    });
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const linked = b.addLibrary(.{ .name = "sample-linked", .linkage = .dynamic, .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/linked.zig"), .target = target, .optimize = optimize }) });
        \\    const links = b.addTest(.{ .name = "sample-links", .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/links.zig"), .target = target, .optimize = optimize }) });
        \\    links.root_module.linkLibrary(linked);
        \\    step.dependOn(&b.addRunArtifact(links).step);
        \\
    );
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    var carried = std.testing.tmpDir(.{});
    defer carried.cleanup();
    var env = try std.testing.environ.createMap(a);
    for ([_][]const u8{ "PREFLIGHT_SHARD", "PREFLIGHT_REPLAY", "PREFLIGHT_RECORD", "PREFLIGHT_THEN", "GITHUB_STEP_SUMMARY", "GITHUB_ENV", "GITHUB_OUTPUT" }) |name| _ = env.swapRemove(name);
    try env.put("STEP", "ci-test");
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_CACHE_ROOT", try carried.dir.realPathFileAlloc(io, ".", a));
    try env.put("ZIG_LOCAL_CACHE_DIR", try warmCarried(a, carried.dir));
    var compile = try env.clone(a);
    try compile.put("PREFLIGHT_RECORD", "true");
    try compile.put("BUILD_ARGS", "-Dci-lint=false -Dci-compile-only=true");
    const compiled = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &compile });
    if (!command.succeeded(compiled)) std.debug.print("{s}\n{s}\n", .{ compiled.stdout, compiled.stderr });
    try std.testing.expect(command.succeeded(compiled));
    try env.put("PREFLIGHT_REPLAY", "true");
    try env.put("BUILD_ARGS", "-Dci-lint=false");
    const replayed = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(replayed)) std.debug.print("{s}\n{s}\n", .{ replayed.stdout, replayed.stderr });
    try std.testing.expect(command.succeeded(replayed));
}

test "a compile for a machine's target records its run through the runner's prebuilt host side, by its path, as the toolchain carries preflight-vm" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The host side built ahead, as the toolchain job builds preflight-vm beside the checks
    // (`vm.Programs.prebuilt`): a program the build names by its path and compiles nothing of,
    // in the directory preflight runs from, outside the package's checkout as it is for a
    // package in a directory of its repository.
    var held = std.testing.tmpDir(.{});
    defer held.cleanup();
    try held.dir.writeFile(io, .{ .sub_path = "machine.zig", .data = machine_helper });
    const held_root = try held.dir.realPathFileAlloc(io, ".", a);
    const host_side = try std.Io.Dir.path.join(a, &.{ held_root, "sample-vm" });
    const built = try seam.build(a, io, .{ .argv = &.{ zig_exe, "build-exe", "machine.zig", try a.print("-femit-bin={s}", .{host_side}) }, .cwd = .{ .dir = .of(held.dir) } });
    if (!command.succeeded(built)) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(command.succeeded(built));
    // A run as `vm.zig`'s Machine.wrap makes one with a prebuilt host side: its path first, as a
    // file the run reads, its command and the image a run of it makes, then the tests. The path
    // is escaped as a Zig string: Windows writes `D:\a\...`, no escape Zig has, and the build
    // did not compile.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n", try a.print(
        \\    const machine_tool = b.graph.cwdRelativePath("{f}");
        \\    const make_image = b.addSystemCommand(&.{{"{f}"}});
        \\    make_image.addFileInput(machine_tool);
        \\    make_image.addArg("image");
        \\    const image = make_image.addOutputFileArg("image");
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const booted = std.Build.Step.Run.create(b, "run sample-vm");
        \\    booted.addFileArg(machine_tool);
        \\    booted.addArg("run");
        \\    booted.addFileArg(image);
        \\    booted.addArtifactArg(tests);
        \\    step.dependOn(&booted.step);
        \\
    , .{ std.zig.fmtString(host_side), std.zig.fmtString(host_side) }));
    try std.Io.Dir.cwd().copyFile(@import("test_options").preflight, held.dir, "preflight", io, .{});
    const program = try std.Io.Dir.path.join(a, &.{ held_root, "preflight" });
    var carried = std.testing.tmpDir(.{});
    defer carried.cleanup();
    const cache_root = try carried.dir.realPathFileAlloc(io, ".", a);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    for ([_][]const u8{ "PREFLIGHT_SHARD", "PREFLIGHT_REPLAY", "GITHUB_STEP_SUMMARY", "GITHUB_ENV", "GITHUB_OUTPUT" }) |name| _ = env.swapRemove(name);
    try env.put("STEP", "ci-test");
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_CACHE_ROOT", cache_root);
    try env.put("PREFLIGHT_RECORD", "true");
    try env.put("BUILD_ARGS", "-Dci-lint=false -Dci-compile-only=true -Dtarget=riscv64-linux-musl");
    try env.put("ZIG_LOCAL_CACHE_DIR", try warmCarried(a, carried.dir));
    const compiled = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(compiled)) std.debug.print("{s}\n{s}\n", .{ compiled.stdout, compiled.stderr });
    try std.testing.expect(command.succeeded(compiled));
    var runs = try carried.dir.openDir(io, "preflight-runs/0/tests", .{ .iterate = true });
    defer runs.close(io);
    var it = runs.iterate();
    var booted: ?[]const []const u8 = null;
    while (try it.next(io)) |entry| {
        const argv = try recordedArgv(a, carried.dir, try std.Io.Dir.path.join(a, &.{ "preflight-runs/0/tests", entry.name }));
        const start = for (argv, 0..) |arg, index| {
            if (std.mem.eql(u8, arg, "--")) break index + 1;
        } else continue;
        if (std.mem.find(u8, argv[start], "sample-vm") != null) {
            try std.testing.expectEqualStrings("run", argv[start + 1]);
            booted = argv[start..];
        }
    }
    const recorded = booted orelse return error.TestExpectedBootedRun;
    // The prebuilt host side itself, written from preflight's place, which each suite's job
    // fills with the directory its own preflight runs from: nothing compiled for it, and it runs.
    // What follows the place is as the run wrote it: the separator this system joined with.
    try std.testing.expectEqualStrings("\x00preflight\x00" ++ std.Io.Dir.path.sep_str ++ "sample-vm", recorded[0]);
    const filled = try std.mem.replaceOwned(u8, a, recorded[0], "\x00preflight\x00", held_root);
    try std.testing.expectEqualStrings(host_side, filled);
    const said = try seam.build(a, io, .{ .argv = &.{ filled, "cpu" } });
    try std.testing.expect(command.succeeded(said));
    try std.testing.expectEqualStrings("image", try seam.file(io, std.Io.Dir.cwd(), recorded[2], a, .record));
    const elf = try seam.header(std.elf.Elf64.Ehdr, io, std.Io.Dir.cwd(), recorded[3]) orelse return error.TestExpectedProgram;
    try std.testing.expectEqual(std.elf.EM.RISCV, elf.machine);
}

test "a compile for its runner kind's CPU records the setup step's program built for that CPU, not the compiling machine's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/cpu.zig", .data =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    var buffer: [64]u8 = undefined;
        \\    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
        \\    try out.interface.writeAll(@import("builtin").cpu.model.name);
        \\    try out.interface.flush();
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"setup_step\": \"sample-setup\"}" });
    // A program built for the compiling machine's CPU (`b.graph.host`, relic's ci-setup): a
    // hosted compile job's znver5 holds what a znver3 runner of its kind lacks.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    step.dependOn(&b.addRunArtifact(tests).step);
        \\    const setup_tool = b.addExecutable(.{ .name = "sample-cpu", .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/cpu.zig"), .target = b.graph.host, .optimize = .debug }) });
        \\    b.step("sample-setup", "The sample's tools").dependOn(&b.addRunArtifact(setup_tool).step);
        \\
    );
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    var carried = std.testing.tmpDir(.{});
    defer carried.cleanup();
    const cache_root = try carried.dir.realPathFileAlloc(io, ".", a);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    for ([_][]const u8{ "PREFLIGHT_SHARD", "PREFLIGHT_REPLAY", "GITHUB_STEP_SUMMARY", "GITHUB_ENV", "GITHUB_OUTPUT" }) |name| _ = env.swapRemove(name);
    try env.put("STEP", "ci-test");
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_CACHE_ROOT", cache_root);
    try env.put("PREFLIGHT_RECORD", "true");
    // The tests built for the architecture's baseline, as the plan's `-Dcpu` names a kind's.
    try env.put("BUILD_ARGS", "-Dci-lint=false -Dci-compile-only=true -Dcpu=baseline");
    try env.put("ZIG_LOCAL_CACHE_DIR", try warmCarried(a, carried.dir));
    const compiled = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(compiled)) std.debug.print("{s}\n{s}\n", .{ compiled.stdout, compiled.stderr });
    try std.testing.expect(command.succeeded(compiled));
    const recorded = try recordedArgv(a, carried.dir, "preflight-runs/0/setup/00000.json");
    const said = try seam.build(a, io, .{ .argv = recorded[0..1] });
    try std.testing.expect(command.succeeded(said));
    // Where this machine's CPU is the baseline (an M1), the old recording passed this too.
    try std.testing.expectEqualStrings(std.Target.Cpu.baseline(builtin.target.cpu.arch, builtin.target.os).model.name, said.stdout);
}

/// The fixture's tests' run named by a step of its own, `unit`, beside `test`: shakedown's
/// fuzz and tsan step.
fn unitStep(a: std.mem.Allocator, dir: std.Io.Dir) !void {
    const run_line = "    step.dependOn(&b.addRunArtifact(tests).step);\n";
    try edit(a, dir, "build.zig", run_line, "    const run_tests = b.addRunArtifact(tests);\n    step.dependOn(&run_tests.step);\n    b.step(\"unit\", \"The sample's tests alone\").dependOn(&run_tests.step);\n");
}

test "a step other than the tests step that runs the tests' run runs every test in a hosted job" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "test \"case-1\" {}\ntest \"case-2\" {}\ntest \"case-3\" {}\ntest \"case-4\" {}\ntest \"case-5\" {}\ntest \"case-6\" {}\n" });
    try unitStep(a, tmp.dir);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    _ = env.swapRemove("PREFLIGHT_SHARD");
    // Shakedown's `unit` on e793930: the parts' runs were made only inside the tests step's
    // graph, so `unit` ran part 1 of n, silently.
    const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "unit", "-Dci-lint=false", "-Dci-workers=4", "--summary", "all" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(result) or std.mem.find(u8, result.stderr, "6 pass (6 total)") == null) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "6 pass (6 total)") != null);
}

test "a hosted job's campaign finds the fuzz test of the tests' run its step names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    var text: std.Io.Writer.Allocating = .init(a);
    try text.writer.writeAll("const std = @import(\"std\");\n");
    for (1..6) |i| try text.writer.print("test \"case-{d}\" {{}}\n", .{i});
    try text.writer.writeAll("test \"fuzzes\" {\n    try std.testing.fuzz({}, struct {\n        fn one(_: void, smith: *std.testing.Smith) !void {\n            var bytes: [8]u8 = undefined;\n            smith.bytes(&bytes);\n        }\n    }.one, .{});\n}\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = text.written() });
    try unitStep(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", ".fuzz_step = \"profile-tests\"", ".fuzz_step = \"unit\"");
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    _ = env.swapRemove("PREFLIGHT_SHARD");
    // With workers named, which the campaign's build is given too. On e793930 that build ran the binary in parts, the fuzz test in one of them.
    const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "hardened-fuzz", "-Dci-workers=4" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!try fuzzerRan(result)) return;
    if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "no fuzz tests found") == null);
}

/// How many test binaries named `name` the cache at `path` holds (`o/<digest>/<name>`).
fn testBinaries(a: std.mem.Allocator, path: []const u8, name: []const u8) !usize {
    const io = std.testing.io;
    var dir = std.Io.Dir.cwd().openDir(io, try std.Io.Dir.path.join(a, &.{ path, "o" }), .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(io);
    var count: usize = 0;
    var listed = dir.iterate();
    while (try listed.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        // A cache entry without the binary holds another of the build's outputs.
        dir.access(io, try std.Io.Dir.path.join(a, &.{ entry.name, name }), .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        count += 1;
    }
    return count;
}

test "a compile apart of the fuzz runs builds their tests plain and as Zig's --fuzz rebuilds them, so the campaigns compile no test" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    if (builtin.target.os.tag == .windows or @bitSizeOf(usize) != 64) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A property that fails on nearly every input: the fuzz job's first session ends at once,
    // once it has built. The test's own directory's name in its source makes its binaries new
    // to the fixtures' shared cache, which kept a run's before: counted, a run after one that
    // changed nothing they build found them all there.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try a.print(
        \\// {s}
        \\const std = @import("std");
        \\test "fails on most inputs" {{
        \\    try std.testing.fuzz({{}}, struct {{
        \\        fn one(_: void, smith: *std.testing.Smith) !void {{
        \\            var bytes: [1]u8 = undefined;
        \\            smith.bytes(&bytes);
        \\            if (bytes[0] != 0xaa) return error.SeededBadInput;
        \\        }}
        \\    }}.one, .{{}});
        \\}}
        \\
    , .{&tmp.sub_path}) });
    try unitStep(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", ".fuzz_step = \"profile-tests\"", ".fuzz_step = \"unit\"");
    const binary = if (builtin.target.os.tag == .windows) "test.exe" else "test";
    // hardened-fuzz's campaign, on the build's cache: its compile builds both, and runs nothing.
    const cache = try fixtureCache(a);
    const before = try testBinaries(a, cache, binary);
    const compiled = try buildFixture(a, tmp.dir, &.{ "hardened-fuzz", "-Dci-compile-only=true" });
    if (!command.succeeded(compiled)) std.debug.print("{s}\n", .{compiled.stderr});
    try std.testing.expect(command.succeeded(compiled));
    try std.testing.expect(std.mem.find(u8, compiled.stderr, "FUZZING REPORT") == null);
    const built = try testBinaries(a, cache, binary);
    try std.testing.expect(built >= before + 2);
    const fuzzed = try buildFixture(a, tmp.dir, &.{"hardened-fuzz"});
    // The campaign finds the bad input, as it fuzzed: what matters here is what it compiled.
    if (std.mem.find(u8, fuzzed.stderr, "SeededBadInput") == null) std.debug.print("{s}\n", .{fuzzed.stderr});
    try std.testing.expect(std.mem.find(u8, fuzzed.stderr, "SeededBadInput") != null);
    try std.testing.expectEqual(built, try testBinaries(a, cache, binary));
    // The fuzz job's sessions, on their store's cache.
    var env = try std.testing.environ.createMap(a);
    try env.put("ZIG_LOCAL_CACHE_DIR", cache);
    try env.put("PREFLIGHT_FUZZ_MINUTES", "1");
    const name = std.Io.Dir.path.basename(try tmp.dir.realPathFileAlloc(io, ".", a));
    const store = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), ".zig-cache/preflight-fuzz", name, "cache" });
    const session_compile = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-fuzz", "-Dci-compile-only=true" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(session_compile)) std.debug.print("{s}\n", .{session_compile.stderr});
    try std.testing.expect(command.succeeded(session_compile));
    const made = try testBinaries(a, store, binary);
    try std.testing.expect(made >= 2);
    const job = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{"ci-fuzz"}), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (std.mem.find(u8, job.stderr, "ci-fuzz: 1 finding(s) in session 1; ") == null) std.debug.print("{s}\n", .{job.stderr});
    try std.testing.expect(std.mem.find(u8, job.stderr, "ci-fuzz: 1 finding(s) in session 1; ") != null);
    try std.testing.expectEqual(made, try testBinaries(a, store, binary));
}

test "the fuzz job's sessions run on the store a compile apart carried, packed and unpacked as a hosted run carries it, though no archive holds a cache's scratch directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    if (builtin.target.os.tag == .windows or @bitSizeOf(usize) != 64) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try a.print(
        \\// {s}
        \\const std = @import("std");
        \\test "fails on most inputs" {{
        \\    try std.testing.fuzz({{}}, struct {{
        \\        fn one(_: void, smith: *std.testing.Smith) !void {{
        \\            var bytes: [1]u8 = undefined;
        \\            smith.bytes(&bytes);
        \\            if (bytes[0] != 0xaa) return error.SeededBadInput;
        \\        }}
        \\    }}.one, .{{}});
        \\}}
        \\
    , .{&tmp.sub_path}) });
    try unitStep(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", ".fuzz_step = \"profile-tests\"", ".fuzz_step = \"unit\"");
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    const binary = if (builtin.target.os.tag == .windows) "test.exe" else "test";
    // The caches' root, as a hosted compile and its jobs hold it: the fuzz job's store under it.
    var carried = std.testing.tmpDir(.{});
    defer carried.cleanup();
    const cache_root = try carried.dir.realPathFileAlloc(io, ".", a);
    var env = try std.testing.environ.createMap(a);
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    try env.put("PREFLIGHT_CACHE_ROOT", cache_root);
    try env.put("PREFLIGHT_FUZZ_MINUTES", "1");
    const name = std.Io.Dir.path.basename(try tmp.dir.realPathFileAlloc(io, ".", a));
    const store = try std.Io.Dir.path.join(a, &.{ cache_root, "preflight-fuzz", name, "cache" });
    const compiled = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-fuzz", "-Dci-compile-only=true" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(compiled)) std.debug.print("{s}\n", .{compiled.stderr});
    try std.testing.expect(command.succeeded(compiled));
    const made = try testBinaries(a, store, binary);
    try std.testing.expect(made >= 2);
    // Carried as a hosted run carries it: packed, and unpacked into a root that held nothing.
    var moved = std.testing.tmpDir(.{});
    defer moved.cleanup();
    const archive_dir = try moved.dir.realPathFileAlloc(io, ".", a);
    const archive = try std.Io.Dir.path.join(a, &.{ archive_dir, "compiled-fuzz-1.tar" });
    const packed_root = try seam.build(a, io, .{ .argv = &.{ program, "compiled", "pack", "--root", cache_root, "--out", archive } });
    if (!command.succeeded(packed_root)) std.debug.print("{s}\n", .{packed_root.stderr});
    try std.testing.expect(command.succeeded(packed_root));
    try carried.dir.deleteTree(io, "preflight-fuzz");
    const unpacked = try seam.build(a, io, .{ .argv = &.{ program, "compiled", "unpack", "--from", archive_dir, "--root", cache_root } });
    if (!command.succeeded(unpacked)) std.debug.print("{s}\n", .{unpacked.stderr});
    try std.testing.expect(command.succeeded(unpacked));
    try std.testing.expectEqual(made, try testBinaries(a, store, binary));
    // The job's sessions build there with other options than its compile, so Zig configures again
    // in a cache whose configure script it finds compiled: strand's failed there "configuration
    // failed: FileNotFound". They find the input, and compile no test.
    const job = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{"ci-fuzz"}), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (std.mem.find(u8, job.stderr, "ci-fuzz: 1 finding(s) in session 1; ") == null) std.debug.print("{s}\n", .{job.stderr});
    try std.testing.expect(std.mem.find(u8, job.stderr, "configuration failed") == null);
    try std.testing.expect(std.mem.find(u8, job.stderr, "ci-fuzz: 1 finding(s) in session 1; ") != null);
    try std.testing.expectEqual(made, try testBinaries(a, store, binary));
}

test "the hardened-fuzz compile job and its campaign's job, carried as a hosted run carries them: the compile fuzzes nothing and leaves no report, the campaign compiles no test and leaves its report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    if (builtin.target.os.tag == .windows or @bitSizeOf(usize) != 64) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try a.print(
        \\// {s}
        \\const std = @import("std");
        \\test "fails on most inputs" {{
        \\    try std.testing.fuzz({{}}, struct {{
        \\        fn one(_: void, smith: *std.testing.Smith) !void {{
        \\            var bytes: [1]u8 = undefined;
        \\            smith.bytes(&bytes);
        \\            if (bytes[0] != 0xaa) return error.SeededBadInput;
        \\        }}
        \\    }}.one, .{{}});
        \\}}
        \\
    , .{&tmp.sub_path}) });
    try unitStep(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", ".fuzz_step = \"profile-tests\"", ".fuzz_step = \"unit\"");
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{}" });
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    const binary = if (builtin.target.os.tag == .windows) "test.exe" else "test";
    // The caches' root, as a hosted compile and its jobs hold it.
    var carried = std.testing.tmpDir(.{});
    defer carried.cleanup();
    const cache_root = try carried.dir.realPathFileAlloc(io, ".", a);
    const local = try std.Io.Dir.path.join(a, &.{ cache_root, "local" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    for ([_][]const u8{ "PREFLIGHT_SHARD", "PREFLIGHT_REPLAY", "PREFLIGHT_RECORD", "GITHUB_STEP_SUMMARY", "GITHUB_ENV", "GITHUB_OUTPUT" }) |name| _ = env.swapRemove(name);
    try env.put("STEP", "hardened-fuzz");
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_CACHE_ROOT", cache_root);
    try env.put("ZIG_LOCAL_CACHE_DIR", local);
    // The compile job: the campaign's builds, plain and as Zig's --fuzz rebuilds them, compiled
    // and none of it run. It fuzzes nothing, so it leaves no report (`v`): an upload of one
    // there found no files and failed relic's compile.
    var compile = try env.clone(a);
    try compile.put("BUILD_ARGS", "-Doptimize=safe -Dci-lint=false -Dci-compile-only=true");
    const compiled = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &compile });
    if (!command.succeeded(compiled)) std.debug.print("{s}\n{s}\n", .{ compiled.stdout, compiled.stderr });
    try std.testing.expect(command.succeeded(compiled));
    try std.testing.expect(std.mem.find(u8, compiled.stderr, "SeededBadInput") == null);
    try std.testing.expectError(error.FileNotFound, carried.dir.access(io, "local/v", .{}));
    // Carried as a hosted run carries it: packed, and unpacked into a root that held nothing.
    var moved = std.testing.tmpDir(.{});
    defer moved.cleanup();
    const archive_dir = try moved.dir.realPathFileAlloc(io, ".", a);
    const archive = try std.Io.Dir.path.join(a, &.{ archive_dir, "compiled-fuzz-1.tar" });
    const packed_root = try seam.build(a, io, .{ .argv = &.{ program, "compiled", "pack", "--root", cache_root, "--out", archive } });
    if (!command.succeeded(packed_root)) std.debug.print("{s}\n", .{packed_root.stderr});
    try std.testing.expect(command.succeeded(packed_root));
    try carried.dir.deleteTree(io, "local");
    const unpacked = try seam.build(a, io, .{ .argv = &.{ program, "compiled", "unpack", "--from", archive_dir, "--root", cache_root } });
    if (!command.succeeded(unpacked)) std.debug.print("{s}\n", .{unpacked.stderr});
    try std.testing.expect(command.succeeded(unpacked));
    // Zig's scratch directory, which no archive carries: the setup makes it in each job.
    try carried.dir.createDirPath(io, "local/tmp");
    const carried_binaries = try testBinaries(a, local, binary);
    try std.testing.expect(carried_binaries >= 2);
    // The campaign's job, on the caches it took: it fuzzes, finds the input, compiles no test,
    // and leaves the report its job uploads.
    var campaign_env = try env.clone(a);
    try campaign_env.put("BUILD_ARGS", "-Doptimize=safe -Dci-lint=false");
    const fuzzed = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &campaign_env });
    const said = try std.mem.concat(a, u8, &.{ fuzzed.stdout, fuzzed.stderr });
    if (std.mem.find(u8, said, "SeededBadInput") == null) std.debug.print("{s}\n", .{said});
    try std.testing.expect(std.mem.find(u8, said, "SeededBadInput") != null);
    try std.testing.expectEqual(carried_binaries, try testBinaries(a, local, binary));
    try carried.dir.access(io, "local/v", .{});
}

test "the hardened campaign on the tests fuzzes the package's property tests alone, as the fuzz job does, and runs no other test of the suite, not even one beside a property" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // relic's: its campaign on the tests ran its whole hardened suite
    // first, as Zig's --fuzz runs each test of each binary once before it fuzzes, from 136 s to
    // 816 s, and its deadline came before the first input; and relic's suite is one binary that
    // imports shakedown, its plain tests beside its properties. The hardened run runs the suite.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/property.zig", .data =
        \\const std = @import("std");
        \\const shakedown = @import("shakedown");
        \\fn anyByte(_: void, case: *shakedown.Case) !void {
        \\    _ = shakedown.gen.intRange(case.source, u8, 0, 255);
        \\}
        \\test "fuzz: any byte" {
        \\    try shakedown.check(std.testing.allocator, {}, anyByte, .{ .cases = 100, .seed = 1 });
        \\}
        \\test "a plain test beside the property, which a fuzzing build skips" {
        \\    return error.WholeSuiteRan;
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/plain.zig", .data =
        \\test "a test of the suite, which the hardened run runs and the campaign does not" {
        \\    return error.WholeSuiteRan;
        \\}
        \\
    });
    const run_line = "step.dependOn(&b.addRunArtifact(tests).step);\n";
    try edit(a, tmp.dir, "build.zig", run_line, run_line ++
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/plain.zig"), .target = target, .optimize = optimize }) })).step);
        \\    if (b.lazyDependency("shakedown", .{ .target = target, .optimize = optimize })) |shakedown| {
        \\        const property = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/property.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "shakedown", .module = shakedown.module("shakedown") }} }) });
        \\        step.dependOn(&b.addRunArtifact(property).step);
        \\    }
        \\
    );
    try edit(a, tmp.dir, "build.zig", ".hardened = .{ .fuzz_step = \"profile-tests\"", ".hardened = .{ .fuzz_step = \"test\"");
    const result = try buildFixture(a, tmp.dir, &.{"hardened-fuzz"});
    if (!try fuzzerRan(result)) return;
    if (!command.succeeded(result) or std.mem.find(u8, result.stderr, "WholeSuiteRan") != null) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(std.mem.find(u8, result.stderr, "WholeSuiteRan") == null);
    try std.testing.expect(command.succeeded(result));
}

test "a fuzzing build compiles only the property tests the configure-time scan names, in place of a binary's own filters: a test beside them, a binary of none and a second part alike are never analysed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // relic's: its hardened fuzzing build compiled the whole suite, 391 s and
    // 14 GiB in ReleaseSafe, where its 89 property tests alone took 167 s and 7 GiB, and the
    // hosted compile ran out at 19 minutes. Each test but the property refuses to compile in the
    // instrumented pass (`builtin.fuzz`), so the pass compiles only if none is analysed.
    const refused = "    comptime if (@import(\"builtin\").fuzz) @compileError(\"a test the fuzzing build analysed\");\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "src/property.zig", .data = try std.mem.concat(a, u8, &.{
        \\const std = @import("std");
        \\const shakedown = @import("shakedown");
        \\fn anyByte(_: void, case: *shakedown.Case) !void {
        \\    _ = shakedown.gen.intRange(case.source, u8, 0, 255);
        \\}
        \\test "fuzz: any byte" {
        \\    try shakedown.check(std.testing.allocator, {}, anyByte, .{ .cases = 100, .seed = 1 });
        \\}
        \\test "a plain test beside the property" {
        \\
        ,
        refused,
        \\}
        \\
    }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/plain.zig", .data = try std.mem.concat(a, u8, &.{ "test \"a test of the suite, in a binary of no property\" {\n", refused, "}\n" }) });
    const run_line = "step.dependOn(&b.addRunArtifact(tests).step);\n";
    try edit(a, tmp.dir, "build.zig", run_line, run_line ++
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/plain.zig"), .target = target, .optimize = optimize }) })).step);
        \\    if (b.lazyDependency("shakedown", .{ .target = target, .optimize = optimize })) |shakedown| {
        \\        // relic's parts: its suite split between binaries by its own filters, each module
        \\        // made anew, the property in one part and the plain test in the other, unless the
        \\        // command line names tests.
        \\        const asked = b.option([]const []const u8, "test-filter", "Select tests by name") orelse &.{};
        \\        const parts: []const []const []const u8 = if (asked.len != 0) &.{asked} else &.{ &.{"fuzz: any byte"}, &.{"a plain test beside"} };
        \\        for (parts, 1..) |filters, part| {
        \\            const property = b.addTest(.{ .name = b.fmt("property-{d}", .{part}), .filters = filters, .root_module = b.createModule(.{ .root_source_file = b.path("src/property.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "shakedown", .module = shakedown.module("shakedown") }} }) });
        \\            step.dependOn(&b.addRunArtifact(property).step);
        \\        }
        \\    }
        \\
    );
    try edit(a, tmp.dir, "build.zig", ".hardened = .{ .fuzz_step = \"profile-tests\"", ".hardened = .{ .fuzz_step = \"test\"");
    // The fuzz job's compile: both passes, plain and instrumented, running nothing.
    const result = try buildFixture(a, tmp.dir, &.{ "hardened-fuzz", "-Dci-compile-only=true" });
    if (!try fuzzerRan(result)) return;
    if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(std.mem.find(u8, result.stderr, "a test the fuzzing build analysed") == null);
    try std.testing.expect(command.succeeded(result));
    // The scan's names replaced each part's filters, so the two parts were alike and the first
    // alone was built: the passes' summaries name it and never the second.
    if (std.mem.find(u8, result.stderr, "compile test property-1") == null or std.mem.find(u8, result.stderr, "property-2") != null) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(std.mem.find(u8, result.stderr, "compile test property-1") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "property-2") == null);

    // cloak's: the fuzzed step runs a binary of its own alike to the tests' (its filter "fuzz"),
    // and the session runs that step alone, so that binary is the one kept.
    const parts_line = "        for (parts, 1..) |filters, part| {\n";
    try edit(a, tmp.dir, "build.zig", parts_line,
        \\        const parser = b.addTest(.{ .name = "parser-fuzz", .filters = &.{"fuzz"}, .root_module = b.createModule(.{ .root_source_file = b.path("src/property.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "shakedown", .module = shakedown.module("shakedown") }} }) });
        \\        b.step("parser-fuzz", "Fuzz the parser").dependOn(&b.addRunArtifact(parser).step);
        \\
    ++ parts_line);
    try edit(a, tmp.dir, "build.zig", ".hardened = .{ .fuzz_step = \"test\"", ".hardened = .{ .fuzz_step = \"parser-fuzz\"");
    const own = try buildFixture(a, tmp.dir, &.{ "hardened-fuzz", "-Dci-compile-only=true" });
    const kept = command.succeeded(own) and std.mem.find(u8, own.stderr, "compile test parser-fuzz") != null and std.mem.find(u8, own.stderr, "a test the fuzzing build analysed") == null;
    if (!kept) std.debug.print("{s}\n", .{own.stderr});
    try std.testing.expect(kept);

    // A filter the command line gives narrows the session: a property it does not name, which
    // refuses to compile there, is never analysed, though the scan names it.
    try edit(a, tmp.dir, "build.zig", ".hardened = .{ .fuzz_step = \"parser-fuzz\"", ".hardened = .{ .fuzz_step = \"test\"");
    const property = try seam.packageFile(io, tmp.dir, "src/property.zig", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/property.zig", .data = try std.mem.concat(a, u8, &.{
        property,
        \\test "fuzz: a property the filter leaves out" {
        \\    comptime if (@import("builtin").fuzz) @compileError("a property the filter leaves out");
        \\    try shakedown.check(std.testing.allocator, {}, anyByte, .{ .cases = 100, .seed = 1 });
        \\}
        \\
    }) });
    const narrowed = try buildFixture(a, tmp.dir, &.{ "hardened-fuzz", "-Dci-compile-only=true", "-Dtest-filter=fuzz: any byte" });
    const named = command.succeeded(narrowed) and std.mem.find(u8, narrowed.stderr, "a property the filter leaves out") == null;
    if (!named) std.debug.print("{s}\n", .{narrowed.stderr});
    try std.testing.expect(named);
}

test "a fuzzing build refuses a test binary its fuzzed step runs more than once, by name, before Zig's fuzzer races on it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // packages' plain-Zig case (fuzz-race, Zig 0.17.0): one test binary run twice under the
    // fuzzed step. Fuzz.init rebuilds each run's binary at once: two runs passed silently, the
    // fuzzer aborted ("failed to create file 'tmp/libfuzzer.log'"), and three ended in "reached
    // unreachable code", as conduit's campaign did.
    const run_line = "profile_step.dependOn(&b.addRunArtifact(profile).step);\n";
    try edit(a, tmp.dir, "build.zig", run_line, run_line ++ "    " ++ run_line);
    const result = try buildFixture(a, tmp.dir, &.{"hardened-fuzz"});
    if (!try fuzzerRan(result)) return;
    const named = "fuzzing: the test binary test has 2 runs under profile-tests";
    if (command.succeeded(result) or std.mem.find(u8, result.stderr, named) == null) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, named) != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "reached unreachable code") == null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "libfuzzer.log") == null);
}

test "a dispatched test that crashes its worker fails alone, with what it wrote, and every other test runs once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ "test \"case-0\" { @panic(\"case-0 crashes\"); }\n", try markedTests(a, "case", 1, 7) }) });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    _ = env.swapRemove("PREFLIGHT_SHARD");
    try env.put("PREFLIGHT_TEST_SEED", "1");
    const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=4" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "case-0 crashes") != null);
    if ((std.Thread.getCpuCount() catch 1) > 1) {
        const said = std.mem.find(u8, result.stderr, "preflight: the worker running ") orelse return error.WorkerUnnamed;
        try std.testing.expect(std.mem.find(u8, result.stderr[said..], "case-0 ended (") != null);
    }
    const names = try ranOrder(a, result.stderr);
    std.mem.sort([]const u8, names, {}, lessThan);
    try std.testing.expectEqual(@as(usize, 7), names.len);
    for (names, 1..) |name, i| try std.testing.expectEqualStrings(try a.print("case-{d}", .{i}), name);
}

test "a failed test that prints memory's bytes is named with their count, its text whole, in one process and in a worker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A comparison with what was no longer text, as one with freed memory printed 80 MB of it.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\test "compares memory" { try std.testing.expectEqualStrings("expected text", &@as([9000]u8, @splat(0))); }
        \\test "passes" {}
        \\
    });
    for ([_][]const []const u8{ &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=1" }, &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=4" } }) |args| {
        const result = try buildFixture(a, tmp.dir, args);
        try std.testing.expect(!command.succeeded(result));
        for ([_][]const u8{ "compares memory", "expected text", " bytes that are no text]" }) |said| {
            if (std.mem.find(u8, result.stderr, said) != null) continue;
            std.log.err("the run did not say `{s}`: {d} bytes, {d} of them zero", .{ said, result.stderr.len, std.mem.countScalar(u8, result.stderr, 0) });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqual(@as(usize, 0), std.mem.countScalar(u8, result.stderr, 0));
    }
}

test "each failed test is reported with all it wrote and no other's words, in one process and from workers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Each writes more than one read of a pipe takes, and answers at once after it.
    const failing = 12;
    var text: std.Io.Writer.Allocating = .init(a);
    for (0..failing) |i| try text.writer.print(
        \\test "fails-{d}" {{
        \\    const std = @import("std");
        \\    for (0..2000) |line| std.debug.print("fails-{d} says line {{d}} of what it has to say\n", .{{line}});
        \\    std.debug.print("fails-{d} said all\n", .{{}});
        \\    return error.Meant;
        \\}}
        \\test "passes-{d}" {{
        \\    @import("std").debug.print("passes-{d} speaks\n", .{{}});
        \\}}
        \\
    , .{ i, i, i, i, i });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = text.written() });
    for ([_]bool{ false, true }) |workers| {
        const args: []const []const u8 = if (workers) &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=4" } else &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=1" };
        const result = try buildFixture(a, tmp.dir, args);
        try std.testing.expect(!command.succeeded(result));
        for (0..failing) |i| {
            const opening = try a.print("error: 'sample.test.fails-{d}' failed", .{i});
            const from = std.mem.find(u8, result.stderr, opening) orelse return error.FailureUnreported;
            const after = result.stderr[from + opening.len ..];
            const said = after[0 .. std.mem.find(u8, after, "\nerror: ") orelse after.len];
            const own = try a.print("fails-{d} says line", .{i});
            errdefer std.debug.print("workers {}: fails-{d} is reported with {d} of its lines and {d} of any, in {d} bytes\n", .{ workers, i, std.mem.count(u8, said, own), std.mem.count(u8, said, " says line "), said.len });
            try std.testing.expectEqual(@as(usize, 2000), std.mem.count(u8, said, own));
            try std.testing.expectEqual(@as(usize, 2000), std.mem.count(u8, said, " says line "));
            try std.testing.expect(std.mem.find(u8, said, try a.print("fails-{d} said all", .{i})) != null);
            // In one process a test's words go to the build as it writes them, a passing one's too.
            if (workers) try std.testing.expect(std.mem.find(u8, said, " speaks") == null);
        }
        for (0..failing) |i| try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.stderr, try a.print("passes-{d} speaks", .{i})));
    }
}

test "a task that logs with its cancel pending has its line written and its cancel kept, and its test passes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\fn logsLate(io: std.Io, never: *std.Io.Event) error{ Canceled, NotCanceled }!void {
        \\    if (never.wait(io)) |_| return error.NotCanceled else |_| {}
        \\    io.recancel();
        \\    std.log.warn("said with a cancel pending", .{});
        \\    try io.checkCancel();
        \\}
        \\test "logs late" {
        \\    const io = std.testing.io;
        \\    var never: std.Io.Event = .unset;
        \\    var task = io.concurrent(logsLate, .{ io, &never }) catch return error.SkipZigTest;
        \\    try std.testing.expectError(error.Canceled, task.cancel(io));
        \\}
        \\
    });
    const result = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    errdefer std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "said with a cancel pending") != null);
}

test "a run records no stack trace per allocation, still fails a leak, and runs the leaking test again to show where it allocated; one of named tests at the desk records them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\fn allocatesAndForgets() !void {
        \\    _ = try std.testing.allocator.alloc(u8, 3);
        \\}
        \\test "leaks" { try allocatesAndForgets(); }
        \\test "frees" {
        \\    const block = try std.testing.allocator.alloc(u8, 3);
        \\    std.testing.allocator.free(block);
        \\}
        \\
    });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    _ = env.swapRemove("PREFLIGHT_SHARD");
    // At the desk, where only the tests a filter names are traced as they run, then in a hosted
    // job, whose deadline is far off.
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n", "    const tests = b.addTest(.{ .root_module = module, .filters = b.option([]const []const u8, \"test-filter\", \"Select tests by name\") orelse &.{} });\n");
    const runs = [_]struct { hosted: bool, args: []const []const u8, rerun: bool }{
        .{ .hosted = false, .args = &.{ "ci-test", "-Dci-lint=false" }, .rerun = true },
        .{ .hosted = false, .args = &.{ "ci-test", "-Dci-lint=false", "-Dtest-filter=leaks" }, .rerun = false },
        .{ .hosted = true, .args = &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=4" }, .rerun = true },
    };
    for (runs) |case| {
        if (case.hosted) try env.put("PREFLIGHT_DEADLINE", "4102444800") else _ = env.swapRemove("PREFLIGHT_DEADLINE");
        const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, case.args), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
        errdefer std.debug.print("{s}\n", .{result.stderr});
        try std.testing.expect(!command.succeeded(result));
        try std.testing.expectEqual(case.rerun, std.mem.find(u8, result.stderr, "leaks leaked; running it again to show where each block was allocated") != null);
        // One trace names the function that allocated: the second run's where the first recorded none.
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.stderr, "in allocatesAndForgets"));
        try std.testing.expectEqual(case.rerun, std.mem.find(u8, result.stderr, "(empty stack trace)") != null);
        try std.testing.expect(std.mem.find(u8, result.stderr, "frees leaked") == null);
    }
}

test "-Dci-unpassed runs what failed, crashed or was cut off in whichever run it last was, and nothing that has passed since, in one process and from workers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n", "    const tests = b.addTest(.{ .root_module = module, .filters = b.option([]const []const u8, \"test-filter\", \"Select tests by name\") orelse &.{} });\n");
    const runs: Unpassed = .{ .a = a, .dir = .of(tmp.dir), .ran = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "ran" }) };
    const leaves = "_ = try std.process.spawn(std.testing.io, .{ .argv = &.{ \"/bin/sh\", \"-c\", \"sleep 20\" }, .stdin = .ignore, .stdout = .ignore });";
    const cases = [_]Unpassed.Case{
        // Every test passes in a whole run, one skipping itself.
        .{ .ran = "one skips three two" },
        // Its code changes, and it fails under a filter: a run of what has not passed is red by it.
        .{ .one = "return error.Broken;", .args = &.{"-Dtest-filter=one"}, .ran = "one", .red = true },
        .{ .one = "return error.Broken;", .args = &.{"-Dci-unpassed"}, .ran = "one", .red = true },
        // It crashes there in place of failing.
        .{ .ran = "one skips three two" },
        .{ .one = "@panic(\"crashes\");", .args = &.{"-Dtest-filter=one"}, .ran = "one", .red = true },
        .{ .one = "@panic(\"crashes\");", .args = &.{"-Dci-unpassed"}, .ran = "one", .red = true },
        // Mended, it runs once more, and then nothing is left; a whole run runs every test.
        .{ .args = &.{"-Dci-unpassed"}, .ran = "one", .said = "preflight: 1 of 4 tests ran, the others having passed since the last whole run" },
        .{ .args = &.{"-Dci-unpassed"}, .ran = "", .said = "preflight: every test passed since the last whole run, so none ran" },
        .{ .two = "// Changed.", .ran = "one skips three two" },
        // Tests that all passed in a run that was red as it ended, by a process one of them left
        // holding their output: which is no test's to say, so every one runs again.
        .{ .one = leaves, .ran = "one skips three two", .red = true, .shell = true },
        .{ .args = &.{"-Dci-unpassed"}, .ran = "one skips three two", .shell = true },
    };
    for ([_][]const []const u8{ &.{"-Dci-workers=1"}, &.{"-Dci-workers=4"} }) |how| for (cases) |case| {
        if (case.shell and builtin.target.os.tag == .windows) continue;
        const result = try runs.build(how, case);
        errdefer std.debug.print("one: {s}; {s} {s}: {s}\n", .{ case.one, how[0], if (case.args.len == 0) "" else case.args[0], result.stderr });
        try std.testing.expectEqual(case.red, !command.succeeded(result));
        try std.testing.expectEqualStrings(case.ran, try runs.named());
        try std.testing.expect(std.mem.find(u8, result.stderr, case.said) != null);
        if (case.said.len == 0) try std.testing.expect(std.mem.find(u8, result.stderr, "since the last whole run") == null);
    };
}

/// The runs of the test above: a package of four tests, each naming itself in `ran` as it runs.
const Unpassed = struct {
    a: std.mem.Allocator,
    /// The package's directory, the test's own.
    dir: aegis.own.Unowned(std.Io.Dir),
    ran: []const u8,

    const Case = struct {
        args: []const []const u8 = &.{},
        one: []const u8 = "",
        two: []const u8 = "",
        /// The tests that run, by name in order.
        ran: []const u8,
        red: bool = false,
        said: []const u8 = "",
        /// Whether a test of it runs `/bin/sh`, or it follows one that did.
        shell: bool = false,
    };

    /// Runs the package's tests as `case` has them, with `how` and its arguments.
    fn build(runs: Unpassed, how: []const []const u8, case: Case) !seam.Ran {
        const io = std.testing.io;
        const dir = runs.dir.get();
        try dir.createDirPath(io, "ran");
        for ([_][]const u8{ "one", "two", "three", "skips" }) |name| dir.deleteFile(io, try runs.a.print("ran/{s}", .{name})) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        var text: std.Io.Writer.Allocating = .init(runs.a);
        try text.writer.print("const std = @import(\"std\");\nfn record(comptime name: []const u8) !void {{\n    try std.Io.Dir.cwd().writeFile(std.testing.io, .{{ .sub_path = \"{f}/\" ++ name, .data = \"\" }});\n}}\n", .{std.zig.fmtString(runs.ran)});
        for ([_][2][]const u8{ .{ "one", case.one }, .{ "two", case.two }, .{ "three", "" }, .{ "skips", "return error.SkipZigTest;" } }) |each| try text.writer.print("test \"{s}\" {{\n    try record(\"{s}\");\n    {s}\n}}\n", .{ each[0], each[0], each[1] });
        try dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = text.written() });
        return buildFixture(runs.a, dir, try std.mem.concat(runs.a, []const u8, &.{ &.{ "ci-test", "-Dci-lint=false", "-Dci-bench-smoke=false" }, how, case.args }));
    }

    /// The tests the last run ran, in the order of their names.
    fn named(runs: Unpassed) ![]const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "one", "skips", "three", "two" }) |name| if (runs.dir.get().access(std.testing.io, try runs.a.print("ran/{s}", .{name}), .{})) |_| try names.append(runs.a, name) else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        return std.mem.join(runs.a, " ", names.items);
    }
};

test "-Dci-repeat runs each test as often as it says or as its time holds, and ends at the first failure, naming the run and its seed, in one process and from workers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const counted = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "counted" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    _ = env.swapRemove("PREFLIGHT_SHARD");
    // Each run of the first test adds its seed to `counted`; it fails, or not, on its seventh.
    const sample =
        \\const std = @import("std");
        \\var runs: usize = 0;
        \\test "counted" {{
        \\    runs += 1;
        \\    const file = try std.Io.Dir.cwd().createFile(std.testing.io, "{f}", .{{ .read = true, .truncate = false }});
        \\    defer file.close(std.testing.io);
        \\    var buffer: [16]u8 = undefined;
        \\    try file.writePositionalAll(std.testing.io, try std.mem.print(&buffer, "{{d}}\n", .{{std.testing.random_seed}}), try file.length(std.testing.io));
        \\    if ({s} and runs == 7) return error.Seventh;
        \\}}
        \\
    ;
    for ([_][]const []const u8{ &.{"-Dci-workers=1"}, &.{"-Dci-workers=4"} }) |how| {
        for ([_]struct { repeat: []const u8, fails: bool = false, ran: ?usize = null }{
            .{ .repeat = "-Dci-repeat=20", .ran = 20 },
            .{ .repeat = "-Dci-repeat=20", .fails = true, .ran = 7 },
            .{ .repeat = "-Dci-repeat=2s" },
        }) |case| {
            try tmp.dir.writeFile(io, .{ .sub_path = "counted", .data = "" });
            try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ try a.print(sample, .{ std.zig.fmtString(counted), if (case.fails) "true" else "false" }), try markedTests(a, "quick", 0, 3) }) });
            try env.put("PREFLIGHT_TEST_SEED", "100");
            const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, try std.mem.concat(a, []const u8, &.{ &.{ "ci-test", "-Dci-lint=false", "-Dci-bench-smoke=false", case.repeat }, how })), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
            errdefer std.debug.print("{s}: {s}\n", .{ case.repeat, result.stderr });
            try std.testing.expectEqual(case.fails, !command.succeeded(result));
            // Each run on the seed after the last one's, from the order's own.
            var seeds = std.mem.tokenizeScalar(u8, try tmp.dir.readFileAlloc(io, "counted", a, .unlimited), '\n');
            var ran: usize = 0;
            while (seeds.next()) |seed| : (ran += 1) try std.testing.expectEqual(100 + ran, try std.fmt.parseUnsigned(usize, seed, 10));
            if (case.ran) |wanted| try std.testing.expectEqual(wanted, ran) else try std.testing.expect(ran > 20);
            try std.testing.expectEqual(case.fails, std.mem.find(u8, result.stderr, "preflight: sample.test.counted failed in run 7 of it; PREFLIGHT_TEST_SEED=106 gives its first run the same seed\n") != null);
        }
    }
    // What is no number of runs or of seconds is refused by name.
    const refused = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false", "-Dci-repeat=often" });
    try std.testing.expect(!command.succeeded(refused));
    try std.testing.expect(std.mem.find(u8, refused.stderr, "-Dci-repeat=often: a number of runs from 2, as 100, or of seconds, as 30s") != null);
}

test "-Dci-results writes what each test did as JUnit's XML and as JSON, a crash's with what it wrote, whatever the run gives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\test "passes" {}
        \\test "skips" { return error.SkipZigTest; }
        \\test "fails" { try std.testing.expectEqualStrings("<wanted>", "found"); }
        \\test "crashes" { @panic("its own words"); }
        \\
    });
    for ([_][]const []const u8{ &.{"-Dci-workers=1"}, &.{"-Dci-workers=4"} }) |how| {
        try std.testing.expect(!command.succeeded(try buildFixture(a, tmp.dir, try std.mem.concat(a, []const u8, &.{ &.{ "ci-test", "-Dci-lint=false", "-Dci-bench-smoke=false", "-Dci-results=results" }, how }))));
        var written = try tmp.dir.openDir(io, "results", .{ .iterate = true });
        defer written.close(io);
        var files: usize = 0;
        var listing = written.iterate();
        while (try listing.next(io)) |entry| : (files += 1) {
            const text = try written.readFileAlloc(io, entry.name, a, .unlimited);
            errdefer std.debug.print("{s}: {s}\n", .{ entry.name, text });
            if (std.mem.endsWith(u8, entry.name, ".json")) {
                const Case = struct { test_name: []const u8, outcome: []const u8, output: []const u8 };
                const suite = try std.json.parseFromSliceLeaky(struct { cases: []const Case }, a, text, .{ .ignore_unknown_fields = true });
                try std.testing.expectEqual(4, suite.cases.len);
                for ([_][3][]const u8{ .{ "passes", "passed", "" }, .{ "skips", "skipped", "" }, .{ "fails", "failed", "found" }, .{ "crashes", "failed", "its own words" } }) |wanted| {
                    const case = for (suite.cases) |each| {
                        if (std.mem.endsWith(u8, each.test_name, wanted[0])) break each;
                    } else return error.TestNotTold;
                    try std.testing.expectEqualStrings(wanted[1], case.outcome);
                    try std.testing.expect(std.mem.find(u8, case.output, wanted[2]) != null);
                }
                continue;
            }
            try std.testing.expect(std.mem.endsWith(u8, entry.name, ".xml"));
            for ([_][]const u8{ "<testsuites tests=\"4\" failures=\"2\" skipped=\"1\" ", "classname=\"sample\" name=\"passes\"", "&lt;wanted&gt;", "its own words" }) |held| try std.testing.expect(std.mem.find(u8, text, held) != null);
        }
        try std.testing.expectEqual(2, files);
    }
}

test "a crash fails its test alone, and the process the build starts again runs the tests after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ "test \"case-0\" { @panic(\"case-0 crashes\"); }\n", try markedTests(a, "case", 1, 7) }) });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    _ = env.swapRemove("PREFLIGHT_SHARD");
    // An order that runs the crash after other tests, which the process the
    // build starts again after it must not run twice or drop.
    try env.put("PREFLIGHT_TEST_SEED", "1");
    const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=1" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "case-0 crashes") != null);
    const names = try ranOrder(a, result.stderr);
    std.mem.sort([]const u8, names, {}, lessThan);
    try std.testing.expectEqual(@as(usize, 7), names.len);
    for (names, 1..) |name, i| try std.testing.expectEqualStrings(try a.print("case-{d}", .{i}), name);
}

test "a test's environment holds none of preflight's controls, so a build it starts runs all of its own tests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // libc's environment is what conduit hands a child given none of its own.
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n", "    module.link_libc = true;\n    const tests = b.addTest(.{ .root_module = module });\n");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\// A library's constructor sets a variable before `main`, whose list does not hold it.
        \\extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        \\fn early() callconv(.c) void {
        \\    _ = setenv("SET_BEFORE_MAIN", "1", 1);
        \\}
        \\const constructor: *const fn () callconv(.c) void linksection(if (builtin.os.tag == .macos) "__DATA,__mod_init_func" else ".init_array") = &early;
        \\comptime {
        \\    if (builtin.os.tag != .windows) _ = &constructor;
        \\}
        \\test "sees no shard" {
        \\    var env = try std.testing.environ.createMap(std.testing.allocator);
        \\    defer env.deinit();
        \\    if (env.get("PREFLIGHT_SHARD") != null) return error.ShardInherited;
        \\    if (std.c.getenv("PREFLIGHT_SHARD") != null) return error.ShardInheritedByLibc;
        \\    if (std.c.getenv("PREFLIGHT_ANY_CONTROL") != null) return error.ControlInheritedByLibc;
        \\    if (std.c.getenv("PATH") == null) return error.PathLost;
        \\    if (builtin.os.tag != .windows and (std.c.getenv("SET_BEFORE_MAIN") == null or env.get("SET_BEFORE_MAIN") == null)) return error.SetBeforeMainLost;
        \\}
        \\
    });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("PREFLIGHT_SHARD", "1/1");
    // Every control, not the shard alone: Windows' C runtime kept them all.
    try env.put("PREFLIGHT_ANY_CONTROL", "1");
    const result = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
}

test "the watchdog fails a stalled test by name and phase" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const script = try tmp.dir.readFileAlloc(io, "build.zig", a, .limited(1024 * 1024));
    const bounded = try std.mem.replaceOwned(u8, a, script, ".tests = step", ".tests = step, .test_timeout = .{ .bound = .{ .limit = .fromMilliseconds(300), .reason = \"the watchdog under test\" } }");
    try std.testing.expect(!std.mem.eql(u8, script, bounded));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = bounded });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "const std = @import(\"std\");\ntest \"stalls\" {\n    try std.Io.sleep(std.testing.io, .fromSeconds(30), .awake);\n}\n" });
    const stalled = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    if (std.mem.find(u8, stalled.stderr, "stalls made no progress for 300ms: its processes used under 50ms of CPU time in it; phase body") == null) std.debug.print("{s}", .{stalled.stderr});
    try std.testing.expect(!command.succeeded(stalled));
    try std.testing.expect(std.mem.find(u8, stalled.stderr, "preflight: watchdog: ") != null);
    try std.testing.expect(std.mem.find(u8, stalled.stderr, "stalls made no progress for 300ms: its processes used under 50ms of CPU time in it; phase body") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "test \"quick\" {}\n" });
    const quick = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    if (!command.succeeded(quick)) std.debug.print("{s}\n", .{quick.stderr});
    try std.testing.expect(command.succeeded(quick));
}

test "a test run another run of the tests waits for takes preflight's runner, on each of a job's shards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The sample's tests after another binary's, and a program after both: the step holds the
    // program's run alone.
    try edit(a, tmp.dir, "build.zig", "    step.dependOn(&b.addRunArtifact(tests).step);\n",
        \\    const first = b.addRunArtifact(b.addTest(.{ .name = "first-tests", .root_module = b.createModule(.{ .root_source_file = b.path("src/first.zig"), .target = target, .optimize = optimize }) }));
        \\    const second = b.addRunArtifact(tests);
        \\    second.step.dependOn(&first.step);
        \\    const last = b.addRunArtifact(b.addExecutable(.{ .name = "last", .root_module = b.createModule(.{ .root_source_file = b.path("src/last.zig"), .target = target }) }));
        \\    last.step.dependOn(&second.step);
        \\    step.dependOn(&last.step);
        \\
    );
    try edit(a, tmp.dir, "build.zig", ".tests = step,", ".tests = step, .test_timeout = .{ .bound = .{ .limit = .fromMilliseconds(300), .reason = \"the watchdog under test\" } },");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/last.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/first.zig", .data = try markedTests(a, "first", 0, 6) });
    // Between a job's two shards each of its tests runs once, whichever shard the program is on.
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    var ran: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "1/2", "2/2" }) |shard| {
        try env.put("PREFLIGHT_SHARD", shard);
        const args: []const []const u8 = &.{ "ci-test", "-Dci-lint=false", try a.print("-Dci-shard={s}", .{shard}) };
        const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, args), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
        if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
        try std.testing.expect(command.succeeded(result));
        for (try ranOrder(a, result.stderr)) |name| if (std.mem.startsWith(u8, name, "first-")) try ran.append(a, name);
    }
    std.mem.sort([]const u8, ran.items, {}, lessThan);
    try std.testing.expectEqualStrings("first-0,first-1,first-2,first-3,first-4,first-5", try std.mem.join(a, ",", ran.items));
    // And the watchdog ends one of its tests that stalls.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/first.zig", .data = "const std = @import(\"std\");\ntest \"waited for\" {\n    try std.Io.sleep(std.testing.io, .fromSeconds(30), .awake);\n}\n" });
    const stalled = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    if (std.mem.find(u8, stalled.stderr, "waited for made no progress for 300ms") == null) std.debug.print("{s}", .{stalled.stderr});
    try std.testing.expect(!command.succeeded(stalled));
    try std.testing.expect(std.mem.find(u8, stalled.stderr, "waited for made no progress for 300ms") != null);
}

test "the watchdog names a stalled test that holds the stderr lock, as a hung crash handler does, and ends its process though an exit would hang" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n", "    module.link_libc = true;\n    const tests = b.addTest(.{ .root_module = module });\n");
    try edit(a, tmp.dir, "build.zig", ".tests = step", ".tests = step, .test_timeout = .{ .bound = .{ .limit = .fromMilliseconds(300), .reason = \"the watchdog under test\" } }");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\// What an exit runs waits for good, as libc's own does for a stream's lock a stalled test
        \\// holds: the watchdog ends the process without it.
        \\extern "c" fn atexit(handler: *const fn () callconv(.c) void) c_int;
        \\fn never() callconv(.c) void {
        \\    while (true) std.Io.sleep(std.testing.io, .fromSeconds(60), .awake) catch {};
        \\}
        \\test "stalls holding stderr" {
        \\    if (atexit(&never) != 0) return error.HandlerUnset;
        \\    var buffer: [64]u8 = undefined;
        \\    _ = std.debug.lockStderr(&buffer);
        \\    // Past every bound: a process its exit left standing is not to end by the test's own return.
        \\    try std.Io.sleep(std.testing.io, .fromSeconds(3600), .awake);
        \\}
        \\
    });
    const stalled = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    if (std.mem.find(u8, stalled.stderr, "stalls holding stderr made no progress for 300ms: its processes used under 50ms of CPU time in it; phase body") == null) std.debug.print("{s}", .{stalled.stderr});
    try std.testing.expect(!command.succeeded(stalled));
    try std.testing.expect(std.mem.find(u8, stalled.stderr, "stalls holding stderr made no progress for 300ms: its processes used under 50ms of CPU time in it; phase body") != null);
}

test "the watchdog names a stalled test that has put a file at its process's stderr" {
    // A test may hold descriptor 2 itself, as conduit's do to hand a child this process's own
    // descriptors crossed. The watchdog's line goes to the runner's own copy of stderr, taken
    // when it started: written to descriptor 2 it went into the test's file, and the run showed a
    // bare exit 1 (conduit's fuzz job). Windows lends no standard handle so.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", ".tests = step", ".tests = step, .test_timeout = .{ .bound = .{ .limit = .fromMilliseconds(300), .reason = \"the watchdog under test\" } }");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\test "stalls with a file at stderr" {
        \\    const held = try std.Io.Dir.cwd().createFile(std.testing.io, "held-stderr", .{});
        \\    try std.Io.Threaded.dup2(held.handle, std.posix.STDERR_FILENO);
        \\    std.log.err("a line the runner reports while the test holds stderr", .{});
        \\    try std.Io.sleep(std.testing.io, .fromSeconds(30), .awake);
        \\}
        \\
    });
    const stalled = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    const named = "stalls with a file at stderr made no progress for 300ms: its processes used under 50ms of CPU time in it; phase body";
    if (std.mem.find(u8, stalled.stderr, named) == null) std.debug.print("{s}", .{stalled.stderr});
    try std.testing.expect(!command.succeeded(stalled));
    try std.testing.expect(std.mem.find(u8, stalled.stderr, named) != null);
    // The runner's report of the test's log reaches the build too, not the test's file.
    try std.testing.expect(std.mem.find(u8, stalled.stderr, "a line the runner reports while the test holds stderr") != null);
}

test "a test's process holds the same descriptors while the watchdog reads its tree, and a child it starts holds none of the runner's" {
    // A test may count its process's descriptors to show it leaks none, as airlock's do. The
    // watchdog reads the tree's CPU time every eighth of the bound; on Linux that reading opens
    // /proc and each process's stat, and made in the tests' process it moved their count: airlock
    // 0.8.0's release run, "expected 15, found 13". Windows has no descriptors
    // to count so. What the runner holds of its supervisor is closed on exec: a child a test starts
    // holds none of it, as conduit's spawn tests and any test of a child's descriptors take it.
    // The bound is 1 s and the counting 5 s, so the watchdog reads forty times, every 125 ms: a
    // test's tree is stalled under a tenth of its bound in CPU time (`watchdog.testFloor`), 100 ms
    // here, and at a floor of 50 ms a 300 ms bound asked the counting loop for a sixth of a core in every 300 ms, which a Mac at a
    // load average of 11 once did not give it, the test then ended as stalled. The loop counts
    // half the time, 5 ms on and 5 ms asleep: about 2.5 s of CPU time, half the 5 s a test of a
    // 1 s bound may use before the watchdog ends it as spinning, and 500 ms in each second, five
    // times the floor. Counting the whole 5 s used all 5 s of it, and a musl Debug run whose
    // reading came after that ended it so ("used 5s of CPU time").
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", ".tests = step", ".tests = step, .test_timeout = .{ .bound = .{ .limit = .fromSeconds(1), .reason = \"the watchdog under test\" } }");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\fn open() usize {
        \\    var n: usize = 0;
        \\    for (0..1024) |fd| {
        \\        if (std.posix.errno(std.posix.system.fcntl(@intCast(fd), std.posix.F.GETFD, @as(usize, 0))) == .SUCCESS) n += 1;
        \\    }
        \\    return n;
        \\}
        \\test "counts its descriptors while the watchdog reads forty times" {
        \\    const before = open();
        \\    const started: std.Io.Clock.Timestamp = .now(std.testing.io, .awake);
        \\    while (started.untilNow(std.testing.io).raw.nanoseconds < 5000 * std.time.ns_per_ms) {
        \\        const slice: std.Io.Clock.Timestamp = .now(std.testing.io, .awake);
        \\        while (slice.untilNow(std.testing.io).raw.nanoseconds < 5 * std.time.ns_per_ms) {
        \\            try std.testing.expectEqual(before, open());
        \\        }
        \\        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
        \\    }
        \\}
        \\test "starts a child that holds none of what the runner holds of its supervisor" {
        \\    // The child reads the descriptors its parent was handed (`--preflight-supervised=`) and
        \\    // names each it holds itself; a process no supervisor started says so.
        \\    const script = "s=$(ps -ww -o command= -p $PPID); case $s in *--preflight-supervised=*) ;; *) echo unsupervised; exit 0;; esac; " ++
        \\        "s=${s##*--preflight-supervised=}; s=${s%% *}; for fd in $(echo $s | tr , ' '); do [ -e /dev/fd/$fd ] && echo $fd; done; exit 0";
        \\    const gpa = std.testing.allocator;
        \\    const held = try std.process.run(gpa, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", script } });
        \\    defer gpa.free(held.stdout);
        \\    defer gpa.free(held.stderr);
        \\    try std.testing.expectEqualStrings("", held.stdout);
        \\}
        \\
    });
    const counted = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    if (!command.succeeded(counted)) std.debug.print("{s}", .{counted.stderr});
    try std.testing.expect(command.succeeded(counted));
}

test "the watchdog names the Io teardown of a test that leaves a task running" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", ".tests = step", ".tests = step, .test_timeout = .{ .bound = .{ .limit = .fromMilliseconds(300), .reason = \"the watchdog under test\" } }");
    // The task outlives the test body and ignores cancelation, so the backend's
    // teardown, which waits for it, is what stalls.
    const leaving =
        \\const std = @import("std");
        \\var group: std.Io.Group = .init;
        \\fn linger() void {
        \\    while (true) std.Io.sleep(std.testing.io, .fromSeconds(1), .awake) catch |err| switch (err) {
        \\        error.Canceled => {},
        \\    };
        \\}
        \\test "lingers" {
        \\    try group.concurrent(std.testing.io, linger, .{});
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = leaving });
    const stuck = try gate(a, tmp.dir, &.{});
    if (std.mem.find(u8, stuck.stderr, "lingers made no progress for 300ms: its processes used under 50ms of CPU time in it; phase io_teardown") == null) std.debug.print("{s}", .{stuck.stderr});
    try std.testing.expect(!command.succeeded(stuck));
    try std.testing.expect(std.mem.find(u8, stuck.stderr, "lingers made no progress for 300ms: its processes used under 50ms of CPU time in it; phase io_teardown") != null);
}

test "a process a test leaves holding the tests' output is named at once, and a crash's report still reaches the build" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The leftover outlives the release the runner gives it, and ends on its
    // own; before the runner kept the tests' output, the build waited for it.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\test "writes to its stdout" {
        \\    try std.Io.File.stdout().writeStreamingAll(std.testing.io, "a line on the test's stdout\n");
        \\}
        \\test "leaves a process" {
        \\    _ = try std.process.spawn(std.testing.io, .{ .argv = &.{ "sleep", "12" } });
        \\}
        \\
    });
    const left = try gate(a, tmp.dir, &.{"-Dci-workers=1"});
    // What the runner listed, when it is not what is asked below (a hosted macOS run named no
    // `sleep`).
    if (std.mem.find(u8, left.stderr, ": sleep 12") == null) std.debug.print("{s}", .{left.stderr});
    try std.testing.expect(!command.succeeded(left));
    try std.testing.expect(std.mem.find(u8, left.stderr, "a line on the test's stdout") != null);
    try std.testing.expect(std.mem.find(u8, left.stderr, "processes it started still hold its output") != null);
    try std.testing.expect(std.mem.find(u8, left.stderr, ": sleep 12") != null);
    try std.testing.expect(std.mem.find(u8, left.stderr, "failed to respond") == null);
    // As a hosted job runs them, the tests dispatched to workers: the leftover fails the run,
    // named, as it does in one process, and a passing test's words still come through.
    const dispatched = try gate(a, tmp.dir, &.{"-Dci-workers=4"});
    if (command.succeeded(dispatched) or std.mem.find(u8, dispatched.stderr, ": sleep 12") == null) std.debug.print("{s}", .{dispatched.stderr});
    try std.testing.expect(!command.succeeded(dispatched));
    try std.testing.expect(std.mem.find(u8, dispatched.stderr, "a line on the test's stdout") != null);
    try std.testing.expect(std.mem.find(u8, dispatched.stderr, "processes it started still hold its output") != null);
    try std.testing.expect(std.mem.find(u8, dispatched.stderr, ": sleep 12") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\test "leaves a process, then crashes" {
        \\    _ = try std.process.spawn(std.testing.io, .{ .argv = &.{ "sleep", "6" } });
        \\    @panic("the crash's own words");
        \\}
        \\
    });
    const crashed = try gate(a, tmp.dir, &.{"-Dci-workers=1"});
    try std.testing.expect(!command.succeeded(crashed));
    try std.testing.expect(std.mem.find(u8, crashed.stderr, "the crash's own words") != null);
    try std.testing.expect(std.mem.find(u8, crashed.stderr, "processes it started still hold its output") != null);
}

test "a process a crashed test leaves writing to the tests' output is named two seconds later, however often it writes" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // It writes each half second for a minute: a run that waits for a pause finds it ended by
    // itself, and names none.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\test "leaves a process that writes, then crashes" {
        \\    _ = try std.process.spawn(std.testing.io, .{ .argv = &.{ "sh", "-c", "i=0; while [ $i -lt 120 ]; do echo tick; sleep 0.5; i=$((i+1)); done" } });
        \\    @panic("the crash's own words");
        \\}
        \\
    });
    // In one process, and dispatched to workers as a hosted job runs them.
    for ([_][]const []const u8{ &.{"-Dci-workers=1"}, &.{"-Dci-workers=4"} }) |extra| {
        const crashed = try gate(a, tmp.dir, extra);
        const named = std.mem.find(u8, crashed.stderr, "processes it started still hold its output") != null;
        if (!named) std.debug.print("{s}", .{crashed.stderr});
        try std.testing.expect(!command.succeeded(crashed));
        try std.testing.expect(std.mem.find(u8, crashed.stderr, "the crash's own words") != null);
        try std.testing.expect(named);
    }
}

test "a test the watchdog ends leaves no process it started running" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", ".tests = step", ".tests = step, .test_timeout = .{ .bound = .{ .limit = .fromMilliseconds(300), .reason = \"the watchdog under test\" } }");
    // One process holds the tests' output and one does not: neither outlives
    // the run, as an integration test's `zig build` once outlived its test.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\test "starts processes, then stalls" {
        \\    const quiet = try std.process.spawn(std.testing.io, .{ .argv = &.{ "sleep", "60" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        \\    const holding = try std.process.spawn(std.testing.io, .{ .argv = &.{ "sleep", "60" } });
        \\    var buffer: [64]u8 = undefined;
        \\    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = "started.pids", .data = try std.mem.print(&buffer, "{d} {d}", .{ quiet.id.?, holding.id.? }) });
        \\    try std.Io.sleep(std.testing.io, .fromSeconds(30), .awake);
        \\}
        \\
    });
    const stalled = try gate(a, tmp.dir, &.{});
    try std.testing.expect(!command.succeeded(stalled));
    try std.testing.expect(std.mem.find(u8, stalled.stderr, "starts processes, then stalls made no progress for 300ms") != null);
    var buffer: [64]u8 = undefined;
    var pids = std.mem.tokenizeScalar(u8, try tmp.dir.readFile(io, "started.pids", &buffer), ' ');
    while (pids.next()) |text| try expectEnded(try std.fmt.parseInt(std.posix.pid_t, text, 10));
}

test "the watchdog ends a test that spins, by name, once it has used its CPU time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", "preflight.addCi(b, b, .{", "preflight.addCi(b, b, .{ .test_timeout = .{ .bound = .{ .limit = .fromSeconds(1), .reason = \"a spinning test\" } },");
    // Ends of itself after two minutes, so that a watchdog that lets it spin fails this test
    // rather than hanging it.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\test "spins" {
        \\    const started: std.Io.Clock.Timestamp = .now(std.testing.io, .awake);
        \\    while (started.untilNow(std.testing.io).raw.nanoseconds < 120 * std.time.ns_per_s) {}
        \\}
        \\
    });
    const spun = try gate(a, tmp.dir, &.{});
    const named = "preflight: watchdog: sample.test.spins spins, or is too much for one test: its processes used 5s of CPU time, five times its limit of 1s; phase body";
    if (command.succeeded(spun) or std.mem.find(u8, spun.stderr, named) == null) std.debug.print("{s}", .{spun.stderr});
    try std.testing.expect(!command.succeeded(spun));
    try std.testing.expect(std.mem.find(u8, spun.stderr, named) != null);
}

test "the watchdog ends a test that deadlocks, by name, and lets a test a throttle slows run on far past its limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", "preflight.addCi(b, b, .{", "preflight.addCi(b, b, .{ .test_timeout = .{ .bound = .{ .limit = .fromSeconds(2), .reason = \"a progress test\" } },");
    // A deadlock uses no CPU time: ended at the limit, by name.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\test "deadlocks" {
        \\    var mutex: std.Io.Mutex = .init;
        \\    mutex.lockUncancelable(std.testing.io);
        \\    mutex.lockUncancelable(std.testing.io);
        \\}
        \\
    });
    const deadlocked = try gate(a, tmp.dir, &.{});
    const named = "preflight: watchdog: sample.test.deadlocks made no progress for 2s: its processes used under 200ms of CPU time in it, a tenth of the limit; phase body";
    if (command.succeeded(deadlocked) or std.mem.find(u8, deadlocked.stderr, named) == null) std.debug.print("{s}", .{deadlocked.stderr});
    try std.testing.expect(!command.succeeded(deadlocked));
    try std.testing.expect(std.mem.find(u8, deadlocked.stderr, named) != null);
    // Slow work still uses CPU time. One test works in its own process, 20 ms of CPU time in
    // each 100 ms, for three limits; the other waits, using none itself, on a child held to a
    // quarter of the time by a throttle that stops and continues it, until the child has used 2 s
    // of CPU time (its soft `ulimit -t`), some 8 s of wall time. A wall-clock bound of 2 s ended both.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\test "works slowly in its own process" {
        \\    const io = std.testing.io;
        \\    const start: std.Io.Clock.Timestamp = .now(io, .awake);
        \\    while (start.untilNow(io).raw.toMilliseconds() < 6_000) {
        \\        const from = std.Io.Clock.cpu_thread.now(io).nanoseconds;
        \\        while (std.Io.Clock.cpu_thread.now(io).nanoseconds - from < 20 * std.time.ns_per_ms) {}
        \\        try io.sleep(.fromMilliseconds(80), .awake);
        \\    }
        \\}
        \\const Throttle = struct {
        \\    pid: std.posix.pid_t,
        \\    done: std.atomic.Value(bool) = .init(false),
        \\    fn run(t: *Throttle) void {
        \\        const io = std.testing.io;
        \\        while (!t.done.load(.acquire)) {
        \\            std.posix.kill(t.pid, .STOP) catch return;
        \\            io.sleep(.fromMilliseconds(300), .awake) catch {};
        \\            std.posix.kill(t.pid, .CONT) catch return;
        \\            io.sleep(.fromMilliseconds(100), .awake) catch {};
        \\        }
        \\    }
        \\};
        \\test "waits on a child a throttle slows" {
        \\    if (builtin.os.tag == .windows) return error.SkipZigTest;
        \\    const io = std.testing.io;
        \\    // The soft limit below the hard one: Linux sends KILL alone where the two are equal, as
        \\    // `ulimit -t` alone sets them, and XCPU at a soft limit below the hard one, as macOS does.
        \\    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "ulimit -S -t 2; ulimit -H -t 4; while :; do :; done" } });
        \\    var throttle: Throttle = .{ .pid = child.id.? };
        \\    const thread = try std.Thread.spawn(.{}, Throttle.run, .{&throttle});
        \\    const start: std.Io.Clock.Timestamp = .now(io, .awake);
        \\    const term = try child.wait(io);
        \\    throttle.done.store(true, .release);
        \\    thread.join();
        \\    try std.testing.expectEqual(std.process.Child.Term{ .signal = .XCPU }, term);
        \\    try std.testing.expect(start.untilNow(io).raw.toMilliseconds() >= 6_000);
        \\}
        \\
    });
    const slowed = try gate(a, tmp.dir, &.{});
    if (!command.succeeded(slowed)) std.debug.print("{s}", .{slowed.stderr});
    try std.testing.expect(command.succeeded(slowed));
}

/// Waits a moment for `pid` to be gone: ended and waited for, by the system
/// for a process whose parent ended first.
fn expectEnded(pid: std.posix.pid_t) !void {
    const io = std.testing.io;
    const patience = aegis.units.Duration(.second, i64).fromRaw(10);
    const pause = aegis.units.Duration(.millisecond, i64).fromRaw(20);
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = patience.toIoDuration(), .clock = .awake });
    while (std.posix.kill(pid, @fromBackingInt(@intCast(0)))) |_| {
        if (std.Io.Clock.Timestamp.compare(.now(io, .awake), .gte, deadline)) {
            // The process may end on its own first; the test fails either way.
            std.posix.kill(pid, .KILL) catch |err| switch (err) {
                error.ProcessNotFound => {},
                else => return err,
            };
            return error.ProcessOutlivedTheRun;
        }
        try std.Io.sleep(io, pause.toIoDuration(), .awake);
    } else |err| try std.testing.expectEqual(error.ProcessNotFound, err);
}

test "the tests' process ends with the runner the build kills" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A timeout given by hand: the build kills the process it started when a
    // test outlasts it, and the tests run in another.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\test "hangs" {
        \\    const pid = if (builtin.os.tag == .linux) std.os.linux.getpid() else std.c.getpid();
        \\    const started = try std.process.spawn(std.testing.io, .{ .argv = &.{ "sleep", "60" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        \\    var buffer: [64]u8 = undefined;
        \\    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = "started.pid", .data = try std.mem.print(&buffer, "{d}", .{started.id.?}) });
        \\    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = "hung.pid", .data = try std.mem.print(&buffer, "{d}", .{pid}) });
        \\    try std.Io.sleep(std.testing.io, .fromSeconds(60), .awake);
        \\}
        \\
    });
    const hung = try gate(a, tmp.dir, &.{ "--test-timeout", "3s" });
    try std.testing.expect(!command.succeeded(hung));
    var buffer: [32]u8 = undefined;
    const pid = try std.fmt.parseInt(std.posix.pid_t, try tmp.dir.readFile(io, "hung.pid", &buffer), 10);
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(10), .clock = .awake });
    while (std.posix.kill(pid, @fromBackingInt(@intCast(0)))) |_| {
        if (std.Io.Clock.Timestamp.compare(.now(io, .awake), .gte, deadline)) {
            std.posix.kill(pid, .KILL) catch {};
            return error.TestsProcessOutlivedTheRunner;
        }
        try std.Io.sleep(io, .fromMilliseconds(20), .awake);
    } else |err| try std.testing.expectEqual(error.ProcessNotFound, err);
    // And every process it started with it.
    try expectEnded(try std.fmt.parseInt(std.posix.pid_t, try tmp.dir.readFile(io, "started.pid", &buffer), 10));
}

/// A sample whose first test says it started and waits for the file `go` beside it, so another
/// package's whole run falls between this one's count and what reads it.
const waiting_sample =
    \\const std = @import("std");
    \\test "waits" {
    \\    const io = std.testing.io;
    \\    var env = try std.testing.environ.createMap(std.testing.allocator);
    \\    defer env.deinit();
    \\    var dir = try std.Io.Dir.openDirAbsolute(io, env.get("SAMPLE_MARKS").?, .{});
    \\    defer dir.close(io);
    \\    try dir.writeFile(io, .{ .sub_path = "started", .data = "" });
    \\    for (0..6000) |_| {
    \\        if (dir.access(io, "go", .{})) |_| return else |_| try std.Io.sleep(io, .fromMilliseconds(20), .awake);
    \\    }
    \\    return error.NeverTold;
    \\}
    \\
;

test "two packages built at once in one cache each keep their own count of tests and their own consumer, though their binaries share a name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var first = std.testing.tmpDir(.{});
    defer first.cleanup();
    var second = std.testing.tmpDir(.{});
    defer second.cleanup();
    for ([_]std.Io.Dir{ first.dir, second.dir }) |dir| try fixture(a, dir);
    try first.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = waiting_sample });
    try second.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "pub fn sum(a: i32, b: i32) i32 {\n    return a + b;\n}\ntest \"one\" {}\ntest \"two\" {}\n" });
    var first_env = try std.testing.environ.createMap(a);
    defer first_env.deinit();
    for ([_][]const u8{ "PREFLIGHT_SHARD", "GITHUB_STEP_SUMMARY" }) |name| _ = first_env.swapRemove(name);
    var second_env = try first_env.clone(a);
    defer second_env.deinit();
    const marked = try first.dir.realPathFileAlloc(io, ".", a);
    try first_env.put("SAMPLE_MARKS", marked);
    // Each build's counts where this test reads them, as the gate names its own.
    try first_env.put("PREFLIGHT_COUNTS", try std.Io.Dir.path.join(a, &.{ marked, "counted.txt" }));
    try second_env.put("PREFLIGHT_COUNTS", try std.Io.Dir.path.join(a, &.{ try second.dir.realPathFileAlloc(io, ".", a), "counted.txt" }));
    const argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false" });
    // The waiting build allocates on its own thread, so not from this test's arena.
    var apart = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer apart.deinit();
    var waiting = try io.concurrent(seam.build, .{ apart.allocator(), io, seam.Command{ .argv = argv, .cwd = .{ .dir = .of(first.dir) }, .environ_map = &first_env } });
    defer if (waiting.cancel(io)) |_| {} else |_| {};
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(240), .clock = .awake });
    while (true) {
        if (first.dir.access(io, "started", .{})) |_| break else |err| if (err != error.FileNotFound) return err;
        if (std.Io.Clock.Timestamp.compare(.now(io, .awake), .gte, deadline)) return error.FirstNeverStarted;
        try std.Io.sleep(io, .fromMilliseconds(20), .awake);
    }
    const ran = try seam.build(a, io, .{ .argv = argv, .cwd = .{ .dir = .of(second.dir) }, .environ_map = &second_env });
    try first.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
    const waited = try waiting.await(io);
    for ([_]seam.Ran{ waited, ran }) |result| {
        if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
        try std.testing.expect(command.succeeded(result));
    }
    const one = try first.dir.readFileAlloc(io, "counted.txt", a, .limited(1024));
    const two = try second.dir.readFileAlloc(io, "counted.txt", a, .limited(1024));
    if (std.mem.find(u8, one, "src/sample.zig 1 (") == null or std.mem.find(u8, two, "src/sample.zig 2 (") == null) {
        std.log.err("one test and two were counted as:\n{s}{s}", .{ one, two });
        return error.TestUnexpectedResult;
    }
    // The consumer's project is written in the package it is of, not where the cache is.
    const consumed = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{"check-consumer"}), .cwd = .{ .dir = .of(second.dir) }, .environ_map = &second_env });
    if (!command.succeeded(consumed)) std.debug.print("{s}\n", .{consumed.stderr});
    try std.testing.expect(command.succeeded(consumed));
    try second.dir.access(io, ".zig-cache/preflight-consumer/src/main.zig", .{});
}

test "the consumer check builds the package as a dependency with nothing fetched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const built = try buildFixture(a, tmp.dir, &.{"check-consumer"});
    if (!command.succeeded(built)) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(command.succeeded(built));
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/consumer.zig", .data = "const sample = @import(\"preflight_sample\");\npub fn main() void {\n    _ = sample.missing;\n}\n" });
    const broken = try buildFixture(a, tmp.dir, &.{"check-consumer"});
    try std.testing.expect(!command.succeeded(broken));
    try std.testing.expect(std.mem.find(u8, broken.stderr, "no member named 'missing'") != null);
}

test "the consumer check calls the functions of the package's build.zig that make a module, and names one that makes none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // parley's shape: a module on a lazy package, made by a public function its users call. The
    // package's own build calls it, so the package is fetched; as a dependency it does not, so
    // the module a consumer imports is the one its own call made.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/extra.zig", .data = "const shakedown = @import(\"shakedown\");\ncomptime {\n    _ = shakedown;\n}\npub const count = 3;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/consumer.zig", .data = "const sample = @import(\"preflight_sample\");\nconst extra = @import(\"preflight_sample.extra\");\npub fn main() void {\n    _ = sample.sum(2, extra.count);\n}\n" });
    const build = try seam.packageFile(io, tmp.dir, "build.zig", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.concat(a, u8, &.{
        build,
        \\
        \\/// `preflight_sample.extra`, on shakedown: null until it is fetched.
        \\pub fn extra(dep: *std.Build.Dependency) ?*std.Build.Module {
        \\    const d = dep.builder;
        \\    if (d.modules.get("preflight_sample.extra")) |made| return made;
        \\    const core = dep.module("preflight_sample");
        \\    const target = core.resolved_target.?;
        \\    const optimize = core.optimize.?;
        \\    const shakedown = d.dependencyLazy("shakedown", .{ .target = target, .optimize = optimize }) catch return null;
        \\    return d.addModule("preflight_sample.extra", .{ .root_source_file = d.path("src/extra.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "shakedown", .module = shakedown.module("shakedown") }} });
        \\}
        \\
        \\/// A function that never makes its module.
        \\pub fn nothing(dep: *std.Build.Dependency) ?*std.Build.Module {
        \\    _ = dep;
        \\    return null;
        \\}
        \\
        \\/// One whose package nothing has fetched.
        \\pub fn unfetched(dep: *std.Build.Dependency) ?*std.Build.Module {
        \\    _ = dep.builder.dependencyLazy("absent", .{}) catch return null;
        \\    return extra(dep);
        \\}
        \\
    }) });
    try edit(a, tmp.dir, "build.zig", "    preflight.addConsumerCheck(b, b, .{ .package = \"preflight_sample\", .program = b.path(\"ci/consumer.zig\") });\n",
        \\    if (b.pkg_hash.len == 0) {
        \\        var self: std.Build.Dependency = .{ .builder = b };
        \\        _ = extra(&self) orelse return;
        \\    }
        \\    preflight.addConsumerCheck(b, b, .{ .package = "preflight_sample", .program = b.path("ci/consumer.zig"), .functions = &.{"extra"} });
        \\
    );
    const built = try buildFixture(a, tmp.dir, &.{"check-consumer"});
    if (!command.succeeded(built)) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(command.succeeded(built));
    // Null with nothing left to fetch is no module: refused, by the function's name.
    try edit(a, tmp.dir, "build.zig", ".functions = &.{\"extra\"}", ".functions = &.{ \"extra\", \"nothing\" }");
    const refused = try buildFixture(a, tmp.dir, &.{"check-consumer"});
    try std.testing.expect(!command.succeeded(refused));
    const says = "check-consumer: nothing of preflight_sample's build.zig returns no module";
    if (std.mem.find(u8, refused.stderr, says) == null) std.debug.print("{s}\n", .{refused.stderr});
    try std.testing.expect(std.mem.find(u8, refused.stderr, says) != null);
    try std.testing.expect(std.mem.find(u8, refused.stderr, "check-consumer: extra of") == null);
    // A function that makes its module anew at each call: two users would import two.
    try edit(a, tmp.dir, "build.zig", ".functions = &.{ \"extra\", \"nothing\" }", ".functions = &.{ \"extra\", \"anew\" }");
    const anew = try seam.packageFile(io, tmp.dir, "build.zig", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.concat(a, u8, &.{
        anew,
        \\
        \\/// A module made at each call.
        \\pub fn anew(dep: *std.Build.Dependency) ?*std.Build.Module {
        \\    const core = dep.module("preflight_sample");
        \\    return dep.builder.createModule(.{ .root_source_file = dep.builder.path("src/sample.zig"), .target = core.resolved_target.?, .optimize = core.optimize.? });
        \\}
        \\
    }) });
    const twice = try buildFixture(a, tmp.dir, &.{"check-consumer"});
    try std.testing.expect(!command.succeeded(twice));
    const another = "check-consumer: anew of preflight_sample's build.zig makes another module when it is asked again";
    if (std.mem.find(u8, twice.stderr, another) == null) std.debug.print("{s}\n", .{twice.stderr});
    try std.testing.expect(std.mem.find(u8, twice.stderr, another) != null);
    try std.testing.expect(std.mem.find(u8, twice.stderr, "check-consumer: extra of") == null);
    // Null while a package is still to be fetched is Zig's to end: it names the package, which
    // the check, fetching nothing, has none of.
    try edit(a, tmp.dir, "build.zig", ".functions = &.{ \"extra\", \"anew\" }", ".functions = &.{\"unfetched\"}");
    try edit(a, tmp.dir, "build.zig.zon", ".dependencies = .{ ", ".dependencies = .{ .absent = .{ .url = \"https://invalid.invalid/absent.tar.gz\", .hash = \"absent-0.0.0-" ++ @as([44]u8, @splat('A')) ++ "\", .lazy = true }, ");
    const waiting = try buildFixture(a, tmp.dir, &.{"check-consumer"});
    try std.testing.expect(!command.succeeded(waiting));
    if (std.mem.find(u8, waiting.stderr, "absent-0.0.0-") == null) std.debug.print("{s}\n", .{waiting.stderr});
    try std.testing.expect(std.mem.find(u8, waiting.stderr, "absent-0.0.0-") != null);
    try std.testing.expect(std.mem.find(u8, waiting.stderr, "check-consumer: unfetched of") == null);
}

test "a package whose build asks for a lazy dependency is refused by the consumer check, by name, and one that asks in its function passes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/extra.zig", .data = "const shakedown = @import(\"shakedown\");\ncomptime {\n    _ = shakedown;\n}\npub const count = 3;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/consumer.zig", .data = "const sample = @import(\"preflight_sample\");\nconst extra = @import(\"preflight_sample.extra\");\npub fn main() void {\n    _ = sample.sum(2, extra.count);\n}\n" });
    const build = try seam.packageFile(io, tmp.dir, "build.zig", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.concat(a, u8, &.{
        build,
        \\
        \\/// `preflight_sample.extra`, on shakedown: null until it is fetched.
        \\pub fn extra(dep: *std.Build.Dependency) ?*std.Build.Module {
        \\    const d = dep.builder;
        \\    if (d.modules.get("preflight_sample.extra")) |made| return made;
        \\    const core = dep.module("preflight_sample");
        \\    const target = core.resolved_target.?;
        \\    const optimize = core.optimize.?;
        \\    const shakedown = d.dependencyLazy("shakedown", .{ .target = target, .optimize = optimize }) catch return null;
        \\    return d.addModule("preflight_sample.extra", .{ .root_source_file = d.path("src/extra.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "shakedown", .module = shakedown.module("shakedown") }} });
        \\}
        \\
    }) });
    try edit(a, tmp.dir, "build.zig", "    preflight.addConsumerCheck(b, b, .{ .package = \"preflight_sample\", .program = b.path(\"ci/consumer.zig\") });\n",
        \\    if (b.pkg_hash.len == 0) {
        \\        var self: std.Build.Dependency = .{ .builder = b };
        \\        _ = extra(&self) orelse return;
        \\    }
        \\    preflight.addConsumerCheck(b, b, .{ .package = "preflight_sample", .program = b.path("ci/consumer.zig"), .functions = &.{"extra"} });
        \\
    );
    const built = try buildFixture(a, tmp.dir, &.{"check-consumer"});
    if (!command.succeeded(built)) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(command.succeeded(built));
    // The project that calls no function was built, from a store without shakedown, which the
    // other project's has.
    const pin = try shakedownPin(a);
    try tmp.dir.access(io, ".zig-cache/preflight-consumer.plain/build.zig", .{});
    try tmp.dir.access(io, try a.print(".zig-cache/preflight-consumer.packages/{s}", .{pin.hash}), .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, try a.print(".zig-cache/preflight-consumer.plain.packages/{s}", .{pin.hash}), .{}));
    // Asked for in `build` too, it is every consumer's to fetch, whatever the project calls.
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n", "    if (b.dependencyLazy(\"shakedown\", .{ .target = target, .optimize = optimize })) |shakedown| module.addImport(\"shakedown\", shakedown.module(\"shakedown\")) else |_| {}\n    const tests = b.addTest(.{ .root_module = module });\n");
    const refused = try buildFixture(a, tmp.dir, &.{"check-consumer"});
    try std.testing.expect(!command.succeeded(refused));
    const says = try a.print("check-consumer: `build` in preflight_sample's build.zig asks for shakedown ({s}), a lazy dependency", .{pin.hash});
    if (std.mem.find(u8, refused.stderr, says) == null) std.debug.print("{s}\n", .{refused.stderr});
    try std.testing.expect(std.mem.find(u8, refused.stderr, says) != null);
}

test "a module an option adds is the ordinary consumer's to import, not that of the project that gives no option" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n",
        \\    if (b.option(bool, "more", "The module of more") orelse false) _ = b.addModule("sample_more", .{ .root_source_file = b.path("src/more.zig"), .target = target, .optimize = optimize });
        \\    const tests = b.addTest(.{ .root_module = module });
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "src/more.zig", .data = "pub const count: u32 = 3;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/consumer.zig", .data = "const sample = @import(\"preflight_sample\");\nconst more = @import(\"sample_more\");\npub fn main() void {\n    _ = sample.sum(2, more.count);\n}\n" });
    try edit(a, tmp.dir, "build.zig", ".program = b.path(\"ci/consumer.zig\") }", ".program = b.path(\"ci/consumer.zig\"), .modules = &.{ \"preflight_sample\", \"sample_more\" }, .options = &.{.{ .name = \"more\", .value = .{ .flag = true } }} }");
    const built = try buildFixture(a, tmp.dir, &.{ "check-consumer", "-Dmore=true" });
    if (!command.succeeded(built)) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(command.succeeded(built));
    // The project that gives no option was built too, without it.
    try tmp.dir.access(io, ".zig-cache/preflight-consumer.plain/build.zig", .{});
}

test "the consumer check gives the consumer's build every package the package's manifest depends on, which no list names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The sample's module takes shakedown, a package its manifest fetches by hash and preflight's
    // does not, and here not as lazy, as `build` asks for it: a consumer's build, fetching
    // nothing, finds it only if the check gathered it.
    // cloak's check listed aegis and ladar by hand and not almanac, so its consumer could not build.
    try edit(a, tmp.dir, "build.zig.zon", ", .lazy = true", "");
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n", "    module.addImport(\"shakedown\", b.dependency(\"shakedown\", .{ .target = target, .optimize = optimize }).module(\"shakedown\"));\n    const tests = b.addTest(.{ .root_module = module });\n");
    const built = try buildFixture(a, tmp.dir, &.{"check-consumer"});
    if (!command.succeeded(built)) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(command.succeeded(built));
}

test "a package wired without bay, as sample/zero is, asks its consumers to fetch no preflight" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "zero/src", "app" }) |path| try tmp.dir.createDirPath(io, path);
    for ([_][]const u8{ "build.zig", "src/zero.zig" }) |path| {
        const input = try std.Io.Dir.path.join(a, &.{ root, "sample/zero", path });
        try tmp.dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ "zero", path }), .data = try aegis.own.readFile(io, std.Io.Dir.cwd(), input, a, .fromRaw(1024 * 1024)) });
    }
    // preflight pinned where nothing can fetch it: a consumer that asked for it would fail.
    try tmp.dir.writeFile(io, .{ .sub_path = "zero/build.zig.zon", .data = ".{ .name = .zero, .version = \"0.0.0\", .minimum_zig_version = \"0.17.0\", .fingerprint = 0xabdef192ebc14a5a, .paths = .{ \"build.zig\", \"build.zig.zon\", \"src\" }, .dependencies = .{ .preflight = .{ .url = \"https://invalid.invalid/preflight.tar.gz\", .hash = \"preflight-0.0.0-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\", .lazy = true } } }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/build.zig.zon", .data = ".{ .name = .app, .version = \"0.0.0\", .minimum_zig_version = \"0.17.0\", .fingerprint = 0xc96e70cf9c44da0e, .paths = .{\"\"}, .dependencies = .{ .zero = .{ .path = \"../zero\" } } }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/build.zig", .data = "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    _ = b.dependency(\"zero\", .{}).module(\"zero\");\n}\n" });
    var app = try tmp.dir.openDir(io, "app", .{});
    defer app.close(io);
    const built = try seam.build(a, io, .{ .argv = &.{ zig_exe, "build", "--cache-dir", try fixtureCache(a) }, .cwd = .{ .dir = .of(app) } });
    if (!command.succeeded(built)) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(command.succeeded(built));
    // Unguarded, the dependency's build asks for its lazy preflight, and the consumer fetches it.
    try edit(a, tmp.dir, "zero/build.zig", "if (b.pkg_hash.len == 0) ", "");
    const fetching = try seam.build(a, io, .{ .argv = &.{ zig_exe, "build", "--cache-dir", try fixtureCache(a) }, .cwd = .{ .dir = .of(app) } });
    try std.testing.expect(!command.succeeded(fetching));
    try std.testing.expect(std.mem.find(u8, fetching.stderr, "invalid.invalid") != null);
}

/// Puts `to` for `from` in the file `path` of a fixture; a file without `from` fails the test by both.
fn edit(a: std.mem.Allocator, dir: std.Io.Dir, path: []const u8, from: []const u8, to: []const u8) !void {
    const io = std.testing.io;
    const text = try seam.packageFile(io, dir, path, a);
    if (std.mem.find(u8, text, from) == null) {
        std.log.err("{s} does not hold what the test replaces:\n{s}", .{ path, from });
        return error.NothingToReplace;
    }
    const changed = try std.mem.replaceOwned(u8, a, text, from, to);
    try std.testing.expect(!std.mem.eql(u8, text, changed));
    try dir.writeFile(io, .{ .sub_path = path, .data = changed });
}

fn gate(a: std.mem.Allocator, dir: std.Io.Dir, extra: []const []const u8) !seam.Ran {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false" }));
    try argv.appendSlice(a, extra);
    return seam.build(a, std.testing.io, .{ .argv = argv.items, .cwd = .{ .dir = .of(dir) } });
}

/// A fixture whose tests run on std's own runner.
fn ownRunner(a: std.mem.Allocator, dir: std.Io.Dir) !void {
    try fixture(a, dir);
    const tests = "const tests = b.addTest(.{ .root_module = module });\n";
    try edit(a, dir, "build.zig", tests, tests ++ "    tests.test_runner = .{ .path = b.graph.path(.zig_lib, \"compiler/test_runner.zig\"), .mode = .server };\n");
}

test "a test runner of its own fails by name while the watchdog is on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try ownRunner(a, tmp.dir);
    const own = try gate(a, tmp.dir, &.{});
    try std.testing.expect(!command.succeeded(own));
    try std.testing.expect(std.mem.find(u8, own.stderr, "test: a test runner of its own arms no watchdog") != null);
}

test "a test runner of its own runs with the watchdog off, and fails by name when the tests are sharded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try ownRunner(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", ".tests = step", ".tests = step, .test_timeout = .{ .off = \"the upstream runner\" }");
    const off = try gate(a, tmp.dir, &.{});
    if (!command.succeeded(off)) std.debug.print("{s}\n", .{off.stderr});
    try std.testing.expect(command.succeeded(off));
    // The shard is read when the tests run, so the same configuration refuses it.
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("PREFLIGHT_SHARD", "1/2");
    const sharded = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    try std.testing.expect(!command.succeeded(sharded));
    try std.testing.expect(std.mem.find(u8, sharded.stderr, "test: a test runner of its own runs every shard's tests") != null);
}

/// A test whose cancel is pending when it captures a stack while std.debug's lock is contended:
/// the unwinder takes that lock (`SelfInfo/MachO.findModule`), and the test's next wait must still
/// end in the cancel. It captures the stack itself: `std.testing.allocator` does for each block only
/// in a run of named tests.
const cancel_through_capture =
    \\const std = @import("std");
    \\const Io = std.Io;
    \\var never: u32 = 0;
    \\var held: std.atomic.Value(bool) = .init(false);
    \\var captured: std.atomic.Value(bool) = .init(false);
    \\const Outcome = error{ Canceled, CancelLost }!void;
    \\fn capture() void {
    \\    var addresses: [8]usize = undefined;
    \\    std.mem.doNotOptimizeAway(std.debug.captureCurrentStackTrace(.{}, &addresses));
    \\}
    \\fn holder(io: Io) Outcome {
    \\    // The cancel is pending: taken by a cancelation point and armed again.
    \\    while (true) {
    \\        io.checkCancel() catch {
    \\            io.recancel();
    \\            break;
    \\        };
    \\        std.Thread.yield() catch {};
    \\    }
    \\    while (!held.load(.acquire)) std.Thread.yield() catch {};
    \\    capture();
    \\    captured.store(true, .release);
    \\    // Bounds only a lost cancel's failure.
    \\    io.futexWaitTimeout(u32, &never, 0, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch |err| switch (err) {
    \\        error.Canceled => return error.Canceled,
    \\    };
    \\    return error.CancelLost;
    \\}
    \\fn cancel(future: *Io.Future(Outcome), io: Io, outcome: *Outcome) void {
    \\    outcome.* = future.cancel(io);
    \\}
    \\test "a pending cancel survives a stack capture whose debug lock is contended" {
    \\    const io = std.testing.io;
    \\    const debug_io = std.Options.debug_io;
    \\    // The modules are loaded, so the capture takes only the lock.
    \\    capture();
    \\    const si = try std.debug.getSelfDebugInfo();
    \\    // Started first: starting a task allocates, and so may capture a stack, which takes the lock.
    \\    var future = try io.concurrent(holder, .{io});
    \\    var outcome: Outcome = undefined;
    \\    const canceller = try std.Thread.spawn(.{}, cancel, .{ &future, io, &outcome });
    \\    try si.mutex.lock(debug_io);
    \\    held.store(true, .release);
    \\    // The holder waits for the lock: release it. A capture that never took it ends the wait.
    \\    const contended = while (si.mutex.state.load(.acquire) != .contended) {
    \\        if (captured.load(.acquire)) break si.mutex.state.load(.acquire) == .contended;
    \\        std.Thread.yield() catch {};
    \\    } else true;
    \\    si.mutex.unlock(debug_io);
    \\    canceller.join();
    \\    if (!contended) return error.CaptureTookNoLock;
    \\    try std.testing.expectError(error.Canceled, outcome);
    \\}
    \\
;

test "a test's pending cancel survives a stack capture under preflight's runner, and is lost under std's" {
    // Only macOS's unwinder takes a cancelable lock; ELF's and Windows' take theirs uncancelably.
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = cancel_through_capture });
    const ours = try gate(a, tmp.dir, &.{});
    if (!command.succeeded(ours)) std.debug.print("{s}\n", .{ours.stderr});
    try std.testing.expect(command.succeeded(ours));
    // The canary: std's runner takes std's debug Io, and the cancel is lost. Once std's unwinder
    // takes its lock uncancelably this passes, and `runner/debug_io.zig` goes.
    var own = std.testing.tmpDir(.{});
    defer own.cleanup();
    try ownRunner(a, own.dir);
    try edit(a, own.dir, "build.zig", ".tests = step", ".tests = step, .test_timeout = .{ .off = \"the upstream runner\" }");
    try own.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = cancel_through_capture });
    const upstream = try gate(a, own.dir, &.{});
    if (std.mem.find(u8, upstream.stderr, "expected error.Canceled, found error.CancelLost") == null) std.debug.print("{s}\n", .{upstream.stderr});
    try std.testing.expect(!command.succeeded(upstream));
    try std.testing.expect(std.mem.find(u8, upstream.stderr, "expected error.Canceled, found error.CancelLost") != null);
}

test "a single-threaded build fails by name while the watchdog is on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", ".optimize = optimize,\n    });", ".optimize = optimize,\n        .single_threaded = true,\n    });");
    const single = try gate(a, tmp.dir, &.{});
    try std.testing.expect(!command.succeeded(single));
    try std.testing.expect(std.mem.find(u8, single.stderr, "test: a single-threaded build has no watchdog") != null);
}

test "a test run with an environment of the build's fails by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Zig 0.17 bakes the whole environment into the run's cached
    // configuration, where a later shard or another tool path finds it stale.
    try edit(a, tmp.dir, "build.zig", "step.dependOn(&b.addRunArtifact(tests).step);", "const run_tests = b.addRunArtifact(tests);\n    run_tests.setEnvironmentVariable(\"SAMPLE_TOOL\", \"1\");\n    step.dependOn(&run_tests.step);");
    const result = try gate(a, tmp.dir, &.{});
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "test: a test run carries no environment of the build's") != null);
}

test "the test log level is a preflight option" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data = "const std = @import(\"std\");\ntest \"logs\" {\n    std.log.info(\"preflight-log-marker\", .{});\n}\n" });
    const quiet = try gate(a, tmp.dir, &.{});
    try std.testing.expect(command.succeeded(quiet));
    try std.testing.expect(std.mem.find(u8, quiet.stderr, "preflight-log-marker") == null);
    try edit(a, tmp.dir, "build.zig", ".tests = step", ".tests = step, .test_log_level = .info");
    const loud = try gate(a, tmp.dir, &.{});
    if (std.mem.find(u8, loud.stderr, "preflight-log-marker") == null) std.debug.print("{s}", .{loud.stderr});
    try std.testing.expect(command.succeeded(loud));
    try std.testing.expect(std.mem.find(u8, loud.stderr, "preflight-log-marker") != null);
}

test "on Windows C's stdout is no part of the build's protocol, and a test that redirects it leaves the run whole" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const made = "const tests = b.addTest(.{ .root_module = module });\n";
    try edit(a, tmp.dir, "build.zig", made, "module.link_libc = true;\n    " ++ made);
    // The handle made between the two redirects takes the value the first closed, which Windows
    // otherwise gives back to the second: the protocol's own, before.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\extern "c" fn _open(path: [*:0]const u8, flags: c_int, ...) c_int;
        \\extern "c" fn _dup(descriptor: c_int) c_int;
        \\extern "c" fn _dup2(from: c_int, to: c_int) c_int;
        \\extern "c" fn _write(descriptor: c_int, bytes: [*]const u8, len: c_uint) c_int;
        \\extern "kernel32" fn CreateEventW(security: ?*anyopaque, manual: c_int, set: c_int, name: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
        \\test "redirects stdout and puts it back" {
        \\    try std.testing.expectEqual(@as(c_int, 3), _write(1, "no\n", 3));
        \\    const kept = _dup(1);
        \\    try std.testing.expectEqual(@as(c_int, 0), _dup2(_open("NUL", 2), 1));
        \\    try std.testing.expect(CreateEventW(null, 0, 0, null) != null);
        \\    try std.testing.expectEqual(@as(c_int, 0), _dup2(kept, 1));
        \\}
        \\test "runs after it" {}
        \\
    });
    const ran = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false", "-Dci-bench-smoke=false" });
    errdefer std.debug.print("{s}", .{ran.stderr});
    try std.testing.expect(command.succeeded(ran));
    try std.testing.expect(std.mem.find(u8, ran.stderr, "WriteFailed") == null);
}

test "a package's step of a name preflight's gate runs fails, by that name, whoever asks for it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", "    preflight.addConsumerCheck(", "    _ = b.step(\"generate\", \"Write the package's own tables\");\n    _ = b.step(\"check-consumer\", \"The package's own\");\n    preflight.addConsumerCheck(");
    for ([_][2][]const u8{ .{ "generate", "generate" }, .{ "ci-test", "generate" }, .{ "check-consumer", "check-consumer" } }) |case| {
        const step, const named = case;
        const ran = try buildFixture(a, tmp.dir, &.{ step, "-Dci-lint=false", "-Dci-bench-smoke=false" });
        errdefer std.debug.print("{s}: {s}", .{ step, ran.stderr });
        try std.testing.expect(!command.succeeded(ran));
        try std.testing.expect(std.mem.find(u8, ran.stderr, try a.print("this package declares a step `{s}`, which preflight's gate runs by name as its own", .{named})) != null);
    }
}

test "a test binary run by hand names each test that failed, by an error it logged as by one it returned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const made = "const tests = b.addTest(.{ .root_module = module });\n";
    try edit(a, tmp.dir, "build.zig", made, made ++ "    b.step(\"by-hand\", \"Install the tests\").dependOn(&b.addInstallArtifact(tests, .{ .dest_sub_path = \"by-hand.exe\" }).step);\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\test "logs an error" {
        \\    std.log.err("the error's own words", .{});
        \\}
        \\test "returns an error" {
        \\    return error.Returned;
        \\}
        \\test "passes" {}
        \\
    });
    const installed = try buildFixture(a, tmp.dir, &.{ "by-hand", "-Dci-lint=false" });
    if (!command.succeeded(installed)) std.debug.print("{s}", .{installed.stderr});
    try std.testing.expect(command.succeeded(installed));
    const program = try tmp.dir.realPathFileAlloc(io, "zig-out/bin/by-hand.exe", a);
    const ran = try seam.build(a, io, .{ .argv = &.{program}, .cwd = .{ .dir = .of(tmp.dir) } });
    errdefer std.debug.print("{s}", .{ran.stderr});
    try std.testing.expect(!command.succeeded(ran));
    try std.testing.expect(std.mem.find(u8, ran.stderr, "preflight: failed test sample.test.logs an error; seed ") != null);
    try std.testing.expect(std.mem.find(u8, ran.stderr, "sample.test.returns an error: Returned; seed ") != null);
    try std.testing.expect(std.mem.find(u8, ran.stderr, "sample.test.passes") == null);
    try std.testing.expect(std.mem.find(u8, ran.stderr, "preflight: 2 failed tests; seed ") != null);
}

test "a test that says how many errors it logs passes on that many alone, by hand, under the build and from workers, and a line of another test is none of them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const made = "const tests = b.addTest(.{ .root_module = module });\n";
    try edit(a, tmp.dir, "build.zig", made, made ++ "    b.step(\"by-hand\", \"Install the tests\").dependOn(&b.addInstallArtifact(tests, .{ .dest_sub_path = \"by-hand.exe\" }).step);\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\const expectErrors = @import("root").expectErrors;
        \\test "logs what it said" {
        \\    expectErrors(1);
        \\    expectErrors(1);
        \\    std.log.err("the first", .{});
        \\    std.log.err("the second", .{});
        \\}
        \\test "logs fewer" {
        \\    expectErrors(2);
        \\    std.log.err("the only one", .{});
        \\}
        \\test "logs none" {
        \\    expectErrors(1);
        \\}
        \\test "logs more" {
        \\    expectErrors(1);
        \\    std.log.err("one", .{});
        \\    std.log.err("one too many", .{});
        \\}
        \\test "skips first" {
        \\    expectErrors(1);
        \\    return error.SkipZigTest;
        \\}
        \\test "says nothing and logs nothing" {}
        \\test "each input says its own" {
        \\    try std.testing.fuzz({}, struct {
        \\        fn one(_: void, _: *std.testing.Smith) anyerror!void {
        \\            expectErrors(1);
        \\            std.log.err("an input's", .{});
        \\        }
        \\    }.one, .{ .corpus = &.{ "a", "b" } });
        \\}
        \\
    });
    const installed = try buildFixture(a, tmp.dir, &.{ "by-hand", "-Dci-lint=false" });
    errdefer std.debug.print("{s}", .{installed.stderr});
    try std.testing.expect(command.succeeded(installed));
    const program = try tmp.dir.realPathFileAlloc(io, "zig-out/bin/by-hand.exe", a);
    const wrong = [_][]const u8{
        "preflight: sample.test.logs fewer logged 1 errors and said it would log 2\n",
        "preflight: sample.test.logs none logged 0 errors and said it would log 1\n",
        "preflight: sample.test.logs more logged 2 errors and said it would log 1\n",
    };
    const by_hand = try seam.build(a, io, .{ .argv = &.{program}, .cwd = .{ .dir = .of(tmp.dir) } });
    const built = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    const by_workers = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=4" });
    for ([_]seam.Ran{ by_hand, built, by_workers }) |ran| {
        errdefer std.debug.print("{s}", .{ran.stderr});
        try std.testing.expect(!command.succeeded(ran));
        for (wrong) |line| try std.testing.expect(std.mem.find(u8, ran.stderr, line) != null);
        try std.testing.expectEqual(wrong.len, std.mem.count(u8, ran.stderr, "and said it would log"));
        try std.testing.expectEqual(wrong.len, std.mem.count(u8, ran.stderr, "preflight: failed test "));
    }
    try std.testing.expect(std.mem.find(u8, by_hand.stderr, "preflight: 3 failed tests; seed ") != null);
    // Zig's own count of the run: one failed by its status, two by the errors it is told of.
    for ([_]seam.Ran{ built, by_workers }) |ran| {
        errdefer std.debug.print("{s}", .{ran.stderr});
        try std.testing.expect(std.mem.find(u8, ran.stderr, "'sample.test.logs what it said'") == null);
        try std.testing.expect(std.mem.find(u8, ran.stderr, "'sample.test.each input says its own'") == null);
        try std.testing.expect(std.mem.find(u8, ran.stderr, "'sample.test.logs more' logged 2 errors") != null);
    }
}

test "tests of one group never run together, in one binary's workers or in two binaries, a wait past the watchdog's limit is no stall, and one that crashes lets the next go on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", ".tests = step", ".tests = step, .test_timeout = .{ .bound = .{ .limit = .fromSeconds(2), .reason = \"the watchdog under test\" } }");
    const made = "const tests = b.addTest(.{ .root_module = module });\n";
    try edit(a, tmp.dir, "build.zig", made, made ++ "    const second = b.addTest(.{ .name = \"second\", .root_module = b.createModule(.{ .root_source_file = b.path(\"src/second.zig\"), .target = target, .optimize = optimize }) });\n");
    const listed = "    step.dependOn(&b.addRunArtifact(tests).step);\n";
    try edit(a, tmp.dir, "build.zig", listed, listed ++ "    step.dependOn(&b.addRunArtifact(second).step);\n");
    // Each test of the group makes a directory only one can hold: the last of them waits for longer
    // than the watchdog's limit.
    const body =
        \\const std = @import("std");
        \\fn holds() !void {
        \\    try @import("root").aloneIn("the directory");
        \\    const io = std.testing.io;
        \\    const cwd = std.Io.Dir.cwd();
        \\    try cwd.createDir(io, "held", .default_dir);
        \\    try io.sleep(.fromMilliseconds(500), .awake);
        \\    try cwd.deleteDir(io, "held");
        \\}
        \\test "one" {
        \\    try holds();
        \\}
        \\test "two" {
        \\    try holds();
        \\}
        \\test "three" {
        \\    try holds();
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "src/second.zig", .data = body });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = body ++
        \\test "in no other group beside" {
        \\    try @import("root").aloneIn("one");
        \\    try std.testing.expectError(error.InTwoGroups, @import("root").aloneIn("other"));
        \\}
        \\
    });
    const ran = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=4" });
    if (!command.succeeded(ran)) std.debug.print("{s}", .{ran.stderr});
    try std.testing.expect(command.succeeded(ran));
    // One that ends its process holds nothing any more: the crash fails, and the others pass.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = body ++
        \\test "crashes" {
        \\    try @import("root").aloneIn("the directory");
        \\    @panic("in the group");
        \\}
        \\
    });
    const crashed = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=4" });
    errdefer std.debug.print("{s}", .{crashed.stderr});
    try std.testing.expect(!command.succeeded(crashed));
    try std.testing.expect(std.mem.find(u8, crashed.stderr, "in the group") != null);
    for ([_][]const u8{ "PathAlreadyExists", "preflight: watchdog", "JobTimeRanOut" }) |said| try std.testing.expect(std.mem.find(u8, crashed.stderr, said) == null);
}

test "tests whose own watchdog cannot end them are ended by their supervisor as the job's time runs out, and it says so; tests whose turn comes after it are not run, in one line" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const made = "const tests = b.addTest(.{ .root_module = module });\n";
    try edit(a, tmp.dir, "build.zig", made, made ++ "    b.step(\"by-hand\", \"Install the tests\").dependOn(&b.addInstallArtifact(tests, .{ .dest_sub_path = \"by-hand.exe\" }).step);\n");
    // Stopped whole, the watchdog's thread with it.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\test "stops its process" {
        \\    try std.posix.kill(if (builtin.os.tag == .linux) std.os.linux.getpid() else std.c.getpid(), .STOP);
        \\}
        \\test "one" {}
        \\test "two" {}
        \\
    });
    const installed = try buildFixture(a, tmp.dir, &.{ "by-hand", "-Dci-lint=false" });
    if (!command.succeeded(installed)) std.debug.print("{s}", .{installed.stderr});
    try std.testing.expect(command.succeeded(installed));
    const program = try tmp.dir.realPathFileAlloc(io, "zig-out/bin/by-hand.exe", a);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    // Its watchdog's time is over 20 s before the job's (`watchdog.naming_s`), once the test has
    // stopped the process, and the supervisor's 10 s before it.
    try env.put("PREFLIGHT_DEADLINE", try a.print("{d}", .{std.Io.Clock.real.now(io).toSeconds() + 24}));
    const ran = try seam.build(a, io, .{ .argv = &.{program}, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    errdefer std.debug.print("{s}", .{ran.stderr});
    try std.testing.expect(!command.succeeded(ran));
    try std.testing.expect(std.mem.find(u8, ran.stderr, "preflight test runner: the job's time is running out and the tests' process, ") != null);
    try std.testing.expect(std.mem.find(u8, ran.stderr, "it is ended with every process it started\n") != null);
    // Asked for each test as a build asks, the time over from the start: every one is answered, no
    // test's body runs (one would stop the process), and the run fails once, by their count.
    const Client = std.zig.Client.Message;
    var asked: std.Io.Writer.Allocating = .init(a);
    try asked.writer.writeStruct(Client.Header{ .tag = .query_test_metadata, .bytes_len = 0 }, .little);
    for (0..3) |index| {
        try asked.writer.writeStruct(Client.Header{ .tag = .run_test, .bytes_len = @sizeOf(u32) }, .little);
        try asked.writer.writeInt(u32, @intCast(index), .little);
    }
    try asked.writer.writeStruct(Client.Header{ .tag = .exit, .bytes_len = 0 }, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "asked", .data = asked.written() });
    try env.put("PREFLIGHT_DEADLINE", try a.print("{d}", .{std.Io.Clock.real.now(io).toSeconds()}));
    for ([_][]const u8{ "--listen=-", "--listen=- --preflight-workers=2" }) |how| {
        const late = try seam.build(a, io, .{ .argv = &.{ "/bin/sh", "-c", try a.print("exec \"$0\" {s} < asked", .{how}), program }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
        errdefer std.debug.print("{s}: {s}", .{ how, late.stderr });
        try std.testing.expect(!command.succeeded(late));
        try std.testing.expect(std.mem.find(u8, late.stderr, "preflight: 3 tests did not run, sample.test.") != null);
        try std.testing.expect(std.mem.find(u8, late.stderr, " the first: the job's time was up\n") != null);
        try std.testing.expect(std.mem.find(u8, late.stderr, "watchdog") == null);
    }
}

test "an error one test logs fails that test alone, and a fuzz test after it runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Each test writes the names run so far to `ran`: the order the binary ran them in, which
    // its stderr does not keep (the build prints a test's logged errors with the output around
    // them, cut where it reads).
    const ran = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(std.testing.io, ".", a), "ran" });
    var text: std.Io.Writer.Allocating = .init(a);
    try text.writer.print("const std = @import(\"std\");\nvar ran: std.ArrayList(u8) = .empty;\nfn record(name: []const u8) void {{\n    ran.print(std.heap.page_allocator, \"{{s}}\\n\", .{{name}}) catch @panic(\"OOM\");\n    std.Io.Dir.cwd().writeFile(std.testing.io, .{{ .sub_path = \"{f}\", .data = ran.items }}) catch |err| std.debug.panic(\"ran: {{t}}\", .{{err}});\n}}\n", .{std.zig.fmtString(ran)});
    try text.writer.writeAll("test \"logs an error\" {\n    record(\"logs an error\");\n    std.log.err(\"preflight-error-marker\", .{});\n}\n");
    for (0..4) |i| try text.writer.print("test \"fuzzes {d}\" {{\n    record(\"fuzzes {d}\");\n    try std.testing.fuzz({{}}, struct {{\n        fn one(_: void, smith: *std.testing.Smith) anyerror!void {{\n            _ = smith;\n        }}\n    }}.one, .{{}});\n}}\n", .{ i, i });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data = text.written() });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    const first = try errorLogRun(a, tmp.dir, &env, 1);
    if (!std.mem.endsWith(u8, first, "logs an error\n")) return;
    // Seed 1 ran the test that logs last. The runner runs a binary's tests in its shuffle of
    // their indices (order.zig's `shuffle`), and Zig lists the tests in an order of its own: seed
    // 1's run names the index of the test that logs, the last of seed 1's shuffle, and the first
    // seed whose shuffle puts that index elsewhere runs a fuzz test after it.
    var by_first = [_]usize{ 0, 1, 2, 3, 4 };
    test_order.shuffle(1, &by_first);
    const logging = by_first[by_first.len - 1];
    const seed: u32 = for (2..std.math.maxInt(u32)) |candidate| {
        var tests = [_]usize{ 0, 1, 2, 3, 4 };
        test_order.shuffle(@intCast(candidate), &tests);
        if (tests[tests.len - 1] != logging) break @intCast(candidate);
    } else unreachable;
    const second = try errorLogRun(a, tmp.dir, &env, seed);
    if (std.mem.endsWith(u8, second, "logs an error\n")) std.debug.print("seed {d} ran the test that logs last too:\n{s}", .{ seed, second });
    try std.testing.expect(!std.mem.endsWith(u8, second, "logs an error\n"));
}

/// The fixture's tests run with `seed` (the error-log test's) in one process, whose order they
/// share, held to what every such run shows, and the order they ran in, a name a line.
fn errorLogRun(a: std.mem.Allocator, dir: std.Io.Dir, env: *std.process.Environ.Map, seed: u32) ![]const u8 {
    try env.put("PREFLIGHT_TEST_SEED", try a.print("{d}", .{seed}));
    const result = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{ "ci-test", "-Dci-lint=false", "-Dci-workers=1" }), .cwd = .{ .dir = .of(dir) }, .environ_map = env });
    if (command.succeeded(result)) std.log.err("the fixture's tests passed; it printed:\n{s}", .{result.stderr});
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "preflight-error-marker") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "error logs detected") == null);
    // Every test ran to its end; the one that logged is failed for it.
    try std.testing.expect(std.mem.find(u8, result.stderr, "5 pass (5 total); 1 error logs") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "'sample.test.logs an error' logged 1 errors") != null);
    const ran = try seam.packageFile(std.testing.io, dir, "ran", a);
    try std.testing.expectEqual(5, std.mem.count(u8, ran, "\n"));
    return ran;
}

/// Whether Zig's fuzzer runs on this host, as `hardened-fuzz` decides it. Where it does not,
/// the campaign `result` is the step's refusal, by name.
fn fuzzerRan(result: seam.Ran) !bool {
    if (builtin.target.os.tag != .windows and @bitSizeOf(usize) == 64) return true;
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "hardened-fuzz: needs native 64-bit non-Windows Zig fuzzer support") != null);
    return false;
}

test "a fuzz test that skips in the fuzzing build fails the campaign by name instead of being selected forever" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const fuzzes =
        \\const std = @import("std");
        \\test "fuzzes" {
        \\    try std.testing.fuzz({}, struct {
        \\        fn one(_: void, smith: *std.testing.Smith) !void {
        \\            var bytes: [8]u8 = undefined;
        \\            smith.bytes(&bytes);
        \\        }
        \\    }.one, .{});
        \\}
        \\
    ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/hardened.zig", .data = fuzzes });
    const good = try buildFixture(a, tmp.dir, &.{"hardened-fuzz"});
    if (!try fuzzerRan(good)) return;
    if (!command.succeeded(good)) std.debug.print("{s}", .{good.stderr});
    try std.testing.expect(command.succeeded(good));
    // Found a fuzz test unfuzzed, it never reaches the fuzzer in the fuzzing
    // build, so it never spends its share of the campaign.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/hardened.zig", .data = fuzzes ++
        \\test "skips when fuzzing" {
        \\    if (@import("builtin").fuzz) return error.SkipZigTest;
        \\    try std.testing.fuzz({}, struct {
        \\        fn one(_: void, smith: *std.testing.Smith) !void {
        \\            _ = smith;
        \\        }
        \\    }.one, .{});
        \\}
        \\
    });
    const bad = try buildFixture(a, tmp.dir, &.{"hardened-fuzz"});
    try std.testing.expect(!command.succeeded(bad));
    if (std.mem.find(u8, bad.stderr, "preflight: fuzz test hardened.test.skips when fuzzing skipped without calling std.testing.fuzz in the fuzzing build") == null) std.debug.print("{s}", .{bad.stderr});
    try std.testing.expect(std.mem.find(u8, bad.stderr, "preflight: fuzz test hardened.test.skips when fuzzing skipped without calling std.testing.fuzz in the fuzzing build") != null);
}

test "a fuzz input's group tasks on std.testing.io are freed before its leaks are counted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Each input awaits group tasks, as warp's parallel decoders do: a task wakes its
    // awaiter before it frees itself on its worker, so an input's leaks counted while
    // the Io's threads live found tasks still held.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/hardened.zig", .data =
        \\const std = @import("std");
        \\fn nothing() void {}
        \\test "awaits group tasks" {
        \\    try std.testing.fuzz({}, struct {
        \\        fn one(_: void, smith: *std.testing.Smith) !void {
        \\            var bytes: [8]u8 = undefined;
        \\            smith.bytes(&bytes);
        \\            for (0..64) |_| {
        \\                var group: std.Io.Group = .init;
        \\                for (0..4) |_| group.async(std.testing.io, nothing, .{});
        \\                try group.await(std.testing.io);
        \\            }
        \\        }
        \\    }.one, .{});
        \\}
        \\
    });
    const fuzzed = try buildFixture(a, tmp.dir, &.{"hardened-fuzz"});
    if (!try fuzzerRan(fuzzed)) return;
    if (!command.succeeded(fuzzed)) std.debug.print("{s}", .{fuzzed.stderr});
    try std.testing.expect(command.succeeded(fuzzed));
}

test "a fuzz input gives back every block it freed when it ends, so a campaign holds no more for each input it runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Each input notes where its blocks were, each a mapping of its own in the hardened run,
    // and asks the system which of those noted before it are mapped still: msync refuses an
    // address that is not. Another mapping may have taken a few of them since.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/hardened.zig", .data =
        \\const std = @import("std");
        \\const blocks = 64;
        \\var noted: [16 * blocks]usize = undefined;
        \\var count: usize = 0;
        \\test "frees many blocks" {
        \\    try std.testing.fuzz({}, struct {
        \\        fn one(_: void, smith: *std.testing.Smith) !void {
        \\            var bytes: [8]u8 = undefined;
        \\            smith.bytes(&bytes);
        \\            var held: usize = 0;
        \\            for (noted[0..count]) |address| {
        \\                const page: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(address);
        \\                if (std.posix.msync(page[0..std.heap.pageSize()], std.posix.MSF.ASYNC)) |_| held += 1 else |_| {}
        \\            }
        \\            if (held > blocks) {
        \\                std.debug.print("{d} blocks freed by earlier inputs are mapped still\\n", .{held});
        \\                return error.BlocksHeld;
        \\            }
        \\            for (0..blocks) |_| {
        \\                const block = try std.testing.allocator.alloc(u8, 256 * 1024);
        \\                defer std.testing.allocator.free(block);
        \\                if (count == noted.len) continue;
        \\                noted[count] = std.mem.alignBackward(usize, @intFromPtr(block.ptr), std.heap.pageSize());
        \\                count += 1;
        \\            }
        \\        }
        \\    }.one, .{});
        \\}
        \\
    });
    const fuzzed = try buildFixture(a, tmp.dir, &.{"hardened-fuzz"});
    if (!try fuzzerRan(fuzzed)) return;
    if (!command.succeeded(fuzzed)) std.debug.print("{s}", .{fuzzed.stderr});
    try std.testing.expect(command.succeeded(fuzzed));
}

test "the coverage job reports each line and arm the tests ran as run, and each they never reach as not, per file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The probe: classify(20, null, 2) takes the if's then, the switch's else, the for's body
    // and orelse's right; never its else, the 0 prong, the while's body or catch's right, and
    // never calls `never`.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/hardened.zig", .data =
        \\const std = @import("std");
        \\fn classify(x: u32, o: ?u32, e: anyerror!u32) u32 {
        \\    var n: u32 = 0;
        \\    if (x > 10) {
        \\        n += 1;
        \\    } else {
        \\        n += 2;
        \\    }
        \\    switch (x) {
        \\        0 => n += 3,
        \\        else => n += 4,
        \\    }
        \\    while (n < 3) n += 1;
        \\    for (0..2) |_| {
        \\        n += 1;
        \\    }
        \\    n += o orelse 7;
        \\    n += e catch 9;
        \\    return n;
        \\}
        \\fn never() u32 {
        \\    return 1;
        \\}
        \\test "classifies" {
        \\    try std.testing.expectEqual(@as(u32, 16), classify(20, null, 2));
        \\}
        \\
    });
    var env = try std.testing.environ.createMap(a);
    _ = env.swapRemove("GITHUB_STEP_SUMMARY");
    const result = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{"ci-coverage"}), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    // The summary the package's site publishes, in the package.
    const summary = try seam.packageFile(std.testing.io, tmp.dir, ".zig-cache/preflight-pages/coverage.txt", a);
    var report: coverage.Report = .{};
    try coverage.merge(a, &report, summary);
    // The forms other programs read, of the same counts.
    const tracefile = try seam.packageFile(std.testing.io, tmp.dir, "zig-out/coverage/lcov.info", a);
    try std.testing.expectEqual(report.files.count(), std.mem.count(u8, tracefile, "\nSF:"));
    try std.testing.expect(std.mem.find(u8, tracefile, "SF:src/testing/hardened.zig\n") != null);
    const xml = try seam.packageFile(std.testing.io, tmp.dir, "zig-out/coverage/cobertura.xml", a);
    try std.testing.expect(std.mem.find(u8, xml, "filename=\"src/testing/hardened.zig\"") != null);
    const covered = report.files.get("src/testing/hardened.zig") orelse {
        std.debug.print("{s}", .{result.stderr});
        return error.TestExpectedFile;
    };
    // A line ran where any code on it ran (a prong's `0 =>` is the switch's): the else's body
    // and `never`'s are the lines no test reaches.
    for ([_]u32{ 3, 4, 5, 9, 10, 11, 13, 14, 15, 17, 18, 19 }) |line| {
        if (covered.lines.get(line) != true) std.debug.print("line {d}: {?}\n{s}", .{ line, covered.lines.get(line), summary });
        try std.testing.expectEqual(@as(?bool, true), covered.lines.get(line));
    }
    for ([_]u32{ 7, 22 }) |line| try std.testing.expectEqual(@as(?bool, false), covered.lines.get(line));
    // The test's own lines are no line of the package's code.
    for ([_]u32{ 1, 2, 24, 25 }) |line| try std.testing.expectEqual(@as(?bool, null), covered.lines.get(line));
    // Each arm where it starts: the if's then and else, the two prongs, the while's and the
    // for's bodies, orelse's and catch's right.
    const arms = [_]struct { u32, u32, bool }{ .{ 4, 17, true }, .{ 6, 12, false }, .{ 10, 14, false }, .{ 11, 17, true }, .{ 13, 19, false }, .{ 14, 20, true }, .{ 17, 19, true }, .{ 18, 18, false } };
    for (arms) |arm| {
        const got = covered.branches.get(.{ .line = arm[0], .column = arm[1], .ordinal = 0 });
        if (got != arm[2]) std.debug.print("arm {d}:{d}: {?}\n{s}", .{ arm[0], arm[1], got, summary });
        try std.testing.expectEqual(@as(?bool, arm[2]), got);
    }
    try std.testing.expectEqual(arms.len, covered.branches.count());
    try std.testing.expect(std.mem.find(u8, result.stderr, "src/testing/hardened.zig") != null);
}

test "a coverage build runs the tests the package gives preflight alone: no other test of its `test` step, and no source check" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // bay's shape: the tests step `addCi` is given (its `test-ci`) inside a wider `test`, whose
    // other tests are no part of the coverage build: it instruments those it is given.
    const build_zig = try seam.packageFile(std.testing.io, tmp.dir, "build.zig", a);
    const nested = try std.mem.replaceOwned(u8, a, build_zig, "const step = b.step(\"test\", \"Run the sample tests\");", "const step = b.step(\"test-inner\", \"Run the sample tests\");\n    b.step(\"test\", \"Run the sample tests and more\").dependOn(step);\n    const outer = b.addTest(.{ .name = \"outer\", .root_module = b.createModule(.{ .root_source_file = b.path(\"src/outer.zig\"), .target = target, .optimize = optimize }) });\n    b.top_level_steps.get(\"test\").?.step.dependOn(&b.addRunArtifact(outer).step);");
    try std.testing.expect(!std.mem.eql(u8, build_zig, nested));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/outer.zig", .data = "test \"outer\" {\n    return error.RunOutsideTheTestsGiven;\n}\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data = nested });
    // A source check that fails wherever it runs: a file zig fmt would change.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/unformatted.zig", .data = "pub   const x = 1;\n" });
    var env = try std.testing.environ.createMap(a);
    _ = env.swapRemove("GITHUB_STEP_SUMMARY");
    // The coverage build compiles its tests from the tree `preflight instrument` writes as it
    // runs: a source check there refused those roots (GeneratedTestRootUnavailable), and any
    // other ran a second time in the coverage job.
    const result = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{"ci-coverage"}), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "GeneratedTestRootUnavailable") == null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "unformatted.zig") == null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "RunOutsideTheTestsGiven") == null);
    // The package's own build still holds its tests to the source checks.
    const checked = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{ "test", "-Dci-lint=false" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    try std.testing.expect(!command.succeeded(checked));
    try std.testing.expect(std.mem.find(u8, checked.stderr, "unformatted.zig") != null);
}

test "a coverage build compiles a test its coverage leg never runs with the plain runner: a ThreadSanitizer step's binary that `check` compiles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // warp's shape: its ThreadSanitizer step's tests are a
    // binary of their own, outside the tests and the fuzzed step, and `check` compiles them. The
    // coverage leg's build gave every test the runner that dumps counters, and instrumented only
    // those its roots reach: this one compiled with no counters module (runner.zig's
    // `@import("preflight_coverage")`), and preflight's own `check`, which analyzes that build,
    // failed.
    try edit(a, tmp.dir, "build.zig", ".tsan_step = \"profile-tests\"", ".tsan_step = \"concurrent\"");
    const check_line = "b.step(\"check\", \"Compile the sample\").dependOn(&tests.step);\n";
    try edit(a, tmp.dir, "build.zig", check_line, check_line ++
        \\    const concurrent = b.addTest(.{ .name = "concurrent", .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/concurrent.zig"), .target = target, .optimize = optimize }) });
        \\    b.step("concurrent", "Run the tests whose work threads share").dependOn(&b.addRunArtifact(concurrent).step);
        \\    b.top_level_steps.get("check").?.step.dependOn(&concurrent.step);
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/concurrent.zig", .data = "test \"shared\" {\n    try @import(\"std\").testing.expect(true);\n}\n" });
    const result = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dci-coverage=true", "-Dci-lint=false" });
    if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(std.mem.find(u8, result.stderr, "no module named 'preflight_coverage'") == null);
    try std.testing.expect(command.succeeded(result));
}

test "a test whose root a step writes as the build runs is refused by the lint by name: the test and the step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const build_zig = try seam.packageFile(std.testing.io, tmp.dir, "build.zig", a);
    const anchor = "    step.dependOn(&b.addRunArtifact(tests).step);\n";
    const written = try std.mem.replaceOwned(u8, a, build_zig, anchor, anchor ++
        \\    const writes = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "--stdin" });
        \\    writes.setName("write the generated root");
        \\    writes.setStdIn(.{ .bytes = "test \"generated\" {}\n" });
        \\    const generated = b.addTest(.{ .name = "generated", .root_module = b.createModule(.{ .root_source_file = writes.captureStdOut(.{}), .target = target, .optimize = optimize }) });
        \\    step.dependOn(&b.addRunArtifact(generated).step);
        \\
    );
    try std.testing.expect(!std.mem.eql(u8, build_zig, written));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data = written });
    const formatted = try seam.build(a, std.testing.io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon", "src", "ci" }, .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(formatted.term == .exited and formatted.term.exited == 0);
    const result = try buildFixture(a, tmp.dir, &.{ "lint", "-Dci-lint=false" });
    try std.testing.expect(!command.succeeded(result));
    if (std.mem.find(u8, result.stderr, "the test generated's root") == null or std.mem.find(u8, result.stderr, "is written by the step `write the generated root` as the build runs") == null) {
        std.debug.print("{s}", .{result.stderr});
        return error.TestExpectedNamedRefusal;
    }
    try std.testing.expect(std.mem.find(u8, result.stderr, "GeneratedTestRootUnavailable") == null);
}

test "a coverage build compiles a branch where Zig evaluates at compile time by syntax, a declaration's type, `@call`'s modifier or an assembly template, and counts the arms of one beside `++` that runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // shuttle's shapes: an `if` as a local's type (src/Pool.zig:128) and in
    // an assembly template (src/arch/aarch64.zig:94); reactor's: as `@call`'s
    // modifier, a local used only further along the call (src/runtime/slots.zig:188, 197). A
    // counter there was refused, "redundant '@inComptime' in comptime scope", and with it the
    // local as unused.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/hardened.zig", .data =
        \\const std = @import("std");
        \\fn width(comptime wide: bool, x: u32) u32 {
        \\    var v: if (wide) u32 else u8 = @intCast(x);
        \\    v += 1;
        \\    const tag = "w" ++ (if (wide) "ide" else "ord");
        \\    return @as(u32, v) + @as(u32, tag.len) + @import("call.zig").called(wide);
        \\}
        \\const at_compile_time = width(true, 1);
        \\test "widths" {
        \\    @import("barrier.zig").barrier(true);
        \\    try std.testing.expectEqual(@as(u32, 7), width(true, 1));
        \\    try std.testing.expectEqual(at_compile_time, width(false, 1));
        \\}
        \\
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/barrier.zig", .data =
        \\pub fn barrier(comptime wide: bool) void {
        \\    asm volatile ("" ++ (if (wide) "" else ""));
        \\}
        \\
    });
    // reactor's, in a file of its own, as Zig names a file's first refusal alone.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/call.zig", .data =
        \\pub fn called(comptime wide: bool) u32 {
        \\    const inner = one;
        \\    return @call(if (wide) .always_inline else .auto, inner, .{});
        \\}
        \\fn one() u32 {
        \\    return 1;
        \\}
        \\
    });
    var env = try std.testing.environ.createMap(a);
    _ = env.swapRemove("GITHUB_STEP_SUMMARY");
    const result = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{"ci-coverage"}), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    const summary = try seam.packageFile(std.testing.io, tmp.dir, ".zig-cache/preflight-pages/coverage.txt", a);
    var report: coverage.Report = .{};
    try coverage.merge(a, &report, summary);
    for ([_][]const u8{ "src/testing/call.zig", "src/testing/barrier.zig" }) |path| {
        const file = report.files.get(path) orelse return error.TestExpectedFile;
        try std.testing.expectEqual(0, file.branches.count());
    }
    const covered = report.files.get("src/testing/hardened.zig") orelse {
        std.debug.print("{s}", .{result.stderr});
        return error.TestExpectedFile;
    };
    // The body ran; the arms of the local's type are no arm of the run's, and those beside `++`,
    // which Zig evaluates where the function runs, are, each having run.
    for ([_]u32{ 3, 4, 5, 6 }) |line| try std.testing.expectEqual(@as(?bool, true), covered.lines.get(line));
    try std.testing.expectEqual(2, covered.branches.count());
    for (covered.branches.keys(), covered.branches.values()) |arm, ran| {
        try std.testing.expectEqual(5, arm.line);
        try std.testing.expect(ran);
    }
}

test "a coverage build compiles a loop that takes the whole default branch quota, at compile time and unrolled at run time: a counter costs none of it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // aegis's shapes: a function a test calls at compile time
    // (src/chosen.zig:220) and an inline one that unrolls a loop (src/state/machine.zig:29). 999
    // times round is the most the default 1000 branches take in either, called by a function that
    // does no more, so one more anywhere in a loop is refused: "evaluation exceeded 1000 backwards branches".
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/hardened.zig", .data =
        \\const std = @import("std");
        \\fn evens(limit: u32) u32 {
        \\    var found: u32 = 0;
        \\    var i: u32 = 0;
        \\    while (i < limit) : (i += 1) {
        \\        if (i % 2 == 0) found += 1;
        \\    }
        \\    return found;
        \\}
        \\inline fn folded(x: u32) u32 {
        \\    var sum = x;
        \\    inline for (0..999) |i| {
        \\        if (i % 2 == 0) sum +%= 1 else sum -%= 1;
        \\    }
        \\    return sum;
        \\}
        \\fn unrolled(x: u32) u32 {
        \\    return folded(x);
        \\}
        \\const at_compile_time = evens(999);
        \\test "loops" {
        \\    try std.testing.expectEqual(at_compile_time, evens(999));
        \\    try std.testing.expectEqual(@as(u32, 2), unrolled(1));
        \\}
        \\
    });
    var env = try std.testing.environ.createMap(a);
    _ = env.swapRemove("GITHUB_STEP_SUMMARY");
    const result = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{"ci-coverage"}), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    const summary = try seam.packageFile(std.testing.io, tmp.dir, ".zig-cache/preflight-pages/coverage.txt", a);
    var report: coverage.Report = .{};
    try coverage.merge(a, &report, summary);
    const covered = report.files.get("src/testing/hardened.zig") orelse {
        std.debug.print("{s}", .{result.stderr});
        return error.TestExpectedFile;
    };
    // Both loops' bodies are counted where they ran.
    for ([_]u32{ 6, 13 }) |line| try std.testing.expectEqual(@as(?bool, true), covered.lines.get(line));
}

test "a fuzz test two test runs of one campaign hold is named before the fuzzers contend for its corpus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The fuzz step's binary and a second one of the same root with one more import:
    // both fuzz the module's fuzz test. A second binary alike to the first (the same
    // root and imports) is not compiled at all (`hardened.fuzzFilters`), so this one
    // differs by an import.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/hardened.zig", .data =
        \\const std = @import("std");
        \\test "fuzzes twice" {
        \\    try std.testing.fuzz({}, struct {
        \\        fn one(_: void, smith: *std.testing.Smith) !void {
        \\            var bytes: [8]u8 = undefined;
        \\            smith.bytes(&bytes);
        \\        }
        \\    }.one, .{});
        \\}
        \\
    });
    const run_line = "profile_step.dependOn(&b.addRunArtifact(profile).step);\n";
    try edit(a, tmp.dir, "build.zig", run_line, run_line ++
        \\    const again = b.createModule(.{ .root_source_file = profile.root_module.root_source_file, .target = profile.root_module.resolved_target, .optimize = profile.root_module.optimize });
        \\    again.addImport("cases", b.createModule(.{ .root_source_file = b.path("src/testing/cases.zig") }));
        \\    profile_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = again, .name = "again" })).step);
        \\
    );
    const twice = try buildFixture(a, tmp.dir, &.{"hardened-fuzz"});
    if (!try fuzzerRan(twice)) return;
    try std.testing.expect(!command.succeeded(twice));
    if (std.mem.find(u8, twice.stderr, "preflight: fuzz test hardened.test.fuzzes twice runs twice in this campaign") == null) std.debug.print("{s}", .{twice.stderr});
    try std.testing.expect(std.mem.find(u8, twice.stderr, "preflight: fuzz test hardened.test.fuzzes twice runs twice in this campaign") != null);
    try std.testing.expect(std.mem.find(u8, twice.stderr, "is in use by another fuzzer") == null);
}

test "a fuzzing build runs each binary that compiles otherwise than another of its root: one whose options differ below what the root imports is no copy, and one alike all through is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/pkg.zig", .data = "pub const http = @import(\"build_options\").http;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/configured.zig", .data =
        \\const std = @import("std");
        \\const pkg = @import("pkg");
        \\test "fuzzes as configured" {
        \\    if (!pkg.http) return error.RanWithoutHttp;
        \\    try std.testing.fuzz({}, struct {
        \\        fn one(_: void, smith: *std.testing.Smith) !void {
        \\            var bytes: [8]u8 = undefined;
        \\            smith.bytes(&bytes);
        \\        }
        \\    }.one, .{});
        \\}
        \\
    });
    // Two binaries of one root and one import, each made anew, that import's options its own.
    const run_line = "profile_step.dependOn(&b.addRunArtifact(profile).step);\n";
    const both = "[_]bool{ true, false }";
    try edit(a, tmp.dir, "build.zig", run_line, run_line ++ "    for (" ++ both ++ ", 1..) |http, n| {\n" ++
        \\        const configured = b.addOptions();
        \\        configured.addOption(bool, "http", http);
        \\        const pkg = b.createModule(.{ .root_source_file = b.path("src/testing/pkg.zig") });
        \\        pkg.addOptions("build_options", configured);
        \\        const compiled = b.addTest(.{ .name = b.fmt("configured-{d}", .{n}), .root_module = b.createModule(.{ .root_source_file = b.path("src/testing/configured.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "pkg", .module = pkg }} }) });
        \\        profile_step.dependOn(&b.addRunArtifact(compiled).step);
        \\    }
        \\
    );
    const argv: []const []const u8 = &.{ "profile-tests", "-Dci-fuzzing=true", "-Dci-lint=false", "--summary", "all" };
    const apart = try buildFixture(a, tmp.dir, argv);
    if (std.mem.find(u8, apart.stderr, "RanWithoutHttp") == null) std.debug.print("{s}\n", .{apart.stderr});
    try std.testing.expect(!command.succeeded(apart));
    try std.testing.expect(std.mem.find(u8, apart.stderr, "RanWithoutHttp") != null);
    // Given one option's value, the two are one build, though each has an options step of its own.
    try edit(a, tmp.dir, "build.zig", both, "[_]bool{ true, true }");
    const alike = try buildFixture(a, tmp.dir, argv);
    if (!command.succeeded(alike) or std.mem.find(u8, alike.stderr, "configured-2") != null) std.debug.print("{s}\n", .{alike.stderr});
    try std.testing.expect(command.succeeded(alike));
    try std.testing.expect(std.mem.find(u8, alike.stderr, "configured-1") != null);
    try std.testing.expect(std.mem.find(u8, alike.stderr, "configured-2") == null);
}

test "a campaign longer than its budget ends before the job's deadline and passes with its run count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    if (builtin.target.os.tag == .windows or @bitSizeOf(usize) != 64) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/hardened.zig", .data =
        \\const std = @import("std");
        \\test "fuzzes without end" {
        \\    try std.testing.fuzz({}, struct {
        \\        fn one(_: void, smith: *std.testing.Smith) !void {
        \\            var bytes: [8]u8 = undefined;
        \\            smith.bytes(&bytes);
        \\        }
        \\    }.one, .{});
        \\}
        \\
    });
    // The campaign's build compiled first, within the fixture's own limit, so that the bounded
    // campaign below spends its budget fuzzing.
    const warm = try buildFixture(a, tmp.dir, &.{"hardened-fuzz"});
    if (!command.succeeded(warm)) std.debug.print("{s}", .{warm.stderr});
    try std.testing.expect(command.succeeded(warm));
    // Runs no budget reaches: the campaign ends at its deadline, not at its count.
    try edit(a, tmp.dir, "build.zig", ".fuzz_iterations = 1000", ".fuzz_iterations = 1_000_000_000_000");
    // The edited build script compiled before the deadline's clock starts: the bounded run and
    // the campaign's own build both configure from it, and its compile on a loaded machine took
    // the 10 s of fuzzing below before the fuzzer ran an input (the suite's gate on 77eba8f).
    const configured = try buildFixture(a, tmp.dir, &.{"--list-steps"});
    if (!command.succeeded(configured)) std.debug.print("{s}", .{configured.stderr});
    try std.testing.expect(command.succeeded(configured));
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    // The job's deadline: the campaign's end, and 10 s of fuzzing before it.
    const fuzzing: i64 = 10;
    const started = @divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s);
    const deadline = started + @as(i64, @intCast(campaign.ending_margin.raw() / std.time.ms_per_s)) + fuzzing;
    try env.put("PREFLIGHT_DEADLINE", try a.print("{d}", .{deadline}));
    const bounded = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{"hardened-fuzz"}), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    const ended = @divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s);
    if (!command.succeeded(bounded)) std.debug.print("{s}", .{bounded.stderr});
    try std.testing.expect(command.succeeded(bounded));
    const said = "fuzz campaign: ended at the job's deadline after ";
    const at = std.mem.find(u8, bounded.stderr, said) orelse return error.TestExpectedDeadlineEnd;
    const count = bounded.stderr[at + said.len ..];
    const runs = try std.fmt.parseInt(u64, count[0 .. std.mem.findScalar(u8, count, ' ') orelse count.len], 10);
    try std.testing.expect(runs > 0);
    // Ended before the job's deadline, where the gate's bound would have killed it.
    if (ended >= deadline) std.debug.print("the campaign ended {d} s past the job's deadline\n", .{ended - deadline});
    try std.testing.expect(ended < deadline);
    // A test that fails before it fuzzes: Zig fuzzes the other all the same, and the deadline
    // comes before its build has failed.
    const fuzzes = try seam.packageFile(io, tmp.dir, "src/testing/hardened.zig", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/testing/hardened.zig", .data = try std.mem.concat(a, u8, &.{
        fuzzes,
        \\var ready = false;
        \\test "fails before it fuzzes" {
        \\    if (!ready) return error.SetupFailed;
        \\    try std.testing.fuzz({}, struct {
        \\        fn one(_: void, _: *std.testing.Smith) !void {}
        \\    }.one, .{});
        \\}
        \\
    }) });
    const compiled = try buildFixture(a, tmp.dir, &.{ "hardened-fuzz", "-Dci-compile-only=true" });
    if (!command.succeeded(compiled)) std.debug.print("{s}", .{compiled.stderr});
    try std.testing.expect(command.succeeded(compiled));
    const again = @divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s);
    try env.put("PREFLIGHT_DEADLINE", try a.print("{d}", .{again + @as(i64, @intCast(campaign.ending_margin.raw() / std.time.ms_per_s)) + fuzzing}));
    const failed = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{"hardened-fuzz"}), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    const why = "fuzz campaign: the build of profile-tests failed before it fuzzed";
    if (command.succeeded(failed) or std.mem.find(u8, failed.stderr, why) == null) std.debug.print("{s}", .{failed.stderr});
    try std.testing.expect(!command.succeeded(failed));
    try std.testing.expect(std.mem.find(u8, failed.stderr, why) != null);
}

test "the fuzz job fails on an input the fuzzer finds failing, and keeps it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (builtin.target.os.tag == .windows or @bitSizeOf(usize) != 64) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Known bad: nearly every input fails, so the first session finds one.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/hardened.zig", .data =
        \\const std = @import("std");
        \\test "fails on most inputs" {
        \\    try std.testing.fuzz({}, struct {
        \\        fn one(_: void, smith: *std.testing.Smith) !void {
        \\            var bytes: [1]u8 = undefined;
        \\            smith.bytes(&bytes);
        \\            if (bytes[0] != 0xaa) return error.SeededBadInput;
        \\        }
        \\    }.one, .{});
        \\}
        \\
    });
    var env = try std.testing.environ.createMap(a);
    try env.put("PREFLIGHT_FUZZ_MINUTES", "1");
    const bad = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{"ci-fuzz"}), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    try std.testing.expect(!command.succeeded(bad));
    // shakedown-fuzz writes the failing input of a std.testing.fuzz test as a finding, as it
    // does a property's (since b168f3a), and the job prints it.
    if (std.mem.find(u8, bad.stderr, "ci-fuzz: 1 finding(s) in session 1; ") == null) std.debug.print("{s}", .{bad.stderr});
    try std.testing.expect(std.mem.find(u8, bad.stderr, "ci-fuzz: 1 finding(s) in session 1; ") != null);
    // In the store the hosted job keeps as an artifact, under the package's name.
    const name = std.Io.Dir.path.basename(try tmp.dir.realPathFileAlloc(std.testing.io, ".", a));
    try tmp.dir.access(std.testing.io, try std.Io.Dir.path.join(a, &.{ ".zig-cache/preflight-fuzz", name, "findings/fails-on-most-inputs.txt" }), .{});
}

/// The fixture with a `feature` option (on by default) that its tests read, and a test that does
/// not compile without it: a configuration of the package's own that only its own compile sees.
fn featureFixture(a: std.mem.Allocator, dir: std.Io.Dir, workflow: []const u8) !void {
    try fixture(a, dir);
    try edit(a, dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n", "    const feature = b.option(bool, \"feature\", \"The optional feature\") orelse true;\n    const config = b.addOptions();\n    config.addOption(bool, \"feature\", feature);\n    module.addOptions(\"config\", config);\n    const tests = b.addTest(.{ .root_module = module });\n");
    const text = try seam.packageFile(std.testing.io, dir, "src/sample.zig", a);
    try dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ text, "\ntest \"rots without the feature\" {\n    comptime if (!@import(\"config\").feature) @compileError(\"this test rotted without the feature\");\n}\n" }) });
    try dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = workflow });
}

test "a test that breaks only under a configuration's option fails the package's check in that configuration, as its ci job runs it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workflow = "{\"configurations\": [{\"name\": \"default\", \"options\": {\"feature\": true}}, {\"name\": \"no-feature\", \"options\": {\"feature\": false}}]}";
    try featureFixture(a, tmp.dir, workflow);
    const planner = @import("matrix.zig");
    const inputs: planner.Inputs = .{ .config = try src.parseValue(a, workflow), .facts = .{ .policy = .adapt, .zig = "0.17.0", .fuzzed = false, .sdk_targets = &.{} } };
    for ([_][]const u8{ "default", "no-feature" }) |name| {
        const job = for (try planner.plan(a, inputs, .ci)) |each| {
            if (std.mem.eql(u8, each.name, try a.print("check ({s})", .{name}))) break each;
        } else return error.TestUnexpectedResult;
        var args: std.ArrayList([]const u8) = .empty;
        try args.append(a, job.step);
        var words = std.mem.tokenizeScalar(u8, job.args, ' ');
        while (words.next()) |word| try args.append(a, word);
        const result = try buildFixture(a, tmp.dir, args.items);
        if (std.mem.eql(u8, name, "default")) {
            if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
            try std.testing.expect(command.succeeded(result));
        } else {
            try std.testing.expect(!command.succeeded(result));
            if (std.mem.find(u8, result.stderr, "this test rotted without the feature") == null) std.debug.print("{s}", .{result.stderr});
            try std.testing.expect(std.mem.find(u8, result.stderr, "this test rotted without the feature") != null);
        }
    }
}

// An option's value no configuration gives and no build compiled rots unseen: a package's
// `check` compiles each value of each of its boolean and enum options once, so the third tag of
// an enum fails it, named, as the planned options job (`ci-options`) runs it, and no other.
test "check compiles each value of the package's options, and fails naming an option value that does not compile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n", "    const mode = b.option(enum { fast, small, broken }, \"mode\", \"How the sample runs\") orelse .fast;\n    const config = b.addOptions();\n    config.addOption(@TypeOf(mode), \"mode\", mode);\n    module.addOptions(\"config\", config);\n    const tests = b.addTest(.{ .root_module = module });\n");
    const text = try seam.packageFile(io, tmp.dir, "src/sample.zig", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = try std.mem.concat(a, u8, &.{ text, "\ntest \"rots in the broken mode\" {\n    comptime if (@import(\"config\").mode == .broken) @compileError(\"this test rotted in the broken mode\");\n}\n" }) });
    // A configuration gives `small`; `fast` and `broken` are left to the compile of each value.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"configurations\": [{\"name\": \"small\", \"options\": {\"mode\": \"small\"}}]}" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    // The nested builds share the fixtures' cache, as the lint's do.
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    // As the planned job runs it: the cross targets are the release tier's, and only the
    // options job (`ci-options`) compiles the values.
    try env.put("PREFLIGHT_PLANNED", "true");
    const planned = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "check", "-Dmode=small" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(planned)) std.debug.print("{s}", .{planned.stderr});
    try std.testing.expect(command.succeeded(planned));
    const chosen = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-options", "-Dmode=small" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    try std.testing.expect(!command.succeeded(chosen));
    for ([_][]const u8{ "this test rotted in the broken mode", "preflight: check -Dmode=broken: failed", "preflight: 1 of 2 builds failed" }) |said| if (std.mem.find(u8, chosen.stderr, said) == null) {
        std.debug.print("expected check to say:\n{s}\nstderr:\n{s}\n", .{ said, chosen.stderr });
        return error.TestUnexpectedResult;
    };
    // Dealt into two jobs, each compiles its part alone, by the values' measured seconds: the
    // broken value, the longer, is the first part's, and the second's compiles `fast` alone
    // and passes.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/preflight.lock.json", .data = "{\"schema_version\": 1, \"measured\": {\"options_seconds\": {\"mode=broken\": 10, \"mode=fast\": 1}}}" });
    const Part = struct { part: []const u8, fails: bool, says: []const []const u8 };
    for ([_]Part{
        .{ .part = "1/2", .fails = true, .says = &.{ "preflight: options part 1/2: 1 of 2 values", "preflight: check -Dmode=broken: failed", "preflight: 1 of 1 builds failed" } },
        .{ .part = "2/2", .fails = false, .says = &.{"preflight: options part 2/2: 1 of 2 values"} },
    }) |each| {
        const ran = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-options", "-Dmode=small", "-Dci-lint=false", try a.print("-Dci-options-part={s}", .{each.part}) }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
        try std.testing.expectEqual(each.fails, !command.succeeded(ran));
        for (each.says) |said| if (std.mem.find(u8, ran.stderr, said) == null) {
            std.debug.print("expected part {s} to say:\n{s}\nstderr:\n{s}\n", .{ each.part, said, ran.stderr });
            return error.TestUnexpectedResult;
        };
        if (!each.fails) try std.testing.expect(std.mem.find(u8, ran.stderr, "-Dmode=broken") == null);
    }
    // A value measured past a ci job alone: the ci tier's job leaves it, as its plan does, and
    // compiles the other; the release tier's compiles it.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/preflight.lock.json", .data = "{\"schema_version\": 1, \"measured\": {\"options_seconds\": {\"mode=broken\": 500, \"mode=fast\": 1}}}" });
    const in_ci = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-options", "-Dmode=small", "-Dci-lint=false", "-Dci-options-tier=ci" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(in_ci)) std.debug.print("{s}", .{in_ci.stderr});
    try std.testing.expect(command.succeeded(in_ci));
    try std.testing.expect(std.mem.find(u8, in_ci.stderr, "preflight: options in the ci tier: 1 of 2 values, the others past its options job alone") != null);
    try std.testing.expect(std.mem.find(u8, in_ci.stderr, "-Dmode=broken") == null);
    // The value the package leaves out, with its reason, no build gives.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"configurations\": [{\"name\": \"small\", \"options\": {\"mode\": \"small\"}}], \"option_values\": {\"exclude\": {\"mode=broken\": \"it rotted\"}}}" });
    const without = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "ci-options", "-Dmode=small", "-Dci-lint=false" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(without)) std.debug.print("{s}", .{without.stderr});
    try std.testing.expect(command.succeeded(without));
    try std.testing.expect(std.mem.find(u8, without.stderr, "-Dmode=broken") == null);
}

test "a configuration naming an option the package does not declare fails its check, naming the configuration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try featureFixture(a, tmp.dir, "{\"configurations\": [{\"name\": \"typo\", \"options\": {\"featur\": false}}]}");
    const result = try buildFixture(a, tmp.dir, &.{"check"});
    try std.testing.expect(!command.succeeded(result));
    if (std.mem.find(u8, result.stderr, "configuration typo: the package declares no option featur") == null) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(std.mem.find(u8, result.stderr, "configuration typo: the package declares no option featur") != null);
    // A value of another type than its option's, named likewise.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{\"configurations\": [{\"name\": \"wrong\", \"options\": {\"feature\": \"no\"}}]}" });
    const wrong = try buildFixture(a, tmp.dir, &.{"check"});
    try std.testing.expect(!command.succeeded(wrong));
    try std.testing.expect(std.mem.find(u8, wrong.stderr, "configuration wrong: option feature is a bool") != null);
    // And a name two share, whose consumers would be written to one directory.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{\"configurations\": [{\"name\": \"neither\"}, {\"name\": \"Neither\", \"options\": {\"feature\": false}}]}" });
    const shared = try buildFixture(a, tmp.dir, &.{"check"});
    try std.testing.expect(!command.succeeded(shared));
    try std.testing.expect(std.mem.find(u8, shared.stderr, "configuration Neither has the name of an earlier one, neither: each has its own, case apart") != null);
}

test "a configuration's modules are its options' own: one the default build does not export is checked by that configuration's consumer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // strand's strand_schema: a module the package exports only with an option the default leaves off.
    try fixture(a, tmp.dir);
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n",
        \\    if (b.option(bool, "schema", "The schema module") orelse false) _ = b.addModule("sample_schema", .{ .root_source_file = b.path("src/schema.zig") });
        \\    const tests = b.addTest(.{ .root_module = module });
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "src/schema.zig", .data = "pub const fields: u32 = 3;\n" });
    try edit(a, tmp.dir, "ci/layers.zig", "&.{\"src/sample.zig\"} }", "&.{ \"src/sample.zig\", \"src/schema.zig\" } }");
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"configurations\": [{\"name\": \"plain\"}, {\"name\": \"schema\", \"options\": {\"schema\": true}, \"modules\": [\"preflight_sample\", \"sample_schema\"]}]}" });
    const built = try buildFixture(a, tmp.dir, &.{"check-consumer"});
    if (!command.succeeded(built)) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(command.succeeded(built));
    // A module the configuration's own build lacks fails there, by name.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"configurations\": [{\"name\": \"plain\"}, {\"name\": \"schema\", \"options\": {\"schema\": true}, \"modules\": [\"preflight_sample\", \"sample_shcema\"]}]}" });
    const misspelt = try buildFixture(a, tmp.dir, &.{"check-consumer"});
    try std.testing.expect(!command.succeeded(misspelt));
    if (std.mem.find(u8, misspelt.stderr, "sample_shcema") == null) std.debug.print("{s}\n", .{misspelt.stderr});
    try std.testing.expect(std.mem.find(u8, misspelt.stderr, "sample_shcema") != null);
    // A configuration of no options is this build: a module it does not export fails as it configures.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"configurations\": [{\"name\": \"plain\", \"modules\": [\"sample_schema\"]}]}" });
    const plain = try buildFixture(a, tmp.dir, &.{"check-consumer"});
    try std.testing.expect(!command.succeeded(plain));
    try std.testing.expect(std.mem.find(u8, plain.stderr, "configuration plain: the package exports no module \"sample_schema\"") != null);
}

test "a dispatched run compares the branch with main, so a docs-only last commit keeps the gate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "upstream/src");
    var upstream = try tmp.dir.openDir(io, "upstream", .{});
    defer upstream.close(io);
    try upstream.writeFile(io, .{ .sub_path = "src/value.zig", .data = "pub const x = 1;\n" });
    try fixtureGit(a, upstream, &.{ "init", "-b", "main" });
    try fixtureGit(a, upstream, &.{ "add", "src" });
    try fixtureGit(a, upstream, &.{ "commit", "-m", "Main" });
    try fixtureGit(a, tmp.dir, &.{ "clone", "-q", "upstream", "work" });
    var work = try tmp.dir.openDir(io, "work", .{});
    defer work.close(io);
    try fixtureGit(a, work, &.{ "switch", "-c", "wave" });
    try work.writeFile(io, .{ .sub_path = "src/value.zig", .data = "pub const x = 2;\n" });
    try fixtureGit(a, work, &.{ "commit", "-am", "Code" });
    try work.writeFile(io, .{ .sub_path = "README.md", .data = "# value\n" });
    try fixtureGit(a, work, &.{ "add", "README.md" });
    try fixtureGit(a, work, &.{ "commit", "-m", "Docs" });
    var env = try std.testing.environ.createMap(a);
    try withoutUserGit(&env);
    const c: src.Context = .{ .a = a, .io = io, .dir = .of(work), .environ_map = &env };
    // The last commit alone is documentation; the branch is not.
    try std.testing.expect(try paths.run(c, "HEAD^"));
    try std.testing.expect(!try paths.run(c, null));
    try fixtureGit(a, work, &.{ "switch", "-c", "notes", "origin/main" });
    try work.writeFile(io, .{ .sub_path = "README.md", .data = "# notes\n" });
    try fixtureGit(a, work, &.{ "add", "README.md" });
    try fixtureGit(a, work, &.{ "commit", "-m", "Notes" });
    try std.testing.expect(try paths.run(c, null));
    try std.testing.expect(!try paths.run(c, "no-such-base"));
}

test "structure runner reads the namespaces' re-exports from ci/layers.zig" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const layers = try tmp.dir.readFileAlloc(io, "ci/layers.zig", a, .limited(1024 * 1024));
    const declared = try std.mem.concat(a, u8, &.{ layers, "pub const reexports = .{.{ .from = \"src/sample.zig\", .to = \"src/sample/part.zig\" }};\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/layers.zig", .data = declared });
    const stale = try run(a, tmp.dir);
    try std.testing.expect(stale.term == .exited and stale.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, stale.stderr, "imports: reexports: src/sample.zig -> src/sample/part.zig: no such import") != null);
}

const bench_build =
    \\const std = @import("std");
    \\const preflight = @import("preflight");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const optimize = b.standardOptimizeOption(.{});
    \\    const module = b.addModule("preflight_sample", .{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
    \\    const step = b.step("test", "Run the sample tests");
    \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    \\    preflight.addCi(b, b, .{ .tests = step, .bench = BENCH });
    \\}
    \\
    \\const imports_hook: preflight.Bench.Imports = .{ .make = imports };
    \\fn imports(_: *const preflight.Bench.Imports, b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
    \\    const module = b.createModule(.{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
    \\    return b.allocator.dupe(std.Build.Module.Import, &.{.{ .name = "preflight_sample", .module = module }}) catch @panic("OOM");
    \\}
    \\
;

test "the bench contract: ReleaseFast under zig-out/bench, and each program run once by the tests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.createDirPath(io, "bench");
    const program = "const std = @import(\"std\");\nconst sample = @import(\"preflight_sample\");\npub fn main(init: std.process.Init) !void {\n    const args = try init.minimal.args.toSlice(init.arena.allocator());\n    if (args.len > 1 and !std.mem.eql(u8, args[1], \"--smoke\")) return error.UnknownArgument;\n    _ = sample;\n}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "bench/tick.zig", .data = program });
    // A bench/ directory the build gives no programs fails the tests by name.
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, bench_build, "BENCH", "null") });
    const missing = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    try std.testing.expect(!command.succeeded(missing));
    try std.testing.expect(std.mem.find(u8, missing.stderr, "bench/: give addCi its .bench") != null);
    const given = ".{ .programs = &.{.{ .name = \"tick\", .source = \"bench/tick.zig\" }}, .imports = &imports_hook, .target = target, .optimize = optimize }";
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, bench_build, "BENCH", given) });
    const tested = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    if (!command.succeeded(tested)) std.debug.print("{s}\n", .{tested.stderr});
    try std.testing.expect(command.succeeded(tested));
    const timed = try buildFixture(a, tmp.dir, &.{"bench"});
    if (!command.succeeded(timed)) std.debug.print("{s}\n", .{timed.stderr});
    try std.testing.expect(command.succeeded(timed));
    try tmp.dir.access(io, if (builtin.target.os.tag == .windows) "zig-out/bench/tick.exe" else "zig-out/bench/tick", .{});
    // A program's claim of memory reaches its compile: Zig refuses a claim past the build's.
    const claimed = ".{ .programs = &.{.{ .name = \"tick\", .source = \"bench/tick.zig\", .max_rss = 3 << 30 }}, .imports = &imports_hook, .target = target, .optimize = optimize }";
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, bench_build, "BENCH", claimed) });
    const over = try buildFixture(a, tmp.dir, &.{ "bench-build", "--maxrss", "1G" });
    try std.testing.expect(!command.succeeded(over));
    if (std.mem.find(u8, over.stderr, "tick") == null or std.mem.find(u8, over.stderr, "declares an upper bound of 3221225472 bytes of memory") == null) std.debug.print("{s}\n", .{over.stderr});
    try std.testing.expect(std.mem.find(u8, over.stderr, "declares an upper bound of 3221225472 bytes of memory") != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, bench_build, "BENCH", given) });
    // The tests run the program: one that fails fails them.
    try tmp.dir.writeFile(io, .{ .sub_path = "bench/tick.zig", .data = "pub fn main() !void {\n    return error.Broken;\n}\n" });
    const broken = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    try std.testing.expect(!command.succeeded(broken));
}

test "a benchmark finds the program it drives from the empty directory it runs in, timed and in the smoke run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.createDirPath(io, "bench");
    try tmp.dir.writeFile(io, .{ .sub_path = "bench/driven.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bench/tick.zig", .data =
        \\const std = @import("std");
        \\const programs = @import("programs");
        \\pub fn main(init: std.process.Init) !void {
        \\    const cwd = std.Io.Dir.cwd();
        \\    var here = try cwd.openDir(init.io, ".", .{ .iterate = true });
        \\    defer here.close(init.io);
        \\    var entries = here.iterate();
        \\    if (try entries.next(init.io) != null) return error.NotEmpty;
        \\    if (!std.mem.eql(u8, programs.word, "given")) return error.ValueLost;
        \\    for ([_][]const u8{ programs.driven, programs.sources, programs.manifest }) |path| {
        \\        if (!std.Io.Dir.path.isAbsolute(path)) return error.NotAbsolute;
        \\        try cwd.access(init.io, path, .{});
        \\    }
        \\    var child = try std.process.spawn(init.io, .{ .argv = &.{programs.driven} });
        \\    const term = try child.wait(init.io);
        \\    if (term != .exited or term.exited != 0) return error.DrivenFailed;
        \\}
        \\
    });
    const given = ".{ .programs = &.{.{ .name = \"tick\", .source = \"bench/tick.zig\" }}, .imports = preflight.Bench.importsFrom(driving), .target = target, .optimize = optimize }";
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.concat(a, u8, &.{
        try std.mem.replaceOwned(u8, a, bench_build[0..std.mem.find(u8, bench_build, "const imports_hook").?], "BENCH", given),
        \\fn driving(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
        \\    const driven = b.addExecutable(.{ .name = "driven", .root_module = b.createModule(.{ .root_source_file = b.path("bench/driven.zig"), .target = target, .optimize = optimize }) });
        \\    const programs = b.addOptions();
        \\    programs.addOption([]const u8, "word", "given");
        \\    programs.addOptionPath("driven", driven.getEmittedBin());
        \\    programs.addOptionPathDirectory("sources", b.path("src"));
        \\    programs.addOptionPathUntracked("manifest", b.path("build.zig.zon"));
        \\    return b.allocator.dupe(std.Build.Module.Import, &.{.{ .name = "programs", .module = preflight.Bench.absolute(programs) }}) catch @panic("OOM");
        \\}
        \\
    }) });
    const timed = try buildFixture(a, tmp.dir, &.{"bench"});
    if (!command.succeeded(timed)) std.debug.print("{s}\n", .{timed.stderr});
    const smoked = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    if (!command.succeeded(smoked)) std.debug.print("{s}\n", .{smoked.stderr});
    try std.testing.expect(command.succeeded(timed) and command.succeeded(smoked));
}

test "what follows -- reaches every timed benchmark program, each argument whole and in order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.createDirPath(io, "bench");
    // Each program fails on any arguments but these: one that is given none would measure in full.
    try tmp.dir.writeFile(io, .{ .sub_path = "bench/tick.zig", .data =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
        \\    const wanted = [_][]const u8{ "--smoke", "--row", "two words" };
        \\    if (args.len != wanted.len + 1) return error.ArgumentsLost;
        \\    for (wanted, args[1..]) |want, arg| if (!std.mem.eql(u8, want, arg)) return error.ArgumentsChanged;
        \\}
        \\
    });
    const given = ".{ .programs = &.{ .{ .name = \"tick\", .source = \"bench/tick.zig\" }, .{ .name = \"tock\", .source = \"bench/tick.zig\" } }, .imports = &imports_hook, .target = target, .optimize = optimize }";
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, bench_build, "BENCH", given) });
    const ran = try buildFixture(a, tmp.dir, &.{ "bench", "--", "--smoke", "--row", "two words" });
    if (!command.succeeded(ran)) try std.testing.expectEqualStrings("", ran.stderr);
    try std.testing.expect(command.succeeded(ran));
    // Without them the programs are given none, and fail by it.
    const bare = try buildFixture(a, tmp.dir, &.{"bench"});
    try std.testing.expect(!command.succeeded(bare));
    try std.testing.expect(std.mem.find(u8, bare.stderr, "ArgumentsLost") != null);
}

test "ci-link links each benchmark in Debug for its target, never the ReleaseFast one, and no program of this machine's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.createDirPath(io, "bench");
    try tmp.dir.writeFile(io, .{ .sub_path = "bench/tick.zig", .data = "const sample = @import(\"preflight_sample\");\npub fn main() void {\n    _ = sample;\n}\n" });
    const given = ".{ .programs = &.{.{ .name = \"tick\", .source = \"bench/tick.zig\" }}, .imports = &imports_hook, .target = target, .optimize = optimize }";
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, bench_build, "BENCH", given) });
    // What `ci-link` waits on itself, read from the configured graph: nothing compiles.
    try afterGate(a, tmp.dir,
        \\const proof = b.step("links-proof", "What ci-link links");
        \\var ticks: usize = 0;
        \\for (b.top_level_steps.get("ci-link").?.step.dependencies.items) |needed| {
        \\    const compiled = needed.cast(std.Build.Step.Compile) orelse continue;
        \\    if (std.mem.eql(u8, compiled.name, "tick")) ticks += 1;
        \\    if (compiled.root_module.optimize == .fast) proof.dependOn(&b.addFail(b.fmt("{s} is linked in ReleaseFast", .{compiled.name})).step);
        \\    if (compiled.rootModuleTarget().cpu.arch != target.result.cpu.arch) proof.dependOn(&b.addFail(b.fmt("{s} is this machine's", .{compiled.name})).step);
        \\}
        \\if (ticks != 1) proof.dependOn(&b.addFail(b.fmt("the benchmark is linked {d} times", .{ticks})).step);
        \\
    );
    const proved = try buildFixture(a, tmp.dir, &.{ "links-proof", "-Dtarget=riscv64-linux-musl", "-Doptimize=debug" });
    if (!command.succeeded(proved)) std.debug.print("{s}\n", .{proved.stderr});
    try std.testing.expect(command.succeeded(proved));
}

test "a package with benchmarks configures on a branch git keeps packed, its directory pruned, and again once the branch has a loose ref" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.createDirPath(io, "bench");
    try tmp.dir.writeFile(io, .{ .sub_path = "bench/tick.zig", .data = "const sample = @import(\"preflight_sample\");\npub fn main() void {\n    _ = sample;\n}\n" });
    const given = ".{ .programs = &.{.{ .name = \"tick\", .source = \"bench/tick.zig\" }}, .imports = &imports_hook, .target = target, .optimize = optimize }";
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, bench_build, "BENCH", given) });
    try fixtureGit(a, tmp.dir, &.{ "init", "--quiet", "--initial-branch=main" });
    try fixtureGit(a, tmp.dir, &.{ "add", "." });
    try fixtureGit(a, tmp.dir, &.{ "commit", "--quiet", "-m", "Sample" });
    // On `wip/x`, packing its refs leaves no `refs/heads/wip/`: the branch is in packed-refs alone.
    try fixtureGit(a, tmp.dir, &.{ "switch", "--quiet", "-c", "wip/x" });
    try fixtureGit(a, tmp.dir, &.{ "pack-refs", "--all" });
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".git/refs/heads/wip", .{}));
    const listed = try buildFixture(a, tmp.dir, &.{"-l"});
    if (!command.succeeded(listed)) std.debug.print("{s}\n", .{listed.stderr});
    try std.testing.expect(command.succeeded(listed));
    try std.testing.expect(std.mem.find(u8, listed.stdout, "bench-build") != null);
    // A commit makes the loose ref again, under a directory that was not there: configured again.
    try tmp.dir.writeFile(io, .{ .sub_path = "NOTES.md", .data = "notes\n" });
    try fixtureGit(a, tmp.dir, &.{ "add", "NOTES.md" });
    try fixtureGit(a, tmp.dir, &.{ "commit", "--quiet", "-m", "Notes" });
    try tmp.dir.access(io, ".git/refs/heads/wip/x", .{});
    const again = try buildFixture(a, tmp.dir, &.{"-l"});
    if (!command.succeeded(again)) std.debug.print("{s}\n", .{again.stderr});
    try std.testing.expect(command.succeeded(again));
}

test "without shakedown a stranger's benchmarks are built, smoke-run and run, with nothing compared; the strict policy refuses them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try withoutShakedown(a, tmp.dir);
    try tmp.dir.createDirPath(io, "bench");
    try tmp.dir.writeFile(io, .{ .sub_path = "bench/tick.zig", .data = "const sample = @import(\"preflight_sample\");\npub fn main() void {\n    _ = sample;\n}\n" });
    const given = ".{ .programs = &.{.{ .name = \"tick\", .source = \"bench/tick.zig\" }}, .imports = &imports_hook, .target = target, .optimize = optimize }";
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.replaceOwned(u8, a, bench_build, "BENCH", given) });
    const refused = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    try std.testing.expect(!command.succeeded(refused));
    try std.testing.expect(std.mem.find(u8, refused.stderr, "under the strict policy benchmarks measure through shakedown.bench") != null);
    try adapting(tmp.dir);
    const tested = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    if (!command.succeeded(tested)) std.debug.print("{s}\n", .{tested.stderr});
    try std.testing.expect(command.succeeded(tested));
    const timed = try buildFixture(a, tmp.dir, &.{"bench"});
    if (!command.succeeded(timed)) std.debug.print("{s}\n", .{timed.stderr});
    try std.testing.expect(command.succeeded(timed));
    try tmp.dir.access(io, if (builtin.target.os.tag == .windows) "zig-out/bench/tick.exe" else "zig-out/bench/tick", .{});
    // Two revisions compared is shakedown's: there is no comparison step to run.
    const listed = try buildFixture(a, tmp.dir, &.{"-l"});
    try std.testing.expect(command.succeeded(listed));
    try std.testing.expect(std.mem.find(u8, listed.stdout, "bench-build") != null);
    try std.testing.expect(std.mem.find(u8, listed.stdout, "bench-ab") == null);
}

/// The fixture's build of `args` with the artifacts `kinds` broken: it fails, by each one's error.
fn expectBroken(a: std.mem.Allocator, dir: std.Io.Dir, args: []const []const u8, kinds: []const []const u8) !void {
    const broken = try a.print("-Dbroken={s}", .{try std.mem.join(a, ",", kinds)});
    const result = try buildFixture(a, dir, try std.mem.concat(a, []const u8, &.{ args, &.{broken} }));
    try std.testing.expect(result.term == .exited and result.term.exited != 0);
    for (kinds) |kind| {
        const said = try a.print("broken artifact: {s}", .{kind});
        if (std.mem.find(u8, result.stderr, said) == null) {
            std.log.err("the build {s} did not say \"{s}\"; it printed:\n{s}", .{ broken, said, result.stderr });
            return error.ArtifactNotNamed;
        }
    }
}

test "owner cross objects retain SDK declarations and validate every artifact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.createDir(io, "bench", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\const preflight = @import("preflight");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const broken = b.option([]const u8, "broken", "the artifacts to break, comma-separated") orelse "";
        \\    const options = b.addOptions();
        \\    options.addOption([]const u8, "broken", broken);
        \\    const native = b.addLibrary(.{ .name = "native", .linkage = .static, .root_module = b.createModule(.{ .root_source_file = b.path("src/native.zig"), .target = target, .optimize = optimize }) });
        \\    native.root_module.addOptions("options", options);
        \\    const module = b.addModule("preflight_sample", .{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
        \\    module.addOptions("options", options);
        \\    module.linkLibrary(native);
        \\    if (target.result.os.tag == .macos) {
        \\        module.linkFramework("Security", .{});
        \\        module.linkFramework("CoreFoundation", .{});
        \\    }
        \\    const tests = b.addTest(.{ .root_module = module });
        \\    const helper = b.addExecutable(.{ .name = "helper", .root_module = b.createModule(.{ .root_source_file = b.path("src/helper.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "sample", .module = module }} }) });
        \\    const test_step = b.step("test", "tests and helpers");
        \\    test_step.dependOn(&b.addRunArtifact(tests).step);
        \\    test_step.dependOn(&b.addRunArtifact(helper).step);
        \\    b.step("check", "root").dependOn(&tests.step);
        \\    preflight.addCi(b, b, .{ .tests = test_step, .bench = .{ .programs = &.{.{ .name = "bench", .source = "bench/main.zig" }}, .imports = &imports_hook, .target = target, .optimize = optimize } });
        \\}
        \\const imports_hook: preflight.Bench.Imports = .{ .make = imports };
        \\fn imports(_: *const preflight.Bench.Imports, b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
        \\    _ = target;
        \\    _ = optimize;
        \\    return b.allocator.dupe(std.Build.Module.Import, &.{.{ .name = "sample", .module = b.modules.get("preflight_sample").? }}) catch @panic("OOM");
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/native.zig", .data = "const std = @import(\"std\");\nconst options = @import(\"options\");\nexport fn nativeValue() u32 { if (comptime std.mem.find(u8, \",\" ++ options.broken ++ \",\", \",native,\") != null) @compileError(\"broken artifact: native\"); return 7; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data =
        \\const std = @import("std");
        \\const builtin = @import("builtin");
        \\const options = @import("options");
        \\extern fn nativeValue() u32;
        \\extern "c" fn SecCopyErrorMessageString(i32, ?*anyopaque) ?*anyopaque;
        \\extern "c" fn CFRelease(*anyopaque) void;
        \\pub fn value(comptime kind: []const u8) u32 {
        \\    if (comptime std.mem.find(u8, "," ++ options.broken ++ ",", "," ++ kind ++ ",") != null) @compileError("broken artifact: " ++ kind);
        \\    if (builtin.os.tag == .macos) {
        \\        if (SecCopyErrorMessageString(0, null)) |message| CFRelease(message);
        \\    }
        \\    return nativeValue();
        \\}
        \\test "SDK link and execution" { try std.testing.expectEqual(@as(u32, 7), value("test")); }
        \\
    });
    for ([_][]const u8{ "src/helper.zig", "bench/main.zig" }, [_][]const u8{ "helper", "bench" }) |path, kind| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = try a.print("const sample = @import(\"sample\");\npub fn main() void {{ _ = sample.value(\"{s}\"); }}\n", .{kind}) });
    }
    // The cross compiles, which compile the same from any host, and the macOS benchmark's
    // ReleaseFast build run on one host, the Mac; the other hosts keep the native legs. On
    // Windows they were most of this test's 149 s, proving nothing
    // of Windows.
    if (builtin.target.os.tag == .macos) {
        // One macOS target holds the SDK's declarations as another does: aarch64-macos proved
        // nothing x86_64-macos, built here and again below, does not.
        for ([_][]const u8{ "x86_64-macos", "x86_64-windows-gnu" }) |target| {
            const result = try buildFixture(a, tmp.dir, &.{ "ci-check", try a.print("-Dtarget={s}", .{target}), "-Dcpu=baseline", "-Dci-lint=false" });
            if (result.term != .exited or result.term.exited != 0) std.debug.print("{s}", .{result.stderr});
            try std.testing.expect(result.term == .exited and result.term.exited == 0);
        }
        // Each artifact `ci-check` compiles fails it broken, by its own error: those built over the
        // native library in one build, and the library, which they wait on, alone.
        for ([_][]const []const u8{ &.{ "test", "helper", "bench" }, &.{"native"} }) |kinds| {
            try expectBroken(a, tmp.dir, &.{ "ci-check", "-Dtarget=x86_64-macos", "-Dci-lint=false" }, kinds);
        }
        // The timed ReleaseFast program is a distinct artifact from the Debug one
        // `ci-check` compiles. A successful Debug compile must not hide an error in
        // that artifact, so the release tier's Linux ReleaseFast suite, which runs
        // each benchmark once (`-Dci-bench-smoke=true`), compiles it; `ci-check`
        // leaves it out, since its optimizing compile costs more than all the other
        // objects of a target together.
        const good_bench = try tmp.dir.readFileAlloc(io, "bench/main.zig", a, .limited(4096));
        try tmp.dir.writeFile(io, .{ .sub_path = "bench/main.zig", .data = "const sample = @import(\"sample\");\nconst builtin = @import(\"builtin\");\npub fn main() void { if (builtin.mode == .fast) @compileError(\"broken fast benchmark\"); _ = sample.value(\"bench\"); }\n" });
        const debug_only = try buildFixture(a, tmp.dir, &.{ "ci-check", "-Dtarget=x86_64-macos", "-Dci-lint=false" });
        try std.testing.expect(debug_only.term == .exited and debug_only.term.exited == 0);
        const fast_bench = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Doptimize=fast", "-Dci-bench-smoke=true", "-Dci-lint=false" });
        try std.testing.expect(fast_bench.term == .exited and fast_bench.term.exited != 0);
        try std.testing.expect(std.mem.find(u8, fast_bench.stderr, "broken fast benchmark") != null);
        try tmp.dir.writeFile(io, .{ .sub_path = "bench/main.zig", .data = good_bench });
    }
    // `check` compiles what `ci-check` does here, running none of it: a benchmark and a program
    // the tests run (as an example is) fail it broken, where a benchmark failed only `test`'s smoke run.
    try expectBroken(a, tmp.dir, &.{ "check", "-Dci-lint=false" }, &.{ "helper", "bench" });
    const native = try buildFixture(a, tmp.dir, &.{ "ci-link", "ci-test", "-Dci-lint=false" });
    if (native.term != .exited or native.term.exited != 0) std.debug.print("{s}", .{native.stderr});
    try std.testing.expect(native.term == .exited and native.term.exited == 0);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    if (builtin.target.os.tag == .macos) {
        if (env.get("SDKROOT")) |sdk| {
            const timed = try buildFixture(a, tmp.dir, &.{ "bench", try a.print("-Dci-sdk={s}", .{sdk}), "-Dci-lint=false" });
            if (timed.term != .exited or timed.term.exited != 0) std.debug.print("{s}", .{timed.stderr});
            try std.testing.expect(timed.term == .exited and timed.term.exited == 0);
            const explicit = try buildFixture(a, tmp.dir, &.{ "ci-link", "-Dtarget=x86_64-macos", "-Dcpu=baseline", try a.print("-Dci-sdk={s}", .{sdk}), "-Dci-lint=false" });
            if (explicit.term != .exited or explicit.term.exited != 0) std.debug.print("{s}", .{explicit.stderr});
            try std.testing.expect(explicit.term == .exited and explicit.term.exited == 0);
        }
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "src/native.zig", .data = "export fn wrongNativeSymbol() u32 { return 7; }\n" });
    const unlinked = try buildFixture(a, tmp.dir, &.{ "ci-link", "-Dci-lint=false" });
    try std.testing.expect(unlinked.term == .exited and unlinked.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, unlinked.stderr, "nativeValue") != null);
}

test "a helper program a test names by path is compiled to an object, not linked, for a foreign target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The helper links a framework, which a foreign host has no SDK to find:
    // linking it would fail, and compiling it to an object cannot.
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\const preflight = @import("preflight");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const helper = b.addExecutable(.{ .name = "helper", .root_module = b.createModule(.{ .root_source_file = b.path("src/helper.zig"), .target = target, .optimize = optimize }) });
        \\    if (target.result.os.tag == .macos) helper.root_module.linkFramework("Security", .{});
        \\    const options = b.addOptions();
        \\    options.addOptionPath("helper_path", helper.getEmittedBin());
        \\    const module = b.addModule("preflight_sample", .{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
        \\    module.addOptions("options", options);
        \\    const tests = b.addTest(.{ .root_module = module });
        \\    const test_step = b.step("test", "tests");
        \\    test_step.dependOn(&b.addRunArtifact(tests).step);
        \\    preflight.addCi(b, b, .{ .tests = test_step });
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/helper.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sample.zig", .data = "const options = @import(\"options\");\ntest \"names its helper\" { _ = options.helper_path; }\n" });
    for ([_][]const u8{ "x86_64-macos", "aarch64-macos", "x86_64-windows-gnu" }) |target| {
        const result = try buildFixture(a, tmp.dir, &.{ "ci-check", try a.print("-Dtarget={s}", .{target}), "-Dcpu=baseline", "-Dci-lint=false" });
        if (result.term != .exited or result.term.exited != 0) std.debug.print("{s}", .{result.stderr});
        try std.testing.expect(result.term == .exited and result.term.exited == 0);
    }
}

test "owner caller regeneration replaces stale pin without a consumer planner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.createDirPath(io, ".github/workflows");
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"targets\":[{\"target\":\"x86_64-macos\",\"cpu\":\"baseline\"}]}" });
    const pin = "9af905ed85cab6dbb19d9431c65ee3f41fbaa74d";
    // The fixture's build uses the local dependency. The generator independently
    // reads the declared publication pin, as it does after a consumer's repin.
    try tmp.dir.writeFile(io, .{ .sub_path = "pin.zon", .data = ".{ .dependencies = .{ .preflight = .{ .url = \"git+https://github.com/pedronaugusto/preflight#" ++ pin ++ "\" } } }" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".github/workflows/ci.yml", .data = "old stale pin\n" });
    try fixtureGit(a, tmp.dir, &.{ "init", "--quiet" });
    // Made where no generated caller is, then found and made again, the same.
    for (0..2) |index| {
        const result = try buildFixture(a, tmp.dir, &.{ "generate", "--", "--manifest", "pin.zon" });
        if (result.term != .exited or result.term.exited != 0) std.debug.print("{s}", .{result.stderr});
        try std.testing.expect(result.term == .exited and result.term.exited == 0);
        const text = try tmp.dir.readFileAlloc(io, ".github/workflows/ci.yml", a, .limited(1024 * 1024));
        try std.testing.expect(std.mem.find(u8, text, "uses: pedronaugusto/preflight/.github/workflows/zig.yml@" ++ pin) != null);
        if (index == 0) try tmp.dir.writeFile(io, .{ .sub_path = "first.yml", .data = text }) else try std.testing.expectEqualStrings(try tmp.dir.readFileAlloc(io, "first.yml", a, .limited(1024 * 1024)), text);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "ci/plan.py", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "ci/plan.zig", .{}));
    // The repository's .gitattributes beside the caller: every text file LF, on every checkout.
    const made = try tmp.dir.readFileAlloc(io, ".gitattributes", a, .limited(1024 * 1024));
    try std.testing.expect(std.mem.find(u8, made, "\n* text=auto eol=lf\n") != null);
}

test "the plan links the macOS targets on a Mac when one of their builds links a framework" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"targets\":[\"x86_64-macos\",\"aarch64-macos\"]}" });
    // Only the build for x86_64 links a framework.
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n", "    const tests = b.addTest(.{ .root_module = module });\n    if (target.result.os.tag == .macos and target.result.cpu.arch == .x86_64) module.linkFramework(\"Security\", .{});\n");
    // A hosted run sets GITHUB_OUTPUT, where the plan would write in place of stdout.
    var env = try std.testing.environ.createMap(a);
    _ = env.swapRemove("GITHUB_OUTPUT");
    // The builds the plan reads are in the fixtures' cache (`buildFixture`).
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "plan", "--", "--tier", "release" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    const matrix = try src.parseValue(a, result.stdout);
    // Each macOS link is a job of its own, each on a Mac since one of them links a framework.
    const targets = [_][]const u8{ "x86_64-macos", "aarch64-macos" };
    var seen: usize = 0;
    for (try src.items(src.get(matrix, "include"))) |job| {
        if (!std.mem.eql(u8, try src.string(src.get(job, "step"), ""), "preflight-link")) continue;
        try std.testing.expect(seen < targets.len);
        try std.testing.expectEqualStrings(try a.print("SDK link (macOS) {s}", .{targets[seen]}), try src.string(src.get(job, "name"), ""));
        try std.testing.expectEqualStrings("macos-latest", try src.string(src.get(job, "os"), ""));
        try std.testing.expectEqualStrings(targets[seen], try src.string(src.get(job, "targets"), ""));
        seen += 1;
    }
    try std.testing.expectEqual(targets.len, seen);
}

test "toolchain measuring builds without executing and injects shakedown for a consumer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.createDir(std.testing.io, "bench", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bench/probe.zig", .data =
        \\const std = @import("std");
        \\const measuring = @import("shakedown").bench;
        \\pub fn main(init: std.process.Init) !void {
        \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
        \\    if (args.len != 2 or !std.mem.eql(u8, args[1], "--smoke")) return error.FullMeasurementMustNotRunInCi;
        \\    _ = measuring.Row(void, error{});
        \\    _ = @import("preflight_bench_options").commit;
        \\}
    });
    const build = try tmp.dir.readFileAlloc(std.testing.io, "build.zig", a, .limited(1024 * 1024));
    const changed = try std.mem.replaceOwned(u8, a, build, ".tests = step", ".tests = step, .bench = .{ .programs = &.{.{ .name = \"probe\", .source = \"bench/probe.zig\" }}, .target = target, .optimize = optimize, .imports = &probe_hook }");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data = try std.mem.concat(a, u8, &.{
        changed,
        \\const probe_hook: preflight.Bench.Imports = .{ .make = probeImports };
        \\fn probeImports(_: *const preflight.Bench.Imports, _: *std.Build, _: std.Build.ResolvedTarget, _: std.lang.Optimize) []const std.Build.Module.Import { return &.{}; }
    }) });
    const result = try buildFixture(a, tmp.dir, &.{"bench-build"});
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    const smoke = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    if (!command.succeeded(smoke)) std.debug.print("{s}", .{smoke.stderr});
    try std.testing.expect(command.succeeded(smoke));
}

test "a package developed with bay runs the gate from dev, and its consumers fetch none of it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The package is the suite's warm run's (src/testing/developed.zig): what it ships is
    // `build`'s, with nothing but std, and preflight, a tool, and shakedown, a dev dependency, are
    // what `dev` wires. The warm run wrote it at one place and built it there; here the same build
    // must succeed again, with every compile of it done.
    var developed = try std.Io.Dir.cwd().openDir(io, @import("test_options").developed, .{});
    defer developed.close(io);
    const package_root = try std.Io.Dir.cwd().realPathFileAlloc(io, root, a);
    // The fixture runs from its own directory, so bay is named by its absolute path.
    const bay = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").bay, a);
    // One development build runs the gate and the benchmarks, as a runner would: with the
    // cache outside the package, where `ZIG_LOCAL_CACHE_DIR` names the workspace's.
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("ZIG_LOCAL_CACHE_DIR", try std.Io.Dir.path.join(a, &.{ package_root, ".zig-cache", @import("suite_options").fixture_cache }));
    // As the warm run built it: with the run's preflight, where it holds one.
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ bay, "dev", "ci-test", "bench-build", "-Dci-lint=false" });
    if (held_checks) |path| try argv.append(a, try a.print("-Dci-checks={s}", .{path}));
    const built = try seam.build(a, io, .{ .argv = argv.items, .cwd = .{ .dir = .of(developed) }, .environ_map = &env });
    if (!command.succeeded(built)) std.debug.print("bay dev:\n{s}", .{built.stderr});
    try std.testing.expect(command.succeeded(built));
    // The consumer check is wired from dev too; building one is its own test's work.
    const steps = try seam.build(a, io, .{ .argv = &.{ bay, "dev", "-l" }, .cwd = .{ .dir = .of(developed) }, .environ_map = &env });
    try std.testing.expect(command.succeeded(steps));
    try std.testing.expect(std.mem.find(u8, steps.stdout, "\n  check-consumer ") != null);
    // The package's own build knows nothing of the gate, and builds with nothing fetched.
    const none = try tmp.dir.realPathFileAlloc(io, ".", a);
    const listed = try seam.build(a, io, .{ .argv = &.{ zig_exe, "build", "--cache-dir", try fixtureCache(a), "-l", "--system", none }, .cwd = .{ .dir = .of(developed) } });
    try std.testing.expect(command.succeeded(listed));
    try std.testing.expect(std.mem.find(u8, listed.stdout, "\n  ci ") == null);
}

/// The `dev` the README's Usage gives, as somebody copies it out of the list it stands in.
fn readmeDev(a: std.mem.Allocator) ![]const u8 {
    const text = try seam.packageFile(std.testing.io, std.Io.Dir.cwd(), try std.Io.Dir.path.join(a, &.{ root, "README.md" }), a);
    const indent = "   ";
    const from = std.mem.find(u8, text, "\n" ++ indent ++ "pub fn dev(b: *std.Build") orelse return error.NoDevInReadme;
    var lines = std.mem.splitScalar(u8, text[from + 1 ..], '\n');
    var out: std.ArrayList(u8) = .empty;
    while (lines.next()) |line| {
        const own = if (std.mem.startsWith(u8, line, indent)) line[indent.len..] else line;
        if (std.mem.eql(u8, own, "```")) return out.items;
        try out.appendSlice(a, own);
        try out.append(a, '\n');
    }
    return error.UnendedDevInReadme;
}

test "a project bay new makes takes up the gate by the README's own steps, and shakedown before its first property" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const package_root = try std.Io.Dir.cwd().realPathFileAlloc(io, root, a);
    const bay = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").bay, a);
    const checks = try a.print("-Dci-checks={s}", .{try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a)});
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    _ = env.swapRemove("GITHUB_STEP_SUMMARY");
    try env.put("ZIG_LOCAL_CACHE_DIR", try std.Io.Dir.path.join(a, &.{ package_root, ".zig-cache", @import("suite_options").fixture_cache }));
    // `bay new` makes the project with the Zig a person has: here the run's own.
    try env.put("ZIG", zig_exe);
    const made = try seam.build(a, io, .{ .argv = &.{ bay, "new", "example" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(made)) std.debug.print("bay new:\n{s}", .{made.stderr});
    try std.testing.expect(command.succeeded(made));
    var project = try tmp.dir.openDir(io, "example", .{});
    defer project.close(io);
    try fixtureGit(a, project, &.{ "init", "--quiet" });

    // What `bay add --tool` writes of a release, without fetching it: a workspace has the pin
    // built from preflight's own directory, the one under test.
    const at = try tmp.dir.realPathFileAlloc(io, ".", a);
    const here = try a.dupe(u8, try std.Io.Dir.path.relativeAlloc(a, at, null, at, package_root));
    std.mem.replaceScalar(u8, here, '\\', '/');
    try tmp.dir.writeFile(io, .{ .sub_path = "bay.work", .data = try a.print(".{{ .members = .{{ \"example\", \"{s}\" }} }}\n", .{here}) });
    try linkPackages(a, project, package_root);
    try edit(a, project, "build.zig.zon", ".dev_dependencies = .{", ".tools = .{ .preflight = .{ .url = \"git+https://github.com/pedronaugusto/preflight#33f5b90fee310441ec88ee654b5074f76d8b14ad\", .hash = \"preflight-0.28.1-LX1Zwnz7SwCjm9fUlSsgExoFMLZKirYMukAoWeVVS1C-\" } },\n    .dev_dependencies = .{");
    // Then the README's `dev` in place of the empty one, the greeting it says to delete, and its
    // two commands.
    const build = try seam.packageFile(io, project, "build.zig", a);
    const empty = std.mem.find(u8, build, "pub fn dev(") orelse return error.NoDevFromBayNew;
    try project.writeFile(io, .{ .sub_path = "build.zig", .data = try std.mem.concat(a, u8, &.{ build[0..empty], try readmeDev(a) }) });
    try edit(a, project, "src/main.zig",
        \\    // Prints to stderr, unbuffered, ignoring potential errors.
        \\    std.debug.print("All your {s} are belong to us.\n", .{"codebase"});
        \\
        \\
    , "");
    try formatProject(a, project);
    _ = try projectStep(a, project, &env, &.{ bay, "generate", checks });
    _ = try projectStep(a, project, &env, &.{ bay, "ci", checks });
    try project.access(io, ".github/workflows/ci.yml", .{});
    try project.access(io, "ci/plan.json", .{});

    // shakedown taken up, and no property written with it yet: the gate holds, and says what
    // is not fuzzed.
    const shakedown = try shakedownPin(a);
    try edit(a, project, "build.zig.zon", ".dev_dependencies = .{", try a.print(".dev_dependencies = .{{ .shakedown = .{{ .url = \"{s}\", .hash = \"{s}\" }},", .{ shakedown.url, shakedown.hash }));
    try formatProject(a, project);
    _ = try projectStep(a, project, &env, &.{ bay, "generate", checks });
    const said = try projectStep(a, project, &env, &.{ bay, "dev", "lint", checks });
    const told = std.mem.find(u8, said, "lint: ci-properties: nothing is fuzzed yet") != null;
    if (!told) std.debug.print("bay dev lint:\n{s}", .{said});
    try std.testing.expect(told);
    // Asked for by name, the fuzz step says the same, and fails.
    const fuzzed = try seam.build(a, io, .{ .argv = &.{ bay, "dev", "fuzz", checks }, .cwd = .{ .dir = .of(project) }, .environ_map = &env });
    const refused = !command.succeeded(fuzzed) and std.mem.find(u8, fuzzed.stderr, "ci-properties: nothing is fuzzed yet") != null;
    if (!refused) std.debug.print("bay dev fuzz:\n{s}", .{fuzzed.stderr});
    try std.testing.expect(refused);
}

/// The project's build files as `zig fmt` leaves them.
fn formatProject(a: std.mem.Allocator, project: std.Io.Dir) !void {
    const formatted = try seam.build(a, std.testing.io, .{ .argv = &.{ zig_exe, "fmt", "build.zig", "build.zig.zon" }, .cwd = .{ .dir = .of(project) } });
    try std.testing.expect(command.succeeded(formatted));
}

/// What `argv` writes to stderr in `project`, where it has to succeed.
fn projectStep(a: std.mem.Allocator, project: std.Io.Dir, env: *std.process.Environ.Map, argv: []const []const u8) ![]const u8 {
    const ran = try seam.build(a, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = .of(project) }, .environ_map = env });
    // Where it fails, the comparison shows all it said.
    if (!command.succeeded(ran)) try std.testing.expectEqualStrings("", ran.stderr);
    try std.testing.expect(command.succeeded(ran));
    return ran.stderr;
}

test "toolchain hardened preserves test allocator ownership and detects write after free" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const build = try tmp.dir.readFileAlloc(std.testing.io, "build.zig", a, .limited(1024 * 1024));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data = build });
    const good = try buildFixture(a, tmp.dir, &.{"hardened"});
    if (!command.succeeded(good)) std.debug.print("{s}", .{good.stderr});
    try std.testing.expect(command.succeeded(good));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data =
        \\test "write after free" {
        \\    const a = @import("std").testing.allocator;
        \\    const bytes = try a.alloc(u8, 128);
        \\    a.free(bytes);
        \\    const ptr: *volatile u8 = &bytes[0];
        \\    ptr.* = 42;
        \\}
    });
    const bad = try buildFixture(a, tmp.dir, &.{"hardened"});
    try std.testing.expect(!command.succeeded(bad));
    try std.testing.expect(std.mem.find(u8, bad.stderr, "write after free") != null or std.mem.find(u8, bad.stderr, "use after free") != null);
}

test "the hardened run backs the test allocator with shakedown's quarantine: a read after free faults at the line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A block of its own, freed, and another of the same size after it: the page allocator
    // may hand the second the first's address, and the read then sees live memory.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sample.zig", .data =
        \\test "read after free" {
        \\    const a = @import("std").testing.allocator;
        \\    const first = try a.alloc(u8, 1 << 16);
        \\    a.free(first);
        \\    const second = try a.alloc(u8, 1 << 16);
        \\    defer a.free(second);
        \\    const ptr: *volatile u8 = &first[0];
        \\    _ = ptr.*;
        \\}
    });
    for (0..2) |_| {
        const bad = try buildFixture(a, tmp.dir, &.{"hardened"});
        try std.testing.expect(!command.succeeded(bad));
        // Linux says a segmentation fault, macOS a bus error, of an inaccessible page.
        const faulted = std.mem.find(u8, bad.stderr, "Segmentation fault") != null or std.mem.find(u8, bad.stderr, "Bus error") != null;
        if (!faulted) std.debug.print("{s}", .{bad.stderr});
        try std.testing.expect(faulted);
        try std.testing.expect(std.mem.find(u8, bad.stderr, "sample.zig:8") != null);
    }
}

test "without shakedown a stranger's hardened run is on std's allocator; the strict policy refuses it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try withoutShakedown(a, tmp.dir);
    const refused = try buildFixture(a, tmp.dir, &.{"hardened"});
    try std.testing.expect(!command.succeeded(refused));
    try std.testing.expect(std.mem.find(u8, refused.stderr, "under the strict policy the hardened run backs std.testing.allocator with shakedown's quarantine") != null);
    try adapting(tmp.dir);
    const ran = try buildFixture(a, tmp.dir, &.{"hardened"});
    if (!command.succeeded(ran)) std.debug.print("{s}", .{ran.stderr});
    try std.testing.expect(command.succeeded(ran));
}

test "toolchain facts come from the configured build including options and generated test roots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    const build = try tmp.dir.readFileAlloc(std.testing.io, "build.zig", a, .limited(1024 * 1024));
    const generated = try std.mem.replaceOwned(u8, a, build, "const tests = b.addTest(.{ .root_module = module });",
        \\const files = b.addWriteFiles();
        \\const generated_module = b.createModule(.{ .root_source_file = files.add("generated.zig", "test { _ = @import(\"configured_sample\"); }\n"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "configured_sample", .module = module }} });
        \\const tests = b.addTest(.{ .root_module = generated_module });
    );
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data = generated });
    const result = try buildFixture(a, tmp.dir, &.{ "facts", "--", "-Doptimize=safe" });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stdout, "src/sample.zig") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "safe") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "ci-check") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "configured_sample") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "\"kind\":\"generated\"") != null);
    try std.testing.expect(std.mem.find(u8, result.stdout, "\"test_roots\"") != null);
}

test "toolchain TSan executes a native consumer and detects an intentional race" {
    if ((builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) or (builtin.target.cpu.arch != .x86_64 and builtin.target.cpu.arch != .aarch64)) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A race-free consumer passes its tests under TSan, on Linux, where the hosted
    // ThreadSanitizer job runs; the racing one below shows the step runs them there and fails
    // on the race, on every host TSan runs on. A run of `hardened-tsan` on the race-free one
    // showed neither again (the suite's warm run makes one, to compile TSan's runtime). The
    // race-free leg compiles the sample's whole suite under TSan, its own minute and more on
    // a hosted Mac.
    if (builtin.target.os.tag == .linux) {
        const sanitized = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-tsan=true", "-Dci-lint=false" });
        if (!command.succeeded(sanitized)) std.debug.print("{s}", .{sanitized.stderr});
        try std.testing.expect(command.succeeded(sanitized));
    }
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/testing/hardened.zig", .data =
        \\const std = @import("std");
        \\var go: std.atomic.Value(bool) = .init(false);
        \\var shared: u32 = 0;
        \\fn race() void {
        \\    while (!go.load(.acquire)) std.atomic.spinLoopHint();
        \\    for (0..10000) |_| {
        \\        shared += 1;
        \\        std.mem.doNotOptimizeAway(shared);
        \\    }
        \\}
        \\test "intentional race" {
        \\    const first = try std.Thread.spawn(.{}, race, .{});
        \\    const second = try std.Thread.spawn(.{}, race, .{});
        \\    go.store(true, .release);
        \\    first.join();
        \\    second.join();
        \\}
        \\test "beside the race" {}
    });
    // In one process, and as a hosted job runs it, each test handed to a worker: ThreadSanitizer
    // says a race in the exit status of the process that ran it, the test having passed.
    for ([_][]const []const u8{ &.{ "hardened-tsan", "-Dci-workers=1" }, &.{ "hardened-tsan", "-Dci-workers=4" } }) |args| {
        const bad = try buildFixture(a, tmp.dir, args);
        if (command.succeeded(bad)) std.debug.print("{s}: {s}", .{ args[args.len - 1], bad.stderr });
        try std.testing.expect(!command.succeeded(bad));
        try std.testing.expect(std.mem.find(u8, bad.stderr, "data race") != null);
    }
}

test "toolchain hosted runner forwards its benchmark control exactly once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{}" });
    const fixture_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const owner = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, root, a);
    const build = try std.Io.Dir.path.join(a, &.{ owner, "build.zig" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("STEP", "hardened");
    try env.put("BUILD_ARGS", "-Dci-lint=false -Dci-bench-smoke=false");
    try env.put("PREFLIGHT_SETUP", "false");
    // The builds the gate starts take the job's cache, which its workflow names, as the
    // fixtures' build does: in the fixture's own they compiled from cold what it had compiled.
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    const result = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{ "--build-file", build, try a.print("-Drepo-root={s}", .{fixture_root}), "run" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
}

test "toolchain hosted runner passes the SDK only to a build that declares it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A build that never calls addCi, as a declared job's nested build does:
    // Zig refuses an option such a build does not know.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data = "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    _ = b.step(\"test\", \"nothing to run\");\n}\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{}" });
    const fixture_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const owner = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, root, a);
    const build = try std.Io.Dir.path.join(a, &.{ owner, "build.zig" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("STEP", "test");
    try env.put("BUILD_ARGS", "");
    try env.put("PREFLIGHT_SETUP", "false");
    // The runner's SDK, as `setup` writes it on a macOS host.
    try env.put("SDKROOT", fixture_root);
    // The job's cache, as the fixtures' build has it (the test above).
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    const result = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{ "--build-file", build, try a.print("-Drepo-root={s}", .{fixture_root}), "run" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
}

test "toolchain hosted runner runs a job folded into the job after its step, in the folded job's directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // A build with the step each kind of job runs, and the options the cross and link jobs pass.
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.standardTargetOptions(.{});
        \\    _ = b.standardOptimizeOption(.{});
        \\    for ([_][]const u8{ "ci-lint", "ci-semantic", "ci-sources" }) |name| _ = b.option(bool, name, "taken, and nothing to do");
        \\    _ = b.option([]const u8, "ci-checks", "taken, and nothing to do");
        \\    for ([_][]const u8{ "test", "ci-check", "ci-link" }) |name| _ = b.step(name, "nothing to run");
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"targets\":[\"x86_64-linux-gnu\"]}" });
    // The folded job's build, of its own: one step fails by name, so its run shows, one passes.
    try tmp.dir.createDirPath(io, "folded");
    try tmp.dir.writeFile(io, .{ .sub_path = "folded/build.zig", .data = "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    b.step(\"mark\", \"the folded step\").dependOn(&b.addFail(\"the folded step ran in folded\").step);\n    _ = b.step(\"pass\", \"a folded step that passes\");\n}\n" });
    const fixture_root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const owner = try std.Io.Dir.cwd().realPathFileAlloc(io, root, a);
    const build = try std.Io.Dir.path.join(a, &.{ owner, "build.zig" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("BUILD_ARGS", "");
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_TARGETS", "x86_64-linux-gnu");
    try env.put("GITHUB_WORKSPACE", fixture_root);
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    const job: seam.Command = .{ .argv = try fixtureBuild(a, &.{ "--build-file", build, try a.print("-Drepo-root={s}", .{fixture_root}), "run" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env };
    // Each kind of job: the cross and link jobs once ended before their folded steps, and passed.
    for ([_]struct { step: []const u8, own: []const u8 }{
        .{ .step = "test", .own = "preflight: phase zig build test: " },
        .{ .step = "preflight-cross-release", .own = "check ReleaseSmall x86_64-linux-gnu" },
        .{ .step = "preflight-link", .own = "preflight: phase link x86_64-linux-gnu: " },
    }) |kind| {
        errdefer std.debug.print("in the job of {s}\n", .{kind.step});
        try env.put("STEP", kind.step);
        // One that fails is run and fails the job, whose own step passed; one that passes is run
        // and the job passes; with none folded, the job is its step alone.
        for ([_]struct { then: []const u8, passes: bool, said: ?[]const u8 }{
            .{ .then = "[{\"directory\":\"folded\",\"step\":\"mark\",\"args\":\"\",\"setup\":false}]", .passes = false, .said = "the folded step ran in folded" },
            .{ .then = "[{\"directory\":\"folded\",\"step\":\"pass\",\"args\":\"\",\"setup\":false}]", .passes = true, .said = "preflight: phase pass in folded: " },
            // One with a name is told by it, and the step after it runs whatever it did.
            .{ .then = "[{\"directory\":\"folded\",\"step\":\"mark\",\"setup\":false,\"name\":\"link x86_64-linux-musl\"}]", .passes = false, .said = "preflight: link x86_64-linux-musl in folded failed (" },
            .{ .then = "[{\"directory\":\"folded\",\"step\":\"mark\",\"setup\":false,\"name\":\"link x86_64-linux-musl\"},{\"directory\":\"folded\",\"step\":\"pass\",\"setup\":false}]", .passes = false, .said = "preflight: phase pass in folded: " },
            .{ .then = "", .passes = true, .said = null },
        }) |case| {
            try env.put("PREFLIGHT_THEN", case.then);
            const result = try seam.build(a, io, job);
            errdefer std.debug.print("{s}", .{result.stderr});
            try std.testing.expectEqual(case.passes, command.succeeded(result));
            try std.testing.expect(std.mem.find(u8, result.stderr, kind.own) != null);
            if (case.said) |said| try std.testing.expect(std.mem.find(u8, result.stderr, said) != null) else try std.testing.expect(std.mem.find(u8, result.stderr, " in folded: ") == null);
        }
    }
}

test "toolchain hosted runner runs a job folded into a sharded suite's job whole, on whichever shard holds it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The suite's build says the shard it is given; the folded job's fails when given one, as an
    // option or in the environment its test runners read.
    const build_of =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {{
        \\    const shard = b.option([]const u8, "ci-shard", "the shard this build runs");
        \\    const inherited = b.graph.environ_map.get("PREFLIGHT_SHARD");
        \\    const step = b.step("{s}", "the tests");
        \\    if ((shard == null) != {}) step.dependOn(&b.addFail("the build's shard is not the job's").step);
        \\    if ((inherited == null) != {}) step.dependOn(&b.addFail("the environment's shard is not the job's").step);
        \\}}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try a.print(build_of, .{ "test", false, false }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{}" });
    try tmp.dir.createDirPath(io, "folded");
    try tmp.dir.writeFile(io, .{ .sub_path = "folded/build.zig", .data = try a.print(build_of, .{ "own", true, true }) });
    const fixture_root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const owner = try std.Io.Dir.cwd().realPathFileAlloc(io, root, a);
    const build = try std.Io.Dir.path.join(a, &.{ owner, "build.zig" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("STEP", "test");
    try env.put("BUILD_ARGS", "");
    try env.put("PREFLIGHT_SETUP", "false");
    try env.put("PREFLIGHT_THEN", "[{\"directory\":\"folded\",\"step\":\"own\",\"setup\":false}]");
    try env.put("GITHUB_WORKSPACE", fixture_root);
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    for ([_][]const u8{ "1/2", "2/2" }) |shard| {
        try env.put("PREFLIGHT_SHARD", shard);
        const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{ "--build-file", build, try a.print("-Drepo-root={s}", .{fixture_root}), "run" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
        errdefer std.debug.print("{s}", .{result.stderr});
        try std.testing.expect(command.succeeded(result));
        try std.testing.expect(std.mem.find(u8, result.stderr, "preflight: phase own in folded: ") != null);
    }
}

test "toolchain hosted runner refuses a test that joined the tests after addCi read them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\const preflight = @import("preflight");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const module = b.addModule("preflight_sample", .{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
        \\    const test_step = b.step("test", "tests");
        \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
        \\    preflight.addCi(b, b, .{ .tests = test_step });
        \\    const late = b.addTest(.{ .name = "late-tests", .root_module = b.createModule(.{ .root_source_file = b.path("src/late.zig"), .target = target, .optimize = optimize }) });
        \\    test_step.dependOn(&b.addRunArtifact(late).step);
        \\}
        \\
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/late.zig", .data = "test \"late\" {}\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{}" });
    const fixture_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const owner = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, root, a);
    const build = try std.Io.Dir.path.join(a, &.{ owner, "build.zig" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("STEP", "ci-test");
    try env.put("BUILD_ARGS", "-Dci-lint=false");
    try env.put("PREFLIGHT_SETUP", "false");
    // The job's cache, as the fixtures' build has it.
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    const result = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{ "--build-file", build, try a.print("-Drepo-root={s}", .{fixture_root}), "run" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "late-tests: `ci` runs it without preflight's runner") != null);
}

test "the step a package names for ThreadSanitizer runs its tests under preflight's runner, one neither its tests nor its fuzz step hold too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // bay's shape: its `test`, which its ThreadSanitizer run takes, holds release tests its own
    // jobs run and neither `test-ci` nor its fuzz step does.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\const preflight = @import("preflight");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const module = b.addModule("preflight_sample", .{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
        \\    const test_step = b.step("test", "tests");
        \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
        \\    const threads = b.addTest(.{ .name = "threads-tests", .root_module = b.createModule(.{ .root_source_file = b.path("src/threads.zig"), .target = target, .optimize = optimize }) });
        \\    b.step("threads", "the tests of its threads").dependOn(&b.addRunArtifact(threads).step);
        \\    preflight.addCi(b, b, .{ .tests = test_step, .hardened = .{ .fuzz_step = null, .tsan_step = "threads" } });
        \\}
        \\
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/threads.zig", .data = "test \"threads\" {}\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{}" });
    const fixture_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const owner = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, root, a);
    const build = try std.Io.Dir.path.join(a, &.{ owner, "build.zig" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("STEP", "threads");
    try env.put("BUILD_ARGS", "-Dci-lint=false");
    try env.put("PREFLIGHT_SETUP", "false");
    // The job's cache, as the fixtures' build has it.
    try env.put("ZIG_LOCAL_CACHE_DIR", try fixtureCache(a));
    const result = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{ "--build-file", build, try a.print("-Drepo-root={s}", .{fixture_root}), "run" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(std.mem.find(u8, result.stderr, "without preflight's runner") == null);
    try std.testing.expect(command.succeeded(result));
}

/// The sample fixture with `build` as its build script and `files` beside it, its layers
/// naming every root file of `src/`.
fn rootsFixture(a: std.mem.Allocator, dir: std.Io.Dir, build: []const u8, files: []const [2][]const u8) !void {
    try fixture(a, dir);
    // Its build fuzzes and measures nothing: a package that depends on shakedown has a fuzz job,
    // which the lint holds the build to as generate plans it, and these write no properties.
    try withoutShakedown(a, dir);
    // The build compiles no consumer: the sample's consumer program is no file of it.
    try dir.deleteFile(std.testing.io, "ci/consumer.zig");
    try dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data = build });
    for (files) |file| try dir.writeFile(std.testing.io, .{ .sub_path = file[0], .data = file[1] });
    const input = try std.Io.Dir.path.join(a, &.{ root, "sample/ci/layers.zig" });
    const text = try seam.packageFile(std.testing.io, std.Io.Dir.cwd(), input, a);
    const layered = try std.mem.replaceOwned(u8, a, text, ".patterns = &.{\"src/sample.zig\"}", ".patterns = &.{\"src/*.zig\"}");
    try std.testing.expect(!std.mem.eql(u8, text, layered));
    try dir.writeFile(std.testing.io, .{ .sub_path = "ci/layers.zig", .data = layered });
}

/// The roots tests' one build, whatever their sources: its tests step runs the sample's tests
/// and src/run.zig's, and its `check` compiles src/run.zig's tests again and src/compiled.zig's
/// without running them. A build each, the tests compiled a build runner each (3.5 s on a Mac).
const roots_build =
    \\const std = @import("std");
    \\const preflight = @import("preflight");
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const optimize = b.standardOptimizeOption(.{});
    \\    const module = b.addModule("preflight_sample", .{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
    \\    const test_step = b.step("test", "tests");
    \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
    \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "run-tests", .root_module = b.createModule(.{ .root_source_file = b.path("src/run.zig"), .target = target, .optimize = optimize }) })).step);
    \\    const check = b.step("check", "compile");
    \\    check.dependOn(&b.addTest(.{ .name = "again-tests", .root_module = b.createModule(.{ .root_source_file = b.path("src/run.zig"), .target = target, .optimize = optimize }) }).step);
    \\    check.dependOn(&b.addTest(.{ .name = "compiled-tests", .root_module = b.createModule(.{ .root_source_file = b.path("src/compiled.zig"), .target = target, .optimize = optimize }) }).step);
    \\    preflight.addCi(b, b, .{ .tests = test_step });
    \\}
    \\
;

test "lint fails a test artifact compiled and never run, and passes a root compiled again beside the run that runs it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try rootsFixture(a, tmp.dir, roots_build, &.{
        .{ "src/run.zig", "test \"run\" {}\n" },
        .{ "src/compiled.zig", "test \"compiled\" {}\n" },
    });
    // Without glint: which tests run is read from the configured build.
    const result = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    if (std.mem.find(u8, result.stderr, "src/compiled.zig: its tests are compiled (compiled-tests) and never run") == null) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "src/compiled.zig: its tests are compiled (compiled-tests) and never run") != null);
    // src/run.zig's tests are compiled again (again-tests) beside the run that runs them: no refusal.
    try std.testing.expectEqual(null, std.mem.find(u8, result.stderr, "src/run.zig: its tests are compiled"));
}

test "lint counts the tests a job runs within another as run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // src/compiled.zig's tests run in a step of their own, which a job within another runs.
    const build = try std.mem.replaceOwned(u8, a, roots_build, "    preflight.addCi(", "    b.step(\"soundness\", \"run the compiled tests\").dependOn(&b.addRunArtifact(b.addTest(.{ .name = \"soundness-tests\", .root_module = b.createModule(.{ .root_source_file = b.path(\"src/compiled.zig\"), .target = target, .optimize = optimize }) })).step);\n    preflight.addCi(");
    try rootsFixture(a, tmp.dir, build, &.{ .{ "src/run.zig", "test \"run\" {}\n" }, .{ "src/compiled.zig", "test \"compiled\" {}\n" } });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{\"jobs\": [{\"name\": \"soundness\", \"step\": \"soundness\", \"tiers\": [\"release\"], \"within\": \"documented snippets\"}]}\n" });
    // Without glint: which tests run is read from the configured build.
    const result = try lintFixtureWith(a, tmp.dir, &.{"-Dci-lint=false"});
    if (std.mem.find(u8, result.stderr, "and never run") != null) std.debug.print("{s}\n", .{result.stderr});
    // The roots were read, which the lint says of the same package without the job.
    try std.testing.expect(std.mem.find(u8, result.stderr, "preflight: phase the sources") != null);
    try std.testing.expectEqual(null, std.mem.find(u8, result.stderr, "and never run"));
}

test "lint takes a test root kept beside the package, in ci, without shipping it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A package whose only tests are its repository check's, as a C library's are: the
    // check runs under the tests step from ci/, which `sources` (what ships) leaves out.
    try rootsFixture(a, tmp.dir,
        \\const std = @import("std");
        \\const preflight = @import("preflight");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    _ = b.addModule("preflight_sample", .{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
        \\    const test_step = b.step("test", "tests");
        \\    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "check-tests", .root_module = b.createModule(.{ .root_source_file = b.path("ci/check.zig"), .target = target, .optimize = optimize }) })).step);
        \\    preflight.addCi(b, b, .{ .tests = test_step });
        \\}
        \\
    , &.{
        .{ "src/sample.zig", "pub const value = 1;\n" },
        .{ "ci/check.zig", "const rule = @import(\"rule.zig\");\ntest \"check\" {\n    _ = rule;\n}\n" },
        .{ "ci/rule.zig", "test \"rule\" {}\n" },
    });
    // The fixture's own test support is reached from its sample's tests, which this package has none of.
    try tmp.dir.deleteFile(std.testing.io, "src/testing/hardened.zig");
    const result = try lintFixture(a, tmp.dir);
    if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
}

test "the tests step fails a run root that holds no test" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try rootsFixture(a, tmp.dir, roots_build, &.{ .{ "src/run.zig", "pub const value = 1;\n" }, .{ "src/compiled.zig", "test \"compiled\" {}\n" } });
    const result = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    if (std.mem.find(u8, result.stderr, "src/run.zig") == null) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "src/run.zig (run-tests): the binary holds no test") != null);
}

test "a test artifact two runs run takes preflight's runner in both" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try rootsFixture(a, tmp.dir,
        \\const std = @import("std");
        \\const preflight = @import("preflight");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const module = b.addModule("preflight_sample", .{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
        \\    const tests = b.addTest(.{ .root_module = module });
        \\    const test_step = b.step("test", "tests");
        \\    test_step.dependOn(&b.addRunArtifact(tests).step);
        \\    test_step.dependOn(&b.addRunArtifact(tests).step);
        \\    preflight.addCi(b, b, .{ .tests = test_step });
        \\}
        \\
    , &.{});
    const result = try buildFixture(a, tmp.dir, &.{ "ci-test", "-Dci-lint=false" });
    if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
}

test "toolchain hosted runner prints the tests counted per root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try rootsFixture(a, tmp.dir, roots_build, &.{ .{ "src/run.zig", "test \"one\" {}\ntest \"two\" {}\n" }, .{ "src/compiled.zig", "test \"compiled\" {}\n" } });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{}" });
    const fixture_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const owner = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, root, a);
    const build = try std.Io.Dir.path.join(a, &.{ owner, "build.zig" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("STEP", "ci-test");
    try env.put("BUILD_ARGS", "-Dci-lint=false");
    try env.put("PREFLIGHT_SETUP", "false");
    // The fixture's build keeps its cache outside the fixture, as a hosted job's does
    // (`ZIG_LOCAL_CACHE_DIR` names the workspace's), and the counts are still printed.
    try env.put("ZIG_LOCAL_CACHE_DIR", try std.Io.Dir.path.join(a, &.{ owner, ".zig-cache", @import("suite_options").fixture_cache }));
    _ = env.swapRemove("GITHUB_STEP_SUMMARY");
    const result = try seam.build(a, std.testing.io, .{ .argv = try fixtureBuild(a, &.{ "--build-file", build, try a.print("-Drepo-root={s}", .{fixture_root}), "run" }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    const output = try std.mem.concat(a, u8, &.{ result.stdout, result.stderr });
    if (std.mem.find(u8, output, "src/sample.zig ") == null or std.mem.find(u8, output, "src/run.zig 2") == null) std.debug.print("{s}", .{output});
    try std.testing.expect(std.mem.find(u8, output, "src/sample.zig ") != null);
    try std.testing.expect(std.mem.find(u8, output, "src/run.zig 2") != null);
}

test "toolchain canonical sample declares its benchmark artifacts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sample = try std.Io.Dir.path.join(a, &.{ root, "sample" });
    const result = try seam.build(a, std.testing.io, .{ .argv = &.{ zig_exe, "build", "--cache-dir", try fixtureCache(a), "bench-build" }, .cwd = .{ .path = sample } });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
}

test "toolchain hardened selects LLVM for the native fuzz rebuild" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try afterGate(a, tmp.dir,
        \\const backend = b.step("backend-proof", "Require LLVM instrumentation for the native fuzz rebuild");
        \\if (tests.use_llvm != true) backend.dependOn(&b.addFail("hardened tests must select LLVM before fuzz instrumentation").step);
        \\
    );
    const result = try buildFixture(a, tmp.dir, &.{ "backend-proof", "-Dci-hardened=true" });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
}

test "toolchain a fuzzing build builds the fuzz step's tests with LLVM, and only a fuzzing build" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // The fixture fuzzes its tests (no fuzz step of its own): the step the fuzzer runs.
    try afterGate(a, tmp.dir,
        \\const backend = b.step("backend-proof", "Require LLVM for the fuzz step's tests");
        \\if (tests.use_llvm != true) backend.dependOn(&b.addFail("the fuzz step's tests are not built with LLVM").step);
        \\
    );
    const fuzzing = try buildFixture(a, tmp.dir, &.{ "backend-proof", "-Dci-fuzzing=true" });
    if (!command.succeeded(fuzzing)) std.debug.print("{s}", .{fuzzing.stderr});
    try std.testing.expect(command.succeeded(fuzzing));
    // Without it the backend stays the package's: the ci tier's test jobs build as they did.
    const plain = try buildFixture(a, tmp.dir, &.{"backend-proof"});
    try std.testing.expect(!command.succeeded(plain));
    try std.testing.expect(std.mem.find(u8, plain.stderr, "the fuzz step's tests are not built with LLVM") != null);
}

test "toolchain hardened leaves a module that takes its artifact's mode taking it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // Zig's test runner reads the tests from the `builtin` of its own mode: a
    // runner module raised to ReleaseSafe under a Debug root finds none.
    try edit(a, tmp.dir, "build.zig", "    preflight.addCi(b, b, .{",
        \\    tests.root_module.addImport("inherits", b.createModule(.{ .root_source_file = b.path("src/sample.zig") }));
        \\    preflight.addCi(b, b, .{
    );
    try afterGate(a, tmp.dir,
        \\const modes = b.step("modes-proof", "Require a module without a mode to keep taking its artifact's");
        \\if (tests.root_module.import_table.get("inherits").?.optimize != null) modes.dependOn(&b.addFail("hardened gave a module without a mode one of its own").step);
        \\
    );
    const result = try buildFixture(a, tmp.dir, &.{ "modes-proof", "-Dci-hardened=true" });
    if (!command.succeeded(result)) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
}

/// The option a configure is handed so that Zig refuses it: no build declares it.
const undeclared_option = "preflight-undeclared-probe";

/// The options a configure of the build in `dir` declared by the end of its first pass. Zig
/// refuses an option no build declared there, before it fetches a lazy package, and names each
/// one it has (`available option: "<name>"`).
fn declaredOptions(a: std.mem.Allocator, dir: std.Io.Dir) ![]const []const u8 {
    const result = try seam.build(a, std.testing.io, .{ .argv = &.{ zig_exe, "build", "--cache-dir", try fixtureCache(a), "--list-steps", "-D" ++ undeclared_option ++ "=x" }, .cwd = .{ .dir = .of(dir) } });
    if (std.mem.find(u8, result.stderr, "invalid option: \"" ++ undeclared_option ++ "\"") == null) {
        std.log.err("the configure took -D{s}, or failed before its first pass ended:\n{s}", .{ undeclared_option, result.stderr });
        return error.UndeclaredOptionTaken;
    }
    var names: std.ArrayList([]const u8) = .empty;
    const key = "available option: \"";
    var rest = result.stderr;
    while (std.mem.find(u8, rest, key)) |at| {
        const start = at + key.len;
        const end = std.mem.findScalarPos(u8, rest, start, '"') orelse break;
        try names.append(a, rest[start..end]);
        rest = rest[end..];
    }
    return names.items;
}

/// The manifest `text` with every lazy package out of reach, a dev dependency's as well: its
/// source one nothing serves and its hash one no cache holds (the real one's last characters
/// changed), so a configure meets each lazy dependency missing, as a runner's first configure
/// does on an empty cache, and the eager ones as the cache has them.
fn coldManifest(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var done: usize = 0;
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, ".lazy = true")) |at| {
        const open = std.mem.findLast(u8, text[0..at], ".{") orelse return error.InvalidManifest;
        const close = std.mem.findScalarPos(u8, text, at, '}') orelse return error.InvalidManifest;
        var body = text[open..close];
        for ([_][]const u8{ ".url = \"", ".hash = \"" }) |field| {
            const field_at = std.mem.find(u8, body, field) orelse return error.InvalidManifest;
            const value = field_at + field.len;
            const value_end = std.mem.findScalarPos(u8, body, value, '"') orelse return error.InvalidManifest;
            if (value_end - value < 8) return error.InvalidManifest;
            const replaced = if (field[1] == 'u') "file:///preflight-deliberately-missing-lazy-package" else try a.print("{s}cold00", .{body[value .. value_end - 6]});
            body = try std.mem.concat(a, u8, &.{ body[0..value], replaced, body[value_end..] });
        }
        try out.appendSlice(a, text[done..open]);
        try out.appendSlice(a, body);
        done = close;
        from = close;
    }
    try out.appendSlice(a, text[done..]);
    return out.items;
}

// preflight's build declares every option before its first lazy dependency's return. On a
// runner's empty cache the first configure pass ends at that return, and Zig refuses any option
// handed to it that the pass did not declare, before it fetches: `-Dtoolchain-runners`, declared
// past gantry's return, turned every hosted toolchain job red (eb6dcad, fixed in 92c8470), where
// any warm cache took it. Here the build is configured with every lazy package missing, and must
// declare all the options a configure with every package present declares.
test "every option preflight's build declares, a runner's first configure on an empty cache declares too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var owner = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer owner.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = try owner.readFileAlloc(io, "build.zig", a, .limited(1024 * 1024)) });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try coldManifest(a, try owner.readFileAlloc(io, "build.zig.zon", a, .limited(1024 * 1024))) });
    var sources = try owner.openDir(io, "src", .{ .iterate = true });
    defer sources.close(io);
    var walk = try sources.walk(a);
    defer walk.deinit();
    while (try walk.next(io)) |entry| {
        const dest = try a.print("src/{s}", .{entry.path});
        if (entry.kind == .directory) {
            try tmp.dir.createDirPath(io, dest);
        } else if (entry.kind == .file) {
            try tmp.dir.createDirPath(io, std.Io.Dir.path.dirname(dest).?);
            try tmp.dir.writeFile(io, .{ .sub_path = dest, .data = try sources.readFileAlloc(io, entry.path, a, .limited(1024 * 1024)) });
        }
    }
    const warm = try declaredOptions(a, owner);
    const cold = try declaredOptions(a, tmp.dir);
    try std.testing.expect(warm.len > 0);
    var late: usize = 0;
    for (warm) |name| {
        for (cold) |held| {
            if (std.mem.eql(u8, held, name)) break;
        } else {
            std.debug.print("preflight: -D{s} is declared only once the lazy packages are fetched: a runner's first configure on an empty cache refuses it; declare it before the build's first lazy return\n", .{name});
            late += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), late);
    // And the copy was cold: handed the options a hosted job hands it, its first pass ends at a
    // lazy dependency it then fails to fetch, and refuses none of them.
    const result = try seam.build(a, io, .{
        .argv = &.{ zig_exe, "build", "--cache-dir", try fixtureCache(a), "-Dci-bench-smoke=false", "-Dci-hardened=false", "-Dci-tsan=false", "-Dci-lint=false" },
        .cwd = .{ .dir = .of(tmp.dir) },
    });
    if (std.mem.find(u8, result.stderr, "invalid option:") != null or std.mem.find(u8, result.stderr, "fetching lazy dependency") == null) std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(!command.succeeded(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "invalid option:") == null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "fetching lazy dependency") != null);
}

test "owner cross objects preserve expected compile failure diagnostics without an emitted binary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\const preflight = @import("preflight");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const accept = b.option(bool, "accept", "unexpectedly accept the rejected input") orelse false;
        \\    const wrong = b.option(bool, "wrong", "emit the wrong diagnostic") orelse false;
        \\    const options = b.addOptions();
        \\    options.addOption(bool, "accept", accept);
        \\    options.addOption([]const u8, "message", if (wrong) "wrong projection diagnostic" else "expected projection diagnostic");
        \\    const step = b.step("test", "expected semantic failures and positive compilation");
        \\    const positives = b.addObject(.{ .name = "positive", .root_module = b.createModule(.{ .root_source_file = b.path("src/positive.zig"), .target = target }) });
        \\    step.dependOn(&positives.step);
        \\    for ([_]std.Build.Step.Compile.Kind{ .obj, .exe, .@"test" }) |kind| {
        \\        const rejected = std.Build.Step.Compile.create(b, .{
        \\            .name = b.fmt("rejected-{t}", .{kind}), .kind = kind,
        \\            .root_module = b.createModule(.{ .root_source_file = b.path("src/rejected.zig"), .target = target }),
        \\        });
        \\        rejected.root_module.addOptions("rejection_options", options);
        \\        rejected.expect_errors = .{ .contains = "expected projection diagnostic" };
        \\        // A semantic failure produces no file for the object/link graph.
        \\        step.dependOn(&rejected.step);
        \\    }
        \\    preflight.addCi(b, b, .{ .tests = step });
        \\    const projected = b.top_level_steps.get("ci-check").?;
        \\    for (projected.step.dependencies.items) |dependency| {
        \\        const artifact = dependency.cast(std.Build.Step.Compile) orelse continue;
        \\        if (!std.mem.startsWith(u8, artifact.name, "rejected-")) continue;
        \\        if (artifact.expect_errors == null) @panic("projection lost expected diagnostics");
        \\        if (artifact.generated_bin.unwrap() != null) @panic("projection requests a nonexistent failure binary");
        \\    }
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/rejected.zig", .data = "const options = @import(\"rejection_options\");\ncomptime { if (!options.accept) @compileError(options.message); }\npub fn main() void {}\ntest {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/positive.zig", .data = "export fn positive() u32 { return 7; }\n" });
    for ([_][]const u8{ "aarch64-linux-musl", "x86_64-macos", "aarch64-macos", "x86_64-windows-gnu", "aarch64-windows-gnu" }) |target| {
        const target_arg = try a.print("-Dtarget={s}", .{target});
        const good = try buildFixture(a, tmp.dir, &.{ "ci-check", target_arg, "-Dcpu=baseline", "-Dci-lint=false" });
        if (!command.succeeded(good)) std.debug.print("{s}", .{good.stderr});
        try std.testing.expect(command.succeeded(good));
        const wrong = try buildFixture(a, tmp.dir, &.{ "ci-check", target_arg, "-Dcpu=baseline", "-Dci-lint=false", "-Dwrong=true" });
        try std.testing.expect(!command.succeeded(wrong));
        try std.testing.expect(std.mem.find(u8, wrong.stderr, "wrong projection diagnostic") != null);
        try std.testing.expect(std.mem.find(u8, wrong.stderr, "should contain") != null);
        const accepted = try buildFixture(a, tmp.dir, &.{ "ci-check", target_arg, "-Dcpu=baseline", "-Dci-lint=false", "-Daccept=true" });
        try std.testing.expect(!command.succeeded(accepted));
        try std.testing.expect(std.mem.find(u8, accepted.stderr, "should contain") != null);
    }
    const native = try buildFixture(a, tmp.dir, &.{ "ci-link", "-Dci-lint=false" });
    if (!command.succeeded(native)) std.debug.print("{s}", .{native.stderr});
    try std.testing.expect(command.succeeded(native));
}

test "a job that builds the held git says why before it starts, and times the build in its summary" {
    // Its programs are scripts; Windows unpacks Git for Windows' release and builds none.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const digest: [64]u8 = @splat('0');
    for ([_][]const u8{ "ci", "bin", "store" }) |sub| try tmp.dir.createDirPath(io, sub);
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = try a.print("{{\"git\": {{\"version\": \"2.56.1\", \"sha256\": \"{s}\", \"windows\": {{\"x86_64\": \"{s}\", \"aarch64\": \"{s}\"}}}}}}", .{ digest, digest, digest }) });
    // An older git, and a Zig that builds nothing: what is read is what `prepare` says of it.
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/git", .data = "#!/bin/sh\necho 'git version 2.54.0'\n", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/zig", .data = "#!/bin/sh\necho \"built: $*\" >&2\n", .flags = .{ .permissions = .executable_file } });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    for ([_][]const u8{ "GITHUB_ENV", "GITHUB_OUTPUT", "BAY" }) |name| _ = env.swapRemove(name);
    try env.put("PATH", try a.print("{s}/bin:/usr/bin:/bin", .{base}));
    try env.put("RUNNER_TEMP", try a.print("{s}/store", .{base}));
    try env.put("GITHUB_STEP_SUMMARY", try a.print("{s}/summary", .{base}));
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").preflight, a);
    const ran = try seam.build(a, io, .{ .argv = &.{ program, "prepare", "--held-git" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    const why = try a.print("build git 2.56.1, as the machine's is older ({s}/bin/git, git version 2.54.0)", .{base});
    errdefer std.debug.print("{s}\n", .{ran.stderr});
    try std.testing.expect(command.succeeded(ran));
    const said = std.mem.find(u8, ran.stderr, try a.print("held-git: {s}\n", .{why})) orelse return error.TestExpectedReason;
    const built = std.mem.find(u8, ran.stderr, "built: build ci-held-git") orelse return error.TestExpectedBuild;
    try std.testing.expect(said < built);
    const summary = try seam.packageFile(io, tmp.dir, "summary", a);
    try std.testing.expect(std.mem.startsWith(u8, summary, try a.print("- phase `{s}`: ", .{why})));
}

test "a module's API docs open on its own root and hold the package's committed files it reaches, though a module of it is rooted at the repository's top" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // relic 0.31.1's shape: README.md is a module, so autodoc's sources hold every Zig file under
    // the repository's top, its caches among them; and visor 0.6.1's, whose docs opened on
    // another file than src/visor.zig.
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\const preflight = @import("preflight");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const module = b.addModule("sample", .{ .root_source_file = b.path("src/sample.zig"), .target = target, .optimize = optimize });
        \\    module.addImport("README.md", b.createModule(.{ .root_source_file = b.path("README.md") }));
        \\    const step = b.step("test", "Run the tests");
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
        \\    preflight.addCi(b, b, .{ .tests = step });
        \\}
        \\
    });
    try tmp.dir.createDirPath(io, ".zig-cache/o");
    for ([_]struct { []const u8, []const u8 }{
        .{ "src/sample.zig", "pub const other = @import(\"another.zig\");\n\ntest \"runs\" {}\n" },
        .{ "src/another.zig", "pub const x = 1;\n" },
        .{ "src/unreached.zig", "pub const y = 1;\n" },
        .{ ".zig-cache/o/cached.zig", "pub const secret = 1;\n" },
        .{ ".gitignore", "/.zig-cache/\n/zig-pkg\n" },
        .{ "summary", "" },
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    try fixtureGit(a, tmp.dir, &.{ "init", "-q" });
    try fixtureGit(a, tmp.dir, &.{ "add", "-A" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("GITHUB_STEP_SUMMARY", try tmp.dir.realPathFileAlloc(io, "summary", a));
    const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{"ci-api-docs"}), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    errdefer std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    // The archive a release publishes, opened: what the viewer reads, in its order.
    const archive = try seam.file(io, tmp.dir, ".zig-cache/preflight-pages/api-docs.tar.gz", a, .site);
    const sources = (try unpackedFile(a, archive, "sample/sources.tar")) orelse return error.TestExpectedSources;
    var reader: std.Io.Reader = .fixed(sources);
    var file_name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var link_name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var files: std.tar.Iterator = .init(&reader, .{ .file_name_buffer = &file_name, .link_name_buffer = &link_name });
    var names: std.ArrayList([]const u8) = .empty;
    while (try files.next()) |file| try names.append(a, try a.dupe(u8, file.name));
    try std.testing.expectEqualStrings("sample/src/sample.zig\nsample/src/another.zig", try std.mem.join(a, "\n", names.items));
    // The viewer itself, with them.
    for ([_][]const u8{ "sample/index.html", "sample/main.js", "sample/main.wasm" }) |part| try std.testing.expect(try unpackedFile(a, archive, part) != null);
    const summary = try seam.packageFile(io, tmp.dir, "summary", a);
    try std.testing.expect(std.mem.find(u8, summary, "- API docs: api-docs.tar.gz, 0.") != null);
    try std.testing.expect(std.mem.find(u8, summary, " MB, 1 modules\n") != null);
}

test "a module the package exports that is another package's is named and left out of its API docs, and one whose root its own build makes is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // visor's shape: it hands its users morse's own module. Here the
    // package is one beside the fixture, whose module's root is a file and whose build makes another's.
    try tmp.dir.createDirPath(io, "handed/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "handed/build.zig.zon", .data = ".{ .name = .handed, .version = \"0.1.0\", .fingerprint = 0x3745ab065d2c3b4a, .minimum_zig_version = \"0.17.0\", .paths = .{\"\"} }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "handed/build.zig", .data =
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.addModule("handed", .{ .root_source_file = b.path("src/handed.zig") });
        \\    _ = b.addModule("handed_table", .{ .root_source_file = b.addWriteFiles().add("table.zig", "pub const rows = 3;\n") });
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "handed/src/handed.zig", .data = "pub const handed = 1;\n" });
    try edit(a, tmp.dir, "build.zig.zon", ".dependencies = .{", ".dependencies = .{\n        .handed = .{ .path = \"handed\" },");
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n",
        \\    for ([_][]const u8{ "handed", "handed_table" }) |name| b.modules.put(b.allocator, name, b.dependency("handed", .{}).module(name)) catch @panic("OOM");
        \\    const tests = b.addTest(.{ .root_module = module });
        \\
    );
    try fixtureGit(a, tmp.dir, &.{ "init", "-q" });
    try fixtureGit(a, tmp.dir, &.{ "add", "build.zig", "build.zig.zon", "src", "handed" });
    const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{"ci-api-docs"}), .cwd = .{ .dir = .of(tmp.dir) } });
    errdefer std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    const said = try std.mem.concat(a, u8, &.{ result.stdout, result.stderr });
    for ([_][]const u8{ "handed", "handed_table" }) |name| try std.testing.expect(std.mem.find(u8, said, try a.print("api-docs: module `{s}` is the package handed's, which documents it: left out\n", .{name})) != null);
    const archive = try seam.file(io, tmp.dir, ".zig-cache/preflight-pages/api-docs.tar.gz", a, .site);
    try std.testing.expect(try unpackedFile(a, archive, "preflight_sample/index.html") != null);
    try std.testing.expectEqual(null, try unpackedFile(a, archive, "handed/index.html"));
    // What the package's own build writes, no commit holds.
    try edit(a, tmp.dir, "build.zig", "    const tests = b.addTest(.{ .root_module = module });\n", "    _ = b.addModule(\"made\", .{ .root_source_file = b.addWriteFiles().add(\"made.zig\", \"\"), .target = target });\n    const tests = b.addTest(.{ .root_module = module });\n");
    const refused = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{"ci-api-docs"}), .cwd = .{ .dir = .of(tmp.dir) } });
    try std.testing.expect(!command.succeeded(refused));
    if (std.mem.find(u8, refused.stderr, "ci-api-docs: module `made`: its root is no Zig file of the package") == null) std.debug.print("{s}\n", .{refused.stderr});
    try std.testing.expect(std.mem.find(u8, refused.stderr, "ci-api-docs: module `made`: its root is no Zig file of the package") != null);
}

/// The bytes of the file `name` in the gzip'd tar `archive`; null where it holds none.
fn unpackedFile(a: std.mem.Allocator, archive: []const u8, name: []const u8) !?[]const u8 {
    var input: std.Io.Reader = .fixed(archive);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var inflate: std.compress.flate.Decompress = .init(&input, .gzip, window);
    var files: hold.tar.Reader = .init(a, &inflate.reader, &.{}, .{});
    defer files.deinit();
    while (try files.next()) |file| {
        if (!std.mem.eql(u8, file.name, name)) continue;
        var bytes: std.Io.Writer.Allocating = .init(a);
        _ = try files.contents().streamRemaining(&bytes.writer);
        return bytes.written();
    }
    return null;
}

test "a program's package, which exports no module, passes the release tier's API docs step with none to publish and no archive to offer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(a, tmp.dir);
    // retrofit 0.1.0's shape: a program, and no module (b.addModule) of its own to export. Its
    // release run failed at this step.
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\const preflight = @import("preflight");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const root = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
        \\    b.installArtifact(b.addExecutable(.{ .name = "tool", .root_module = root }));
        \\    const step = b.step("test", "Run the tests");
        \\    step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = root })).step);
        \\    preflight.addCi(b, b, .{ .tests = step });
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub fn main() void {}\n\ntest \"runs\" {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "github-output", .data = "" });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("GITHUB_OUTPUT", try tmp.dir.realPathFileAlloc(io, "github-output", a));
    const result = try seam.build(a, io, .{ .argv = try fixtureBuild(a, &.{"ci-api-docs"}), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    if (!command.succeeded(result)) std.debug.print("{s}\n", .{result.stderr});
    try std.testing.expect(command.succeeded(result));
    const said = try std.mem.concat(a, u8, &.{ result.stdout, result.stderr });
    try std.testing.expect(std.mem.find(u8, said, "api-docs: the package exports no module of its own (b.addModule): no API docs to publish") != null);
    // The workflow's offer of the archive reads this, and skips: there is none.
    try std.testing.expectEqualStrings("docs=false\n", try tmp.dir.readFileAlloc(io, "github-output", a, .limited(1024)));
    try tmp.dir.access(io, ".zig-cache/preflight-pages/api-docs.none", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".zig-cache/preflight-pages/api-docs.tar.gz", .{}));
}
