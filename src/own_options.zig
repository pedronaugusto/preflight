//! The build options preflight declares on a package's build (`build.zig`'s `declareCiOptions`
//! and hardened's `declare`): its own, as against the package's. The lint reads the package's
//! build with these alone of a run's options, and the package's own at their defaults: a run's
//! selection (`-Dsuite=quick`, `-Dtest-filter`, `-Dtarget`) changes what that run builds, never
//! what the package is, so the lint judges the same package whichever run it sits under. The
//! build helper and the tests read this one list; the integration suite holds it to what a
//! package's build declares (`zig build -h`).
const std = @import("std");

pub const names = [_][]const u8{
    "ci-bench-smoke",    "ci-sdk",          "ci-lint",           "ci-release",
    "ci-checks",         "ci-bay",          "ci-bound",          "ci-vm",
    "ci-workers",        "ci-semantic",     "ci-hardened",       "ci-tsan",
    "ci-fuzzing",        "ci-coverage",     "ci-compile-only",   "ci-shard",
    "ci-roots-together", "ci-recorded",     "ci-recorded-setup", "ci-fuzz-instrumented",
    "ci-compile-part",   "ci-options-part", "ci-options-tier",   "ci-roots-target",
    "ci-sources",        "ci-unpassed",     "ci-repeat",         "ci-results",
};

/// Those a run at the desk alone takes: what it runs is chosen, and proves nothing of the package,
/// so no hosted job is given one (`command.atTheDesk`).
pub const at_the_desk = [_][]const u8{ "ci-unpassed", "ci-repeat" };

/// Whether `name` is one of preflight's own options.
pub fn isOwn(name: []const u8) bool {
    for (names) |own| if (std.mem.eql(u8, own, name)) return true;
    return false;
}

test "preflight's options are its own and a package's are not" {
    try std.testing.expect(isOwn("ci-lint"));
    try std.testing.expect(isOwn("ci-checks"));
    try std.testing.expect(!isOwn("suite"));
    try std.testing.expect(!isOwn("target"));
    try std.testing.expect(!isOwn("ci"));
}
