//! A program the sample's build puts on the riscv64 machine as a tree of its own
//! (`vm_trees`, `bin/preflight-sample-tree`), which a test runs there.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    var buffer: [64]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try writer.interface.writeAll("preflight sample tree\n");
    try writer.interface.flush();
}
