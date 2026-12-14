//! Zig's Maker for the machine a hosted job runs on (`preflight maker`). Before its first
//! `zig build` Zig compiles its own build program, the Maker, into its global cache for the
//! machine it runs on: the system and its version, the CPU's model and its features, as Zig's
//! cache digest takes them. A Maker compiled on another machine is of no use, and a runner
//! kind's machines differ (the Linux runners' AMD CPUs are of more than one generation: a
//! znver3 and an EPYC 9V45 in one run, warp's 49393059125), so each job takes the Maker of its
//! own machine: the one kept for it, else the run's (the maker job's) when compiled on the same
//! machine, else one compiled here. The machine is named by Zig's own detection
//! (`std.zig.system`, which the compiler's own native target comes from), and the Maker travels
//! as a tar that keeps each file's mode: an artifact's own archive keeps none, and a Maker it
//! held could not be run ("failed to execve with AccessDenied", warp's 49393059125).
const std = @import("std");
const hold = @import("hold");
const src = @import("source.zig");
const seam = @import("input.zig");

/// What `preflight maker` does: `machine` names the machine, `take` puts its Maker in the
/// directory, `pack` makes the run's artifact of it, `place` moves it into Zig's global cache.
pub const Action = enum { machine, take, pack, place };

/// The archive a run's Maker travels as, and the file beside it that names its machine.
pub const archive = "zig-maker.tar";
pub const machine_file = "native";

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

/// The Maker in `dir`, a directory laid out as Zig's global cache: the run's from `run` (the
/// maker job's artifact, downloaded there) when it names `self`, else compiled with `zig`.
/// Says which it was; a compiled Maker is the one a run on main keeps for the machine.
pub const Taken = enum { run, compiled };

pub fn take(c: src.Context, env: *const std.process.Environ.Map, zig: []const u8, dir: []const u8, run: ?[]const u8, self: Machine) !Taken {
    if (run) |from| if (try runMachine(c, from)) |key| if (std.mem.eql(u8, key, self.key)) {
        try unpack(c, from, dir);
        return .run;
    };
    try compile(c, env, zig, dir);
    return .compiled;
}

