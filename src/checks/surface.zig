//! A package's public surface: one line for each declaration a consumer reaches through the
//! modules the package exports, read with glint's project model (its declarations, their
//! visibility and scopes), so a release can tell whether it removed or changed one.
//!
//! A line names the declaration by its path from the module (`conduit.Child.spawn`) and holds
//! what a consumer's code depends on: a function's parameter and return types, a field's type,
//! the fields a struct literal must name, the expression a public constant aliases, a
//! constant's value and a tag's number (`enum(u8)`), the place of an extern or packed struct's
//! field, and an exhaustive enum's tags and a tagged union's fields as one set,
//! which every exhaustive switch names. A type is written as what it names: a container by the
//! public path it is listed under, one with none by its name, its members listed under
//! `private.<name>` where a caller meets it (`Walk.Met`), an alias by what it comes to, a
//! function's parameter by its place (`#1`, `Walk.parameter`), an error set by what it holds,
//! however it is written (`Walk.setText`). A type a call makes (`pub const Words =
//! Segments(Rules)`) is listed as the container the function returns, its parameters standing for
//! what the call gives them (`Walk.instance`), so a declaration moved into a function that several
//! types share is no change. A call of a function that is not public, and a member of what it makes
//! (`Decode(T).Made`), is written as the type it comes to (`Walk.followed`). Whitespace, comments and parameter names are not part of it. Added
//! lines are additions; a line gone is a removed or changed declaration, a breaking change, but for a constant's value (which `added` lists)
//! and a struct that requires fewer fields than it did.
//!
//! A facade is read through: an import of a module of the package's own (`pub const archive =
//! core.archive` with `core = @import("relic_core")`, or `@import("relic_core").archive`) leads
//! where the configured build binds the name in a module that compiles the file, as glint's
//! lint reads it (`assembly.ModuleMap`), so the declaration is listed with its shape.
//!
//! What the lines cannot see: the type of a function that returns one of several or computes it (one
//! that is not public is then named by its call), an inferred error
//! set (`!T`), which only the compiler's analysis knows, the members of what another
//! package's module declares (`@import("std")` is a line, not std's surface), and those of a
//! private type that only a public type's field names: a compressor's state is one, which no
//! caller writes, and the source does not say which field is an option's.
const std = @import("std");
const glint = @import("glint");
const assembly = @import("glint/assembly.zig");
const Ast = std.zig.Ast;

/// A module the package exports: its name and root file, relative to the package's root.
pub const Module = struct {
    name: []const u8,
    root: []const u8,
    /// Where the configured build has this module's root, when that is another file: a release read
    /// from its own files has the module rooted where it was, and its imports bound as they are now.
    built: ?[]const u8 = null,
};

/// Files read for one surface at most, and how deep an alias is followed.
const max_files = 4096;
const max_depth = 32;

/// The surface's lines, sorted and without repeats. `reader.read(a, path)` gives a file of the
/// package by its path from the package's root, or null when it is not there. `builds.get()`
/// gives the configured build's modules, whose bindings lead an import of a module of the
/// package's own to its root; it is asked on the first import of a module, so a surface that
/// imports none never configures the build. `io` is asked for a cancel before each file glint
/// builds.
pub fn list(a: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, modules: []const Module, reader: anytype, builds: anytype) ![]const []const u8 {
    var surface: Reading = try .init(a, gpa, io, modules, reader, builds);
    defer surface.deinit();
    return surface.lines();
}

/// A file that does not parse in this Zig's language, nor after the forms it dropped are rewritten:
/// what it declares is unknown.
pub const Unread = struct {
    path: []const u8,
    line: usize,
    what: []const u8,

    /// The files of `unread`, each `path:line (what)`.
    pub fn listed(a: std.mem.Allocator, unread: []const Unread) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (unread, 0..) |file, n| try out.print(a, "{s}{s}:{d} ({s})", .{ if (n == 0) "" else ", ", file.path, file.line, file.what });
        return out.items;
    }
};

/// A file's text as this Zig parses it: the forms it took out of the language (`a ** n`), in which
/// a release may be written, rewritten as `bay fix` writes them (`glint.Dropped`).
const Parsed = struct {
    text: []const u8,
    tree: Ast,

    fn init(a: std.mem.Allocator, text: []const u8) !Parsed {
        const source = try a.dupeSentinel(u8, text, 0);
        var tree = try Ast.parse(a, source, .{});
        if (tree.errors.len == 0) return .{ .text = text, .tree = tree };
        const repaired = try glint.Dropped.repair(a, source);
        if (repaired.rewritten == 0) return .{ .text = text, .tree = tree };
        tree.deinit(a);
        return .{ .text = repaired.text, .tree = try Ast.parse(a, repaired.text, .{}) };
    }
};

/// Where `text`, the file at `path`, does not parse even so, its line the file's own; null when it
/// does.
pub fn unreadIn(a: std.mem.Allocator, path: []const u8, text: []const u8) !?Unread {
    const parsed: Parsed = try .init(a, text);
    const tree = parsed.tree;
    if (tree.errors.len == 0) return null;
    const first = tree.errors[0]; // safe: there is one
    var what: std.Io.Writer.Allocating = .init(a);
    tree.renderError(first, &what.writer) catch return error.OutOfMemory;
    // Back over the rewrites before it, to where the file has it.
    const offset: usize = tree.tokenStart(first.token) + tree.errorOffset(first);
    var taken: usize = 0;
    var put: usize = 0;
    const at = for ((try glint.Dropped.sites(a, try a.dupeSentinel(u8, text, 0))).edits) |change| {
        const start = change.start + put - taken;
        if (offset < start) break offset + taken - put;
        if (offset < start + change.text.len) break change.start;
        taken += change.end - change.start;
        put += change.text.len;
    } else offset + taken - put;
    return .{ .path = path, .line = 1 + std.mem.count(u8, text[0..@min(at, text.len)], "\n"), .what = what.written() };
}

/// A surface read and not yet written: two of them are named for each other (`named`), so
/// that a comparison of the two sees what changed and not what a declaration came to be called.
pub const Reading = struct {
    a: std.mem.Allocator,
    project: glint.Project,
    /// The root file of each module, listed under the module's name.
    roots: []const Exported,
    /// Every public path each container is listed under, in the walk's order.
    paths: std.AutoHashMapUnmanaged(Place, std.ArrayList([]const u8)) = .empty,
    /// Every public path of each expression a constant comes to that is no container (`if (debug)
    /// struct {...} else struct {...}`).
    choices: std.AutoHashMapUnmanaged(Place, std.ArrayList([]const u8)) = .empty,
    /// Where the source declares each container or such an expression that a constant names,
    /// `src/map.zig:Map.Entry` (a file by its path alone), and what is declared there.
    origins: std.AutoHashMapUnmanaged(Place, []const u8) = .empty,
    declared: std.StringHashMapUnmanaged(Place) = .empty,
    /// Every public path of each function.
    functions: std.AutoHashMapUnmanaged(Place, std.ArrayList([]const u8)) = .empty,
    /// The calls whose types the surface lists.
    instances: *Instances,
    /// The files that do not parse. With any, the lines are not the whole surface, and a
    /// comparison with them would find changes nobody made.
    unread: []const Unread,

    const Exported = struct { name: []const u8, file: glint.Project.FileId };

    /// `list`'s arguments.
    pub fn init(a: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, modules: []const Module, reader: anytype, builds: anytype) !Reading {
        var files: Loaded = try .init(a, gpa, modules, reader, builds);
        var surface: Reading = .{
            .a = a,
            .project = try glint.Project.init(gpa, try migrated(a, gpa, io, files.inputs, files.edges), files.edges, .{ .lowering = false, .io = io }),
            .roots = undefined,
            .instances = try a.create(Instances),
            .unread = files.unread,
        };
        errdefer surface.project.deinit();
        surface.instances.* = .{};
        var roots: std.ArrayList(Exported) = .empty;
        for (modules) |module| {
            const position = files.index.get(try normalize(a, "", module.root)) orelse continue;
            try roots.append(a, .{ .name = module.name, .file = try surface.project.fileAt(position) });
        }
        surface.roots = roots.items;
        var walk: Walk = .{ .a = a, .project = &surface.project, .lines = .empty, .instances = surface.instances, .open = .empty, .learned = &surface.paths, .chosen = &surface.choices, .callable = &surface.functions };
        for (surface.roots) |root| try walk.container(root.name, .{ .file = root.file }, .root, 0);
        for (files.inputs, 0..) |input, n| try surface.declare(try surface.project.fileAt(@intCast(n)), .root, input.name); // safe: Loaded stops past max_files
        return surface;
    }

    pub fn deinit(surface: *Reading) void {
        surface.project.deinit();
    }

    /// The surface's lines, sorted and without repeats.
    pub fn lines(surface: *const Reading) ![]const []const u8 {
        return (try surface.written(&try surface.named(null, &.empty, &.{}))).lines;
    }

    /// Every public path of a container.
    fn publicPaths(surface: *const Reading) !std.StringHashMapUnmanaged(void) {
        var every: std.StringHashMapUnmanaged(void) = .empty;
        var each = surface.paths.valueIterator();
        while (each.next()) |paths| for (paths.items) |path| try every.put(surface.a, path, {});
        return every;
    }

    /// Records the container at `node` of `file` as declared at `origin`, and those its
    /// constants name.
    fn declare(surface: *Reading, file: glint.Project.FileId, node: Ast.Node.Index, origin: []const u8) !void {
        try surface.origins.put(surface.a, .{ .file = .{ .file = file }, .node = node }, origin);
        try surface.declared.put(surface.a, origin, .{ .file = .{ .file = file }, .node = node });
        const t = try surface.project.syntax(surface.project.handle(file));
        var buffer: [2]Ast.Node.Index = undefined;
        const members = if (node == .root) t.rootDecls() else (t.fullContainerDecl(&buffer, node) orelse return).ast.members;
        for (members) |member| {
            const constant = t.fullVarDecl(member) orelse continue;
            const value = constant.ast.init_node.unwrap() orelse continue;
            const chosen = !isContainer(t, value);
            if (chosen and isName(t, value)) continue;
            const name = t.tokenSlice(constant.ast.mut_token + 1);
            const at = try surface.a.print("{s}{s}{s}", .{ origin, if (node == .root) ":" else ".", name });
            if (!chosen) {
                try surface.declare(file, value, at);
                continue;
            }
            try surface.origins.put(surface.a, .{ .file = .{ .file = file }, .node = value }, at);
            try surface.declared.put(surface.a, at, .{ .file = .{ .file = file }, .node = value });
        }
    }

    /// What a signature names each container by: its shortest public path. To be compared with
    /// `other`, its shortest path that `other` has as well, and where it has none, where the
    /// source declares it if `other` has a container declared there: a shorter alias added or
    /// taken away, or a private type made public, changes no line of a declaration that names
    /// the type. `moves` holds each path of the earlier of the two whose container the later has
    /// elsewhere, by the path it has there, which both then write. `theirs` is what `other` names
    /// its containers by, where that is known: a container named by where it is declared is named
    /// as `other` names the one declared there, which may be by a path another container moved to.
    fn named(surface: *const Reading, other: ?*const Reading, moves: *const Paths, theirs: *const Names) !Names {
        const a = surface.a;
        var shared: Paths = .empty;
        if (other) |against| {
            for ([_]*const std.AutoHashMapUnmanaged(Place, std.ArrayList([]const u8)){ &against.paths, &against.choices, &against.functions }) |held| {
                var each = held.valueIterator();
                while (each.next()) |paths| for (paths.items) |path| try shared.put(a, path, path);
            }
            var moved = moves.iterator();
            while (moved.next()) |move| {
                try shared.put(a, move.key_ptr.*, move.value_ptr.*);
                try shared.put(a, move.value_ptr.*, move.value_ptr.*);
            }
        }
        var names: Names = .{};
        const listed = [_]*const std.AutoHashMapUnmanaged(Place, std.ArrayList([]const u8)){ &surface.paths, &surface.choices };
        for (listed) |held| {
            var each = held.iterator();
            while (each.next()) |entry| try names.put(a, entry.key_ptr.*, shortest(entry.value_ptr.items, null).?); // safe: each is recorded with a path
        }
        if (other) |against| {
            var origins = surface.origins.iterator();
            while (origins.next()) |entry| if (against.declared.get(entry.value_ptr.*)) |same| try names.put(a, entry.key_ptr.*, theirs.get(same) orelse entry.value_ptr.*);
            for (listed) |held| {
                var each = held.iterator();
                while (each.next()) |entry| if (shortest(entry.value_ptr.items, &shared)) |path| try names.put(a, entry.key_ptr.*, path);
            }
        }
        const among: ?*const Paths = if (other == null) null else &shared;
        for ([_]*const std.AutoHashMapUnmanaged(Place, std.ArrayList([]const u8)){ &surface.paths, &surface.choices, &surface.functions }) |held| {
            var each = held.iterator();
            while (each.next()) |entry| {
                if (held != &surface.functions and entry.key_ptr.file.call == .none) continue;
                if (shortest(entry.value_ptr.items, among)) |path| try names.both.put(a, entry.key_ptr.*, path);
            }
        }
        return names;
    }

    /// The surface's lines, sorted and without repeats, each container by its name in `names`.
    fn written(surface: *const Reading, names: *const Names) !Written {
        const a = surface.a;
        var walk: Walk = .{ .a = a, .project = &surface.project, .lines = .empty, .instances = surface.instances, .open = .empty, .names = names, .public = &surface.paths };
        for (surface.roots) |root| try walk.container(root.name, .{ .file = root.file }, .root, 0);
        // What a caller writes for a private type a signature names (`open(.{ .path = p })`), and
        // what those it names in turn hold; what a caller reads of one it is given. One met both
        // ways is listed as written, which holds the other's lines.
        var listed: std.AutoHashMapUnmanaged(Place, Walk.Met) = .empty;
        var private: Written.Private = .empty;
        // What a type named and is written on a line of its own (`isApart`), under each public
        // path of it, or as a private one.
        var apart: std.AutoHashMapUnmanaged(Place, Walk.Met) = .empty;
        while (true) {
            while (walk.apart.pop()) |each| {
                const known = try apart.getOrPut(a, each.place);
                if (known.found_existing and @backingInt(known.value_ptr.*) >= @backingInt(each.met)) continue;
                known.value_ptr.* = each.met;
                walk.met = each.met;
                const text = try walk.whole(each.place, 1);
                walk.met = .not;
                if (surface.choices.get(each.place)) |paths| {
                    for (paths.items) |path| try walk.add("{s} is: {s}", .{ path, text });
                    continue;
                }
                const path = try a.print("private.{s}", .{each.name});
                const met = try private.getOrPutValue(a, path, each.met);
                if (@backingInt(met.value_ptr.*) < @backingInt(each.met)) met.value_ptr.* = each.met;
                try walk.add("{s} is: {s}", .{ path, text });
            }
            const each = walk.private.pop() orelse break;
            const known = try listed.getOrPutValue(a, each.place, .not);
            if (@backingInt(known.value_ptr.*) >= @backingInt(each.met)) continue;
            known.value_ptr.* = each.met;
            walk.listing = each.met;
            const path = try a.print("private.{s}", .{each.name});
            const met = try private.getOrPutValue(a, path, each.met);
            if (@backingInt(met.value_ptr.*) < @backingInt(each.met)) met.value_ptr.* = each.met;
            try walk.container(path, each.place.file, each.place.node, 0);
        }
        std.mem.sort([]const u8, walk.lines.items, {}, lessThan);
        var unique: std.ArrayList([]const u8) = .empty;
        for (walk.lines.items) |line| if (unique.items.len == 0 or !std.mem.eql(u8, unique.items[unique.items.len - 1], line)) try unique.append(a, line);
        return .{ .lines = unique.items, .private = private };
    }
};

/// A surface's lines, and the private types among them.
const Written = struct {
    lines: []const []const u8,
    private: Private,

    /// How a caller meets each private type listed, by its path (`private.Options`): one that
    /// lost its every field has no line and is here still.
    const Private = std.StringHashMapUnmanaged(Walk.Met);

    /// The private type listed whose line `line` is; null for a public declaration's.
    fn owner(surface: *const Written, line: []const u8) ?[]const u8 {
        var path = line[0 .. std.mem.findScalar(u8, line, ' ') orelse line.len];
        while (!surface.private.contains(path)) path = path[0 .. std.mem.findScalarLast(u8, path, '.') orelse return null];
        return path;
    }
};

/// What a signature names each container by.
const Names = struct {
    of: std.AutoHashMapUnmanaged(Place, []const u8) = .empty,
    /// Each function, and each type a call makes, by a public path both surfaces compared have: a
    /// signature names one without such a path by the call, as the earlier surface does.
    both: std.AutoHashMapUnmanaged(Place, []const u8) = .empty,

    fn get(names: *const Names, place: Place) ?[]const u8 {
        return if (place.file.call == .none) names.of.get(place) else names.both.get(place);
    }

    fn put(names: *Names, a: std.mem.Allocator, place: Place, path: []const u8) !void {
        try names.of.put(a, place, path);
    }
};

/// Public paths, each by the one it is written as.
const Paths = std.StringHashMapUnmanaged([]const u8);

/// The shortest of `paths`, the first in order of those as short; of those `among` holds, as it
/// writes them, when it is given. Null when there is none.
fn shortest(paths: []const []const u8, among: ?*const Paths) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (paths) |own_path| {
        const path = if (among) |held| held.get(own_path) orelse continue else own_path;
        const current = best orelse {
            best = path;
            continue;
        };
        if (path.len < current.len or (path.len == current.len and std.mem.lessThan(u8, path, current))) best = path;
    }
    return best;
}

/// The files a surface is read from: those the modules' roots reach, and the imports between
/// them.
const Loaded = struct {
    inputs: []glint.Project.Input,
    edges: []const glint.Project.Import,
    /// Each file's place in `inputs`, by its path.
    index: std.StringHashMapUnmanaged(u32),
    unread: []const Unread,

    fn init(a: std.mem.Allocator, gpa: std.mem.Allocator, modules: []const Module, reader: anytype, builds: anytype) !Loaded {
        var paths: std.ArrayList([]const u8) = .empty;
        var texts: std.ArrayList([]const u8) = .empty;
        var index: std.StringHashMapUnmanaged(u32) = .empty;
        var edges: std.ArrayList(glint.Project.Import) = .empty;
        var unread: std.ArrayList(Unread) = .empty;
        // One read of each file, for the module map and the project alike.
        var cache: std.StringHashMapUnmanaged(?[]const u8) = .empty;
        const cached: Cached(@TypeOf(reader)) = .{ .reader = reader, .cache = &cache };
        var map: ?assembly.ModuleMap = null;
        for (modules) |module| _ = try load(a, cached, try normalize(a, "", module.root), &paths, &texts, &index);
        // Each file's relative imports, read in turn: the files a module's root reaches.
        var next: usize = 0;
        while (next < paths.items.len) : (next += 1) {
            const parsed: Parsed = try .init(a, texts.items[next]);
            var tree = parsed.tree;
            defer tree.deinit(a);
            if (tree.errors.len != 0) try unread.append(a, (try unreadIn(a, paths.items[next], texts.items[next])).?); // safe: it reads the same text
            texts.items[next] = parsed.text;
            for (tree.nodes.items(.tag), 0..) |tag, n| {
                if (tag != .builtin_call_two and tag != .builtin_call_two_comma) continue;
                const node: Ast.Node.Index = @fromBackingInt(@intCast(n));
                const spelling = importSpelling(&tree, node) orelse continue;
                // A relative file, or a module's root wherever the build binds the name in this file.
                const targets: []const []const u8 = if (std.mem.endsWith(u8, spelling, ".zig"))
                    &.{normalize(a, std.Io.Dir.path.dirname(paths.items[next]) orelse "", spelling) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        // A file outside the package is another package's, no part of its surface.
                        error.OutsidePackage => continue,
                    }}
                else if (!moduleName(spelling)) continue else switch (try (map orelse mapped: {
                    map = try assembly.ModuleMap.init(a, try reached(a, try builds.get(), modules), Own(@TypeOf(cached)){ .a = a, .gpa = gpa, .reader = cached });
                    break :mapped map.?;
                }).bound(a, paths.items[next], spelling, .program)) {
                    .paths => |roots| roots,
                    .unbound, .unknown => continue,
                };
                for (targets) |target| {
                    // Another package's module is a line, not its surface.
                    if (!own(target)) continue;
                    const id = (try load(a, cached, target, &paths, &texts, &index)) orelse continue;
                    for (edges.items) |edge| {
                        if (edge.from == next and edge.target == id and std.mem.eql(u8, edge.spelling, spelling)) break;
                    } else try edges.append(a, .{ .from = next, .spelling = spelling, .target = id });
                }
            }
            if (paths.items.len > max_files) return error.SurfaceTooLarge;
        }
        const inputs = try a.alloc(glint.Project.Input, paths.items.len);
        for (inputs, paths.items, texts.items) |*input, path, text| input.* = .{ .name = path, .bytes = text };
        return .{ .inputs = inputs, .edges = edges.items, .index = index, .unread = unread.items };
    }
};

