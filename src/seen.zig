//! What `addCi` saw of a package's build, for the lint to compare the finished build with. The
//! walks that choose what glint's types come from (`compiled.zig`) and what `ci-check` compiles
//! (`objects.zig`) run inside `addCi`, so a program the build declares after that call is in
//! neither, and nothing said so (conduit's containment check, declared below the call, was never
//! typed). `ci-seen` holds each program, test, object and library of the package's own that is
//! declared by then, and the lint fails on each one the finished build has beside them
//! (`facts.unseen`).
const std = @import("std");
const configure = @import("configure.zig");
const compiled = @import("compiled.zig");
const reach = @import("reach.zig");
const Step = std.Build.Step;

/// The step's name, which the lint finds it by.
pub const step_name = "ci-seen";

/// Declares `ci-seen` on `b`, over what its steps reach of `package`'s own now.
pub fn add(b: *std.Build, package: *std.Build) void {
    const arena = b.allocator;
    var steps: std.array_hash_map.Auto(*Step, void) = .empty;
    for (b.top_level_steps.values()) |top| steps.put(arena, &top.step, {}) catch @panic("OOM");
    var next: usize = 0;
    while (next < steps.count()) : (next += 1) {
        for (reach.from(b, steps.keys()[next])) |needed| steps.put(arena, needed, {}) catch @panic("OOM");
    }
    const seen = configure.claim(b, step_name, "The package's programs and tests that addCi found, which the lint compares the finished build with; nobody needs to run it");
    for (steps.keys()) |step| {
        const compile = step.cast(Step.Compile) orelse continue;
        // As the walks: a compile that expects its errors makes no object to read.
        if (compile.expect_errors != null) continue;
        const file = compile.root_module.root_source_file orelse continue;
        if (compiled.ownedBy(package, file)) seen.dependOn(step);
    }
}
