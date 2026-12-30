//! The FreeBSD test machine's host side, beside the riscv64 Linux one in host.zig:
//! FreeBSD's own kernel and userland, booted under QEMU with KVM.
//!
//! Both halves are FreeBSD's release files, pinned by hash in preflight's
//! manifest: the kernel distribution set (`kernel.txz`) and the notoolchain OCI
//! image, whose one layer is the base system without its compilers: what a program
//! needs (the run-time linker, libc, libthr, sh) and what a package's tests and the
//! programs they start run (the base utilities, iconv's tables in /usr/share/i18n).
//! Its hard links are read here (`addLayer`), not by Zig's fetch. The release's `base.txz` is not among them: Zig's
//! package fetch refuses its hard links (std.tar leaves them out), and the loader
//! ships only there, so the machine has none: QEMU starts the kernel at its PVH
//! entry (`-kernel`), with its environment on the command line. The kernel mounts
//! as its root an ISO 9660 image with Rock Ridge (iso9660.zig) made here from the
//! layer, the kernel's modules and the machine's first process (vm/freebsd/guest.zig),
//! since GENERIC builds in cd9660 but not tarfs, and nothing preloads a module
//! without a loader.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const Io = std.Io;
const iso9660 = @import("iso9660.zig");
const hold = @import("hold");
const conduit = @import("conduit");
const strand = @import("strand");
const gzip = @import("gzip.zig");
const seam = @import("input.zig");
const cpu = @import("cpu.zig");
const kindOf = @import("freebsd/tree.zig").kindOf;
const known = @import("freebsd/tree.zig").known;
const Machine = @import("qemu.zig").Machine;
const optionValue = @import("qemu.zig").optionValue;
const Ending = @import("ending.zig").Ending;

/// The machine's QEMU, found on PATH.
const qemu = "qemu-system-x86_64";
/// The machine's memory in GiB, on `cpus` cores: a base, and one for each test that runs at
/// once, whose scratch files are in it too (tmpfs). The host gives a page once it is written.
fn memoryOf(cpus: usize) usize {
    return 2 + cpus;
}
const max_cpus = 8;
/// How many seconds the machine has to start its program, run with `args`, before it is
/// stopped and named a failure. Zig's build waits 60 s for a test binary it serves
/// (`--listen=-`) to answer, then ends the run and shows none of the machine's console: there
/// the machine ends first, with time to report why. Any other program has three minutes.
pub fn bootSeconds(args: []const []const u8) u32 {
    for (args) |arg| if (std.mem.eql(u8, arg, "--listen=-")) return 50;
    return 180;
}

/// The kernel's environment: its root, the machine's first process, the serial
/// console, and a panic that ends the machine at once instead of waiting at the
/// debugger.
/// Without a loader there is no device.hints: the serial port is named here as the
/// console, as FreeBSD's FIRECRACKER kernel names it. The kernel splits
/// this at spaces and commas. A PVH boot drops the command line's flags (15.1's pv.c
/// keeps only what boot_env_to_howto reads), so the serial console is `boot_serial`,
/// not `-h`: without it the uart ranks below vt, which takes the console to no display.
pub const kernel_environment = "boot_serial=YES vfs.root.mountfrom=cd9660:/dev/vtbd0 vfs.mountroot.timeout=30 init_path=/preflight/init hw.uart.console=io:0x3f8 " ++
    "hint.uart.0.at=isa hint.uart.0.port=0x3F8 hint.uart.0.flags=0x10 hint.uart.0.irq=4 " ++
    "kern.panic_reboot_wait_time=0 debug.debugger_on_panic=0";

pub const ImagePaths = struct { kernel_set: []const u8, runtime: []const u8, init: []const u8, kernel: []const u8, root: []const u8, trees: []const []const u8 = &.{} };

const limit: u64 = 1024 * 1024 * 1024;

