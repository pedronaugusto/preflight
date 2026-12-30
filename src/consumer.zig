//! A project that depends on the package as a fetch gives it (only what its manifest's
//! `.paths` lists), built with fetching off and only the packages the package itself needs:
//! the build a consumer gets. A second project calls none of the package's functions, and is
//! built with none of its lazy packages there.
//! The build runs this file as a program to write each project.
const std = @import("std");
const aegis = @import("aegis");
const ensign = @import("ensign");
const conduit = @import("conduit");
const compiled = @import("compiled.zig");
const configure = @import("configure.zig");
const jobs_given = @import("jobs.zig");
const run_bound = @import("runs.zig");
const input = @import("build/input.zig");
const plain = @import("plain.zig");
const nested = @import("nested.zig");
const zon_text = @import("zon.zig");
const OwnedDir = @import("owned.zig").OwnedDir;
const Tool = @import("tool.zig").Tool;

pub const Options = struct {
    /// The dependency name a consumer gives the package, as in its build.zig.zon.
    package: []const u8,
    /// The consumer's program, importing what a user imports.
    program: std.Build.LazyPath,
    /// Modules the program imports. Empty means the package name alone. A configuration
    /// whose options leave one out names its own.
    modules: []const []const u8 = &.{},
    /// Public functions of the package's build.zig that make a module, by name, each
    /// `fn (*std.Build.Dependency) ?*std.Build.Module`, as a package gives a module whose lazy
    /// dependency only its users fetch: `oauth` for `@import("name").oauth(b.dependency("name", .{}))`.
    /// The consumer's build calls each, in every configuration, and imports what it returns under
    /// the name the package's `addModule` gave it. Null while a lazy dependency is still to be
    /// fetched is waited out, as Zig does; null with nothing left to fetch fails, naming the
    /// function, as does another module when the function is called again. The check fetches nothing, so the build that adds it calls each function itself,
    /// before this: what the modules are built from is then fetched, and the program is checked
    /// against them in this build too.
    functions: []const []const u8 = &.{},
    /// Options the consumer gives the package, as `b.dependency(name, .{ ... })` does: `.http = false`
    /// proves a build without a feature the package makes optional. The base of every configuration.
    options: []const Option = &.{},
};

/// One configuration the package promises, as `ci/workflow.json` declares it: a name, the
/// options a build of the package is given (each replacing the base's of its name), and the
/// modules a consumer's program imports in it, where its options leave one out of the package
/// (relic's `relic_lfs` without `lfs`); null takes `Options.modules`. The ci tier compiles the
/// package's `check` in each, and the consumer check builds a consumer in each.
///
///     "configurations": [
///       {"name": "default", "options": {"http": true, "lfs": true}},
///       {"name": "neither", "options": {"http": false, "lfs": false}, "modules": ["relic"]}
///     ]
pub const Declared = struct { name: []const u8, options: []const Option, modules: ?[]const []const u8 = null };

/// The configurations `ci/workflow.json` declares for `package`, each checked against what the
/// build declares: an option it does not declare, a value of another type than its option's (or
/// no tag of its enum), or a module the package does not export fails, naming the entry, so a
/// mistake there never quietly builds the default. None declared is the one default build.
pub fn declared(b: *std.Build, package: *std.Build) union(enum) { ok: []const Declared, problem: []const u8 } {
    const text = configure.read(package, "ci/workflow.json", 16 * 1024 * 1024) orelse return .{ .ok = &.{.{ .name = "default", .options = &.{} }} };
    // std.json, not strand: this runs in the build runner, built into every package's build, which fetches strand only for the programs that read with it.
    const config = std.json.parseFromSliceLeaky(std.json.Value, b.allocator, text, .{}) catch return .{ .problem = "ci/workflow.json: not JSON" };
    const list = (if (config == .object) config.object.get("configurations") else null) orelse return .{ .ok = &.{.{ .name = "default", .options = &.{} }} };
    if (list != .array or list.array.items.len == 0) return .{ .problem = "ci/workflow.json: configurations is a list of configurations, each {\"name\", \"options\", \"modules\"}" };
    var out: std.ArrayList(Declared) = .empty;
    for (list.array.items, 0..) |entry, index| {
        const name = if (entry == .object) entry.object.get("name") else null;
        if (name == null or name.? != .string or name.?.string.len == 0) return .{ .problem = b.fmt("ci/workflow.json: configuration {d} has no name", .{index + 1}) };
        const at = name.?.string;
        for (at) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return .{ .problem = b.fmt("ci/workflow.json: configuration {f}: a name is letters, digits, - and _, as a job and a directory take it", .{std.json.fmt(name.?, .{})}) };
        // Its directory is its name's, which macOS and Windows read without case.
        for (out.items) |earlier| if (std.ascii.eqlIgnoreCase(earlier.name, at)) return .{ .problem = b.fmt("ci/workflow.json: configuration {s} has the name of an earlier one, {s}: each has its own, case apart", .{ at, earlier.name }) };
        var options: std.ArrayList(Option) = .empty;
        if (entry.object.get("options")) |given| {
            if (given != .object) return .{ .problem = b.fmt("ci/workflow.json: configuration {s}: options is an object of the package's options and their values", .{at}) };
            for (given.object.keys(), given.object.values()) |option, value| {
                const found = package.available_options_map.get(option) orelse b.available_options_map.get(option) orelse
                    return .{ .problem = b.fmt("ci/workflow.json: configuration {s}: the package declares no option {s}", .{ at, option }) };
                const typed: ?Option = switch (found.type_id) {
                    .bool => if (value == .bool) .{ .name = option, .value = .{ .flag = value.bool } } else null,
                    .int => if (value == .integer) .{ .name = option, .value = .{ .number = value.integer } } else null,
                    .string => if (value == .string) .{ .name = option, .value = .{ .text = value.string } } else null,
                    .@"enum" => if (value == .string and tagged(found.enum_options, value.string)) .{ .name = option, .value = .{ .text = value.string } } else null,
                    else => null,
                };
                options.append(b.allocator, typed orelse return .{ .problem = b.fmt("ci/workflow.json: configuration {s}: option {s} is a {t} of the package's, which this value is not", .{ at, option, found.type_id }) }) catch @panic("OOM");
            }
        }
        var modules: ?[]const []const u8 = null;
        if (entry.object.get("modules")) |given| {
            if (given != .array) return .{ .problem = b.fmt("ci/workflow.json: configuration {s}: modules is a list of the package's modules", .{at}) };
            var names: std.ArrayList([]const u8) = .empty;
            for (given.array.items) |module| {
                if (module != .string) return .{ .problem = b.fmt("ci/workflow.json: configuration {s}: modules is a list of the package's modules", .{at}) };
                // The modules this build exports are its options' (strand exports strand_schema only
                // with `schema`): a configuration of no options is this build, checked here; one of its
                // own options by its consumer's build, which takes them and names a module it lacks.
                if (options.items.len == 0 and !package.modules.contains(module.string)) return .{ .problem = b.fmt("ci/workflow.json: configuration {s}: the package exports no module {f}", .{ at, std.json.fmt(module, .{}) }) };
                names.append(b.allocator, module.string) catch @panic("OOM");
            }
            modules = names.items;
        }
        for (entry.object.keys()) |key| {
            for ([_][]const u8{ "name", "options", "modules" }) |known| {
                if (std.mem.eql(u8, key, known)) break;
            } else return .{ .problem = b.fmt("ci/workflow.json: configuration {s}: no field {s}; a configuration has a name, options and modules", .{ at, key }) };
        }
        out.append(b.allocator, .{ .name = at, .options = options.items, .modules = modules }) catch @panic("OOM");
    }
    return .{ .ok = out.items };
}

fn tagged(tags: ?[]const []const u8, value: []const u8) bool {
    for (tags orelse return false) |tag| if (std.mem.eql(u8, tag, value)) return true;
    return false;
}

/// One option of the dependency.
pub const Option = struct {
    name: []const u8,
    value: union(enum) { flag: bool, number: i64, text: []const u8 },
};

/// What the generated build script depends on and imports.
const Shape = struct {
    package: []const u8,
    modules: []const []const u8,
    options: []const Option = &.{},
    functions: []const []const u8 = &.{},
    /// Whether the project gives the package no option and calls none of its functions: it
    /// imports those of `modules` the package exports so.
    plain: bool = false,
};

