//! `ci-seen`: what `addCi` read of a package's build, for the lint to compare the finished build
//! with. The walks that choose what glint's types come from (`compiled.zig`) and what `ci-check`
//! compiles (`objects.zig`) run inside `addCi`, so a program the build declares after that call is
//! in neither, and nothing said so (conduit's containment check was never typed). A program is
//! seen only when a compiled root or `ci-check` really reads it. One they came upon and do not
//! read, built for another target, is kept apart under `unread_name`, and the lint fails on each
//! one that is under neither (`facts.unseen`).
const std = @import("std");
const configure = @import("configure.zig");
const compiled = @import("compiled.zig");
const reach = @import("reach.zig");
const Step = std.Build.Step;

/// The step's name, which the lint finds it by.
pub const step_name = "ci-seen";

/// The name of the step under it that holds what `addCi` came upon and nothing reads.
pub const unread_name = "ci-unread";

/// Declares `ci-seen` on `b`: over each program, test, object and library of `package`'s own in
/// `read`, the steps the two walks read, and apart from them over each other one that `b`'s steps
/// reach now, those `addCi` made among them.
pub fn add(b: *std.Build, package: *std.Build, read: []const *Step) void {
    const arena = b.allocator;
    var steps: std.array_hash_map.Auto(*Step, void) = .empty;
    for (b.top_level_steps.values()) |top| steps.put(arena, &top.step, {}) catch @panic("OOM");
    var next: usize = 0;
    while (next < steps.count()) : (next += 1) {
        for (reach.from(b, steps.keys()[next])) |needed| steps.put(arena, needed, {}) catch @panic("OOM");
    }
    const seen = configure.claim(b, step_name, "What a compiled root or ci-check reads of the package, which the lint compares the finished build with; nobody needs to run it");
    const unread = b.addWriteFiles();
    unread.step.name = unread_name;
    var held: std.AutoHashMapUnmanaged(*Step, void) = .empty;
    for (read) |step| held.put(arena, step, {}) catch @panic("OOM");
    // In the order the build reaches them, so one build has one configuration.
    for (steps.keys()) |step| if (own(package, step)) (if (held.contains(step)) seen else &unread.step).dependOn(step);
    seen.dependOn(&unread.step);
}

/// Whether `step` compiles one of `package`'s own files. As in the walks, a compile that expects
/// its errors is none to read.
fn own(package: *std.Build, step: *Step) bool {
    const compile = step.cast(Step.Compile) orelse return false;
    if (compile.expect_errors != null) return false;
    return compiled.ownedBy(package, compile.root_module.root_source_file orelse return false);
}