/// The boot files: the kernel as QEMU loads it, and the root image holding the
/// runtime layer's members as they are, the kernel and its modules under
/// /boot/kernel, the first process at /preflight/init, and each tree under /usr/local.
pub fn image(io: Io, gpa: std.mem.Allocator, paths: ImagePaths) !void {
    const cwd = Io.Dir.cwd();
    var kernel_set = try cwd.openDir(io, paths.kernel_set, .{});
    defer kernel_set.close(io);
    const kernel = try seam.file(io, kernel_set, "boot/kernel/kernel", gpa, .part);
    try cwd.writeFile(io, .{ .sub_path = paths.kernel, .data = kernel });

    var root: iso9660.Writer = try .init(gpa);
    defer root.deinit();
    var runtime = try cwd.openDir(io, paths.runtime, .{});
    defer runtime.close(io);
    for (try layers(io, gpa, runtime)) |layer| try addLayer(gpa, &root, layer);
    for (paths.trees) |path| {
        var tree = try cwd.openDir(io, path, .{ .iterate = true });
        defer tree.close(io);
        try addTree(io, gpa, &root, tree, "usr/local");
    }

    var modules = try kernel_set.openDir(io, "boot/kernel", .{ .iterate = true });
    defer modules.close(io);
    var files = modules.iterate();
    while (try files.next(io)) |file| {
        if (try kindOf(io, modules, file) != .file) continue;
        const data = try seam.file(io, modules, file.name, gpa, .part);
        try root.add(.{ .name = try gpa.print("boot/kernel/{s}", .{file.name}), .kind = .file, .mode = 0o555, .data = data });
    }
    try root.add(.{ .name = "preflight/init", .kind = .file, .mode = 0o555, .data = try seam.file(io, cwd, paths.init, gpa, .part) });
    // Where the first process makes the program's root, in the machine's memory, and
    // mounts the run's description and the host's file system, outside that root.
    for ([_][]const u8{ "preflight/root", "preflight/run", "preflight/host" }) |name| try root.add(.{ .name = name, .kind = .directory, .mode = 0o755 });

    const out = try cwd.createFile(io, paths.root, .{});
    defer out.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var file_writer = out.writer(io, &buffer);
    try root.finish(&file_writer.interface);
    try file_writer.interface.flush();
}

/// Every member of `tree` into the root image under `under`, root's: a directory 0755, a
/// file 0755 where it is executable and 0644 otherwise (the store keeps no other bits), a
/// link as its target.
fn addTree(io: Io, gpa: std.mem.Allocator, root: *iso9660.Writer, tree: Io.Dir, under: []const u8) !void {
    var walker = try tree.walkSelectively(gpa);
    defer walker.deinit();
    var link_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    while (try walker.next(io)) |listed| {
        const entry = try known(io, listed);
        const name = try gpa.print("{s}/{s}", .{ under, entry.path });
        switch (entry.kind) {
            .directory => {
                try root.add(.{ .name = name, .kind = .directory, .mode = 0o755 });
                try walker.enter(io, entry);
            },
            .sym_link => try root.add(.{ .name = name, .kind = .symlink, .mode = 0o777, .data = try gpa.dupe(u8, try seam.link(io, tree, entry.path, &link_buffer)) }),
            .file => {
                const stat = try tree.statFile(io, entry.path, .{});
                const executable = stat.permissions.toMode() & 0o111 != 0;
                try root.add(.{ .name = name, .kind = .file, .mode = if (executable) 0o755 else 0o644, .data = try seam.file(io, tree, entry.path, gpa, .part) });
            },
            else => return error.UnsupportedTreeMember,
        }
    }
}

test "a tree goes under the root image's /usr/local: its directories, programs, files and links" {
    // Windows keeps no executable bit, and the machines boot on Linux.
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.createDirPath(io, "libexec/git-core");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/git", .data = "program", .flags = .{ .permissions = .fromMode(0o755) } });
    try tmp.dir.writeFile(io, .{ .sub_path = "share.txt", .data = "text" });
    try tmp.dir.symLink(io, "../../bin/git", "libexec/git-core/git", .{});
    var root: iso9660.Writer = try .init(gpa);
    defer root.deinit();
    try addTree(io, gpa, &root, tmp.dir, "usr/local");
    const nodes = root.nodes.items;
    const git = nodes[root.paths.get("usr/local/bin/git").?];
    try std.testing.expectEqual(iso9660.Kind.file, git.kind);
    try std.testing.expectEqual(@as(u32, 0o755), git.mode);
    try std.testing.expectEqualStrings("program", git.data);
    try std.testing.expectEqual(@as(u32, 0o644), nodes[root.paths.get("usr/local/share.txt").?].mode);
    const link = nodes[root.paths.get("usr/local/libexec/git-core/git").?];
    try std.testing.expectEqual(iso9660.Kind.symlink, link.kind);
    try std.testing.expectEqualStrings("../../bin/git", link.data);
}