/// The step that fetches what the check reads, which it waits on.
const fetch_step = "fetch-consumer";

/// The check's step.
const step_name = "check-consumer";

/// What `ci/workflow.json` got wrong of the package's configurations (`declared`), a failure each
/// that `check` has too (`refuse`): the configuring thread's own, as the build graph it configures is.
threadlocal var refusals: std.ArrayList(*std.Build.Step) = .empty;

/// Has `run`, `b`'s run of the lint's checks (`preflight extra-checks`), run `check-consumer` too
/// where `b` has it.
pub fn join(b: *std.Build, run: *std.Build.Step.Run) void {
    if (b.top_level_steps.contains(step_name)) run.addArg("--step=" ++ step_name);
}

/// Fails `check`, `b`'s step, on a configuration `addConsumerCheck` refused: the package's
/// `check` in it is the ci tier's.
pub fn refuse(b: *std.Build, check: *std.Build.Step) void {
    for (refusals.items) |failure| if (failure.owner == b) check.dependOn(failure);
}

/// Adds `check-consumer` to `b`, over `package` (as `addCi` takes them), with `pkg`'s sources,
/// preflight's. The project is generated under the cache, so the package keeps no consumer files
/// of its own. The check reads Zig's package store and fetches nothing: `fetch-consumer`, a run
/// of `tool`, preflight's program, fetches what the store lacks first, as a hosted job's
/// `preflight fetch` has, so with the store whole neither reaches the network.
///
/// Where the package's manifest has a lazy dependency, a second project (`plain_flag`) names the
/// package, gives it no option, calls none of its functions and imports those of
/// `Options.modules` it exports so: one an option adds is the ordinary project's to import. It is
/// built from a store that holds none of the lazy packages, so a package whose `build` asks for
/// one is refused by the name of both. A lazy package that a package it always fetches pins too,
/// not as lazy, is in every consumer's store, and stays in this one.
pub fn add(b: *std.Build, package: *std.Build, pkg: *std.Build, tool: Tool, options: Options) void {
    // Its command line is ensign's, fetched with the checks' own.
    const ensign_module = (configure.lazy(pkg, "ensign", .{ .target = b.graph.host, .optimize = .debug }) orelse return).module("ensign");
    const conduit_module = (configure.lazy(pkg, "conduit", .{ .target = b.graph.host, .optimize = .debug }) orelse return).module("conduit");
    const consumer = b.addExecutable(.{ .name = "preflight-consumer", .root_module = b.createModule(.{
        .root_source_file = pkg.path("src/consumer.zig"),
        .target = b.graph.host,
        .optimize = .debug,
        .imports = &.{
            .{ .name = "aegis", .module = pkg.dependency("aegis", .{ .target = b.graph.host, .optimize = .debug }).module("aegis") },
            .{ .name = "ensign", .module = ensign_module },
            .{ .name = "conduit", .module = conduit_module },
        },
    }) });
    // The packages a consumer's build reads are what a fetch of the package brings: its
    // manifest's dependencies (a development build's are bay's, never Zig's), each with what
    // it depends on in turn. Without bay the package's own build holds preflight, which is
    // among them.
    var closure: std.array_hash_map.String(void) = .empty;
    for (package.available_deps) |dependency| gather(b, &closure, dependency[1]);
    // Each package by its hash and where it is, which the program gathers for the consumer's
    // build. Not copied here: the build hashes every file it copies, every run, and preflight's
    // own closure is a gigabyte (25 s of a check on the Mac).
    var packages: std.ArrayList([]const u8) = .empty;
    for (closure.keys()) |hash| {
        if (!byHash(hash)) continue;
        const entry = std.Build.package_map.get(hash) orelse unreachable; // gather puts only hashes it found
        packages.append(b.allocator, b.fmt("{s}{s}={s}", .{ package_flag, hash, entry.build_root })) catch @panic("OOM");
    }
    const names = if (options.modules.len > 0) options.modules else &.{options.package};
    const step = configure.claim(b, step_name, b.fmt("Build a project that depends on {s}, with only the packages it needs", .{options.package}));
    const configurations = switch (declared(b, package)) {
        .ok => |list| list,
        .problem => |problem| {
            const fail = b.addFail(problem);
            step.dependOn(&fail.step);
            refusals.append(b.allocator, &fail.step) catch @panic("OOM");
            return;
        },
    };
    const fetch = tool.run(b);
    fetch.setName(fetch_step);
    fetch.addArgs(&.{ "fetch", "--graph", "--zig-exe", b.graph.zig_exe });
    fetch.addDirectoryArg2(b.graph.path(.global_cache, "."), .{ .prefix = "--global-cache=" });
    fetch.setCwd(package.path("."));
    fetch.has_side_effects = true;
    // Each fetch has a bound of its own in the program; this is the job's deadline.
    run_bound.job(b, fetch);
    configure.claim(b, fetch_step, b.fmt("Fetch what plain zig build fetches for a project that depends on {s}, which check-consumer reads", .{options.package})).dependOn(&fetch.step);
    const single = configurations.len == 1 and configurations[0].options.len == 0;
    const runs: Runs = .{ .b = b, .package = package, .consumer = consumer, .options = options, .packages = packages.items, .fetch = &fetch.step };
    for (configurations) |configuration| step.dependOn(runs.add(.{
        .name = b.fmt("check-consumer {s}", .{configuration.name}),
        .project = if (single) "preflight-consumer" else b.fmt("preflight-consumer/{s}", .{configuration.name}),
        .options = combined(b.allocator, options.options, configuration.options),
        .functions = options.functions,
        .modules = configuration.modules orelse names,
    }));
    // A configuration's name holds no dot, so none has this directory.
    if (hasLazy(package)) step.dependOn(runs.add(.{ .name = "check-consumer without lazy packages", .project = "preflight-consumer.plain", .modules = names, .plain = true }));
    // The program checked against the package's own modules too, which also tells lint what
    // each name it imports is: the configured graph is all lint reads, and the consumer's
    // project is written only when the check runs. A module some configuration leaves out may
    // be one this build's options leave out too.
    const program = b.createModule(.{ .root_source_file = options.program, .optimize = .debug });
    for (names) |name| {
        if (package.modules.get(name)) |module| {
            program.addImport(name, module);
        } else if (!optional(configurations, name)) @panic(b.fmt("addConsumerCheck: the package has no module {s}", .{name}));
    }
    // What the functions made in this build is kept among the package's modules, under the name
    // the program imports.
    if (options.functions.len != 0) for (package.modules.keys(), package.modules.values()) |name, module| {
        if (!program.import_table.contains(name)) program.addImport(name, module);
    };
    // Built for the target its modules are: one compile holds a single system's code, and a root for
    // this machine over modules for Windows met their imports as this machine's.
    // The lint configures the build for x86_64 Linux, so glint reads its types on every host.
    program.resolved_target = for (compiled.reachedBy(b, program)) |module| {
        if (module.resolved_target) |target| break target;
    } else compiled.toolTarget(b);
    // An executable, as a consumer builds it. Nothing asks for the file, so Zig analyzes the program
    // and links none; an object for Windows it refuses all the same once the package's modules
    // link two libraries.
    step.dependOn(&b.addExecutable(.{ .name = "consumer-program", .root_module = program }).step);
}