/// `inputs` as this Zig spells them: Z011's fixes made, so a declaration a release respelt
/// (`builtin.os` as `builtin.target.os`, which `bay fix` writes) is the one it was, read alike on
/// both sides of a comparison. The fixes read these files alone: `@import("builtin")`'s renames
/// and what the package's own declarations deprecate; what std deprecates needs std's source,
/// which a surface does not read (`@import("std")` is a line).
fn migrated(a: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, inputs: []glint.Project.Input, edges: []const glint.Project.Import) ![]const glint.Project.Input {
    var project = try glint.Project.init(gpa, inputs, edges, .{ .lowering = false, .io = io });
    defer project.deinit();
    var config: glint.Config = .none();
    config.set(.Z011, true);
    var report = try glint.run(gpa, &project, .{ .config = config, .io = io });
    defer report.deinit();
    for (try glint.Fix.apply(a, &project, &report)) |file| {
        const name = project.at(file.file).input.name;
        for (inputs) |*input| if (std.mem.eql(u8, input.name, name)) {
            input.bytes = file.bytes;
        };
    }
    return inputs;
}

/// The modules a `build.zig` exports, as its text says them: each `addModule("name", .{
/// .root_source_file = b.path("root") })`, and each module put in the build's modules by name
/// (`b.modules.put(gpa, "name", module)`) that a `createModule` or `addModule` of the file makes,
/// directly or as the one value a function of the file returns; with `build.zig` itself, which
/// a build that depends on the package imports. A name, options or module may be a constant in
/// the call's scope that holds it (`const options: Module.CreateOptions = .{ ... }`). Null when
/// an export says any of them through anything else: what such a build exports is known only
/// by running it, and a build read as exporting less than it does would hide what it removed.
pub fn declaredModules(a: std.mem.Allocator, text: []const u8) !?[]const Module {
    var tree = (try Parsed.init(a, text)).tree;
    defer tree.deinit(a);
    if (tree.errors.len != 0) return null;
    var out: std.ArrayList(Module) = .empty;
    try out.append(a, .{ .name = "build.zig", .root = "build.zig" });
    for (tree.nodes.items(.tag), 0..) |tag, n| {
        switch (tag) {
            .call_one, .call_one_comma, .call, .call_comma => {},
            else => continue,
        }
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, @fromBackingInt(@intCast(n))) orelse continue;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) continue;
        const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
        const spelled = tree.tokenSlice(method);
        // The module's name, and where the call says what it is.
        const name_at: usize, const root: Root = if (std.mem.eql(u8, spelled, "addModule")) said: {
            if (call.ast.params.len != 2) return null;
            break :said .{ 0, try optionsRoot(a, &tree, call.ast.params[1]) };
        } else if ((std.mem.eql(u8, spelled, "put") or std.mem.eql(u8, spelled, "putNoClobber")) and
            tree.nodeTag(receiver) == .field_access and
            std.mem.eql(u8, tree.tokenSlice(tree.nodeData(receiver).node_and_token[1]), "modules"))
        put: {
            if (call.ast.params.len != 3) return null;
            // Another package's module handed on is that package's surface, a line in this one's.
            if (dependencyModule(&tree, call.ast.params[2])) continue;
            break :put .{ 1, try createdRoot(a, &tree, call.ast.params[2], 0) };
        } else continue;
        const name = (try stringLiteral(a, &tree, constantValue(&tree, call.ast.params[name_at]) orelse return null)) orelse return null;
        switch (root) {
            .unknown => return null,
            // A module with no Zig root of its own exports no declarations.
            .none => continue,
            .path => |path| try out.append(a, .{ .name = name, .root = path }),
        }
    }
    return out.items;
}

/// Whether `node` is a module a dependency of the build gives (`dependency.module("name")`),
/// directly or through a constant in scope.
fn dependencyModule(tree: *const Ast, node: Ast.Node.Index) bool {
    var buffer: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&buffer, constantValue(tree, node) orelse return false) orelse return false;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access or call.ast.params.len != 1) return false;
    _, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
    return std.mem.eql(u8, tree.tokenSlice(method), "module");
}

/// What a module's options say of its root: a literal `b.path("...")`, none given, or unknown.
const Root = union(enum) { unknown, none, path: []const u8 };

/// The root a module's options name, the options a struct literal or a constant holding one.
fn optionsRoot(a: std.mem.Allocator, tree: *const Ast, node: Ast.Node.Index) !Root {
    var fields: [2]Ast.Node.Index = undefined;
    const options = tree.fullStructInit(&fields, constantValue(tree, node) orelse return .unknown) orelse return .unknown;
    for (options.ast.fields) |field| {
        if (!std.mem.eql(u8, tree.tokenSlice(tree.firstToken(field) - 2), "root_source_file")) continue;
        var inner: [1]Ast.Node.Index = undefined;
        const path = tree.fullCall(&inner, field) orelse return .unknown;
        if (tree.nodeTag(path.ast.fn_expr) != .field_access or path.ast.params.len != 1) return .unknown;
        _, const named = tree.nodeData(path.ast.fn_expr).node_and_token;
        if (!std.mem.eql(u8, tree.tokenSlice(named), "path")) return .unknown;
        return .{ .path = (try stringLiteral(a, tree, path.ast.params[0])) orelse return .unknown };
    }
    return .none;
}

/// The root of the module `node` evaluates to: a `createModule` or `addModule` call of the file,
/// or a call of a function of the file whose one return gives such a module, followed at most
/// `max_helpers` functions deep.
fn createdRoot(a: std.mem.Allocator, tree: *const Ast, node: Ast.Node.Index, depth: u8) !Root {
    const max_helpers = 4;
    if (depth == max_helpers) return .unknown;
    var buffer: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&buffer, constantValue(tree, node) orelse return .unknown) orelse return .unknown;
    switch (tree.nodeTag(call.ast.fn_expr)) {
        .field_access => {
            _, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
            const spelled = tree.tokenSlice(method);
            if (std.mem.eql(u8, spelled, "createModule") and call.ast.params.len == 1) return optionsRoot(a, tree, call.ast.params[0]);
            if (std.mem.eql(u8, spelled, "addModule") and call.ast.params.len == 2) return optionsRoot(a, tree, call.ast.params[1]);
            return .unknown;
        },
        .identifier => {
            const returned = soleReturn(tree, tree.tokenSlice(tree.nodeMainToken(call.ast.fn_expr))) orelse return .unknown;
            return createdRoot(a, tree, returned, depth + 1);
        },
        else => return .unknown,
    }
}

/// The value of the one `return` in the body of the file's top-level function `name`; null when
/// there is no such function, or it returns from more than one place or without a value.
fn soleReturn(tree: *const Ast, name: []const u8) ?Ast.Node.Index {
    const tags = tree.nodes.items(.tag);
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) != .fn_decl) continue;
        const proto_node, const body = tree.nodeData(decl).node_and_node;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, proto_node) orelse continue;
        const named = proto.name_token orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(named), name)) continue;
        const first = tree.firstToken(body);
        const last = tree.lastToken(body);
        var found: ?Ast.Node.Index = null;
        for (tags, 0..) |tag, n| {
            if (tag != .@"return") continue;
            const at: Ast.Node.Index = @fromBackingInt(@intCast(n));
            const token = tree.nodeMainToken(at);
            if (token < first or token > last) continue;
            if (found != null) return null;
            found = tree.nodeData(at).opt_node.unwrap() orelse return null;
        }
        return found;
    }
    return null;
}

/// The expression `node` stands for: itself, or, when it is a name, the value of the one
/// constant of that name whose scope holds `node` (one declared before it in a block around it,
/// or at the file's top level). Null for a name bound any other way (a parameter, a variable,
/// a capture), whose value is known only by running the build. Zig refuses a name that shadows
/// another, so at most one constant is in scope; more than one found is not trusted.
fn constantValue(tree: *const Ast, node: Ast.Node.Index) ?Ast.Node.Index {
    if (tree.nodeTag(node) != .identifier) return node;
    const spelling = tree.tokenSlice(tree.nodeMainToken(node));
    const at = tree.firstToken(node);
    const tags = tree.nodes.items(.tag);
    var found: ?Ast.Node.Index = null;
    for (tags, 0..) |tag, n| {
        switch (tag) {
            .simple_var_decl, .local_var_decl, .aligned_var_decl, .global_var_decl => {},
            else => continue,
        }
        const decl_node: Ast.Node.Index = @fromBackingInt(@intCast(n));
        const decl = tree.fullVarDecl(decl_node) orelse continue;
        if (tree.tokenTag(decl.ast.mut_token) != .keyword_const) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), spelling)) continue;
        const value = decl.ast.init_node.unwrap() orelse continue;
        if (!inScope(tree, decl_node, at)) continue;
        if (found != null) return null;
        found = value;
    }
    return found;
}

/// Whether the declaration `decl` is visible at token `at`: declared at the file's top level, or
/// before `at` in the innermost block around it that also holds `at`.
fn inScope(tree: *const Ast, decl: Ast.Node.Index, at: Ast.TokenIndex) bool {
    for (tree.rootDecls()) |root| if (root == decl) return true;
    const first = tree.firstToken(decl);
    if (tree.lastToken(decl) >= at) return false;
    // The innermost block around the declaration: the one with the fewest tokens.
    var block: ?[2]Ast.TokenIndex = null;
    for (tree.nodes.items(.tag), 0..) |tag, n| {
        switch (tag) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => {},
            else => continue,
        }
        const around: Ast.Node.Index = @fromBackingInt(@intCast(n));
        const range: [2]Ast.TokenIndex = .{ tree.firstToken(around), tree.lastToken(around) };
        if (range[0] > first or range[1] < first) continue;
        if (block) |inner| if (range[1] - range[0] >= inner[1] - inner[0]) continue;
        block = range;
    }
    const inner = block orelse return false;
    return inner[0] <= at and at <= inner[1];
}

/// The string a literal node holds; null for any other expression.
fn stringLiteral(a: std.mem.Allocator, tree: *const Ast, node: Ast.Node.Index) !?[]const u8 {
    if (tree.nodeTag(node) != .string_literal) return null;
    return std.zig.string_literal.parseAlloc(a, tree.tokenSlice(tree.nodeMainToken(node))) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// What changed from the surface `before` to `after`, each written for the other. A private type
/// that no caller meets any more has no line among the removed: a caller met it through a
/// declaration, whose own line is there and says what broke, and has no name for the type. One
/// a caller is still given and no longer writes is asked for no field, so what it required is
/// not there either. A declaration of a container `moves` names, which `after` has unchanged at
/// the new path, is not there, nor is one that changed only by naming a type of it.
pub fn compare(a: std.mem.Allocator, before: *const Reading, after: *const Reading, moves: []const Move) !Change {
    const whole = try resolved(a, before, after, moves);
    const images = try imagesOf(a, before, after, whole);
    const names = try after.named(before, &images, &.{});
    const then = try before.written(&try before.named(after, &images, &names));
    const now = try after.written(&names);
    const later: Later = try .init(a, now.lines);
    var there: std.StringHashMapUnmanaged(void) = .empty;
    for (now.lines) |line| try there.put(a, pathOf(line), {});
    var gone: std.ArrayList([]const u8) = .empty;
    lines: for (then.lines) |line| {
        if (then.owner(line)) |path| {
            const still = now.private.get(path) orelse continue;
            if (still != .written and split(line, " requires: ") != null) continue;
        }
        if (later.holds(line)) continue;
        const path = pathOf(line);
        // One still there at its old path changed there, whatever the new path has.
        if (!there.contains(path)) for (whole) |move| {
            const rest = below(path, move.from) orelse continue;
            if (later.holds(try a.print("{s}{s}{s}", .{ move.to, rest, line[path.len..] }))) continue :lines;
        };
        try gone.append(a, line);
    }
    const still = try after.publicPaths();
    var containers: std.ArrayList([]const u8) = .empty;
    var each = before.paths.valueIterator();
    while (each.next()) |paths| for (paths.items) |path| {
        if (!still.contains(path) and !images.contains(path)) try containers.append(a, path);
    };
    return .{ .removed = gone.items, .added = try added(a, then.lines, now.lines), .containers = containers.items };
}

/// A container the package moved or renamed, by its public path before and now, with its module's
/// name or without.
pub const Move = struct { from: []const u8, to: []const u8 };

/// `moves` by their whole paths: those whose `from` was a container's and whose `to` is one's now,
/// in the same module where neither names one.
fn resolved(a: std.mem.Allocator, before: *const Reading, after: *const Reading, moves: []const Move) ![]const Move {
    if (moves.len == 0) return &.{};
    const then = try before.publicPaths();
    const now = try after.publicPaths();
    var whole: std.ArrayList(Move) = .empty;
    for (moves) |move| for (before.roots) |root| {
        const from = if (then.contains(move.from)) move.from else try a.print("{s}.{s}", .{ root.name, move.from });
        const to = if (now.contains(move.to)) move.to else try a.print("{s}.{s}", .{ root.name, move.to });
        if (then.contains(from) and now.contains(to) and !std.mem.eql(u8, from, to)) try whole.append(a, .{ .from = from, .to = to });
    };
    return whole.items;
}

/// Each public path of a container of `before` that `after` has no container at, by the one
/// `moves` leads it to there.
fn imagesOf(a: std.mem.Allocator, before: *const Reading, after: *const Reading, moves: []const Move) !Paths {
    var images: Paths = .empty;
    if (moves.len == 0) return images;
    const now = try after.publicPaths();
    var each = before.paths.valueIterator();
    while (each.next()) |paths| for (paths.items) |path| {
        if (now.contains(path)) continue;
        for (moves) |move| {
            const image = try a.print("{s}{s}", .{ move.to, below(path, move.from) orelse continue });
            if (now.contains(image)) {
                try images.put(a, path, image);
                break;
            }
        }
    };
    return images;
}

/// What follows the container `from` in `path`, one of its own or of a declaration in it.
fn below(path: []const u8, from: []const u8) ?[]const u8 {
    const rest = std.mem.cutPrefix(u8, path, from) orelse return null;
    return if (rest.len == 0 or rest[0] == '.') rest else null;
}

/// The declaration a line is for.
fn pathOf(line: []const u8) []const u8 {
    return line[0 .. std.mem.findScalar(u8, line, ' ') orelse line.len];
}

/// A comparison's outcome.
pub const Change = struct {
    /// The lines the earlier surface had that the later does not: the public declarations
    /// removed or changed since.
    removed: []const []const u8,
    /// The lines the later has that the earlier did not: declarations added, and constants
    /// whose value changed.
    added: []const []const u8,
    /// The public paths of the earlier surface's containers that are no container's now, one the
    /// package moved whole apart: what each held went with it.
    containers: []const []const u8,
};

/// Whether `line`'s declaration is one the container at `container` held.
pub fn heldBy(line: []const u8, container: []const u8) bool {
    const rest = below(pathOf(line), container) orelse return false;
    return rest.len != 0;
}

/// The lines of `before` that `after` does not hold, as a consumer's build sees them: a
/// declaration removed or changed, a breaking change. A constant's value changed is not one
/// (`added` lists it), and neither is a struct that requires fewer fields than it did.
pub fn removed(a: std.mem.Allocator, before: []const []const u8, after: []const []const u8) ![]const []const u8 {
    const later: Later = try .init(a, after);
    var gone: std.ArrayList([]const u8) = .empty;
    for (before) |line| if (!later.holds(line)) try gone.append(a, line);
    return gone.items;
}

/// The later of two surfaces, asked for a line of the earlier.
const Later = struct {
    now: std.StringHashMapUnmanaged(void) = .empty,
    /// The fields each struct requires, by its path.
    requires: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn init(a: std.mem.Allocator, after: []const []const u8) !Later {
        var later: Later = .{};
        for (after) |line| {
            try later.now.put(a, line, {});
            if (split(line, " requires: ")) |parts| try later.requires.put(a, parts[0], parts[1]);
        }
        return later;
    }

    /// Whether what `line` says still holds for a consumer's build (`removed`).
    fn holds(later: *const Later, line: []const u8) bool {
        if (later.now.contains(line) or split(line, " value = ") != null) return true;
        const parts = split(line, " requires: ") orelse return false;
        return within(later.requires.get(parts[0]) orelse return false, parts[1]);
    }
};

/// The lines of `after` that `before` does not hold: declarations added, and constants whose
/// value changed. Each needs an entry.
pub fn added(a: std.mem.Allocator, before: []const []const u8, after: []const []const u8) ![]const []const u8 {
    var then: std.StringHashMapUnmanaged(void) = .empty;
    for (before) |line| try then.put(a, line, {});
    var new: std.ArrayList([]const u8) = .empty;
    for (after) |line| if (!then.contains(line)) try new.append(a, line);
    return new.items;
}

/// A line's declaration path and what follows `marker` after it, when the path is the line's
/// first word and the marker comes right after it.
fn split(line: []const u8, marker: []const u8) ?[2][]const u8 {
    const space = std.mem.findScalar(u8, line, ' ') orelse return null;
    if (!std.mem.startsWith(u8, line[space..], marker)) return null;
    return .{ line[0..space], line[space + marker.len ..] };
}

/// Whether every name of the list `fewer` is in the list `more`, both `, ` apart.
fn within(fewer: []const u8, more: []const u8) bool {
    var names = std.mem.tokenizeSequence(u8, fewer, ", ");
    outer: while (names.next()) |name| {
        var others = std.mem.tokenizeSequence(u8, more, ", ");
        while (others.next()) |other| if (std.mem.eql(u8, name, other)) continue :outer;
        return false;
    }
    return true;
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

fn load(a: std.mem.Allocator, reader: anytype, path: []const u8, paths: *std.ArrayList([]const u8), texts: *std.ArrayList([]const u8), index: *std.StringHashMapUnmanaged(u32)) !?u32 {
    if (index.get(path)) |id| return id;
    const text = (try reader.read(a, path)) orelse return null;
    const id: u32 = @intCast(paths.items.len); // safe: list stops past max_files
    try paths.append(a, path);
    try texts.append(a, text);
    try index.put(a, path, id);
    return id;
}

/// Whether `path`, from the package's root, is the package's own file: inside it, and not a
/// fetched package's, a build's cache or a module a build step makes.
fn own(path: []const u8) bool {
    if (path.len == 0 or assembly.isExternal(path) or std.Io.Dir.path.isAbsolute(path) or std.mem.startsWith(u8, path, "../")) return false;
    for ([_][]const u8{ "zig-pkg/", ".zig-cache/", "zig-out/" }) |outside| if (std.mem.startsWith(u8, path, outside)) return false;
    return true;
}

/// Whether an import names a module: not a file and not one of Zig's own.
fn moduleName(spelling: []const u8) bool {
    if (std.mem.endsWith(u8, spelling, ".zig") or std.mem.endsWith(u8, spelling, ".zon")) return false;
    for ([_][]const u8{ "std", "builtin", "root" }) |own_name| if (std.mem.eql(u8, spelling, own_name)) return false;
    return true;
}

/// A build's modules known already, for `list`.
pub const Known = struct {
    build: assembly.Build = .{},
    pub fn get(known: Known) !assembly.Build {
        return known.build;
    }
};

/// `reader` with each file read once.
fn Cached(comptime Reader: type) type {
    return struct {
        reader: Reader,
        cache: *std.StringHashMapUnmanaged(?[]const u8),

        pub fn read(files: @This(), a: std.mem.Allocator, path: []const u8) !?[]const u8 {
            if (files.cache.get(path)) |text| return text;
            const text = try files.reader.read(a, path);
            try files.cache.put(a, try a.dupe(u8, path), text);
            return text;
        }
    };
}

/// The modules of `build` a surface can reach: those rooted where an exported module is (each at
/// `Module.root`, wherever the build has it now), and every module they import, transitively. The others (tests, benchmarks, tools) bind nothing
/// the surface reads; each keeps its place, without its root, so that no file of theirs is read.
fn reached(a: std.mem.Allocator, build: assembly.Build, modules: []const Module) !assembly.Build {
    const kept = try a.alloc(bool, build.modules.len);
    @memset(kept, false);
    const out = try a.dupe(@TypeOf(build.modules[0]), build.modules);
    var pending: std.ArrayList(usize) = .empty;
    for (build.modules, 0..) |module, which| {
        const root = module.root orelse continue;
        const path = try assembly.normalize(a, root);
        for (modules) |exported| if (std.mem.eql(u8, path, try normalize(a, "", exported.built orelse exported.root))) {
            kept[which] = true;
            if (exported.built != null) out[which].root = exported.root;
            try pending.append(a, which);
            break;
        };
    }
    while (pending.pop()) |which| for (build.modules[which].imports) |binding| {
        if (kept[binding.module]) continue;
        kept[binding.module] = true;
        try pending.append(a, binding.module);
    };
    for (out, kept) |*module, keep| if (!keep) {
        module.root = null;
        module.imports = &.{};
    };
    return .{ .modules = out, .std_dir = build.std_dir };
}

/// The package's own files as the module map reads them through `reader`: another package's
/// file, or a build's, is none of the package's, and its imports are no part of the surface.
fn Own(comptime Reader: type) type {
    return struct {
        a: std.mem.Allocator,
        gpa: std.mem.Allocator,
        reader: Reader,

        pub fn read(files: @This(), path: []const u8) !?[]const u8 {
            if (!own(path)) return null;
            return files.reader.read(files.a, path);
        }

        pub fn importsOf(files: @This(), _: []const u8, bytes: []const u8) ![]const []const u8 {
            return assembly.importNames(files.a, files.gpa, bytes);
        }
    };
}

/// `spelling` from `directory`, both relative to the package's root; outside it is an error.
pub fn normalize(a: std.mem.Allocator, directory: []const u8, spelling: []const u8) ![]const u8 {
    if (std.Io.Dir.path.isAbsolute(spelling)) return error.OutsidePackage;
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, directory, "/\\");
    while (it.next()) |part| try parts.append(a, part);
    var rest = std.mem.tokenizeAny(u8, spelling, "/\\");
    while (rest.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.pop() == null) return error.OutsidePackage;
            continue;
        }
        try parts.append(a, part);
    }
    return std.mem.join(a, "/", parts.items);
}