const Descriptor = struct { mediaType: []const u8 = "", digest: []const u8 };
const Index = struct { manifests: []const Descriptor };
const Manifest = struct { layers: []const Descriptor };

/// The image's layers, uncompressed, in order: the index's one manifest's.
fn layers(io: Io, gpa: std.mem.Allocator, image_dir: Io.Dir) ![]const []const u8 {
    const accept: strand.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const index = try strand.json.parseLeaky(Index, gpa, try seam.file(io, image_dir, "index.json", gpa, .record), accept);
    if (index.manifests.len != 1) return error.OciManifests;
    const manifest = try strand.json.parseLeaky(Manifest, gpa, try blob(io, gpa, image_dir, index.manifests[0].digest), accept);
    const out = try gpa.alloc([]const u8, manifest.layers.len);
    for (manifest.layers, out) |layer, *bytes| {
        const data = try blob(io, gpa, image_dir, layer.digest);
        bytes.* = if (std.mem.endsWith(u8, layer.mediaType, "+gzip")) try gzip.decompress(gpa, data, .limited(limit)) else if (std.mem.endsWith(u8, layer.mediaType, ".tar")) data else return error.OciLayerType;
    }
    return out;
}

/// The blob a descriptor names, checked against its digest.
fn blob(io: Io, gpa: std.mem.Allocator, image_dir: Io.Dir, digest: []const u8) ![]const u8 {
    const prefix = "sha256:";
    if (!std.mem.startsWith(u8, digest, prefix)) return error.OciDigest;
    const hex = digest[prefix.len..];
    if (hex.len != 64) return error.OciDigest;
    for (hex) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return error.OciDigest;
    const data = try seam.file(io, image_dir, try gpa.print("blobs/sha256/{s}", .{hex}), gpa, .image);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &sum, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), hex)) return error.OciDigestMismatch;
    return data;
}

/// A layer's members into the root image; a whiteout (a later layer removing
/// what an earlier one holds) is refused, as the notoolchain image has one layer.
/// hold's tar reader reads the layer's ustar, pax and GNU long names and its hard links, which
/// std.tar leaves out; a member the root image cannot hold (a device, a fifo) is refused. The
/// image keeps each file's bytes and each link's target as given: they are `gpa`'s.
fn addLayer(gpa: std.mem.Allocator, root: *iso9660.Writer, layer: []const u8) !void {
    var input: Io.Reader = .fixed(layer);
    var buffer: [4096]u8 = undefined;
    var r: hold.tar.Reader = .init(gpa, &input, &buffer, .{});
    defer r.deinit();
    while (try r.next()) |e| {
        const base = std.Io.Dir.path.basename(e.name);
        if (std.mem.startsWith(u8, base, ".wh.")) return error.OciWhiteout;
        switch (e.kind) {
            .hardlink => try root.link(e.name, e.link),
            .directory, .file, .symlink => try root.add(.{
                .name = e.name,
                .kind = switch (e.kind) {
                    .directory => .directory,
                    .file => .file,
                    else => .symlink,
                },
                // A tar header always carries them; a member without is no layer's.
                .mode = e.mode orelse return error.OciLayerMember,
                .uid = std.math.cast(u32, e.uid orelse return error.OciLayerMember) orelse return error.OciLayerMember,
                .gid = std.math.cast(u32, e.gid orelse return error.OciLayerMember) orelse return error.OciLayerMember,
                .data = switch (e.kind) {
                    .file => try r.contents().allocRemaining(gpa, .limited(limit)),
                    .symlink => try gpa.dupe(u8, e.link),
                    else => "",
                },
            }),
            .character_device, .block_device, .fifo, .other => return error.OciLayerMember,
        }
    }
}