/// The runs of the consumer's program, each of which writes a project and builds it.
const Runs = struct {
    b: *std.Build,
    package: *std.Build,
    consumer: *std.Build.Step.Compile,
    options: Options,
    /// Each package of the closure, as `package_flag` names it.
    packages: []const []const u8,
    fetch: *std.Build.Step,

    const Project = struct {
        name: []const u8,
        /// Its directory under the caches.
        project: []const u8,
        options: []const Option = &.{},
        functions: []const []const u8 = &.{},
        modules: []const []const u8,
        plain: bool = false,
    };

    fn add(runs: Runs, project: Project) *std.Build.Step {
        const b = runs.b;
        const package = runs.package;
        const build = b.addRunArtifact(runs.consumer);
        build.setName(project.name);
        build.addArg(b.graph.zig_exe);
        // The project and its packages are the package's own, written anew by each check: the
        // build's cache may be another package's too. What the consumer compiles is keyed by
        // its content, and stays in the build's.
        build.addDirectoryArg2(package.path(b.fmt(".zig-cache/{s}", .{project.project})), .{});
        build.addDirectoryArg2(package.path(b.fmt(".zig-cache/{s}.packages", .{project.project})), .{});
        build.addDirectoryArg2(package.path("."), .{});
        build.addFileArg(runs.options.program);
        build.addArg(runs.options.package);
        build.addDirectoryArg2(b.graph.path(.global_cache, "."), .{});
        build.addDirectoryArg2(b.graph.path(.local_cache, consumers_cache), .{});
        build.addDirectoryArg2(b.graph.path(.local_cache, b.fmt("{s}/.zig-cache", .{project.project})), .{});
        for (project.options) |option| build.addArg(switch (option.value) {
            .flag => |flag| b.fmt("-D{s}=bool:{}", .{ option.name, flag }),
            .number => |number| b.fmt("-D{s}=i64:{d}", .{ option.name, number }),
            .text => |text| b.fmt("-D{s}=str:{s}", .{ option.name, text }),
        });
        if (project.plain) build.addArg(plain_flag);
        for (project.functions) |function| build.addArg(b.fmt("{s}{s}", .{ function_flag, function }));
        build.addArgs(runs.packages);
        build.addArgs(project.modules);
        build.has_side_effects = true;
        build.step.dependOn(runs.fetch);
        // A consumer build that hangs is ended at the job's deadline, named.
        run_bound.job(b, build);
        return &build.step;
    }
};

/// Whether `package`'s manifest has a lazy dependency, which a project may never need.
fn hasLazy(package: *std.Build) bool {
    const text = configure.read(package, "build.zig.zon", 1024 * 1024) orelse return false;
    // One that does not parse is the run's to refuse, which reads it again.
    const taken = nested.takenIn(package.allocator, text) catch return true;
    for (taken.pins) |pin| if (pin.lazy) return true;
    return false;
}

/// Whether some configuration's modules leave `name` out.
fn optional(configurations: []const Declared, name: []const u8) bool {
    for (configurations) |configuration| {
        const modules = configuration.modules orelse continue;
        for (modules) |module| {
            if (std.mem.eql(u8, module, name)) break;
        } else return true;
    }
    return false;
}

/// `base` with `variation` on top: a variation's option replaces the base's of the same name.
fn combined(a: std.mem.Allocator, base: []const Option, variation: []const Option) []const Option {
    var out: std.ArrayList(Option) = .empty;
    for (base) |option| {
        const replaced = for (variation) |v| {
            if (std.mem.eql(u8, v.name, option.name)) break true;
        } else false;
        if (!replaced) out.append(a, option) catch @panic("OOM");
    }
    out.appendSlice(a, variation) catch @panic("OOM");
    return out.items;
}

/// Puts `hash` and every package it depends on, transitively, into `closure`: with
/// fetching off, a consumer's build needs each of them on disk, but for one reached by path,
/// which it reads where it is. A lazy package the build never fetched is left out; nothing
/// in this configuration asked for it.
fn gather(b: *std.Build, closure: *std.array_hash_map.String(void), hash: []const u8) void {
    const entry = std.Build.package_map.get(hash) orelse return;
    if (!entry.available) return;
    const found = closure.getOrPut(b.graph.arena, hash) catch @panic("OOM");
    if (found.found_existing) return;
    for (entry.deps) |dependency| gather(b, closure, dependency[1]);
}

/// Whether Zig fetched the package `key` names by hash, which a consumer's build looks up among
/// its packages: `name-version-digest`, the digest 44 characters. A package reached by path is
/// keyed by the path, or by its digest when the path is long, and read where it is.
fn byHash(key: []const u8) bool {
    if (key.len < plain.digest_length or std.mem.findAny(u8, key, "/\\") != null) return false;
    return std.mem.countScalar(u8, key[0 .. key.len - plain.digest_length], '-') >= 2;
}

/// The global Zig cache every consumer's build shares, under the build's own cache: one of
/// their own, so a consumer has none of the package's cached packages (Zig 0.17's `--system`
/// asserts on a lazy package it finds only in the global cache), and one for them all, since
/// none fetches into it: what it holds is compiled (compiler_rt and the like, most of a cold
/// consumer build), once for every configuration, not again in each. What it compiles is the
/// build's own global cache's, linked (`shareCompiled`): its packages alone are apart.
const consumers_cache = "preflight-consumer/.zig-global-cache";

/// What names a package the consumer's build takes, by its hash and where it is:
/// `--package=<hash>=<path>`.
const package_flag = "--package=";

/// What names a function of the package's build.zig that makes a module: `--function=<name>`.
const function_flag = "--function=";

/// Has the program write and build the project that calls none of the package's functions.
const plain_flag = "--plain";

/// What the build passes the consumer check (`add`).
const Arguments = struct {
    zig: []const u8,
    project: []const u8,
    packages: []const u8,
    root: []const u8,
    program: []const u8,
    package: []const u8,
    global_cache: []const u8,
    consumers_cache: []const u8,
    compiled: []const u8,
    /// The package's options as the consumer gives them, `name=value`.
    define: []const []const u8 = &.{},
    /// A package the consumer's build takes, `<hash>=<path>`.
    package_place: []const []const u8 = &.{},
    /// A function of the package's build.zig that makes a module.
    functions: []const []const u8 = &.{},
    /// The project calls no function, and its store holds none of the package's lazy packages.
    plain: bool = false,
    modules: []const []const u8 = &.{},

    pub const spec: ensign.Spec(@This()) = .{
        .name = "preflight-consumer",
        .about = "Check the graph plain zig build fetches for a package, then build a project that depends on it",
        .options = .{
            .zig = .{ .positional = true, .help = "The Zig that builds the consumer" },
            .project = .{ .positional = true, .hint = .directory, .help = "Where the consumer project is written" },
            .packages = .{ .positional = true, .hint = .directory, .help = "Where the consumer's packages are gathered anew" },
            .root = .{ .positional = true, .hint = .directory, .help = "The package's root" },
            .program = .{ .positional = true, .hint = .file, .help = "The consumer's program" },
            .package = .{ .positional = true, .help = "The package's name" },
            .global_cache = .{ .positional = true, .hint = .directory, .help = "The build's global cache" },
            .consumers_cache = .{ .positional = true, .hint = .directory, .help = "The consumers' global cache" },
            .compiled = .{ .positional = true, .hint = .directory, .help = "The local cache the consumer is compiled in" },
            .define = .{ .short = 'D', .value_name = "NAME=VALUE", .help = "An option the consumer passes the package" },
            .package_place = .{ .long = "package", .value_name = "HASH=PATH", .help = "A package the consumer's build takes" },
            .functions = .{ .long = "function", .value_name = "NAME", .help = "A function of the package's build.zig whose module the consumer imports" },
            .plain = .{ .negatable = false, .help = "Import the package's modules alone, with none of its lazy packages there" },
            .modules = .{ .positional = true, .help = "The package's modules the consumer imports" },
        },
    };
};

