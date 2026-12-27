const std = @import("std");
const jobs_given = @import("../jobs.zig");
pub const PrintedErrors = @import("../printed_errors.zig").PrintedErrors;
const aegis = @import("aegis");
const seam = @import("input.zig");
const conduit = @import("conduit");
const strand = @import("strand");
const Io = std.Io;
const gantry = @import("gantry");
const zon = @import("../zon.zig");
const configure = @import("../configure.zig");
const family = @import("../family.zig");

/// A configuration's JSON, as strand reads it: its numbers as the digits written, its objects'
/// members in the order written. Read through `get`, `string`, `number`, `integer` and `items`.
pub const Value = strand.json.Value;

/// An object's member: its key and its value.
pub const Member = std.meta.Child(@FieldType(Value, "object"));

/// The JSON `text` holds, read by strand's parser: bounded in depth, items and memory, a key
/// given twice refused. Its memory is `a`'s, an arena's: one parser, `parsedValue`'s, which the
/// fuzz target reaches through here.
pub fn parseValue(a: std.mem.Allocator, text: []const u8) !Value {
    return (try parsedValue(a, text)).value;
}

/// The JSON `text` holds, owning its memory and every string: `deinit` frees it.
pub fn parsedValue(gpa: std.mem.Allocator, text: []const u8) !strand.core.Parsed(Value) {
    return strand.json.parseOwned(Value, gpa, text, .{});
}

/// `value` written as JSON by strand's checked writer (a string that is no UTF-8 is refused),
/// into memory of `a`'s, which also holds what the writer needs past its own storage: a value of
/// any depth and with any number of members is written.
pub fn writeJson(a: std.mem.Allocator, value: anytype, options: strand.json.WriteOptions) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var with_storage = options;
    with_storage.gpa = options.gpa orelse a;
    try strand.json.write(&out.writer, value, with_storage);
    return out.written();
}

/// The object `v` with `key` holding `member`: in its place where `v` has the key, else after
/// its members. A value read is never changed in place: the configuration a check adds to (the
/// lint's test roots, the planner's SDK targets) is a new one.
pub fn with(a: std.mem.Allocator, v: Value, key: []const u8, member: Value) !Value {
    const members: []const Member = if (v == .object) v.object else &.{};
    for (members, 0..) |existing, i| if (std.mem.eql(u8, existing.key, key)) {
        const changed = try a.dupe(Member, members);
        changed[i].value = member;
        return .{ .object = changed };
    };
    return .{ .object = try std.mem.concat(a, Member, &.{ members, &.{.{ .key = key, .value = member }} }) };
}

/// The object `v` without `key`, its other members in their order; `v` itself where it has no
/// such key. As `with`, a new value, never `v` changed in place.
pub fn without(a: std.mem.Allocator, v: Value, key: []const u8) !Value {
    const members: []const Member = if (v == .object) v.object else return v;
    var kept: std.ArrayList(Member) = .empty;
    for (members) |member| if (!std.mem.eql(u8, member.key, key)) try kept.append(a, member);
    if (kept.items.len == members.len) return v;
    return .{ .object = kept.items };
}
/// What a context is lent is owned where it is opened (`owned.zig`).
pub const OwnedDir = @import("../owned.zig").OwnedDir;
pub const OwnedFile = @import("../owned.zig").OwnedFile;

/// A child process a check runs, and the name a timeout gives it: its step or target.
pub const Child = struct {
    name: []const u8,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    environ_map: ?*const std.process.Environ.Map = null,
    /// Its output whole once it ends, each stream's, as `bounded.Command.whole` writes it, where runs
    /// side by side would interleave their lines; the plain run (no bound) forwards it as it comes.
    whole: bool = false,
    /// How long its process tree may make no progress (use no CPU time) before the bound ends
    /// it, as a failure; null bounds it by the hosted job's deadline alone.
    limit: ?std.Io.Duration = null,
    /// Where the bound puts the last a child printed that ended of itself, the context's
    /// allocator's (`bounded.Said`); the plain run keeps none.
    said: ?*[]const u8 = null,
    /// Where the bound puts the errors such a child printed at their places (`bounded.Said`); the
    /// plain run keeps none.
    errors: ?*PrintedErrors = null,
};

/// A run's memory at its most, in bytes: its whole tree's, and any one process's of it.
pub const Peak = struct { tree: u64, single: u64 };

