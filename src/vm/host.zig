//! The test machine's host side: a program built for a Linux target no runner
//! is runs on that target's own kernel, booted under QEMU's system emulation,
//! with the host's files at their paths, its standard streams on the
//! machine's serial ports, and its ending as the host's own.
//!
//! `preflight-vm image <alpine> <rootfs> <init> <kernel> <initrd>` makes the
//! boot image once per build, from Alpine Linux's boot files and root file
//! system and the machine's first process (vm/guest.zig). `preflight-vm install
//! <kernel> <initrd> <rootfs> <initrd-out> <package>...` adds the Alpine packages
//! a package's tests need to it, installed by Alpine's own `apk` on the machine.
//! `preflight-vm overlay <initrd> <tree> <initrd-out>` adds a tree under
//! `/usr/local`: the package's held git, built for the machine.
//! `preflight-vm run <kernel> <initrd> <program> [args...]` runs one program on
//! it: the build puts it in front of each run of a riscv64 test or program.
//! `preflight-vm freebsd-image <kernel-set> <runtime> <init> <kernel> <root> [tree...]` and
//! `freebsd-run` do the same for x86_64 FreeBSD on FreeBSD's own kernel under KVM
//! (vm/freebsd.zig), the trees (the package's held git) under the image's `/usr/local`.
const std = @import("std");
const builtin = @import("builtin");
const ensign = @import("ensign");
const Io = std.Io;
const cpio = @import("cpio.zig");
const seam = @import("input.zig");
const described = @import("described.zig");
const gzip = @import("gzip.zig");
const identity = @import("identity.zig");
const freebsd = @import("freebsd.zig");
const kindOf = @import("freebsd/tree.zig").kindOf;
const known = @import("freebsd/tree.zig").known;
const Machine = @import("qemu.zig").Machine;
const optionValue = @import("qemu.zig").optionValue;
const Ending = @import("ending.zig").Ending;

/// What the build runs preflight-vm with: one command a run.
const Arguments = struct {
    command: union(enum) {
        image: struct {
            alpine: []const u8,
            rootfs: []const u8,
            init: []const u8,
            kernel_out: []const u8,
            initrd_out: []const u8,
            pub const spec: ensign.Spec(@This()) = .{ .about = "Make the riscv64 machine's kernel and initrd", .options = .{ .alpine = .{ .positional = true }, .rootfs = .{ .positional = true }, .init = .{ .positional = true }, .kernel_out = .{ .positional = true }, .initrd_out = .{ .positional = true } } };
        },
        install: struct {
            kernel: []const u8,
            initrd: []const u8,
            rootfs: []const u8,
            initrd_out: []const u8,
            packages: []const []const u8,
            pub const spec: ensign.Spec(@This()) = .{ .about = "Install Alpine packages into the machine's initrd", .options = .{ .kernel = .{ .positional = true }, .initrd = .{ .positional = true }, .rootfs = .{ .positional = true }, .initrd_out = .{ .positional = true }, .packages = .{ .positional = true } } };
        },
        overlay: struct {
            initrd: []const u8,
            tree: []const u8,
            initrd_out: []const u8,
            pub const spec: ensign.Spec(@This()) = .{ .about = "Add a tree to the machine's initrd", .options = .{ .initrd = .{ .positional = true }, .tree = .{ .positional = true }, .initrd_out = .{ .positional = true } } };
        },
        run: Run,
        freebsd_image: struct {
            kernel_set: []const u8,
            runtime_image: []const u8,
            init: []const u8,
            kernel_out: []const u8,
            root_out: []const u8,
            /// Trees under the image's `/usr/local`, in order, one put later winning a path two
            /// share: the package's held git, built for the machine, where the package holds one,
            /// then the package's own trees for the machine (`vm_trees.freebsd`).
            trees: []const []const u8 = &.{},
            pub const spec: ensign.Spec(@This()) = .{ .about = "Make the FreeBSD machine's kernel and root image", .options = .{ .kernel_set = .{ .positional = true }, .runtime_image = .{ .positional = true }, .init = .{ .positional = true }, .kernel_out = .{ .positional = true }, .root_out = .{ .positional = true }, .trees = .{ .positional = true } } };
        },
        freebsd_run: Run,
    },

    pub const spec: ensign.Spec(@This()) = .{ .name = "preflight-vm", .about = "Make the test machines' images and run programs on them" };

    /// A program run on a machine, with its arguments as given.
    const Run = struct {
        kernel: []const u8,
        image: []const u8,
        command: []const []const u8,
        pub const spec: ensign.Spec(@This()) = .{ .about = "Run a program on the machine and end as it ended", .options = .{ .kernel = .{ .positional = true }, .image = .{ .positional = true }, .command = .{ .positional = true, .raw = true, .help = "The program and its arguments" } } };
    };
};

/// The machine's QEMU, found on PATH.
const qemu = "qemu-system-riscv64";
/// The machine's memory, which also holds its scratch files.
const memory = "2G";
const max_cpus = 8;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.arena.allocator();
    switch (ensign.parseOrExit(Arguments, init).command) {
        .image => |a| try image(io, gpa, .{ .alpine = a.alpine, .rootfs = a.rootfs, .init = a.init, .kernel = a.kernel_out, .initrd = a.initrd_out }),
        .install => |a| return install(io, gpa, .{ .kernel = a.kernel, .initrd = a.initrd, .rootfs = a.rootfs, .out = a.initrd_out }, a.packages),
        .overlay => |a| try overlay(io, gpa, a.initrd, a.tree, a.initrd_out),
        .run => |a| return run(io, gpa, init.environ_map, a.kernel, a.image, try runCommand(a.command)),
        .freebsd_image => |a| try freebsd.image(io, gpa, .{ .kernel_set = a.kernel_set, .runtime = a.runtime_image, .init = a.init, .kernel = a.kernel_out, .root = a.root_out, .trees = a.trees }),
        .freebsd_run => |a| return freebsdRun(io, gpa, init.environ_map, a.kernel, a.image, try runCommand(a.command)),
    }
    return 0;
}

/// A run's program and its arguments: at least the program.
fn runCommand(command: []const []const u8) error{MissingProgram}![]const []const u8 {
    if (command.len == 0) return error.MissingProgram;
    return command;
}

const ImagePaths = struct { alpine: []const u8, rootfs: []const u8, init: []const u8, kernel: []const u8, initrd: []const u8 };