/// The string an `@import("...")` names, or null for any other call.
fn importSpelling(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma => {},
        else => return null,
    }
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return null;
    const first = tree.nodeData(node).opt_node_and_opt_node[0].unwrap() orelse return null;
    if (tree.nodeTag(first) != .string_literal) return null;
    const literal = tree.tokenSlice(tree.nodeMainToken(first));
    if (literal.len < 2) return null;
    return literal[1 .. literal.len - 1];
}

/// A file, read inside the call (`Instances`) of the function its text is written in, or in none.
const At = packed struct(u64) {
    file: glint.Project.FileId,
    call: Instances.Id = .none,
};

/// A container, or an expression, of a file.
const Place = struct { file: At, node: Ast.Node.Index };

/// The calls a walk followed into the type they make (`Iterator(Rules)`), each once: the function,
/// and what its parameters stand for in its body.
const Instances = struct {
    made: std.ArrayList(Call) = .empty,

    const Id = enum(u32) { none = std.math.maxInt(u32), _ };
    const Call = struct {
        /// The file that declares the function, inside the call that made the type it is a member of.
        in: At,
        /// Its `fn`.
        token: Ast.TokenIndex,
        given: []const Given,
    };
    /// What a call gives for one parameter: where it is written, and what tells it from another
    /// (`Walk.identity`).
    const Given = struct { place: Place, identity: []const u8 };

    fn get(calls: *const Instances, id: Id) ?*const Call {
        return if (id == .none) null else &calls.made.items[@backingInt(id)];
    }

    fn find(calls: *const Instances, call: Call) ?Id {
        for (calls.made.items, 0..) |known, n| {
            if (known.in != call.in or known.token != call.token or known.given.len != call.given.len) continue;
            for (known.given, call.given) |one, other| {
                if (!std.mem.eql(u8, one.identity, other.identity)) break;
            } else return @fromBackingInt(@intCast(n)); // safe: fewer calls than a source has tokens
        }
        return null;
    }

    fn add(calls: *Instances, a: std.mem.Allocator, call: Call) !Id {
        try calls.made.append(a, call);
        return @fromBackingInt(@intCast(calls.made.items.len - 1)); // safe: as in `find`
    }

    /// Whether what stands at `at` is made by a call of the function at `token` of `file`, or given
    /// to one that was: a type that grows by calling itself has no end.
    fn holds(calls: *const Instances, at: At, file: glint.Project.FileId, token: Ast.TokenIndex) bool {
        const call = calls.get(at.call) orelse return false;
        if (call.in.file == file and call.token == token) return true;
        for (call.given) |given| if (calls.holds(given.place.file, file, token)) return true;
        return calls.holds(call.in, file, token);
    }
};

