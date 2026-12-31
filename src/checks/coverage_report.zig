//! What a coverage run counted: the package's files, each line and arm of them, and whether it ran.
const std = @import("std");

/// What an arm is named by: where it starts, and its order among the file's arms that start
/// there.
pub const Branch = struct { line: u32, column: u32, ordinal: u32 };

/// One file's lines and branches: each one's, whether it ran.
pub const File = struct {
    lines: std.array_hash_map.Auto(u32, bool) = .empty,
    branches: std.array_hash_map.Auto(Branch, bool) = .empty,

    pub fn mark(file: *File, gpa: std.mem.Allocator, line: u32, ran: bool) !void {
        const entry = try file.lines.getOrPut(gpa, line);
        entry.value_ptr.* = (entry.found_existing and entry.value_ptr.*) or ran;
    }

    pub fn branch(file: *File, gpa: std.mem.Allocator, key: Branch, ran: bool) !void {
        const entry = try file.branches.getOrPut(gpa, key);
        entry.value_ptr.* = (entry.found_existing and entry.value_ptr.*) or ran;
    }
};

/// The package's coverage: its files, by their paths under its directory.
pub const Report = struct {
    files: std.array_hash_map.String(File) = .empty,

    pub fn file(r: *Report, gpa: std.mem.Allocator, path: []const u8) !*File {
        const entry = try r.files.getOrPut(gpa, path);
        if (!entry.found_existing) {
            entry.key_ptr.* = try gpa.dupe(u8, path);
            entry.value_ptr.* = .{};
        }
        return entry.value_ptr;
    }
};

/// A count and how many of it ran.
pub const Tally = struct {
    ran: usize = 0,
    of: usize = 0,

    pub fn percent(t: Tally) f64 {
        if (t.of == 0) return 100;
        return @as(f64, @floatFromInt(t.ran)) * 100 / @as(f64, @floatFromInt(t.of));
    }
};

pub fn lines(f: File) Tally {
    var t: Tally = .{ .of = f.lines.count() };
    for (f.lines.values()) |ran| t.ran += @intFromBool(ran);
    return t;
}

pub fn branches(f: File) Tally {
    var t: Tally = .{ .of = f.branches.count() };
    for (f.branches.values()) |ran| t.ran += @intFromBool(ran);
    return t;
}

/// The package's lines and branches, every file's together.
pub fn totals(report: Report) struct { lines: Tally, branches: Tally } {
    var l: Tally = .{};
    var b: Tally = .{};
    for (report.files.values()) |f| {
        const fl = lines(f);
        const fb = branches(f);
        l.ran += fl.ran;
        l.of += fl.of;
        b.ran += fb.ran;
        b.of += fb.of;
    }
    return .{ .lines = l, .branches = b };
}