/// Why the machine cannot run here, or null: it is x86_64 under KVM, which only an
/// x86_64 Linux host gives.
pub fn hostRefusal(io: Io) ?[]const u8 {
    if (builtin.target.os.tag != .linux or builtin.target.cpu.arch != .x86_64) return "the FreeBSD machine is x86_64 under KVM, which only an x86_64 Linux host runs; ci-vm=freebsd runs on the nightly tier's x86_64 Linux runner";
    const kvm = Io.Dir.cwd().openFile(io, "/dev/kvm", .{ .mode = .read_write }) catch return "/dev/kvm cannot be opened read-write: KVM is missing or not open to this user (`preflight machine freebsd` opens it on a hosted runner)";
    kvm.close(io);
    if (!cpu.invariantTsc()) return "the host's CPU shows no invariant TSC, which the machine's boot needs (`kvm_cpu`): FreeBSD's early DELAY would take Xen's and fault";
    return null;
}

/// KVM's processor, with its TSC invariant. A PVH boot sets FreeBSD's early DELAY to
/// Xen's, which reads Xen's shared page and faults on any other hypervisor (15.1's
/// `xen_delay`); the console's first DELAY would fault, and its trap after it. DELAY
/// takes the TSC instead when it is invariant and its frequency is known, which QEMU
/// then reports under KVM at hypervisor leaf 0x40000010.
const kvm_cpu = "host,+invtsc";

/// How the machine's run ended, each with its name.
pub const Outcome = union(enum) {
    /// The program's ending.
    ending: Ending,
    /// The first process failed before the program ended: its error.
    failed: []const u8,
    /// A kernel panic, its line from the console.
    panic: []const u8,
    /// The first process did not start the program by the deadline: the machine was stopped.
    deadline,
    /// QEMU ended with no ending and no panic printed.
    ended,
};

/// Runs the program described in `run_path` (host.zig's `describe`) on the machine
/// and returns its ending, or names why there is none, with the console's last
/// lines, and fails. The program has `boot_seconds` to start. `forward` carries the host's input to the `io` port; it starts
/// once the first process says its ports are open.
pub fn run(io: Io, gpa: std.mem.Allocator, kernel: []const u8, root: []const u8, run_path: []const u8, boot_seconds: u32, forward: *const fn (Io, Io.File) void) !Ending {
    const cwd = Io.Dir.cwd();
    const cpus = @min(std.Thread.getCpuCount() catch 1, max_cpus);
    const memory = try gpa.print("{d}G", .{memoryOf(cpus)});
    const console_path = try gpa.print("{s}/console", .{run_path});
    const status_path = try gpa.print("{s}/status", .{run_path});
    const argv = [_][]const u8{
        qemu,                                     "-machine",                                  "pc,accel=kvm",                             "-cpu",                                                                                          kvm_cpu,
        "-smp",                                   try gpa.print("{d}", .{cpus}),               "-m",                                       memory,                                                                                          "-nodefaults",
        "-display",                               "none",                                      "-no-reboot",                               "-kernel",                                                                                       kernel,
        "-append",                                kernel_environment,                          "-drive",                                   try gpa.print("file={s},format=raw,if=none,id=root,readonly=on", .{try optionValue(gpa, root)}), "-device",
        "virtio-blk-pci,drive=root",              "-serial",                                   try gpa.print("file:{s}", .{console_path}), "-device",                                                                                       "virtio-serial-pci",
        "-chardev",                               "stdio,id=io,signal=off",                    "-device",                                  "virtserialport,chardev=io,name=io",
        // Appended, so that a log the host's stderr is redirected to is not truncated.
                                                                    "-chardev",
        "file,id=err,path=/dev/stderr,append=on", "-device",                                   "virtserialport,chardev=err,name=err",      "-chardev",                                                                                      try gpa.print("file,id=status,path={s}", .{try optionValue(gpa, status_path)}),
        "-device",                                "virtserialport,chardev=status,name=status", "-fsdev",                                   try gpa.print("local,id=run,path={s},security_model=none", .{try optionValue(gpa, run_path)}),   "-device",
        "virtio-9p-pci,fsdev=run,mount_tag=run",  "-fsdev",                                    "local,id=host,path=/,security_model=none", "-device",                                                                                       "virtio-9p-pci,fsdev=host,mount_tag=host",
    };
    const machine = try Machine.start(io, gpa, &argv);
    defer machine.end(io);
    // The input pipe is the feed's to the end of this program, as a port whose host end
    // closes stalls the machine's writes to it.
    var owned_input = machine.child.takeStdin() orelse return error.MachineInput;
    var input: Io.File = undefined;
    owned_input.take(&input);
    var deadline: Deadline = .{ .child = &machine.child, .status_path = status_path, .limit = .fromRaw(boot_seconds) };
    var threads: Deadline.Threads = .{ .deadline = &deadline };
    // Whatever way out of here: the threads read `deadline`, and stop the machine by its child.
    defer _ = threads.join();
    threads.watch = try std.Thread.spawn(.{}, Deadline.watch, .{ &deadline, io });
    // The input waits for the first process's ports; the pipe stays open after it, as
    // a port whose host end closes stalls the machine's writes to it.
    threads.feed = try std.Thread.spawn(.{}, Deadline.feed, .{ &deadline, io, input, forward });
    const term = try machine.child.wait(io);
    const fired = threads.join();

    const status = seam.file(io, cwd, status_path, gpa, .text) catch "";
    const console = seam.file(io, cwd, console_path, gpa, .console) catch "";
    const stderr = Io.File.stderr();
    switch (classify(status, console, fired)) {
        .ending => |ending| return ending,
        .failed => |err| try stderr.writeStreamingAll(io, try gpa.print("preflight-vm: the FreeBSD machine's first process failed: {s}\n", .{err})),
        .panic => |line| try stderr.writeStreamingAll(io, try gpa.print("preflight-vm: the FreeBSD kernel panicked: {s}\n", .{line})),
        .deadline => try stderr.writeStreamingAll(io, try gpa.print("preflight-vm: the FreeBSD machine did not start its program within {d} s and was stopped\n", .{boot_seconds})),
        .ended => try stderr.writeStreamingAll(io, try gpa.print("preflight-vm: the FreeBSD machine ended ({any}) without its program's ending or a panic\n", .{term})),
    }
    try stderr.writeStreamingAll(io, try gpa.print("preflight-vm: its console ({s}), last 16 KiB:\n", .{console_path}));
    try stderr.writeStreamingAll(io, console[console.len -| 16384..]);
    return error.MachineFailed;
}