const Walk = struct {
    a: std.mem.Allocator,
    project: *const glint.Project,
    instances: *Instances,
    lines: std.ArrayList([]const u8),
    /// The containers being listed, so a container that reaches itself ends there.
    open: std.ArrayList(struct { file: At, node: Ast.Node.Index }),
    /// What a signature names each container by. Null while the walk learns the paths.
    names: ?*const Names = null,
    /// Where a walk that learns the containers' public paths puts them, its lines then not the
    /// surface's.
    learned: ?*std.AutoHashMapUnmanaged(Place, std.ArrayList([]const u8)) = null,
    /// Where it puts those of the expressions that are none (`Reading.choices`).
    chosen: ?*std.AutoHashMapUnmanaged(Place, std.ArrayList([]const u8)) = null,
    /// Where it puts those of the functions.
    callable: ?*std.AutoHashMapUnmanaged(Place, std.ArrayList([]const u8)) = null,
    /// The public paths of each container, where the walk collects the others a signature names.
    public: ?*const std.AutoHashMapUnmanaged(Place, std.ArrayList([]const u8)) = null,
    /// The containers a signature names by no public path, each by the name written there.
    private: std.ArrayList(struct { place: Place, name: []const u8, met: Met }) = .empty,
    /// How a caller meets the types being written, and so which private ones are kept (`private`).
    met: Met = .not,
    /// How a caller meets the private container being listed; null while the public ones are.
    listing: ?Met = null,
    /// How a caller meets each part of the signature being written.
    parts: []const Part = &.{},
    /// Each file's identifiers and field accesses by their last token (`chainNode`).
    chains: std.AutoHashMapUnmanaged(glint.Project.FileId, []const Ast.Node.OptionalIndex) = .empty,
    /// Each file's error sets by their first token (`errorSet`).
    sets: std.AutoHashMapUnmanaged(glint.Project.FileId, []const Ast.Node.OptionalIndex) = .empty,
    /// Each file's calls by the last token of what they call (`callAt`).
    calls: std.AutoHashMapUnmanaged(glint.Project.FileId, []const Ast.Node.OptionalIndex) = .empty,
    /// What each call met comes to (`comesTo`).
    types: std.AutoHashMapUnmanaged(Place, ?Resolved) = .empty,
    /// What each error set met holds (`gather`).
    held: std.AutoHashMapUnmanaged(Place, Held) = .empty,
    /// The expressions each expression names, and whether one is written apart (`isApart`).
    leads: std.AutoHashMapUnmanaged(Place, []const Place) = .empty,
    alone: std.AutoHashMapUnmanaged(Place, bool) = .empty,
    /// Where the walk only gathers what an expression names, the list it goes to.
    naming: ?*std.ArrayList(Place) = null,
    /// The expressions written apart (`isApart`) that a type named, by the name written there.
    apart: std.ArrayList(struct { place: Place, name: []const u8, met: Met }) = .empty,

    /// How a caller meets a type.
    const Met = enum(u2) {
        /// By no value it surely has: a public type's field is as often the type's own state.
        not,
        /// It is given one, a function's result or a public constant, and reads it.
        read,
        /// It writes one, a function's argument (`open(.{ .path = p })`): every field without a
        /// default is asked of it, and what the fields' own types ask in turn.
        written,
    };

    /// The tokens of one type of a signature, and how a caller meets it.
    const Part = struct { first: Ast.TokenIndex, last: Ast.TokenIndex, met: Met };

    fn handle(w: *Walk, file: At) glint.Project.Handle {
        return w.project.handle(file.file);
    }

    fn tree(w: *Walk, file: At) glint.Project.QueryError!*const Ast {
        return w.project.syntax(w.handle(file));
    }

    fn add(w: *Walk, comptime fmt: []const u8, args: anytype) !void {
        try w.lines.append(w.a, try w.a.print(fmt, args));
    }

    /// The scope glint's model gives the container at `node` (the file's own at the root).
    fn scopeOf(w: *Walk, file: At, node: Ast.Node.Index) glint.Project.QueryError!?glint.Scope.Id {
        const scopes = try w.project.scopes(w.handle(file));
        if (node == .root) return scopes[0].id;
        for (scopes) |scope| if (scope.kind == .container and scope.node == node) return scope.id;
        return null;
    }

    /// Lists the public declarations and the fields of the container at `node` in `file`.
    fn container(w: *Walk, prefix: []const u8, file: At, node: Ast.Node.Index, depth: usize) anyerror!void {
        if (depth > max_depth) return;
        for (w.open.items) |open| if (open.file == file and open.node == node) return;
        try w.open.append(w.a, .{ .file = file, .node = node });
        defer _ = w.open.pop();
        if (w.learned) |learned| {
            const entry = try learned.getOrPutValue(w.a, .{ .file = file, .node = node }, .empty);
            try entry.value_ptr.append(w.a, prefix);
        }
        const t = try w.tree(file);
        const scope = (try w.scopeOf(file, node)) orelse return;
        const declarations = try w.project.declarations(w.handle(file));
        var required: std.ArrayList([]const u8) = .empty;
        // An enum's tags and a union's fields, `_` left out: what an exhaustive switch names.
        var named: std.ArrayList([]const u8) = .empty;
        var exhaustive = true;
        var fields: usize = 0;
        // What a tag's number is counted from: the last one written and how many tags since.
        var base: []const u8 = "";
        var since: usize = 0;
        const numbered = node != .root and hasNumbers(t, node);
        const placed = node != .root and hasLayout(t, node);
        const is_enum = node != .root and isEnum(t, node);
        // The fields, from the syntax: an enum's tags and a tuple's fields have no `name:`.
        var container_buffer: [2]Ast.Node.Index = undefined;
        const members = if (node == .root) t.rootDecls() else (t.fullContainerDecl(&container_buffer, node) orelse return).ast.members;
        for (members) |member| {
            const field = t.fullContainerField(member) orelse continue;
            const positional = field.ast.tuple_like and !is_enum and !isUnion(t, node);
            const name = if (positional) try w.a.print("{d}", .{fields}) else t.tokenSlice(field.ast.main_token);
            fields += 1;
            // `_` is no tag a consumer names: it makes the enum non-exhaustive.
            if (std.mem.eql(u8, name, "_")) {
                exhaustive = false;
                continue;
            }
            try named.append(w.a, name);
            if (is_enum) {
                try w.add("{s}.{s} tag", .{ prefix, name });
                if (!numbered) continue;
                // What a consumer stores or sends: a number changed needs an entry, as a constant's does.
                if (field.ast.value_expr.unwrap()) |number| {
                    base = try w.tokens(file, t, number);
                    since = 0;
                }
                const plain = std.fmt.parseInt(i128, if (base.len == 0) "0" else base, 0) catch null;
                if (plain) |from| try w.add("{s}.{s} value = {d}", .{ prefix, name, from + since }) else if (since == 0) try w.add("{s}.{s} value = {s}", .{ prefix, name, base }) else try w.add("{s}.{s} value = {s} + {d}", .{ prefix, name, base, since });
                since += 1;
                continue;
            }
            // A union's `a,` is a field of type void; a tuple's field is its type alone.
            const bare = field.ast.tuple_like and !positional;
            const type_text = if (bare) "void" else if (field.ast.type_expr.unwrap()) |expr| try w.typeText(file, t, expr, if (w.listing == .written) .written else .not) else "void";
            try w.add("{s}.{s} field: {s}", .{ prefix, name, type_text });
            // The order of its fields is the layout an extern or a packed struct is written for.
            if (placed) try w.add("{s}.{s} place: {d}", .{ prefix, name, fields });
            if (field.ast.value_expr == .none) try required.append(w.a, name);
        }
        for (declarations) |declaration| {
            if (declaration.scope != scope) continue;
            switch (declaration.kind) {
                .function => if (declaration.public) {
                    var buffer: [1]Ast.Node.Index = undefined;
                    const proto = t.fullFnProto(&buffer, declaration.node) orelse continue;
                    const name = t.tokenSlice(proto.name_token.?);
                    try w.learnFunction(.{ .file = file, .node = declaration.node }, try w.a.print("{s}.{s}", .{ prefix, name }));
                    try w.add("{s}.{s} {s}", .{ prefix, name, try w.signature(.{ .file = file, .node = node }, t, proto) });
                    try w.made(try w.a.print("{s}.{s}()", .{ prefix, name }), file, declaration.node, depth);
                },
                .variable => if (declaration.public) try w.variable(prefix, file, declaration.node, depth),
                else => {},
            }
        }
        // A private struct a caller is only given is one it writes no literal of.
        if (w.listing != .read and !is_enum and ((node == .root and fields != 0) or (node != .root and isStruct(t, node)))) {
            std.mem.sort([]const u8, required.items, {}, lessThan);
            try w.add("{s} requires: {s}", .{ prefix, try std.mem.join(w.a, ", ", required.items) });
        }
        // A tag or a union field added breaks every exhaustive switch over the type, and `_`
        // added or taken away breaks each switch either way: the whole set is one line.
        std.mem.sort([]const u8, named.items, {}, lessThan);
        if (is_enum) {
            if (exhaustive) {
                try w.add("{s} exhaustive: {s}", .{ prefix, try std.mem.join(w.a, ", ", named.items) });
            } else try w.add("{s} non-exhaustive", .{prefix});
        } else if (node != .root and isTagged(t, node)) try w.add("{s} tagged: {s}", .{ prefix, try std.mem.join(w.a, ", ", named.items) });
    }

    fn learnFunction(w: *Walk, place: Place, path: []const u8) !void {
        const callable = w.callable orelse return;
        const entry = try callable.getOrPutValue(w.a, place, .empty);
        try entry.value_ptr.append(w.a, path);
    }

    /// The members of the type a function that returns one makes (`pub fn List(comptime T:
    /// type) type { return struct { ... }; }`), under `path`: what each of its `return`s
    /// gives, as far as the project shows it.
    fn made(w: *Walk, path: []const u8, file: At, proto_node: Ast.Node.Index, depth: usize) !void {
        for (try w.typesReturned(file, proto_node)) |value| _ = try w.describe(path, file, value, depth + 1);
    }

    /// The expressions that the function at `proto_node` of `file` returns in its own body, where it
    /// returns a type; none for any other function.
    fn typesReturned(w: *Walk, file: At, proto_node: Ast.Node.Index) ![]const Ast.Node.Index {
        const t = try w.tree(file);
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = t.fullFnProto(&buffer, proto_node) orelse return &.{};
        const result = proto.ast.return_type.unwrap() orelse return &.{};
        if (t.nodeTag(result) != .identifier or !std.mem.eql(u8, t.tokenSlice(t.nodeMainToken(result)), "type")) return &.{};
        const body = for (t.nodes.items(.tag), 0..) |tag, n| {
            if (tag != .fn_decl) continue;
            const decl, const block = t.nodeData(@fromBackingInt(@intCast(n))).node_and_node;
            if (decl == proto_node) break block;
        } else return &.{};
        const first = t.firstToken(body);
        const last = t.lastToken(body);
        var values: std.ArrayList(Ast.Node.Index) = .empty;
        for (t.nodes.items(.tag), 0..) |tag, n| {
            if (tag != .@"return") continue;
            const node: Ast.Node.Index = @fromBackingInt(@intCast(n));
            const token = t.nodeMainToken(node);
            if (token < first or token > last or w.functionAt(file, t, token) != proto.ast.fn_token) continue;
            try values.append(w.a, t.nodeData(node).opt_node.unwrap() orelse continue);
        }
        return values.items;
    }

    /// The `fn` of the innermost function around `token` of `file`.
    fn functionAt(w: *Walk, file: At, t: *const Ast, token: Ast.TokenIndex) ?Ast.TokenIndex {
        const scopes = w.project.scopes(w.handle(file)) catch return null;
        var scope = w.scopeAt(file, token);
        while (scope) |s| : (scope = scopes[@backingInt(s)].parent) if (functionToken(t, scopes[@backingInt(s)])) |found| return found;
        return null;
    }

    /// `file` as what is around the scope `scope` reads it: outside the call, where that is of the
    /// function whose scope it is.
    fn outside(w: *Walk, file: At, t: *const Ast, scope: glint.Scope) At {
        const call = w.instances.get(file.call) orelse return file;
        return if (functionToken(t, scope) == call.token) call.in else file;
    }

    /// The type the call at `node` of `file` makes, its parameters standing for what it gives them:
    /// the container that the function called returns, where the project shows the function and it
    /// returns from one place. Null for any other expression.
    fn instance(w: *Walk, file: At, node: Ast.Node.Index, depth: usize) anyerror!?Place {
        return switch (try w.comesTo(file, node, depth) orelse return null) {
            .container => |place| place,
            .expression => null,
        };
    }

    /// `instance`, and where the function returns no container the project holds, the expression it
    /// returns (`?T`), its parameters standing for what the call gives them.
    fn comesTo(w: *Walk, file: At, node: Ast.Node.Index, depth: usize) anyerror!?Resolved {
        const t = try w.tree(file);
        var buffer: [1]Ast.Node.Index = undefined;
        const call = t.fullCall(&buffer, node) orelse return null;
        if (depth > max_depth) return null;
        const place: Place = .{ .file = file, .node = node };
        if (w.types.get(place)) |known| return known;
        // One met while it is worked out makes itself, and so no type.
        try w.types.put(w.a, place, null);
        const type_made = try w.follow(file, call);
        try w.types.put(w.a, place, type_made);
        return type_made;
    }

    fn follow(w: *Walk, file: At, call: Ast.full.Call) anyerror!?Resolved {
        const called = w.function(file, call.ast.fn_expr, 0) orelse return null;
        const values = try w.typesReturned(called.inside.file, called.node);
        if (values.len != 1) return null;
        const target = try w.tree(called.inside.file);
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = target.fullFnProto(&buffer, called.node) orelse return null;
        var parameters: usize = 0;
        var it = proto.iterate(target);
        while (it.next()) |_| parameters += 1;
        if (parameters != call.ast.params.len) return null;
        const arguments = try w.a.alloc(Instances.Given, parameters);
        for (arguments, call.ast.params) |*one, node| {
            const place = switch (w.resolve(file, node, 0)) {
                inline else => |at| at,
            };
            one.* = .{ .place = place, .identity = try w.identity(place, 0) };
        }
        const wanted: Instances.Call = .{ .in = called.inside.file, .token = proto.ast.fn_token, .given = arguments };
        const id = w.instances.find(wanted) orelse id: {
            for (arguments) |one| if (w.instances.holds(one.place.file, wanted.in.file, wanted.token)) return null;
            if (w.instances.holds(wanted.in, wanted.in.file, wanted.token)) return null;
            break :id try w.instances.add(w.a, wanted);
        };
        return try w.reach(.{ .file = wanted.in.file, .call = id }, values[0], 0);
    }

    /// What tells the type or value at `place` from another: where a container is written, and the
    /// text of any other expression, each name in it as what it comes to, so that `[]const T` is
    /// the same wherever it is written for one `T`.
    fn identity(w: *Walk, place: Place, depth: usize) anyerror![]const u8 {
        const t = try w.tree(place.file);
        if (depth > max_depth or place.node == .root or isContainer(t, place.node) or try w.holdsContainer(place)) return w.where(place);
        var out: std.Io.Writer.Allocating = .init(w.a);
        const last = t.lastToken(place.node);
        var token = t.firstToken(place.node);
        while (token <= last) : (token += 1) {
            if (out.written().len != 0) try out.writer.writeByte(' ');
            const end = chainEnd(t, token, last);
            if (t.tokenTag(token) == .builtin and end != token) if (w.enclosing(place.file, token)) |around| {
                try out.writer.writeAll(try w.where(around));
                token = end;
                continue;
            };
            const named: ?Ast.Node.Index = if (nameStart(t, token)) try w.chainNode(place.file, t, token, end) else null;
            const node = named orelse {
                try out.writer.writeAll(t.tokenSlice(token));
                continue;
            };
            const at = switch (w.resolve(place.file, node, 0)) {
                inline else => |at| at,
            };
            if (!std.meta.eql(at, Place{ .file = place.file, .node = node })) {
                try out.writer.writeAll(try w.identity(at, depth + 1));
            } else if (w.binding(place.file, node, 0)) |bound| {
                try out.writer.print("{d}:{d}.{d}", .{ @backingInt(bound.file.file), @backingInt(bound.file.call), @backingInt(bound.index) });
            } else try out.writer.writeAll(try w.span(place.file, t, token, end, &.{}, max_depth + 1));
            token = end;
        }
        return out.written();
    }

    fn where(w: *Walk, place: Place) ![]const u8 {
        return w.a.print("{d}:{d}:{d}", .{ @backingInt(place.file.file), @backingInt(place.file.call), @backingInt(place.node) });
    }

    /// What `resolve` gives, a call that makes a type followed to it (`instance`).
    fn reach(w: *Walk, file: At, node: Ast.Node.Index, depth: usize) anyerror!Resolved {
        const found = w.resolve(file, node, depth);
        switch (found) {
            .container => return found,
            .expression => |place| return if (try w.instance(place.file, place.node, depth + 1)) |type_made| .{ .container = type_made } else found,
        }
    }

    fn variable(w: *Walk, prefix: []const u8, file: At, node: Ast.Node.Index, depth: usize) !void {
        const t = try w.tree(file);
        const decl = t.fullVarDecl(node) orelse return;
        const name = t.tokenSlice(decl.ast.mut_token + 1);
        const path = try w.a.print("{s}.{s}", .{ prefix, name });
        const mutability = t.tokenSlice(decl.ast.mut_token);
        if (decl.ast.type_node.unwrap()) |type_node| try w.add("{s} {s}: {s}", .{ path, mutability, try w.typeText(file, t, type_node, .read) });
        const init = decl.ast.init_node.unwrap() orelse return;
        if (w.isValue(file, init, depth)) {
            if (decl.ast.type_node == .none) try w.add("{s} {s}", .{ path, mutability });
            // What a consumer computes with: a value changed needs an entry, though no build breaks.
            if (std.mem.eql(u8, mutability, "const")) try w.add("{s} value = {s}", .{ path, try w.tokens(file, t, init) });
            return;
        }
        // A function given another name is the function: `pub const open = impl.open;`.
        if (w.function(file, init, depth)) |given| {
            try w.learnFunction(.{ .file = given.inside.file, .node = given.node }, path);
            const target = try w.tree(given.inside.file);
            var buffer: [1]Ast.Node.Index = undefined;
            if (target.fullFnProto(&buffer, given.node)) |proto| {
                try w.add("{s} {s}", .{ path, try w.signature(given.inside, target, proto) });
                return w.made(try w.a.print("{s}()", .{path}), given.inside.file, given.node, depth + 1);
            }
        }
        switch (try w.reach(file, init, depth)) {
            .container => {},
            .expression => |place| if (w.chosen) |chosen| {
                if (!isName(try w.tree(place.file), place.node)) {
                    const entry = try chosen.getOrPutValue(w.a, place, .empty);
                    try entry.value_ptr.append(w.a, path);
                }
            },
        }
        const described = try w.describe(path, file, init, depth + 1);
        if (decl.ast.type_node == .none) try w.add("{s} {s} {s}", .{ path, mutability, described });
    }

    /// Whether an expression is a value a consumer computes with: a literal, or what operators
    /// and names of the package make of literals alone (`1 << 20`, `-1`, `limits.max`).
    fn isValue(w: *Walk, file: At, node: Ast.Node.Index, depth: usize) bool {
        if (depth > max_depth) return false;
        const t = w.tree(file) catch return false;
        if (isLiteral(t, node)) return true;
        switch (t.nodeTag(node)) {
            .negation, .negation_wrap, .bit_not, .bool_not => return w.isValue(file, t.nodeData(node).node, depth + 1),
            .grouped_expression => return w.isValue(file, t.nodeData(node).node_and_token[0], depth + 1),
            .add, .add_wrap, .add_sat, .sub, .sub_wrap, .sub_sat, .mul, .mul_wrap, .mul_sat, .div, .mod, .shl, .shl_sat, .shr, .bit_and, .bit_or, .bit_xor, .bool_and, .bool_or, .equal_equal, .bang_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal, .array_cat => {
                const left, const right = t.nodeData(node).node_and_node;
                return w.isValue(file, left, depth + 1) and w.isValue(file, right, depth + 1);
            },
            .identifier, .field_access => switch (w.resolve(file, node, depth)) {
                .container => return false,
                .expression => |place| return !(place.file == file and place.node == node) and w.isValue(place.file, place.node, depth + 1),
            },
            else => return false,
        }
    }

    /// What a public constant is, listing the members of any container it is or names under
    /// `path`: a container's kind as it is written (`struct`, `enum ( u8 )`, a file is a
    /// struct), else `= ` and the expression it comes to, followed through the names it is
    /// spelled with, so a renamed alias or a moved file is no change. A comptime choice
    /// between two (`if (linux) A else B`) or more (a `switch`) lists the members of each.
    fn describe(w: *Walk, path: []const u8, file: At, node: Ast.Node.Index, depth: usize) anyerror![]const u8 {
        if (depth > max_depth) return "= ...";
        switch (try w.reach(file, node, depth)) {
            .container => |place| {
                try w.container(path, place.file, place.node, depth + 1);
                return w.head(place);
            },
            .expression => |place| {
                const t = try w.tree(place.file);
                if (t.fullIf(place.node)) |choice| if (choice.ast.else_expr.unwrap()) |otherwise| {
                    const then = try w.describe(path, place.file, choice.ast.then_expr, depth + 1);
                    const other = try w.describe(path, place.file, otherwise, depth + 1);
                    return w.a.print("either {s} or {s}", .{ then, other });
                };
                if (t.fullSwitch(place.node)) |choice| {
                    var given: std.ArrayList([]const u8) = .empty;
                    for (choice.ast.cases) |prong| try given.append(w.a, try w.describe(path, place.file, t.fullSwitchCase(prong).?.ast.target_expr, depth + 1)); // safe: a switch's cases are cases
                    return w.a.print("one of {s}", .{try std.mem.join(w.a, " or ", given.items)});
                }
                return w.a.print("= {s}", .{try w.tokens(place.file, t, place.node)});
            },
        }
    }

    /// A container's kind as it is written before its members: `struct`, `enum ( u8 )`,
    /// `extern union`; a file is a struct.
    fn head(w: *Walk, place: Place) ![]const u8 {
        if (place.node == .root) return "struct";
        const t = try w.tree(place.file);
        var last = t.firstToken(place.node);
        while (t.tokenTag(last + 1) != .l_brace) last += 1;
        return w.span(place.file, t, t.firstToken(place.node), last, &.{}, 0);
    }

    const Resolved = union(enum) {
        /// A container the project holds: a container expression, or a file.
        container: Place,
        /// The expression a name comes to where it is no container the project holds.
        expression: Place,
    };

    /// Follows an expression through the names it is spelled with to a container, or to the
    /// expression they come to.
    fn resolve(w: *Walk, file: At, node: Ast.Node.Index, depth: usize) Resolved {
        const here: Resolved = .{ .expression = .{ .file = file, .node = node } };
        if (depth > max_depth) return here;
        const t = w.tree(file) catch return here;
        if (isContainer(t, node)) return .{ .container = .{ .file = file, .node = node } };
        switch (t.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma => {
                const spelling = importSpelling(t, node) orelse return here;
                const target = w.project.imported(file.file, spelling) orelse return here;
                return .{ .container = .{ .file = .{ .file = target }, .node = .root } };
            },
            .identifier, .field_access => {
                const found = w.binding(file, node, depth) orelse return here;
                return w.declared(found.file, found.index, depth) orelse here;
            },
            else => return here,
        }
    }

    /// The declaration that a name or a member of `file` binds, `a` or `a.b.C`; null where the
    /// project shows none.
    fn binding(w: *Walk, file: At, node: Ast.Node.Index, depth: usize) ?struct { file: At, index: glint.Declaration.Id, inside: ?Place } {
        const t = w.tree(file) catch return null;
        switch (t.nodeTag(node)) {
            .identifier => {
                const name = t.tokenSlice(t.nodeMainToken(node));
                const scopes = w.project.scopes(w.handle(file)) catch return null;
                var scope = w.scopeAt(file, t.nodeMainToken(node));
                var at = file;
                while (scope) |s| : ({
                    at = w.outside(at, t, scopes[@backingInt(s)]);
                    scope = scopes[@backingInt(s)].parent;
                }) {
                    const index = scopes[@backingInt(s)].names.get(name) orelse continue;
                    const inside: ?Place = if (s == scopes[0].id) .{ .file = at, .node = .root } else if (scopes[@backingInt(s)].kind == .container) .{ .file = at, .node = scopes[@backingInt(s)].node } else null;
                    return .{ .file = at, .index = index, .inside = inside };
                }
                return null;
            },
            .field_access => {
                const left, const member = t.nodeData(node).node_and_token;
                const outer = switch (w.reach(file, left, depth + 1) catch return null) {
                    .container => |place| place,
                    .expression => return null,
                };
                const scope = (w.scopeOf(outer.file, outer.node) catch return null) orelse return null;
                const scopes = w.project.scopes(w.handle(outer.file)) catch return null;
                const index = scopes[@backingInt(scope)].names.get(t.tokenSlice(member)) orelse return null;
                return .{ .file = outer.file, .index = index, .inside = outer };
            },
            else => return null,
        }
    }

    /// The function that `node` of `file` comes to through the names it is spelled with, and the
    /// container that declares it; null where it comes to none the project shows.
    fn function(w: *Walk, file: At, node: Ast.Node.Index, depth: usize) ?struct { inside: Place, node: Ast.Node.Index } {
        const last = switch (w.resolve(file, node, depth)) {
            .container => return null,
            .expression => |place| place,
        };
        const found = w.binding(last.file, last.node, depth) orelse return null;
        const declarations = w.project.declarations(w.handle(found.file)) catch return null;
        const declaration = declarations[@backingInt(found.index)];
        if (declaration.kind != .function) return null;
        return .{ .inside = found.inside orelse return null, .node = declaration.node };
    }

    /// What the call `file` is read in gives for the parameter named at `token`; null where that is
    /// no parameter of the function called.
    fn standsFor(w: *Walk, file: At, t: *const Ast, token: Ast.TokenIndex) ?Place {
        const call = w.instances.get(file.call) orelse return null;
        const scopes = w.project.scopes(w.handle(file)) catch return null;
        const scope = for (scopes) |scope| {
            if (functionToken(t, scope) == call.token) break scope;
        } else return null;
        var buffer: [1]Ast.Node.Index = undefined;
        var it = t.fullFnProto(&buffer, scope.node).?.iterate(t); // safe: a function's scope is at its node
        var place: usize = 0;
        while (it.next()) |param| : (place += 1) {
            if (param.name_token == token) return if (place < call.given.len) call.given[place].place else null;
        }
        return null;
    }

    /// What the constant a name binds comes to, or the parameter of a call followed; null for any
    /// other declaration.
    fn declared(w: *Walk, file: At, index: glint.Declaration.Id, depth: usize) ?Resolved {
        const declarations = w.project.declarations(w.handle(file)) catch return null;
        const declaration = declarations[@backingInt(index)];
        const t = w.tree(file) catch return null;
        if (declaration.kind == .parameter) {
            const place = w.standsFor(file, t, declaration.token) orelse return null;
            return w.resolve(place.file, place.node, depth + 1);
        }
        if (declaration.kind != .variable) return null;
        const decl = t.fullVarDecl(declaration.node) orelse return null;
        if (decl.ast.type_node != .none) return null;
        const init = decl.ast.init_node.unwrap() orelse return null;
        return w.resolve(file, init, depth + 1);
    }

    fn scopeAt(w: *Walk, file: At, token: Ast.TokenIndex) ?glint.Scope.Id {
        const scopes = w.project.scopes(w.handle(file)) catch return null;
        var best = &scopes[0];
        for (scopes) |*scope| {
            if (scope.first <= token and token <= scope.last and scope.first >= best.first and scope.last <= best.last) best = scope;
        }
        return best.id;
    }

    /// The tokens of `node`, one space apart, doc comments left out, each name as `canonical`
    /// gives it.
    fn tokens(w: *Walk, file: At, t: *const Ast, node: Ast.Node.Index) ![]const u8 {
        return w.span(file, t, t.firstToken(node), t.lastToken(node), &.{}, 0);
    }

    /// `tokens` of the type at `node`, which a caller meets as `met` says.
    fn typeText(w: *Walk, file: At, t: *const Ast, node: Ast.Node.Index, met: Met) ![]const u8 {
        const outer = w.met;
        defer w.met = outer;
        w.met = met;
        return w.tokens(file, t, node);
    }

    /// The tokens from `first` to `last` of `file`, one space apart, doc comments and `skipped`
    /// left out. Once the walk knows `names`, a name a declaration binds is written as what it
    /// comes to (`canonical`), so respelling a type through an alias changes no line, and
    /// changing what a private alias names does.
    fn span(w: *Walk, file: At, t: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex, skipped: []const Ast.TokenIndex, depth: usize) anyerror![]const u8 {
        var out: std.Io.Writer.Allocating = .init(w.a);
        var token = first;
        while (token <= last) : (token += 1) {
            if (t.tokenTag(token) == .doc_comment or t.tokenTag(token) == .container_doc_comment) continue;
            if (std.mem.findScalar(Ast.TokenIndex, skipped, token) != null) continue;
            // A list's last comma is layout: zig fmt breaks its lines by it.
            if (t.tokenTag(token) == .comma and switch (t.tokenTag(token + 1)) {
                .r_paren, .r_brace, .r_bracket => true,
                else => false,
            }) continue;
            if (depth == 0) for (w.parts) |part| if (part.first <= token and token <= part.last) {
                w.met = part.met;
            };
            if (out.written().len != 0) try out.writer.writeByte(' ');
            if (try w.errorSet(file, t, token, last)) |set| {
                try out.writer.writeAll(try w.setText(file, set, depth));
                token = t.lastToken(set);
                continue;
            }
            const resolving = w.names != null and depth <= max_depth;
            const chain = if (resolving) chainEnd(t, token, last) else token;
            if (resolving and nameStart(t, token)) {
                if (try w.typeCalled(file, t, token, last, depth)) |type_named| {
                    try out.writer.writeAll(type_named.text);
                    token = type_named.last;
                    continue;
                }
                try out.writer.writeAll(try w.canonical(file, t, token, chain, depth));
                token = chain;
            } else try out.writer.writeAll(t.tokenSlice(token));
        }
        return out.written();
    }

    /// The type a call makes, or one declared in it (`List(u8)`, `List(u8).Node`), that `file` names
    /// from `first`, by the public path both surfaces have for it, and the last token of its name; by
    /// what it comes to where no function called there has such a path (`followed`). Null where
    /// nothing that starts there has either.
    fn typeCalled(w: *Walk, file: At, t: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex, depth: usize) anyerror!?struct { text: []const u8, last: Ast.TokenIndex } {
        const names = w.names orelse return null;
        var longest: ?struct { path: []const u8, last: Ast.TokenIndex } = null;
        // What the calls and members read so far come to, of functions of which none is public: what
        // a call was given is the caller's own text, whatever it says.
        var plain: ?struct { place: Place, last: Ast.TokenIndex } = null;
        var public = false;
        var end = chainEnd(t, first, last);
        while (try w.callAt(file, t, first, end)) |call| {
            end = t.lastToken(call);
            if (end > last) break;
            var buffer: [1]Ast.Node.Index = undefined;
            const called = t.fullCall(&buffer, call).?.ast.fn_expr; // safe: `callAt` gives calls
            if (w.function(file, called, 0)) |known| {
                if (names.both.contains(.{ .file = known.inside.file, .node = known.node })) public = true;
            }
            if (try w.comesTo(file, call, 0)) |made_type| switch (made_type) {
                .container => |place| if (names.both.get(place)) |path| {
                    longest = .{ .path = path, .last = end };
                },
                .expression => |place| if (place.file == file or try w.isPlain(place)) {
                    plain = .{ .place = place, .last = end };
                },
            };
            while (end + 2 <= last and t.tokenTag(end + 1) == .period and t.tokenTag(end + 2) == .identifier) {
                end += 2;
                const node = try w.chainNode(file, t, first, end) orelse break;
                switch (w.resolve(file, node, 0)) {
                    .container => |place| if (names.get(place)) |path| {
                        longest = .{ .path = path, .last = end };
                    },
                    .expression => |place| if (!std.meta.eql(place, Place{ .file = file, .node = node }) and (place.file == file or try w.isPlain(place))) {
                        plain = .{ .place = place, .last = end };
                    },
                }
            }
        }
        if (longest) |found| return .{ .text = found.path, .last = found.last };
        const found = plain orelse return null;
        if (public) return null;
        return .{ .text = try w.followed(found.place, try w.span(file, t, first, found.last, &.{}, max_depth + 1), depth), .last = found.last };
    }

    /// The type at `place`, which a call of a function that is not public comes to, spelled `spelled`.
    /// What it gives a function of the project in turn is no type a caller meets: `Out(T, Decoder)`
    /// makes of `Decoder` what the project does not show.
    fn followed(w: *Walk, place: Place, spelled: []const u8, depth: usize) anyerror![]const u8 {
        const t = try w.tree(place.file);
        const outer = w.met;
        defer w.met = outer;
        var buffer: [1]Ast.Node.Index = undefined;
        if (t.fullCall(&buffer, place.node)) |call| if (w.function(place.file, call.ast.fn_expr, 0) != null) {
            w.met = .not;
        };
        return w.expressed(place, spelled, depth);
    }

    /// Whether the expression at `place` says the type it gives: names, calls and what is built of
    /// them (`?T`, `E!T`), where one that computes it (`if`, `switch`, a builtin) may be written
    /// another way and give the same.
    fn isPlain(w: *Walk, place: Place) !bool {
        const t = try w.tree(place.file);
        for (t.firstToken(place.node)..t.lastToken(place.node) + 1) |n| {
            const token: Ast.TokenIndex = @intCast(n); // safe: a token of the tree
            switch (t.tokenTag(token)) {
                .keyword_struct, .keyword_union, .keyword_enum, .keyword_opaque => return false,
                .keyword_if, .keyword_switch, .keyword_for, .keyword_while, .keyword_comptime, .keyword_catch, .keyword_orelse => return false,
                .builtin => if (!nameStart(t, token)) return false,
                else => {},
            }
        }
        return true;
    }

    /// The call of `file` whose function is what `first..last` spells.
    fn callAt(w: *Walk, file: At, t: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex) !?Ast.Node.Index {
        const ends = w.calls.get(file.file) orelse made: {
            const index = try w.a.alloc(Ast.Node.OptionalIndex, t.tokens.len);
            @memset(index, .none);
            for (0..t.nodes.len) |n| {
                const node: Ast.Node.Index = @fromBackingInt(@intCast(n)); // safe: under the tree's nodes
                var buffer: [1]Ast.Node.Index = undefined;
                const call = t.fullCall(&buffer, node) orelse continue;
                index[t.lastToken(call.ast.fn_expr)] = node.toOptional();
            }
            try w.calls.put(w.a, file.file, index);
            break :made index;
        };
        const node = ends[last].unwrap() orelse return null;
        return if (t.firstToken(node) == first) node else null;
    }

    /// The error set `file` writes from `token`, the whole of it: `error{...}`, sets merged by
    /// `||`, or either in parentheses, ending by `last`. Null where none starts there.
    fn errorSet(w: *Walk, file: At, t: *const Ast, token: Ast.TokenIndex, last: Ast.TokenIndex) !?Ast.Node.Index {
        const starts = w.sets.get(file.file) orelse made: {
            const index = try w.a.alloc(Ast.Node.OptionalIndex, t.tokens.len);
            @memset(index, .none);
            for (0..t.nodes.len) |n| {
                const node: Ast.Node.Index = @fromBackingInt(@intCast(n)); // safe: under the tree's nodes
                if (!isErrorSet(t, node)) continue;
                const first = t.firstToken(node);
                // `A || B || C` starts where `A || B` does: the longest is the whole.
                if (index[first].unwrap()) |known| if (t.lastToken(known) >= t.lastToken(node)) continue;
                index[first] = node.toOptional();
            }
            try w.sets.put(w.a, file.file, index);
            break :made index;
        };
        const node = starts[token].unwrap() orelse return null;
        return if (t.lastToken(node) <= last) node else null;
    }

    /// What an error set holds, each once and in order.
    const Held = struct {
        /// The names the package writes out.
        members: []const []const u8 = &.{},
        /// The sets it takes from elsewhere, as they are spelled (`std.fs.File.OpenError`), whose
        /// members the project does not show.
        others: []const []const u8 = &.{},
    };

    /// The error set at `node` of `file` as what it holds, however it is written: its names, listed
    /// by itself or by the package's sets it merges, then the sets of elsewhere.
    fn setText(w: *Walk, file: At, node: Ast.Node.Index, depth: usize) ![]const u8 {
        const held = try w.gather(file, node, depth);
        // It holds every other.
        for (held.others) |other| if (std.mem.eql(u8, other, "anyerror")) return other;
        const elsewhere = try std.mem.join(w.a, " || ", held.others);
        if (held.members.len == 0 and held.others.len != 0) return elsewhere;
        const listed = try w.a.print("error {{ {s} }}", .{try std.mem.join(w.a, " , ", held.members)});
        return if (held.others.len == 0) listed else w.a.print("{s} || {s}", .{ listed, elsewhere });
    }

    /// What the set at `node` holds, worked out once however many signatures name it: a package's
    /// widest set merges most of its others, and each of its functions has it.
    fn gather(w: *Walk, file: At, node: Ast.Node.Index, depth: usize) anyerror!Held {
        const place: Place = .{ .file = file, .node = node };
        if (w.held.get(place)) |known| return known;
        const t = try w.tree(file);
        const held: Held = switch (t.nodeTag(node)) {
            .error_set_decl => written: {
                var names: std.ArrayList([]const u8) = .empty;
                for (t.firstToken(node)..t.lastToken(node)) |n| {
                    const token: Ast.TokenIndex = @intCast(n); // safe: a token of the tree
                    if (t.tokenTag(token) == .identifier) try names.append(w.a, t.tokenSlice(token));
                }
                break :written .{ .members = try joined(w.a, names.items, &.{}) };
            },
            .merge_error_sets => merged: {
                const left, const right = t.nodeData(node).node_and_node;
                const one = try w.gather(file, left, depth);
                const other = try w.gather(file, right, depth);
                break :merged .{ .members = try joined(w.a, one.members, other.members), .others = try joined(w.a, one.others, other.others) };
            },
            .grouped_expression => try w.gather(file, t.nodeData(node).node_and_token[0], depth),
            else => named: {
                if (yielded(t, node)) |value| break :named try w.gather(file, value, depth);
                if (w.names != null and depth <= max_depth) switch (w.resolve(file, node, depth)) {
                    .container => {},
                    .expression => |named| if (isErrorSet(try w.tree(named.file), named.node)) break :named try w.gather(named.file, named.node, depth + 1),
                };
                const spelled = try w.a.alloc([]const u8, 1);
                spelled[0] = try w.span(file, t, t.firstToken(node), t.lastToken(node), &.{}, depth);
                break :named .{ .others = spelled };
            },
        };
        try w.held.put(w.a, place, held);
        return held;
    }

    /// The names of both lists, each once and in order.
    fn joined(a: std.mem.Allocator, one: []const []const u8, other: []const []const u8) ![]const []const u8 {
        const all = try std.mem.concat(a, []const u8, &.{ one, other });
        std.mem.sort([]const u8, all, {}, lessThan);
        var kept: usize = 0;
        for (all) |name| if (kept == 0 or !std.mem.eql(u8, all[kept - 1], name)) {
            all[kept] = name;
            kept += 1;
        };
        return all[0..kept];
    }

    /// The name `first..last` of `file` spells (`a`, `a.b.C`, `@This()`), as a signature
    /// means it: a container by the public path it is listed under, a constant by the
    /// expression it comes to, a function's parameter by its place, and anything the package
    /// does not declare as it is spelled. A type chosen by an expression that names others so
    /// chosen, or itself, is named as a container is and has a line of its own (`isApart`).
    fn canonical(w: *Walk, file: At, t: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex, depth: usize) ![]const u8 {
        const spelled = try w.span(file, t, first, last, &.{}, max_depth + 1);
        const names = w.names orelse return spelled;
        if (depth > max_depth) return spelled;
        if (t.tokenTag(first) == .builtin) {
            const place = w.enclosing(file, first) orelse return spelled;
            return names.of.get(place) orelse spelled;
        }
        const found = try w.chainNode(file, t, first, last);
        if (try w.parameter(file, t, first, found != null)) |place| {
            if (first == last) return place;
            return w.a.print("{s} {s}", .{ place, try w.span(file, t, first + 1, last, &.{}, max_depth + 1) });
        }
        const node = found orelse return spelled;
        switch (w.resolve(file, node, depth)) {
            .container => |place| {
                const written = names.get(place) orelse spelled;
                try w.keepPrivate(place, written);
                return written;
            },
            .expression => |place| {
                if (names.both.count() != 0) {
                    if (w.function(place.file, place.node, depth)) |called| if (names.both.get(.{ .file = called.inside.file, .node = called.node })) |path| return path;
                    if (try w.instance(place.file, place.node, depth)) |type_made| if (names.both.get(type_made)) |path| return path;
                }
                if (place.file == file and place.node == node) return try w.aliased(file, t, first, last, depth) orelse spelled;
                return w.expressed(place, spelled, depth);
            },
        }
    }

    /// The expression at `place`, which a type names `spelled`: written out, or by its name where it
    /// is a line of its own (`isApart`).
    fn expressed(w: *Walk, place: Place, spelled: []const u8, depth: usize) anyerror![]const u8 {
        if (w.naming) |named| {
            try named.append(w.a, place);
            return "";
        }
        if (try w.isApart(place)) {
            const written = w.names.?.get(place) orelse spelled; // safe: a name is resolved once they are known
            try w.apart.append(w.a, .{ .place = place, .name = try w.declaredName(written), .met = w.met });
            return written;
        }
        return w.whole(place, depth + 1);
    }

    /// The expression at `place` as a signature means it.
    fn whole(w: *Walk, place: Place, depth: usize) anyerror![]const u8 {
        const t = try w.tree(place.file);
        return w.span(place.file, t, t.firstToken(place.node), t.lastToken(place.node), &.{}, depth);
    }

    /// Whether the expression at `place` is a line of its own and a name wherever a type names it,
    /// as a container is: one that leads back to itself, and one with a container in it that names
    /// another such. Written out in place of its name the first has no end, and a row of the
    /// second, each naming the next in both branches of an `if`, doubles with each.
    fn isApart(w: *Walk, place: Place) anyerror!bool {
        if (w.alone.get(place)) |known| return known;
        const next = try w.leadsTo(place);
        const apart = apart: {
            if (try w.holdsContainer(place)) for (next) |each| if (try w.holdsContainer(each)) break :apart true;
            var ahead: std.array_hash_map.Auto(Place, void) = .empty;
            for (next) |each| try ahead.put(w.a, each, {});
            var at: usize = 0;
            while (at < ahead.count()) : (at += 1) for (try w.leadsTo(ahead.keys()[at])) |each| try ahead.put(w.a, each, {});
            break :apart ahead.contains(place);
        };
        try w.alone.put(w.a, place, apart);
        return apart;
    }

    /// Whether a container is written in the expression at `place`.
    fn holdsContainer(w: *Walk, place: Place) !bool {
        const t = try w.tree(place.file);
        for (t.firstToken(place.node)..t.lastToken(place.node)) |n| switch (t.tokenTag(@intCast(n))) { // safe: a token of the tree
            .keyword_struct, .keyword_union, .keyword_enum, .keyword_opaque => return true,
            else => {},
        };
        return false;
    }

    /// The expressions that the one at `place` names, as `canonical` meets them.
    fn leadsTo(w: *Walk, place: Place) anyerror![]const Place {
        if (w.leads.get(place)) |known| return known;
        var named: std.ArrayList(Place) = .empty;
        // A set worked out before would name nothing now, and one worked out now is no text.
        const held = w.held;
        w.held = .empty;
        w.naming = &named;
        defer {
            w.naming = null;
            w.held = held;
        }
        _ = try w.whole(place, 1);
        try w.leads.put(w.a, place, named.items);
        return named.items;
    }

    /// The name `first..last` of `file`, `Allocator.Error`, spelled from what its first word stands
    /// for where that is a longer name of another package's (`std.mem.Allocator`); null where it
    /// stands for none.
    fn aliased(w: *Walk, file: At, t: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex, depth: usize) !?[]const u8 {
        if (first == last) return null;
        const word = try w.chainNode(file, t, first, first) orelse return null;
        const place = switch (w.resolve(file, word, depth)) {
            .container => return null,
            .expression => |place| place,
        };
        const target = try w.tree(place.file);
        if (target.nodeTag(place.node) != .field_access and !w.isGiven(file, t, word)) return null;
        return try w.a.print("{s} {s}", .{ try w.whole(place, depth + 1), try w.span(file, t, first + 1, last, &.{}, max_depth + 1) });
    }

    /// Whether `word` of `file` is a parameter that a call followed gives something for.
    fn isGiven(w: *Walk, file: At, t: *const Ast, word: Ast.Node.Index) bool {
        const bound = w.binding(file, word, 0) orelse return false;
        const declarations = w.project.declarations(w.handle(bound.file)) catch return false;
        const declaration = declarations[@backingInt(bound.index)];
        return declaration.kind == .parameter and w.standsFor(bound.file, t, declaration.token) != null;
    }

    /// Keeps the container at `place`, which a type a caller meets names `written`, where that is
    /// no public path of it: by its name alone, wherever it is declared (`src/a.zig:Map.Entry` is `Map.Entry`).
    fn keepPrivate(w: *Walk, place: Place, written: []const u8) !void {
        const public = w.public orelse return;
        if (w.met == .not or w.naming != null) return;
        if (public.get(place)) |paths| for (paths.items) |path| if (std.mem.eql(u8, path, written)) return;
        try w.private.append(w.a, .{ .place = place, .name = try w.declaredName(written), .met = w.met });
    }

    /// The name alone of what a signature names `written`, wherever it is declared.
    fn declaredName(w: *Walk, written: []const u8) ![]const u8 {
        const from = if (std.mem.findScalarLast(u8, written, ':')) |colon| written[colon + 1 ..] else if (std.mem.endsWith(u8, written, ".zig")) std.Io.Dir.path.stem(written) else written;
        return std.mem.replaceOwned(u8, w.a, from, " ", "");
    }

    /// The function's parameter that `token` of `file` names, by its place: `#1` the first of the
    /// outermost function around it, `##1` the first of a function written inside that one, so
    /// that a parameter renamed changes no line, wherever a type names it. Null where it names
    /// none: a token that is no expression's (`used`) names one only where it declares it.
    fn parameter(w: *Walk, file: At, t: *const Ast, token: Ast.TokenIndex, used: bool) !?[]const u8 {
        const name = t.tokenSlice(token);
        const scopes = w.project.scopes(w.handle(file)) catch return null;
        const declarations = w.project.declarations(w.handle(file)) catch return null;
        var scope = w.scopeAt(file, token);
        var at = file;
        while (scope) |s| : ({
            at = w.outside(at, t, scopes[@backingInt(s)]);
            scope = scopes[@backingInt(s)].parent;
        }) {
            const index = scopes[@backingInt(s)].names.get(name) orelse continue;
            const declaration = declarations[@backingInt(index)];
            if (declaration.kind != .parameter or (!used and declaration.token != token)) return null;
            if (w.standsFor(at, t, declaration.token) != null) return null;
            var buffer: [1]Ast.Node.Index = undefined;
            const proto = t.fullFnProto(&buffer, scopes[@backingInt(s)].node) orelse return null;
            var place: usize = 1;
            var it = proto.iterate(t);
            while (it.next()) |param| : (place += 1) {
                if (param.name_token == declaration.token) break;
            } else return null;
            var level: usize = 1;
            var outer = scopes[@backingInt(s)].parent;
            at = w.outside(at, t, scopes[@backingInt(s)]);
            while (outer) |o| : (outer = scopes[@backingInt(o)].parent) {
                const beyond = w.outside(at, t, scopes[@backingInt(o)]);
                // The function a call was followed into is no function of the type it makes.
                if (scopes[@backingInt(o)].kind == .function and beyond == at) level += 1;
                at = beyond;
            }
            const marks = try w.a.alloc(u8, level);
            @memset(marks, '#');
            return try w.a.print("{s}{d}", .{ marks, place });
        }
        return null;
    }

    /// The identifier or field access of `file` spanning exactly `first..last`. Each ends at a
    /// token no other ends at (an identifier at its name, a field access at its member), so the
    /// file's are indexed by it once, where a search of every node for each name a signature
    /// spells made the surface of a package of relic's size a minute's work.
    fn chainNode(w: *Walk, file: At, t: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex) !?Ast.Node.Index {
        const ends = w.chains.get(file.file) orelse made: {
            const index = try w.a.alloc(Ast.Node.OptionalIndex, t.tokens.len);
            @memset(index, .none);
            for (t.nodes.items(.tag), 0..) |tag, n| {
                if (tag != .identifier and tag != .field_access) continue;
                const node: Ast.Node.Index = @fromBackingInt(@intCast(n));
                index[t.lastToken(node)] = node.toOptional();
            }
            // An enum's tag and a union's bare field are parsed as a type, and name nothing:
            // `enum { fast, cover }` is not the `cover` the file imports.
            for (0..t.nodes.len) |n| {
                const node: Ast.Node.Index = @fromBackingInt(@intCast(n));
                var buffer: [2]Ast.Node.Index = undefined;
                const holder = t.fullContainerDecl(&buffer, node) orelse continue;
                if (!isEnum(t, node) and !isUnion(t, node)) continue;
                for (holder.ast.members) |member| {
                    const field = t.fullContainerField(member) orelse continue;
                    if (field.ast.tuple_like) if (field.ast.type_expr.unwrap()) |tag| {
                        index[t.lastToken(tag)] = .none;
                    };
                }
            }
            try w.chains.put(w.a, file.file, index);
            break :made index;
        };
        const node = ends[last].unwrap() orelse return null;
        return if (t.firstToken(node) == first) node else null;
    }

    /// The container `@This()` at `token` of `file` names: the innermost one around it.
    fn enclosing(w: *Walk, file: At, token: Ast.TokenIndex) ?Place {
        const scopes = w.project.scopes(w.handle(file)) catch return null;
        const t = w.tree(file) catch return null;
        var scope = w.scopeAt(file, token);
        var at = file;
        while (scope) |s| : ({
            at = w.outside(at, t, scopes[@backingInt(s)]);
            scope = scopes[@backingInt(s)].parent;
        }) {
            if (s == scopes[0].id) return .{ .file = at, .node = .root };
            if (scopes[@backingInt(s)].kind == .container) return .{ .file = at, .node = scopes[@backingInt(s)].node };
        }
        return null;
    }

    /// `fn (types) return`: the prototype without its name and the names of its parameters, of a
    /// function declared in the container `inside`.
    fn signature(w: *Walk, inside: Place, t: *const Ast, proto: Ast.full.FnProto) ![]const u8 {
        const file = inside.file;
        var skipped: std.ArrayList(Ast.TokenIndex) = .empty;
        var parts: std.ArrayList(Part) = .empty;
        if (proto.name_token) |token| try skipped.append(w.a, token);
        var it = proto.iterate(t);
        while (it.next()) |param| {
            if (param.type_expr) |given| try parts.append(w.a, .{ .first = t.firstToken(given), .last = t.lastToken(given), .met = w.argument(inside, t, given) });
            const token = param.name_token orelse continue;
            if (t.tokenTag(token + 1) == .colon) {
                try skipped.append(w.a, token);
                try skipped.append(w.a, token + 1);
            }
        }
        const returned = proto.ast.return_type.unwrap() orelse return w.span(file, t, proto.ast.fn_token, proto.ast.fn_token, &.{}, 0);
        try parts.append(w.a, .{ .first = t.firstToken(returned), .last = t.lastToken(returned), .met = .read });
        const outer = w.met;
        defer {
            w.met = outer;
            w.parts = &.{};
        }
        w.parts = parts.items;
        return w.span(file, t, proto.ast.fn_token, t.lastToken(returned), skipped.items, 0);
    }

    /// How a caller meets the type `given` of a parameter of a function declared in `inside`. One
    /// of the function's own container is a value the caller has already; so is what is passed by
    /// a pointer to one, or to be written to. Any other it may write in the call.
    fn argument(w: *Walk, inside: Place, t: *const Ast, given: Ast.Node.Index) Met {
        var node = given;
        var held = false;
        while (true) {
            if (t.fullPtrType(node)) |pointer| {
                if (pointer.size == .one or pointer.const_token == null) held = true;
                node = pointer.ast.child_type;
            } else if (t.nodeTag(node) == .optional_type) {
                node = t.nodeData(node).node;
            } else break;
        }
        switch (w.reach(inside.file, node, 0) catch return .written) {
            .container => |place| if (place.file == inside.file and place.node == inside.node) return .not,
            .expression => {},
        }
        return if (held) .read else .written;
    }
};

