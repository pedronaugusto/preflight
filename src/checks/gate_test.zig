//! `preflight gate` end to end (and lint's look at the caller, the same check before a push): a package in a git repository of its own, the preflight
//! program run as `bay gate` runs it, refusing what a release must not carry (a caller
//! other than `generate` makes, a manifest and a CHANGELOG at different releases, a public
//! declaration changed with no breaking entry). The program
//! gets PATH (on Windows, PATHEXT and SystemRoot beside it), a network that refuses it and what
//! the test sets, nothing else of the user's.
const std = @import("std");
const seam = @import("input.zig");
const src = @import("source.zig");
const plan_file = @import("plan_file.zig");
const matrix = @import("matrix.zig");
const test_options = @import("test_options");
const workflow = @import("workflow.zig");
const attributes = @import("attributes.zig");
const offline = @import("../testing/offline.zig");

const pin = "0000000000000000000000000000000000000000";

const Package = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,

    fn init() !*Package {
        return start(.bay);
    }

    /// A package developed with bay, preflight in its `.tools`, or one built with zig build alone.
    fn start(developed: enum { bay, zig }) !*Package {
        const p = try std.testing.allocator.create(Package);
        p.arena = .init(std.testing.allocator);
        p.tmp = std.testing.tmpDir(.{});
        const a = p.arena.allocator();
        const inherited = try std.testing.environ.createMap(a);
        p.env = .init(a);
        // A Windows program finds `git` on PATH by the extensions its own PATHEXT names.
        const kept: []const []const u8 = if (@import("builtin").target.os.tag == .windows) &.{ "PATH", "PATHEXT", "SystemRoot" } else &.{"PATH"};
        for (kept) |name| if (inherited.get(name)) |value| try p.env.put(name, value);
        try p.env.put("HOME", try p.tmp.dir.realPathFileAlloc(std.testing.io, ".", a));
        // The run's global cache, not one under that `HOME`: there each build the package's
        // lint configures compiled what Zig keeps there (its build runner's) from nothing, inside
        // the test's bound.
        try p.env.put("ZIG_GLOBAL_CACHE_DIR", try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, test_options.zig_global_cache, a));
        // The lint and `generate` configure the package's build, and bay under this `HOME`, new for
        // each test, asks the network for the manifest's Zig and then for the pin, a commit no
        // repository holds: refused here, where a stalled server would hold the test past its bound.
        try offline.refuse(&p.env);
        try p.env.put("GIT_CONFIG_NOSYSTEM", "1");
        try p.env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try p.git(&.{ "init", "-q", "-b", "main" });
        for ([_][2][]const u8{ .{ "user.name", "Preflight" }, .{ "user.email", "preflight@example.invalid" }, .{ "commit.gpgsign", "false" }, .{ "tag.gpgsign", "false" } }) |setting|
            try p.git(&.{ "config", setting[0], setting[1] });
        try p.write("build.zig.zon", if (developed == .bay) ".{\n    .name = .pkg,\n    .version = \"0.1.0\",\n    .minimum_zig_version = \"0.17.0\",\n    .paths = .{\"\"},\n    .tools = .{\n        .preflight = .{ .url = \"git+https://github.com/pedronaugusto/preflight#" ++ pin ++ "\", .hash = \"preflight-0.1.0-CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC\" },\n    },\n}\n" else ".{\n    .name = .pkg,\n    .version = \"0.1.0\",\n    .minimum_zig_version = \"0.17.0\",\n    .paths = .{\"\"},\n    .dependencies = .{\n        .preflight = .{ .url = \"git+https://github.com/pedronaugusto/preflight#" ++ pin ++ "\", .hash = \"preflight-0.1.0-CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC\", .lazy = true },\n    },\n}\n");
        try p.write("build.zig", "pub fn build(b: *@import(\"std\").Build) void {\n    _ = b.addModule(\"pkg\", .{ .root_source_file = b.path(\"src/a.zig\") });\n}\n");
        try p.write("src/a.zig", "pub fn run(size: usize) void {\n    _ = size;\n}\n");
        try p.write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - 2026-01-01\n\n### Added\n\n- First.\n");
        const config = "{}\n";
        try p.write("ci/workflow.json", config);
        // The plan is made from the manifest's Zig too, as `workflow.inputs` reads it.
        const inputs: matrix.Inputs = .{ .config = try src.parseValue(a, config), .facts = .{ .policy = .adapt, .zig = "0.17.0", .fuzzed = false, .sdk_targets = &.{} } };
        try p.write(".github/workflows/ci.yml", try workflow.render(a, inputs, .{ .commit = pin }, .{ .gate = "." }, false, if (developed == .bay) "ci/workflow.json: bay generate" else "ci/workflow.json: zig build generate", 0));
        try p.write(plan_file.path, try plan_file.render(a, inputs, "ci.yml"));
        var problem: []const u8 = "";
        try p.write(attributes.path, try attributes.render(a, &.{}, &problem));
        try p.git(&.{ "add", "-A" });
        try p.git(&.{ "commit", "-q", "-m", "First" });
        try p.git(&.{ "tag", "v0.1.0" });
        return p;
    }

    fn deinit(p: *Package) void {
        p.tmp.cleanup();
        p.arena.deinit();
        std.testing.allocator.destroy(p);
    }

    fn write(p: *Package, path: []const u8, data: []const u8) !void {
        if (std.Io.Dir.path.dirname(path)) |dir| try p.tmp.dir.createDirPath(std.testing.io, dir);
        try p.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn git(p: *Package, args: []const []const u8) !void {
        const result = try seam.build(p.arena.allocator(), std.testing.io, .{ .argv = try std.mem.concat(p.arena.allocator(), []const u8, &.{ &.{"git"}, args }), .cwd = .{ .dir = p.tmp.dir }, .environ_map = &p.env });
        if (result.term != .exited or result.term.exited != 0) {
            std.debug.print("git {s}: {s}\n", .{ args[0], result.stderr });
            return error.FixtureCommandFailed;
        }
    }

    /// `preflight gate` as the package's build runs it, with the module it exports.
    fn gate(p: *Package) !seam.Ran {
        return p.preflight(&.{ "gate", "--module", "build.zig=build.zig", "--module", "pkg=src/a.zig" });
    }

    /// The preflight program run in the package with `args`.
    fn preflight(p: *Package, args: []const []const u8) !seam.Ran {
        return p.preflightIn(".", args);
    }

    /// The preflight program run in `directory`, another package of the repository.
    fn preflightIn(p: *Package, directory: []const u8, args: []const []const u8) !seam.Ran {
        const program = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, test_options.preflight, p.arena.allocator());
        var dir = try p.tmp.dir.openDir(std.testing.io, directory, .{});
        defer dir.close(std.testing.io);
        return seam.build(p.arena.allocator(), std.testing.io, .{ .argv = try std.mem.concat(p.arena.allocator(), []const u8, &.{ &.{program}, args }), .cwd = .{ .dir = dir }, .environ_map = &p.env });
    }

    /// A second package of the repository, in `directory`, as the first is but with no caller.
    fn beside(p: *Package, directory: []const u8) !void {
        const a = p.arena.allocator();
        for ([_][]const u8{ "build.zig.zon", "build.zig", "src/a.zig", "CHANGELOG.md" }) |path|
            try p.write(try a.print("{s}/{s}", .{ directory, path }), try p.text(path));
        try p.write(try a.print("{s}/ci/workflow.json", .{directory}), "{\"targets\":[\"x86_64-linux-gnu\"]}\n");
        try p.git(&.{ "add", "-A" });
        try p.git(&.{ "commit", "-q", "-m", "A package beside the first" });
    }

    fn text(p: *Package, path: []const u8) ![]const u8 {
        return p.tmp.dir.readFileAlloc(std.testing.io, path, p.arena.allocator(), .limited(1 << 20));
    }
};