/// The outcome the status port's lines (`started`, then the ending), the console
/// and the deadline say.
pub fn classify(status: []const u8, console: []const u8, deadline_fired: bool) Outcome {
    var lines = std.mem.tokenizeAny(u8, whole(status), "\r\n");
    while (lines.next()) |line| {
        // A number that does not parse, or is past its range, is no ending.
        if (Ending.parse(line)) |ending| switch (ending) {
            .exited => return .{ .ending = ending },
            .signal => |sig| if (sig >= 1 and sig <= max_signal) return .{ .ending = ending },
        };
        if (std.mem.startsWith(u8, line, "failed ")) return .{ .failed = line["failed ".len..] };
    }
    if (std.mem.find(u8, console, "panic: ")) |at| {
        const end = std.mem.findScalarPos(u8, console, at, '\n') orelse console.len;
        return .{ .panic = std.mem.trimEnd(u8, console[at..end], "\r") };
    }
    if (deadline_fired) return .deadline;
    return .ended;
}

/// Whether the status port says the program has started: its ports are open.
pub fn started(status: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, whole(status), "\r\n");
    while (lines.next()) |line| if (std.mem.eql(u8, line, "started")) return true;
    return false;
}

/// The status port's whole lines: a line still being written says nothing yet.
fn whole(status: []const u8) []const u8 {
    const end = std.mem.findScalarLast(u8, status, '\n') orelse return "";
    return status[0 .. end + 1];
}

/// FreeBSD's largest signal, SIGRTMAX (sys/signal.h): a process ends by none above it,
/// and 128 plus it is still an exit code.
pub const max_signal = 126;

