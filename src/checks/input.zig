//! The checks' input seam: where bytes from outside enter them, each read held to a limit
//! named here. A file's contents and a program's output are read here and nowhere else in
//! the checks (and the commands above them); what reads the bytes these hand back parses them
//! as the input they are.
const std = @import("std");
const aegis = @import("aegis");
const conduit = @import("conduit");

/// Where a program runs: this process's own directory, an open one, or the one at a path.
pub const Cwd = union(enum) {
    inherit,
    dir: aegis.own.Unowned(std.Io.Dir),
    path: []const u8,

    /// The directory as conduit takes it: a path, or null for this process's own.
    pub fn resolve(cwd: Cwd, gpa: std.mem.Allocator, io: std.Io) std.Io.Dir.RealPathFileAllocError!?[]const u8 {
        return switch (cwd) {
            .inherit => null,
            .path => |path| path,
            .dir => |dir| try dir.get().realPathFileAlloc(io, ".", gpa),
        };
    }
};

/// A program a run starts: its arguments, where it runs and its environment (null: this
/// process's own).
pub const Command = struct {
    argv: []const []const u8,
    cwd: Cwd = .inherit,
    environ_map: ?*const std.process.Environ.Map = null,
    /// What its standard input gives it, then its end; null leaves it none to read.
    input: ?[]const u8 = null,
    /// When the program is ended, with every process it started, where it has not ended by then
    /// (`Ran.timed_out`); `.none` waits as long as it takes.
    timeout: std.Io.Timeout = .none,
};

/// A program run to its end: how it ended, and its output and error output, `gpa`'s.
pub const Ran = struct {
    term: conduit.Term,
    stdout: []u8,
    stderr: []u8,
    /// Whether it was ended at the command's `timeout`: the output is what it had written.
    timed_out: bool,
};

pub const RunError = conduit.Child.SpawnError || conduit.Child.OutputError || conduit.Child.ExchangeError || std.Io.Dir.RealPathFileAllocError || error{StreamTooLong};

/// `command` run to its end through conduit, which kills what it started if the run is
/// abandoned, each stream held to `limit`; a program that writes more fails the run
/// (`error.StreamTooLong`), as std's run did. A stream something the program started still
/// holds when the drain ends (conduit's `stdoutHeld`) is not too long: all the program wrote
/// is there.
fn collect(gpa: std.mem.Allocator, io: std.Io, command: Command, limit: usize) RunError!Ran {
    var child = try conduit.Child.spawn(gpa, io, .{ .argv = command.argv, .cwd = try command.cwd.resolve(gpa, io), .environ = command.environ_map, .stdio = .{ .streams = .{ .stdin = if (command.input == null) .ignore else .pipe, .stdout = .pipe, .stderr = .pipe } } });
    defer child.deinit(io);
    // One byte past the limit says whether a stream wrote more than it.
    const most: aegis.units.Bytes(usize) = .fromRaw(limit + 1);
    var output = if (command.input) |given|
        try child.exchange(gpa, io, given, .{ .max_bytes = most, .timeout = command.timeout })
    else
        try child.output(gpa, io, .{ .max_bytes = most, .timeout = command.timeout });
    defer output.deinit();
    if (output.stdout().len > limit or output.stderr().len > limit or output.stdoutTruncated() or output.stderrTruncated()) return error.StreamTooLong;
    return .{ .term = output.term(), .timed_out = output.timedOut(), .stdout = output.takeStdout(), .stderr = output.takeStderr() };
}

/// How much of a file a read takes: each read names the kind of file it is.
pub const Limit = enum {
    /// A record a tool of the family wrote (a fuzz finding, a lint list): small text.
    record,
    /// A file of the system's own settings (apt's repositories, `machine.zig`) or of what its
    /// kernel counts (`/proc/vmstat`, `command.zig`): small text.
    settings,
    /// A program the held git's build made, read for what it links, or a portable build the
    /// held git's store keeps: git's largest program is tens of MB, a portable build under 100.
    program,
    /// A coverage build's dump of one run's counters, a byte each, or the map they are numbered
    /// by (`coverage.zig`): a few MB for the largest package's hundred thousand counters.
    coverage,
    /// A file of the package's site (`pages.zig`): an autodoc's sources archive, its docs'
    /// archive whole.
    site,
    /// A manifest of Zig's cache (`caches.zig`): a record per file a compile read, a few
    /// thousand for the largest.
    manifest,
    /// One test process's times, a line per test (`times.zig`): relic's largest binary
    /// holds a few thousand tests, a couple of hundred bytes each.
    timings,
    /// What a replayed run of the tests reads (`replay.zig`): an example's input, in the package.
    input,
    /// A run of the tests as its compile recorded it (`replay.zig`), or the spec it is recorded
    /// from: the input and the output its build gives it are in it whole, as JSON, which writes a
    /// byte in six at most.
    run,

    fn bytes(limit: Limit) aegis.units.Bytes(u64) {
        return .fromRaw(switch (limit) {
            .record, .settings => 1024 * 1024,
            .program => 512 * 1024 * 1024,
            .coverage, .manifest, .timings, .input => 64 * 1024 * 1024,
            .site => 256 * 1024 * 1024,
            .run => 384 * 1024 * 1024,
        });
    }
};

