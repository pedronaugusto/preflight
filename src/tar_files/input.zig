//! The tar files' input seam, std alone as `tar_files.zig` is (`carry.zig` and `held_fetch.zig`
//! run with `zig run` before any of preflight's dependencies is fetched): the archive a toolchain
//! job unpacks, read as a stream, its files held together to the limit named here.
//! `tar_files.zig` checks every entry of it before anything is written.
const std = @import("std");

/// The most bytes an archive's files may hold together: a runner's toolchain, preflight's
/// programs and bay, is a few hundred MiB.
pub const limit: u64 = 4 << 30;

/// An archive open for reading.
pub const Archive = struct {
    file: std.Io.File,
    reader: std.Io.File.Reader,

    pub fn close(archive: *Archive, io: std.Io) void {
        archive.file.close(io);
    }
};

/// The archive at `path` under `dir`, read through `buffer`.
pub fn open(io: std.Io, dir: std.Io.Dir, path: []const u8, buffer: []u8) !Archive {
    const file = try dir.openFile(io, path, .{});
    return .{ .file = file, .reader = file.reader(io, buffer) };
}