/// The boot files: the kernel as QEMU loads it (a raw image; Alpine ships it
/// compressed), and one archive holding the root file system, the kernel's
/// modules out of Alpine's own initramfs, the image of its full module tree, and
/// the machine's first process as `/init`.
fn image(io: Io, gpa: std.mem.Allocator, paths: ImagePaths) !void {
    const cwd = Io.Dir.cwd();
    var alpine = try cwd.openDir(io, paths.alpine, .{});
    defer alpine.close(io);

    const kernel = try seam.file(io, alpine, "boot/vmlinuz-lts", gpa, .part);
    const raw_kernel = if (std.mem.startsWith(u8, kernel, "\x1f\x8b")) try gzip.decompress(gpa, kernel, .limited(1024 * 1024 * 1024)) else kernel;
    try cwd.writeFile(io, .{ .sub_path = paths.kernel, .data = raw_kernel });

    const out = try cwd.createFile(io, paths.initrd, .{});
    defer out.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var file_writer = out.writer(io, &buffer);
    var archive: cpio.Writer = .{ .out = &file_writer.interface };

    var rootfs = try cwd.openDir(io, paths.rootfs, .{ .iterate = true });
    defer rootfs.close(io);
    try addTree(io, gpa, &archive, rootfs, &.{}, null);

    const initramfs = try gzip.decompress(gpa, try seam.file(io, alpine, "boot/initramfs-lts", gpa, .part), .limited(1024 * 1024 * 1024));
    var modules: cpio.Reader = .{ .bytes = initramfs };
    while (try modules.next()) |entry| {
        const name = std.mem.trimStart(u8, entry.name, "./");
        if (!std.mem.eql(u8, name, "usr/lib/modules") and !std.mem.startsWith(u8, name, "usr/lib/modules/")) continue;
        try archive.add(.{ .name = name, .kind = entry.kind, .mode = entry.mode, .data = entry.data });
    }

    try archive.add(.{ .name = "preflight", .kind = .directory, .mode = 0o755 });
    try archive.add(.{ .name = "preflight/modules.squashfs", .kind = .file, .mode = 0o644, .data = try seam.file(io, alpine, "boot/modloop-lts", gpa, .part) });
    try archive.add(.{ .name = "init", .kind = .file, .mode = 0o755, .data = try seam.file(io, cwd, paths.init, gpa, .part) });
    try archive.finish();
    try file_writer.interface.flush();
}

/// Every member of a root file system, parents before what they hold, but those
/// under `leave`. The package cache keeps no owners and only the executable bit,
/// so files are root's, 0755 or 0644. A tree unpacked over `over` keeps that
/// tree's links where it has a directory: what it holds goes through the link.
fn addTree(io: Io, gpa: std.mem.Allocator, archive: *cpio.Writer, root: Io.Dir, leave: []const []const u8, over: ?Io.Dir) !void {
    return addTreeUnder(io, gpa, archive, root, "", leave, over);
}

/// `addTree` with every member named under `under` (`usr/local`), its parents first.
fn addTreeUnder(io: Io, gpa: std.mem.Allocator, archive: *cpio.Writer, root: Io.Dir, under: []const u8, leave: []const []const u8, over: ?Io.Dir) !void {
    if (under.len != 0) {
        var parents = std.mem.splitScalar(u8, under, '/');
        var at: usize = 0;
        while (parents.next()) |part| {
            at += part.len;
            try archive.add(.{ .name = under[0..at], .kind = .directory, .mode = 0o755 });
            at += 1;
        }
    }
    var walker = try root.walkSelectively(gpa);
    defer walker.deinit();
    var link_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    while (try walker.next(io)) |listed| {
        if (leftOut(listed.path, leave)) continue;
        const entry = try known(io, listed);
        switch (entry.kind) {
            .directory => {
                try walker.enter(io, entry);
                if (over) |base| {
                    const stat: ?Io.File.Stat = base.statFile(io, entry.path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                        error.FileNotFound, error.NotDir => null,
                        else => |e| return e,
                    };
                    if (stat) |found| if (found.kind == .sym_link) continue;
                }
                try archive.add(.{ .name = try named(gpa, under, entry.path), .kind = .directory, .mode = 0o755 });
            },
            .sym_link => {
                const target = try seam.link(io, root, entry.path, &link_buffer);
                try archive.add(.{ .name = try named(gpa, under, entry.path), .kind = .symlink, .mode = 0o777, .data = target });
            },
            .file => {
                const stat = try root.statFile(io, entry.path, .{});
                const executable = stat.permissions.toMode() & 0o111 != 0;
                const data = try seam.file(io, root, entry.path, gpa, .part);
                try archive.add(.{ .name = try named(gpa, under, entry.path), .kind = .file, .mode = if (executable) 0o755 else 0o644, .data = data });
            },
            else => return error.UnsupportedRootMember,
        }
    }
}

fn named(gpa: std.mem.Allocator, under: []const u8, path: []const u8) ![]const u8 {
    return if (under.len == 0) path else gpa.print("{s}/{s}", .{ under, path });
}

/// The boot image with a tree added under `/usr/local` (the package's held git, built for the
/// machine), as a further archive the kernel unpacks over the image.
fn overlay(io: Io, gpa: std.mem.Allocator, initrd: []const u8, tree: []const u8, out_path: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const out = try cwd.createFile(io, out_path, .{});
    defer out.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var file_writer = out.writer(io, &buffer);
    try file_writer.interface.writeAll(try seam.file(io, cwd, initrd, gpa, .image));
    var archive: cpio.Writer = .{ .out = &file_writer.interface };
    var root = try cwd.openDir(io, tree, .{ .iterate = true });
    defer root.close(io);
    try addTreeUnder(io, gpa, &archive, root, "usr/local", &.{}, null);
    try archive.finish();
    try file_writer.interface.flush();
}

/// Runs `argv` on the machine and ends as it ended: its exit code, or its signal.
fn run(io: Io, gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, kernel: []const u8, initrd: []const u8, argv: []const []const u8) !u8 {
    const run_path = try describe(io, gpa, environ, argv);
    const ending = boot(io, gpa, kernel, initrd, run_path, .offline) catch |err| {
        try removeRun(io, gpa, run_path);
        return err;
    };
    try endRun(io, gpa, run_path, ending);
    switch (ending) {
        .exited => |code| return code,
        .signal => |sig| raiseOwn(io, sig),
    }
}

/// Runs one program on the FreeBSD machine, as `run` does on the riscv64 one. A
/// machine that ends without the program's ending keeps its run directory, its
/// console among it, and names it.
fn freebsdRun(io: Io, gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, kernel: []const u8, root: []const u8, argv: []const []const u8) !u8 {
    const stderr = Io.File.stderr();
    if (freebsd.hostRefusal(io)) |reason| {
        try stderr.writeStreamingAll(io, try gpa.print("preflight-vm: ci-vm=freebsd: {s}\n", .{reason}));
        return 2;
    }
    const run_path = try describe(io, gpa, environ, argv);
    const ending = freebsd.run(io, gpa, kernel, root, run_path, freebsd.bootSeconds(argv[1..]), forwardInput) catch |err| {
        try stderr.writeStreamingAll(io, try gpa.print("preflight-vm: the FreeBSD machine's run is kept in {s}\n", .{run_path}));
        return err;
    };
    try endRun(io, gpa, run_path, ending);
    switch (ending) {
        .exited => |code| return code,
        .signal => |sig| if (freebsd.linuxSignal(sig)) |linux_sig| raiseOwn(io, linux_sig) else std.process.exit(@intCast(128 + sig)), // safe: classify takes no signal above freebsd.max_signal, 126, so 128 + it is a byte, as a shell's exit code for it
    }
}

/// The build names its cache to a run of the tests by this argument.
const cache_flag = "--cache-dir=";

/// Writes the run of `argv` in a directory of its own, as the machine's first
/// process reads it (vm/guest.zig, vm/freebsd/guest.zig), and returns its path.
fn describe(io: Io, gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, argv: []const []const u8) ![]const u8 {
    const cwd = Io.Dir.cwd();
    const here = try cwd.realPathFileAlloc(io, ".", gpa);
    const run_path = try runDirectory(io, gpa, here);
    var run_dir = try cwd.openDir(io, run_path, .{});
    defer run_dir.close(io);

    var dropped: std.ArrayList([]const u8) = .empty;
    try writeRun(io, gpa, run_dir, try programRun(io, gpa, environ, here, argv, runUser(), &dropped));
    // A variable left out is never silent: its name, never its value.
    if (try droppedLine(gpa, dropped.items)) |line| try Io.File.stderr().writeStreamingAll(io, line);
    return run_path;
}