/// The `fn` of the function whose scope `scope` is; null for any other scope.
fn functionToken(t: *const Ast, scope: glint.Scope) ?Ast.TokenIndex {
    if (scope.kind != .function) return null;
    var buffer: [1]Ast.Node.Index = undefined;
    return (t.fullFnProto(&buffer, scope.node) orelse return null).ast.fn_token;
}

/// Whether `token` starts a name: an identifier no `.` comes before, or `@This`.
fn nameStart(t: *const Ast, token: Ast.TokenIndex) bool {
    if (token > 0 and t.tokenTag(token - 1) == .period) return false;
    return switch (t.tokenTag(token)) {
        .identifier => true,
        .builtin => std.mem.eql(u8, t.tokenSlice(token), "@This"),
        else => false,
    };
}

/// The last token of the name starting at `token` (`a.b.C`; `@This()`), no further than
/// `last`; `token` itself when no name starts there.
fn chainEnd(t: *const Ast, token: Ast.TokenIndex, last: Ast.TokenIndex) Ast.TokenIndex {
    if (!nameStart(t, token)) return token;
    if (t.tokenTag(token) == .builtin) {
        if (token + 2 <= last and t.tokenTag(token + 1) == .l_paren and t.tokenTag(token + 2) == .r_paren) return token + 2;
        return token;
    }
    var end = token;
    while (end + 2 <= last and t.tokenTag(end + 1) == .period and t.tokenTag(end + 2) == .identifier) end += 2;
    return end;
}

/// Whether `node` is a name, `a` or `a.b.C`: what it stands for is declared elsewhere.
fn isName(t: *const Ast, node: Ast.Node.Index) bool {
    return t.nodeTag(node) == .identifier or t.nodeTag(node) == .field_access;
}

fn isContainer(t: *const Ast, node: Ast.Node.Index) bool {
    var buffer: [2]Ast.Node.Index = undefined;
    return t.fullContainerDecl(&buffer, node) != null;
}

fn containerKeyword(t: *const Ast, node: Ast.Node.Index) ?std.zig.Token.Tag {
    var buffer: [2]Ast.Node.Index = undefined;
    const decl = t.fullContainerDecl(&buffer, node) orelse return null;
    return t.tokenTag(decl.ast.main_token);
}

/// Whether `node` writes an error set out: its names, sets merged, or either in parentheses or
/// given by a block (`yielded`).
fn isErrorSet(t: *const Ast, node: Ast.Node.Index) bool {
    return switch (t.nodeTag(node)) {
        .error_set_decl, .merge_error_sets => true,
        .grouped_expression => isErrorSet(t, t.nodeData(node).node_and_token[0]),
        else => if (yielded(t, node)) |value| isErrorSet(t, value) else false,
    };
}

/// What the block at `node` gives where it only raises the branch quota for it, as a set merged of
/// many needs: `errors: { @setEvalBranchQuota(4000); break :errors A || B; }`. Null for any other.
fn yielded(t: *const Ast, node: Ast.Node.Index) ?Ast.Node.Index {
    var buffer: [2]Ast.Node.Index = undefined;
    const statements = t.blockStatements(&buffer, node) orelse return null;
    if (statements.len == 0) return null;
    for (statements[0 .. statements.len - 1]) |statement| {
        switch (t.nodeTag(statement)) {
            .builtin_call_two, .builtin_call_two_comma => {},
            else => return null,
        }
        if (!std.mem.eql(u8, t.tokenSlice(t.nodeMainToken(statement)), "@setEvalBranchQuota")) return null;
    }
    const end = statements[statements.len - 1];
    if (t.nodeTag(end) != .@"break") return null;
    return t.nodeData(end).opt_token_and_opt_node[1].unwrap();
}

fn isEnum(t: *const Ast, node: Ast.Node.Index) bool {
    return containerKeyword(t, node) == .keyword_enum;
}

fn isUnion(t: *const Ast, node: Ast.Node.Index) bool {
    return containerKeyword(t, node) == .keyword_union;
}

fn isStruct(t: *const Ast, node: Ast.Node.Index) bool {
    return containerKeyword(t, node) == .keyword_struct;
}

/// An enum over an integer it names, `enum(u8)`: one whose tags have numbers a consumer uses.
fn hasNumbers(t: *const Ast, node: Ast.Node.Index) bool {
    var buffer: [2]Ast.Node.Index = undefined;
    const decl = t.fullContainerDecl(&buffer, node) orelse return false;
    return t.tokenTag(decl.ast.main_token) == .keyword_enum and decl.ast.arg != .none;
}

/// An `extern` or a `packed` struct, laid out in its fields' order.
fn hasLayout(t: *const Ast, node: Ast.Node.Index) bool {
    var buffer: [2]Ast.Node.Index = undefined;
    const decl = t.fullContainerDecl(&buffer, node) orelse return false;
    return t.tokenTag(decl.ast.main_token) == .keyword_struct and decl.layout_token != null;
}

/// A union with a tag, `union(enum)` or `union(Tag)`: one a switch takes.
fn isTagged(t: *const Ast, node: Ast.Node.Index) bool {
    var buffer: [2]Ast.Node.Index = undefined;
    const decl = t.fullContainerDecl(&buffer, node) orelse return false;
    return t.tokenTag(decl.ast.main_token) == .keyword_union and (decl.ast.enum_token != null or decl.ast.arg != .none);
}

/// A literal whose value is not part of the surface: a number, a string, a character, `true`.
fn isLiteral(t: *const Ast, node: Ast.Node.Index) bool {
    return switch (t.nodeTag(node)) {
        .number_literal, .string_literal, .multiline_string_literal, .char_literal, .enum_literal => true,
        .identifier => {
            const name = t.tokenSlice(t.nodeMainToken(node));
            return std.mem.eql(u8, name, "true") or std.mem.eql(u8, name, "false") or std.mem.eql(u8, name, "null");
        },
        else => false,
    };
}

// Tests ------------------------------------------------------------------

pub const Files = struct {
    entries: []const struct { []const u8, []const u8 },

    pub fn read(files: Files, a: std.mem.Allocator, path: []const u8) !?[]const u8 {
        for (files.entries) |entry| if (std.mem.eql(u8, entry[0], path)) return try a.dupe(u8, entry[1]);
        return null;
    }
};

fn surfaceOf(a: std.mem.Allocator, entries: []const struct { []const u8, []const u8 }) ![]const []const u8 {
    const files: Files = .{ .entries = entries };
    return list(a, std.testing.allocator, std.testing.io, &.{.{ .name = "pkg", .root = "src/root.zig" }}, files, Known{});
}

/// The surface of `entries` built as `build` binds its modules.
fn surfaceIn(a: std.mem.Allocator, entries: []const struct { []const u8, []const u8 }, build: assembly.Build) ![]const []const u8 {
    const files: Files = .{ .entries = entries };
    return list(a, std.testing.allocator, std.testing.io, &.{.{ .name = "pkg", .root = "src/root.zig" }}, files, Known{ .build = build });
}

test "a surface that imports no module never asks for the build's modules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Unconfigurable = struct {
        pub fn get(_: @This()) !assembly.Build {
            return error.BuildNotConfigured;
        }
    };
    const files: Files = .{ .entries = &.{ .{ "src/root.zig", "const std = @import(\"std\");\npub const inner = @import(\"inner.zig\");\n" }, .{ "src/inner.zig", "pub const limit: u32 = 1;\n" } } };
    const lines = try list(arena.allocator(), std.testing.allocator, std.testing.io, &.{.{ .name = "pkg", .root = "src/root.zig" }}, files, Unconfigurable{});
    try std.testing.expect(lines.len != 0);
    const facade: Files = .{ .entries = &.{.{ "src/root.zig", "pub const archive = @import(\"pkg_core\").archive;\n" }} };
    try std.testing.expectError(error.BuildNotConfigured, list(arena.allocator(), std.testing.allocator, std.testing.io, &.{.{ .name = "pkg", .root = "src/root.zig" }}, facade, Unconfigurable{}));
}

/// The package's module, which imports `pkg_core`, a module of its own at src/core/root.zig, and
/// `dep`, another package's module.
const facade_build: assembly.Build = .{ .modules = &.{
    .{ .root = "src/root.zig", .imports = &.{ .{ .name = "pkg_core", .module = 1 }, .{ .name = "dep", .module = 2 } } },
    .{ .root = "src/core/root.zig", .imports = &.{} },
    .{ .root = "zig-pkg/dep/src/dep.zig", .imports = &.{} },
} };

const core_files = .{
    .{ "src/core/root.zig", "pub const archive = @import(\"archive.zig\");\n" },
    .{ "src/core/archive.zig", "pub const Archive = struct { path: []const u8, pub fn open(path: []const u8) Archive { return .{ .path = path }; } };\npub const limit: u32 = 8;\n" },
    .{ "zig-pkg/dep/src/dep.zig", "pub const Dep = struct { x: u8 };\n" },
};