/// FreeBSD's number for a signal as Linux numbers it, for the host to end by, or
/// null for one Linux has not (SIGEMT, SIGINFO, SIGTHR, SIGLIBRT and the real-time
/// ones). sys/signal.h and Linux's asm-generic/signal.h.
pub fn linuxSignal(freebsd_signal: u32) ?u32 {
    const table = [_]u8{
        0, 1, 2, 3, 4, 5, 6, 0, // HUP INT QUIT ILL TRAP ABRT EMT
        8, 9, 7, 11, 31, 13, 14, 15, // FPE KILL BUS SEGV SYS PIPE ALRM TERM
        23, 19, 20, 18, 17, 21, 22, 29, // URG STOP TSTP CONT CHLD TTIN TTOU IO
        24, 25, 26, 27, 28, 0, 10, 12, // XCPU XFSZ VTALRM PROF WINCH INFO USR1 USR2
    };
    if (freebsd_signal >= table.len or table[freebsd_signal] == 0) return null;
    return table[freebsd_signal];
}

/// Stops QEMU, the one process this program started, when the first process has
/// not started the program by the deadline, and lets the host's input through once
/// it has. Once started, the program is the test runner's watchdog's to bound.
const Deadline = struct {
    child: *conduit.Child,
    status_path: []const u8,
    /// How long the machine has to start its program (`bootSeconds`).
    limit: aegis.units.Duration(.second, u32),
    state: aegis.Atomic(State) = .init(.booting),

    const State = enum(u8) {
        booting,
        started,
        /// The input's thread forwards it, and reads this state no more.
        forwarding,
        done,
        fired,
    };

    /// The threads of a run that read its deadline.
    const Threads = struct {
        deadline: *Deadline,
        watch: ?std.Thread = null,
        feed: ?std.Thread = null,
        fired: bool = false,

        /// Marks the run over and waits for each thread that may still read the deadline;
        /// whether the deadline had stopped the machine. The input's thread, once it forwards,
        /// reads the host's input to its end, which may never come: it is left to the end of
        /// this program. Nothing to wait for the second time.
        fn join(threads: *Threads) bool {
            const last = threads.deadline.state.swap(.done, .acq_rel);
            if (last == .fired) threads.fired = true;
            if (threads.watch) |thread| thread.join();
            threads.watch = null;
            if (threads.feed) |thread| if (last == .forwarding) thread.detach() else thread.join();
            threads.feed = null;
            return threads.fired;
        }
    };

    /// How often the watch reads the status: each a tenth of a second.
    const watch_step: aegis.units.Duration(.millisecond, u32) = .literal("100ms");
    /// How often the input looks whether the program has started.
    const feed_step: aegis.units.Duration(.millisecond, u32) = .literal("20ms");

    /// A canceled wait ends the watch, as the machine's end does, and passes to the thread,
    /// which names it.
    fn watch(d: *Deadline, io: Io) Io.Cancelable!void {
        const expires: Io.Clock.Timestamp = .fromNow(io, .{ .raw = d.limit.toIoDuration(), .clock = .awake });
        while (Io.Clock.Timestamp.compare(.now(io, .awake), .lt, expires)) {
            if (d.state.load(.acquire) == .done) return;
            var buffer: [256]u8 = undefined;
            // A status not yet written reads as none.
            const status = seam.head(io, Io.Dir.cwd(), d.status_path, &buffer) catch "";
            if (started(status)) {
                _ = d.state.cmpxchgStrong(.booting, .started, .acq_rel, .acquire); // safe: a run already done keeps its state
                return;
            }
            try io.sleep(watch_step.toIoDuration(), .awake);
        }
        if (d.state.cmpxchgStrong(.booting, .fired, .acq_rel, .acquire) != null) return;
        // conduit holds QEMU's identity through the signal: one that ended meanwhile is not
        // signalled, and its wait reports how it ended.
        d.child.kill(io, .kill) catch |err| {
            // A machine past its deadline that cannot be stopped leaves the run waiting on it
            // without end: this program ends instead, naming why.
            std.process.fatal("the FreeBSD machine did not start its program within {d} s and could not be stopped: {t}", .{ d.limit.raw(), err });
        };
    }

    /// The host's input to the machine once its program has started; none to a
    /// machine that ends or is stopped first. A canceled wait ends it, and passes to the
    /// thread, which names it.
    fn feed(d: *Deadline, io: Io, to: Io.File, forward: *const fn (Io, Io.File) void) Io.Cancelable!void {
        while (true) switch (d.state.load(.acquire)) {
            .booting => try io.sleep(feed_step.toIoDuration(), .awake),
            // Taken before the forwarding, for `Threads.join` to tell the two apart: a run
            // over meanwhile forwards nothing.
            .started => if (d.state.cmpxchgStrong(.started, .forwarding, .acq_rel, .acquire) == null) return forward(io, to),
            .forwarding, .done, .fired => return,
        };
    }
};

