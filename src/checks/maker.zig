//! Zig's Maker for the machine a hosted job runs on (`preflight maker`). Before its first
//! `zig build` Zig compiles its own build program, the Maker, into its global cache for the
//! machine it runs on: the system and its version, the CPU's model and its features, as Zig's
//! cache digest takes them. A Maker compiled on another machine is of no use, and a runner
//! kind's machines differ (the Linux runners' AMD and Intel CPUs are of six models), so each
//! job takes the Maker kept for its own machine, else the one its toolchain carries when that
//! was compiled on the same machine (`carry`: preflight's own run compiles one on each runner
//! kind and publishes it, and a member's toolchain job takes it; a macOS or ARM runner kind is
//! nearly always one machine), else compiles one. The machine is named by Zig's own detection (`std.zig.system`,
//! which the compiler's own native target comes from).
const std = @import("std");
const src = @import("source.zig");
const seam = @import("input.zig");

/// What `preflight maker` does: `machine` names the machine, `carry` compiles its Maker laid out
/// as the toolchain's programs are, for preflight's run to publish, `take` takes the one the
/// toolchain carries when compiled on this machine, `compile` compiles one into a directory, `place` moves it into Zig's global
/// cache.
pub const Action = enum { machine, carry, take, compile, place };

/// The Maker a toolchain carries beside its programs, laid out as Zig's global cache, and the
/// file beside it that names the machine it was compiled on (its key, then its name).
pub const carried = "zig-maker";
pub const carried_machine = "zig-maker.machine";

/// The machine Zig builds for, as Zig finds it: `key` keys every cache of what Zig builds for
/// it, `name` says which it is.
pub const Machine = struct {
    key: []const u8,
    name: []const u8,
};

/// The machine this process runs on, by the detection Zig's own native target comes from.
pub fn machine(a: std.mem.Allocator, io: std.Io) !Machine {
    const target = try std.zig.system.resolveTargetQuery(io, .{});
    return describe(a, &target);
}

/// `target`'s key and name: its triple (the system's version range, its C library's version
/// where it has one), the CPU's model, the CPU's features and the dynamic linker, each a part
/// of Zig's cache digest.
pub fn describe(a: std.mem.Allocator, target: *const std.Target) !Machine {
    const triple = try target.zigTriple(a);
    var hash: std.hash.Wyhash = .init(0);
    for ([_][]const u8{ triple, target.cpu.model.name, std.mem.sliceAsBytes(&target.cpu.features.ints), target.dynamic_linker.get() orelse "" }) |part| {
        hash.update(part);
        hash.update(&.{0});
    }
    return .{
        .key = try a.print("{x:0>16}", .{hash.final()}),
        .name = try a.print("{s} {s}", .{ triple, target.cpu.model.name }),
    };
}

/// The Maker compiled for this machine into `programs`, a runner's directory as the toolchain
/// lays it out (`carried`), its machine named beside it: what preflight's own run compiles on
/// each runner kind and publishes, once a commit, and a member's toolchain job joins to the
/// toolchain, so the jobs on a machine like its own take it and compile none. A Maker is native
/// code for the machine that compiles it, and the toolchain jobs cross-build on Linux, so the
/// toolchain cannot make one for macOS or ARM itself (warp's ci 50091364381). Every member's
/// first run with no maker job compiled it in each macOS and ARM job (warp's ci 50079996026:
/// about 90 s of a macOS Debug shard's 7 minutes, which then ran out).
pub fn carry(c: src.Context, env: *const std.process.Environ.Map, zig: []const u8, programs: []const u8, self: Machine) !void {
    const cwd = std.Io.Dir.cwd();
    const dir = try std.Io.Dir.path.join(c.a, &.{ programs, carried });
    try cwd.deleteTree(c.io, dir);
    try compile(c, env, zig, dir);
    try cwd.writeFile(c.io, .{ .sub_path = try std.Io.Dir.path.join(c.a, &.{ programs, carried_machine }), .data = try machineFile(c.a, self) });
}

/// What `carried_machine` holds: the machine's key, which keys the maker action's cache of a
/// machine's Maker (`preflight maker machine`), then its name.
pub fn machineFile(a: std.mem.Allocator, m: Machine) error{OutOfMemory}![]const u8 {
    return a.print("{s}\n{s}\n", .{ m.key, m.name });
}

/// What `take` found: the carried Maker, taken; or the machine another was compiled on, null
/// where the toolchain carries none.
pub const Taken = union(enum) { taken, other: ?Machine };

