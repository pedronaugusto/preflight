//! preflight's own source layers, lowest first. Test code is in no layer.
const gantry = @import("gantry");

pub const layers: []const gantry.rules.Layer = &.{
    .{ .name = "ZON sources", .patterns = &.{"src/zon.zig"} },
    .{ .name = "jobs of a build", .patterns = &.{"src/jobs.zig"} },
    .{ .name = "supported Zig versions", .patterns = &.{"src/zig_version.zig"} },
    .{ .name = "toolchain names", .patterns = &.{"src/toolchain_name.zig"} },
    .{ .name = "tar files", .patterns = &.{ "src/tar_files/input.zig", "src/tar_files.zig" } },
    .{ .name = "held toolchain", .patterns = &.{ "src/held/tries.zig", "src/held/maker.zig", "src/held/toolchain/input.zig", "src/held/toolchain.zig", "src/held_fetch.zig", "src/packages_fetch.zig", "src/kept_maker.zig" } },
    .{ .name = "toolchain carriage", .patterns = &.{ "src/carry.zig", "src/published_fetch.zig" } },
    .{ .name = "policies", .patterns = &.{"src/policies.zig"} },
    .{ .name = "recorded runs", .patterns = &.{"src/recorded.zig"} },
    .{ .name = "fuzz calls", .patterns = &.{"src/fuzz/calls.zig"} },
    .{ .name = "test runner modules", .patterns = &.{ "src/order.zig", "src/passed.zig", "src/results.zig", "src/timings.zig", "src/watchdog.zig", "src/runner/proc_stat.zig", "src/runner/pseudo_file.zig", "src/runner/arguments.zig", "src/runner/parent.zig", "src/runner/cputime.zig", "src/runner/printed.zig", "src/whole.zig", "src/printed_errors.zig" } },
    .{ .name = "test runner", .patterns = &.{ "src/runner/input.zig", "src/runner/tree.zig", "src/runner/dispatch.zig", "src/runner/debug_io.zig", "src/runner.zig", "src/runner/analysis.zig", "src/bounded.zig", "src/outer.zig", "src/bound.zig" } },
    .{ .name = "test machine", .patterns = &.{ "src/vm/input.zig", "src/vm/freebsd/input.zig", "src/vm/account.zig", "src/vm/frames.zig", "src/vm/described.zig", "src/vm/identity.zig", "src/vm/sigwait.zig", "src/vm/cpu.zig", "src/vm/cpio.zig", "src/vm/iso9660.zig", "src/vm/gzip.zig", "src/vm/qemu.zig", "src/vm/guest.zig", "src/vm/freebsd/tree.zig", "src/vm/freebsd/guest.zig", "src/vm/freebsd.zig", "src/vm/ending.zig", "src/vm/host.zig" } },
    .{ .name = "build helper", .patterns = &.{ "src/build/input.zig", "src/package_listing.zig", "src/vm.zig", "src/held.zig", "src/configure.zig", "src/bench.zig", "src/absolute.zig", "src/fuzz.zig", "src/hardened.zig", "src/coverage.zig", "src/apidocs.zig", "src/record.zig", "src/chosen.zig", "src/dealt.zig", "src/compiling.zig", "src/objects.zig", "src/reach.zig", "src/seen.zig", "src/compiled.zig", "src/consumer.zig", "src/plain.zig", "src/owned.zig", "src/nested.zig", "src/tool.zig", "src/runs.zig", "src/recording.zig", "src/own_options.zig", "src/build.zig" } },
    .{ .name = "checks", .patterns = &.{ "src/checks/*.zig", "src/checks/coverage/*.zig", "src/checks/glint/*.zig", "src/checks/pages/*.zig", "src/checks/release/*.zig" } },
    .{ .name = "configuration validation", .patterns = &.{"src/facts/*.zig"} },
    .{ .name = "configured build facts", .patterns = &.{"src/facts.zig"} },
    .{ .name = "structure rules", .patterns = &.{"src/structure/check.zig"} },
    .{ .name = "command line", .patterns = &.{"src/cli.zig"} },
    .{ .name = "check index", .patterns = &.{"src/checks.zig"} },
    .{ .name = "structure runner", .patterns = &.{ "src/structure/input.zig", "src/structure.zig", "src/layers_default.zig" } },
    .{ .name = "project rules", .patterns = &.{"src/project_rules.zig"} },
    .{ .name = "commands", .patterns = &.{"src/main.zig"} },
};
pub const required = [_][]const u8{ "src/main.zig", "src/structure.zig", "src/build.zig", "src/runner.zig", "src/order.zig", "src/timings.zig", "src/watchdog.zig" };
/// Roots a build compiles; nothing imports them.
pub const entries: []const []const u8 = &.{ "src/structure.zig", "src/build.zig", "src/runner.zig", "src/runner/analysis.zig", "src/layers_default.zig", "src/vm/guest.zig", "src/vm/freebsd/guest.zig", "src/vm/host.zig", "src/bound.zig", "src/absolute.zig", "src/held_fetch.zig", "src/packages_fetch.zig", "src/kept_maker.zig", "src/published_fetch.zig" };
/// The modules the build helper injects into a package's test binaries.
pub const modules: []const gantry.NamedModule = &.{
    .{ .name = "preflight_order", .path = "src/order.zig" },
    .{ .name = "preflight_passed", .path = "src/passed.zig" },
    .{ .name = "preflight_results", .path = "src/results.zig" },
    .{ .name = "preflight_timings", .path = "src/timings.zig" },
    .{ .name = "preflight_watchdog", .path = "src/watchdog.zig" },
    .{ .name = "preflight_cputime", .path = "src/runner/cputime.zig" },
    .{ .name = "preflight_printed", .path = "src/runner/printed.zig" },
    .{ .name = "checks", .path = "src/checks.zig" },
    .{ .name = "facts", .path = "src/facts.zig" },
    .{ .name = "preflight_project_rules", .path = "src/project_rules.zig" },
    .{ .name = "preflight_qemu", .path = "src/vm/qemu.zig" },
};
const package_references = [_]gantry.rules.ReferenceRule{.{ .name = "named dependencies", .unresolved_only = true, .except_targets = &.{
    "std",
    "builtin",
    "gantry",
    "glint",
    "aegis",
    "almanac",
    "warp",
    "hold",
    "ensign",
    "conduit",
    "strand",
    "changelog",
    "layers",
    "test_options",
    "suite_options",
    "preflight_program_options",
    "preflight_default_test_runner",
    "preflight_runner_options",
    "preflight_coverage",
    "preflight_quarantine",
    "shakedown",
    "preflight_bench_options",
    "facts",
    "account",
    "frames",
    "described",
} }};
pub const references: []const gantry.rules.ReferenceRule = &package_references;

/// preflight's callers own asynchronous work. (Durability is airlock's, held by its
/// declared rules in every package that imports it.)
pub const owned: []const gantry.rules.TokenRule = &.{
    .{ .name = "async belongs to the caller", .sequences = &.{&.{ "io", ".", "async", "(" }} },
};
