//! The run user's account on a test machine: the entry its user database holds for the uid
//! the program runs as (the `user` file vm/host.zig writes), with the home the machine makes
//! (each first process's `makeHome`) and the machine's shell, and a group for its gid. A
//! system's own user has one: a program that looks itself up (ssh-keygen's signing reads
//! the user's home and name from it, git's ident its name) finds it, as on the host. Without
//! one, ssh-keygen on the riscv64 machine ended "No user exists for uid 1001" (relic's
//! release run 47158037236).
//!
//! Both machines' first processes (vm/guest.zig, vm/freebsd/guest.zig) write it before the
//! program starts, each in its system's format: Alpine's musl reads /etc/passwd and
//! /etc/group as text, FreeBSD's libc reads the databases pwd_mkdb makes of
//! /etc/master.passwd, and /etc/group as text.
const std = @import("std");
const builtin = @import("builtin");

/// The ids the program runs as.
pub const User = struct { uid: u32, gid: u32 };

/// The shell the account names, the one both machines have, as the program's SHELL.
pub const shell = "/bin/sh";

/// A system's user database, by the fields of a line.
pub const Format = enum {
    /// Linux's /etc/passwd: name, password, uid, gid, gecos, home, shell.
    passwd,
    /// FreeBSD's /etc/master.passwd: name, password, uid, gid, class, change, expire, gecos,
    /// home, shell.
    master_passwd,

    fn fields(format: Format) usize {
        return switch (format) {
            .passwd => 7,
            .master_passwd => 10,
        };
    }

    fn home(format: Format) usize {
        return format.fields() - 2;
    }

    /// The password field of an account no password opens: each system's word for it.
    fn locked(format: Format) []const u8 {
        return switch (format) {
            .passwd => "x",
            .master_passwd => "*",
        };
    }
};

/// The account's name: the host's `USER`, then `LOGNAME`, from the run's environment, or
/// `user` when neither is set.
pub fn nameIn(environ: []const [:0]const u8) []const u8 {
    for ([_][]const u8{ "USER=", "LOGNAME=" }) |key| for (environ) |entry| {
        if (std.mem.startsWith(u8, entry, key) and entry.len > key.len) return entry[key.len..];
    };
    return "user";
}

/// `database`, a user database in `format`, with the run user's account in it. The first
/// entry for its uid, the one a lookup by uid finds, takes `home` and the machine's shell,
/// keeping its name; with none, an entry named `name` is added, which no other entry may
/// hold. Every other line but a blank
/// one is kept as it is.
pub fn withUser(gpa: std.mem.Allocator, format: Format, database: []const u8, user: User, name: []const u8, home: []const u8) ![]u8 {
    try checkField(name);
    try checkField(home);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var found = false;
    var taken = false;
    var lines = std.mem.tokenizeScalar(u8, database, '\n');
    while (lines.next()) |line| {
        var buffer: [10][]const u8 = undefined;
        const fields = split(line, &buffer) orelse {
            try out.print(gpa, "{s}\n", .{line});
            continue;
        };
        if (fields.len != format.fields()) {
            try out.print(gpa, "{s}\n", .{line});
            continue;
        }
        if (std.mem.eql(u8, fields[0], name)) taken = true;
        if (found or !isUid(fields[2], user.uid)) {
            try out.print(gpa, "{s}\n", .{line});
            continue;
        }
        found = true;
        for (fields, 0..) |field, i| {
            if (i > 0) try out.append(gpa, ':');
            try out.appendSlice(gpa, if (i == format.home()) home else if (i == format.home() + 1) shell else field);
        }
        try out.append(gpa, '\n');
    }
    if (!found and taken) return error.NameTaken;
    if (!found) switch (format) {
        .passwd => try out.print(gpa, "{s}:{s}:{d}:{d}:{s}:{s}:{s}\n", .{ name, format.locked(), user.uid, user.gid, name, home, shell }),
        .master_passwd => try out.print(gpa, "{s}:{s}:{d}:{d}::0:0:{s}:{s}:{s}\n", .{ name, format.locked(), user.uid, user.gid, name, home, shell }),
    };
    return out.toOwnedSlice(gpa);
}