/// The file at `path`, locked until it is closed or this process ends: where another check of
/// `package` holds it, once that one has ended.
fn hold(io: std.Io, cwd: std.Io.Dir, path: []const u8, package: []const u8) !std.Io.File {
    if (std.Io.Dir.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
    return cwd.createFile(io, path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.WouldBlock => {
            try say(io, "check-consumer: another check of {s} runs in this package; this one starts when it ends\n", .{package});
            return cwd.createFile(io, path, .{ .truncate = false, .lock = .exclusive });
        },
        else => err,
    };
}

/// Checks the graph plain `zig build` fetches for the package, then writes the project and
/// builds it (`Arguments`). The consumer's build takes the packages from `packages`, which
/// this gathers anew.
pub fn main(init: std.process.Init) !void {
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const io = init.io;
    const args = ensign.parseOrExit(Arguments, init);
    const cwd = std.Io.Dir.cwd();
    // One check of the package at a time: the project and its packages are at one path, written anew.
    const alone = try hold(io, cwd, try a.print("{s}.lock", .{args.project}), args.package);
    defer alone.close(io);
    var dir = try cwd.createDirPathOpen(io, args.project, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "src");
    const directory = try cwd.realPathFileAlloc(io, args.project, a);
    const root = try cwd.realPathFileAlloc(io, args.root, a);
    const in_place = try std.Io.Dir.path.relativeAlloc(a, directory, null, directory, root);
    std.mem.replaceScalar(u8, in_place, '\\', '/');
    var package_dir: OwnedDir = .init(try cwd.openDir(io, root, .{}));
    defer package_dir.deinit(io);
    const package_manifest = try input.file(io, package_dir.borrow().*, "build.zig.zon", a, .manifest);
    var dependency_options: std.ArrayList(Option) = .empty;
    for (args.define) |define| try dependency_options.append(a, try parseOption(define));
    var system = try gatherStart(io, cwd, args.packages);
    defer system.close(io);
    const places = try a.alloc(Place, args.package_place.len);
    for (args.package_place, places) |given, *each| {
        const hash, const path = std.mem.cutScalar(u8, given, '=') orelse return error.InvalidPackageArgument;
        each.* = .{ .hash = hash, .path = path };
    }
    const always: ?Always = if (args.plain) try alwaysFetched(a, io, root, package_manifest, places) else null;
    // Each lazy package comes with one that is not: there is nothing to leave out.
    if (always) |found| if (found.lazy.len == 0) return;
    // Whether the packages are copied, which the check says once.
    var copying = false;
    for (places) |each| {
        if (always) |found| if (!found.packages.contains(each.hash)) continue;
        if (try place(io, a, system, each.hash, each.path) == .copied and !copying) {
            copying = true;
            try say(io, "check-consumer: this system refused a link to a package, so the consumer's packages are copied, which takes longer\n", .{});
        }
    }
    const shape: Shape = .{ .package = args.package, .modules = args.modules, .options = dependency_options.items, .functions = args.functions, .plain = args.plain };
    var global: OwnedDir = .init(try cwd.openDir(io, args.global_cache, .{}));
    defer global.deinit(io);
    // The other project's run reads the graph, which is the same for both.
    if (!args.plain) try checkGraph(a, io, package_dir.borrow().*, package_manifest, shape.package, global.borrow().*);
    // The plain project's build writes its own.
    if (!args.plain) try dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = try input.file(io, cwd, args.program, a, .program) });
    const relative = if (try fetched(a, io, root, dir, directory, package_manifest)) fetched_name else in_place;
    try dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try manifest(a, shape.package, relative) });
    try dir.writeFile(io, .{ .sub_path = "build.zig", .data = try script(a, shape) });
    var env = try init.environ_map.clone(a);
    var consumers = try cwd.createDirPathOpen(io, args.consumers_cache, .{});
    defer consumers.close(io);
    if (try shareCompiled(io, a, global.borrow().*, try cwd.realPathFileAlloc(io, args.global_cache, a), consumers) == .apart) {
        try say(io, "check-consumer: this system refused a link to Zig's own cache, so the consumer's build compiles Zig's build tools and compiler_rt anew, which takes longer\n", .{});
    }
    try cwd.createDirPath(io, args.compiled);
    try env.put("ZIG_GLOBAL_CACHE_DIR", try cwd.realPathFileAlloc(io, args.consumers_cache, a));
    const packages = try cwd.realPathFileAlloc(io, args.packages, a);
    const argv = try jobs_given.held(a, &.{ args.zig, "build", "--cache-dir", try cwd.realPathFileAlloc(io, args.compiled, a), "--system", packages }, try jobs_given.from(init.environ_map));
    if (always) |found| return buildPlain(a, io, .{ .argv = argv, .cwd = .{ .path = directory }, .environ_map = &env }, shape.package, found.lazy);
    var child = try conduit.Child.spawn(a, io, .{ .argv = argv, .cwd = directory, .environ = &env });
    defer child.deinit(io);
    if (!conduit.succeeded(try child.wait(io))) {
        // Which configuration failed: its options, as the dependency took them.
        var buffer: [1024]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(io, &buffer);
        try stderr.interface.print("check-consumer: {s} failed to build with", .{shape.package});
        if (shape.options.len == 0) try stderr.interface.writeAll(" no options");
        for (shape.options) |option| switch (option.value) {
            .flag => |flag| try stderr.interface.print(" .{s} = {}", .{ option.name, flag }),
            .number => |number| try stderr.interface.print(" .{s} = {d}", .{ option.name, number }),
            .text => |value| try stderr.interface.print(" .{s} = \"{s}\"", .{ option.name, value }),
        };
        try stderr.interface.writeAll("\n");
        try stderr.interface.flush();
        std.process.exit(1);
    }
}

/// Writes a line of the check's own to the error output.
fn say(io: std.Io, comptime format: []const u8, args: anytype) !void {
    var buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &buffer);
    try stderr.interface.print(format, args);
    try stderr.interface.flush();
}

/// Ends the check where the graph plain `zig build` fetches for the package (`plain.read`) holds
/// one package at two revisions, or is not all in the store. A consumer that builds without bay
/// takes every pin as written: two packages that pin a third at two revisions link both, which
/// bay's one selection hides.
fn checkGraph(a: std.mem.Allocator, io: std.Io, home: std.Io.Dir, package_manifest: []const u8, package: []const u8, global: std.Io.Dir) !void {
    const graph = try plain.read(a, io, home, package_manifest, package, global);
    if (graph.missing.len == 0 and graph.conflicts.len == 0) return;
    var buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &buffer);
    // Conflicts among the packages read are no less conflicts with some unread.
    try plain.describe(&stderr.interface, graph.conflicts);
    if (graph.missing.len != 0) {
        try stderr.interface.print("error: check-consumer: {s}'s graph as plain zig builds it is not all fetched, and this check fetches nothing: `preflight fetch` does (the build's {s} step)\n", .{ package, fetch_step });
        try plain.describeMissing(&stderr.interface, graph.missing);
    }
    try stderr.interface.flush();
    std.process.exit(1);
}

/// A package the consumer's build may take: its hash, and where it is.
const Place = struct { hash: []const u8, path: []const u8 };

/// What a project that calls none of the package's functions fetches.
const Always = struct {
    /// The hashes of the packages in its store.
    packages: std.array_hash_map.String(void),
    /// The package's lazy dependencies that are not among them.
    lazy: []const nested.Pin,
};

/// The packages every project that names the package fetches, of those at `places`: what its
/// manifest, `manifest_text` at `root`, depends on and not as lazy, with what each of those
/// depends on in turn. A lazy dependency of one of them is there where this build fetched it, for
/// that package's own `build` may ask for it, but for one the package has as lazy itself.
fn alwaysFetched(a: std.mem.Allocator, io: std.Io, root: []const u8, manifest_text: []const u8, places: []const Place) !Always {
    const own = try nested.takenIn(a, manifest_text);
    var packages: std.array_hash_map.String(void) = .empty;
    // The directories whose manifests are read: a package taken by path has no hash.
    var walked: std.array_hash_map.String(void) = .empty;
    try walked.put(a, try std.Io.Dir.path.resolveAlloc(a, &.{root}), {});
    var pending: std.ArrayList(struct { directory: []const u8, taken: nested.Taken }) = .empty;
    try pending.append(a, .{ .directory = root, .taken = own });
    while (pending.pop()) |each| {
        var directories: std.ArrayList([]const u8) = .empty;
        for (each.taken.paths) |dependency| try directories.append(a, try std.Io.Dir.path.resolveAlloc(a, &.{ each.directory, dependency.path }));
        for (each.taken.pins) |pin| {
            if (pin.lazy and isLazyIn(own.pins, pin.hash)) continue;
            const at = for (places) |placed| {
                if (std.mem.eql(u8, placed.hash, pin.hash)) break placed.path;
            } else continue;
            if ((try packages.getOrPut(a, pin.hash)).found_existing) continue;
            try directories.append(a, try std.Io.Dir.path.resolveAlloc(a, &.{at}));
        }
        for (directories.items) |directory| {
            if ((try walked.getOrPut(a, directory)).found_existing) continue;
            const text = input.file(io, std.Io.Dir.cwd(), try std.Io.Dir.path.join(a, &.{ directory, "build.zig.zon" }), a, .manifest) catch |err| switch (err) {
                // A package with no manifest depends on nothing.
                error.FileNotFound, error.NotDir => continue,
                else => return err,
            };
            try pending.append(a, .{ .directory = directory, .taken = try nested.takenIn(a, text) });
        }
    }
    var lazy: std.ArrayList(nested.Pin) = .empty;
    for (own.pins) |pin| if (pin.lazy and !packages.contains(pin.hash)) try lazy.append(a, pin);
    return .{ .packages = packages, .lazy = lazy.items };
}

