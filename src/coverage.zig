//! Coverage reports, the nightly tier's coverage job: `ci-coverage` runs the package's tests again
//! in a coverage build (`-Dci-coverage`), whose modules are compiled from the package's sources
//! instrumented as `go test -cover` instruments a package (`checks/instrument.zig`): a counter per
//! run of statements and per arm of each branch, each a byte of one counters module that every
//! instrumented module and the test runner import. Each run's tests' process dumps its counters
//! as it ends (`runner.zig`), and preflight's program reads them against the map the
//! instrumentation wrote into the package's lines and arms, per file (`checks/coverage.zig`).
//! The instrumentation is the source's, so the job runs on any host and backend.
const std = @import("std");
const configure = @import("configure.zig");
const hardened = @import("hardened.zig");
const record = @import("record.zig");
const Tool = @import("tool.zig").Tool;

/// The module the instrumented files and the runner import (`checks/instrument.zig`'s `module`).
const counters_module = "preflight_coverage";
/// Under the instrumented tree, the counters module's root (`checks/instrument.zig`).
const counters_root = ".preflight-coverage/counters.zig";

/// The step, `ci-coverage`: the tests the package gives preflight, alone (`ci-test`), run again
/// in a coverage build on this build's cache, then the report. In that coverage build
/// (`-Dci-coverage`), `instrumented` are the steps whose tests it instruments, those among them:
/// the package's own `test` step may hold more (bay's, its release tests too), which would
/// compile for a runner that dumps counters with none to dump.
pub fn add(b: *std.Build, package: *std.Build, instrumented: ?[]const *std.Build.Step, tool: Tool) void {
    if (instrumented) |roots| instrument(b, package, roots, tool);
    const run = tool.run(b);
    run.addArgs(&.{ "coverage", "--package" });
    run.addDirectoryArg2(package.path("."), .{});
    run.addArg("--cache");
    run.addDirectoryArg2(std.Build.LazyPath.cache_root, .{});
    run.addArg("--");
    run.addArgs(configure.rerun(b, package));
    run.addArgs(&.{ "ci-test", "-Dci-coverage=true", "-Dci-lint=false", "-Dci-bench-smoke=false", "--cache-dir" });
    run.addDirectoryArg2(std.Build.LazyPath.cache_root, .{});
    hardened.forward(b, run);
    run.setCwd(package.path("."));
    run.has_side_effects = true;
    const step = configure.claim(b, "ci-coverage", "The coverage job: the tests run again built from the package's sources instrumented with counters, then the package's lines and arms they ran, per file");
    step.dependOn(&run.step);
}

/// A coverage build's (`-Dci-coverage`): each module of the package's that a test of `roots`
/// compiles (the package's or this build's, rooted in the package's files; never a dependency's,
/// nor the runner's own) is compiled from the instrumented tree `preflight instrument` writes of
/// the package, and imports the counters module, as each test's root module does for its runner.
/// The tree is written at every run, as its sources are the package's files, which no input of a
/// run states. Each run of a test runs whatever the cache holds: a run Zig took from it would
/// dump nothing.
fn instrument(b: *std.Build, package: *std.Build, roots: []const *std.Build.Step, tool: Tool) void {
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var found: Found = .{};
    for (roots) |step| walk(b, package, step, &seen, &found);
    if (found.tests.items.len == 0) return;
    const run = tool.run(b);
    run.addArgs(&.{ "instrument", "--package" });
    run.addDirectoryArg2(package.path("."), .{});
    run.addArg("--cache");
    run.addDirectoryArg2(std.Build.LazyPath.cache_root, .{});
    run.addArg("--out");
    const tree = run.addOutputDirectoryArg2("tree", .{});
    for (found.modules.values()) |root| run.addArgs(&.{ "--root", root });
    run.has_side_effects = true;
    const counters = b.createModule(.{ .root_source_file = tree.path(b, counters_root) });
    for (found.modules.keys(), found.modules.values()) |module, root| {
        module.root_source_file = tree.path(b, root);
        module.addImport(counters_module, counters);
    }
    for (found.tests.items) |artifact| {
        if (artifact.root_module.import_table.get(counters_module) == null) artifact.root_module.addImport(counters_module, counters);
        artifact.step.dependOn(&run.step);
    }
    // A graph read before the imports above (`Module.getGraph` keeps the first it makes) would
    // leave the counters module out of the compile.
    for (found.compiles.items) |compile| compile.root_module.cached_graph = .{ .modules = &.{}, .names = &.{} };
}

