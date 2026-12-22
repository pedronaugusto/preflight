//! A stand-in for preflight-vm, for the tests of the machines' QEMU (vm/qemu.zig): it starts
//! its arguments as preflight-vm starts QEMU, and waits for them to end.
const std = @import("std");
const Machine = @import("preflight_qemu").Machine;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const argv = try init.arena.allocator().alloc([]const u8, args.len - 1);
    for (args[1..], argv) |arg, *slot| slot.* = arg;
    const machine = try Machine.start(init.io, init.arena.allocator(), argv);
    defer machine.end(init.io);
    _ = try machine.child.wait(init.io);
}
