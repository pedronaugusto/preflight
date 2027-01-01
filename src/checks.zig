//! Source policy uses Zig's parser, so literals and comments cannot become code.
pub const source = @import("checks/source.zig");
pub const policy = @import("checks/policy.zig");
pub const ran = @import("checks/ran.zig");
pub const docs = @import("checks/docs.zig");
pub const workflow = @import("checks/workflow.zig");
pub const matrix = @import("checks/matrix.zig");
pub const option_values = @import("checks/option_values.zig");
pub const cache = @import("checks/cache.zig");
pub const maker = @import("checks/maker.zig");
pub const archive = @import("checks/archive.zig");
pub const machine = @import("checks/machine.zig");
pub const caches = @import("checks/caches.zig");
pub const glint = @import("checks/glint.zig");
pub const lint_policy = @import("checks/lint_policy.zig");
pub const fuzz = @import("checks/fuzz.zig");
pub const campaign = @import("checks/campaign.zig");
pub const deadline = @import("checks/deadline.zig");
pub const budget = @import("checks/budget.zig");
pub const fuzzed = @import("checks/fuzzed.zig");
pub const heldgit = @import("checks/heldgit.zig");
pub const heldpins = @import("checks/heldpins.zig");
pub const heldtoolchain = @import("checks/heldtoolchain.zig");
pub const runners = @import("checks/runners.zig");
pub const paths = @import("checks/paths.zig");
pub const manifest = @import("checks/manifest.zig");
pub const installs = @import("checks/installs.zig");
pub const lazy_import = @import("checks/lazy_import.zig");
pub const release = @import("checks/release.zig");
pub const surface = @import("checks/surface.zig");
pub const caller = @import("checks/caller.zig");
pub const keys = @import("checks/keys.zig");
pub const poisoned = @import("checks/poisoned.zig");
pub const command = @import("checks/command.zig");
pub const input = @import("checks/input.zig");
pub const phases = @import("checks/phases.zig");
pub const counts = @import("checks/counts.zig");
pub const progress = @import("checks/progress.zig");
pub const times = @import("checks/times.zig");
pub const measured = @import("checks/measured.zig");
pub const lock = @import("checks/lock.zig");
pub const plan_file = @import("checks/plan_file.zig");
pub const coverage = @import("checks/coverage.zig");
pub const instrument = @import("checks/instrument.zig");
pub const page_sources = @import("checks/pages/sources.zig");
pub const pages = @import("checks/pages.zig");
pub const release_data = @import("checks/release/data.zig");
pub const graph = @import("checks/graph.zig");
pub const compiling = @import("compiling.zig");
pub const replay = @import("checks/replay.zig");
pub const roots = @import("checks/roots.zig");