pub const Context = struct {
    a: std.mem.Allocator,
    io: std.Io,
    /// The package's directory, the caller's; the working directory when null.
    dir: ?aegis.own.Unowned(std.Io.Dir) = null,
    errors: usize = 0,
    summary_path: ?[]const u8 = null,
    /// The Zig that runs the configured commands: the one running the build, else the first on PATH.
    zig: []const u8 = "zig",
    /// The environment a child process gets; null passes this process's own.
    environ_map: ?*const std.process.Environ.Map = null,
    /// bay, when the package is developed with it (`developedWithBay`):
    /// its steps then run as `bay <step>`, and its whole configured build is `bay dev`'s.
    /// Null runs `zig build`.
    bay: ?[]const u8 = null,
    /// How many jobs a build the checks start runs at once (`outer.given`); null is Zig's own
    /// default.
    jobs: ?u32 = null,
    /// Where the reports go instead of stderr until the command knows its outcome:
    /// a passing check writes nothing, since Zig 0.17 shows any stderr of a passing
    /// build step under a "failed command:" line.
    held: ?*std.Io.Writer.Allocating = null,
    /// Findings a check reports without failing, and sites of a gating rule it could not decide: a
    /// run with any shows what it held.
    notes: usize = 0,
    /// Runs a child process that may run long under preflight's bound (`bounded.zig`): the
    /// hosted job's deadline ends it and its tree, named with its command and the last line it
    /// printed. The commands' (`main.zig`); null, in the checks' own tests, runs it plainly.
    bound: ?*const fn (c: Context, child: Child) anyerror!bool = null,
    /// Where the bound puts the most memory a child's tree held, and any one process of it
    /// (`bounded.zig`'s `measure`), for a phase that records it; null asks for none.
    peak: ?*?Peak = null,
    /// Where a run puts how it ended: its exit or signal, null where its bound ended it first.
    ended: ?*?conduit.Term = null,

    /// The command that runs the package's steps: under bay, `bay dev`, the
    /// development build that holds the package and the gate. Never bare `bay
    /// <step>`, where bay's own commands (`install`, `build`, ...) win over a step
    /// of the same name. Without bay, `zig build`.
    fn buildCommand(c: Context) [2][]const u8 {
        return if (c.bay) |bay| .{ bay, "dev" } else .{ c.zig, "build" };
    }

    /// The package's build given `words`, the steps and their options, held to `jobs`.
    pub fn buildOf(c: Context, words: []const []const u8) std.mem.Allocator.Error![]const []const u8 {
        return c.buildWith(c.jobs, words);
    }

    /// `buildOf` for a build given a share of the jobs, as the cross job's side by side are.
    pub fn buildWith(c: Context, jobs: ?u32, words: []const []const u8) std.mem.Allocator.Error![]const []const u8 {
        return jobs_given.held(c.a, try std.mem.concat(c.a, []const u8, &.{ &c.buildCommand(), words }), jobs);
    }

    /// How the project runs `step` of its build, for a message to name: `bay <step>` when it is
    /// developed with bay, else `zig build <step>`.
    pub fn stepCommand(c: Context, step: []const u8) []const u8 {
        return c.a.print("{s} {s}", .{ if (c.bay != null) "bay" else "zig build", step }) catch @panic("OOM");
    }

    /// bay, when the package here is developed with it (`developedWithBay`): `BAY`, which
    /// bay sets for what it runs; else the one beside this program, as the hosted
    /// toolchain puts it; else the bay on PATH. Null for any other package.
    pub fn bayFor(c: Context, environ: *const std.process.Environ.Map) ?[]const u8 {
        if (!c.developedWithBay()) return null;
        if (environ.get("BAY")) |bay| return bay;
        const self = std.process.executableDirPathAlloc(c.io, c.a) catch return "bay";
        const beside = std.Io.Dir.path.join(c.a, &.{ self, if (@import("builtin").target.os.tag == .windows) "bay.exe" else "bay" }) catch @panic("OOM");
        std.Io.Dir.cwd().access(c.io, beside, .{}) catch return "bay";
        return beside;
    }

    /// Whether the manifest here declares a list only bay reads (any of gantry's
    /// `manifests.zon_lists` but Zig's own `.dependencies`), empty or not. One that does not parse declares nothing: the command that needs it names its error.
    pub fn developedWithBay(c: Context) bool {
        const text = c.read("build.zig.zon") catch return false;
        var said: []const u8 = "";
        const manifest = zon.Manifest.init(c.a, text, &said) catch |err| switch (err) {
            error.OutOfMemory => @panic("OOM"),
            error.InvalidManifest => return false,
        };
        for (manifest.fields) |field| {
            for (gantry.manifests.zon_lists) |list| if (scopeOf(list) != .runtime and std.mem.eql(u8, list, field.name)) return true;
        }
        return false;
    }

    pub fn directory(c: Context) std.Io.Dir {
        return if (c.dir) |dir| dir.get() else .cwd();
    }

    /// Where a child process runs: `dir`, or this process's own directory.
    /// Runs `child` under the bound, or plainly where there is none; whether it exited 0.
    pub fn runChild(c: Context, child: Child) !bool {
        if (c.bound) |bound| return bound(c, child);
        var process = try conduit.Child.spawn(c.a, c.io, .{ .argv = child.argv, .cwd = try c.cwdPath(child.cwd), .environ = child.environ_map });
        defer process.deinit(c.io);
        const term = try process.wait(c.io);
        if (c.ended) |slot| slot.* = term;
        return conduit.succeeded(term);
    }

    /// Where a child runs as conduit takes it: a path, or null for this process's own directory.
    pub fn cwdPath(c: Context, cwd: std.process.Child.Cwd) !?[]const u8 {
        return switch (cwd) {
            .inherit => null,
            .path => |path| path,
            .dir => |dir| try dir.realPathFileAlloc(c.io, ".", c.a),
        };
    }

    pub fn childCwd(c: Context) std.process.Child.Cwd {
        return if (c.dir) |dir| .{ .dir = dir.get() } else .inherit;
    }

    /// Writes to stderr, as a command-line tool reports. A reader of stderr that has gone
    /// (a closed pipe) loses only the message; stderr failing otherwise ends the run, which
    /// can no longer say what it finds.
    pub fn report(c: Context, comptime fmt: []const u8, args: anytype) void {
        if (c.held) |held| {
            // An allocating writer fails only when its allocator does.
            held.writer.print(fmt, args) catch @panic("OOM");
            return;
        }
        c.progress(fmt, args);
    }

    /// Writes to stderr as `report` does, whether or not the context holds its reports: a
    /// phase's line, which a passing lint prints too, where the job's log keeps it.
    pub fn progress(c: Context, comptime fmt: []const u8, args: anytype) void {
        toStderr(c.io, fmt, args) catch |err| switch (err) {
            // No one is left to read the message.
            error.BrokenPipe => {},
            // The run is being canceled: the next cancelation point sees it again.
            error.Canceled => c.io.recancel(),
            else => std.debug.panic("preflight: stderr refused a report ({s})", .{@errorName(err)}),
        };
    }

    pub fn fail(c: *Context, comptime fmt: []const u8, args: anytype) void {
        c.report(fmt ++ "\n", args);
        c.errors += 1;
    }

    /// A directory of one run's own (`makeScratch`): its path, relative to the package, and the
    /// lock beside it that says the run lives, which the system gives back however it ends.
    pub const Scratch = struct { path: []const u8, lock: aegis.own.File };

    const scratch_parent = ".zig-cache/tmp";
    const lock_suffix = ".lock";

    /// A directory made in the package's cache under a name no other run has. Two runs in one
    /// package at once, whatever cache each builds in, so never take each other's files. Its
    /// maker removes it (`removeScratch`); one a run that was killed left, of the same `name`,
    /// goes here.
    pub fn makeScratch(c: Context, name: []const u8) !Scratch {
        const dir = c.directory();
        try dir.createDirPath(c.io, scratch_parent);
        try c.sweepScratch(name);
        var random: [8]u8 = undefined;
        c.io.random(&random);
        const path = try c.a.print("{s}/{s}-{x}", .{ scratch_parent, name, &random });
        var lock: aegis.own.File = .init(try dir.createFile(c.io, try c.a.print("{s}{s}", .{ path, lock_suffix }), .{ .truncate = false, .lock = .exclusive }));
        errdefer lock.deinit(c.io);
        try dir.createDirPath(c.io, path);
        return .{ .path = path, .lock = lock };
    }

    /// Removes what `makeScratch` made; what it cannot remove is named and left.
    pub fn removeScratch(c: Context, scratch: *Scratch) void {
        c.dropScratch(scratch) catch |err| c.report("preflight: {s} is left in the package ({t})\n", .{ scratch.path, err });
    }

    /// The directory first and its lock last, so that one half removed is still found.
    fn dropScratch(c: Context, scratch: *Scratch) !void {
        {
            defer scratch.lock.deinit(c.io);
            try c.directory().deleteTree(c.io, scratch.path);
        }
        c.directory().deleteFile(c.io, try c.a.print("{s}{s}", .{ scratch.path, lock_suffix })) catch |err| switch (err) {
            // Another run's sweep had it first.
            error.FileNotFound => {},
            else => return err,
        };
    }

    /// Removes the directories of `name` whose run has ended without removing its own: their lock
    /// is free.
    fn sweepScratch(c: Context, name: []const u8) !void {
        var parent = try c.directory().openDir(c.io, scratch_parent, .{ .iterate = true });
        defer parent.close(c.io);
        const prefix = try c.a.print("{s}-", .{name});
        var left: std.ArrayList([]const u8) = .empty;
        var listed = parent.iterate();
        while (try listed.next(c.io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, prefix) or !std.mem.endsWith(u8, entry.name, lock_suffix)) continue;
            try left.append(c.a, try c.a.dupe(u8, entry.name[0 .. entry.name.len - lock_suffix.len]));
        }
        for (left.items) |each| {
            const path = try c.a.print("{s}/{s}", .{ scratch_parent, each });
            const lock = c.directory().openFile(c.io, try c.a.print("{s}{s}", .{ path, lock_suffix }), .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
                // Its run lives, or has just removed it.
                error.WouldBlock, error.FileNotFound => continue,
                else => return err,
            };
            var ended: Scratch = .{ .path = path, .lock = .init(lock) };
            c.removeScratch(&ended);
        }
    }

    pub fn read(c: Context, path: []const u8) ![]const u8 {
        return seam.packageFile(c.io, c.directory(), path, c.a);
    }

    /// The configuration at `path`, or an empty one when the file does not exist:
    /// every option has a default, so a package needs no file to start.
    pub fn options(c: Context, path: []const u8) !Value {
        if (!try c.exists(path)) return .{ .object = &.{} };
        return c.json(path);
    }

    /// The JSON in the file at `path`; a file that holds none is named.
    pub fn json(c: Context, path: []const u8) !Value {
        return parseValue(c.a, try c.read(path)) catch |err| {
            if (err != error.OutOfMemory) c.report("{s}: not JSON ({s})\n", .{ path, @errorName(err) });
            return err;
        };
    }

    /// Whether `path` is there. Only its absence is false: a file that is
    /// there and cannot be reached is the error, never "no file", which
    /// would read an unreadable configuration as every default.
    pub fn exists(c: Context, path: []const u8) Io.Dir.AccessError!bool {
        c.directory().access(c.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        return true;
    }
};