/// The gate refused, saying `said`, and passed nothing.
fn refused(result: seam.Ran, said: []const u8) !void {
    if (result.term != .exited or result.term.exited != 1 or std.mem.find(u8, result.stderr, said) == null) {
        std.debug.print("expected a refusal saying:\n{s}\nstdout:\n{s}\nstderr:\n{s}\n", .{ said, result.stdout, result.stderr });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.find(u8, result.stdout, "gate: ") == null);
}

test "the gate refuses a public declaration changed with no breaking entry" {
    const p = try Package.init();
    defer p.deinit();
    try p.write("src/a.zig", "pub fn run(size: u32) void {\n    _ = size;\n}\n");
    try p.write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n### Changed\n\n- A smaller size.\n\n## [0.1.0] - 2026-01-01\n\n### Added\n\n- First.\n");
    try p.git(&.{ "commit", "-q", "-am", "Smaller" });
    try refused(try p.gate(), "removed or changed these public declarations");
}

test "the gate refuses a repository whose .gitattributes is missing or not what generate makes" {
    const p = try Package.init();
    defer p.deinit();
    // datapad's first ci run: no file, and a Windows checkout wrote its spec texts with CRLF.
    try p.git(&.{ "rm", "-q", attributes.path });
    try p.git(&.{ "commit", "-q", "-m", "No attributes" });
    try refused(try p.gate(), ".gitattributes is missing: what generate makes");
    // A binary path declared and the file not made again.
    try p.write(attributes.path, "* text=auto eol=lf\n");
    try p.write("ci/preflight.json", "{\"binary\":[\"testdata/**\"]}\n");
    try p.git(&.{ "add", "-A" });
    try p.git(&.{ "commit", "-q", "-m", "Bytes declared" });
    try refused(try p.gate(), ".gitattributes is not what generate makes for this package's ci/preflight.json");
}