/// The Maker `programs` carries (`carry`) into `dir`, each file with its mode, when it was
/// compiled on `self`'s machine.
pub fn take(c: src.Context, programs: []const u8, dir: []const u8, self: Machine) !Taken {
    const cwd = std.Io.Dir.cwd();
    const named = seam.file(c.io, cwd, try std.Io.Dir.path.join(c.a, &.{ programs, carried_machine }), c.a, .record) catch |err| switch (err) {
        error.FileNotFound => return .{ .other = null },
        else => return err,
    };
    var lines = std.mem.tokenizeAny(u8, named, "\r\n");
    const other: Machine = .{ .key = lines.next() orelse return error.MakerMachineUnnamed, .name = lines.next() orelse return error.MakerMachineUnnamed };
    if (!std.mem.eql(u8, other.key, self.key)) return .{ .other = other };
    _ = try place(c, try std.Io.Dir.path.join(c.a, &.{ programs, carried }), dir);
    return .taken;
}

/// A build of nothing in a directory of its own, with `dir` as Zig's global cache: what it
/// compiles beside its own configuration is the Maker and the compiler's runtime. `zig init`
/// compiles the Maker too.
pub fn compile(c: src.Context, env: *const std.process.Environ.Map, zig: []const u8, dir: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(c.io, dir);
    const global = try cwd.realPathFileAlloc(c.io, dir, c.a);
    const blank = try c.a.print("{s}-blank", .{global});
    // A blank an earlier attempt left is made again: its configuration is no part of the Maker.
    try cwd.deleteTree(c.io, blank);
    try cwd.createDirPath(c.io, blank);
    // What is left of the blank holds nothing of the Maker, and the job ends with its runner.
    defer cwd.deleteTree(c.io, blank) catch |err| c.report("Zig's Maker: {s} left behind ({t})\n", .{ blank, err });
    var child_env = try env.clone(c.a);
    try child_env.put("ZIG_GLOBAL_CACHE_DIR", global);
    const cache = try std.Io.Dir.path.join(c.a, &.{ blank, ".zig-cache" });
    var at = c;
    at.zig = zig;
    at.bay = null;
    for ([_][]const []const u8{ &.{ zig, "init", "--minimal" }, try at.buildOf(&.{ "--cache-dir", cache, "--list-steps" }) }) |argv| {
        const ran = try seam.runReport(c.a, c.io, .{ .argv = argv, .cwd = .{ .path = blank }, .environ_map = &child_env }, .text);
        if (ran.term != .exited or ran.term.exited != 0) {
            c.report("{s}", .{ran.stderr});
            return error.MakerNotCompiled;
        }
    }
    if (!try holdsMaker(c, global)) return error.MakerNotCompiled;
}