test "a facade's alias through a module of the package's own lists what the module declares, as a relative import does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const direct = try surfaceIn(a, &(.{.{ "src/root.zig", "const core = @import(\"core/root.zig\");\npub const archive = core.archive;\n" }} ++ core_files), facade_build);
    const aliased = try surfaceIn(a, &(.{.{ "src/root.zig", "const core = @import(\"pkg_core\");\npub const archive = core.archive;\n" }} ++ core_files), facade_build);
    try std.testing.expectEqual(direct.len, aliased.len);
    for (direct, aliased) |one, other| try std.testing.expectEqualStrings(one, other);
    var open = false;
    for (aliased) |line| open = open or std.mem.startsWith(u8, line, "pkg.archive.Archive.open");
    try std.testing.expect(open);
    // Without the build's bindings the module is a name, and its declarations no part of the list.
    for (try surfaceIn(a, &(.{.{ "src/root.zig", "const core = @import(\"pkg_core\");\npub const archive = core.archive;\n" }} ++ core_files), .{})) |line| {
        try std.testing.expect(!std.mem.startsWith(u8, line, "pkg.archive.Archive"));
    }
}

test "a re-export of a module of the package's own lists what it declares; another package's module stays a line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const direct = try surfaceIn(a, &(.{.{ "src/root.zig", "pub const archive = @import(\"core/root.zig\").archive;\n" }} ++ core_files), facade_build);
    const exported = try surfaceIn(a, &(.{.{ "src/root.zig", "pub const archive = @import(\"pkg_core\").archive;\npub const Dep = @import(\"dep\").Dep;\n" }} ++ core_files), facade_build);
    var dep_lines: usize = 0;
    for (exported) |line| {
        if (std.mem.startsWith(u8, line, "pkg.Dep")) {
            dep_lines += 1;
            continue;
        }
        for (direct) |one| {
            if (std.mem.eql(u8, one, line)) break;
        } else return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(direct.len, exported.len - dep_lines);
    // The other package's struct is not listed member by member.
    for (exported) |line| try std.testing.expect(!std.mem.startsWith(u8, line, "pkg.Dep.x"));
}

test "a module read where a release had its root binds what the build binds in it where its root is now" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = "const core = @import(\"pkg_core\");\npub const archive = core.archive;\n";
    const now = try surfaceIn(a, &(.{.{ "src/root.zig", root }} ++ core_files), facade_build);
    const before: Files = .{ .entries = &(.{.{ "src/pkg/root.zig", root }} ++ core_files) };
    const moved: Module = .{ .name = "pkg", .root = "src/pkg/root.zig", .built = "src/root.zig" };
    const then = try list(a, std.testing.allocator, std.testing.io, &.{moved}, before, Known{ .build = facade_build });
    try std.testing.expectEqual(now.len, then.len);
    for (now, then) |one, other| try std.testing.expectEqualStrings(one, other);
}

test "a module a build step makes is no file: none is looked for, and a re-export of it stays a line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Windows = struct {
        files: Files,

        /// As Windows reads: a name with `<` in it is refused, never a file that is not there.
        pub fn read(from: @This(), a: std.mem.Allocator, path: []const u8) !?[]const u8 {
            if (std.mem.findScalar(u8, path, '<') != null) return error.Unexpected;
            return from.files.read(a, path);
        }
    };
    const reader: Windows = .{ .files = .{ .entries = &.{.{ "src/root.zig", "const header = @import(\"pkg_h\");\npub const Item = header.pkg_item;\n" }} } };
    const build: assembly.Build = .{ .modules = &.{
        .{ .root = "src/root.zig", .imports = &.{.{ .name = "pkg_h", .module = 1 }} },
        .{ .root = null, .imports = &.{} },
    } };
    const lines = try list(arena.allocator(), std.testing.allocator, std.testing.io, &.{.{ .name = "pkg", .root = "src/root.zig" }}, reader, Known{ .build = build });
    try std.testing.expectEqual(1, lines.len);
    try std.testing.expect(std.mem.startsWith(u8, lines[0], "pkg.Item"));
}

test "a cancel while glint builds the surface's project ends the list with Canceled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Canceled = @import("shakedown").Layer(u8, .{
        .checkCancel = struct {
            fn checkCancel(_: ?*anyopaque) std.Io.Cancelable!void {
                return error.Canceled;
            }
        }.checkCancel,
    });
    var canceled: Canceled = .init(std.testing.io, 0);
    const files: Files = .{ .entries = &.{.{ "src/root.zig", "pub const limit = 64;\n" }} };
    try std.testing.expectError(error.Canceled, list(arena.allocator(), std.testing.allocator, canceled.io(), &.{.{ .name = "pkg", .root = "src/root.zig" }}, files, Known{}));
}

test "the surface lists public declarations through files, aliases and containers, and nothing private" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try surfaceOf(a, &.{
        .{
            "src/root.zig",
            \\//! The root.
            \\pub const Map = @import("map.zig");
            \\pub const Alias = Hidden;
            \\pub const limit = 64;
            \\pub const std = @import("std");
            \\const Hidden = struct {
            \\    a: u8,
            \\    b: u16 = 0,
            \\    pub fn get(self: Hidden, index: usize) u8 { _ = index; return self.a; }
            \\    fn private() void {}
            \\};
            \\fn helper() void {}
        },
        .{
            "src/map.zig",
            \\/// A kind.
            \\pub const Kind = enum { one, two };
            \\pub fn put(key: []const u8, value: u32) !void { _ = key; _ = value; }
            \\const secret = 1;
        },
    });
    const expected = [_][]const u8{
        "pkg.Alias const struct",
        "pkg.Alias requires: a",
        "pkg.Alias.a field: u8",
        "pkg.Alias.b field: u16",
        "pkg.Alias.get fn ( pkg.Alias , usize ) u8",
        "pkg.Map const struct",
        "pkg.Map.Kind const enum",
        "pkg.Map.Kind exhaustive: one, two",
        "pkg.Map.Kind.one tag",
        "pkg.Map.Kind.two tag",
        "pkg.Map.put fn ( [ ] const u8 , u32 ) ! void",
        "pkg.limit const",
        "pkg.limit value = 64",
        "pkg.std const = @import ( \"std\" )",
    };
    try std.testing.expectEqualStrings(try std.mem.join(a, "\n", &expected), try std.mem.join(a, "\n", lines));
}

test "a removed declaration, a changed signature and a new required field are removed lines; an addition is not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try surfaceOf(a, &.{.{
        "src/root.zig",
        \\pub const Options = struct { size: usize = 1 };
        \\pub fn run(options: Options) void { _ = options; }
        \\pub fn gone() void {}
    }});
    // Only layout, comments and parameter names moved: the same surface.
    const same = try surfaceOf(a, &.{.{
        "src/root.zig",
        \\/// Options.
        \\pub const Options = struct {
        \\    size: usize = 2,
        \\};
        \\pub fn run(given: Options) void {
        \\    _ = given;
        \\}
        \\pub fn gone() void {}
    }});
    try std.testing.expectEqual(0, (try removed(a, before, same)).len);
    // An addition alone removes nothing.
    const more = try surfaceOf(a, &.{.{
        "src/root.zig",
        \\pub const Options = struct { size: usize = 1, depth: u8 = 0 };
        \\pub fn run(options: Options) void { _ = options; }
        \\pub fn gone() void {}
        \\pub fn more() void {}
    }});
    try std.testing.expectEqual(0, (try removed(a, before, more)).len);
    const broken = try surfaceOf(a, &.{.{
        "src/root.zig",
        \\pub const Options = struct { size: usize = 1, depth: u8 };
        \\pub fn run(options: Options, extra: bool) void { _ = options; _ = extra; }
    }});
    const gone = try removed(a, before, broken);
    const expected = [_][]const u8{ "pkg.Options requires: ", "pkg.gone fn ( ) void", "pkg.run fn ( pkg.Options ) void" };
    try std.testing.expectEqualStrings(try std.mem.join(a, "\n", &expected), try std.mem.join(a, "\n", gone));
}

test "a parameter renamed changes no line, an anytype's and one other types name among them; a type that names another parameter does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try surfaceOf(a, &.{.{
        "src/root.zig",
        \\pub fn write(writer: anytype, bytes: []const u8) @TypeOf(writer).Error!void { _ = bytes; }
        \\pub fn find(comptime T: type, comptime U: type, in: []const T, visit: *const fn (item: T) U) ?T { _ = in; _ = visit; return null; }
        \\pub fn List(comptime T: type) type {
        \\    return struct {
        \\        items: []T,
        \\        pub fn map(self: @This(), comptime R: type, each: *const fn (T) R) []R { _ = self; _ = each; return &.{}; }
        \\    };
        \\}
    }});
    const renamed = try surfaceOf(a, &.{.{
        "src/root.zig",
        \\pub fn write(w: anytype, text: []const u8) @TypeOf(w).Error!void { _ = text; }
        \\pub fn find(comptime Item: type, comptime Result: type, list_of: []const Item, call: *const fn (given: Item) Result) ?Item { _ = list_of; _ = call; return null; }
        \\pub fn List(comptime Element: type) type {
        \\    return struct {
        \\        const Slice = []Element;
        \\        items: Slice,
        \\        pub fn map(self: @This(), comptime To: type, each: *const fn (Element) To) []To { _ = self; _ = each; return &.{}; }
        \\    };
        \\}
    }});
    try std.testing.expectEqualStrings(try std.mem.join(a, "\n", before), try std.mem.join(a, "\n", renamed));
    const expected = [_][]const u8{
        "pkg.List fn ( comptime type ) type",
        "pkg.List() requires: items",
        "pkg.List().items field: [ ] #1",
        "pkg.List().map fn ( pkg.List() , comptime type , * const fn ( #1 ) ##2 ) [ ] ##2",
        "pkg.find fn ( comptime type , comptime type , [ ] const #1 , * const fn ( ##1 : #1 ) #2 ) ? #1",
        "pkg.write fn ( anytype , [ ] const u8 ) @TypeOf ( #1 ) . Error ! void",
    };
    try std.testing.expectEqualStrings(try std.mem.join(a, "\n", &expected), try std.mem.join(a, "\n", before));
    // `find` answers its second parameter's type and not its first's: another signature.
    const changed = try surfaceOf(a, &.{.{
        "src/root.zig",
        \\pub fn find(comptime T: type, comptime U: type, in: []const T, visit: *const fn (item: T) U) ?U { _ = in; _ = visit; return null; }
    }});
    var gone = false;
    for (try removed(a, before, changed)) |line| gone = gone or std.mem.startsWith(u8, line, "pkg.find ");
    try std.testing.expect(gone);
}

test "the members of a type a function makes are listed under its call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try surfaceOf(a, &.{.{
        "src/root.zig",
        \\pub fn List(comptime T: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        items: []T,
        \\        pub fn append(self: *Self, item: T) void { _ = self; _ = item; }
        \\    };
        \\}
    }});
    const expected = [_][]const u8{
        "pkg.List fn ( comptime type ) type",
        "pkg.List() requires: items",
        "pkg.List().append fn ( * pkg.List() , #1 ) void",
        "pkg.List().items field: [ ] #1",
    };
    try std.testing.expectEqualStrings(try std.mem.join(a, "\n", &expected), try std.mem.join(a, "\n", lines));
}

test "an import outside the package and a container that reaches itself end the walk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try surfaceOf(a, &.{.{
        "src/root.zig",
        \\pub const Self = @This();
        \\pub const Again = @import("root.zig");
        \\pub const Outside = @import("../../elsewhere.zig");
    }});
    try std.testing.expect(lines.len >= 3);
}

test "a shorter alias added or taken away, and a private type made public, change no declaration that names the type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nested =
        \\pub const map = struct { pub const Options = struct { size: usize = 1, pub fn of(size: usize) Options { return .{ .size = size }; } }; };
        \\pub fn run(options: map.Options) map.Options { return options; }
        \\pub fn hold(hidden: Hidden) void { _ = hidden; }
        \\
    ;
    const plain = nested ++ "const Hidden = struct { a: u8 };\n";
    const aliased = nested ++ "const Hidden = struct { a: u8 };\npub const O = map.Options;\n";
    // The listing alone names the type by the shorter path, which is what the comparison must not trip on.
    const listed = try surfaceOf(a, &.{.{ "src/root.zig", aliased }});
    for (listed) |line| {
        if (std.mem.eql(u8, line, "pkg.run fn ( pkg.O ) pkg.O")) break;
    } else return error.TestUnexpectedResult;

    const alias_added = try compared(a, plain, aliased);
    try std.testing.expectEqual(0, alias_added.removed.len);
    for (alias_added.added) |line| try std.testing.expect(std.mem.startsWith(u8, line, "pkg.O"));
    // Taken away, only the alias and its own members are gone.
    const alias_gone = try compared(a, aliased, plain);
    try std.testing.expect(alias_gone.removed.len != 0);
    for (alias_gone.removed) |line| try std.testing.expect(std.mem.startsWith(u8, line, "pkg.O"));
    try std.testing.expectEqual(0, alias_gone.added.len);

    const published = try compared(a, plain, nested ++ "pub const Hidden = struct { a: u8 };\n");
    try std.testing.expectEqual(0, published.removed.len);
    for (published.added) |line| try std.testing.expect(std.mem.startsWith(u8, line, "pkg.Hidden"));
    // The name kept over another type is a change still, its old type private or public.
    const swapped = try compared(a, plain, nested ++ "const Hidden = Other;\npub const Other = struct { b: u8 };\n");
    try std.testing.expectEqualStrings("pkg.hold fn ( Hidden ) void", try std.mem.join(a, "\n", swapped.removed));
}

test "a private type no caller meets any more is no removed line of its own, and one that lost its fields is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // shakedown 0.9.0 took away the functions that took a type no caller could name, and its CHANGELOG names them.
    const types = "const Unit = struct { sector: ?u64, record: usize, at: At };\nconst At = struct { n: u8 };\n";
    const run = "pub fn run() void {}\n";
    const before = run ++ types ++ "pub fn read(unit: Unit) void { _ = unit; }\n";
    const gone = try compared(a, before, run ++ types);
    try std.testing.expectEqualStrings("pkg.read fn ( src/root.zig:Unit ) void", try std.mem.join(a, "\n", gone.removed));
    // Still given to a caller by another function, it is asked for no field, and those read are kept.
    const next = "pub fn next() Unit { return undefined; }\n";
    const given = try compared(a, before ++ next, run ++ types ++ next);
    try std.testing.expectEqualStrings("pkg.read fn ( src/root.zig:Unit ) void", try std.mem.join(a, "\n", given.removed));
    const less = try compared(a, before ++ next, run ++ "const Unit = struct { sector: ?u64 };\n" ++ next);
    try std.testing.expectEqualStrings("pkg.read fn ( src/root.zig:Unit ) void\nprivate.Unit.at field: At\nprivate.Unit.record field: usize", try std.mem.join(a, "\n", less.removed));
    // A result that lost its every field has no line left, and who read one breaks.
    const empty = try compared(a, run ++ types ++ next, run ++ "const Unit = struct {};\n" ++ next);
    try std.testing.expectEqualStrings("private.Unit.at field: At\nprivate.Unit.record field: usize\nprivate.Unit.sector field: ? u64", try std.mem.join(a, "\n", empty.removed));
}

test "a private type a public signature names is listed by its fields, so a new required one is a break and a default is not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const open = "pub fn open(o: Options) void { _ = o; }\n";
    const before = open ++ "const Inner = struct { n: u8 = 0 };\nconst Options = struct { path: []const u8, inner: Inner = .{} };\n";
    const required = try compared(a, before, open ++ "const Inner = struct { n: u8 = 0 };\nconst Options = struct { path: []const u8, mode: u8, inner: Inner = .{} };\n");
    try std.testing.expectEqualStrings("private.Options requires: path", try std.mem.join(a, "\n", required.removed));
    const given = try compared(a, before, open ++ "const Inner = struct { n: u8 = 0 };\nconst Options = struct { path: []const u8, mode: u8 = 1, inner: Inner = .{} };\n");
    try std.testing.expectEqual(0, given.removed.len);
    // One that a listed one's field names, in turn.
    const inside = try compared(a, before, open ++ "const Inner = struct { n: u16 = 0 };\nconst Options = struct { path: []const u8, inner: Inner = .{} };\n");
    try std.testing.expectEqualStrings("private.Inner.n field: u8", try std.mem.join(a, "\n", inside.removed));
    // A private type no signature names is no part of the surface.
    for (try surfaceOf(a, &.{.{ "src/root.zig", "const Own = struct { a: u8 };\npub const x = 1;\n" }})) |line| try std.testing.expect(!std.mem.startsWith(u8, line, "private."));
}

test "a public type's own state is no part of the surface, a result is read by its fields, and what is both given and asked for is listed as asked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // warp 0.5.3 took a field out of what its brotli compressor's state holds: no caller names it.
    const coder = "pub const Coder = struct {\n    state: State,\n    pub fn run(c: *Coder, other: Coder) void { _ = c; _ = other; }\n};\n";
    const inner = try compared(a, coder ++ "const State = struct { hasher: Hasher };\nconst Hasher = struct { bits: u8 };\n", coder ++ "const State = struct { table: []u8 };\n");
    try std.testing.expectEqual(0, inner.removed.len);
    try std.testing.expectEqual(0, inner.added.len);
    // A result: a field gone breaks who reads it, one more asks nothing of anybody, and what its
    // own state is stays its own.
    const stat = "pub fn stat() ?Stat { return null; }\n";
    const before = stat ++ "const Stat = struct { size: u64, from: State };\nconst State = struct { a: u8 };\n";
    const more = try compared(a, before, stat ++ "const Stat = struct { size: u64, from: State, blocks: u64 };\nconst State = struct { b: u8 };\n");
    try std.testing.expectEqual(0, more.removed.len);
    try std.testing.expectEqualStrings("private.Stat.blocks field: u64", try std.mem.join(a, "\n", more.added));
    const less = try compared(a, before, stat ++ "const Stat = struct { from: State };\nconst State = struct { a: u8 };\n");
    try std.testing.expectEqualStrings("private.Stat.size field: u64", try std.mem.join(a, "\n", less.removed));
    // Both a result and an argument: the literal a caller writes of it is asked for a new field.
    const both = "pub fn defaults() Options { return .{ .path = \"\" }; }\npub fn open(all: []const Options) void { _ = all; }\n";
    const asked = try compared(a, both ++ "const Options = struct { path: []const u8 };\n", both ++ "const Options = struct { path: []const u8, mode: u8 };\n");
    try std.testing.expectEqualStrings("private.Options requires: path", try std.mem.join(a, "\n", asked.removed));
}

test "a function a constant gives another name is listed as the function, by whatever private name it is reached" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // airlock's `pub const syncMapped = platform.syncMapped;`, whose parameters changed unseen.
    const plain = "pub const open = impl.open;\npub const List = impl.List;\nconst impl = struct {\n";
    const list_of = "pub fn List(comptime T: type) type { return struct { items: []T, pub fn len(l: @This()) usize { return l.items.len; } }; }\n};\n";
    const before = plain ++ "pub fn open(a: u8) void { _ = a; }\n" ++ list_of;
    const more = try compared(a, before, plain ++ "pub fn open(a: u8, b: u8) void { _ = a; _ = b; }\n" ++ list_of);
    try std.testing.expectEqualStrings("pkg.open fn ( u8 ) void", try std.mem.join(a, "\n", more.removed));
    try std.testing.expectEqualStrings("pkg.open fn ( u8 , u8 ) void", try std.mem.join(a, "\n", more.added));
    const less = try compared(a, before, plain ++ "pub fn open(a: u8) void { _ = a; }\npub fn List(comptime T: type) type { return struct { items: []T }; }\n};\n");
    try std.testing.expectEqualStrings("pkg.List().len fn ( pkg.List() ) usize", try std.mem.join(a, "\n", less.removed));
    // The private name it is reached by is nothing a consumer sees, nor is where it is declared.
    const renamed = try compared(a, before, "pub const open = other.open;\npub const List = other.List;\nconst other = struct {\npub fn open(a: u8) void { _ = a; }\n" ++ list_of);
    try std.testing.expectEqual(0, renamed.removed.len);
    try std.testing.expectEqual(0, renamed.added.len);
    const in_place = try compared(a, "const Own = struct { pub fn open(a: u8) void { _ = a; } };\npub const open = Own.open;\n", "pub fn open(a: u8) void { _ = a; }\n");
    try std.testing.expectEqual(0, in_place.removed.len);
    try std.testing.expectEqual(0, in_place.added.len);
}