/// The run of `argv`, a program and its arguments, in the directory `here`, with what of
/// `environ` the machine takes; the names of the rest are added to `dropped`.
fn programRun(io: Io, gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, here: []const u8, argv: []const []const u8, user: described.User, dropped: *std.ArrayList([]const u8)) !described.Run {
    const cwd = Io.Dir.cwd();
    const guest_argv = try gpa.alloc([:0]const u8, argv.len);
    guest_argv[0] = try cwd.realPathFileAlloc(io, argv[0], gpa);
    for (guest_argv[1..], argv[1..]) |*own, arg| own.* = try gpa.dupeSentinel(u8, arg, 0);
    const placed = try mountsOf(io, gpa, here, guest_argv[0], argv[1..]);
    const mounts = try gpa.alloc(described.Mount, placed.len);
    const reach = try gpa.alloc([]const u8, placed.len);
    for (mounts, reach, placed) |*mount, *path, each| {
        mount.* = .{ .path = try gpa.dupeSentinel(u8, each.path, 0), .host = if (each.memory) null else try cwd.realPathFileAlloc(io, each.path, gpa) };
        path.* = each.path;
    }
    return .{ .argv = guest_argv, .environ = try guestEnviron(gpa, environ, reach, dropped), .mounts = mounts, .cwd = here, .user = user };
}

/// Writes `run_of`'s description in `dir`, the run directory the machine mounts: every file its
/// first process reads.
fn writeRun(io: Io, gpa: std.mem.Allocator, dir: Io.Dir, run_of: described.Run) !void {
    for (std.enums.values(described.File)) |file| try dir.writeFile(io, .{ .sub_path = @tagName(file), .data = try run_of.text(gpa, file) });
}

/// The machine's own global cache for its Zig, on its tmpfs: the host's is a host path
/// (setup-zig's under the runner's temp, which the machine cannot open), and a cache
/// shared over 9p would lose what Zig's cache relies on (its locks, a write a read sees).
const guest_global_cache = "ZIG_GLOBAL_CACHE_DIR=/tmp/zig-global-cache";

/// The run's environment, as the machine's first process reads it: the host's, less what
/// is the host's alone. The progress pipe is the host's and the machine has its own
/// programs; its scratch (`TMPDIR`) and Zig's global cache are its own. A variable naming
/// host paths (an absolute path, or a list of them separated by `:`) passes only when each
/// lies in a directory of `reach`, those the machine binds or makes at the same path: any
/// other names a path the machine cannot open, or opens as its own, different file, and
/// its name is added to `dropped`.
/// `HOME` passes: the machine makes the user's home, empty, at that path (vm/guest.zig's and
/// vm/freebsd/guest.zig's `makeHome`). A user directory under it (`XDG_*`) passes too, a place
/// in that home; any other path under it is the host's (a runner's temp and workspace live in
/// its home) and passes only where the machine binds it.
fn guestEnviron(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, reach: []const []const u8, dropped: *std.ArrayList([]const u8)) ![]const [:0]const u8 {
    var out: std.ArrayList([:0]const u8) = .empty;
    const home = environ.get("HOME") orelse "";
    const in_home = if (home.len > 1 and home[0] == '/') try std.mem.concat(gpa, []const u8, &.{ reach, &.{home} }) else reach;
    for (environ.keys(), environ.values()) |key, value| {
        if (std.mem.eql(u8, key, "ZIG_PROGRESS") or std.mem.eql(u8, key, "PATH") or std.mem.eql(u8, key, "TMPDIR") or std.mem.eql(u8, key, "ZIG_GLOBAL_CACHE_DIR")) continue;
        const passes = std.mem.eql(u8, key, "HOME") or reachable(value, if (std.mem.startsWith(u8, key, "XDG_")) in_home else reach);
        if (!passes) {
            try dropped.append(gpa, key);
            continue;
        }
        try out.append(gpa, try gpa.printSentinel("{s}={s}", .{ key, value }, 0));
    }
    // A test's scratch is the machine's memory, never the host's share: 9p drops what a
    // test of files relies on (a shared mapping's write a read does not see, a FIFO that
    // will not open, a directory's sync). Both machines mount /tmp as tmpfs.
    try out.appendSlice(gpa, &.{ "TMPDIR=/tmp", guest_global_cache });
    return out.toOwnedSlice(gpa);
}

/// The one line naming the variables left out of the machine's environment, never their
/// values; null when none was.
fn droppedLine(gpa: std.mem.Allocator, names: []const []const u8) !?[]u8 {
    if (names.len == 0) return null;
    return try gpa.print("preflight-vm: left out of the machine's environment, naming host paths it does not reach: {s}\n", .{try std.mem.join(gpa, ", ", names)});
}

/// Whether each host path `value` names lies in a directory of `reach`; a value naming
/// none (a word, a number, a URL, a relative path) passes. A path with a `.` or `..`
/// component is not taken to lie anywhere.
fn reachable(value: []const u8, reach: []const []const u8) bool {
    var parts = std.mem.splitScalar(u8, value, ':');
    while (parts.next()) |part| {
        // `//` begins a URL's authority (`https://...` splits there), not a path.
        if (part.len == 0 or part[0] != '/' or std.mem.startsWith(u8, part, "//")) continue;
        if (!within(part, reach)) return false;
    }
    return true;
}

/// Whether the absolute `path` is a directory of `reach` or lies under one.
fn within(path: []const u8, reach: []const []const u8) bool {
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return false;
    for (reach) |dir| {
        if (std.mem.eql(u8, dir, "/") or std.mem.eql(u8, path, dir)) return true;
        if (path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/') return true;
    }
    return false;
}

/// The user this program runs as, whom the machine runs its program as, as the build does here.
fn runUser() described.User {
    const user = identity.current();
    return .{ .uid = user.uid, .gid = user.gid };
}

/// Ends a run whose machine reported the program's ending: one that passed leaves nothing; one
/// that did not is named, with its run directory kept, the machine's console among it, as the
/// job keeps it for the hosted run's artifacts. A test run on FreeBSD failed with nothing
/// else said (release run 45273561514): its build's summary never printed, and its directory,
/// gone, held the only account of it.
fn endRun(io: Io, gpa: std.mem.Allocator, run_path: []const u8, ending: Ending) !void {
    if (std.meta.eql(ending, Ending{ .exited = 0 })) return removeRun(io, gpa, run_path);
    var line: [512]u8 = undefined;
    try Io.File.stderr().writeStreamingAll(io, try describeEnding(&line, ending, run_path));
}

/// What a run that did not pass says of itself.
fn describeEnding(line: []u8, ending: Ending, run_path: []const u8) ![]const u8 {
    return switch (ending) {
        .exited => |code| std.mem.print(line, "preflight-vm: the program exited {d}; the machine's run is kept in {s}\n", .{ code, run_path }),
        .signal => |sig| std.mem.print(line, "preflight-vm: the program ended by signal {d}; the machine's run is kept in {s}\n", .{ sig, run_path }),
    };
}

test "a path a run's arguments name that the host has no entry at yet is made in the host's nearest directory, bound before the binds beneath it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A replay's caches, as cloak nightly 49950597936's: the tests' cache inside them, and
    // the run's records beside it, which the run makes.
    try tmp.dir.createDirPath(io, "caches/local");
    try tmp.dir.createDirPath(io, "package/zig-out/bin");
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const caches = try Io.Dir.path.join(a, &.{ base, "caches" });
    const local = try Io.Dir.path.join(a, &.{ caches, "local" });
    const package = try Io.Dir.path.join(a, &.{ base, "package" });
    const bin = try Io.Dir.path.join(a, &.{ package, "zig-out", "bin" });
    const mounts = try mountsOf(io, a, package, try Io.Dir.path.join(a, &.{ bin, "test" }), &.{
        try a.print("--cache-dir={s}", .{local}),
        try a.print("--preflight-records={s}/preflight-counts", .{caches}),
        // A file not made yet, two directories below the nearest the host has.
        try Io.Dir.path.join(a, &.{ caches, "made", "later", "out.json" }),
        // Nothing of it on the host but the root, which is never bound for it.
        "/preflight-no-such-directory/records",
        "--seed=0x2c3632ad",
    });
    try expectMounts(&.{
        .{ .path = caches, .memory = false },
        .{ .path = local, .memory = false },
        .{ .path = try Io.Dir.path.join(a, &.{ local, "tmp" }), .memory = true },
        .{ .path = package, .memory = false },
        .{ .path = try Io.Dir.path.join(a, &.{ package, ".zig-cache", "tmp" }), .memory = true },
        .{ .path = bin, .memory = false },
    }, mounts);
    // A file the host has binds the directory holding it, as before.
    try tmp.dir.writeFile(io, .{ .sub_path = "caches/local/given", .data = "" });
    try std.testing.expectEqualStrings(local, (try placeOf(io, try Io.Dir.path.join(a, &.{ local, "given" }))).?);
}

