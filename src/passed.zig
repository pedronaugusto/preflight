//! What each test of a binary last did, kept beside its count (`timings.count`) from one run to the
//! next, so that a run asked for only what has not passed (`-Dci-unpassed`) knows what that is.
//!
//! A file of lines, each a process's word on a test: that it starts it, and, once the test is
//! over, that it passed or skipped itself. The last start of a test decides for it, with what the
//! process that made it said after. So a test that failed, crashed or was cut off has not passed,
//! in whichever run that was, a filtered one or one of two at once; nor has one no run started.
//! A whole run begins the file anew. A line is written whole under the file's lock.
const std = @import("std");

/// The argument that names a run's file, in the directory its count goes to
/// (`order.records_flag`).
pub const flag = "--preflight-passed=";
/// The argument of a run that runs only what has not passed.
pub const unpassed_flag = "--preflight-unpassed";

pub const Word = enum {
    started,
    passed,
    skipped,
    /// No test's: the process has run its tests and ends.
    ending,
};

const Line = struct { by: []const u8, word: Word, test_name: []const u8 = "" };

pub const Error = std.Io.File.OpenError || std.Io.File.LockError || std.Io.File.LengthError || std.Io.File.SetLengthError || std.Io.File.WritePositionalError || std.Io.Reader.Error || std.mem.Allocator.Error || std.Io.Writer.Error || std.Io.Dir.CreateDirPathError;

/// The file, open for one process's words.
pub const Kept = struct {
    file: std.Io.File,
    /// The process, by a name no other has.
    by: []const u8,

    /// Opens the file at `path`, made where there is none.
    pub fn open(io: std.Io, path: []const u8, by: []const u8) Error!Kept {
        if (std.Io.Dir.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
        return .{ .file = try std.Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false }), .by = by };
    }

    pub fn close(kept: Kept, io: std.Io) void {
        kept.file.close(io);
    }

    /// Begins the file anew: nothing has passed.
    pub fn begin(kept: Kept, io: std.Io) Error!void {
        try kept.file.lock(io, .exclusive);
        defer kept.file.unlock(io);
        try kept.file.setLength(io, 0);
    }

    /// Adds the process's `word` on `test_name`. The line's end comes before it: one that a
    /// process was ended in the middle of spoils no line but itself.
    pub fn say(kept: Kept, io: std.Io, word: Word, test_name: []const u8) Error!void {
        const gpa = std.heap.page_allocator;
        // std.json, not strand: the test runner imports nothing but std.
        const json = try std.json.Stringify.valueAlloc(gpa, Line{ .by = kept.by, .word = word, .test_name = test_name }, .{});
        defer gpa.free(json);
        const line = try gpa.print("\n{s}", .{json});
        defer gpa.free(line);
        try kept.file.lock(io, .exclusive);
        defer kept.file.unlock(io);
        try kept.file.writePositionalAll(io, line, try kept.file.length(io));
    }

    /// Begins the file anew where the process `by` had said its tests were over: it then ended as
    /// no run that passed does, so its tests' own words count for nothing.
    pub fn spoil(kept: Kept, io: std.Io) Error!void {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        var over = false;
        var lines = std.mem.tokenizeScalar(u8, try kept.text(io, arena.allocator()), '\n');
        while (lines.next()) |line| if (read(arena.allocator(), line)) |said| {
            over = over or (said.word == .ending and std.mem.eql(u8, said.by, kept.by));
        };
        if (over) try kept.begin(io);
    }

    fn text(kept: Kept, io: std.Io, a: std.mem.Allocator) Error![]const u8 {
        try kept.file.lock(io, .shared);
        defer kept.file.unlock(io);
        const bytes = try a.alloc(u8, std.math.cast(usize, try kept.file.length(io)) orelse return error.OutOfMemory);
        var reader = kept.file.reader(io, &.{});
        try reader.interface.readSliceAll(bytes);
        return bytes;
    }

    /// Each test that has passed or skipped itself, by its name, with which; `a` is an arena.
    pub fn done(kept: Kept, io: std.Io, a: std.mem.Allocator) Error!std.StringHashMapUnmanaged(Word) {
        const Last = struct { by: []const u8, word: Word };
        var last: std.StringHashMapUnmanaged(Last) = .empty;
        var lines = std.mem.tokenizeScalar(u8, try kept.text(io, a), '\n');
        while (lines.next()) |line| {
            const said = read(a, line) orelse continue;
            switch (said.word) {
                .started => try last.put(a, said.test_name, .{ .by = said.by, .word = .started }),
                .passed, .skipped => if (last.getPtr(said.test_name)) |started| {
                    if (std.mem.eql(u8, started.by, said.by)) started.word = said.word;
                },
                .ending => {},
            }
        }
        var found: std.StringHashMapUnmanaged(Word) = .empty;
        var each = last.iterator();
        while (each.next()) |entry| if (entry.value_ptr.word != .started) try found.put(a, entry.key_ptr.*, entry.value_ptr.word);
        return found;
    }
};

/// A line's word; null for one cut short.
fn read(a: std.mem.Allocator, line: []const u8) ?Line {
    return std.json.parseFromSliceLeaky(Line, a, line, .{ .allocate = .alloc_always }) catch null;
}