test "the gate refuses a manifest and a CHANGELOG at different releases" {
    const p = try Package.init();
    defer p.deinit();
    try p.write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n\n## [0.1.1] - 2026-01-02\n\n### Fixed\n\n- A fix.\n\n## [0.1.0] - 2026-01-01\n\n### Added\n\n- First.\n");
    try p.git(&.{ "commit", "-q", "-am", "Half a release" });
    try refused(try p.gate(), ".version is 0.1.0 and CHANGELOG.md's newest release is 0.1.1");
}

test "the gate refuses a caller that is not what generate makes for the package's configuration" {
    const p = try Package.init();
    defer p.deinit();
    try p.write("ci/workflow.json", "{\"targets\":[\"x86_64-linux-gnu\"]}\n");
    try p.git(&.{ "commit", "-q", "-am", "A target, the caller left as it was" });
    try refused(try p.gate(), ".github/workflows/ci.yml is not what generate makes for this package's pins and ci/workflow.json: run `bay generate`");
}

test "the gate and the lint refuse a caller changed in the lines it is found by, and a package with none is said to have none" {
    const p = try Package.init();
    defer p.deinit();
    const made = try p.text(".github/workflows/ci.yml");
    const a = p.arena.allocator();
    // A trigger gone with each: a comment over the first line, and the gate in another directory.
    const without = try std.mem.replaceOwned(u8, a, made, "  pull_request:\n", "");
    try std.testing.expect(without.len < made.len);
    for ([_][]const u8{
        try a.print("# Licensed as the package.\n{s}", .{without}),
        try std.mem.replaceOwned(u8, a, without, "      working-directory: \".\"\n", "      working-directory: \"elsewhere\"\n"),
    }) |changed| {
        try p.write(".github/workflows/ci.yml", changed);
        try p.git(&.{ "commit", "-q", "-am", "The caller changed by hand" });
        const said = ".github/workflows/ci.yml runs preflight's jobs and is no caller `generate` makes";
        try refused(try p.gate(), said);
        const linted = try p.preflight(&.{ "lint", "--half", "source" });
        try std.testing.expect(linted.term == .exited and linted.term.exited != 0);
        try std.testing.expect(std.mem.find(u8, linted.stderr, said) != null);
        // As it says, `generate` makes it again.
        const generated = try p.preflight(&.{"generate"});
        try std.testing.expect(generated.term == .exited and generated.term.exited == 0);
        try std.testing.expectEqualStrings(made, try p.text(".github/workflows/ci.yml"));
        try p.git(&.{ "commit", "-q", "-am", "Generated" });
    }
    try p.git(&.{ "rm", "-q", ".github/workflows/ci.yml" });
    try p.git(&.{ "commit", "-q", "-m", "No caller" });
    const bare = try p.gate();
    try std.testing.expect(bare.term == .exited and bare.term.exited == 0);
    try std.testing.expect(std.mem.find(u8, bare.stdout, "the package has no caller") != null);
    try std.testing.expect(std.mem.find(u8, bare.stdout, "the caller, the version") == null);
}