test "what a run's arguments name beneath a scratch directory is the host's, bound over the machine's memory" {
    // The machines' paths are POSIX's, as their hosts' are.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // As `b.addTempFiles`'s, `b.tmpPath`'s, and the directory a run with a dependency file writes in.
    try tmp.dir.createDirPath(io, ".zig-cache/tmp/0a/sub");
    try tmp.dir.createDirPath(io, ".zig-cache/tmp/0b");
    try tmp.dir.createDirPath(io, ".zig-cache/tmp/0c");
    try tmp.dir.createDirPath(io, ".zig-cache/tmp/0e/cache");
    try tmp.dir.createDirPath(io, ".zig-cache/o/0d");
    try tmp.dir.writeFile(io, .{ .sub_path = ".zig-cache/tmp/0a/sub/in.txt", .data = "given" });
    const here = try tmp.dir.realPathFileAlloc(io, ".", a);
    const scratch = try Io.Dir.path.join(a, &.{ here, ".zig-cache", "tmp" });
    const mounts = try mountsOf(io, a, here, try Io.Dir.path.join(a, &.{ here, "test" }), &.{
        ".zig-cache/tmp/0a/sub/in.txt",
        "--out=.zig-cache/tmp/0b",
        // One not written yet is made in the directory the build made for it, named whole.
        try Io.Dir.path.join(a, &.{ scratch, "0c", "deps", "out.d" }),
        // The host's already, in the directory the program runs in.
        ".zig-cache/o/0d/out.txt",
        // The scratch directory itself, and a name in it nothing made, stay the machine's.
        ".zig-cache/tmp",
        ".zig-cache/tmp/none.txt",
        // A cache there whose own tmp is a scratch too.
        "--cache-dir=.zig-cache/tmp/0e/cache",
        "--listen=-",
        "--verbose",
    });
    try expectMounts(&.{
        .{ .path = here, .memory = false },
        .{ .path = scratch, .memory = true },
        .{ .path = try Io.Dir.path.join(a, &.{ scratch, "0a", "sub" }), .memory = false },
        .{ .path = try Io.Dir.path.join(a, &.{ scratch, "0b" }), .memory = false },
        .{ .path = try Io.Dir.path.join(a, &.{ scratch, "0c" }), .memory = false },
        .{ .path = try Io.Dir.path.join(a, &.{ scratch, "0e", "cache", "tmp" }), .memory = true },
    }, mounts);
}

fn expectMounts(want: []const Mounted, got: []const Mounted) !void {
    var listed: [2]std.ArrayList(u8) = @splat(.empty);
    defer for (&listed) |*text| text.deinit(std.testing.allocator);
    for (&listed, [_][]const Mounted{ want, got }) |*text, mounts| for (mounts) |each|
        try text.print(std.testing.allocator, "{s}{s}\n", .{ each.path, if (each.memory) " (memory)" else "" });
    try std.testing.expectEqualStrings(listed[0].items, listed[1].items);
}

test "what a run's arguments name from the directory it runs in is on the machine wherever it is, and a word that is no path binds nothing" {
    // The machines' paths are POSIX's, as their hosts' are.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "examples", "data", "zig-out/bin" }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.writeFile(io, .{ .sub_path = "data/in.txt", .data = "given" });
    const package = try tmp.dir.realPathFileAlloc(io, ".", a);
    const examples = try Io.Dir.path.join(a, &.{ package, "examples" });
    const bin = try Io.Dir.path.join(a, &.{ package, "zig-out", "bin" });
    // As the build writes a file of the package for a run whose directory is another.
    const mounts = try mountsOf(io, a, examples, try Io.Dir.path.join(a, &.{ bin, "example" }), &.{ "./../data/in.txt", "a word", "--level=3", "." });
    try expectMounts(&.{
        .{ .path = try Io.Dir.path.join(a, &.{ package, "data" }), .memory = false },
        .{ .path = examples, .memory = false },
        .{ .path = try Io.Dir.path.join(a, &.{ examples, ".zig-cache", "tmp" }), .memory = true },
        .{ .path = bin, .memory = false },
    }, mounts);
}

test "an argument that names a file of the machine's own system leaves that system there" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const here = try tmp.dir.realPathFileAlloc(io, ".", a);
    const mounts = try mountsOf(io, a, here, try Io.Dir.path.join(a, &.{ here, "test" }), &.{ "/dev/null", "--shell=/bin/sh", "/etc/hosts", "/usr/bin/env", "/", "/usr/bin/../../dev/null" });
    try expectMounts(&.{
        .{ .path = here, .memory = false },
        .{ .path = try Io.Dir.path.join(a, &.{ here, ".zig-cache", "tmp" }), .memory = true },
    }, mounts);
    try std.testing.expect(!ofMachine("/usr/lib/zig") and !ofMachine("/tmp") and !ofMachine("/home/user"));
}

test "a program that runs in a scratch directory has it on the machine, its own scratch over it" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // As `b.tmpPath()` given as the run's directory, the build's cache named from there.
    try tmp.dir.createDirPath(io, ".zig-cache/tmp/0a");
    try tmp.dir.createDirPath(io, ".zig-cache/o/1b");
    const cache = try tmp.dir.realPathFileAlloc(io, ".zig-cache", a);
    const here = try Io.Dir.path.join(a, &.{ cache, "tmp", "0a" });
    const mounts = try mountsOf(io, a, here, try Io.Dir.path.join(a, &.{ cache, "o", "1b", "test" }), &.{"--cache-dir=./../.."});
    try expectMounts(&.{
        .{ .path = cache, .memory = false },
        .{ .path = try Io.Dir.path.join(a, &.{ cache, "o", "1b" }), .memory = false },
        .{ .path = try Io.Dir.path.join(a, &.{ cache, "tmp" }), .memory = true },
        .{ .path = here, .memory = false },
        .{ .path = try Io.Dir.path.join(a, &.{ here, ".zig-cache", "tmp" }), .memory = true },
    }, mounts);
}