test "a declaration moved into a function that types share is the one it was" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // strand's formats: `parse` and its errors, written out in each and then made for each.
    const outside =
        \\pub const json = struct {
        \\    pub const Options = struct { depth: usize = 8 };
        \\
    ;
    const second =
        \\pub const cbor = struct {
        \\    pub const Options = struct { strict: bool = false };
        \\
    ;
    const shared =
        \\pub fn Parsed(comptime T: type) type { return struct { value: T }; }
        \\const owner = struct { const Parsed = @import("root.zig").Parsed; };
        \\
    ;
    const spelled_out =
        \\    pub fn Error(comptime T: type) type { return error{Bad} || T.Error; }
        \\    pub fn parse(comptime T: type, input: []const u8, options: Options) Error(T)!Parsed(T) { _ = input; _ = options; unreachable; }
        \\};
        \\
    ;
    const given =
        \\    const Calls = Shared(struct { const Wire = Options; });
        \\    pub const Error = Calls.Error;
        \\    pub const parse = Calls.parse;
        \\};
        \\
    ;
    const calls =
        \\fn Shared(comptime Format: type) type {
        \\    return struct {
        \\        const Settings = Format.Wire;
        \\        pub fn Error(comptime T: type) type { return error{Bad} || T.Error; }
        \\        pub fn parse(comptime T: type, input: []const u8, settings: Settings) Error(T)!owner.Parsed(T) { _ = input; _ = settings; unreachable; }
        \\    };
        \\}
        \\
    ;
    const before = shared ++ outside ++ spelled_out ++ second ++ spelled_out;
    const after = shared ++ outside ++ given ++ second ++ given ++ calls;
    for ([_]Change{ try compared(a, before, after), try compared(a, after, before) }) |change| {
        try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", change.removed));
        try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", change.added));
    }
    // One more parameter there is a change of both.
    const wider = try std.mem.replaceOwned(u8, a, after, "input: []const u8, settings", "input: []const u8, more: u8, settings");
    const changed = try compared(a, after, wider);
    try std.testing.expectEqualStrings(
        \\pkg.cbor.parse fn ( comptime type , [ ] const u8 , pkg.cbor.Options ) pkg.cbor.Error ( #1 ) ! pkg.Parsed ( #1 )
        \\pkg.json.parse fn ( comptime type , [ ] const u8 , pkg.json.Options ) pkg.json.Error ( #1 ) ! pkg.Parsed ( #1 )
    , try std.mem.join(a, "\n", changed.removed));
}

test "a container that a private function makes of a type's own rules is the one written out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // xenoglyph's `word.Iterator` and `sentence.Iterator`.
    const written =
        \\pub const Iterator = struct {
        \\    bytes: []const u8,
        \\    at: usize = 0,
        \\    pub fn init(bytes: []const u8) Iterator { return .{ .bytes = bytes }; }
        \\    pub fn next(it: *Iterator) ?Span { _ = it; return null; }
        \\};
        \\
    ;
    const uses =
        \\pub const Span = struct { start: usize };
        \\pub fn iterate(bytes: []const u8) Iterator { return .init(bytes); }
        \\
    ;
    const made =
        \\pub const Iterator = Segments(struct { pub const endOf = end; });
        \\fn end(at: usize) usize { return at; }
        \\fn Segments(comptime Rules: type) type {
        \\    return struct {
        \\        bytes: []const u8,
        \\        at: usize = 0,
        \\        const Self = @This();
        \\        pub fn init(bytes: []const u8) Self { return .{ .bytes = bytes }; }
        \\        pub fn next(it: *Segments(Rules)) ?Span { it.at = Rules.endOf(it.at); return null; }
        \\    };
        \\}
        \\
    ;
    for ([_]Change{ try compared(a, uses ++ written, uses ++ made), try compared(a, uses ++ made, uses ++ written) }) |change| {
        try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", change.removed));
        try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", change.added));
    }
    const less = try compared(a, uses ++ made, try std.mem.replaceOwned(u8, a, uses ++ made, "pub fn init", "fn init"));
    try std.testing.expectEqualStrings("pkg.Iterator.init fn ( [ ] const u8 ) pkg.Iterator", try std.mem.join(a, "\n", less.removed));
}

test "a type a call makes is named alike however the call is written, and a parameter as what it is given" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lists =
        \\pub fn List(comptime Item: type, comptime size: usize) type {
        \\    return struct {
        \\        pub const Node = struct { item: Item };
        \\        items: [size]Item,
        \\        pub fn map(list: @This(), comptime To: type, each: *const fn (Item) To) [size]To { _ = list; _ = each; unreachable; }
        \\    };
        \\}
        \\const Text = []const u8;
        \\
    ;
    const named = lists ++
        \\pub const Names = List(Text, 4);
        \\pub fn first(names: Names) Names.Node { _ = names; unreachable; }
        \\pub fn other(list: List(u8, 2)) void { _ = list; }
        \\
    ;
    const lines = try surfaceOf(a, &.{.{ "src/root.zig", named }});
    for ([_][]const u8{
        "pkg.Names.items field: [ 4 ] [ ] const u8",
        "pkg.Names.Node.item field: [ ] const u8",
        "pkg.Names.map fn ( pkg.Names , comptime type , * const fn ( [ ] const u8 ) #2 ) [ 4 ] #2",
        "pkg.first fn ( pkg.Names ) pkg.Names.Node",
        "pkg.other fn ( pkg.List ( u8 , 2 ) ) void",
    }) |expected| {
        for (lines) |line| {
            if (std.mem.eql(u8, line, expected)) break;
        } else {
            std.debug.print("no line {s} in\n{s}\n", .{ expected, try std.mem.join(a, "\n", lines) });
            return error.TestUnexpectedResult;
        }
    }
    const respelled = try compared(a, named, lists ++
        \\pub const Names = List([]const u8, 4);
        \\pub fn first(names: List(Text, 4)) List([]const u8, 4).Node { _ = names; unreachable; }
        \\const Own = List;
        \\pub fn other(list: Own(u8, 2)) void { _ = list; }
        \\
    );
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", respelled.removed));
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", respelled.added));
    // A name given to a type a signature spells by its call changes no line of the signature.
    const aliased = try compared(a, named, named ++ "pub const Pair = List(u8, 2);\n");
    try std.testing.expectEqual(0, aliased.removed.len);
    for (aliased.added) |line| try std.testing.expect(std.mem.startsWith(u8, line, "pkg.Pair"));
}

test "a type written by a private function is the one it comes to: another spelling is no change, another type is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // strand's `yaml.parseLeakySeeded`, before and after its calls were written once for every format.
    const core =
        \\pub fn Out(comptime T: type, comptime Reader: type) type { return if (@hasDecl(Reader, "Made")) Reader.Made else T; }
        \\pub fn Seeded(comptime Seed: type) type { return struct { seed: Seed }; }
        \\const Decoder = struct { at: usize = 0, pub fn next(d: *Decoder) u8 { _ = d; return 0; } };
        \\
    ;
    const apart = core ++
        \\fn Decode(comptime T: type, comptime root: enum { document, stream }) type {
        \\    return struct { pub const Made = Out(T, Decoder); const whole = root == .document; };
        \\}
        \\pub fn parse(seed: anytype, input: []const u8) error{Syntax}!Decode(Seeded(@TypeOf(seed)), .document).Made { _ = input; unreachable; }
        \\
    ;
    const shared = core ++
        \\const Wire = struct { pub const Reader = Decoder; };
        \\fn Calls(comptime Format: type) type {
        \\    return struct {
        \\        const Reader = Format.Reader;
        \\        fn Decode(comptime T: type) type { return struct { const Made = Out(T, Reader); }; }
        \\        pub fn parse(seed: anytype, input: []const u8) error{Syntax}!Decode(Seeded(@TypeOf(seed))).Made { _ = input; unreachable; }
        \\    };
        \\}
        \\pub const parse = Calls(Wire).parse;
        \\
    ;
    for ([_]Change{ try compared(a, apart, shared), try compared(a, shared, apart) }) |change| {
        try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", change.removed));
        try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", change.added));
    }
    // The decoder is no type a caller meets: its own members are no part of the surface.
    try std.testing.expectEqual(0, (try compared(a, shared, try std.mem.replaceOwned(u8, a, shared, "at: usize = 0", "line: usize"))).removed.len);
    // Another type made is a change, though no word of the public function is another.
    for ([_][]const u8{ apart, shared }) |text| {
        const other = try compared(a, text, try std.mem.replaceOwned(u8, a, text, "Made = Out(T,", "Made = Out(?T,"));
        try std.testing.expectEqual(1, other.removed.len);
        try std.testing.expect(std.mem.startsWith(u8, other.removed[0], "pkg.parse fn ( anytype , [ ] const u8 ) error { Syntax } ! pkg.Out ( pkg.Seeded ( @TypeOf ( #1 ) ) ,"));
    }

    // What a private function returns without a container, and what it is given.
    const plain =
        \\fn Found(comptime T: type) type { return ?[]const T; }
        \\fn Same(comptime T: type) type { return struct { pub const Item = T; }; }
        \\pub fn find(text: []const u8) Found(u8) { _ = text; return null; }
        \\pub fn same(item: anytype) Same(@TypeOf(item)).Item { return item; }
        \\
    ;
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", (try compared(a, plain,
        \\pub fn find(text: []const u8) ?[]const u8 { _ = text; return null; }
        \\pub fn same(item: anytype) @TypeOf(item) { return item; }
        \\
    )).removed));
    const wider = try compared(a, plain, try std.mem.replaceOwned(u8, a, plain, "return ?[]const T", "return ?[]T"));
    try std.testing.expectEqualStrings("pkg.find fn ( [ ] const u8 ) ? [ ] const u8", try std.mem.join(a, "\n", wider.removed));

    // One that computes its type is named by the call: the source does not say what it comes to, and another call is told.
    const computed =
        \\fn Chosen(comptime T: type) type { return if (T == u8) u16 else T; }
        \\pub fn widen(value: u8) Chosen(u8) { return value; }
        \\
    ;
    const renamed = try compared(a, computed, try std.mem.replaceOwned(u8, a, computed, "Chosen", "Wider"));
    try std.testing.expectEqualStrings("pkg.widen fn ( u8 ) Chosen ( u8 )", try std.mem.join(a, "\n", renamed.removed));

    // A public function is a name a caller can write, and stays one.
    const public = try surfaceOf(a, &.{.{ "src/root.zig", "pub fn Found(comptime T: type) type { return ?T; }\npub fn find() Found(u8) { return null; }\n" }});
    try std.testing.expectEqualStrings("pkg.find fn ( ) pkg.Found ( u8 )", for (public) |line| {
        if (std.mem.startsWith(u8, line, "pkg.find ")) break line;
    } else "");
}

test "a type whose function makes it of itself ends the walk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try surfaceOf(a, &.{.{
        "src/root.zig",
        \\pub const Chain = Link(u8);
        \\fn Link(comptime T: type) type {
        \\    return struct {
        \\        pub const Same = Link(T);
        \\        pub const Longer = Link([]T);
        \\        pub const Turned = Back(T);
        \\        item: T,
        \\    };
        \\}
        \\fn Back(comptime T: type) type { return struct { pub const Again = Link(*T); item: T }; }
        \\pub const Endless = Loop(u8);
        \\fn Loop(comptime T: type) type { return Loop(T); }
    }});
    try std.testing.expect(lines.len >= 5);
}

test "a tag of an enum or a bare field of a union written in a type names nothing, whatever the file imports by its name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // warp's `algorithm: enum { fast_cover, cover }` listed all of the cover.zig beside it.
    const listed = try surfaceOf(a, &.{
        .{ "src/root.zig", "const cover = @import(\"cover.zig\");\npub fn train(how: enum { fast, cover }, what: union(enum) { cover, all: u8 }) void { _ = how; _ = what; }\n" },
        .{ "src/cover.zig", "pub const Model = struct { d: usize };\n" },
    });
    try std.testing.expectEqualStrings("pkg.train fn ( enum { fast , cover } , union ( enum ) { cover , all : u8 } ) void", try std.mem.join(a, "\n", listed));
}

test "a declaration reflowed over lines, an error set in another order and a computed constant's new value break nothing; the value needs an entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const reflowed = try compared(a, "pub fn f(a: u8, b: error{ Late, Early }) void { _ = a; b catch {}; }\n", "pub fn f(\n    a: u8,\n    b: error{\n        Early,\n        Late,\n    },\n) void { _ = a; b catch {}; }\n");
    try std.testing.expectEqual(0, reflowed.removed.len + reflowed.added.len);
    const limits = "const limits = struct { const max = 4096; };\n";
    const values = try compared(
        a,
        limits ++ "pub const cap = 1024 * 1024;\npub const low = -1;\npub const max = limits.max;\npub const typed: usize = 1 << 20;\npub const same = 2 * limits.max;\n",
        "const limits = struct { const max = 8192; };\npub const cap = 2048 * 1024;\npub const low = -2;\npub const max = limits.max;\npub const typed: usize = 1 << 10;\npub const same = 2 * 4096;\n",
    );
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", values.removed));
    try std.testing.expectEqualStrings("pkg.cap value = 2048 * 1024\npkg.low value = - 2\npkg.max value = 8192\npkg.typed value = 1 << 10", try std.mem.join(a, "\n", values.added));
    // An expression that is no value is what the constant is, a type's say.
    const other = try compared(a, "pub const Id = @Int(.unsigned, 8);\n", "pub const Id = @Int(.unsigned, 16);\n");
    try std.testing.expectEqual(1, other.removed.len);
}

test "an error set is compared by what it holds: merged, named, split or grouped another way it is the same set, and one member more or less is a change" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = "const std = @import(\"std\");\n";
    const whole = io ++ "pub const ReadError = std.Io.File.OpenError || std.mem.Allocator.Error || error{ TooLong, Late };\npub fn read() ReadError!void {}\npub fn none() error{}!void {}\n";
    const split_up = io ++
        \\const Allocator = std.mem.Allocator;
        \\const OpenedError = error{TooLong} || Allocator.Error;
        \\pub const ReadError = (OpenedError || error{ Late, TooLong }) || std.Io.File.OpenError || Allocator.Error;
        \\pub fn read() (error{Late} || std.Io.File.OpenError || OpenedError)!void {}
        \\pub fn none() (error{} || error{})!void {}
        \\
    ;
    const same = try compared(a, whole, split_up);
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", same.removed));
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", same.added));
    // A member gained, or lost, is a change of every declaration that has the set.
    const more = try compared(a, whole, io ++ "pub const ReadError = std.Io.File.OpenError || std.mem.Allocator.Error || error{ TooLong, Late, Torn };\npub fn read() ReadError!void {}\npub fn none() error{}!void {}\n");
    try std.testing.expectEqualStrings("pkg.ReadError const = error { Late , TooLong } || std . Io . File . OpenError || std . mem . Allocator . Error\npkg.read fn ( ) error { Late , TooLong } || std . Io . File . OpenError || std . mem . Allocator . Error ! void", try std.mem.join(a, "\n", more.removed));
    const fewer = try compared(a, whole, io ++ "pub const ReadError = std.mem.Allocator.Error || error{ TooLong, Late };\npub fn read() ReadError!void {}\npub fn none() error{}!void {}\n");
    try std.testing.expectEqual(2, fewer.removed.len);
    // A block that raises the branch quota for a long merge gives the merge.
    const quota = try compared(a, whole, io ++ "pub const ReadError = errors: {\n    @setEvalBranchQuota(4000);\n    break :errors std.Io.File.OpenError || error{Late} || std.mem.Allocator.Error || error{TooLong};\n};\npub fn read() ReadError!void {}\npub fn none() error{}!void {}\n");
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", quota.removed));
    // Every error there is holds each set merged with it, and a set a parameter gives is the parameter's.
    const any = try compared(a, "pub const E = anyerror;\npub fn of(comptime T: type) (T.Error || error{Late})!void {}\n", "pub const E = anyerror || error{Late};\npub fn of(comptime Kind: type) (error{Late} || Kind.Error)!void {}\n");
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", any.removed));
}

test "a switch between files lists what each prong names; a tag's number needs an entry, and the order of a packed or an extern struct's fields is its layout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const chosen = "const os = @import(\"builtin\").os.tag;\npub const Impl = switch (os) { .linux => A, .macos => B, else => @compileError(\"none\") };\nconst A = struct { pub fn wait() void {} };\n";
    const gone = try compared(a, chosen ++ "const B = struct { pub fn wait() void {} pub fn kick() void {} };\n", chosen ++ "const B = struct { pub fn wait() void {} };\n");
    try std.testing.expectEqualStrings("pkg.Impl.kick fn ( ) void", try std.mem.join(a, "\n", gone.removed));
    const tags = try compared(a, "pub const Code = enum(u8) { a = 1, b, c };\npub const Plain = enum { x, y };\n", "pub const Code = enum(u8) { a = 2, b, c = 4 };\npub const Plain = enum { y, x };\n");
    try std.testing.expectEqual(0, tags.removed.len);
    try std.testing.expectEqualStrings("pkg.Code.a value = 2\npkg.Code.b value = 3\npkg.Code.c value = 4", try std.mem.join(a, "\n", tags.added));
    const layout = try compared(a, "pub const H = extern struct { a: u32, b: u32 };\npub const S = struct { a: u32, b: u32 };\n", "pub const H = extern struct { b: u32, a: u32 };\npub const S = struct { b: u32, a: u32 };\n");
    try std.testing.expectEqualStrings("pkg.H.a place: 1\npkg.H.b place: 2", try std.mem.join(a, "\n", layout.removed));
    // A flag taken from a packed struct's padding moves nothing.
    const flag = try compared(a, "pub const F = packed struct(u8) { a: bool = false, _: u7 = 0 };\n", "pub const F = packed struct(u8) { a: bool = false, b: bool = false, _: u6 = 0 };\n");
    try std.testing.expectEqual(0, flag.removed.len);
}

test "a type chosen by an `if` or a `switch` that names itself, or others so chosen, is written out on one line and named wherever a type names it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const debug = "const debug = @import(\"builtin\").mode == .debug;\n";
    const os = "const os = @import(\"builtin\").os.tag;\n";
    const itself = debug ++ "pub const Cursor = if (debug) extern struct { prev: ?*Cursor = null, a: i16 } else extern struct { prev: ?*Cursor = null };\n";
    const written = try std.mem.join(a, "\n", try surfaceOf(a, &.{.{ "src/root.zig", itself }}));
    try std.testing.expect(std.mem.find(u8, written, "\npkg.Cursor.prev field: ? * pkg.Cursor\n") != null);
    try std.testing.expect(std.mem.find(u8, written, "== . debug ) extern struct { prev : ? * pkg.Cursor = null , a : i16 } else extern struct { prev : ? * pkg.Cursor = null }\n") != null);
    const each_other = debug ++
        \\pub const Node = if (debug) struct { edge: ?*Edge, id: u32 } else struct { edge: ?*Edge };
        \\pub const Edge = if (debug) struct { from: *Node, to: *Node, id: u32 } else struct { from: *Node, to: *Node };
        \\
    ;
    const chosen = os ++
        \\pub const Handle = switch (os) {
        \\    .windows => struct { next: ?*Handle, pointer: *anyopaque },
        \\    .linux => struct { next: ?*Handle, number: i32 },
        \\    else => struct { next: ?*Handle },
        \\};
        \\pub const Reader = switch (os) {
        \\    .windows => struct { writer: *Writer, wide: bool },
        \\    else => struct { writer: *Writer },
        \\};
        \\pub const Writer = switch (os) {
        \\    .windows => struct { reader: *Reader, wide: bool },
        \\    else => struct { reader: *Reader },
        \\};
        \\
    ;
    // Twice as many types, each naming as many others as before, are twice the text: not the square
    // of it, as with each written out inside every other, nor twice for each type more in a row.
    inline for (.{ .{ 5, 40 }, .{ 1, 40 } }) |shape| {
        const others, const count = shape;
        const small = try size(a, try chosenTypes(a, count, others));
        const large = try size(a, try chosenTypes(a, 2 * count, others));
        errdefer std.debug.print("{d} types that name {d} others: {d} bytes; twice as many: {d}\n", .{ count, others, small, large });
        try std.testing.expect(large < 3 * small);
    }
    for ([_][]const u8{ itself, each_other, chosen, try chosenTypes(a, 10, 9) }) |text| {
        const same = try compared(a, text, text);
        try std.testing.expectEqual(0, same.removed.len + same.added.len);
    }
    // By whatever private name it is reached, it is the same type; a field of it is still seen.
    const through = try compared(a, itself, debug ++ "const Same = Cursor;\npub const Cursor = if (debug) extern struct { prev: ?*Same = null, a: i16 } else extern struct { prev: ?*Same = null };\n");
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", through.removed));
    const wider = try compared(a, itself, debug ++ "pub const Cursor = if (debug) extern struct { prev: ?*Cursor = null, a: i32 } else extern struct { prev: ?*Cursor = null };\n");
    try std.testing.expect(wider.removed.len != 0);
    // A private one is listed where a type names it, by where it is declared once two are compared.
    const inner = debug ++ "const Node = if (debug) struct { next: ?*Node, id: u32 } else struct { next: ?*Node };\npub fn first(node: *Node) void {\n    _ = node;\n}\n";
    const private = try std.mem.join(a, "\n", try surfaceOf(a, &.{.{ "src/root.zig", inner }}));
    try std.testing.expect(std.mem.find(u8, private, "private.Node is: if ( ") != null);
    const narrower = try compared(a, inner, debug ++ "const Node = if (debug) struct { next: ?*Node, id: u16 } else struct { next: ?*Node };\npub fn first(node: *Node) void {\n    _ = node;\n}\n");
    try std.testing.expectEqual(1, narrower.removed.len);
    try std.testing.expect(std.mem.startsWith(u8, narrower.removed[0], "private.Node is: "));
    // One no type names has no line: a field with a default added to it asks nothing of anyone.
    const head = try chosenTypes(a, 3, 1);
    const wide = try compared(a, head, try std.mem.replaceOwned(u8, a, head, "id: u32, t1: ?*T1", "id: u32, t1: ?*T1, more: u8 = 0"));
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", wide.removed));
    // Made public, it breaks nothing.
    const opened = try compared(a, inner, try std.mem.replaceOwned(u8, a, inner, "const Node", "pub const Node"));
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", opened.removed));
}