test "lint refuses a stale caller before a push, not first at a release's gate, and passes it once generated" {
    const p = try Package.init();
    defer p.deinit();
    const said = ".github/workflows/ci.yml is not what generate makes for this package's pins and ci/workflow.json: run `bay generate`";
    // strand's case: ci/workflow.json changed, the caller never generated again.
    try p.write("ci/workflow.json", "{\"targets\":[\"x86_64-linux-gnu\"]}\n");
    try p.git(&.{ "commit", "-q", "-am", "A target, the caller left as it was" });
    const stale = try p.preflight(&.{ "lint", "--half", "source" });
    if (stale.term != .exited or stale.term.exited == 0 or std.mem.find(u8, stale.stderr, said) == null) {
        std.debug.print("expected lint to refuse, saying:\n{s}\nstderr:\n{s}\n", .{ said, stale.stderr });
        return error.TestUnexpectedResult;
    }
    const generated = try p.preflight(&.{"generate"});
    try std.testing.expect(generated.term == .exited and generated.term.exited == 0);
    try p.git(&.{ "commit", "-q", "-am", "Generated" });
    const current = try p.preflight(&.{ "lint", "--half", "source" });
    if (std.mem.find(u8, current.stderr, "is not what generate makes") != null) {
        std.debug.print("lint refused a current caller:\n{s}\n", .{current.stderr});
        return error.TestUnexpectedResult;
    }
}

test "an edited plan fails the lint, a missing one the gate, and generate makes it again" {
    const p = try Package.init();
    defer p.deinit();
    const made = try p.text(plan_file.path);
    // A tier said to run by no dispatch.
    const edited = try std.mem.replaceOwned(u8, p.arena.allocator(), made, "\"dispatch\": true", "\"dispatch\": false");
    try std.testing.expect(!std.mem.eql(u8, made, edited));
    try p.write(plan_file.path, edited);
    try p.git(&.{ "commit", "-q", "-am", "The plan changed by hand" });
    const linted = try p.preflight(&.{ "lint", "--half", "source" });
    try std.testing.expect(linted.term == .exited and linted.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, linted.stderr, "ci/plan.json is not what generate makes for this package's ci/workflow.json: run `bay generate`") != null);
    try p.git(&.{ "rm", "-q", plan_file.path });
    try p.git(&.{ "commit", "-q", "-m", "No plan" });
    try refused(try p.gate(), "ci/plan.json is missing: what generate makes");
    const generated = try p.preflight(&.{"generate"});
    try std.testing.expect(generated.term == .exited and generated.term.exited == 0);
    try std.testing.expectEqualStrings(made, try p.text(plan_file.path));
}