/// `groups`, /etc/group (name, password, gid, members, on both systems), with a group for
/// `gid`: kept as it is when one is there, else one named `name` added.
pub fn withGroup(gpa: std.mem.Allocator, format: Format, groups: []const u8, gid: u32, name: []const u8) ![]u8 {
    try checkField(name);
    var lines = std.mem.splitScalar(u8, groups, '\n');
    while (lines.next()) |line| {
        var buffer: [10][]const u8 = undefined;
        const fields = split(line, &buffer) orelse continue;
        if (fields.len != 4) continue;
        if (isUid(fields[2], gid)) return gpa.dupe(u8, groups);
        if (std.mem.eql(u8, fields[0], name)) return error.GroupNameTaken;
    }
    const end = if (groups.len == 0 or groups[groups.len - 1] == '\n') "" else "\n";
    return gpa.print("{s}{s}{s}:{s}:{d}:\n", .{ groups, end, name, format.locked(), gid });
}

/// A line's fields, or null for a blank line, a comment, or a line of more fields than any
/// database has.
fn split(line: []const u8, buffer: *[10][]const u8) ?[]const []const u8 {
    if (line.len == 0 or line[0] == '#') return null;
    var count: usize = 0;
    var fields = std.mem.splitScalar(u8, line, ':');
    while (fields.next()) |field| {
        if (count == buffer.len) return null;
        buffer[count] = field;
        count += 1;
    }
    return buffer[0..count];
}

fn isUid(field: []const u8, id: u32) bool {
    const parsed = std.fmt.parseInt(u32, field, 10) catch return false;
    return parsed == id;
}

/// A name or home a line can hold: no field separator, no line end, and not empty.
fn checkField(text: []const u8) !void {
    if (text.len == 0 or std.mem.findAny(u8, text, ":\n") != null) return error.AccountField;
}

const alpine_passwd =
    \\root:x:0:0:root:/root:/bin/sh
    \\bin:x:1:1:bin:/bin:/sbin/nologin
    \\nobody:x:65534:65534:nobody:/:/sbin/nologin
    \\
;

test "a uid with no entry is added with the machine's home and shell" {
    const gpa = std.testing.allocator;
    const out = try withUser(gpa, .passwd, alpine_passwd, .{ .uid = 1001, .gid = 118 }, "runner", "/home/runner");
    defer gpa.free(out);
    try std.testing.expectEqualStrings(alpine_passwd ++ "runner:x:1001:118:runner:/home/runner:/bin/sh\n", out);
}

test "the first entry of a uid takes the home and shell, keeping its name and the rest" {
    const gpa = std.testing.allocator;
    const master =
        \\# comment
        \\root::0:0::0:0:Charlie &:/root:/bin/csh
        \\toor:*:0:0::0:0:Bourne-again Superuser:/root:
        \\daemon:*:1:1::0:0:Owner of many system processes:/root:/usr/sbin/nologin
        \\
    ;
    const out = try withUser(gpa, .master_passwd, master, .{ .uid = 0, .gid = 0 }, "runner", "/home/runner");
    defer gpa.free(out);
    try std.testing.expectEqualStrings(
        \\# comment
        \\root::0:0::0:0:Charlie &:/home/runner:/bin/sh
        \\toor:*:0:0::0:0:Bourne-again Superuser:/root:
        \\daemon:*:1:1::0:0:Owner of many system processes:/root:/usr/sbin/nologin
        \\
    , out);
}

test "a master.passwd entry carries its class, change and expire fields" {
    const gpa = std.testing.allocator;
    const out = try withUser(gpa, .master_passwd, "", .{ .uid = 1001, .gid = 1001 }, "runner", "/home/runner");
    defer gpa.free(out);
    try std.testing.expectEqualStrings("runner:*:1001:1001::0:0:runner:/home/runner:/bin/sh\n", out);
}