test {
    _ = @import("cli.zig");
    _ = @import("structure/check.zig");
    _ = @import("checks/surface.zig");
    _ = @import("checks/attributes.zig");
    _ = @import("consumer.zig");
    _ = @import("nested.zig");
    _ = @import("package_listing.zig");
    _ = @import("testing/linked_cache.zig");
    _ = @import("checks/poisoned.zig");
    _ = @import("plain.zig");
    _ = @import("record.zig");
    _ = @import("own_options.zig");
    _ = @import("dealt.zig");
    _ = @import("compiling.zig");
    _ = @import("checks/github.zig");
    _ = @import("checks/counts.zig");
    _ = @import("checks/coverage/forms.zig");
    _ = @import("checks/coverage/least.zig");
    _ = @import("checks/measured.zig");
    _ = lock;
    _ = plan_file;
    _ = @import("checks/plan_file_test.zig");
    _ = @import("checks/input.zig");
    _ = @import("vm.zig");
    _ = @import("vm/cpio.zig");
    _ = @import("vm/host.zig");
    _ = @import("vm/freebsd.zig");
    _ = @import("vm/cpu.zig");
    _ = @import("checks/machine.zig");
    _ = @import("vm/ending.zig");
    _ = @import("vm/freebsd/probe_test.zig");
    _ = @import("vm/freebsd/tree.zig");
    _ = @import("vm/account.zig");
    _ = @import("vm/frames.zig");
    _ = @import("vm/described.zig");
    _ = @import("vm/qemu.zig");
    _ = @import("vm/iso9660.zig");
    _ = @import("vm/gzip.zig");
    _ = @import("record_test.zig");
    _ = @import("fuzz/calls.zig");
    _ = @import("configure.zig");
    _ = @import("facts.zig");
    _ = @import("facts_test.zig");
    _ = @import("facts/revisions.zig");
    _ = @import("zig_version.zig");
    _ = @import("zon.zig");
    _ = @import("jobs.zig");
    _ = @import("policies.zig");
    _ = @import("profile_test.zig");
    _ = @import("bench_driver.zig");
    _ = source;
    _ = campaign;
    _ = budget;
    _ = fuzzed;
    _ = @import("checks/transfer.zig");
    _ = heldgit;
    _ = heldpins;
    _ = policy;
    _ = ran;
    _ = docs;
    _ = matrix;
    _ = workflow;
    _ = cache;
    _ = maker;
    _ = archive;
    _ = caches;
    _ = progress;
    _ = times;
    _ = glint;
    _ = lint_policy;
    _ = fuzz;
    _ = coverage;
    _ = instrument;
    _ = pages;
    _ = release_data;
    _ = graph;
    // The fixture packages' tests, the nightly tier's heavy leg; a run without them leaves
    // them out (`-Dfixtures=false`).
    if (@import("suite_options").fixture_tests) _ = @import("checks/integration.zig");
    _ = runners;
    _ = replay;
    _ = manifest;
    _ = release;
    _ = caller;
    _ = keys;
    _ = @import("checks/actions.zig");
    _ = @import("checks/gate_test.zig");
    _ = @import("checks/bound_test.zig");
    _ = @import("checks/qemu_test.zig");
    _ = @import("checks/heldtoolchain_test.zig");
    _ = @import("checks/carry_test.zig");
    _ = @import("toolchain_name.zig");
    _ = @import("held/toolchain.zig");
    _ = @import("held/maker.zig");
    _ = @import("held/tries.zig");
    _ = @import("tar_files.zig");
    _ = @import("whole.zig");
    _ = @import("printed_errors.zig");
    _ = @import("checks/fetch_test.zig");
    _ = @import("checks/packages_fetch_test.zig");
    _ = @import("packages_fetch.zig");
    _ = installs;
    _ = lazy_import;
    _ = command;
    _ = paths;
    _ = phases;
    _ = deadline;
    _ = @import("checks/workflow_test.zig");
    _ = @import("checks/roots.zig");
}

test "every integration test is in one part of two, and each part's names are integration tests" {
    const std = @import("std");
    const integration_source = @embedFile("checks/integration.zig");
    const parts = @import("suite_options").parts;
    var lines = std.mem.splitScalar(u8, integration_source, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "test \"") or !std.mem.endsWith(u8, line, "\" {")) continue;
        const name = line["test \"".len .. line.len - "\" {".len];
        var found: usize = 0;
        for (parts) |entry| found += @intFromBool(std.mem.eql(u8, entry[std.mem.findScalarLast(u8, entry, '\t').? + 1 ..], name)); // safe: build.zig writes one tab
        if (found != 1) {
            std.log.err("integration test \"{s}\" is in {d} entries of build.zig's suite_parts, not one", .{ name, found });
            return error.UnevenParts;
        }
    }
    for (parts) |entry| {
        const name = entry[std.mem.findScalarLast(u8, entry, '\t').? + 1 ..]; // safe: build.zig writes one tab
        // Zig filters by a name's part: a listed name inside another test's name would run that
        // test in this part too.
        var holding: usize = 0;
        var tests = std.mem.splitScalar(u8, integration_source, '\n');
        while (tests.next()) |line| {
            if (std.mem.startsWith(u8, line, "test \"") and std.mem.find(u8, line, name) != null) holding += 1;
        }
        if (holding != 1) {
            std.log.err("suite_parts names \"{s}\", which {d} integration tests' names hold, not one", .{ name, holding });
            return error.UnevenParts;
        }
    }
}