test "a package of a repository whose ci.yml is another package's caller has its own made beside it" {
    const p = try Package.init();
    defer p.deinit();
    try p.beside("b");
    const first = try p.text(".github/workflows/ci.yml");
    // Made, then found by its gate's directory and made again in the same file.
    for (0..2) |_| {
        const generated = try p.preflightIn("b", &.{"generate"});
        if (generated.term != .exited or generated.term.exited != 0) std.debug.print("{s}\n", .{generated.stderr});
        try std.testing.expect(generated.term == .exited and generated.term.exited == 0);
        try std.testing.expect(std.mem.find(u8, generated.stderr, "generate: .github/workflows/ci-b.yml is current") != null);
        try std.testing.expectEqualStrings(first, try p.text(".github/workflows/ci.yml"));
    }
    const own = try p.text(".github/workflows/ci-b.yml");
    try std.testing.expect(std.mem.find(u8, own, "      working-directory: \"b\"\n") != null);
    // Its plan file is in its own directory, and names its own workflow.
    try std.testing.expect(std.mem.find(u8, try p.text("b/ci/plan.json"), "\"workflow\": \"ci-b.yml\"") != null);
    // Its runs are its own: neither package's cancels the other's.
    try std.testing.expect(std.mem.find(u8, own, "\n  group: ci-b-${{") != null);
    try std.testing.expect(std.mem.find(u8, first, "\n  group: ci-${{") != null);
    // The first package's caller, taken for the second's name, is never written over.
    try p.git(&.{ "mv", ".github/workflows/ci.yml", ".github/workflows/ci-c.yml" });
    try p.write(".github/workflows/ci.yml", own);
    try p.tmp.dir.deleteFile(std.testing.io, ".github/workflows/ci-b.yml");
    try p.beside("c");
    const taken = try p.preflightIn("c", &.{"generate"});
    try std.testing.expect(taken.term == .exited and taken.term.exited == 1);
    try std.testing.expect(std.mem.find(u8, taken.stderr, ".github/workflows/ci.yml and .github/workflows/ci-c.yml are each another package's caller") != null);
}

test "a package is not given the caller of one inside it whose gate runs in a directory of its own" {
    const p = try Package.init();
    defer p.deinit();
    try p.git(&.{ "rm", "-q", ".github/workflows/ci.yml" });
    try p.beside("b");
    try p.write("b/sample/README.md", "Where its gate runs.\n");
    const nested = try p.preflightIn("b", &.{ "generate", "--working-directory", "b/sample" });
    if (nested.term != .exited or nested.term.exited != 0) std.debug.print("{s}\n", .{nested.stderr});
    try std.testing.expect(nested.term == .exited and nested.term.exited == 0);
    const theirs = try p.text(".github/workflows/ci.yml");
    try std.testing.expect(std.mem.find(u8, theirs, "      working-directory: \"b/sample\"\n      package-directory: \"b\"\n") != null);
    const top = try p.preflight(&.{"generate"});
    if (top.term != .exited or top.term.exited != 0) std.debug.print("{s}\n", .{top.stderr});
    try std.testing.expect(top.term == .exited and top.term.exited == 0);
    try std.testing.expectEqualStrings(theirs, try p.text(".github/workflows/ci.yml"));
    try std.testing.expect(std.mem.find(u8, try p.text(".github/workflows/ci-top.yml"), "      working-directory: \".\"\n") != null);
}

test "two packages of a repository hold one .gitattributes, with the files each holds as bytes" {
    const p = try Package.init();
    defer p.deinit();
    try p.write("ci/preflight.json", "{\"binary\":[\"testdata/**\"]}\n");
    try p.beside("b");
    try p.write("b/ci/preflight.json", "{\"binary\":[\"*.bin\"]}\n");
    try p.git(&.{ "add", "-A" });
    try p.git(&.{ "commit", "-q", "-m", "Bytes declared" });
    // The second's joins once it has a caller, and whichever generates last makes the same file.
    for ([_][]const u8{ "b", ".", "b" }) |directory| {
        const generated = try p.preflightIn(directory, &.{"generate"});
        if (generated.term != .exited or generated.term.exited != 0) std.debug.print("{s}\n", .{generated.stderr});
        try std.testing.expect(generated.term == .exited and generated.term.exited == 0);
        try std.testing.expect(std.mem.find(u8, try p.text(attributes.path), "\ntestdata/** binary\nb/**/*.bin binary\n") != null);
    }
    try p.git(&.{ "add", "-A" });
    try p.git(&.{ "commit", "-q", "-m", "Generated" });
    for ([_][]const u8{ ".", "b" }) |directory| {
        const linted = try p.preflightIn(directory, &.{ "lint", "--half", "source" });
        if (std.mem.find(u8, linted.stderr, "what generate makes") != null) {
            std.debug.print("lint in {s} refused what generate made:\n{s}\n", .{ directory, linted.stderr });
            return error.TestUnexpectedResult;
        }
    }
}