/// Whether one of `pins` is the package `hash`, as lazy.
fn isLazyIn(pins: []const nested.Pin, hash: []const u8) bool {
    for (pins) |pin| if (pin.lazy and std.mem.eql(u8, pin.hash, hash)) return true;
    return false;
}

/// Runs `command`, the build of the project that calls no function, and ends the check where it
/// fails: naming each of `lazy` the build asked for, which its store does not hold.
fn buildPlain(a: std.mem.Allocator, io: std.Io, command: std.process.RunOptions, package: []const u8, lazy: []const nested.Pin) !void {
    const ran = try input.run(a, io, command, .build);
    if (ran.term.success()) return;
    try say(io, "{s}{s}", .{ ran.stderr, try refusal(a, package, ran.stderr, lazy) });
    std.process.exit(1);
}

/// Why the project that calls no function did not build, from what Zig said of it: a line for each
/// of `lazy` the build asked for. Zig names a lazy package it lacks by its hash, and none of them
/// is in the project's store, so no other line of it has one.
fn refusal(a: std.mem.Allocator, package: []const u8, said: []const u8, lazy: []const nested.Pin) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    for (lazy) |pin| if (std.mem.find(u8, said, pin.hash) != null) try out.writer.print(
        "check-consumer: `build` in {s}'s build.zig asks for {s} ({s}), a lazy dependency, so a project that calls none of its functions fetches it too: ask for it in the public function that makes the module it is for\n",
        .{ package, pin.name, pin.hash },
    );
    if (out.written().len == 0) try out.writer.print("check-consumer: {s} failed to build for a project that gives it no options and calls none of its functions\n", .{package});
    return out.written();
}

/// The plain project's program, made by its build: what it imports of `shape.modules` is what the
/// package exports as that build configures it, and nothing else.
fn plainProgram(w: *std.Io.Writer, shape: Shape) !void {
    try w.writeAll("    const wanted = [_][]const u8{");
    for (shape.modules, 0..) |module, i| try w.print("{s}\"{f}\"", .{ if (i == 0) " " else ", ", std.zig.fmtString(module) });
    try w.writeAll(
        \\ };
        \\    var program: []const u8 = "pub fn main() void {}\n";
        \\    for (wanted) |name| if (package.builder.modules.contains(name)) {
        \\        program = b.fmt("{s}comptime {{\n    _ = @import(\"{f}\");\n}}\n", .{ program, std.zig.fmtString(name) });
        \\    };
        \\    const exe = b.addExecutable(.{ .name = "consumer", .root_module = b.createModule(.{
        \\        .root_source_file = b.addWriteFiles().add("main.zig", program),
        \\        .target = target,
        \\        .optimize = optimize,
        \\    }) });
        \\    for (wanted) |name| if (package.builder.modules.get(name)) |module| exe.root_module.addImport(name, module);
        \\
    );
}

/// The directories of Zig's global cache that hold what it compiled (its build tools, the
/// `maker` above all, compiler_rt and the like) and its scratch, from which it renames into
/// them: every one but the packages (`p`), which stay the consumers' own.
const compiled_dirs = [_][]const u8{ "h", "o", "z", "b", "tmp" };

/// Links each of the consumers' global cache's `compiled_dirs` to the build's own, so a
/// consumer's build takes what the build compiled. A cache of their own compiled Zig's
/// `maker` from cold in each job's first consumer build (54 s on a Mac at rest, more on a
/// hosted runner), and the fixture tests' first consumer check with it. A link to another cache,
/// an earlier check's, is made again; a directory there already (an earlier preflight's) holds
/// what it compiled and is kept. Where the system
/// refuses a link, the consumers keep directories of their own: `.apart`, which the check says.
fn shareCompiled(io: std.Io, a: std.mem.Allocator, global: std.Io.Dir, global_path: []const u8, consumers: std.Io.Dir) !enum { shared, apart } {
    for (compiled_dirs) |name| {
        // One there is kept whatever holds it: a link to a directory elsewhere is Zig's to follow.
        global.createDir(io, name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const target = try std.Io.Dir.path.join(a, &.{ global_path, name });
        // Again where a link is deleted for leading elsewhere: another configuration's check may
        // do as much at once.
        for (0..3) |_| {
            // What is there is looked at before a link is made: Windows makes one by opening its
            // name, which follows a link already there. Where that one's target is gone the open
            // fails with `FileNotFound`, or makes the target anew and turns it into the link, in
            // the cache the old link led to.
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (input.link(io, consumers, name, &buffer)) |led| {
                if (std.mem.eql(u8, led, target)) break;
                consumers.deleteTree(io, name) catch |undeleted| switch (undeleted) {
                    error.AccessDenied, error.PermissionDenied => return .apart,
                    else => return undeleted,
                };
            } else |unread| switch (unread) {
                // A directory of an earlier preflight's.
                error.NotLink => break,
                error.FileNotFound => {},
                else => return unread,
            }
            consumers.symLink(io, target, name, .{ .is_directory = true }) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                error.AccessDenied, error.PermissionDenied => return .apart,
                else => return err,
            };
            break;
        }
    }
    return .shared;
}

/// The directory the consumer's build takes its packages from (`--system`), emptied: what an
/// earlier check put there is a link or a copy, and the packages it names are elsewhere.
fn gatherStart(io: std.Io, cwd: std.Io.Dir, path: []const u8) !std.Io.Dir {
    try cwd.deleteTree(io, path);
    return cwd.createDirPathOpen(io, path, .{});
}

/// The package `hash`, at `path`, as the consumer's build finds it among its packages: a link
/// to it, on every system, which the next check's `gatherStart` unlinks without entering. A
/// system that refuses the link gets a copy, as Zig copies a fixture's packages without one,
/// and the check says so.
fn place(io: std.Io, a: std.mem.Allocator, system: std.Io.Dir, hash: []const u8, path: []const u8) !enum { linked, copied } {
    // The build names it from where it runs, as this program does; a link names it from where
    // the link is, so it takes the whole path.
    const whole = try std.Io.Dir.cwd().realPathFileAlloc(io, path, a);
    if (system.symLink(io, whole, hash, .{ .is_directory = true })) |_| return .linked else |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => {},
        else => return err,
    }
    var from = try std.Io.Dir.cwd().openDir(io, whole, .{ .iterate = true });
    defer from.close(io);
    var to = try system.createDirPathOpen(io, hash, .{});
    defer to.close(io);
    var entries = from.iterate();
    while (try entries.next(io)) |entry| try nested.copy(io, a, from, to, entry.name);
    return .copied;
}

/// Where the project keeps the package as a fetch gives it.
const fetched_name = "package";

/// The package as a consumer's fetch gives it, written to `fetched_name` under the project
/// (`project`, at `directory`): only what `manifest`'s `.paths` lists of `root`, so a file the
/// build reads and the manifest leaves out fails here as it fails for a consumer. The path
/// dependencies of the manifest are written relative to where it now is. False, and nothing
/// written, where `.paths` ships the whole directory (`""`) or the manifest does not parse,
/// which Zig then reports reading the package where it is.
fn fetched(a: std.mem.Allocator, io: std.Io, root: []const u8, project: std.Io.Dir, directory: []const u8, manifest_text: []const u8) !bool {
    const listed = (try shippedPaths(a, manifest_text)) orelse return false;
    for (listed) |path| if (path.len == 0) return false;
    try project.deleteTree(io, fetched_name);
    var to = try project.createDirPathOpen(io, fetched_name, .{});
    defer to.close(io);
    var from = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer from.close(io);
    for (listed) |path| {
        if (std.mem.eql(u8, path, "build.zig.zon")) continue;
        // A path the manifest names and the package lacks is the paths check's to report.
        nested.copy(io, a, from, to, path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |other| return other,
        };
    }
    const placed = try std.Io.Dir.path.join(a, &.{ directory, fetched_name });
    try to.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try nested.relocate(a, manifest_text, root, placed) });
    return true;
}