/// The policy `config` names, the family's for one it misnames: the build and the lint
/// refuse that by name, and nothing they would have held passes meanwhile.
pub fn policy(config: Value) family.Policy {
    return family.of(get(config, family.key)) catch .family;
}

pub fn get(v: Value, key: []const u8) Value {
    if (v != .object) return .null_value;
    for (v.object) |member| if (std.mem.eql(u8, member.key, key)) return member.value;
    return .null_value;
}

/// The whole number `v` writes, or null for any other value, a fraction or an exponent among them.
pub fn integer(v: Value) ?i64 {
    return if (v == .number) std.fmt.parseInt(i64, v.number, 10) catch null else null;
}

/// A value of the wrong type where a configuration names one: refused,
/// never read as the default an absent one gets.
pub const TypeError = error{InvalidConfiguration};

/// The string `v`, or `fallback` when it is absent (`null`).
pub fn string(v: Value, fallback: []const u8) TypeError![]const u8 {
    return switch (v) {
        .string => |text| text,
        .null_value => fallback,
        else => error.InvalidConfiguration,
    };
}

/// The count `v`, or `fallback` when it is absent (`null`).
pub fn number(v: Value, fallback: usize) TypeError!usize {
    return switch (v) {
        .number => |digits| std.fmt.parseInt(usize, digits, 10) catch error.InvalidConfiguration,
        .null_value => fallback,
        else => error.InvalidConfiguration,
    };
}