test "generate leaves a .gitattributes it did not make as it was while it holds a rule the one made would drop" {
    const p = try Package.init();
    defer p.deinit();
    const written = "*.psd filter=lfs diff=lfs merge=lfs -text\n";
    try p.write(attributes.path, written);
    try refused(try p.preflight(&.{"generate"}), attributes.path ++ " is not preflight's, and it holds what generate would drop: `*.psd filter=lfs diff=lfs merge=lfs -text`");
    try std.testing.expectEqualStrings(written, try p.text(attributes.path));
    try p.write(attributes.path, "* text=auto eol=lf\n");
    const made = try p.preflight(&.{"generate"});
    if (made.term != .exited or made.term.exited != 0) std.debug.print("{s}\n", .{made.stderr});
    try std.testing.expect(made.term == .exited and made.term.exited == 0);
    try std.testing.expect(std.mem.startsWith(u8, try p.text(attributes.path), "# Made by preflight's"));
}

test "generate leaves a workflow it did not make as it was until each of its jobs is let go" {
    const p = try Package.init();
    defer p.deinit();
    const path = ".github/workflows/ci.yml";
    const written = "on: push\njobs:\n    deploy:\n        runs-on: ubuntu-latest\n        steps:\n            - run: ./deploy\n";
    try p.write(path, written);
    try refused(try p.preflight(&.{"generate"}), path ++ " is not preflight's, and it holds the job deploy; declare in ci/workflow.json what the package keeps of it");
    try std.testing.expectEqualStrings(written, try p.tmp.dir.readFileAlloc(std.testing.io, path, p.arena.allocator(), .limited(1024 * 1024)));
    const dropped = try p.preflight(&.{ "generate", "--drop", "deploy" });
    try std.testing.expect(dropped.term == .exited and dropped.term.exited == 0);
    const made = try p.tmp.dir.readFileAlloc(std.testing.io, path, p.arena.allocator(), .limited(1024 * 1024));
    try std.testing.expect(std.mem.startsWith(u8, made, workflow.header));
}

test "the gate changes nothing in the package: a key it refuses stays as written" {
    const p = try Package.init();
    defer p.deinit();
    const config = "{\"lnad\":true}\n";
    try p.write("ci/workflow.json", config);
    try p.git(&.{ "commit", "-q", "-am", "A key the planner does not read" });
    try refused(try p.gate(), "ci/workflow.json: refused: `lnad` is not a key of this file");
    const kept = try p.tmp.dir.readFileAlloc(std.testing.io, "ci/workflow.json", p.arena.allocator(), .limited(4096));
    try std.testing.expectEqualStrings(config, kept);
}

test "a key neither file holds is refused by name, with the file it belongs in" {
    const p = try Package.init();
    defer p.deinit();
    try p.write("ci/workflow.json", "{\"test_dependencies\":[\"shakedown\"]}\n");
    try p.git(&.{ "commit", "-q", "-am", "A source checks key in the workflow's file" });
    try refused(try p.gate(), "ci/workflow.json: refused: `test_dependencies` is not a key of this file: `test_dependencies` belongs in ci/preflight.json");
}

