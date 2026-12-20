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
    /// The Intel Mac, x86_64 macOS, for a package that declares the system.
    @"macos-intel",

    /// The runner this program runs on: the ARM runners of Linux and Windows and the Intel Mac
    /// have programs of their own.
    pub const host: Runner = switch (builtin.target.os.tag) {
        .linux => if (builtin.target.cpu.arch == .aarch64) .@"linux-arm" else .linux,
        .windows => if (builtin.target.cpu.arch == .aarch64) .@"windows-arm" else .windows,
        .macos => if (builtin.target.cpu.arch == .x86_64) .@"macos-intel" else .macos,
        else => @compileError("no hosted runner runs " ++ @tagName(builtin.target.os.tag)),
    };

    /// Where the runner's programs are, under the directory its toolchain is built, unpacked or
    /// packed in. No Zig version is in it: a job holds one toolchain, and finds it by the runner
    /// it is on.
    pub fn directory(runner: Runner) []const u8 {
        return @tagName(runner);
    }

    /// The programs the runner's toolchain holds, by file name, and nothing else: the checks
    /// and bay on every runner, and on a Linux runner the test machines' host and each
    /// machine's first process (`vm_host`, `vm_guests`). A release's asset holds these alone:
    /// `carry release` packs them and refuses a toolchain that lacks one, and the toolchain job
    /// that takes the asset from a release refuses any other entry and gives each its executable
    /// bit, which Zig's copy of a fetched package drops.
    pub fn programs(runner: Runner) []const []const u8 {
        return switch (runner) {
            .linux, .@"linux-arm" => &.{ "bay", "preflight", vm_host, vm_guests[0], vm_guests[1] },
            .macos, .@"macos-intel" => &.{ "bay", "preflight" },
            .windows, .@"windows-arm" => &.{ "bay.exe", "preflight.exe" },
        };
    }

    /// Whether `name` is one of the runner's programs (`programs`).
    pub fn holds(runner: Runner, name: []const u8) bool {
        for (runner.programs()) |program| if (std.mem.eql(u8, program, name)) return true;
        return false;
    }

    /// The label of the runner's toolchain built with `zig`.
    pub fn label(runner: Runner, a: std.mem.Allocator, zig: []const u8) error{OutOfMemory}![]const u8 {
        return a.print("{t}" ++ marker ++ "{s}", .{ runner, zig });
    }
};

/// The test machines' host program, which a Linux runner's toolchain holds beside the checks
/// (`vm.zig` builds it by this name).
pub const vm_host = "preflight-vm";

/// Each test machine's first process in a Linux runner's toolchain, riscv64 Linux's and
/// FreeBSD's, in `vm.Kind`'s order (`vm.guestName`).
pub const vm_guests = [_][]const u8{ "preflight-vm-init-riscv64-linux", "preflight-vm-init-x86_64-freebsd" };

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

test "a runner's toolchain is its programs alone, the test machines' on Linux, Windows' named with their suffix" {
    try std.testing.expectEqual(@as(usize, 5), Runner.linux.programs().len);
    try std.testing.expectEqual(@as(usize, 5), Runner.@"linux-arm".programs().len);
    try std.testing.expect(Runner.macos.holds("preflight") and !Runner.macos.holds(vm_host));
    try std.testing.expect(Runner.windows.holds("bay.exe") and !Runner.windows.holds("bay"));
    for (std.enums.values(Runner)) |runner| {
        try std.testing.expect(!runner.holds("zig-maker"));
        try std.testing.expect(!runner.holds("zig-maker.machine"));
    }
}