/// The array `v`, or none when it is absent (`null`).
pub fn items(v: Value) TypeError![]const Value {
    return switch (v) {
        .array => |list| list,
        .null_value => &.{},
        else => error.InvalidConfiguration,
    };
}

/// The strings of an array; anything else in it is refused.
pub fn strings(a: std.mem.Allocator, v: Value) ![]const []const u8 {
    const listed = try items(v);
    const out = try a.alloc([]const u8, listed.len);
    for (listed, out) |item, *text| text.* = if (item == .string) item.string else return error.ExpectedStrings;
    return out;
}

/// A module of the configured build: where its root file is, and which module
/// each name its code imports leads to (an index into the same list).
pub const BuildModule = gantry.zig_build.Module;

/// What the packages of `list`, one of a manifest's (gantry's `manifests.zon_lists`), are to the
/// package that names them: what it is built from, what it is developed with, or the root's word
/// on which copy of a package is built.
pub fn scopeOf(list: []const u8) gantry.Dependency.Scope {
    const entry: gantry.Dependency = .{ .manifest = "build.zig.zon", .name = "", .group = list };
    return entry.scope();
}

/// Writes to stderr, flushed; a failed write is the error stderr gave.
fn toStderr(io: std.Io, comptime fmt: []const u8, args: anytype) std.Io.File.Writer.Error!void {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.File.stderr().writerStreaming(io, &buffer);
    writer.interface.print(fmt, args) catch return writer.err.?;
    writer.interface.flush() catch return writer.err.?;
}

