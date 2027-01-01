//! The Makers a repository keeps, one for each machine a job of it ran on: the key that names a
//! machine, and a kept Maker's place in Zig's global cache. Std alone: the toolchain job takes
//! its machine's with `zig run` (`kept_maker.zig`) before it has any of preflight's programs,
//! and every other job with `preflight maker` (`checks/maker.zig`), by the same key.
const std = @import("std");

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

/// The Maker in `dir` moved into `global`, Zig's global cache, each file with its mode; a file
/// already there is the same file, as Zig's cache addresses each by its content.
pub fn place(a: std.mem.Allocator, io: std.Io, dir: []const u8, global: []const u8) !usize {
    const cwd = std.Io.Dir.cwd();
    var from = cwd.openDir(io, dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer from.close(io);
    try cwd.createDirPath(io, global);
    var to = try cwd.openDir(io, global, .{});
    defer to.close(io);
    var placed: usize = 0;
    var walker = try from.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (to.statFile(io, entry.path, .{})) |_| continue else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try from.copyFile(entry.path, to, entry.path, io, .{ .make_path = true });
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
    // Another version of the system: macOS 26.7.2 against 26.7.3.
    var other_version = base;
    switch (other_version.os.versionRange()) {
        .semver => other_version.os.version_range.semver.min.patch +%= 1,
        .linux => other_version.os.version_range.linux.range.min.patch +%= 1,
        .windows => other_version.os.version_range.windows.min = @fromBackingInt(@intCast(@backingInt(other_version.os.version_range.windows.min) +% 1)),
        else => return,
    }
    try std.testing.expect(!std.mem.eql(u8, self.key, (try describe(a, &other_version)).key));
}