/// The manifest's `.paths`, each as Zig resolves it (`./` and a closing `/` gone, `""` the whole
/// directory), or null where it does not parse or names none.
fn shippedPaths(a: std.mem.Allocator, manifest_text: []const u8) !?[]const []const u8 {
    const paths = shippedAsWritten(a, manifest_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidManifest => return null,
    };
    const out = try a.alloc([]const u8, paths.len);
    for (paths, out) |path, *clean| {
        const whole = try std.Io.Dir.path.resolveAllocPosix(a, &.{path});
        clean.* = if (std.mem.eql(u8, whole, ".")) "" else whole;
    }
    return out;
}

fn shippedAsWritten(a: std.mem.Allocator, manifest_text: []const u8) zon_text.Tree.Error![]const []const u8 {
    var said: []const u8 = "";
    const read: zon_text.Manifest = try .init(a, manifest_text, &said);
    return read.paths();
}

/// `name=bool:false`, `name=i64:3` or `name=str:text`.
fn parseOption(text: []const u8) !Option {
    const equals = std.mem.findScalar(u8, text, '=') orelse return error.InvalidDependencyOption;
    const name = text[0..equals];
    const kind, const value = std.mem.cutScalar(u8, text[equals + 1 ..], ':') orelse return error.InvalidDependencyOption;
    if (name.len == 0) return error.InvalidDependencyOption;
    if (std.mem.eql(u8, kind, "bool")) return .{ .name = name, .value = .{ .flag = std.mem.eql(u8, value, "true") } };
    if (std.mem.eql(u8, kind, "i64")) return .{ .name = name, .value = .{ .number = try std.fmt.parseInt(i64, value, 10) } };
    if (std.mem.eql(u8, kind, "str")) return .{ .name = name, .value = .{ .text = value } };
    return error.InvalidDependencyOption;
}

fn manifest(a: std.mem.Allocator, package: []const u8, path: []const u8) ![]const u8 {
    return a.print(
        \\.{{
        \\    .name = .consumer,
        \\    .version = "0.0.0",
        \\    .fingerprint = 0x705b37272f017aed,
        \\    .minimum_zig_version = "0.17.0",
        \\    .dependencies = .{{ .{f} = .{{ .path = "{f}" }} }},
        \\    .paths = .{{""}},
        \\}}
        \\
    , .{ std.zig.fmtId(package), std.zig.fmtString(path) });
}

fn script(a: std.mem.Allocator, shape: Shape) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("const std = @import(\"std\");\n");
    if (shape.functions.len != 0) try w.print("const made_by = @import(\"{f}\");\n", .{std.zig.fmtString(shape.package)});
    try w.writeAll(
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\
    );
    try w.print("    const package = b.dependency(\"{f}\", .{{ .target = target, .optimize = optimize", .{std.zig.fmtString(shape.package)});
    for (shape.options) |option| switch (option.value) {
        .flag => |flag| try w.print(", .{f} = {}", .{ std.zig.fmtIdPU(option.name), flag }),
        .number => |number| try w.print(", .{f} = {d}", .{ std.zig.fmtIdPU(option.name), number }),
        .text => |text| try w.print(", .{f} = \"{f}\"", .{ std.zig.fmtIdPU(option.name), std.zig.fmtString(text) }),
    };
    try w.writeAll(" });\n");
    if (shape.plain) {
        try plainProgram(w, shape);
        try w.writeAll("    b.installArtifact(exe);\n}\n");
        return out.written();
    }
    try w.writeAll("    const exe = b.addExecutable(.{ .name = \"consumer\", ");
    try w.writeAll(".root_module = b.createModule(.{\n        .root_source_file = b.path(\"src/main.zig\"),\n        .target = target,\n        .optimize = optimize,\n        .imports = &.{\n");
    for (shape.modules) |module| try w.print("            .{{ .name = \"{f}\", .module = package.module(\"{f}\") }},\n", .{ std.zig.fmtString(module), std.zig.fmtString(module) });
    try w.writeAll("        },\n    }) });\n");
    if (shape.functions.len != 0) try calls(w, shape);
    try w.writeAll("    b.installArtifact(exe);\n}\n");
    return out.written();
}

/// The consumer's calls of `shape.functions`, each module imported under every name the package
/// keeps it by. All are called before any answer is read, so one pass asks for every lazy package,
/// and each is called twice, as two users of the package in one build call it: both get one module.
fn calls(w: *std.Io.Writer, shape: Shape) !void {
    try w.writeAll("    const asked = [_]struct { function: []const u8, module: ?*std.Build.Module, again: ?*std.Build.Module }{\n");
    for (shape.functions) |function| try w.print("        .{{ .function = \"{f}\", .module = made_by.{f}(package), .again = made_by.{f}(package) }},\n", .{ std.zig.fmtString(function), std.zig.fmtIdPU(function), std.zig.fmtIdPU(function) });
    try w.print("    }};\n    const maker = \"{f}\";\n", .{std.zig.fmtString(shape.package)});
    try w.writeAll(
        \\    for (asked) |each| {
        \\        const module = each.module orelse {
        \\            // A package it is built from is still to be fetched: Zig fetches it and configures again.
        \\            if (b.graph.needed_lazy_dependencies.count() != 0) return;
        \\            b.getInstallStep().dependOn(&b.addFail(b.fmt("check-consumer: {s} of {s}'s build.zig returns no module, with nothing left to fetch", .{ each.function, maker })).step);
        \\            continue;
        \\        };
        \\        if (each.again != module) b.getInstallStep().dependOn(&b.addFail(b.fmt("check-consumer: {s} of {s}'s build.zig makes another module when it is asked again: keep the first and return it", .{ each.function, maker })).step);
        \\        var named = false;
        \\        for (package.builder.modules.keys(), package.builder.modules.values()) |name, kept| if (kept == module) {
        \\            exe.root_module.addImport(name, module);
        \\            named = true;
        \\        };
        \\        if (!named) b.getInstallStep().dependOn(&b.addFail(b.fmt("check-consumer: {s} of {s}'s build.zig returns a module the package keeps under no name: make it with addModule, whose name is what a program imports", .{ each.function, maker })).step);
        \\    }
        \\
    );
}

test "the generated consumer imports each named module from the package" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try script(a, .{ .package = "conduit", .modules = &.{ "conduit", "conduit.tty" } });
    try std.testing.expect(std.mem.find(u8, text, "b.dependency(\"conduit\"") != null);
    try std.testing.expect(std.mem.find(u8, text, ".{ .name = \"conduit.tty\", .module = package.module(\"conduit.tty\") }") != null);
    const single = try script(a, .{ .package = "strand", .modules = &.{"strand"} });
    try std.testing.expect(std.mem.find(u8, single, ".{ .name = \"strand\", .module = package.module(\"strand\") }") != null);
    const optioned = try script(a, .{ .package = "relic", .modules = &.{"relic"}, .options = &.{ .{ .name = "http", .value = .{ .flag = false } }, .{ .name = "level", .value = .{ .number = 2 } }, .{ .name = "mode", .value = .{ .text = "lazy" } } } });
    try std.testing.expect(std.mem.find(u8, optioned, "b.dependency(\"relic\", .{ .target = target, .optimize = optimize, .http = false, .level = 2, .mode = \"lazy\" })") != null);
    const parsed = try parseOption("http=bool:false");
    try std.testing.expectEqualStrings("http", parsed.name);
    try std.testing.expect(!parsed.value.flag);
    try std.testing.expectError(error.InvalidDependencyOption, parseOption("http"));
    try std.testing.expectError(error.InvalidDependencyOption, parseOption("http=float:1"));
    const zon = try manifest(a, "strand", "../..");
    try std.testing.expect(std.mem.find(u8, zon, ".dependencies = .{ .strand = .{ .path = \"../..\" } }") != null);
}