test "a local action the workflows use is checked wherever it lives, its own uses followed" {
    const p = try Package.init();
    defer p.deinit();
    try p.write(".github/workflows/other.yml", "name: Other\non: push\njobs:\n  one:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: ./ci/actions/setup\n      - uses: ./ci/actions/missing\n");
    try p.write("ci/actions/setup/action.yml", "name: Setup\nruns:\n  using: composite\n  steps:\n    - uses: ./ci/actions/inner\n");
    try p.write("ci/actions/inner/action.yml", "name: Inner\nruns:\n  using: composite\n  steps:\n    - uses: actions/checkout@v4\n");
    try p.git(&.{ "add", "-A" });
    try p.git(&.{ "commit", "-q", "-m", "Local actions outside .github" });
    const result = try p.gate();
    for ([_][]const u8{ "gate: ci/actions/inner/action.yml:5: `uses: actions/checkout@v4` names no commit", "gate: `uses: ./ci/actions/missing` names no action" }) |said| {
        if (std.mem.find(u8, result.stderr, said) == null) {
            std.debug.print("expected:\n{s}\nstderr:\n{s}\n", .{ said, result.stderr });
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(result.term == .exited and result.term.exited == 1);
}

test "the action at the repository's top, used as `./`, is checked as any other local action is" {
    const p = try Package.init();
    defer p.deinit();
    try p.write(".github/workflows/other.yml", "name: Other\non: push\njobs:\n  one:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: ./\n");
    try p.git(&.{ "add", "-A" });
    try p.git(&.{ "commit", "-q", "-m", "A use of no action" });
    try refused(try p.gate(), "gate: `uses: ./` names no action: the repository's top holds no action.yml");
    try p.write("action.yml", "name: Top\nruns:\n  using: composite\n  steps:\n    - uses: actions/checkout@v4\n");
    try p.git(&.{ "add", "-A" });
    try p.git(&.{ "commit", "-q", "-m", "The action, taking another by tag" });
    try refused(try p.gate(), "gate: action.yml:5: `uses: actions/checkout@v4` names no commit");
}

test "the source lint refuses a workflow or action GitHub cannot load: a key given twice in one mapping" {
    const p = try Package.init();
    defer p.deinit();
    // preflight a6b784b's setup action gave an input two `default:` lines; GitHub failed every
    // job of its ci 50159536078 at load, and the lint, which read no action, had passed it.
    try p.write(".github/actions/setup/action.yml", "name: Setup\ninputs:\n  count:\n    description: The count\n    default: ''\n    default: ''\nruns:\n  using: composite\n  steps:\n    - run: true\n      shell: bash\n");
    try p.git(&.{ "add", "-A" });
    try p.git(&.{ "commit", "-q", "-m", "An action with a key given twice" });
    const result = try p.preflight(&.{ "lint", "--half", "source" });
    const said = ".github/actions/setup/action.yml:6: a key is given twice in one mapping";
    if (result.term != .exited or result.term.exited == 0 or std.mem.find(u8, result.stderr, said) == null) {
        std.debug.print("expected lint to refuse, saying:\n{s}\nstderr:\n{s}\n", .{ said, result.stderr });
        return error.TestUnexpectedResult;
    }
}

test "a use of preflight's checkout names preflight's own action: at the top in preflight's repository, the run's preflight-ref elsewhere" {
    const p = try Package.init();
    defer p.deinit();
    // zig.yml as preflight's: its actions named where it checks preflight out.
    try p.write(".github/workflows/zig.yml", "name: Zig\non: workflow_call\njobs:\n  one:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: ./.preflight/.github/actions/setup\n      - uses: ./.preflight/ci/actions/setup\n      - uses: ./.preflight/ci/actions/missing\n");
    try p.write(".github/actions/setup/action.yml", "name: Setup\nruns:\n  using: composite\n  steps:\n    - run: true\n      shell: bash\n");
    try p.write("ci/actions/setup/action.yml", "name: Setup\nruns:\n  using: composite\n  steps:\n    - uses: actions/checkout@v4\n");
    try p.git(&.{ "add", "-A" });
    try p.git(&.{ "commit", "-q", "-m", "Uses of preflight's checkout, in a repository not preflight's" });
    const elsewhere = try p.gate();
    if (std.mem.find(u8, elsewhere.stderr, "names no action") != null or std.mem.find(u8, elsewhere.stderr, "ci/actions/setup/action.yml") != null) {
        std.debug.print("a repository not preflight's followed preflight's checkout:\n{s}\n", .{elsewhere.stderr});
        return error.TestUnexpectedResult;
    }
    // Preflight's own caller runs its own commit: the same uses are its actions at the top.
    try p.write(".github/workflows/own.yml", "name: Own\non: push\njobs:\n  ci:\n    uses: ./.github/workflows/zig.yml\n    with:\n      preflight-ref: ${{ github.sha }}\n");
    try p.git(&.{ "add", "-A" });
    try p.git(&.{ "commit", "-q", "-m", "Preflight's own caller" });
    const own = try p.gate();
    for ([_][]const u8{ "gate: ci/actions/setup/action.yml:5: `uses: actions/checkout@v4` names no commit", "gate: `uses: ./ci/actions/missing` names no action" }) |said| {
        if (std.mem.find(u8, own.stderr, said) == null) {
            std.debug.print("expected:\n{s}\nstderr:\n{s}\n", .{ said, own.stderr });
            return error.TestUnexpectedResult;
        }
    }
    if (std.mem.find(u8, own.stderr, "./.github/actions/setup") != null) {
        std.debug.print("preflight's action at the top was refused:\n{s}\n", .{own.stderr});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(own.term == .exited and own.term.exited == 1);
}

test "a package without bay is told to run `zig build generate`, the command it has" {
    const p = try Package.start(.zig);
    defer p.deinit();
    try p.write("ci/workflow.json", "{\"targets\":[\"x86_64-linux-gnu\"]}\n");
    try p.git(&.{ "commit", "-q", "-am", "A target, the caller left as it was" });
    try refused(try p.gate(), ".github/workflows/ci.yml is not what generate makes for this package's pins and ci/workflow.json: run `zig build generate`");
}

test "a package carrying what a release needs passes the gate, which runs no job" {
    const p = try Package.init();
    defer p.deinit();
    const result = try p.gate();
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ result.stdout, result.stderr });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.find(u8, result.stdout, "bay releases a head once every job of its release tier ran green there") != null);
}