/// An opened file read as it streams, never held whole: an archive of Zig's
/// caches or a file going into one (`archive.zig`), as large as a compile's test binaries.
/// `buffer` bounds what is held at once; the caller owns `opened` and closes it after the reader.
pub fn streamed(io: std.Io, opened: std.Io.File, buffer: []u8) std.Io.File.Reader {
    return opened.reader(io, buffer);
}

/// What a test binary answers over Zig's test protocol on its output (`replay.zig`), read as it
/// streams: each message's body is held only as long as it is read, and a test's own output
/// goes to its error output, never here.
pub fn testProtocol(io: std.Io, opened: std.Io.File, buffer: []u8) std.Io.File.Reader {
    return opened.reader(io, buffer);
}

/// The file at `path` under `dir`, at most `limit`'s bytes, owned by the caller.
pub fn file(io: std.Io, dir: std.Io.Dir, path: []const u8, gpa: std.mem.Allocator, limit: Limit) aegis.own.ReadFileError![]u8 {
    return aegis.own.readFile(io, dir, path, gpa, limit.bytes());
}

/// How much of a program's output a run takes.
pub const Output = enum {
    /// A line or a few (`git --version`, `xcrun --show-sdk-path`).
    line,
    /// A listing GitHub's API answers (`gh api`, a page of a run's artifacts).
    listing,
    /// An archive a program writes to its output (`gh api` of an artifact's zip).
    archive,
    /// A replayed run of the tests that checks its output (`replay.zig`): an example's.
    checked,

    fn limit(output: Output) usize {
        return switch (output) {
            .line => 64 * 1024,
            .listing => 4 * 1024 * 1024,
            .archive => 256 * 1024 * 1024,
            .checked => 64 * 1024 * 1024,
        };
    }
};

/// `command` run to its end, its output and error output held to `output`'s limit; a
/// program that writes more fails the run (`error.StreamTooLong`).
pub fn run(gpa: std.mem.Allocator, io: std.Io, command: Command, output: Output) RunError!Ran {
    return collect(gpa, io, command, output.limit());
}

test "a short output something the program started still holds is the run's, not a stream too long" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    // relic's credential test on riscv64: git wrote two lines and died, and the helper it
    // started, slow under emulation, still held its streams when the drain ended.
    const ran = try run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", "printf 'two\\nlines\\n'; sleep 3 &" } }, .line);
    defer std.testing.allocator.free(ran.stdout);
    defer std.testing.allocator.free(ran.stderr);
    try std.testing.expectEqualStrings("two\nlines\n", ran.stdout);
    try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
}

test "a read past its limit fails, and one within it is the file's bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "small", .data = "finding\n" });
    const bytes = try file(std.testing.io, tmp.dir, "small", std.testing.allocator, .record);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("finding\n", bytes);
    const big = try std.testing.allocator.alloc(u8, 1024 * 1024 + 1);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "big", .data = big });
    try std.testing.expectError(error.StreamTooLong, file(std.testing.io, tmp.dir, "big", std.testing.allocator, .record));
}

// The package's own files, a header a program here wrote, and what a build prints: the checks'
// context reads the package it runs on through `packageFile`, the fuzz campaign reads its
// coverage files' headers through `header`, and the integration suite runs its fixtures'
// builds through `build`.

/// The most of a package's own file a read takes: its manifest, its configuration, a source or a
/// document a check reads whole, a sample file a fixture copies. A package's largest is a
/// generated source, well under this.
pub const package_file_limit: aegis.units.Bytes(u64) = .fromRaw(64 * 1024 * 1024);

/// The file at `path` under `dir`, one of the package's own, at most `package_file_limit`'s
/// bytes, owned by the caller.
pub fn packageFile(io: std.Io, dir: std.Io.Dir, path: []const u8, gpa: std.mem.Allocator) aegis.own.ReadFileError![]u8 {
    return aegis.own.readFile(io, dir, path, gpa, package_file_limit);
}