test "the generated consumer calls each function that makes a module and imports what it returns; one that names none calls none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try script(a, .{ .package = "parley", .modules = &.{"parley"}, .functions = &.{ "oauth", "error" } });
    for ([_][]const u8{
        "const made_by = @import(\"parley\");\n",
        ".{ .name = \"parley\", .module = package.module(\"parley\") }",
        ".{ .function = \"oauth\", .module = made_by.oauth(package), .again = made_by.oauth(package) }",
        ".{ .function = \"error\", .module = made_by.@\"error\"(package), .again = made_by.@\"error\"(package) }",
        "exe.root_module.addImport(name, module);",
    }) |line| {
        errdefer std.debug.print("{s}\nin\n{s}\n", .{ line, text });
        try std.testing.expect(std.mem.find(u8, text, line) != null);
    }
    // Every function is called before the first answer is read, and before the program is installed.
    const read = std.mem.find(u8, text, "for (asked)").?;
    try std.testing.expect(std.mem.findLast(u8, text, "(package) }").? < read);
    try std.testing.expect(std.mem.find(u8, text, "b.installArtifact(exe)").? > read);
    const tree = try std.zig.Ast.parse(a, try a.dupeSentinel(u8, text, 0), .{});
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
    const none = try script(a, .{ .package = "parley", .modules = &.{"parley"} });
    try std.testing.expect(std.mem.find(u8, none, "made_by") == null and std.mem.find(u8, none, "asked") == null);
}

test "the project that calls no function imports the modules the package exports to it, and names nothing of build.zig" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try script(a, .{ .package = "parley", .modules = &.{ "parley", "parley.wire" }, .plain = true });
    for ([_][]const u8{
        "const wanted = [_][]const u8{ \"parley\", \"parley.wire\" };\n",
        "if (package.builder.modules.contains(name)) {",
        "if (package.builder.modules.get(name)) |module| exe.root_module.addImport(name, module);",
    }) |line| {
        errdefer std.debug.print("{s}\nin\n{s}\n", .{ line, text });
        try std.testing.expect(std.mem.find(u8, text, line) != null);
    }
    // A module the package makes behind an option it is not given is none it lacks.
    try std.testing.expect(std.mem.find(u8, text, "package.module(") == null and std.mem.find(u8, text, "made_by") == null);
    const tree = try std.zig.Ast.parse(a, try a.dupeSentinel(u8, text, 0), .{});
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
}

test "the store of a project that calls no function holds what the package always fetches, and none of its lazy packages but one that comes with those" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const manifests = [_]struct { []const u8, []const u8 }{
        // Its own lazy packages are `tls` and `text`; `text` comes with `codec` all the same.
        .{ "root", ".{ .dependencies = .{ .core = .{ .url = \"u\", .hash = \"core-1\" }, .near = .{ .path = \"near\" }, .tls = .{ .url = \"u\", .hash = \"tls-1\", .lazy = true }, .text = .{ .url = \"u\", .hash = \"text-1\", .lazy = true } } }" },
        // One taken by path, which takes the package back by path.
        .{ "root/near", ".{ .dependencies = .{ .codec = .{ .url = \"u\", .hash = \"codec-1\" }, .up = .{ .path = \"..\" } } }" },
        // `core` may ask for its own lazy packages, `sockets` and `unfetched`; `tls` is the root's to ask for.
        .{ "core", ".{ .dependencies = .{ .tls = .{ .url = \"u\", .hash = \"tls-1\", .lazy = true }, .sockets = .{ .url = \"u\", .hash = \"sockets-1\", .lazy = true }, .unfetched = .{ .url = \"u\", .hash = \"unfetched-1\", .lazy = true } } }" },
        .{ "codec", ".{ .dependencies = .{ .text = .{ .url = \"u\", .hash = \"text-1\" } } }" },
        .{ "text", ".{ .dependencies = .{} }" },
        // Reached through `tls` alone.
        .{ "tls", ".{ .dependencies = .{ .keys = .{ .url = \"u\", .hash = \"keys-1\" } } }" },
        .{ "keys", ".{ .dependencies = .{} }" },
    };
    for (manifests) |each| {
        try tmp.dir.createDirPath(io, each[0]);
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/build.zig.zon", .{each[0]}), .data = each[1] });
    }
    // A package with no manifest.
    try tmp.dir.createDirPath(io, "sockets");
    var places: std.ArrayList(Place) = .empty;
    for ([_][]const u8{ "core", "codec", "text", "tls", "keys", "sockets" }) |name| try places.append(a, .{ .hash = try a.print("{s}-1", .{name}), .path = try tmp.dir.realPathFileAlloc(io, name, a) });
    const found = try alwaysFetched(a, io, try tmp.dir.realPathFileAlloc(io, "root", a), manifests[0][1], places.items);
    for ([_][]const u8{ "core-1", "codec-1", "text-1", "sockets-1" }) |hash| {
        errdefer std.debug.print("{s} is not there\n", .{hash});
        try std.testing.expect(found.packages.contains(hash));
    }
    try std.testing.expectEqual(@as(usize, 4), found.packages.count());
    try std.testing.expectEqual(@as(usize, 1), found.lazy.len);
    try std.testing.expectEqualStrings("tls", found.lazy[0].name);
}

test "a build that asked for a lazy package is refused by the package's name and its build.zig, and one that failed otherwise is not" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lazy = [_]nested.Pin{ .{ .name = "tls", .url = "u", .hash = "tls-0.1.0-x", .lazy = true }, .{ .name = "json", .url = "u", .hash = "json-0.2.0-x", .lazy = true } };
    try std.testing.expectEqualStrings(
        "check-consumer: `build` in mail's build.zig asks for tls (tls-0.1.0-x), a lazy dependency, so a project that calls none of its functions fetches it too: ask for it in the public function that makes the module it is for\n",
        try refusal(a, "mail", "info: fetching lazy dependency tls-0.1.0-x\nerror: lazy dependency package not found: /packages/tls-0.1.0-x\n", &lazy),
    );
    try std.testing.expectEqualStrings(
        "check-consumer: mail failed to build for a project that gives it no options and calls none of its functions\n",
        try refusal(a, "mail", "src/mail.zig:1:1: error: expected type expression\n", &lazy),
    );
}

test "the consumer's package is what .paths lists: a file the manifest leaves out is not there, a path dependency still resolves" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pkg/src");
    try tmp.dir.createDirPath(io, "pkg/ci");
    try tmp.dir.createDirPath(io, "project");
    const text = ".{ .name = .p, .dependencies = .{ .near = .{ .path = \"../near\" } }, .paths = .{ \"build.zig\", \"build.zig.zon\", \"src\", \"ci/lists.zig\", \"README.md\" } }";
    for ([_][]const u8{ "pkg/build.zig", "pkg/src/root.zig", "pkg/ci/lists.zig", "pkg/ci/other.zig" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, "pkg", a);
    const directory = try tmp.dir.realPathFileAlloc(io, "project", a);
    var project = try tmp.dir.openDir(io, "project", .{});
    defer project.close(io);
    try std.testing.expect(try fetched(a, io, root, project, directory, text));
    for ([_][]const u8{ "package/build.zig", "package/src/root.zig", "package/ci/lists.zig" }) |path| _ = try project.statFile(io, path, .{});
    try std.testing.expectError(error.FileNotFound, project.statFile(io, "package/ci/other.zig", .{}));
    const written = try aegis.own.readFile(io, project, "package/build.zig.zon", a, .fromRaw(4096));
    try std.testing.expect(std.mem.find(u8, written, ".path = \"../../near\"") != null);
    // The whole directory shipped, or a manifest that does not parse: read where it is.
    for ([_][]const u8{ "", ".", "./" }) |whole| try std.testing.expect(!try fetched(a, io, root, project, directory, try a.print(".{{ .paths = .{{\"{s}\"}} }}", .{whole})));
    try std.testing.expect(!try fetched(a, io, root, project, directory, ".{ .paths = "));
}

test "a configuration is the base with its variation on top" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = [_]Option{ .{ .name = "http", .value = .{ .flag = true } }, .{ .name = "level", .value = .{ .number = 2 } } };
    const none = combined(a, &base, &.{});
    try std.testing.expectEqual(@as(usize, 2), none.len);
    const varied = combined(a, &base, &.{ .{ .name = "http", .value = .{ .flag = false } }, .{ .name = "lfs", .value = .{ .flag = false } } });
    try std.testing.expectEqual(@as(usize, 3), varied.len);
    try std.testing.expectEqualStrings("level", varied[0].name);
    try std.testing.expectEqualStrings("http", varied[1].name);
    try std.testing.expect(!varied[1].value.flag);
    try std.testing.expectEqualStrings("lfs", varied[2].name);
}

