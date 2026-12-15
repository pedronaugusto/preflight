//! A hosted runner's toolchain, named once: its label (`<runner>-zig-<version>`, the toolchain
//! job's `matrix.runner`), the directory its programs are in, and the asset a release carries it
//! as. The planner writes the label; the build, the program that packs the release's asset, the
//! one that fetches it and the one that puts a job's programs on its path each read the rest from
//! it here, and no workflow spells a directory of its own.
//! Std alone, as `carry.zig` and `held_fetch.zig` are `zig run` before anything is fetched.
const std = @import("std");
const builtin = @import("builtin");

/// The hosted runners a toolchain is built for, in the toolchain's order.
pub const Runner = enum {
    linux,
    @"linux-arm",
    macos,
    windows,
    @"windows-arm",

    /// The runner this program runs on: the ARM runners of Linux and Windows have programs of
    /// their own; the macOS runner is one.
    pub const host: Runner = switch (builtin.target.os.tag) {
        .linux => if (builtin.target.cpu.arch == .aarch64) .@"linux-arm" else .linux,
        .windows => if (builtin.target.cpu.arch == .aarch64) .@"windows-arm" else .windows,
        .macos => .macos,
        else => @compileError("no hosted runner runs " ++ @tagName(builtin.target.os.tag)),
    };

    /// Where the runner's programs are, under the directory its toolchain is built, unpacked or
    /// packed in. No Zig version is in it: a job holds one toolchain, and finds it by the runner
    /// it is on.
    pub fn directory(runner: Runner) []const u8 {
        return @tagName(runner);
    }

    /// The label of the runner's toolchain built with `zig`.
    pub fn label(runner: Runner, a: std.mem.Allocator, zig: []const u8) error{OutOfMemory}![]const u8 {
        return a.print("{t}" ++ marker ++ "{s}", .{ runner, zig });
    }
};

/// What a label says: the runner, and the Zig its toolchain is built with, null for the runner's
/// name alone (`zig build toolchain` by hand).
pub const Label = struct { runner: Runner, zig: ?[]const u8 };

const marker = "-zig-";

pub fn parse(label: []const u8) error{UnknownRunner}!Label {
    const at = std.mem.find(u8, label, marker);
    const runner = std.meta.stringToEnum(Runner, label[0 .. at orelse label.len]) orelse return error.UnknownRunner;
    return .{ .runner = runner, .zig = if (at) |index| label[index + marker.len ..] else null };
}

/// The asset of a release that holds the toolchain `label` names.
pub fn asset(a: std.mem.Allocator, label: []const u8) error{OutOfMemory}![]const u8 {
    return a.print("toolchain-{s}.tar.gz", .{label});
}

test "a label is its runner and Zig, and its programs' directory is the runner's alone" {
    const a = std.testing.allocator;
    for (std.enums.values(Runner)) |runner| {
        const label = try runner.label(a, "0.17.1");
        defer a.free(label);
        const read = try parse(label);
        try std.testing.expectEqual(runner, read.runner);
        try std.testing.expectEqualStrings("0.17.1", read.zig.?);
        try std.testing.expect(std.mem.find(u8, read.runner.directory(), "zig") == null);
        try std.testing.expectEqual(runner, (try parse(@tagName(runner))).runner);
    }
    for ([_][]const u8{ "", "linux-x", "freebsd-zig-0.17.1", "-zig-0.17.1" }) |label| try std.testing.expectError(error.UnknownRunner, parse(label));
}
