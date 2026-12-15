//! A hosted job's test machine, made ready on its x86_64 Linux runner (`preflight machine`):
//! QEMU's system emulation for it, the one package installed, named in the job's summary; for
//! FreeBSD under KVM, /dev/kvm opened to the job's user by a udev rule. The machine's own run
//! refuses a host it cannot boot on (`vm/freebsd.zig`'s `hostRefusal`: KVM, and the CPU's
//! invariant TSC, as the CPU itself says). Each command is run with its arguments, no shell.
const std = @import("std");
const src = @import("source.zig");
const seam = @import("input.zig");
const matrix = @import("matrix.zig");

/// The machines a job runs its tests on under QEMU.
pub const Kind = enum { riscv64, freebsd };

/// apt's own deadlines end a stalled download and retry it.
const apt = [_][]const u8{ "sudo", "apt-get", "-q", "-o", "Acquire::Retries=3", "-o", "Acquire::http::Timeout=60", "-o", "Acquire::https::Timeout=60" };

/// The package that holds `kind`'s emulator. Ubuntu 26.04 ships qemu-system-riscv64 in a
/// package of its own, which `riscv_listed` says the runner's apt knows; 24.04 has it in
/// qemu-system-misc.
pub fn emulator(kind: Kind, riscv_listed: bool) []const u8 {
    return switch (kind) {
        .riscv64 => if (riscv_listed) "qemu-system-riscv" else "qemu-system-misc",
        .freebsd => "qemu-system-x86",
    };
}

/// The program the machine runs, which the package puts on the path.
pub fn program(kind: Kind) []const u8 {
    return switch (kind) {
        .riscv64 => "qemu-system-riscv64",
        .freebsd => "qemu-system-x86_64",
    };
}

/// The rule that opens /dev/kvm to every user, the job's among them, where udev keeps it.
pub const kvm_rule = "KERNEL==\"kvm\", GROUP=\"kvm\", MODE=\"0666\", OPTIONS+=\"static_node=kvm\"\n";
pub const kvm_rule_path = "/etc/udev/rules.d/99-kvm.rules";

/// The commands that make `kind` ready, in order, the emulator's package `package`: apt's
/// index, the package, and for FreeBSD the rule written from `rule` (a file the job wrote) and
/// udev told of it.
pub fn commands(a: std.mem.Allocator, kind: Kind, package: []const u8, rule: []const u8) ![]const []const []const u8 {
    var list: std.ArrayList([]const []const u8) = .empty;
    try list.append(a, try std.mem.concat(a, []const u8, &.{ &apt, &.{"update"} }));
    try list.append(a, try std.mem.concat(a, []const u8, &.{ &apt, &.{ "install", "-y", "--no-install-recommends", package } }));
    if (kind == .freebsd) {
        try list.append(a, &.{ "sudo", "install", "-m", "0644", rule, kvm_rule_path });
        try list.append(a, &.{ "sudo", "udevadm", "control", "--reload-rules" });
        try list.append(a, &.{ "sudo", "udevadm", "trigger", "--name-match=kvm" });
    }
    return list.toOwnedSlice(a);
}

/// Make `kind` ready here: the line the job's summary says it with.
pub fn prepare(c: src.Context, env: *const std.process.Environ.Map, kind: Kind) ![]const u8 {
    const update = (try commands(c.a, kind, "", ""))[0];
    try runEach(c, &.{update});
    // apt knows the package by name only after its index is read.
    const listed = kind == .riscv64 and try listedByApt(c, "qemu-system-riscv");
    const package = emulator(kind, listed);
    const rule = try std.Io.Dir.path.join(c.a, &.{ env.get("RUNNER_TEMP") orelse ".", "preflight-kvm.rules" });
    try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = rule, .data = kvm_rule });
    try runEach(c, (try commands(c.a, kind, package, rule))[1..]);
    if (!try onPath(c, env, program(kind))) {
        c.report("machine: {s} installed no {s} on the path\n", .{ package, program(kind) });
        return error.EmulatorMissing;
    }
    return c.a.print("- machine {t}: {s} installed ({s}){s}\n", .{ kind, package, program(kind), if (kind == .freebsd) "; /dev/kvm open to the job" else "" });
}

/// Whether the runner's apt knows `package`.
fn listedByApt(c: src.Context, package: []const u8) !bool {
    const shown = try seam.runReport(c.a, c.io, .{ .argv = &.{ "apt-cache", "show", package } }, .text);
    return shown.term == .exited and shown.term.exited == 0;
}

fn runEach(c: src.Context, list: []const []const []const u8) !void {
    for (list) |argv| {
        const ran = try seam.runReport(c.a, c.io, .{ .argv = argv }, .text);
        if (ran.term != .exited or ran.term.exited != 0) {
            c.report("machine: {s} failed\n{s}", .{ try std.mem.join(c.a, " ", argv), ran.stderr });
            return error.MachineNotReady;
        }
    }
}

/// Whether `name` is a file in a directory on PATH.
fn onPath(c: src.Context, env: *const std.process.Environ.Map, name: []const u8) !bool {
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", std.Io.Dir.path.delimiter);
    while (dirs.next()) |dir| {
        // As a shell searches the path: a directory without it is passed over for the next.
        std.Io.Dir.cwd().access(c.io, try std.Io.Dir.path.join(c.a, &.{ dir, name }), .{}) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied, error.PermissionDenied => continue,
            else => |e| return e,
        };
        return true;
    }
    return false;
}

test "each machine installs one package, its emulator; FreeBSD's opens /dev/kvm by udev's rule" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("qemu-system-x86", emulator(.freebsd, false));
    try std.testing.expectEqualStrings("qemu-system-riscv", emulator(.riscv64, true));
    try std.testing.expectEqualStrings("qemu-system-misc", emulator(.riscv64, false));
    const freebsd = try commands(a, .freebsd, "qemu-system-x86", "/tmp/r");
    try std.testing.expectEqual(@as(usize, 5), freebsd.len);
    try std.testing.expectEqualStrings("update", freebsd[0][freebsd[0].len - 1]);
    try std.testing.expectEqualStrings("qemu-system-x86", freebsd[1][freebsd[1].len - 1]);
    try std.testing.expectEqualStrings(kvm_rule_path, freebsd[2][freebsd[2].len - 1]);
    const riscv = try commands(a, .riscv64, "qemu-system-misc", "");
    try std.testing.expectEqual(@as(usize, 2), riscv.len);
    // The plan's machines are these.
    for (std.enums.values(matrix.Machine)) |machine| if (machine != .none) {
        _ = std.meta.stringToEnum(Kind, @tagName(machine)) orelse return error.TestUnexpectedResult;
    };
}