/// A file's test blocks (`Source.testSpans`): top-level declarations, so none holds another.
pub const TestSpans = struct {
    spans: []const Span,

    pub const Span = struct {
        first: std.zig.Ast.TokenIndex,
        last: std.zig.Ast.TokenIndex,

        fn before(_: void, x: Span, y: Span) bool {
            return x.first < y.first;
        }
    };

    /// Whether a test block holds `token`.
    pub fn holds(t: TestSpans, token: std.zig.Ast.TokenIndex) bool {
        var low: usize = 0;
        var high = t.spans.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const span = t.spans[mid];
            if (token < span.first) {
                high = mid;
            } else if (token > span.last) {
                low = mid + 1;
            } else return true;
        }
        return false;
    }
};

pub const Source = struct {
    path: []const u8,
    text: [:0]const u8,
    tree: std.zig.Ast,

    pub fn parse(a: std.mem.Allocator, path: []const u8, text: []const u8) !Source {
        const z = try a.dupeSentinel(u8, text, 0);
        return .{ .path = path, .text = z, .tree = try std.zig.Ast.parse(a, z, .{ .mode = .zig }) };
    }

    /// The file's test blocks, each by its first and last token, in order: read once for a
    /// file, as a check that asks of each token whether a test holds it would otherwise read
    /// every node for each (21 s over relic's).
    pub fn testSpans(s: Source, a: std.mem.Allocator) !TestSpans {
        var spans: std.ArrayList(TestSpans.Span) = .empty;
        for (s.tree.nodes.items(.tag), 0..) |tag, i| {
            if (tag != .test_decl) continue;
            const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
            try spans.append(a, .{ .first = s.tree.firstToken(node), .last = s.tree.lastToken(node) });
        }
        std.mem.sort(TestSpans.Span, spans.items, {}, TestSpans.Span.before);
        return .{ .spans = spans.items };
    }

    pub fn hasTests(s: Source) bool {
        for (s.tree.nodes.items(.tag)) |tag| if (tag == .test_decl) return true;
        return false;
    }

    pub fn line(s: Source, token: std.zig.Ast.TokenIndex) usize {
        const offset = s.tree.tokens.items(.start)[token];
        return 1 + std.mem.count(u8, s.text[0..offset], "\n");
    }

    pub fn lineText(s: Source, token: std.zig.Ast.TokenIndex) []const u8 {
        const offset = s.tree.tokens.items(.start)[token];
        const begin = if (std.mem.findScalarLast(u8, s.text[0..offset], '\n')) |n| n + 1 else 0;
        const end = if (std.mem.findScalarPos(u8, s.text, offset, '\n')) |n| n else s.text.len;
        return s.text[begin..end];
    }
};

