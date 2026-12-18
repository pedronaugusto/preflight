//! The FreeBSD machine's directories as a test on it reaches them, with the host's side in
//! ci/machine.zig: what a test makes beside its scratch reaches the host (`check` reads it
//! after the run), and its scratch holds while the host changes the share's directory under
//! it (`change`, during the run). Both run only in the sample's FreeBSD run, whose build makes
//! the channel first (`prepare`). And the machine's system as a package's tests and the
//! programs they start use it: FreeBSD's base utilities, its character-set tables (iconv), no
//! core files, and a name.
const std = @import("std");
const builtin = @import("builtin");

/// Where the tests and the host's side answer each other: a directory of the share, made
/// before the machine boots, so that the machine binds it and each side sees the other's files.
pub const channel = ".zig-cache/preflight-sample-channel";
/// A test's word that its scratch file is made, and the host's that it changed the share's
/// directory under the scratch.
pub const ready = "ready";
pub const changed = "changed";
/// The scratch of `std.testing.tmpDir`, which the machine mounts in its memory.
pub const scratch = ".zig-cache/tmp";
/// What a test makes beside the scratch, in a directory the machine makes its own.
pub const made_file = ".zig-cache/preflight-sample-made";
pub const made_dir = ".zig-cache/preflight-sample-made-dir";
pub const made_inner = made_dir ++ "/inner";
pub const made_link = ".zig-cache/preflight-sample-made-link";
pub const made_text = "made by a test on the FreeBSD machine\n";
/// How long the test waits for the host's change, in tenths of a second.
const change_wait = 1200;

/// Whether this is the sample's FreeBSD run: its build made the channel.
fn onMachine() bool {
    if (builtin.target.os.tag != .freebsd) return false;
    std.Io.Dir.cwd().access(std.testing.io, channel, .{}) catch return false;
    return true;
}

test "what a test makes beside the FreeBSD machine's scratch reaches the host" {
    if (!onMachine()) return error.SkipZigTest;
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = made_file, .data = made_text });
    try cwd.createDirPath(io, made_dir);
    try cwd.writeFile(io, .{ .sub_path = made_inner, .data = made_text });
    cwd.deleteFile(io, made_link) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    try cwd.symLink(io, std.Io.Dir.path.basename(made_file), made_link, .{});
}

test "the FreeBSD machine's scratch holds while the host changes the share's directory under it" {
    if (!onMachine()) return error.SkipZigTest;
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "before", .data = made_text });
    var answers = try cwd.openDir(io, channel, .{ .iterate = true });
    defer answers.close(io);
    try answers.writeFile(io, .{ .sub_path = ready, .data = "" });
    try waitFor(io, answers, changed);
    // By its path, which a lookup after the change resolves: the directory held open keeps
    // the vnode it was opened on. A scratch mounted on the share's directory is passed by
    // this lookup once the host has changed that directory, and its file is not there.
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.mem.print(&buffer, "{s}/{s}/before", .{ scratch, &tmp.sub_path });
    var text: [made_text.len]u8 = undefined;
    try std.testing.expectEqualStrings(made_text, try cwd.readFile(io, path, &text));
}

/// Waits until `name` is in `dir`, read by listing it: a lookup of a name not there yet may
/// be answered from the machine's cache of names that were not.
fn waitFor(io: std.Io, dir: std.Io.Dir, name: []const u8) !void {
    for (0..change_wait) |_| {
        var entries = dir.iterate();
        while (try entries.next(io)) |found| if (std.mem.eql(u8, found.name, name)) return;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    return error.HostNeverChanged;
}

/// Runs `script` with the machine's sh: the test fails, with its stderr, unless it exits 0.
fn shell(script: []const u8) !void {
    const gpa = std.testing.allocator;
    const result = try std.process.run(gpa, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", script } });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    // A failed script's stderr says why: the expectation prints it.
    if (result.term != .exited or result.term.exited != 0) try std.testing.expectEqualStrings("", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

test "the FreeBSD machine runs the base utilities a package's tests and git start" {
    if (!onMachine()) return error.SkipZigTest;
    // git's launchctl path runs `true`; relic's spawns run `true` and `false`. Each is looked
    // for as a program on the path, as exec finds it: sh's `command -v` names its own builtins.
    try shell(
        \\for u in true false cat ls cp mv rm mkdir chmod ln test sed awk grep find xargs env diff tar gzip id od tr hostname iconv; do
        \\  found=; IFS=:; for d in $PATH; do [ -f "$d/$u" ] && [ -x "$d/$u" ] && found=1 && break; done; unset IFS
        \\  [ -n "$found" ] || { echo "no $u on $PATH" >&2; exit 1; }
        \\done
        \\true && ! false || exit 1
        \\test "$(echo a b | sed s/a/x/ | awk '{print $2 $1}')" = bx
    );
}

test "the FreeBSD machine converts between character sets with its i18n data" {
    if (!onMachine()) return error.SkipZigTest;
    // é, UTF-8's two bytes to ISO-8859-1's one, through /usr/share/i18n's tables.
    try shell("test \"$(printf '\\303\\251' | iconv -f UTF-8 -t ISO-8859-1 | od -An -tx1 | tr -d ' \\n')\" = e9");
}

test "the FreeBSD machine makes no core files: the limit is zero, soft and hard" {
    // Known as it compiles: off FreeBSD, where no libc may be linked (the lint's compiled
    // roots), the C call below is never analyzed.
    if (builtin.target.os.tag != .freebsd) return error.SkipZigTest;
    if (!onMachine()) return error.SkipZigTest;
    var limit: std.c.rlimit = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.getrlimit(.CORE, &limit));
    try std.testing.expectEqual(@as(std.c.rlim_t, 0), limit.cur);
    try std.testing.expectEqual(@as(std.c.rlim_t, 0), limit.max);
}

test "the FreeBSD machine has a name" {
    // Known as it compiles: off FreeBSD, where no libc may be linked (the lint's compiled
    // roots), the C call below is never analyzed.
    if (builtin.target.os.tag != .freebsd) return error.SkipZigTest;
    if (!onMachine()) return error.SkipZigTest;
    var name: [256]u8 = @splat(0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.gethostname(&name, name.len));
    try std.testing.expectEqualStrings("preflight-freebsd", std.mem.sliceTo(&name, 0));
}
