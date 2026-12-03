//! The coverage build's record (`-Dci-coverage`): a test binary built with Zig's fuzz
//! instrumentation (`-ffuzz`: an 8-bit counter per instrumented block, and the table of the
//! blocks' addresses beside them) runs its tests as any other does, and as its tests' process
//! ends it writes which blocks ran into the directory `PREFLIGHT_COVERAGE` names. Each process
//! writes one record of its own (a dispatcher's workers, a job's parts), never shared:
//!
//! - `<id>.seen`: `std.Build.abi.fuzz.SeenPcsHeader` with its trailing bits (one per block,
//!   set where its counter is not zero) and the blocks' addresses as the binary on disk has
//!   them (the load's slide taken away), as Zig's fuzzer writes its coverage file;
//! - `<id>.exe`: the path of the executable that ran, whose DWARF names each address's line.
//!
//! `preflight coverage` reads them (`checks/coverage.zig`). The counters and the table are
//! found as Zig's fuzzer finds them, by the linker's symbols for their sections' bounds.
//! Compiled into every package's test binaries: std alone, as the runner.
const std = @import("std");
const builtin = @import("builtin");
const abi = std.Build.abi.fuzz;

/// The directory the records go into, read when the tests run (never the build's environment
/// of a run, which Zig keeps in its cached configuration).
pub const variable = "PREFLIGHT_COVERAGE";

/// The ends of the section the linker names `section`, as Zig's fuzzer reads them.
fn section(comptime T: type, comptime name: []const u8) []const T {
    const start_prefix, const end_prefix = switch (builtin.object_format) {
        .elf => .{ "__start_", "__stop_" },
        .macho => .{ "\x01section$start$__DATA$", "\x01section$end$__DATA$" },
        else => @compileError("coverage: no instrumented sections in " ++ @tagName(builtin.object_format)),
    };
    const start = @extern([*]const T, .{ .name = start_prefix ++ name, .linkage = .weak }) orelse return &.{};
    const end = @extern([*]const T, .{ .name = end_prefix ++ name, .linkage = .weak }) orelse return &.{};
    return start[0 .. end - start];
}

/// Writes this process's record into `directory`, `runs` the tests it ran. A binary whose
/// counters and table disagree in length has no record to write, and says so.
pub fn write(io: std.Io, directory: []const u8, runs: usize) !void {
    @disableInstrumentation();
    const counters = section(u8, "__sancov_cntrs");
    const pcs = section(usize, "__sancov_pcs1");
    if (counters.len != pcs.len) return error.CoverageTablesDiffer;
    const gpa = std.heap.page_allocator;
    const bits_len = abi.SeenPcsHeader.seenElemsLen(pcs.len);
    const words = try gpa.alloc(usize, @sizeOf(abi.SeenPcsHeader) / @sizeOf(usize) + bits_len + pcs.len);
    defer gpa.free(words);
    comptime std.debug.assert(@sizeOf(abi.SeenPcsHeader) % @sizeOf(usize) == 0);
    comptime std.debug.assert(abi.SeenPcsHeader.trailing[0] == .pc_bits_usize and abi.SeenPcsHeader.trailing[1] == .pc_addr);
    const header: *abi.SeenPcsHeader = @ptrCast(words.ptr);
    header.* = .{ .n_runs = runs, .unique_runs = 0, .pcs_len = pcs.len };
    const bits = words[@sizeOf(abi.SeenPcsHeader) / @sizeOf(usize) ..][0..bits_len];
    @memset(bits, 0);
    for (counters, 0..) |count, i| {
        if (count != 0) bits[i / @bitSizeOf(usize)] |= @as(usize, 1) << @intCast(i % @bitSizeOf(usize));
    }
    // The addresses as the binary on disk has them: Zig's fuzzer's own unsliding, which a
    // binary built with -ffuzz links (`fuzzer_unslide_address`).
    for (words[words.len - pcs.len ..], pcs) |*at, pc| at.* = abi.fuzzer_unslide_address(pc);

    var dir = try std.Io.Dir.cwd().createDirPathOpen(io, directory, .{});
    defer dir.close(io);
    var id: [8]u8 = undefined;
    io.random(&id);
    var name_buffer: [32]u8 = undefined;
    var exe_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe = exe_buffer[0..try std.process.executablePath(io, &exe_buffer)];
    // The executable first: a reader takes a record only with its binary named.
    try dir.writeFile(io, .{ .sub_path = try std.mem.print(&name_buffer, "{x}.exe", .{&id}), .data = exe });
    try dir.writeFile(io, .{ .sub_path = try std.mem.print(&name_buffer, "{x}.seen", .{&id}), .data = std.mem.sliceAsBytes(words) });
}