test "a machine's run that did not pass is named and kept; one that passed is not described" {
    var line: [512]u8 = undefined;
    try std.testing.expectEqualStrings("preflight-vm: the program exited 1; the machine's run is kept in .zig-cache/preflight-vm-1\n", try describeEnding(&line, .{ .exited = 1 }, ".zig-cache/preflight-vm-1"));
    try std.testing.expectEqualStrings("preflight-vm: the program ended by signal 9; the machine's run is kept in r\n", try describeEnding(&line, .{ .signal = 9 }, "r"));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "passed", .default_dir);
    try tmp.dir.createDir(io, "failed", .default_dir);
    const base = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);
    const passed = try Io.Dir.path.join(std.testing.allocator, &.{ base, "passed" });
    defer std.testing.allocator.free(passed);
    const failed = try Io.Dir.path.join(std.testing.allocator, &.{ base, "failed" });
    defer std.testing.allocator.free(failed);
    try endRun(io, std.testing.allocator, passed, .{ .exited = 0 });
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "passed", .{}));
    try endRun(io, std.testing.allocator, failed, .{ .exited = 1 });
    try tmp.dir.access(io, "failed", .{});
}

/// Removes a run's directory once its machine has ended. One that cannot be removed is
/// named and left for the cache's prune: the run's ending, not its scratch directory, is
/// the result.
fn removeRun(io: Io, gpa: std.mem.Allocator, run_path: []const u8) !void {
    Io.Dir.cwd().deleteTree(io, run_path) catch |err| try Io.File.stderr().writeStreamingAll(io, try gpa.print("preflight-vm: the run directory {s} is left behind ({t}); the cache's prune takes it\n", .{ run_path, err }));
}

const InstallPaths = struct { kernel: []const u8, initrd: []const u8, rootfs: []const u8, out: []const u8 };

/// Where the machine's `apk` installs, on the run's share.
const install_root = "/run/preflight/root";

/// The boot image with `packages` added: Alpine's `apk` installs them and what they
/// need on the machine, from the release's own repositories over QEMU's user
/// network, into a root on the run's share, trusting the release's own signing
/// keys; that root follows the image as a second archive, which the kernel
/// unpacks over the first. Alpine keeps only the newest build of a package in a
/// release's repositories, so the packages are the release's current ones when
/// the image is made, as a hosted runner's tools are its image's.
fn install(io: Io, gpa: std.mem.Allocator, paths: InstallPaths, packages: []const []const u8) !u8 {
    const here = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    const run_path = try runDirectory(io, gpa, here);
    const installed = installIn(io, gpa, paths, packages, run_path);
    try removeRun(io, gpa, run_path);
    return installed;
}

/// `install`'s work, in the run directory `run_path`.
fn installIn(io: Io, gpa: std.mem.Allocator, paths: InstallPaths, packages: []const []const u8, run_path: []const u8) !u8 {
    const cwd = Io.Dir.cwd();
    var run_dir = try cwd.openDir(io, run_path, .{});
    defer run_dir.close(io);

    // apk reads the keys it trusts and the repositories it installs from under its root.
    var rootfs = try cwd.openDir(io, paths.rootfs, .{});
    defer rootfs.close(io);
    try run_dir.createDirPath(io, "root/etc/apk/keys");
    var keys = try rootfs.openDir(io, "etc/apk/keys", .{ .iterate = true });
    defer keys.close(io);
    var key_files = keys.iterate();
    while (try key_files.next(io)) |key| {
        if (try kindOf(io, keys, key) != .file) continue;
        const data = try seam.file(io, keys, key.name, gpa, .text);
        try run_dir.writeFile(io, .{ .sub_path = try gpa.print("root/etc/apk/keys/{s}", .{key.name}), .data = data });
    }
    const release = try seam.file(io, rootfs, "etc/apk/repositories", gpa, .text);
    // The release's repositories alone: edge drops the build a pin names, so no package comes from it.
    try run_dir.writeFile(io, .{ .sub_path = "root/etc/apk/repositories", .data = release });

    try writeRun(io, gpa, run_dir, try installRun(gpa, packages, runUser()));

    switch (try boot(io, gpa, paths.kernel, paths.initrd, run_path, .online)) {
        .exited => |code| if (code != 0) {
            try Io.File.stderr().writeStreamingAll(io, try gpa.print("preflight-vm: apk could not install {s} (exit {d})\n", .{ try std.mem.join(gpa, " ", packages), code }));
            return code;
        },
        .signal => |sig| raiseOwn(io, sig),
    }

    const out = try cwd.createFile(io, paths.out, .{});
    defer out.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var file_writer = out.writer(io, &buffer);
    try file_writer.interface.writeAll(try seam.file(io, cwd, paths.initrd, gpa, .image));
    var archive: cpio.Writer = .{ .out = &file_writer.interface };
    var root = try run_dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    // The package database stays the image's own: these files are tools for tests.
    try addTree(io, gpa, &archive, root, &.{ "etc/apk", "lib/apk", "var/cache/apk" }, rootfs);
    try archive.finish();
    try file_writer.interface.flush();
    return 0;
}

/// The run that installs `packages`: `apk`, on the machine's own files and the run's share. As
/// `user`, the build's, who owns the share: apk's user mode leaves owners alone, which the share
/// could not keep.
fn installRun(gpa: std.mem.Allocator, packages: []const []const u8, user: described.User) !described.Run {
    var argv: std.ArrayList([:0]const u8) = .empty;
    try argv.appendSlice(gpa, &.{ "/sbin/apk", "add", "--root", install_root, "--initdb", "--usermode", "--no-scripts", "--no-cache", "--no-progress" });
    for (packages) |package| try argv.append(gpa, try gpa.dupeSentinel(u8, package, 0));
    return .{ .argv = argv.items, .environ = &.{}, .mounts = &.{}, .cwd = "/", .user = user };
}

/// A scratch directory for one boot, shared with the machine as `run`.
fn runDirectory(io: Io, gpa: std.mem.Allocator, here: []const u8) ![]const u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    const run_path = try gpa.print("{s}/.zig-cache/tmp/preflight-vm-{x}", .{ here, random });
    try Io.Dir.cwd().createDirPath(io, run_path);
    return run_path;
}

/// Whether the machine reaches the network: only to install packages.
const Network = enum { offline, online };