/// Every Zig file under each of `sources`, the package's source directories (`Policy.sources`), by path.
pub fn collect(c: Context, sources: []const []const u8) ![]Source {
    var out: std.ArrayList(Source) = .empty;
    for (sources) |root| try collectRoot(c, root, &out);
    std.mem.sort(Source, out.items, {}, struct {
        fn less(_: void, a: Source, b: Source) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less);
    return out.items;
}

/// The directories a repository keeps code in beside what it ships: linted, and followed
/// from the test roots under them, but never among its sources, which `.paths` must list.
pub const code_directories = [_][]const u8{ "examples", "ci", "conformance", "bench" };

/// Every Zig file under each of `code_directories` that is there, is not a package of its
/// own (a nested build with its own `build.zig.zon`) and is not one of `sources`.
pub fn collectCode(c: Context, sources: []const []const u8) ![]Source {
    var out: std.ArrayList(Source) = .empty;
    for (code_directories) |directory| {
        if (!try c.exists(directory)) continue;
        if (try c.exists(try std.Io.Dir.path.join(c.a, &.{ directory, "build.zig.zon" }))) continue;
        const listed = for (sources) |root| {
            if (root.len == 0 or samePath(root, directory)) break true;
        } else false;
        if (listed) continue;
        try collectRoot(c, directory, &out);
    }
    return out.items;
}

/// Every Zig file under `root`, `""` the package's directory, passing over the directories a
/// build makes.
pub fn collectRoot(c: Context, root: []const u8, out: *std.ArrayList(Source)) !void {
    var dir = try c.directory().openDir(c.io, if (root.len == 0) "." else root, .{ .iterate = true });
    defer dir.close(c.io);
    var walker = try dir.walkSelectively(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        if (entry.kind == .directory) {
            if (!configure.generated(entry.basename)) try walker.enter(c.io, entry);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const path = try std.Io.Dir.path.join(c.a, &.{ root, entry.path });
        const normalized = try c.a.dupe(u8, path);
        std.mem.replaceScalar(u8, normalized, '\\', '/');
        try out.append(c.a, try Source.parse(c.a, normalized, try c.read(path)));
    }
}

test "a configuration with more members than the writer holds itself is written whole" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const members = try a.alloc(Member, 300);
    for (members, 0..) |*member, i| member.* = .{ .key = try a.print("option_{d}", .{i}), .value = .{ .boolean = true } };
    const back = try parseValue(a, try writeJson(a, Value{ .object = members }, .{ .whitespace = .indent_2 }));
    try std.testing.expectEqualDeep(members, back.object);
}

test "a package's own path is inside it and in no fetched package, cache or output" {
    for ([_][]const u8{ "tests/tests.zig", "src/a.zig", "zig-pkgs/x.zig" }) |path| try std.testing.expect(ownPath(path));
    for ([_][]const u8{ "", "/abs/a.zig", "../a.zig", "zig-pkg/dep/a.zig", ".zig-cache/o/a.zig", "zig-out/a.zig" }) |path| try std.testing.expect(!ownPath(path));
}

test "parser ignores imports and braces in literals, finds named test blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try Source.parse(arena.allocator(), "fixture.zig", "const x = \"@import(\\\"fake.zig\\\") {\";\n\ntest \"named\" { _ = @ptrCast(x); }\n");
    try std.testing.expect(s.hasTests());
    const spans = try s.testSpans(arena.allocator());
    for (s.tree.tokens.items(.tag), 0..) |tag, i| {
        if (tag == .builtin) try std.testing.expect(spans.holds(@intCast(i)));
    }
    // `const x = ...` before the test, and the end of the file after it.
    try std.testing.expect(!spans.holds(0));
    try std.testing.expect(!spans.holds(@intCast(s.tree.tokens.len - 1)));
    try std.testing.expect(!try gantry.rules.matches("src/*.zig", "ci/a.zig"));
}

/// Two relative paths naming the same file, whichever separator each was written with:
/// the build graph gives Windows paths with `\`, the source walk may give `/`.
/// Whether `path`, from the package's directory, is a file of the package's own: inside it, and
/// in no fetched package, build cache or build output.
pub fn ownPath(path: []const u8) bool {
    if (path.len == 0 or std.Io.Dir.path.isAbsolute(path) or std.mem.startsWith(u8, path, "..")) return false;
    for ([_][]const u8{ "zig-pkg", ".zig-cache", "zig-out" }) |outside| {
        if (std.mem.startsWith(u8, path, outside) and (path.len == outside.len or isSeparator(path[outside.len]))) return false;
    }
    return true;
}