/// Whether `global`, Zig's global cache, holds a compiled Maker.
fn holdsMaker(c: src.Context, global: []const u8) !bool {
    var dir = std.Io.Dir.cwd().openDir(c.io, global, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer dir.close(c.io);
    var walker = try dir.walk(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        if (entry.kind == .file and (std.mem.eql(u8, entry.basename, "maker") or std.mem.eql(u8, entry.basename, "maker.exe"))) return true;
    }
    return false;
}

/// The Maker in `dir` moved into `global`, Zig's global cache, each file with its mode; a file
/// already there is the same file, as Zig's cache addresses each by its content.
pub fn place(c: src.Context, dir: []const u8, global: []const u8) !usize {
    const cwd = std.Io.Dir.cwd();
    var from = cwd.openDir(c.io, dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer from.close(c.io);
    try cwd.createDirPath(c.io, global);
    var to = try cwd.openDir(c.io, global, .{});
    defer to.close(c.io);
    var placed: usize = 0;
    var walker = try from.walk(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        if (entry.kind != .file) continue;
        if (to.statFile(c.io, entry.path, .{})) |_| continue else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try from.copyFile(entry.path, to, entry.path, c.io, .{ .make_path = true });
        placed += 1;
    }
    return placed;
}

test "a machine's key changes with each part of Zig's cache digest it holds, and its name says which machine" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try std.zig.system.resolveTargetQuery(std.testing.io, .{});
    const self = try describe(a, &base);
    try std.testing.expectEqualStrings(self.key, (try describe(a, &base)).key);
    try std.testing.expect(std.mem.endsWith(u8, self.name, base.cpu.model.name));
    // Another CPU model of the same architecture: the Linux runners' znver3 and znver5.
    var other_cpu = base;
    other_cpu.cpu.model = for (base.cpu.arch.allCpuModels()) |model| {
        if (model != base.cpu.model) break model;
    } else unreachable;
    try std.testing.expect(!std.mem.eql(u8, self.key, (try describe(a, &other_cpu)).key));
    // One feature more or less.
    var other_features = base;
    const flipped: std.Target.Cpu.Feature.Set.Index = 0;
    if (other_features.cpu.features.isEnabled(flipped)) other_features.cpu.features.removeFeature(flipped) else other_features.cpu.features.addFeature(flipped);
    try std.testing.expect(!std.mem.eql(u8, self.key, (try describe(a, &other_features)).key));
    // Another version of the system: macOS 26.7.2 against 26.7.3, warp's 49318216413.
    var other_version = base;
    switch (other_version.os.versionRange()) {
        .semver => other_version.os.version_range.semver.min.patch +%= 1,
        .linux => other_version.os.version_range.linux.range.min.patch +%= 1,
        .windows => other_version.os.version_range.windows.min = @fromBackingInt(@intCast(@backingInt(other_version.os.version_range.windows.min) +% 1)),
        else => return,
    }
    try std.testing.expect(!std.mem.eql(u8, self.key, (try describe(a, &other_version)).key));
}

test "a Maker compiled for the machine is placed in Zig's global cache beside what is there, each file with its mode" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const c: src.Context = .{ .a = a, .io = io };
    // A Maker as Zig leaves it: the program, executable, beside its object.
    try tmp.dir.createDirPath(io, "made/o/92b5f5c7");
    try tmp.dir.writeFile(io, .{ .sub_path = "made/o/92b5f5c7/maker", .data = "program" });
    try tmp.dir.setFilePermissions(io, "made/o/92b5f5c7/maker", .fromMode(0o755), .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "made/o/92b5f5c7/maker_zcu.o", .data = "object" });
    try tmp.dir.setFilePermissions(io, "made/o/92b5f5c7/maker_zcu.o", .fromMode(0o644), .{});
    // Placed in a global cache that holds the object already: the program joins it, executable.
    try tmp.dir.createDirPath(io, "global/o/92b5f5c7");
    try tmp.dir.writeFile(io, .{ .sub_path = "global/o/92b5f5c7/maker_zcu.o", .data = "object" });
    const global = try std.Io.Dir.path.join(a, &.{ root, "global" });
    try std.testing.expect(!try holdsMaker(c, global));
    try std.testing.expectEqual(@as(usize, 1), try place(c, try std.Io.Dir.path.join(a, &.{ root, "made" }), global));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), (try tmp.dir.statFile(io, "global/o/92b5f5c7/maker", .{})).permissions.toMode() & 0o777);
    try std.testing.expect(try holdsMaker(c, global));
    // None kept for the machine and none compiled: nothing to place.
    try std.testing.expectEqual(@as(usize, 0), try place(c, try std.Io.Dir.path.join(a, &.{ root, "none" }), global));
}

test "a job takes the Maker its toolchain carries when it was compiled on the job's machine, and says which machine it was compiled on when not" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const c: src.Context = .{ .a = a, .io = io };
    const programs = try std.Io.Dir.path.join(a, &.{ root, "bin" });
    const self: Machine = .{ .key = "0123456789abcdef", .name = "aarch64-macos apple_m1" };
    // A toolchain that carries none.
    try tmp.dir.createDirPath(io, "bin");
    try std.testing.expect((try take(c, programs, try std.Io.Dir.path.join(a, &.{ root, "none" }), self)).other == null);
    // One carried from this machine: the program keeps its mode.
    try tmp.dir.createDirPath(io, "bin/" ++ carried ++ "/o/92b5f5c7");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/" ++ carried ++ "/o/92b5f5c7/maker", .data = "program" });
    try tmp.dir.setFilePermissions(io, "bin/" ++ carried ++ "/o/92b5f5c7/maker", .fromMode(0o755), .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/" ++ carried_machine, .data = "0123456789abcdef\naarch64-macos apple_m1\n" });
    try std.testing.expectEqual(Taken.taken, try take(c, programs, try std.Io.Dir.path.join(a, &.{ root, "taken" }), self));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), (try tmp.dir.statFile(io, "taken/o/92b5f5c7/maker", .{})).permissions.toMode() & 0o777);
    // Compiled on another machine: nothing taken, and the other machine named.
    const elsewhere = try take(c, programs, try std.Io.Dir.path.join(a, &.{ root, "elsewhere" }), .{ .key = "fedcba9876543210", .name = "x86_64-linux znver4" });
    try std.testing.expectEqualStrings("aarch64-macos apple_m1", elsewhere.other.?.name);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "elsewhere", .{}));
}