/// Boots the machine on the run described in `run_path` and returns how its
/// program ended.
fn boot(io: Io, gpa: std.mem.Allocator, kernel: []const u8, initrd: []const u8, run_path: []const u8, network: Network) !Ending {
    const cwd = Io.Dir.cwd();
    const cpus = @min(std.Thread.getCpuCount() catch 1, max_cpus);
    const console = try gpa.print("file:{s}/console", .{run_path});
    const status_path = try gpa.print("{s}/status", .{run_path});
    const share = try gpa.print("local,id=run,path={s},security_model=none", .{try optionValue(gpa, run_path)});
    const machine_argv = [_][]const u8{
        qemu,                                       "-machine",                                  "virt",                                     "-cpu",                              "rv64",
        "-smp",                                     try gpa.print("{d}", .{cpus}),               "-m",                                       memory,                              "-nodefaults",
        "-display",                                 "none",                                      "-no-reboot",                               "-bios",                             "default",
        "-kernel",                                  kernel,                                      "-initrd",                                  initrd,                              "-append",
        "console=ttyS0 loglevel=4 panic=-1",        "-serial",                                   console,                                    "-device",                           "virtio-serial-device",
        "-chardev",                                 "stdio,id=io,signal=off",                    "-device",                                  "virtserialport,chardev=io,name=io",
        // Appended, so that a log the host's stderr is redirected to is not truncated.
        "-chardev",
        "file,id=err,path=/dev/stderr,append=on",   "-device",                                   "virtserialport,chardev=err,name=err",      "-chardev",                          try gpa.print("file,id=status,path={s}", .{try optionValue(gpa, status_path)}),
        "-device",                                  "virtserialport,chardev=status,name=status", "-fsdev",                                   share,                               "-device",
        "virtio-9p-device,fsdev=run,mount_tag=run", "-fsdev",                                    "local,id=host,path=/,security_model=none", "-device",                           "virtio-9p-device,fsdev=host,mount_tag=host",
    };
    // QEMU's user network: the machine is 10.0.2.15 behind a gateway at 10.0.2.2
    // and a resolver at 10.0.2.3, which the first process sets up when told to.
    const network_argv = [_][]const u8{ "-netdev", "user,id=net", "-device", "virtio-net-device,netdev=net" };
    const online_argv = machine_argv ++ network_argv;
    const qemu_argv: []const []const u8 = switch (network) {
        .offline => &machine_argv,
        .online => &online_argv,
    };
    if (network == .online) try cwd.writeFile(io, .{ .sub_path = try Io.Dir.path.join(gpa, &.{ run_path, described.network }), .data = "" });
    const machine = try Machine.start(io, gpa, qemu_argv);
    defer machine.end(io);
    // The machine's port has no end of input to give: a host that stops writing would
    // stall its writes. The pipe stays open, the forwarding's to the end of this program,
    // and the host's input reaches it as it comes.
    var owned_input = machine.child.takeStdin() orelse return error.MachineInput;
    var input: Io.File = undefined;
    owned_input.take(&input);
    const forward = try std.Thread.spawn(.{}, forwardInput, .{ io, input });
    forward.detach();
    const term = try machine.child.wait(io);

    const status = seam.file(io, cwd, status_path, gpa, .text) catch "";
    if (parseStatus(status)) |ending| return ending;
    try Io.File.stderr().writeStreamingAll(io, try gpa.print("preflight-vm: the machine ended ({any}) without its program's status \"{s}\"; its console:\n", .{ term, std.mem.trimEnd(u8, status, "\n") }));
    const log = seam.file(io, cwd, try gpa.print("{s}/console", .{run_path}), gpa, .console) catch "";
    try Io.File.stderr().writeStreamingAll(io, log[log.len -| 8192..]);
    return error.MachineFailed;
}

/// Whether `path` is one of `leave` or lies under one.
fn leftOut(path: []const u8, leave: []const []const u8) bool {
    for (leave) |prefix| {
        if (std.mem.eql(u8, path, prefix)) return true;
        if (path.len > prefix.len and std.mem.startsWith(u8, path, prefix) and path[prefix.len] == '/') return true;
    }
    return false;
}

/// A directory put on the machine for the program: the host's at `path`, or the machine's memory.
const Mounted = struct { path: []const u8, memory: bool };

/// The directories the machine has for the program, in the order it puts them there, each at
/// the path the program has for it. The machine's memory is where test files go: where
/// `std.testing.tmpDir` makes them, and the tmp of the cache the build names to the tests. The
/// host's are where the program runs (`here`), where it is (`program`), and where its arguments
/// (`args`, a `--name=` option's value too) point, an absolute path or one from `here`, which
/// is how Zig writes a path of the build once the run has a directory of its own.
///
/// A path the host has no entry at yet is one the program makes, so its nearest directory the
/// host has is bound, and the program makes it there as it would on the host. Left unbound,
/// the machine had no such directory: the run's records under a replay's caches
/// (`--preflight-records`) were made in a directory the machine itself made, as root, for a
/// bind beneath it, and the tests' process ended on AccessDenied (cloak nightly 49950597936).
///
/// What the build made in a scratch directory for this run is the host's, over the machine's
/// memory there: a temporary input, a directory it takes the program's output from, or the one
/// the program runs in. Zig makes each in a directory of its own in `.zig-cache/tmp`. A scratch
/// directory itself stays the machine's, and so does one an argument names that holds another
/// scratch (a cache of the tests' own there). So does the machine's system (`ofMachine`).
///
/// Ancestors come first, the two kinds together: a directory put over one put there before it
/// hides it.
fn mountsOf(io: Io, gpa: std.mem.Allocator, here: []const u8, program: []const u8, args: []const []const u8) ![]const Mounted {
    const Path = std.Io.Dir.path;
    var scratch: std.array_hash_map.String(void) = .empty;
    try scratch.put(gpa, try Path.join(gpa, &.{ here, ".zig-cache", "tmp" }), {});
    for (args) |arg| if (std.mem.cutPrefix(u8, arg, cache_flag)) |cache| try scratch.put(gpa, try Path.resolveAlloc(gpa, &.{ here, cache, "tmp" }), {});
    var places: std.array_hash_map.String(void) = .empty;
    for ([_][]const u8{ here, Path.dirname(program) orelse "/" }) |own| if (!scratch.contains(own)) try places.put(gpa, own, {});
    for (args) |arg| {
        const value = valueOf(arg) orelse continue;
        const path = try Path.resolveAlloc(gpa, &.{ here, value });
        const in_scratch = beneathOne(path, scratch.keys());
        // Beneath `here`, which is there whole, a word that is no path at all would be one too.
        if (!Path.isAbsolute(value) and !in_scratch and (std.mem.eql(u8, path, here) or beneathOne(path, &.{here}))) continue;
        // One given whole keeps the way it was written, each directory of which is made.
        const place = try placeOf(io, if (Path.isAbsolute(value) and !in_scratch) value else path) orelse continue;
        if (scratch.contains(place) or ofMachine(try Path.resolveAlloc(gpa, &.{place}))) continue;
        const holds_scratch = for (scratch.keys()) |each| {
            if (beneathOne(each, &.{place})) break true;
        } else false;
        if (holds_scratch and beneathOne(place, scratch.keys())) continue;
        try places.put(gpa, place, {});
    }
    const mounts = try gpa.alloc(Mounted, scratch.count() + places.count());
    for (mounts[0..scratch.count()], scratch.keys()) |*each, path| each.* = .{ .path = path, .memory = true };
    for (mounts[scratch.count()..], places.keys()) |*each, path| each.* = .{ .path = path, .memory = false };
    std.mem.sort(Mounted, mounts, {}, struct {
        fn less(_: void, left: Mounted, right: Mounted) bool {
            return std.mem.lessThan(u8, left.path, right.path);
        }
    }.less);
    return mounts;
}

/// Whether the machine's system has a directory of its own at `place`, which the host's would
/// hide: its devices, its programs, its libraries, the run user's account. An argument that
/// names a file there (`/dev/null`, `/bin/sh`) names the machine's. A directory the host alone
/// has beside them (`/usr/lib/zig`) is the host's.
fn ofMachine(place: []const u8) bool {
    const whole = [_][]const u8{ "/bin", "/boot", "/dev", "/etc", "/lib", "/libexec", "/proc", "/sbin", "/sys" };
    for (whole) |each| if (std.mem.eql(u8, place, each)) return true;
    if (beneathOne(place, &whole)) return true;
    for ([_][]const u8{ "/", "/run", "/usr", "/usr/bin", "/usr/lib", "/usr/libexec", "/usr/local", "/usr/local/bin", "/usr/local/lib", "/usr/local/libexec", "/usr/local/sbin", "/usr/local/share", "/usr/sbin", "/usr/share", "/var" }) |each| {
        if (std.mem.eql(u8, place, each)) return true;
    }
    return false;
}