/// The key the run's Maker names, or null where there is none (no maker job, or its artifact
/// was not downloaded).
fn runMachine(c: src.Context, from: []const u8) !?[]const u8 {
    var run_dir = std.Io.Dir.cwd().openDir(c.io, from, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer run_dir.close(c.io);
    const bytes = seam.file(c.io, run_dir, machine_file, c.a, .record) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return std.mem.trim(u8, bytes, " \t\r\n");
}

/// A build of nothing in a directory of its own, with `dir` as Zig's global cache: what it
/// compiles beside its own configuration is the Maker and the compiler's runtime. `zig init`
/// compiles the Maker too.
fn compile(c: src.Context, env: *const std.process.Environ.Map, zig: []const u8, dir: []const u8) !void {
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
    for ([_][]const []const u8{ &.{ zig, "init", "--minimal" }, &.{ zig, "build", "--cache-dir", cache, "--list-steps" } }) |argv| {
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

/// The Maker in `dir` as the run's artifact in `out`: `archive`, each file with its mode, and
/// `machine_file`, its machine's key.
pub fn pack(c: src.Context, dir: []const u8, out: []const u8, self: Machine) !void {
    const cwd = std.Io.Dir.cwd();
    var from = try cwd.openDir(c.io, dir, .{ .iterate = true });
    defer from.close(c.io);
    try cwd.createDirPath(c.io, out);
    var to = try cwd.openDir(c.io, out, .{});
    defer to.close(c.io);
    var paths: std.ArrayList([]const u8) = .empty;
    var walker = try from.walk(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| if (entry.kind == .file) try paths.append(c.a, try c.a.dupe(u8, entry.path));
    std.mem.sort([]const u8, paths.items, {}, lessThan);
    const file = try to.createFile(c.io, archive, .{});
    defer file.close(c.io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writerStreaming(c.io, &buffer);
    var tar: hold.tar.Writer = .init(&writer.interface, &.{}, .{});
    for (paths.items) |path| {
        const stat = try from.statFile(c.io, path, .{});
        const bytes = try seam.file(c.io, from, path, c.a, .site);
        // A tar names its members with `/`, whatever the system.
        const name = try std.mem.replaceOwned(u8, c.a, path, std.Io.Dir.path.sep_str, "/");
        try tar.add(.{ .entry = .{ .name = name, .mode = mode(stat.permissions), .uid = 0, .gid = 0 } }, bytes);
    }
    try tar.finish();
    try writer.interface.flush();
    try to.writeFile(c.io, .{ .sub_path = machine_file, .data = self.key });
}

/// A file's mode as a tar keeps it: its own where the system has one, else a plain file's.
fn mode(permissions: std.Io.File.Permissions) u32 {
    if (comptime std.Io.File.Permissions.has_executable_bit) return @intCast(permissions.toMode() & 0o777);
    return 0o644;
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

/// The run's Maker, `from`'s `archive`, unpacked into `dir` with each file's mode.
fn unpack(c: src.Context, from: []const u8, dir: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var run_dir = try cwd.openDir(c.io, from, .{});
    defer run_dir.close(c.io);
    var reader: std.Io.Reader = .fixed(try seam.file(c.io, run_dir, archive, c.a, .site));
    var contents: [64 * 1024]u8 = undefined;
    var tar: hold.tar.Reader = .init(c.a, &reader, &contents, .{});
    defer tar.deinit();
    try cwd.createDirPath(c.io, dir);
    var to = try cwd.openDir(c.io, dir, .{});
    defer to.close(c.io);
    _ = try hold.extract(c.io, c.a, to, .{ .tar = &tar }, .{});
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

test "the run's Maker travels with each file's mode and its machine, and is placed in Zig's global cache beside what is there" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const c: src.Context = .{ .a = a, .io = io };
    const at = struct {
        fn path(r: []const u8, alloc: std.mem.Allocator, sub: []const u8) []const u8 {
            return std.Io.Dir.path.join(alloc, &.{ r, sub }) catch unreachable;
        }
    }.path;
    // A Maker as Zig leaves it: the program, executable, beside its object.
    try tmp.dir.createDirPath(io, "made/o/92b5f5c7");
    try tmp.dir.writeFile(io, .{ .sub_path = "made/o/92b5f5c7/maker", .data = "program" });
    try tmp.dir.setFilePermissions(io, "made/o/92b5f5c7/maker", .fromMode(0o755), .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "made/o/92b5f5c7/maker_zcu.o", .data = "object" });
    const self: Machine = .{ .key = "0123456789abcdef", .name = "this machine" };
    try pack(c, at(root, a, "made"), at(root, a, "artifact"), self);
    // The run's artifact names its machine; a job on another machine does not take it.
    try std.testing.expectEqualStrings(self.key, (try runMachine(c, at(root, a, "artifact"))).?);
    try std.testing.expect((try runMachine(c, at(root, a, "nothing"))) == null);
    // Taken on the same machine: the program keeps its mode, the object its own.
    try unpack(c, at(root, a, "artifact"), at(root, a, "taken"));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), (try tmp.dir.statFile(io, "taken/o/92b5f5c7/maker", .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), (try tmp.dir.statFile(io, "taken/o/92b5f5c7/maker_zcu.o", .{})).permissions.toMode() & 0o777);
    // Placed in a global cache that holds the object already: the program joins it, executable.
    try tmp.dir.createDirPath(io, "global/o/92b5f5c7");
    try tmp.dir.writeFile(io, .{ .sub_path = "global/o/92b5f5c7/maker_zcu.o", .data = "object" });
    try std.testing.expectEqual(@as(usize, 1), try place(c, at(root, a, "taken"), at(root, a, "global")));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), (try tmp.dir.statFile(io, "global/o/92b5f5c7/maker", .{})).permissions.toMode() & 0o777);
    try std.testing.expect(try holdsMaker(c, at(root, a, "global")));
    try std.testing.expect(!try holdsMaker(c, at(root, a, "artifact")));
}