/// The target of the link `path` under `dir`, in `buffer`.
pub fn link(io: std.Io, dir: std.Io.Dir, path: []const u8, buffer: *[std.Io.Dir.max_path_bytes]u8) ![]const u8 {
    return buffer[0..try dir.readLink(io, path, buffer)];
}

/// The first `@sizeOf(T)` bytes of the file `path` under `dir`, as the `T` a program on this
/// machine laid out there (a fuzzer's coverage header); null when the file holds fewer bytes,
/// as one its writer is still creating does. Only those bytes are read.
pub fn header(comptime T: type, io: std.Io, dir: std.Io.Dir, path: []const u8) (std.Io.File.OpenError || std.Io.File.Reader.Error)!?T {
    const opened = try dir.openFile(io, path, .{});
    defer opened.close(io);
    var buffer: [@sizeOf(T)]u8 = undefined;
    var reader = opened.reader(io, &buffer);
    const taken = reader.interface.takeStructPointer(T) catch |err| switch (err) {
        error.EndOfStream => return null,
        error.ReadFailed => return reader.err.?,
    };
    return taken.*;
}

/// The most of a build's output, and of its error output, a run takes: `zig build` of a step,
/// `zig fmt`, `git` in a fixture. What the compiler, the tests and the checks print is a few MB
/// at the most.
pub const build_output_limit: usize = 16 * 1024 * 1024;

/// `command`, a build or a tool run on a package, run to its end, its output and error output
/// held to `build_output_limit`; one that writes more fails the run (`error.StreamTooLong`).
pub fn build(gpa: std.mem.Allocator, io: std.Io, command: Command) RunError!Ran {
    return collect(gpa, io, command, build_output_limit);
}

test "a header is the file's first bytes, and a file shorter than one has none" {
    const Pair = extern struct { a: u32, b: u32 };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pair: Pair = .{ .a = 7, .b = 35 };
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "whole", .data = std.mem.asBytes(&pair) });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "partial", .data = "x" });
    try std.testing.expectEqual(pair, (try header(Pair, std.testing.io, tmp.dir, "whole")).?);
    try std.testing.expectEqual(@as(?Pair, null), try header(Pair, std.testing.io, tmp.dir, "partial"));
}

// The lint's and the gate's reads, and those of the layers above the checks that read through
// this seam too (the configured build's facts, the deprecation codemod, the commands): the
// sources and workflows they read, the lists a run kept for the next, the pipes a build talks
// on, and the programs whose output is more than a line.

/// What a file read whole is, and so how much of it a read takes.
pub const Document = enum {
    /// A source the lint or the gate reads (a Zig file and its package's manifest, a
    /// workflow's YAML, glint.json): 16 MiB, the lint's bound for one file.
    source,
    /// A list a run kept for the next (the escapes a lint reported) or a person wrote (the
    /// build scripts the lint maps): 16 MiB.
    list,
    /// A file taken whole for its bytes: a Zig source the codemod rewrites and std's own it
    /// follows, a vendored copy whose digest is checked, a run's profile, the configuration a
    /// build wrote: 64 MiB.
    whole,

    fn bytes(kind: Document) aegis.units.Bytes(u64) {
        return .fromRaw(switch (kind) {
            .source, .list => 16 * 1024 * 1024,
            .whole => 64 * 1024 * 1024,
        });
    }
};

/// The file at `path` under `dir`, at most `kind`'s bytes, owned by the caller.
pub fn document(io: std.Io, dir: std.Io.Dir, path: []const u8, gpa: std.mem.Allocator, kind: Document) aegis.own.ReadFileError![]u8 {
    return aegis.own.readFile(io, dir, path, gpa, kind.bytes());
}

/// How much of a program's output a run takes, where it is more than a line.
pub const Report = enum {
    /// What a program lists or writes out: git's tags, paths and trees, a docs generator's
    /// text, `zig env`'s settings: 16 MiB.
    text,

    fn limit(report: Report) usize {
        return switch (report) {
            .text => 16 * 1024 * 1024,
        };
    }
};

/// `command` run to its end, its output and error output held to `report`'s limit; a program
/// that writes more fails the run (`error.StreamTooLong`).
pub fn runReport(gpa: std.mem.Allocator, io: std.Io, command: Command, report: Report) RunError!Ran {
    return collect(gpa, io, command, report.limit());
}

/// Readers over `files`, a child's pipes, made into `multi` over `streams`: what they take is
/// the child's output. Who reads them bounds what it buffers.
pub fn pipes(multi: *std.Io.File.MultiReader, gpa: std.mem.Allocator, io: std.Io, streams: *std.Io.File.MultiReader.Streams, files: []const std.Io.File) void {
    multi.init(gpa, io, streams, files);
}