test "a run's end waits for each thread that reads its deadline, and for no input once it is forwarded" {
    const io = std.testing.io;
    const Input = struct {
        var forwarded: std.Io.Event = .unset;
        var let_go: std.Io.Event = .unset;
        fn none(_: Io, _: Io.File) void {
            @panic("input forwarded to a machine that never started its program");
        }
        fn held(on: Io, _: Io.File) void {
            forwarded.set(on);
            let_go.waitUncancelable(on);
        }
    };
    // Ended while it boots: the input's thread has returned once the run is over.
    for ([_]Deadline.State{ .booting, .fired }) |state| {
        var deadline: Deadline = .{ .child = undefined, .status_path = "", .limit = .fromRaw(0), .state = .init(state) };
        var threads: Deadline.Threads = .{ .deadline = &deadline };
        threads.feed = try std.Thread.spawn(.{}, Deadline.feed, .{ &deadline, io, Io.File.stdin(), Input.none });
        try std.testing.expectEqual(state == .fired, threads.join());
        try std.testing.expect(threads.feed == null);
        // Joined again, as a way out of the run does, it says the same.
        try std.testing.expectEqual(state == .fired, threads.join());
    }
    // Forwarding: the run ends with the input still open, and its thread reads the state no more.
    var deadline: Deadline = .{ .child = undefined, .status_path = "", .limit = .fromRaw(0), .state = .init(.started) };
    var threads: Deadline.Threads = .{ .deadline = &deadline };
    threads.feed = try std.Thread.spawn(.{}, Deadline.feed, .{ &deadline, io, Io.File.stdin(), Input.held });
    Input.forwarded.waitUncancelable(io);
    try std.testing.expectEqual(Deadline.State.forwarding, deadline.state.load(.acquire));
    try std.testing.expect(!threads.join());
    Input.let_go.set(io);
}

test "a layer's members go into the root image as written: a hard link shares its file, a name past ustar's field and a symlink as given, a device refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const part: [60]u8 = @splat('x');
    // Past ustar's 100-byte name field: a pax record carries it.
    const long = "usr/share/" ++ part ++ "/" ++ part;
    var out: std.Io.Writer.Allocating = .init(a);
    var tar: hold.tar.Writer = .init(&out.writer, &.{}, .{});
    try tar.add(.{ .entry = .{ .kind = .directory, .name = "bin/", .mode = 0o755, .uid = 0, .gid = 0 } }, "");
    try tar.add(.{ .entry = .{ .name = "bin/test", .mode = 0o555, .uid = 0, .gid = 0 } }, "#!/bin/sh\n");
    // FreeBSD's `/bin/[` is `/bin/test`: what std.tar leaves out.
    try tar.add(.{ .entry = .{ .kind = .hardlink, .name = "bin/[", .link = "bin/test", .mode = 0o555, .uid = 0, .gid = 0 } }, "");
    try tar.add(.{ .entry = .{ .kind = .symlink, .name = long, .link = "../../bin/test", .mode = 0o777, .uid = 0, .gid = 0 } }, "");
    try tar.finish();
    var root: iso9660.Writer = try .init(a);
    defer root.deinit();
    try addLayer(a, &root, out.written());
    const file = root.nodes.items[root.paths.get("bin/test").?];
    const linked = root.nodes.items[root.paths.get("bin/[").?];
    try std.testing.expectEqualStrings("#!/bin/sh\n", linked.data);
    try std.testing.expectEqual(file.extent_of, linked.extent_of);
    try std.testing.expectEqual(@as(u32, 0o555), file.mode);
    try std.testing.expectEqualStrings("../../bin/test", root.nodes.items[root.paths.get(long).?].data);
    // A device is no member of a root image.
    var devices: std.Io.Writer.Allocating = .init(a);
    var with_device: hold.tar.Writer = .init(&devices.writer, &.{}, .{});
    try with_device.add(.{ .entry = .{ .kind = .character_device, .name = "dev/null", .mode = 0o666, .uid = 0, .gid = 0 } }, "");
    try with_device.finish();
    try std.testing.expectError(error.OciLayerMember, addLayer(a, &root, devices.written()));
}