/// Whether `path` lies beneath one of `scratch`, and is none of them.
fn beneathOne(path: []const u8, scratch: []const []const u8) bool {
    for (scratch) |each| if (path.len > each.len and std.mem.startsWith(u8, path, each) and path[each.len] == '/') return true;
    return false;
}

/// What an argument may name a path by: itself, or a `--name=` option's value; null for an
/// option without one.
fn valueOf(arg: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, arg, "--")) return arg;
    const equals = std.mem.findScalar(u8, arg, '=') orelse return null;
    return arg[equals + 1 ..];
}

/// The directory to bind for the absolute path `value`: itself when it is a directory, the
/// one holding it when it is another file, and its nearest directory the host has when the
/// host has nothing at it yet, unless that is the root; null for none, as when the host
/// refuses this user.
fn placeOf(io: Io, value: []const u8) !?[]const u8 {
    var at = value;
    while (true) {
        const stat = Io.Dir.cwd().statFile(io, at, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                at = std.Io.Dir.path.dirname(at) orelse return null;
                continue;
            },
            // An argument naming nothing this user reaches on the host has no directory to bind.
            error.NotDir, error.AccessDenied, error.SymLinkLoop, error.NameTooLong, error.BadPathName => return null,
            else => |e| return e,
        };
        if (at.len < value.len) return if (std.mem.eql(u8, at, "/")) null else at;
        return if (stat.kind == .directory) value else std.Io.Dir.path.dirname(value) orelse "/";
    }
}

/// The host's input, framed for the machine's first process (vm/guest.zig): a
/// little-endian u32 length and the bytes, and an empty frame at its end. The pipe
/// to QEMU stays open after it: a port whose host end closes stalls the machine's
/// writes to it.
fn forwardInput(io: Io, to: Io.File) void {
    var chunk: [16 * 1024]u8 = @splat(0);
    var out_buffer: [16 * 1024 + 4]u8 = undefined;
    var output = to.writerStreaming(io, &out_buffer);
    while (true) {
        // The end of the host's input, or a read of it that failed: the program's input ends either
        // way. A cancel ends the forwarding itself, at once.
        const n = seam.chunk(io, &chunk) catch |err| switch (err) {
            error.Canceled => return,
            else => 0,
        };
        // The file's writer keeps the cause of a failed write; one it lacks is unexpected.
        frame(&output.interface, chunk[0..n]) catch switch (output.err orelse error.Unexpected) {
            // QEMU has ended, and its machine with it: no program is left to take the input. A
            // cancel ends the forwarding itself, at once.
            error.BrokenPipe, error.Canceled => return,
            else => |e| return std.log.err("preflight-vm: the host's input to the machine stopped: {t}", .{e}),
        };
        if (n == 0) return;
    }
}

/// One frame of the host's input: its length, little-endian, then its bytes.
fn frame(out: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    try out.writeInt(u32, @intCast(bytes.len), .little); // safe: at most the chunk's length
    try out.writeAll(bytes);
    try out.flush();
}

/// What the machine's first process wrote: `exited N` or `signal N`.
pub fn parseStatus(text: []const u8) ?Ending {
    return .parse(std.mem.trimEnd(u8, text, "\n"));
}

/// Ends this process by the signal that ended the program, so that the build sees
/// the crash as its own. Linux numbers signals alike on every architecture it runs
/// tests on; a host that numbers them otherwise ends with 128 + the number.
fn raiseOwn(io: Io, sig: u32) noreturn {
    const code: u8 = @truncate(128 +% sig); // safe: an exit code is a byte, as a shell takes 128 + a signal
    if (builtin.target.os.tag == .linux) switch (raising(sig)) {
        .by_code => {},
        .stopped => {
            var line: [128]u8 = undefined;
            const text = std.mem.print(&line, "preflight-vm: the program was stopped by SIGSTOP ({d}), which ends no process: exit {d}\n", .{ sig, code }) catch std.process.exit(code);
            Io.File.stderr().writeStreamingAll(io, text) catch std.process.exit(code);
        },
        .as_is, .with_default => |how| {
            const signal: std.posix.SIG = @fromBackingInt(@intCast(sig)); // safe: `raising` takes only 1 to 31 to these
            if (how == .with_default) {
                var default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
                std.posix.sigaction(signal, &default, null);
            }
            // A raise that fails ends the process as one whose signal is ignored does below.
            std.posix.raise(signal) catch std.process.exit(code);
        },
    };
    std.process.exit(code);
}

/// Linux's SIGKILL and SIGSTOP, alike on every architecture it runs tests on (x86_64,
/// aarch64, riscv64): named here, as the tests of this file run on Windows too, whose
/// `std.posix.SIG` has neither.
const linux_kill = 9;
const linux_stop = 19;

/// How a Linux host ends as a program the machine's Linux ended by `sig`.
const Raising = enum {
    /// Raised with its action the default.
    with_default,
    /// Raised as it is: KILL, whose action no process sets, and std's sigaction asserts it is
    /// not asked to.
    as_is,
    /// SIGSTOP: it ends no process, so 128 + it, named on standard error.
    stopped,
    /// No signal Linux numbers below 32: 128 + it.
    by_code,
};

fn raising(sig: u32) Raising {
    return switch (sig) {
        linux_kill => .as_is,
        linux_stop => .stopped,
        1...linux_kill - 1, linux_kill + 1...linux_stop - 1, linux_stop + 1...31 => .with_default,
        else => .by_code,
    };
}

test "a program the machine's kernel killed ends the run by KILL, raised with no action set; one it stopped by its exit code, its signal named" {
    try std.testing.expectEqual(Raising.as_is, raising(9));
    try std.testing.expectEqual(Raising.stopped, raising(19));
    try std.testing.expectEqual(Raising.with_default, raising(6));
    try std.testing.expectEqual(Raising.with_default, raising(11));
    try std.testing.expectEqual(Raising.by_code, raising(0));
    try std.testing.expectEqual(Raising.by_code, raising(32));
}