/// The root modules of the tests a coverage build instruments (`instrument`): every test the
/// coverage build's `roots` reach. The runner counts in these alone (`record.Options.coverage`):
/// a test the build compiles beyond them, a ThreadSanitizer step's (warp's `concurrent`), imports
/// no counters module and has none to dump. Read before the runner is given (`record.add`).
pub fn tested(b: *std.Build, roots: []const *std.Build.Step) std.AutoHashMapUnmanaged(*std.Build.Module, void) {
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var modules: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
    for (roots) |step| testsUnder(b, step, &seen, &modules);
    return modules;
}

fn testsUnder(b: *std.Build, step: *std.Build.Step, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void), modules: *std.AutoHashMapUnmanaged(*std.Build.Module, void)) void {
    if ((seen.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) return;
    if (step.cast(std.Build.Step.Compile)) |artifact| if (artifact.kind.isTest()) modules.put(b.allocator, artifact.root_module, {}) catch @panic("OOM");
    for (step.dependencies.items) |dependency| testsUnder(b, dependency, seen, modules);
}

/// What a coverage build instruments: the package's modules by their roots under it, the tests
/// that compile them, and every compile whose graph may hold one.
const Found = struct {
    modules: std.array_hash_map.Auto(*std.Build.Module, []const u8) = .empty,
    tests: std.ArrayList(*std.Build.Step.Compile) = .empty,
    compiles: std.ArrayList(*std.Build.Step.Compile) = .empty,
};

fn walk(b: *std.Build, package: *std.Build, step: *std.Build.Step, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void), found: *Found) void {
    if ((seen.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) return;
    if (step.cast(std.Build.Step.Compile)) |artifact| {
        found.compiles.append(b.allocator, artifact) catch @panic("OOM");
        if (artifact.kind.isTest()) {
            found.tests.append(b.allocator, artifact) catch @panic("OOM");
            // The runner's modules, which `record.zig` gives the test's root module, are
            // preflight's, never the package's code under test.
            var runner: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
            for (record.runner_imports) |name| if (artifact.root_module.import_table.get(name)) |module| runner.put(b.allocator, module, {}) catch @panic("OOM");
            for (artifact.root_module.getGraph().modules) |module| {
                if (runner.contains(module) or found.modules.contains(module)) continue;
                const root = packageRoot(b, package, module) orelse continue;
                found.modules.put(b.allocator, module, root) catch @panic("OOM");
            }
        }
    }
    if (step.cast(std.Build.Step.Run)) |run| if (run.argv.items.len != 0 and run.argv.items[0] == .artifact and run.argv.items[0].artifact.artifact.kind.isTest()) {
        run.has_side_effects = true;
    };
    for (step.dependencies.items) |dependency| walk(b, package, dependency, seen, found);
}

/// A module's root as a path under the package, where it is one of the package's files: the
/// package's own, or this build's where it is the package's. Null for any other: a dependency's,
/// a generated one.
pub fn packageRoot(b: *std.Build, package: *std.Build, module: *std.Build.Module) ?[]const u8 {
    const root = module.root_source_file orelse return null;
    const sub_path = switch (root) {
        .src_path => |path| if (path.owner == package or (path.owner == b and b == package)) path.sub_path else return null,
        .dependency => |path| if (path.dependency.builder == package) path.sub_path else return null,
        else => return null,
    };
    if (!std.mem.endsWith(u8, sub_path, ".zig")) return null;
    const name = b.allocator.dupe(u8, sub_path) catch @panic("OOM");
    std.mem.replaceScalar(u8, name, '\\', '/');
    return name;
}