pub fn samePath(x: []const u8, y: []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (p != q and !(isSeparator(p) and isSeparator(q))) return false;
    return true;
}

fn isSeparator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

test "a test root matches its source whichever separator either path uses" {
    try std.testing.expect(samePath("src\\zero.zig", "src/zero.zig"));
    try std.testing.expect(samePath("src/zero.zig", "src/zero.zig"));
    try std.testing.expect(!samePath("src/zero.zig", "src/zeros.zig"));
    try std.testing.expect(!samePath("src/a.zig", "src_a.zig"));
}

test "a configuration value of the wrong type is refused; only an absent one takes the default" {
    var parsed = try parsedValue(std.testing.allocator,
        \\{"compile_step": 3, "name": "x", "count": -1, "list": "a", "none": null}
    );
    defer parsed.deinit();
    const config = parsed.value;
    // Before, `3` ran the default step, `check`.
    try std.testing.expectError(error.InvalidConfiguration, string(get(config, "compile_step"), "check"));
    try std.testing.expectEqualStrings("x", try string(get(config, "name"), ""));
    try std.testing.expectEqualStrings("check", try string(get(config, "absent"), "check"));
    try std.testing.expectEqualStrings("check", try string(get(config, "none"), "check"));
    try std.testing.expectError(error.InvalidConfiguration, number(get(config, "count"), 1));
    try std.testing.expectEqual(@as(usize, 1), try number(get(config, "absent"), 1));
    try std.testing.expectError(error.InvalidConfiguration, items(get(config, "list")));
    try std.testing.expectEqual(@as(usize, 0), (try items(get(config, "absent"))).len);
}

test "a manifest that does not parse declares no bay, and one that does declares it by a list only bay reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c: Context = .{ .a = arena.allocator(), .io = std.testing.io, .dir = .of(tmp.dir) };
    for ([_]struct { []const u8, bool }{
        .{ ".{ .name = ", false },
        .{ ".{ .name = .x, .dev_dependencies = .{}", false },
        .{ "", false },
        .{ ".{ .name = .x }\n", false },
        .{ ".{ .name = .x, .dependencies = .{} }\n", false },
        .{ ".{ .name = .x, .dev_dependencies = .{} }\n", true },
        .{ ".{ .name = .x, .tools = .{} }\n", true },
        .{ ".{ .name = .x, .overrides = .{} }\n", true },
    }) |case| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig.zon", .data = case[0] });
        try std.testing.expectEqual(case[1], c.developedWithBay());
    }
}

test "a configuration that is there and cannot be read is the error, not every default" {
    const shakedown = @import("shakedown");
    const fio = try shakedown.FaultIo.init(std.testing.allocator, std.testing.io, .{});
    defer fio.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "preflight.json", .data = "{\"compile_step\": \"build\"}" });
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const c: Context = .{ .a = arena.allocator(), .io = fio.io(), .dir = .of(tmp.dir) };
    try std.testing.expect(!try c.exists("absent.json"));
    try std.testing.expectEqual(@as(usize, 0), (try c.options("absent.json")).object.len);
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirAccess, .n = 1 } }, .fault = .{ .fail = error.AccessDenied } }});
    // Before, this was an empty configuration: every option at its default.
    try std.testing.expectError(error.AccessDenied, c.options("preflight.json"));
}

test "a run's own directory outlives another run's start, and one a killed run left goes at the next" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c: Context = .{ .a = arena.allocator(), .io = io, .dir = .of(tmp.dir) };
    var killed = try c.makeScratch("roots");
    var living = try c.makeScratch("roots");
    try tmp.dir.access(io, killed.path, .{});
    // As the system leaves a killed run's: its directory there, its lock given back.
    killed.lock.deinit(io);
    var other = try c.makeScratch("other");
    try tmp.dir.access(io, killed.path, .{});
    var next = try c.makeScratch("roots");
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, killed.path, .{}));
    try tmp.dir.access(io, living.path, .{});
    for ([_]*Context.Scratch{ &living, &other, &next }) |each| c.removeScratch(each);
    var parent = try tmp.dir.openDir(io, ".zig-cache/tmp", .{ .iterate = true });
    defer parent.close(io);
    var listed = parent.iterate();
    try std.testing.expectEqual(null, try listed.next(io));
}