test "a guest never inherits a host path: its Zig's global cache is its own, a host path passes only where the machine binds it, and what is left out is named" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    // glint 7161abbd's riscv64 and FreeBSD guests: setup-zig's cache under the runner's temp.
    try environ.put("ZIG_GLOBAL_CACHE_DIR", "/home/runner/work/_temp/zig-global");
    try environ.put("ZIG_LOCAL_CACHE_DIR", "/home/runner/work/_temp/zig-local");
    try environ.put("ZIG_LIB_DIR", "/opt/zig/lib");
    try environ.put("RUNNER_TEMP", "/home/runner/work/_temp");
    try environ.put("LD_LIBRARY_PATH", "/home/runner/work/pkg/lib:/usr/local/lib");
    try environ.put("ESCAPE", "/home/runner/work/pkg/../_temp");
    try environ.put("GITHUB_WORKSPACE", "/home/runner/work/pkg");
    try environ.put("FIXTURES", "/home/runner/work/pkg/fixtures:/home/runner/work/pkg/.zig-cache/tmp");
    try environ.put("GITHUB_SERVER_URL", "https://github.com");
    try environ.put("CI", "true");
    try environ.put("RELATIVE", "zig-out/bin");
    try environ.put("PATH", "/usr/bin");
    try environ.put("TMPDIR", "/home/runner/work/_temp");
    try environ.put("ZIG_PROGRESS", "3");
    // The machine makes HOME at the host's path: it passes, and what lies under it.
    try environ.put("HOME", "/home/runner");
    try environ.put("XDG_CACHE_HOME", "/home/runner/.cache");
    try environ.put("XDG_CONFIG_DIRS", "/etc/xdg");
    // Under HOME, but the host's: the runner's temp, not a place in the machine's home.
    try environ.put("RUNNER_TOOL_CACHE", "/home/runner/work/_tool");
    const reach = [_][]const u8{ "/home/runner/work/pkg", "/home/runner/work/pkg/.zig-cache/tmp" };
    var dropped: std.ArrayList([]const u8) = .empty;
    const got = try guestEnviron(a, &environ, &reach, &dropped);
    const want = [_][]const u8{
        "GITHUB_WORKSPACE=/home/runner/work/pkg",
        "FIXTURES=/home/runner/work/pkg/fixtures:/home/runner/work/pkg/.zig-cache/tmp",
        "GITHUB_SERVER_URL=https://github.com",
        "CI=true",
        "RELATIVE=zig-out/bin",
        "HOME=/home/runner",
        "XDG_CACHE_HOME=/home/runner/.cache",
        "TMPDIR=/tmp",
        guest_global_cache,
    };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
    // What was left out is named, one line, never a value.
    try std.testing.expectEqualStrings("preflight-vm: left out of the machine's environment, naming host paths it does not reach: ZIG_LOCAL_CACHE_DIR, ZIG_LIB_DIR, RUNNER_TEMP, LD_LIBRARY_PATH, ESCAPE, XDG_CONFIG_DIRS, RUNNER_TOOL_CACHE\n", (try droppedLine(a, dropped.items)).?);
    try std.testing.expectEqual(@as(?[]u8, null), try droppedLine(a, &.{}));
    // A cache the host keeps inside a bound directory is still not the machine's.
    var bound_cache: std.process.Environ.Map = .init(a);
    try bound_cache.put("ZIG_GLOBAL_CACHE_DIR", "/home/runner/work/pkg/.cache");
    var none: std.ArrayList([]const u8) = .empty;
    try std.testing.expectEqualDeep(@as([]const [:0]const u8, &.{ "TMPDIR=/tmp", guest_global_cache }), try guestEnviron(a, &bound_cache, &reach, &none));
    try std.testing.expectEqual(@as(usize, 0), none.items.len);
    // A machine that binds the root reaches every absolute path.
    try std.testing.expect(reachable("/opt/zig/lib:/etc", &.{"/"}));
}

test "each kind of run a machine boots for, a program's and an install's, writes every file its first process reads" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const here = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "test", .data = "" });
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("CI", "true");
    const program = try Io.Dir.path.joinZ(a, &.{ here, "test" });
    const user: described.User = .{ .uid = 1001, .gid = 127 };
    var dropped: std.ArrayList([]const u8) = .empty;
    for ([_]described.Run{
        try programRun(io, a, &environ, here, &.{ program, "--seed=0x1" }, user, &dropped),
        try installRun(a, &.{ "git", "make" }, user),
    }, [_][]const u8{ "program", "install" }) |run_of, kind| {
        try tmp.dir.createDirPath(io, kind);
        var share = try tmp.dir.openDir(io, kind, .{});
        defer share.close(io);
        try writeRun(io, a, share, run_of);
        // As each machine's first process reads it.
        var files: std.EnumArray(described.File, []const u8) = .initUndefined();
        for (std.enums.values(described.File)) |file| files.set(file, try seam.file(io, share, @tagName(file), a, .description));
        const read = try described.parse(a, &files);
        try std.testing.expectEqualDeep(run_of, read);
        try std.testing.expectEqual(user, read.user);
        if (std.mem.eql(u8, kind, "install")) {
            try std.testing.expectEqualStrings("/sbin/apk", read.argv[0]);
            try std.testing.expectEqualStrings("make", read.argv[read.argv.len - 1]);
            // It needs nothing of the host's: its root is on the run's share.
            try std.testing.expectEqual(@as(usize, 0), read.mounts.len);
        } else {
            try std.testing.expectEqualStrings(program, read.argv[0]);
            try std.testing.expectEqualStrings("CI=true", read.environ[0]);
            try std.testing.expectEqualStrings(here, read.mounts[0].host.?);
        }
    }
}

test "a path is left out when it is one of those named or lies under one" {
    const leave = [_][]const u8{ "etc/apk", "lib/apk" };
    try std.testing.expect(leftOut("etc/apk", &leave));
    try std.testing.expect(leftOut("etc/apk/keys/a.pub", &leave));
    try std.testing.expect(!leftOut("etc/apk-tools", &leave));
    try std.testing.expect(!leftOut("etc", &leave));
    try std.testing.expect(!leftOut("usr/bin/git", &leave));
}

test "the first process's status reads back as an ending" {
    try std.testing.expectEqual(Ending{ .exited = 3 }, parseStatus("exited 3\n").?);
    try std.testing.expectEqual(Ending{ .signal = 6 }, parseStatus("signal 6\n").?);
    try std.testing.expectEqual(@as(?Ending, null), parseStatus("failed Mount9p\n"));
    try std.testing.expectEqual(@as(?Ending, null), parseStatus(""));
}

test "any status text reads as an ending or as none, never past its bytes" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) anyerror!void {
            var buffer: [64]u8 = undefined;
            const len = smith.slice(&buffer);
            const text = buffer[0..len];
            const ending = parseStatus(text) orelse return;
            try std.testing.expect(std.mem.startsWith(u8, text, "exited ") or std.mem.startsWith(u8, text, "signal "));
            _ = ending;
        }
    }.one, .{ .corpus = &.{ "exited 0\n", "signal 11\n", "exited 300\n", "failed Mount9p\n" } });
}

test "preflight-vm reads the build's commands: a run's program takes its own options as given" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ran = (try ensign.parse(Arguments, a, &.{ "run", "Image", "initrd.cpio", "./test", "--seed=0x1", "--listen=-" }, .{})).parsed.command;
    try std.testing.expectEqualStrings("initrd.cpio", ran.run.image);
    try std.testing.expectEqual(@as(usize, 3), ran.run.command.len);
    try std.testing.expectEqualStrings("--listen=-", ran.run.command[2]);
    const made = (try ensign.parse(Arguments, a, &.{ "freebsd-image", "kernel-set", "runtime", "init", "kernel", "root.iso" }, .{})).parsed.command;
    try std.testing.expectEqualStrings("root.iso", made.freebsd_image.root_out);
    try std.testing.expectEqual(@as(usize, 0), made.freebsd_image.trees.len);
    const holding = (try ensign.parse(Arguments, a, &.{ "freebsd-image", "kernel-set", "runtime", "init", "kernel", "root.iso", "held-git" }, .{})).parsed.command;
    try std.testing.expectEqual(@as(usize, 1), holding.freebsd_image.trees.len);
    try std.testing.expectEqualStrings("held-git", holding.freebsd_image.trees[0]);
    const given = (try ensign.parse(Arguments, a, &.{ "freebsd-image", "kernel-set", "runtime", "init", "kernel", "root.iso", "held-git", "lfs" }, .{})).parsed.command;
    try std.testing.expectEqual(@as(usize, 2), given.freebsd_image.trees.len);
    try std.testing.expectEqualStrings("lfs", given.freebsd_image.trees[1]);
    const installed = (try ensign.parse(Arguments, a, &.{ "install", "Image", "initrd", "rootfs", "out", "git", "make" }, .{})).parsed.command;
    try std.testing.expectEqual(@as(usize, 2), installed.install.packages.len);
    try std.testing.expectError(error.MissingProgram, runCommand(&.{}));
}