test "a module is optional where a configuration leaves it out" {
    const both: Declared = .{ .name = "both", .options = &.{} };
    const without: Declared = .{ .name = "no-lfs", .options = &.{.{ .name = "lfs", .value = .{ .flag = false } }}, .modules = &.{"relic"} };
    try std.testing.expect(!optional(&.{both}, "relic_lfs"));
    try std.testing.expect(optional(&.{ both, without }, "relic_lfs"));
    try std.testing.expect(!optional(&.{ both, without }, "relic"));
}

test "the consumers' cache takes what the build's cache compiled and keeps its packages apart; a directory of its own already is kept" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "global/o/abc");
    try tmp.dir.writeFile(io, .{ .sub_path = "global/o/abc/maker", .data = "compiled" });
    // A package as Zig 0.17 keeps one it fetched: its archive.
    try tmp.dir.createDirPath(io, "global/p");
    try tmp.dir.writeFile(io, .{ .sub_path = "global/p/pkg-0.0.0-x.tar.gz", .data = "" });
    // An earlier preflight's consumers' cache, with a `z` of its own.
    try tmp.dir.createDirPath(io, "consumers/z");
    try tmp.dir.writeFile(io, .{ .sub_path = "consumers/z/kept", .data = "" });
    var global = try tmp.dir.openDir(io, "global", .{});
    defer global.close(io);
    var consumers = try tmp.dir.openDir(io, "consumers", .{});
    defer consumers.close(io);
    const global_path = try tmp.dir.realPathFileAlloc(io, "global", a);
    // Where the system refuses links the check says so, and has nothing to assert here.
    if (try shareCompiled(io, a, global, global_path, consumers) == .apart) return error.SkipZigTest;
    try std.testing.expectEqualStrings("compiled", try consumers.readFileAlloc(io, "o/abc/maker", a, .limited(64)));
    // What a consumer's build writes there is the build's cache's.
    try consumers.writeFile(io, .{ .sub_path = "h/manifest.txt", .data = "" });
    try global.access(io, "h/manifest.txt", .{});
    try consumers.access(io, "z/kept", .{});
    try std.testing.expectError(error.FileNotFound, consumers.access(io, "p", .{}));
    // A second check, or another configuration's at once, finds them linked.
    try std.testing.expectEqual(.shared, try shareCompiled(io, a, global, global_path, consumers));
    // The build's cache is another now, and the one linked is gone.
    try tmp.dir.createDirPath(io, "moved");
    var moved = try tmp.dir.openDir(io, "moved", .{});
    defer moved.close(io);
    try tmp.dir.deleteTree(io, "global/o");
    try std.testing.expectEqual(.shared, try shareCompiled(io, a, moved, try tmp.dir.realPathFileAlloc(io, "moved", a), consumers));
    try consumers.createDirPath(io, "o/def");
    try moved.access(io, "o/def", .{});
    try consumers.access(io, "z/kept", .{});
    // One whose directories are links to another place, as a machine keeps what Zig compiled on
    // another disk.
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.symLink(io, try std.Io.Dir.path.join(a, &.{ global_path, "h" }), "elsewhere/o", .{ .is_directory = true });
    var elsewhere = try tmp.dir.openDir(io, "elsewhere", .{});
    defer elsewhere.close(io);
    try std.testing.expectEqual(.shared, try shareCompiled(io, a, elsewhere, try tmp.dir.realPathFileAlloc(io, "elsewhere", a), consumers));
    try consumers.access(io, "o/manifest.txt", .{});
}

/// An Io that makes a link as Windows does, on every system: by opening its name, which follows
/// a link already there.
const opening = struct {
    fn symLink(userdata: ?*anyopaque, dir: std.Io.Dir, target: []const u8, name: []const u8, flags: std.Io.Dir.SymLinkFlags) std.Io.Dir.SymLinkError!void {
        const io = std.testing.io;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const led = input.link(io, dir, name, &buffer) catch return io.vtable.dirSymLink(userdata, dir, target, name, flags); // safe: no link there, so nothing to follow
        return io.vtable.dirSymLink(userdata, dir, target, led, flags);
    }
};

test "a consumers' cache whose links lead to a cache that is gone is linked anew, and nothing is made where they led" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var vtable = std.testing.io.vtable.*;
    vtable.dirSymLink = opening.symLink;
    const as_windows: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    for ([_]std.Io{ std.testing.io, as_windows }) |io| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "consumers");
        var consumers = try tmp.dir.openDir(io, "consumers", .{});
        defer consumers.close(io);
        // The whole cache is gone, then only what it compiled.
        for ([_][]const []const u8{ &.{"whole"}, &.{ "part/h", "part/o", "part/z", "part/b", "part/tmp" } }, [_][]const u8{ "whole", "part" }) |deleted, name| {
            try tmp.dir.createDirPath(io, name);
            {
                var gone = try tmp.dir.openDir(io, name, .{});
                defer gone.close(io);
                if (try shareCompiled(io, a, gone, try tmp.dir.realPathFileAlloc(io, name, a), consumers) == .apart) return error.SkipZigTest;
            }
            for (deleted) |path| try tmp.dir.deleteTree(io, path);
            try tmp.dir.createDirPath(io, "global");
            var global = try tmp.dir.openDir(io, "global", .{});
            defer global.close(io);
            try std.testing.expectEqual(.shared, try shareCompiled(io, a, global, try tmp.dir.realPathFileAlloc(io, "global", a), consumers));
            for (compiled_dirs) |held| {
                const file = try std.Io.Dir.path.join(a, &.{ held, name });
                try consumers.writeFile(io, .{ .sub_path = file, .data = "" });
                try global.access(io, file, .{});
                try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, try std.Io.Dir.path.join(a, &.{ name, held }), .{}));
            }
        }
    }
}

test "a check of a package holds its project until it ends, and the next then takes it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = ".zig-cache/preflight-consumer.lock";
    {
        const first = try hold(io, tmp.dir, path, "pkg");
        defer first.close(io);
        try std.testing.expectError(error.WouldBlock, tmp.dir.createFile(io, path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }));
    }
    const next = try hold(io, tmp.dir, path, "pkg");
    next.close(io);
}

test "a package fetched by hash is copied for the consumer, one reached by path is not" {
    try std.testing.expect(byHash("aegis-0.1.17-rsxouvGhCAD_-g4V2I9sq2lY_uNA5M3zBHIw7uX4WfWt"));
    try std.testing.expect(byHash("N-V-__8AAK2jSwMxK2QTcDLqXDrakaAa7TS3ShXkjIic0xBt"));
    try std.testing.expect(!byHash("../../preflight"));
    try std.testing.expect(!byHash("/p/aegis-0.1.17-rsxouvGhCAD_-g4V2I9sq2lY_uNA5M3zBHIw7uX4WfWt/sub"));
    try std.testing.expect(!byHash("0f3a8c21d4e5b6a79f0e1d2c3b4a59687f6e5d4c3b2a19087f6e5d4c3b2a1908"));
}

test "the consumer check's program reads what add writes: its options, packages, functions, modules and which project it is apart" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const outcome = try ensign.parse(Arguments, arena.allocator(), &.{ "zig", "project", "packages", "root", "consumer.zig", "warp", "global", "consumers", "compiled", "-Dlevel=i64:2", "-Dc=bool:false", plain_flag, function_flag ++ "oauth", function_flag ++ "http", package_flag ++ "aegis-0.5.0-x=/p/aegis", "warp", "warp.zon" }, .{});
    const args = outcome.parsed;
    try std.testing.expectEqualStrings("warp", args.package);
    try std.testing.expectEqualStrings("consumers", args.consumers_cache);
    try std.testing.expectEqualStrings("compiled", args.compiled);
    try std.testing.expect(args.plain);
    try std.testing.expectEqual(@as(usize, 2), args.define.len);
    try std.testing.expectEqualStrings("level=i64:2", args.define[0]);
    try std.testing.expectEqualStrings("aegis-0.5.0-x=/p/aegis", args.package_place[0]);
    try std.testing.expectEqual(@as(usize, 2), args.functions.len);
    try std.testing.expectEqualStrings("oauth", args.functions[0]);
    try std.testing.expectEqualStrings("http", args.functions[1]);
    try std.testing.expectEqual(@as(usize, 2), args.modules.len);
    try std.testing.expectEqualStrings("warp.zon", args.modules[1]);
}