/// The bytes of the surface of a package whose root is `text`.
fn size(a: std.mem.Allocator, text: []const u8) !usize {
    return (try std.mem.join(a, "\n", try surfaceOf(a, &.{.{ "src/root.zig", text }}))).len;
}

/// `count` types chosen by an `if`, as a C header with fields of its own for debugging gives, each
/// naming the `others` after it in both branches, the last ones the first; one other, and the
/// last names none.
fn chosenTypes(a: std.mem.Allocator, count: usize, others: usize) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "const debug = @import(\"builtin\").mode == .debug;\n");
    for (0..count) |one| {
        try text.print(a, "pub const T{d} = if (debug) extern struct {{ id: u32", .{one});
        for ([_][]const u8{ "", " } else extern struct { id: u32", " };\n" }, 0..) |between, branch| {
            try text.appendSlice(a, between);
            if (branch < 2) for (1..others + 1) |ahead| if (others != 1 or one + 1 != count) try text.print(a, ", t{d}: ?*T{d}", .{ ahead, (one + ahead) % count });
        }
    }
    return text.items;
}

/// What `after` changed from `before`, each the text of the package's root.
fn compared(a: std.mem.Allocator, before: []const u8, after: []const u8) !Change {
    return comparedWith(a, before, after, &.{});
}

fn comparedWith(a: std.mem.Allocator, before: []const u8, after: []const u8, moves: []const Move) !Change {
    var sides: [2]Reading = undefined;
    for (&sides, [_][]const u8{ before, after }, 0..) |*side, text, n| {
        errdefer for (sides[0..n]) |*read| read.deinit();
        const files: Files = .{ .entries = &.{.{ "src/root.zig", text }} };
        side.* = try .init(a, std.testing.allocator, std.testing.io, &.{.{ .name = "pkg", .root = "src/root.zig" }}, files, Known{});
    }
    defer for (&sides) |*side| side.deinit();
    return compare(a, &sides[0], &sides[1], moves);
}

test "a container that is gone is listed, those in it too; one moved whole, one still there and what was no container are not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const held = "pub const Digests = struct { gpa: u8 = 0, pub const Inner = struct { n: u8 = 0 }; pub fn of() void {} };\n";
    const kept = "pub const Kept = struct { pub fn run() void {} };\npub fn oneWord() void {}\n";
    const gone = (try compared(a, held ++ kept, "pub const Kept = struct {};\n")).containers;
    try std.testing.expectEqual(@as(usize, 2), gone.len);
    for (gone) |container| try std.testing.expect(std.mem.startsWith(u8, container, "pkg.Digests"));
    try std.testing.expect(heldBy("pkg.Digests.of fn ( ) void", "pkg.Digests"));
    try std.testing.expect(!heldBy("pkg.Digests const", "pkg.Digests"));
    const moved = try comparedWith(a, held ++ kept, "pub const sim = struct {\n" ++ held ++ "};\n" ++ kept, &.{.{ .from = "Digests", .to = "sim.Digests" }});
    try std.testing.expectEqual(@as(usize, 0), moved.containers.len);
}

test "a container named with its new path covers what it holds unchanged and what only names a type of it, and nothing that changed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const types = "pub const Report = struct { path: []const u8, inner: Inner = .{}, pub const Inner = struct { n: u8 = 0 }; };\n";
    const adds = "pub fn add(report: *Report) void { _ = report; }\n";
    const kept = "pub const kept = struct { pub fn run() void {} };\n";
    const use = "pub fn use(r: ?*tree.Report) tree.Report.Inner { _ = r; return .{}; }\n";
    const before = "pub const tree = struct {\n" ++ types ++ adds ++ kept ++ "};\n" ++ use;
    const now = "pub const tree = struct {\n" ++ kept ++ "pub const engine = struct {\n" ++ types ++ adds ++ "};\n};\npub fn use(r: ?*tree.engine.Report) tree.engine.Report.Inner { _ = r; return .{}; }\n";
    try std.testing.expect((try compared(a, before, now)).removed.len > 4);
    for ([_]Move{ .{ .from = "tree", .to = "tree.engine" }, .{ .from = "pkg.tree", .to = "pkg.tree.engine" } }) |move|
        try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", (try comparedWith(a, before, now, &.{move})).removed));
    // A path that is no container's, before or now, moves nothing.
    try std.testing.expect((try comparedWith(a, before, now, &.{.{ .from = "tree", .to = "tree.motor" }})).removed.len > 4);
    // One member changed on its way is the one line left, by its old path.
    const changed = try std.mem.replaceOwned(u8, a, now, "report: *Report", "report: *const Report");
    const left = (try comparedWith(a, before, changed, &.{.{ .from = "tree", .to = "tree.engine" }})).removed;
    try std.testing.expectEqual(@as(usize, 1), left.len);
    try std.testing.expect(std.mem.startsWith(u8, left[0], "pkg.tree.add fn "));
    // One still at its old path, changed there, is a change whatever the new path has.
    const both = try std.mem.replaceOwned(u8, a, now, "pub const kept", "pub fn add() void {}\npub const kept");
    const stays = (try comparedWith(a, before, both, &.{.{ .from = "tree", .to = "tree.engine" }})).removed;
    try std.testing.expectEqual(@as(usize, 1), stays.len);
    try std.testing.expect(std.mem.startsWith(u8, stays[0], "pkg.tree.add fn "));
    // A type renamed is one moved.
    const renamed = (try comparedWith(a, "pub const Old = struct { n: u8 };\npub fn get() Old { return .{ .n = 1 }; }\n", "pub const New = struct { n: u8 };\npub fn get() New { return .{ .n = 1 }; }\n", &.{.{ .from = "Old", .to = "New" }})).removed;
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", renamed));
}

test "a private type made public at the path another type moved to changes no declaration that names it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `Context` had no public path; `Clock`, which had one, is `date.Context` now.
    const context = "const Context = struct { now: u8, zone: u8 = 0 };\npub fn expiry(clock: Context) u8 { return clock.now; }\n";
    const before = context ++ "pub const Clock = struct { now: u8, zone: u8 = 0 };\npub fn resolve(clock: Clock) u8 { return clock.now; }\n";
    const now = context ++ "pub const date = struct { pub const Context = Hidden; };\nconst Hidden = Context;\npub fn resolve(clock: Context) u8 { return clock.now; }\n";
    const move: []const Move = &.{.{ .from = "Clock", .to = "date.Context" }};
    try std.testing.expectEqualStrings("", try std.mem.join(a, "\n", (try comparedWith(a, before, now, move)).removed));
    // One that takes another type now is a change still.
    const other = try std.mem.replaceOwned(u8, a, now, "expiry(clock: Context)", "expiry(clock: struct { now: u8 })");
    const left = (try comparedWith(a, before, other, move)).removed;
    try std.testing.expectEqual(@as(usize, 1), left.len);
    try std.testing.expect(std.mem.startsWith(u8, left[0], "pkg.expiry fn "));
}

test "a tag or a field an exhaustive switch names, added or taken away, is a removed line; a non-exhaustive enum's is not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try surfaceOf(a, &.{.{ "src/root.zig", "pub const Kind = enum { one, two };\npub const Open = enum(u8) { one, _ };\npub const Value = union(enum) { int: u32, text: []const u8 };\npub const Raw = union { int: u32, float: f32 };\n" }});
    const grown = try surfaceOf(a, &.{.{ "src/root.zig", "pub const Kind = enum { one, two, three };\npub const Open = enum(u8) { one, two, _ };\npub const Value = union(enum) { int: u32, text: []const u8, none };\npub const Raw = union { int: u32, float: f32, other: u8 };\n" }});
    const gone = try removed(a, before, grown);
    const expected = [_][]const u8{ "pkg.Kind exhaustive: one, two", "pkg.Value tagged: int, text" };
    try std.testing.expectEqualStrings(try std.mem.join(a, "\n", &expected), try std.mem.join(a, "\n", gone));
    // `_` added makes every switch over it need an `else`; taken away, an `else` there fails.
    const opened = try surfaceOf(a, &.{.{ "src/root.zig", "pub const Kind = enum { one, two, _ };\npub const Open = enum(u8) { one };\npub const Value = union(enum) { int: u32, text: []const u8 };\npub const Raw = union { int: u32, float: f32 };\n" }});
    const flipped = [_][]const u8{ "pkg.Kind exhaustive: one, two", "pkg.Open non-exhaustive" };
    try std.testing.expectEqualStrings(try std.mem.join(a, "\n", &flipped), try std.mem.join(a, "\n", try removed(a, before, opened)));
}

test "a field given a default, a constant's new value and a type respelled remove nothing; a private alias that names another type does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try surfaceOf(a, &.{
        .{ "src/root.zig", "const Bytes = u64;\npub const Map = @import(\"map.zig\");\npub const Options = struct { size: usize, depth: u8 };\npub const limit = 64;\npub fn take(n: Bytes, kind: Map.Kind) void { _ = n; _ = kind; }\n" },
        .{ "src/map.zig", "pub const Kind = enum { one, two };\n" },
    });
    const after = try surfaceOf(a, &.{
        .{ "src/root.zig", "const Kind = @import(\"map.zig\").Kind;\npub const Map = @import(\"map.zig\");\npub const Options = struct { size: usize, depth: u8 = 0 };\npub const limit = 128;\npub fn take(n: u64, kind: Kind) void { _ = n; _ = kind; }\n" },
        .{ "src/map.zig", "pub const Kind = enum { one, two };\n" },
    });
    try std.testing.expectEqual(0, (try removed(a, before, after)).len);
    // The value and the fewer required fields are additions, each needing an entry.
    const new = [_][]const u8{ "pkg.Options requires: size", "pkg.limit value = 128" };
    try std.testing.expectEqualStrings(try std.mem.join(a, "\n", &new), try std.mem.join(a, "\n", try added(a, before, after)));
    const narrowed = try surfaceOf(a, &.{
        .{ "src/root.zig", "const Bytes = u32;\npub const Map = @import(\"map.zig\");\npub const Options = struct { size: usize, depth: u8 };\npub const limit = 64;\npub fn take(n: Bytes, kind: Map.Kind) void { _ = n; _ = kind; }\n" },
        .{ "src/map.zig", "pub const Kind = enum { one, two };\n" },
    });
    const gone = [_][]const u8{"pkg.take fn ( u64 , pkg.Map.Kind ) void"};
    try std.testing.expectEqualStrings(try std.mem.join(a, "\n", &gone), try std.mem.join(a, "\n", try removed(a, before, narrowed)));
}

test "a release written for an older Zig is read through a form this one took out of the language: what did not change is no change" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try surfaceOf(a, &.{
        .{ "src/root.zig", "pub const Map = @import(\"map.zig\").Map;\n" },
        .{ "src/map.zig", "const empty = [_]u8{0} ** 4;\npub const Map = struct {\n    size: u32,\n    pub fn at(map: Map, n: u32) u8 {\n        return empty[(map.size + n) % 4];\n    }\n};\n" },
    });
    const after = try surfaceOf(a, &.{
        .{ "src/root.zig", "pub const Map = @import(\"map.zig\").Map;\n" },
        .{ "src/map.zig", "const empty: [4]u8 = @splat(0);\npub const Map = struct {\n    size: u32,\n    pub fn at(map: Map, n: u32) u8 {\n        return empty[(map.size + n) % 4];\n    }\n};\n" },
    });
    try std.testing.expectEqualStrings(try std.mem.join(a, "\n", after), try std.mem.join(a, "\n", before));
    // Its build as well.
    const modules = (try declaredModules(a, "const zeros = [_]u8{0} ** 4;\npub fn build(b: *@import(\"std\").Build) void {\n    _ = b.addModule(\"pkg\", .{ .root_source_file = b.path(\"src/root.zig\") });\n    _ = zeros;\n}\n")).?;
    try std.testing.expectEqual(2, modules.len);
    try std.testing.expectEqualStrings("src/root.zig", modules[1].root);
}

test "the modules a build exports are read from its literal addModule calls, and a build that computes one is not read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const modules = (try declaredModules(a,
        \\pub fn build(b: *@import("std").Build) void {
        \\    const root = b.addModule("pkg", .{ .root_source_file = b.path("src/pkg.zig"), .target = b.graph.host });
        \\    _ = b.addModule("pkg.extra", .{
        \\        .root_source_file = b.path("src/extra.zig"),
        \\        .imports = &.{.{ .name = "pkg", .module = root }},
        \\    });
        \\    _ = b.createModule(.{ .root_source_file = b.path("src/private.zig") });
        \\}
    )).?;
    try std.testing.expectEqual(@as(usize, 3), modules.len);
    try std.testing.expectEqualStrings("build.zig", modules[0].name);
    try std.testing.expectEqualStrings("pkg", modules[1].name);
    try std.testing.expectEqualStrings("src/pkg.zig", modules[1].root);
    try std.testing.expectEqualStrings("src/extra.zig", modules[2].root);
    try std.testing.expectEqual(@as(?[]const Module, null), try declaredModules(a, "pub fn build(b: *@import(\"std\").Build) void {\n    _ = b.addModule(\"pkg\", .{ .root_source_file = root(b) });\n}\n"));
}

test "a module a public function of the build makes for its dependents is one the build exports, its declarations in the surface" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // parley's shape: the module's builder is the dependency the function is given.
    const build =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.addModule("pkg", .{ .root_source_file = b.path("src/pkg.zig") });
        \\}
        \\pub fn extra(dep: *std.Build.Dependency) ?*std.Build.Module {
        \\    const d = dep.builder;
        \\    if (d.modules.get("pkg.extra")) |made| return made;
        \\    const net = d.dependencyLazy("net", .{}) catch return null;
        \\    return d.addModule("pkg.extra", .{
        \\        .root_source_file = d.path("src/extra.zig"),
        \\        .imports = &.{.{ .name = "net", .module = net.module("net") }},
        \\    });
        \\}
    ;
    const modules = (try declaredModules(a, build)).?;
    try std.testing.expectEqual(@as(usize, 3), modules.len);
    try std.testing.expectEqualStrings("pkg.extra", modules[2].name);
    try std.testing.expectEqualStrings("src/extra.zig", modules[2].root);
    const before: Files = .{ .entries = &.{ .{ "build.zig", build }, .{ "src/pkg.zig", "pub const a: u8 = 1;\n" }, .{ "src/extra.zig", "pub fn connect() void {}\npub fn close() void {}\n" } } };
    const after: Files = .{ .entries = &.{ .{ "build.zig", build }, .{ "src/pkg.zig", "pub const a: u8 = 1;\n" }, .{ "src/extra.zig", "pub fn connect() void {}\n" } } };
    const then = try list(a, std.testing.allocator, std.testing.io, modules, before, Known{});
    const now = try list(a, std.testing.allocator, std.testing.io, modules, after, Known{});
    const gone = try removed(a, then, now);
    try std.testing.expectEqual(@as(usize, 1), gone.len);
    try std.testing.expect(std.mem.startsWith(u8, gone[0], "pkg.extra.close "));
}

test "a module put in the build's modules is read through the helper of the file that creates it; one the text cannot follow makes the exports unknown" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // warp 0.4.4's shape: the module made by a function of the file, then put by name.
    const modules = (try declaredModules(a,
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const module = warpModule(b, target);
        \\    b.modules.put(b.allocator, "warp", module) catch @panic("OOM");
        \\    b.modules.put(b.allocator, "warp.direct", b.createModule(.{ .root_source_file = b.path("src/direct.zig") })) catch @panic("OOM");
        \\}
        \\fn warpModule(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Module {
        \\    const root = b.createModule(.{ .root_source_file = b.path("src/warp.zig"), .target = target });
        \\    addImports(b, root);
        \\    return root;
        \\}
    )).?;
    try std.testing.expectEqual(@as(usize, 3), modules.len);
    try std.testing.expectEqualStrings("warp", modules[1].name);
    try std.testing.expectEqualStrings("src/warp.zig", modules[1].root);
    try std.testing.expectEqualStrings("warp.direct", modules[2].name);
    try std.testing.expectEqualStrings("src/direct.zig", modules[2].root);
    // Read as exporting nothing, a build like these would hide every removal since its tag.
    for ([_][]const u8{
        "pub fn build(b: *@import(\"std\").Build) void {\n    put(b, b.createModule(.{ .root_source_file = b.path(\"src/pkg.zig\") }));\n}\nfn put(b: *@import(\"std\").Build, module: *@import(\"std\").Build.Module) void {\n    b.modules.put(b.allocator, \"pkg\", module) catch @panic(\"OOM\");\n}\n",
        "pub fn build(b: *@import(\"std\").Build) void {\n    b.modules.put(b.allocator, \"pkg\", make(b, true)) catch @panic(\"OOM\");\n}\nfn make(b: *@import(\"std\").Build, wide: bool) *@import(\"std\").Build.Module {\n    if (wide) return b.createModule(.{ .root_source_file = b.path(\"src/wide.zig\") });\n    return b.createModule(.{ .root_source_file = b.path(\"src/pkg.zig\") });\n}\n",
    }) |text| try std.testing.expectEqual(@as(?[]const Module, null), try declaredModules(a, text));
    // Another package's module put again under a name (visor 0.5.9 hands on morse's) is that
    // package's surface, a line in this one's: it is left out, whatever names it.
    const reexported = (try declaredModules(a,
        \\pub fn build(b: *@import("std").Build) void {
        \\    const morse = b.dependency("morse", .{});
        \\    _ = b.addModule("visor", .{ .root_source_file = b.path("src/visor.zig") });
        \\    b.modules.put(b.allocator, b.graph.dupeString("morse"), morse.module("morse")) catch @panic("OOM");
        \\    const other = b.dependency("other", .{}).module("other");
        \\    b.modules.put(b.allocator, "other", other) catch @panic("OOM");
        \\}
    )).?;
    try std.testing.expectEqual(@as(usize, 2), reexported.len);
    try std.testing.expectEqualStrings("visor", reexported[1].name);
}

test "an addModule's name or options held in a constant in scope are read through it; a parameter, a variable or another function's constant is not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // uplink 0.10.2's shape: each module's options a typed constant of the function that adds it,
    // beside a constant of the same name in another function that it must not be read from.
    const modules = (try declaredModules(a,
        \\const std = @import("std");
        \\const prefix = "pkg";
        \\pub fn build(b: *std.Build) void {
        \\    const wire_options: std.Build.Module.CreateOptions = .{
        \\        .root_source_file = b.path("src/wire.zig"),
        \\        .target = b.graph.host,
        \\    };
        \\    const wire = b.addModule(prefix ++ ".wire", wire_options);
        \\    _ = wire;
        \\    if (b.option(bool, "client", "") orelse true) {
        \\        const name = "pkg";
        \\        const root_options: std.Build.Module.CreateOptions = .{ .root_source_file = b.path("src/pkg.zig") };
        \\        _ = b.addModule(name, root_options);
        \\    }
        \\}
        \\fn other(b: *std.Build) void {
        \\    const root_options: std.Build.Module.CreateOptions = .{ .root_source_file = b.path("src/wrong.zig") };
        \\    _ = root_options;
        \\}
    ));
    // `prefix ++ ".wire"` is computed, so this build is not read; take that call out and it is.
    try std.testing.expectEqual(@as(?[]const Module, null), modules);
    const read = (try declaredModules(a,
        \\const std = @import("std");
        \\const wire_name = "pkg.wire";
        \\pub fn build(b: *std.Build) void {
        \\    const wire_options: std.Build.Module.CreateOptions = .{
        \\        .root_source_file = b.path("src/wire.zig"),
        \\        .target = b.graph.host,
        \\    };
        \\    _ = b.addModule(wire_name, wire_options);
        \\    if (b.option(bool, "client", "") orelse true) {
        \\        const name = "pkg";
        \\        const root_options: std.Build.Module.CreateOptions = .{ .root_source_file = b.path("src/pkg.zig") };
        \\        _ = b.addModule(name, root_options);
        \\    }
        \\}
        \\fn other(b: *std.Build) void {
        \\    const root_options: std.Build.Module.CreateOptions = .{ .root_source_file = b.path("src/wrong.zig") };
        \\    _ = root_options;
        \\}
    )).?;
    try std.testing.expectEqual(@as(usize, 3), read.len);
    try std.testing.expectEqualStrings("pkg.wire", read[1].name);
    try std.testing.expectEqualStrings("src/wire.zig", read[1].root);
    try std.testing.expectEqualStrings("pkg", read[2].name);
    try std.testing.expectEqualStrings("src/pkg.zig", read[2].root);
    // Options from outside the function, or in a variable that may change before the call, are
    // known only by running the build.
    for ([_][]const u8{
        "pub fn build(b: *@import(\"std\").Build) void {\n    add(b, .{ .root_source_file = b.path(\"src/pkg.zig\") });\n}\nfn add(b: *@import(\"std\").Build, options: @import(\"std\").Build.Module.CreateOptions) void {\n    _ = b.addModule(\"pkg\", options);\n}\n",
        "pub fn build(b: *@import(\"std\").Build) void {\n    var options: @import(\"std\").Build.Module.CreateOptions = .{ .root_source_file = b.path(\"src/pkg.zig\") };\n    options.root_source_file = b.path(\"src/other.zig\");\n    _ = b.addModule(\"pkg\", options);\n}\n",
        "pub fn build(b: *@import(\"std\").Build) void {\n    _ = b.addModule(\"pkg\", options);\n}\nfn other(b: *@import(\"std\").Build) void {\n    const options: @import(\"std\").Build.Module.CreateOptions = .{ .root_source_file = b.path(\"src/pkg.zig\") };\n    _ = options;\n}\n",
    }) |text| try std.testing.expectEqual(@as(?[]const Module, null), try declaredModules(a, text));
}