test "the documented snippets are checked on their own, a broken one named where the lint refuses its configuration" {
    const p = try Package.init();
    defer p.deinit();
    // A glint.json that is refused (A002 is no rule of glint's), and a README block
    // that is not what its example makes: the snippets are judged all the same.
    try p.write("glint.json", "{\"rules\":[{\"id\":\"A002\",\"level\":\"gate\"}]}\n");
    try p.write("ci/preflight.json", "{\"docs\":{\"usage\":{\"source\":\"usage.zig\",\"region\":\"usage\",\"module\":\"pkg\"}}}\n");
    try p.write("usage.zig", "const pkg = @import(\"pkg\");\npub fn main() void {\n    // --- README:usage ---\n    pkg.run(1);\n    // --- README:usage ---\n}\n");
    try p.write("README.md", "<!-- BEGIN GENERATED usage -->\nstale\n<!-- END GENERATED -->\n");
    const stale = try p.preflight(&.{"snippets"});
    try std.testing.expect(stale.term == .exited and stale.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, stale.stderr, "README.md:2: generated block 'usage' differs from its example: it has `stale`") != null);
    // Written as the example makes it, the snippets pass, whatever the lint says of the rest.
    try p.write("README.md", "<!-- BEGIN GENERATED usage -->\n```zig\nconst pkg = @import(\"pkg\");\n\npkg.run(1);\n```\n<!-- END GENERATED -->\n");
    const current = try p.preflight(&.{"snippets"});
    if (current.term != .exited or current.term.exited != 0) {
        std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ current.stdout, current.stderr });
        return error.TestUnexpectedResult;
    }
}