test "a machine whose program Zig's build waits a minute for is stopped before that; another has three" {
    const build_waits_seconds = 60;
    try std.testing.expect(bootSeconds(&.{ "--cache-dir=.zig-cache", "--seed=0x1", "--listen=-" }) < build_waits_seconds);
    try std.testing.expectEqual(180, bootSeconds(&.{ "change", "--listen" }));
    try std.testing.expectEqual(180, bootSeconds(&.{}));
}

test "a run's ending is named from its status, a failure, a panic on the console, or the deadline" {
    try std.testing.expectEqual(Outcome{ .ending = .{ .exited = 0 } }, classify("started\nexited 0\n", "", false));
    try std.testing.expectEqual(Outcome{ .ending = .{ .exited = 3 } }, classify("started\r\nexited 3\r\n", "", false));
    try std.testing.expectEqual(Outcome{ .ending = .{ .signal = 11 } }, classify("started\nsignal 11\n", "", false));
    // An ending wins over what the console says, the deadline included.
    try std.testing.expectEqual(Outcome{ .ending = .{ .exited = 1 } }, classify("started\nexited 1\n", "panic: later\n", true));
    try std.testing.expectEqualStrings("Mount", classify("failed Mount\n", "", false).failed);
    const console = "Mounting from cd9660:/dev/vtbd0 failed with error 19.\r\npanic: mountroot: unable to mount root\r\ncpuid = 0\r\n";
    try std.testing.expectEqualStrings("panic: mountroot: unable to mount root", classify("", console, true).panic);
    // Started, then the kernel panicked under the program.
    try std.testing.expectEqualStrings("panic: page fault", classify("started\n", "panic: page fault\n", false).panic);
    try std.testing.expectEqual(Outcome.deadline, classify("", "mountroot> ", true));
    try std.testing.expectEqual(Outcome.ended, classify("started\n", "Copyright (c) 1992-2026 The FreeBSD Project.\n", false));
    // A signal no process ends by is no ending.
    try std.testing.expectEqual(Outcome.ended, classify("started\nsignal 127\n", "", false));
    try std.testing.expectEqual(Outcome.ended, classify("started\nsignal 0\n", "", false));
    try std.testing.expectEqual(Outcome{ .ending = .{ .signal = max_signal } }, classify("started\nsignal 126\n", "", false));
    // A status cut short names no ending.
    try std.testing.expectEqual(Outcome.ended, classify("started\nexited 30", "", false));
    try std.testing.expectEqual(Outcome.ended, classify("started\nexite", "", false));
}

test "input waits for the started line, which a partial write does not say" {
    try std.testing.expect(!started(""));
    try std.testing.expect(!started("star"));
    try std.testing.expect(started("started\n"));
    try std.testing.expect(started("started\nexited 0\n"));
    try std.testing.expect(!started("failed Mount\n"));
}

test "a FreeBSD signal ends the host by Linux's number for it, or by none" {
    try std.testing.expectEqual(@as(?u32, 11), linuxSignal(11)); // SEGV
    try std.testing.expectEqual(@as(?u32, 7), linuxSignal(10)); // BUS
    try std.testing.expectEqual(@as(?u32, 10), linuxSignal(30)); // USR1
    try std.testing.expectEqual(@as(?u32, 17), linuxSignal(20)); // CHLD
    try std.testing.expectEqual(@as(?u32, 31), linuxSignal(12)); // SYS
    try std.testing.expectEqual(@as(?u32, null), linuxSignal(7)); // EMT
    try std.testing.expectEqual(@as(?u32, null), linuxSignal(29)); // INFO
    try std.testing.expectEqual(@as(?u32, null), linuxSignal(32)); // THR
    try std.testing.expectEqual(@as(?u32, null), linuxSignal(0));
}

test "the machine is refused by name on a host other than x86_64 Linux" {
    if (builtin.target.os.tag == .linux and builtin.target.cpu.arch == .x86_64) return error.SkipZigTest;
    try std.testing.expect(std.mem.find(u8, hostRefusal(std.testing.io).?, "Linux host") != null);
}
