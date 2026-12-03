//! Coverage reports, the nightly tier's coverage job: `ci-coverage` runs the package's tests
//! again in a coverage build (`-Dci-coverage`), each test binary built with LLVM and Zig's fuzz
//! instrumentation (`-ffuzz`), whose runs record the blocks they ran (`runner/coverage.zig`);
//! preflight's program then maps each block to its source lines by the binary's DWARF, read with
//! glint's reader, and reports the package's lines and branches, per file
//! (`checks/coverage.zig`). The instrumentation and the record are Zig's fuzzer's own
//! (`std.Build.abi.fuzz.SeenPcsHeader`), as `fuzz.zig` takes the fuzzer from shakedown and Zig.
const std = @import("std");
const configure = @import("configure.zig");
const hardened = @import("hardened.zig");
const Tool = @import("tool.zig").Tool;

/// The step, `ci-coverage`: the tests (`tests`, the tests alone where it is the package's
/// tests step) run again in a coverage build on this build's cache, then the report. A host
/// whose binaries are no ELF (the reader's) or whose Zig has no fuzz instrumentation (Windows,
/// 32-bit) is refused by name: the job runs on Linux.
pub fn add(b: *std.Build, package: *std.Build, tests: *std.Build.Step, tool: Tool) void {
    const run = tool.run(b);
    run.addArgs(&.{ "coverage", "--package" });
    run.addDirectoryArg2(package.path("."), .{});
    run.addArg("--cache");
    run.addDirectoryArg2(std.Build.LazyPath.cache_root, .{});
    run.addArg("--");
    run.addArgs(configure.rerun(b, package));
    run.addArgs(&.{ hardened.testsAlone(b, tests, "test"), "-Dci-coverage=true", "-Dci-lint=false", "-Dci-bench-smoke=false", "--cache-dir" });
    run.addDirectoryArg2(std.Build.LazyPath.cache_root, .{});
    hardened.forward(b, run);
    run.setCwd(package.path("."));
    run.has_side_effects = true;
    const step = configure.claim(b, "ci-coverage", "The coverage job: the tests run again built with Zig's fuzz instrumentation, then the package's lines and branches they ran, per file, read from the binaries' DWARF");
    const host = b.graph.host.result;
    if (host.os.tag != .linux or @bitSizeOf(usize) != 64) {
        step.dependOn(configure.hostRefusal(b, "ci-coverage: reads the DWARF of 64-bit ELF test binaries, which Zig's fuzz instrumentation builds on a 64-bit Linux host; the coverage job runs on Linux"));
    } else step.dependOn(&run.step);
}

/// A coverage build's (`-Dci-coverage`): every test that `roots` build is built with LLVM, and
/// the modules the package and this build own with Zig's fuzz instrumentation, whose counters
/// and table of blocks the runner records (Zig's self-hosted backend lists no blocks, as
/// `hardened.fuzzing` says); a dependency's modules are not the package's coverage. Each run of
/// a test runs whatever the cache holds: a run Zig took from it would record nothing.
pub fn instrument(b: *std.Build, package: *std.Build, roots: []const *std.Build.Step) void {
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var modules: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
    for (roots) |step| walk(b, package, step, &seen, &modules);
}

fn walk(b: *std.Build, package: *std.Build, step: *std.Build.Step, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void), modules: *std.AutoHashMapUnmanaged(*std.Build.Module, void)) void {
    if ((seen.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) return;
    if (step.cast(std.Build.Step.Compile)) |artifact| if (artifact.kind.isTest()) {
        artifact.use_llvm = true;
        for (artifact.root_module.getGraph().modules) |module| {
            if (module.owner != b and module.owner != package) continue;
            if ((modules.getOrPut(b.allocator, module) catch @panic("OOM")).found_existing) continue;
            module.fuzz = true;
        }
    };
    if (step.cast(std.Build.Step.Run)) |run| if (run.argv.items.len != 0 and run.argv.items[0] == .artifact and run.argv.items[0].artifact.artifact.kind.isTest()) {
        run.has_side_effects = true;
    };
    for (step.dependencies.items) |dependency| walk(b, package, dependency, seen, modules);
}