test "a name another uid holds, or a field a line cannot hold, is refused" {
    const gpa = std.testing.allocator;
    // The uid's own entry keeps its name, whatever the host calls it.
    const kept = try withUser(gpa, .passwd, alpine_passwd, .{ .uid = 1, .gid = 1 }, "root", "/home/bin");
    defer gpa.free(kept);
    try std.testing.expect(std.mem.find(u8, kept, "bin:x:1:1:bin:/home/bin:/bin/sh\n") != null);
    try std.testing.expectError(error.NameTaken, withUser(gpa, .passwd, alpine_passwd, .{ .uid = 1001, .gid = 1001 }, "bin", "/home/bin"));
    try std.testing.expectError(error.AccountField, withUser(gpa, .passwd, alpine_passwd, .{ .uid = 1001, .gid = 1001 }, "a:b", "/home/runner"));
    try std.testing.expectError(error.AccountField, withUser(gpa, .passwd, alpine_passwd, .{ .uid = 1001, .gid = 1001 }, "runner", "/home/a\nb"));
}

test "a gid with a group keeps it; one without gains a group of the account's name" {
    const gpa = std.testing.allocator;
    const groups = "root:x:0:root\ndialout:x:20:\n";
    const kept = try withGroup(gpa, .passwd, groups, 20, "runner");
    defer gpa.free(kept);
    try std.testing.expectEqualStrings(groups, kept);
    const added = try withGroup(gpa, .master_passwd, "wheel:*:0:root", 118, "runner");
    defer gpa.free(added);
    try std.testing.expectEqualStrings("wheel:*:0:root\nrunner:*:118:\n", added);
    try std.testing.expectError(error.GroupNameTaken, withGroup(gpa, .passwd, groups, 118, "dialout"));
}

test "the account's name is the host's USER, then LOGNAME, else user" {
    try std.testing.expectEqualStrings("runner", nameIn(&.{ "LOGNAME=other", "USER=runner" }));
    try std.testing.expectEqualStrings("other", nameIn(&.{ "USER=", "LOGNAME=other" }));
    try std.testing.expectEqualStrings("user", nameIn(&.{"HOME=/home/runner"}));
}

/// Whether this program is built for a target only a test machine runs (vm.zig's
/// `machineFor`): no hosted runner is riscv64 Linux or x86_64 FreeBSD.
const on_machine = (builtin.target.os.tag == .linux and builtin.target.cpu.arch == .riscv64) or (builtin.target.os.tag == .freebsd and builtin.target.cpu.arch == .x86_64);

test "on a test machine, the program's user has an account whose home is HOME" {
    if (!on_machine) return error.SkipZigTest;
    const home = std.testing.environ.getPosix("HOME") orelse return error.NoHome;
    switch (builtin.target.os.tag) {
        // FreeBSD's lookup, through the databases pwd_mkdb made.
        .freebsd => {
            const entry = std.c.getpwuid(std.c.getuid()) orelse return error.NoAccount;
            try std.testing.expectEqualStrings(home, std.mem.span(entry.dir orelse return error.NoHome));
            try std.testing.expect(std.c.getgrgid(std.c.getgid()) != null);
        },
        // musl's, which reads /etc/passwd as text.
        else => {
            const io = std.testing.io;
            var buffer: [64 * 1024]u8 = undefined;
            const database = try std.Io.Dir.cwd().readFile(io, "/etc/passwd", &buffer);
            const uid = std.os.linux.getuid();
            var lines = std.mem.splitScalar(u8, database, '\n');
            const entry = while (lines.next()) |line| {
                var fields: [10][]const u8 = undefined;
                const parts = split(line, &fields) orelse continue;
                if (parts.len == Format.passwd.fields() and isUid(parts[2], uid)) break parts;
            } else return error.NoAccount;
            try std.testing.expectEqualStrings(home, entry[Format.passwd.home()]);
        },
    }
}
