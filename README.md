# preflight

preflight gives a Zig package one local gate and one hosted gate. The build helper
runs format, gantry structure rules, [glint](https://github.com/pedronaugusto/glint)'s
code rules, namespace layout and documented snippets, then the package's tests.
It is a build dependency; a consumer's module never imports it.

preflight supports Zig 0.17.0 and 0.17.1: its suite runs on 0.17.1, the Zig it is built with, and
each release of it carries its checks and bay built with either. A 0.18.0-dev
master build is accepted by the configured-build adapter and run by the hosted Zig master leg,
which never blocks a run: it is not a supported Zig. Neither test campaigns nor sanitizer runs
prove raw-pointer lifetimes.

## Install

Requires Zig 0.17. Add preflight as a tool with bay (0.5.2 or newer) at a release tag,
`bay add --tool git+https://github.com/pedronaugusto/preflight#v0.29.0`, which pins the tag
and the commit it names, or as a lazy dependency without bay; [Usage](#usage) shows both.

## Stability

preflight is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release (0.19
to 0.20): its CHANGELOG entry under `### Breaking` says what changed and lists the steps a
package takes. A patch release never breaks. A key of `ci/preflight.json` or
`ci/workflow.json` that the release does not read is refused by name, as an unknown key, with
the file it belongs in or the nearest key it does read; no release keeps a table of keys an earlier one read. The hosted
workflow a package commits is generated from its pinned preflight, and a run whose caller is
older than the pin stops before it builds (`preflight pin`), so a re-pin is followed by
`bay generate`.

See [the design](docs/design.md) for ownership and invariants.

## Usage

preflight is a program a package's development build runs, so it belongs in the package's
`.tools`. [bay](https://github.com/pedronaugusto/bay) keeps those out of what the package ships: a
project that depends on yours never sees preflight. It gives each a graph of its own: the
packages preflight is built from may be at other versions than the package's. With bay, adopting
it takes three steps and no configuration file:

1. `bay add --tool git+https://github.com/pedronaugusto/preflight#<commit>`.
2. In `build.zig`, the gate goes in `dev`, over the package as a dependency of the
   development build. This one is for the library and the program that `bay new example`
   makes, in place of its empty `dev`:

   ```zig
   pub fn dev(b: *std.Build, tools: type) void {
       const target = b.standardTargetOptions(.{});
       const optimize = b.standardOptimizeOption(.{});
       const package = b.dependency("example", .{ .target = target, .optimize = optimize });
       const test_step = b.step("test", "Run the tests");
       // The library's tests and the program's.
       for ([_]*std.Build.Module{ package.module("example"), package.artifact("example").root_module }) |tested| {
           test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tested })).step);
       }
       tools.preflight.addCi(b, package.builder, .{ .tests = test_step });
   }
   ```

3. In the project's git repository, generate the hosted workflow: `bay generate`.

`bay ci` runs the gate locally. In the program `bay new` makes it finds one thing to mend: Zig's
template greets with a `std.debug.print`, which the gate refuses outside tests (P005). Delete that
statement from `src/main.zig`, with the comment above it. The hosted gate builds bay beside the checks and runs
every step of a package that declares `.tools` or `.dev_dependencies` as `bay dev <step>`, so a
step named like one of bay's commands is still the step; one with neither runs `zig build`.
[sample/bay](sample/bay) is such a package: it ships with aegis and tests on shakedown, a
library its tests compile against and so a dev dependency, passing aegis's types between them,
so it compiles only when its build links one aegis, which bay makes whatever revisions the two
pin. preflight pinned in `.dev_dependencies` works too: its packages are then in that one graph.

Without bay, preflight is a lazy dependency, and `build` adds the gate over its own package:
pin it with `zig fetch --save=preflight git+https://github.com/pedronaugusto/preflight#<commit>`,
add `.lazy = true` to the entry, then
`@setEvalBranchQuota(100_000); if (b.pkg_hash.len == 0) if (b.lazyImport(@This(), "preflight")) |preflight| preflight.addCi(b, b, .{ .tests = test_step });`
after creating the test step, and `zig build generate`. The `pkg_hash` guard keeps a build of
the package as a dependency from asking for preflight, so its consumers fetch none of it. A
package preflight is built from (aegis, sweep, glint, gantry, shakedown) uses bay: as a
dependency it would make a cycle with preflight.

In `addCi(b, package, config)`, `b` is the build the steps and their `-D` options belong to,
and the one whose dependencies hold `preflight` and `shakedown`; `package` is the package
checked, whose sources, manifest, installed artifacts and modules the gate reads. With bay
they are the development build and the package; without it, one builder is both. The tests
the gate runs are a step of `b`, complete when `addCi` is called: it gives each test it
finds there preflight's runner, and the gate refuses one added after, by name.

Call `addCi` last, after every program and test of the package and after `addConsumerCheck`. It
chooses what glint reads types from and what `ci-check` compiles among what the build has
declared by then, and the lint fails on a program or test declared later, by name. What needs a
step `addCi` makes (`b.top_level_steps.get("ci")`) still follows it. A `build` that returns early on
some target, for want of a lazy package or because that target has less to build, calls it there too
(`defer preflight.addCi(...)` above the return): it declares the options every build of the lint
and of the hosted jobs is given, and Zig refuses an option the build does not declare.

Every push to a `land/` branch and every pull request then runs the ci tier on that commit
(the source checks, the suite in Debug on Linux, macOS and Windows, and the
package's compile in each configuration, each job within ten minutes), save a push that changes documentation alone
(`docs/**`, top-level Markdown), and a landing fast-forwards main only from a green head. main
runs no ci of its own: it takes those fast-forwards, whose commits ran it already. The release tier, the release modes and links,
runs on the head a release is cut from, and the nightly tier, the heavy legs, on main once a week
and on any head it is dispatched for. `bay release` tags a head once every job of its release tier
ran green there, in any run: its release run, or its ci and nightly runs where the nightly runs
every job the release tier has beside ci's. Locally, `bay ci` (`zig build ci`) is the ci tier's checks
on the machine at hand: the source checks and its tests.
Every option has a default: `glint.json` says what the package's sources and its test code are
and how a finding of the lint weighs, `ci/preflight.json` what the other source checks
hold, `ci/workflow.json` what the hosted gate runs, and `ci/layers.zig` a source layering
to enforce; a project needs none of them to start. `ci/preflight.lock.json` is preflight's own
record beside them ([The lock](#the-lock)), and `ci/plan.json` what the hosted jobs are, for
other tools to read ([docs/plan.md](docs/plan.md)): commit both, and edit neither. [sample/zero](sample/zero) is such a
project, and preflight's own gate runs it on every host.

`addCi` adds the steps its gate runs by name (`lint`, `lint-types`, `snippets`, `ci`, `ci-test`,
`ci-check`, `ci-link`, `ci-options`, `ci-coverage`, `ci-api-docs`, `ci-held-git`, `generate`, `plan`, `measured`,
`facts`, `cache`, `docs`, `fix`, `check-imports`, `surface`, `gate`, and with their options `bench`, `bench-build`, `bench-ab`, `fuzz`, `ci-fuzz`, `ci-properties`,
`hardened`, `hardened-fuzz`, `hardened-tsan`, and `addConsumerCheck`'s `check-consumer` and
`fetch-consumer`). A package that already has a step by one of those names keeps it, and that step
fails with a message naming the step to rename, since the gate would otherwise run it in place of
its own; so do the package's tests for each of `addCi`'s, which with bay is how a step of the
package's own build, one that knows nothing of preflight, is told.

`addCi` also makes `check` compile, without linking or running anything, all `ci-check` does
on the machine at hand: the tests, the programs they run (an example among them), the
installed artifacts, the public modules and the benchmarks in Debug, so a broken benchmark
fails `zig build check` (`bay check`) and not only `test`'s smoke run. With them come the
builds of the release tier's cross job: `check` runs `ci-check` for every configured target by Zig's analysis
alone (`-Dci-semantic`), so a test behind another system's branch, a Linux-only body on a Mac, fails
on the machine at hand rather than first in the hosted run, and so does a public function no test calls. One
target of each CPU but the machine's own compiles to objects. An error that only code generation or inline
assembly meets on another target of that CPU, or on the machine's own CPU under another system, is found by the
hosted suites and the release tier's cross job; `bay dev ci-check -Dtarget=<target>` compiles any one to objects here.
A build that takes `-Dtarget` gets them. The objects go from Zig's cache as they are compiled, since nothing reads them: Zig deletes none,
and knows an unchanged compile without its object. It also analyzes (`-Dci-semantic`, emitting nothing) the builds the
profile's runs make, each where the machine runs it: `ci-check` run again as the hardened,
fuzzing, ThreadSanitizer and coverage runs run the build, which wire the tests' graphs as the
plain build does not. A test module and the quarantine the hardened runner imports holding one
file, as shakedown's did, fails `check` and not first the hardened job. Each costs seconds where
the plain build is compiled (3 to 4 on preflight warm, 12 to 15 cold). One that defines `check` before `addCi` keeps its own, with these added, and one
without gets preflight's. Each target is a build of its own. It runs as many jobs at once as the build it is started in:
`zig build check -j3` holds each to `-j3`, and with it every build preflight starts, the lint's compiled roots,
the package's own `checks`, a consumer's build, a nested one, a hardened or fuzzing run. The builds of the profile's
runs that `check` analyzes start side by side and share the count: under `-j8` each of four takes two. Zig tells neither the
build script nor a run of its `-j`, so preflight reads it from the command line of the program that runs the
steps, on Linux, macOS, FreeBSD and Windows. `PREFLIGHT_JOBS=N` in the environment holds them as well, on every
system; where both are given, the fewer counts. A program of the package's own that starts a build finds the
count in `PREFLIGHT_JOBS`. A planned job leaves the targets to the release tier's cross-compile jobs.

`zig build lint` runs source checks, among them that a function of `build.zig` that calls `lazyImport` calls `@setEvalBranchQuota` first: std compares every package of the tree there at comptime, and a large tree passes the default 1000 branches. It also meets on the machine what a hosted run would refuse of each tier's jobs: the step each job runs, configured with the job's options, must be the build's, give preflight's runner every test it runs, and reach no step the build fails by name, nor may a step of the same build that it builds again, as the fuzz job builds the properties it fuzzes. The package's own checks run after it: `checks` in `ci/preflight.json` names steps of the package's build (`"checks": ["check-assets", "check-32-bit"]`), and `check-consumer` joins them wherever the build calls `addConsumerCheck`. They are one build, whose steps Zig's build runner runs side by side, and it runs only where the lint passed. A name the build has no step for is refused, and so is a step the lint itself sits under (`test`), which would run it again without end; a check that needs options or arguments of its own is a step that gives them. A passing lint prints each stage's phase (`preflight: phase glint: …`), and the checks' build its own, where a hosted job's log keeps them. `zig build ci` checks sources before running
tests. A watchdog in the shared test runner fails a test that makes no progress for
120 s, its Io teardown included, by name, phase and seed, in local runs too: progress is
the CPU time of the test's process tree, every process it started included, read from outside
the tests' process, whose descriptors a test may count, so a deadlock
or a wait nothing completes fails, and a test a busy machine slows still uses CPU time and
runs on. On Linux and macOS a test whose processes are ready to run and get no processor (niced,
beside a load) runs on too: running or waiting for one through half the limit is progress. A test's tree must use a tenth of the limit in CPU time within it, a tenth of a core:
a hung test's process can keep using a little, as a sanitizer's runtime thread does. A test that spins uses CPU time without end: one whose processes together have used
five times the bound (ten minutes of CPU time by default) fails the same way, however long that
took, locally too. In a hosted job a test still running 20 seconds before the job's deadline is
ended and named. A
package that needs another bound says why: `.test_timeout = .{ .bound = .{ .limit =
.fromSeconds(30), .reason = "..." } }`, or `.{ .off = "..." }` for a test runner of its
own or a single-threaded build, which otherwise fail the build by name. preflight
passes the build runner no `--test-timeout`; one given by hand bounds each test there
too. The shared runner also gives each test build std.debug's `Io` with every
operation under the calling task's cancel protection blocked, so a stack capture (one
`std.testing.allocator` makes) never takes a test's pending cancel: on macOS std's unwinder
takes a cancelable lock, and a cancel it took was lost. A test runner of its own keeps
std's, and with it that loss. In a hosted job, `std.testing.allocator` records no stack
trace per allocation (std's seven frames are a DWARF unwind each on macOS, most of some
suites' time); it still finds leaks, double frees and damaged blocks, and a test that leaks
runs again at once with the traces, so its failure says where each block was allocated. Every other child process preflight starts runs under one bound with its whole
process tree: the runs of its steps that are no test, and the builds the gate runs (a
cross-compile job's targets among them). Once the tree makes no progress (uses no CPU time, and waits for no processor)
for its bound, or at the hosted job's deadline, the tree is ended and the run fails naming its
step or target, its command and the last line it printed. A package's runs of the tests step
(an example, a generator, a benchmark's smoke run) may go 300 s without progress, locally too; a run that needs longer names its bound by its step's name, with its
reason: `.run_bounds = &.{.{ .step = "run exe example", .limit = .fromSeconds(900), .reason =
"..." }}`, and one naming no such run is refused. The rest have the job's deadline. A program
the host runs only through an emulator (`-fqemu`, `-fwine`) keeps the job's bound alone, since
Zig starts the emulator only for a run's first argument. `.test_log_level = .info` prints a library's `std.log.info` lines in its tests,
where Zig's runner prints `.warn` and above. `zig build check-imports -- --audit` exposes gantry's graph for inspection.
The runner runs the tests in a process of its own wherever it can start one, and
serving the build keeps the build's streams to itself: the tests get an empty stdin, and their stdout and stderr
reach the build through it. A process a test started that still holds that output two
seconds after the tests ended fails the run, named with its arguments on Linux and
macOS, where the build would otherwise wait for it and kill the runner a minute later
with no name. A crash's report reaches the build whole either way.
`-Dci-lint=false` leaves out glint's lint, and only it: a gate run while the lint is red by
ruling still runs the other source checks beside its tests (formatting, the declared
structure, namespace layout, package paths, and the documented snippets). The
hosted test jobs run `ci-test`, the tests alone, on each system; the source checks, which
read the same files on every system, run once. The lint has two halves: `lint -Dci-lint=false`
runs every source check but glint's, the configures of the hosted jobs' builds among them, and
`lint-types` compiles the roots glint takes its types from, Linux's and Windows' or with
`-Dci-release` every system's, and runs glint's lint over them.
`lint` runs both; the hosted plan runs the source half in the source checks and the types half
after the documented snippets, in their job (both in the nightly's source checks), as a cold
compile of the roots and the configures together outran one job of relic's.
Compiled caches never skip test execution: each gate runs the test binaries even
when their build products are already available.

A package with benchmarks gives them to `addCi` as `.bench = .{ .programs = &.{.{ .name
= "scan", .source = "bench/scan.zig" }}, .imports = Bench.importsFrom(benchImports), .target =
target, .optimize = optimize }`, where `benchImports(b, target, optimize)` builds the modules a
program imports in that mode (under bay, `tools.preflight.Bench.importsFrom` in `dev`). One whose
imports need state of its own embeds a `Bench.Imports` in that state and gives `&state.imports`,
whose `make(&state.imports, b, target, optimize)` gets the state back with `@fieldParentPtr`. `zig build bench` builds every program in ReleaseFast
under `zig-out/bench` and runs the timed ones one after another with no arguments
(`.timed = false` leaves out a tool such as a fixture writer); a program's own
arguments are for running it from `zig-out/bench` by hand, and each run has a
fresh, empty working directory for the fixtures it writes;
`zig build test` runs each once with `--smoke`, built in the test's mode, where a
program runs every point once at its smallest size. A repository with a `bench/`
directory and no `.bench` fails its tests by name.

`preflight.addConsumerCheck(b, package, .{ .package = "name", .program = package.path("ci/consumer.zig") })`
adds `check-consumer`, which the lint runs with the package's other checks (call it before `addCi`): it builds a generated project that depends on the package
by path with fetching off and a Zig cache of its own, so the build a consumer gets
cannot reach the package's CI dependencies or anything cached for them. Its packages are what a
fetch of the package brings, read from the package's manifest. `.modules` names the modules the
program imports. `.options` gives the package
the options a consumer would (`.{ .name = "http", .value = .{ .flag = false } }` builds it
without its optional HTTP), so that a feature a package makes optional is built both ways.
`.functions` names the public functions of the package's `build.zig` that make a module, each
`fn (*std.Build.Dependency) ?*std.Build.Module`, as a package gives a module whose lazy
dependency only the module's users fetch:

```zig
const package = b.dependency("mail", .{});
_ = http(package) orelse return; // the package's own `pub fn http`
tools.preflight.addConsumerCheck(b, package.builder, .{ .package = "mail", .program = package.path("ci/consumer.zig"), .functions = &.{"http"} });
```

The consumer's build calls each by name and the program imports what it returns under its
`addModule` name (`mail.http`). A null while a lazy dependency is still to be fetched is waited
out, as Zig does; a null with nothing left to fetch fails, naming the function. So does another
module when the function is called again, as two users of the package in one build call it. The
check fetches nothing, so the development build calls each function itself first, as above: what
the module is built from is then fetched.

Where the package's manifest has a lazy dependency, the check builds a second project, which names
the package, gives it no option, imports those of `.modules` it exports so and calls no function. Its store
holds none of the package's lazy packages, and it fetches nothing, so it proves that a consumer who
calls no function downloads none of them. A package whose `build` asks for one is refused, naming
the lazy package and the package's `build.zig`: ask for it in the function that makes the module.
An option that is off by default may have `build` ask for one, since the consumer who turns it on
chose it. A lazy package that is also a plain dependency of one the package always fetches is in
every consumer's store, and proves nothing here.

The consumer builds for the host in Debug. The check also reads the graph plain `zig build`
fetches for a consumer, every package at the revision each manifest pins, the manifest of a
package taken by a path inside another (`vendor/sub`) among them, and fails where it holds one
at two revisions, which bay's selection of one hides. It reads that graph from Zig's package store and fetches nothing: `fetch-consumer`, which it waits on, fetches what the store
lacks, as `preflight fetch` has in a hosted job, so after it the check needs no network.
It fetches each pin as the one dependency of a scratch build (`zig build --fetch`), never by
`zig fetch <url>`, which keeps an archive whose files sit under one top directory with that
directory in the copy it stores, under the hash of the tree without it: a later build with
nothing unpacked takes that copy and refuses the pin, and a hosted job's saved store carries
it to every run after.

A package with optional features lists the configurations it promises once, as
`configurations` in `ci/workflow.json`, and both checks read it: the consumer check builds a
consumer in each, and the ci tier compiles the package's own `check` (`compile_step`) in each,
in a job named for it (`check (no-http)`), so its tests, helpers and benchmarks compile
without a feature too, not only the consumer's program:

```json
"configurations": [
  {"name": "default", "options": {"http": true, "lfs": true}},
  {"name": "neither", "options": {"http": false, "lfs": false}, "modules": ["relic"]}
]
```

Each entry's options are the package's own, checked as the build configures: an option it
does not declare, a value of another type, a module it does not export, or a name another entry
has (case apart) fails `check` and `check-consumer`, naming the entry. `modules` names what a consumer's program imports where
the options leave a module out.

A build nested in the package (a conformance build against an emulator that is not yours, a
fixture) that uses a package the root also pins takes the pin from the root:
`preflight.addNestedBuild(b, package, .{ .directory = "conformance", .name = "pkg_conformance", .fingerprint = 0x..., .path_dependencies = &.{.{ .name = "pkg", .path = ".." }}, .shared = &.{"shakedown"}, .pins = &.{.{ .name = "emulator", .url = "...", .hash = "..." }}, .args = &.{"test"} })`
returns the step that assembles the nested build under the cache and runs it there with `.args`, by
`zig build` from the package's own build and by `bay build` from its development build, so the
nested graph has one version of each package as the package's does:
its files (`.paths`) are copied from `conformance/`, and its manifest is written from the root's
`build.zig.zon`, each `.shared` package's source and hash as the root pins it, `.pins` for those only
the nested build uses, and each path dependency made relative to where the build is assembled. The
package's tree keeps only the nested build's sources, so no copy of a pin exists to drift, and it
works from the package's own build and from its development build. `lint` still checks any
nested manifest it finds, which catches one kept by hand. `preflight.addCheck(b, package, name, source)` builds a
repository check program, runs its tests, then runs it from the repository root
as step `name`. It is built for `toolTarget(b)`; build the modules you add to its imports for that too.

## Design

### The strict policy

preflight works on any Zig project, adapting to what it has. Any project may ask for more
with one key, `"policy": "strict"` in `ci/preflight.json`, which the build and the checks
both read. glint's profile `strict` is a starting point, which a project may set rules below.
preflight's policy `strict` holds that profile as a floor, and adds the hardened runs, a fuzz
target for every parser and the release bar. Under it:

- the hardened profile runs for every package, on shakedown's quarantine (so `hardened` is
  no key of its `ci/workflow.json`, and a hardened run with no shakedown declared is refused);
- `glint.json` holds every rule at glint's profile `strict` or above, so it names that profile;
- a parser no fuzz target reaches fails the lint;
- the findings of the shipped bans and of the packages' rules fail the lint, those at `report` included (Repository facts);
- what the build installs is ReleaseSafe unless `Config.release_fast` says why;
- the CHANGELOG is checked in bay's format (it is too for a package developed with bay);
- benchmarks measure through shakedown.

Without it, the release and nightly tiers run the hardened profile when `ci/workflow.json` says
`"hardened": true`, on shakedown's quarantine when shakedown is declared and on std's allocator
otherwise. A rule may be set below what its profile gives it, `off` included, and the lint shows
each one so set. ReleaseFast installs are the project's choice. The CHANGELOG is the project's own, unless
it releases with bay. Benchmarks without shakedown are built, smoke-run and run, with nothing
compared. Any other value of `policy` is refused by name. Messages name the command the project
has: `bay generate` under bay, `zig build generate` without it.

### Repository facts

`ci/layers.zig` declares gantry's layers, required paths, entries, named modules,
reference rules and optional owned tokens. Layers order production sources only.
The shared runner checks layers, cycles and entries over the production graph,
the edges a non-test build compiles, and refuses a production file with zero or
multiple layers. Test code is in no layer, so a test file may import anything;
no production edge may reach test code, and an import in an inline test may not
reach a higher layer than its file. A glob such as `src/report/**` covers the
production files under it and passes over the test files beside them; a literal
pattern naming a test file fails. An entry that is test code fails too, since the
entry rule reads only the production graph. Required paths, reference rules and owned
tokens hold for every file. The runner walks the `sources` directories of `glint.json`, as lint does. An
import gantry marks dead, in a declaration nothing reaches from a public, exported
or comptime member, a field, `main` or a test, is unused and fails. A file gantry
could not read as its language fails too, since it gave the graph none of its imports.
Gantry remains the language-neutral graph library; these runners belong here.

A namespace file that publishes the files of its own directory declares those
imports in `ci/layers.zig` as `reexports`, each a `.{ .from = "src/odb.zig", .to =
"src/odb/bitmap.zig" }`. Layers and cycles read the implementation without them;
every other rule reads them. A declared re-export that is no production import, or
whose file lies outside the namespace's directory, fails. A package that has cycles it
cannot break yet lists the imports that close them as `known_cycles`, each a `.{ .from =
"src/b.zig", .to = "src/a.zig", .because = "…" }`, one file each. Any other cycle fails, and
so does a listed import that closes none any more, so the list only shrinks. A package names the
packages only its tests may import in `ci/preflight.json` `test_dependencies`, such
as a library of test doubles taken as a lazy dependency; an import of one outside
test code fails.

Test code has one definition, glint's, shared by the source checks and the structure
runner: files named `*_test.zig`, `test_*.zig` or `tests.zig`, and the
`test_support` patterns of `glint.json` (`src/testing/**` by default). Gantry classifies the
rest: an import inside a test block, or in a declaration only tests reach, is a
test edge. Every path pattern is git's glob as sweep reads it: `*`, `?` and brackets stay within
one path component, `**` standing as a whole component spans components (`src/**` is what lies
under `src`), and `\` escapes. A pattern in `ci/layers.zig` or `test_support` is the whole path from the
package's directory: `fake.zig` is that one file at the top, `src/**/fake.zig` one at any depth
under `src`. A layer
pattern with no wildcard, bracket or escape names one file. The structure check compiles each
pattern once.

`ci/preflight.json` holds what no other file says of the package: its policy, the structure's exceptions, what the fuzz report asks, README regions and the package's own checks. Its test roots are the configured build's. What the
package's sources are is `glint.json`'s: `sources`, the directories they are in (`src` by
default), `test_support`, and `vendored`, each entry an upstream's file kept unchanged, with
its path, the upstream, how the upstream's copy is verified and that copy's SHA-256
(`{"path": ..., "upstream": ..., "verification": ..., "sha256": ...}`). Its text
is its upstream's, so the house style and dead code (the Zig style rules, P003, Z016, D001
and Z013) leave it out; the rules on what it does or whether it builds hold it.
`function_exceptions` names an exact file and function, a reason and the current line ceiling;
growth fails once P003 is gated. The normal limit is `max_function_lines`, 120.

A namespace containing two or more implementation files has one adjacent entry:
`src/parser.zig` beside `src/parser/`, or, where the directory is a module of its own,
the module's root in it, `src/parser/parser.zig`. Case-insensitive matching accommodates
existing Zig type namespaces; tests and configured test support do not count.

Every test block of the package's sources runs. Zig puts a file's tests in a binary only where
its analysis reaches the file, so a test can stand in the sources and run nowhere. The nightly,
which alone runs the tests on every system the package names, is judged by what its jobs ran:
each uploads a line per test, and `preflight ran` looks for each test block among them by its
name. One that no job ran fails the nightly with its file and line, and the run writes no proof;
name its file, or the container it is in, in a test block that runs (`_ = @import("corpus.zig");`).
A job whose timings are missing fails it too, as nothing says then what it ran. A test that
skipped itself in every job is named and fails nothing. After an unfiltered run of the tests
at the desk, the blocks that did not run there are printed as a note: a file only another
system's build imports is among them. The lint refuses a test artifact that no step CI runs
runs, one only compiled (for `check`, say), at once.

After its runs the tests step counts the tests of each root: preflight's runner
records, when the build asks a binary which tests it holds, how many it holds and how
many its shard selects (`preflight-counts/` in the build's cache), and a run whose
binary holds no test fails by name, unless a filter left it none: its tests are in
modules it imports, which Zig never runs, or it has none. A passing run prints
nothing; the gate and a hosted job print the counts per root
(`preflight: tests per root: src/tests.zig 412 (test)`), and under them each test that skipped
itself (`error.SkipZigTest`), by name (`preflight: skipped: tests.test.needs a GPU (test)`).
Portable tests are counted, and those that skip named, the same way where they replay.

`build.zig.zon`'s `.paths` ships exactly what a fetched package needs: `build.zig`,
`build.zig.zon`, the source roots, `LICENSE`, `README.md` and `CHANGELOG.md`.
Benchmarks, CI, examples and workflows stay in the repository. A further path a
consumer's build reads is named in `ci/preflight.json` `shipped` with its reason.

Generated Markdown blocks, in the pages at the package's top and those under `docs`, retain their visible generator labels. Each label is a key of `docs` in `ci/preflight.json`:
`{"source": "examples/usage.zig", "region": "usage", "imports": ["example"]}` shows the import of
each module named, then what stands in the source between two `// --- README:usage ---` lines. An
example that shows its imports itself has them in its region and says `"imports": []`. Other generated blocks may use an explicit `zig build` argument-array command.
Missing markers, stale blocks and failed generators fail the gate.

### Code rules

The code rules are glint's, and `zig build lint` runs them as a library: preflight
reads the files, classifies them, resolves each import the way the configured build
does and hands glint its policy in one project. Nothing is parsed twice and
no child process stands between a finding and the gate.

**Files.** Every Zig file the package ships (`build.zig.zon`'s `.paths`), those under
`examples`, `ci`, `conformance` and `bench` where they exist, and `build.zig`.
`paths` of `glint.json` adds files and directories to that, never narrows it; a path it names
that is not there fails. Benchmarks, examples and CI code are linted and gated without
shipping.

**Imports.** `std` is the standard library of the Zig that builds the package. A
relative file is itself. A named module is what the configured build binds the
name to in each module that compiles the file; two modules that bind one name
differently leave it unresolved, and so does a name the build does not bind.
Each file is the package of the nearest `build.zig.zon` above it, by name and
fingerprint. That is how glint recognizes aegis in a program: by its identity,
under whatever name the build gives it, at any revision that keeps its public names.

**Policy.** The package's `glint.json`, which `glint` on the command line, an editor and this lint
read alike. It names one of glint's profiles, `standard` where it names none:

| Rule | `standard` | `strict` |
|---|---|---|
| Z003 syntax, Z013 dead import, Z026 discarded error, Z011 deprecated call, Z034 what the next Zig refuses, P005 debug print | gate | gate |
| P006 disallowed declarations: what `disallowed` adds. A package's own doors (airlock's durability, aegis's whole-file read) are its declared rules, which bind where it is imported | gate | gate |
| P007 unchecked operations, P008 same-typed ids, P009 frame pointer carried out: glint's shipped bans | report | gate |
| the rules the program's packages declare in their `lint_rules` (aegis's A001, A004, A007-A013, A015, A021) | a ban on a type's internals a gate, every other ban and hygiene a report, an opt-in rule off until named | every ban a gate, hygiene a report, an opt-in rule off until named |
| P003 function length, D001 dead declarations, Z001, Z005, Z006, Z009, Z012, Z014, Z016, Z031, Z032 | report, until a package is clean under them and gates them itself | the same |
| Z024 line length | off | off |

glint's other profiles are `core`, `reviewed` and `none`; the strict policy takes nothing below
`strict`.

Under the strict policy four opt-in rules are reported in every package, with no `glint.json` naming them:
aegis's A012 and A021 where aegis is in the program, each in one line with its number of sites, and glint's Z072
(code left in a comment) and Z073 (a task in a comment that names no issue). A package with no place left of one is
told so, and gates it in its own `glint.json`.

A rule at `gate` fails the run on what it finds; one at `report` prints and never fails, in a
release's run as in every other, but for the shipped bans under the strict policy. glint leaves
no site undecided: a site is a finding, a report or nothing, and a run error (a file it cannot parse, an import no mapping names, a
budget run out, a configuration naming nothing) stops the run. The lint maps the modules of
the build for every target `ci/workflow.json` names and every system the package runs on, so a
module only one of them adds is read on every run.

**Types.** What a rule decides by a type (P007 to P009, Z011 on a call through a value, most rules
a package declares) it takes from the compiler, never from a guess: the lint compiles the package's
tests, its exported modules, its programs and its build scripts as objects, which are never linked
or run, and glint reads them. An everyday lint, the desk's and the ci tier's, does so for x86_64
Linux and for Windows, where the package builds for it or runs on it, on every host alike: a wrong call
in code only Windows compiles fails it on Linux. Where it passes, its last line names the systems
whose own code it left. With `-Dci-release`, as the release and nightly tiers run it, the lint reads the code of every
system the package builds for or runs on, so a wrong call in code only macOS or FreeBSD compiles fails
it that night or at the release's run, and at the desk where you ask for it. A finding that
does not hold on every system says where it does: `(on windows)`, and `fix -Dci-release` mends
those glint can. The objects are x86_64 code, all that Zig writes in a form glint reads: a system
named for arm64 alone is compiled as x86_64 too, with its target's own `args`. An x86_64 target
`targets` names has to compile, or the lint fails; for another system, what does not compile is
said, and its code goes without types. A package whose Windows build is MSVC's alone names
`x86_64-windows-msvc` in `targets`, as the system by itself is GNU's. Zig's own x86_64 backend compiles
the objects, not LLVM, and it refuses some inline assembly LLVM takes: `movdqu 16(%rax), %xmm6` is `unknown size`.
The lint names the system and the first error; keep such code to LLVM
(`if (builtin.zig_backend == .stage2_llvm)`), and the lint reads the rest. Each system costs a compile
of the package's API and tests, which is why the everyday lint does not read every one, and their objects are in
memory one system at a time.
Some code no root compiles: what only another processor compiles (an arm64 branch), and a generic
function nothing instantiates. A rule's sites there are counted as `not reached`, neither found nor passed, and a
passing lint prints that count too for a rule whose findings fail it.

**The shipped bans** (P007-P009, and every rule a package declares) hold what
`build.zig.zon`'s `.paths` ships, `build.zig` among it, and no setting narrows them; tests and
test support are not shipped, so they leave them out; a `vendored` file ships, and is held to
them: while it is the copy its SHA-256 names, the upstream's verification is the reason its
sites carry, and changed, it fails the run. Every rule takes one suppression,
`// glint-ignore: <rule>, ... -- <reason>`. The run prints the first 25
findings of each rule (every one in `.zig-cache/preflight-lint/findings.txt` when there are
more) and a line of the shipped bans' findings.

**A repository amends the policy** in the same file, the rest of glint's options beside it:

```json
{
  "profile": "strict",
  "rules": [{"id": "A004", "level": "gate"}, {"id": "Z006", "level": "gate"}],
  "max_line_length": 100,
  "disallowed": [{"source": "std", "declaration": "Io.Dir.setTimestamps", "reason": "...", "replacement": "..."}]
}
```

`rules` sets a rule to `off`, `report` or `gate` over the profile's level. Under the strict
policy a rule below what `strict` gives it fails by name; without it the level is the
project's, and the lint names each rule set below its profile's. A package's rule (`A004`)
resolves once the run reads the packages' `lint_rules`. An id that is neither glint's nor a
package's fails by name ("`Z999` is not a rule glint has"). `function_exceptions` holds an exact
`path` and `function`, its ceiling (`lines`) and a `reason`; growth fails, and one that names no
function fails.

**An analysis that did not finish is not a pass.** The run fails when a selected file
does not parse or lower, when glint ran out of its fact budget, when a gating rule
could not decide a site, when a file cannot be read, and when a suppression suppresses
nothing. A finding that policy allows
never hides one of these.

**Suppression** is glint's: one real comment, one site, a reason,
`// glint-ignore: Z026 -- cleanup after a failure the caller already gets`. A key
`glint.json` or `ci/preflight.json` does not have fails the run by name, so that no gate is believed that is not
there. A malformed suppression or escape is named where it is and
leaves the run incomplete.

Assertion counts per function and package appear in the run summary as a report,
without affecting the gate.

Layout exceptions likewise name their exact member set and a reason.
`zig build docs -- usage` renders a configured region for updating its block.
`zig build cache` preserves fetched packages and tools when pruning build products.

### Measuring and comparison

`Config.bench` injects `shakedown`, the one the package declares, and `preflight_bench_options` (`commit`, physical build-host `cpu`, `os`). Its imports callback is optional and gives the package's own modules; one that gives `shakedown` too is refused. Benchmark programs call published `shakedown.bench.run` with named `Row(Context, WorkloadError)` callbacks and an explicit workload error set, workload units and observable results. Shakedown owns warmup, clock resolution, batching, samples, statistics, JSONL and comparison noise; preflight owns builds and child processes. [The sample](sample/bench/sum.zig) is a complete consumer.

`zig build bench-build` compiles ReleaseFast programs and the published `shakedown-bench-compare` tool, executing nothing. `zig build bench` manually measures them. Local `zig build test` invokes each program once with `--smoke`; each row does its one smoke invocation. Hosted orchestration passes `-Dci-bench-smoke=false` and compiles benches without timing gates. Smoke rows cannot be compared as measurements.

From a clean Git checkout, select a commit and workload:

```sh
zig build bench-ab -- --base <commit> --program workflow --row 'caller generation' --pairs 5 --output .zig-cache/measurements
```

The driver resolves an immutable base, clones it beneath the caller's `.zig-cache`, builds each revision's `bench-build`, then alternates base/candidate order between pairs, with fresh working directories. It delegates every pair to shakedown's comparator, preserving raw JSONL with `--output`. Both revisions must implement `bench-build` and the selected program's `--row` contract; earlier revisions fail explicitly rather than being patched. Candidate tracked edits and untracked source files are refused; use an ignored output directory for repeated runs. Provenance must match both Git commits. Source archives report `source-archive` rather than inventing a commit. CPU provenance names the physical build host, separate from a selected target's CPU; native executions are required for comparisons. Unknown, missing or duplicate options, nonzero/signal exits, timeouts, capture limits, malformed/truncated JSONL, smoke output and output failures fail infrastructure. Changes beyond observed noise are reports, never speed pass/fail thresholds.

### Fuzzing

Fuzzing is continuous and off the landing path: no landing fuzzes. `zig build fuzz`
runs shakedown's `shakedown-fuzz` over the package's `check` properties, as many sessions
of `zig build test --fuzz=<limit>` as it is given, with the fuzzer's corpora in a store
outside the repository and every failure shrunk to the tape to add to the property's
`.regressions`: `zig build fuzz -- --limit 50M --sessions 4 --store ~/fuzz`. It fuzzes
`Config.fuzz_step`, else the step the hardened run fuzzes, and where that is the tests,
the package's own property tests alone: `ci-properties`, the runs of the test binaries the
tests run that the package builds and whose modules import shakedown, and no other run of
the tests' graph. A session of Zig's fuzzer runs every Run step its step reaches again, a
generator's or a fixture's as much as a test's, so fuzzing the whole tests step had each
session run all of them (hull's two table generators wrote one output path). A package with
no such binary yet, as one that has just taken shakedown up, has a fuzz job and a hardened
campaign with nothing to run, and every lint says so until its first property; `zig build fuzz`
there fails by name. One fuzzing `std.testing.fuzz` tests outside shakedown names its step. The fuzzer refuses a step with no property or fuzz test. The fuzzer and the
properties are the package's own shakedown, which the build that calls `addCi` declares (a
dev dependency with bay); a package that declares none has no `fuzz` step and fetches
nothing for one, and one that names a `fuzz_step` without it is refused. The fuzzing,
the corpora and the shrinking are shakedown's; preflight wires the step. Each session's
build is given `-Dci-fuzzing=true`, which builds the tests the fuzz step runs with LLVM,
whose instrumentation lists the coverage Zig's fuzzer reads (the self-hosted x86_64
backend's lists none); without it the backend is the package's. Zig's `--fuzz` runs each
test of each binary once before it fuzzes, to find the fuzz tests; in a fuzzing build that
pass runs only the tests whose own body calls `std.testing.fuzz` or shakedown's `check`
(`std.testing`, `@import("shakedown")` or a name the file binds either to), read from the
package's Zig files as the build configures, and reports the rest skipped. Those tests are the
fuzzing build's test filters, so it compiles no other test: they replace the filters a package's
build gives its test binaries (a suite split between binaries), and binaries alike once filtered,
every module they reach the same files with the same flags and options, are built once, the
fuzzed step's kept. A filter given on the command line
(`-Dtest-filter=NAME`) narrows the session instead, to the scanned tests it names. The suite
jobs run every test. The lint refuses, by file and line, either call anywhere else in the package's test
code (its test files, `glint.json`'s `test_support` and `tests/` roots) or in a test block: in a helper a test
calls, taken as a value, in a test with no name, or through a name another file binds
(`support.shake.check`); a library's or a program's own call, as
shakedown's `check` makes, is no test's. That pass could not see it, and its
property would go unfuzzed; call it in the body of the test that runs it.

On GitHub the nightly tier's fuzz job does the same for `fuzz_minutes` of `ci/workflow.json`
(10 by default and at most, which leaves its 20-minute job room for its build; 0 for none; a
dispatched fuzz run gives up to 330): `zig build ci-fuzz`, where `preflight fuzz-budget`
spends the minutes in sessions one after another, each paced to what is left, since Zig's
`--fuzz` counts runs and not time. The first finding fails the job, each finding's file
printed in its log and summary (the tape found and the shrunk one); an input that crashed the
fuzzer fails it too, kept at `f/crash`, as do minutes that ended before the fuzzer ran an
input. The corpora are cached from run to run and kept with the findings as the run's artifact. Dispatching the caller with tier `fuzz` runs the job
alone, for `fuzz-minutes` when given: fuzz a package there, not on the machine at hand.

What is not fuzzed is visible. `zig build lint` reports, without failing, the parsers of
untrusted input the package exports with no fuzz target: public functions named as
parsers (`parse…`, `decode…`, `deserialize…`, `unpack…`, `unmarshal…`, `fromBytes…`)
that take bytes, a reader or `aegis.input.Untrusted`, and any named under `fuzz.parsers` in `ci/preflight.json`. A
parser is fuzzed when a test whose own body runs a shakedown `check` property or `std.testing.fuzz` reaches it
by name, a few calls deep. `fuzz.trusted` names a parser whose input is the package's own,
with the reason: `"fuzz": { "trusted": { "parseCache": "the package's own cache file" } }`.
A name under either that no function has fails the lint, as a renamed parser's would otherwise
leave the report unseen.

### Coverage

The nightly tier reports which of the package's lines and branches its tests run, per file:
`zig build ci-coverage`, a job of the nightly's Linux release legs (or a step of their folded job). It runs the tests again
in a coverage build (`-Dci-coverage=true`), whose modules (the package's own, each a test
compiles) are compiled from its sources instrumented as `go test -cover` instruments a package:
`preflight instrument` copies the module roots' directories into the build's cache and gives
each file they reach by a relative import its counters, read with glint's parser and written
with glint's edits (`glint.Fix.edit`). A counter is set before each run of statements in a
function's body, up to the next that may transfer control, and first in each arm of a branch:
an `if`'s and its `else`'s, each switch prong, a loop's body and its `else`, the right of
`catch` and `orelse`, a `defer`'s or `errdefer`'s expression. An arm that is no block is wrapped
in one (`{ hit; arm; }`, or `label: { hit; break :label arm; }` where its value is used). Each
counter is a byte of one counters module the instrumented modules and the runner import, set
behind `if (!@inComptime())`, so an evaluation at compile time sets none. A test's body (the
code under test's caller, as Go leaves `_test.go` files out), a `comptime` block, `@TypeOf`'s
operand, a naked function and a function that returns a `type` or a comptime number hold none.

As each run's tests end, preflight's runner dumps its counters into the directory
`PREFLIGHT_COVERAGE` names, beside the map the instrumentation numbered them by. `preflight
coverage` reads them: a line counts where a counter's code is on it and ran where any of them
ran, as gcov counts lines (a prong's `0 =>` is its switch's, so its line ran where the switch
did); a branch is an arm, run where its counter was set. Every line of a function's body counts,
whether a test compiled the function or not, as Go counts a package's statements; only the
package's own files count, never a dependency's.

The report prints the package's lines and branches and each file's in the job's log and its
summary, and writes `.zig-cache/preflight-pages/coverage.txt` in the package, a line per line
and per branch, which the package's site publishes. The instrumentation is the source's, so the
step runs on any host and backend. The report is written in two forms other programs read too,
under `zig-out/coverage`: LCOV's (`lcov.info`), which editors, `genhtml` and the coverage services take,
and Cobertura's (`cobertura.xml`), GitLab's and Jenkins'. A counter says whether its code ran and not
how often, so a line that ran has one run there.

It judges nothing unless the package asks: `"coverage": {"lines": 80, "branches": 70}` in
`ci/preflight.json`, either or both, is the least percent its tests run, and a report under one fails
the job by its counts. A test that fails fails it as any suite's does, after the report of what ran.

### The package's site

A package that says `"pages": true` in `ci/workflow.json` publishes its API docs and its
coverage report to its GitHub Pages site, at `https://<owner>.github.io/<repo>/`, by one path:
the `pages` job (`preflight pages`, `.github/workflows/pages.yml`), which its caller runs once
the gate has ended, in the release and nightly tiers, from the default branch. A package that
does not has no such job, and its releases still carry their data (below). The release tier builds the docs in
its source checks job once they pass, `zig build ci-api-docs`: Zig's autodoc (`-femit-docs`)
of each module the package exports (`b.addModule`), gathered into
`.zig-cache/preflight-pages/api-docs/<module>/`, its sources the committed files the module's root
reaches in the package and no others ([docs/release-data.md](docs/release-data.md)), with the
tree's archive, `api-docs.tar.gz`, its size in the job's summary,
kept as the run's artifact `preflight-api-docs-<commit>` for the pages job where there is one, and the archive alone
as `release-api-docs.tar.gz`, which `bay release` attaches to the tag's GitHub Release. A module
that is another package's, handed on (`b.modules.put`), is that package's to document: the step
names it and leaves it out. A package that exports no module of its own, a program's, has no API
docs: the step says so and passes, leaving `api-docs.none` in their place, and its release attaches
no archive. The nightly's
coverage leg leaves its summary as the artifact `preflight-coverage`, again where there is a pages job.
The pages job publishes its tier's part with the other's last: a nightly takes the docs from the
latest release's `api-docs.tar.gz` and `site.json`, a release takes the coverage from the last
nightly's artifact (90 days), the newest that a run of the repository's own left on its default
branch, each through `gh` and the run's token, as a nightly does whose own
summary did not reach the job. A part GitHub does not answer for (a 5xx, a rate limit) is asked for
three times, then fails the job, and the site published before it stays; a site holds what there is (docs
alone before any nightly, coverage alone before any release or for a package with no module;
none, said and not failed, for such a package before any nightly, or in a nightly that runs no
coverage before a release carries docs). Its page names the release its docs are. The site is `index.html`,
`docs/<module>/`, `coverage/` (the report, and its `coverage.txt`), and at its root the release's
own data: the `site.json` its docs came with and the nightly's `coverage.json`, each the file the
Release attaches (below), so a package is described one way wherever it is read. A file that is
not the schema fails the pages job, naming it.

The repository's Pages source is GitHub Actions (Settings, Pages, Build and deployment), and
the `github-pages` environment deploys the default branch, as GitHub sets it; the generated caller grants
`pages: write` and `id-token: write` to the pages job alone, and a caller with none grants
neither. The pages job starts once every job of the gate has ended, so `at_most` does not count it.

### A release's data

Each release carries, beside its notes, up to three files at fixed names, at
`https://github.com/<owner>/<repo>/releases/download/v<version>/<file>` (and
`releases/latest/download/<file>`): `site.json`, what the package is (name, version, license,
its pins, its modules, its notes' page); `api-docs.tar.gz`, its API docs, none for a program's
package; and `coverage.json`, the lines and branches the nightly's tests ran. The source checks
job writes the first two (`ci-api-docs`) and the nightly's coverage leg the third, each left as
the run's `release-<file>` artifact, which `bay release` attaches as `<file>`; a nightly writes
all three, so a release proved by one carries them all. Each has a `schema_version`, which grows
only when a field is taken away or changes meaning. A package says what it is in
`ci/preflight.json`, `"site": {"description": ..., "category": ..., "license": ...}`, each
optional and one line, the license an SPDX expression (`NOASSERTION` where it names none);
nothing is read from the README or the LICENSE file. The schema is described in
[docs/release-data.md](docs/release-data.md).

### Hardened profile

Under the strict policy every package runs the hardened profile (aegis's design §7), and without it a package that says `"hardened": true` in `ci/workflow.json` (see "The strict policy"); only a configuration that runs no native tests (a freestanding target) sets `Config.hardened = null`, visibly. `Config.hardened` chooses its steps: `.{ .fuzz_step = "profile-tests", .tsan_step = "profile-tests", .fuzz_iterations = 1000 }`, by default `test` for both. A package with nothing to fuzz says so, `.fuzz_step = null`, and its campaign has nothing to run. Under the strict policy the planner schedules the hardened jobs for every package, the safety-on run in the release tier and ThreadSanitizer and the fuzz campaign in the nightly tier, and `"hardened"` in `ci/workflow.json` may only be `true`. Dedicated steps must execute tests. A package whose fuzz step finds no fuzz tests receives Zig's `no fuzz tests found` failure rather than a compile-only green campaign. The fuzz step's tests run on preflight's runner, as `tests` do. A fuzz test that ends without calling `std.testing.fuzz` in the fuzzing build (one that skips when `builtin.fuzz` is set) fails the campaign by name: the build found it a fuzz test in the unfuzzed build, and the fuzzer would select it forever. A property that is not the fuzzer's says so where it is written (shakedown's `.fuzz = false`).

**What ships is ReleaseSafe.** `bay install` builds a package's programs ReleaseSafe. Under the strict policy, an installed artifact the build itself makes ReleaseFast or ReleaseSmall, when the caller chose no mode, fails the lint unless `Config.release_fast` names it with the measurement that says why (`.{ .artifact = "decoder", .reason = "..." }`). A name that matches no such artifact fails too.

`zig build hardened` runs the ordinary suite with `-Dci-hardened=true`; its test modules use Debug or ReleaseSafe with the LLVM backend selected explicitly for native sanitizer and fuzz instrumentation. Its `std.testing.allocator` takes its memory from the package's shakedown's quarantine (`shakedown.alloc.Quarantine`, a mapping per block with an inaccessible page after it, no address handed out twice in one test or one fuzz input), so a read or write after free of a block std's allocator takes whole faults at the line, in every run. Under the strict policy a package with a hardened run declares shakedown; without it, one that declares none runs on std's allocator. Normal build modes remain caller-selected. A measured source loop can explicitly disable safety at its boundary, with its reason and matched measurements. Source-site rules belong to glint, architectural rules to gantry. No startup-allocation policy is forced on a consumer.

`zig build hardened-fuzz` executes the installed Zig 0.17 bounded native fuzzer, with caller options forwarded, on the hardened profile's `fuzz_step`, and where that is the tests, on the package's own property tests alone (`ci-properties`, as the fuzz job's): Zig's `--fuzz` runs each test of each binary it reaches once before it fuzzes, so a campaign on the tests ran the whole suite first, which the `hardened` run runs, and relic's left its deadline no time for an input. On a hosted job its campaign ends 30 s before the job's deadline, whatever runs `--fuzz` still counts, and passes on what it fuzzed ("ended at the job's deadline after N runs") where every compile and every test's one run before the fuzzers passed; the gate's bound, at the deadline itself, is the hard stop for a hang. The current compiler supports native 64-bit non-Windows hosts; foreign targets and unsupported backends must fail execution. Seed corpora belong in `std.testing.fuzz` options. Zig reports campaign counts and instrumented coverage, retains corpus/coverage beneath `.zig-cache/v`, and reports failing inputs and reproduction details. Hosted jobs retain the actual configured local-cache v directory, including on failure, for seven days. Preserve those files and the printed test seed when reproducing; accumulated coverage is not a coverage guarantee.

`zig build hardened-tsan` compiles with LLVM ThreadSanitizer and executes the selected tests on native x86_64 or aarch64 Linux or macOS. Every selected module's target is checked. Other hosts fail with an explicit eligibility message. The sample executes real concurrent tests; preflight's Linux regression first runs a synchronized consumer, then requires a real intentional-race diagnostic. Sanitizer startup failures remain failures. The existing test runner continues to own `std.testing.allocator`, using std's SafeAllocator with `check_write_after_free = true`; a real consumer test frees storage and writes through it to prove detection. There is no substitute allocator, verifier or future language feature.

### Configured build facts

`zig build facts -D<name>=<value>` reports the actual configured build as JSON, naming the Zig that produced it: compiler module identities and scoped import tables, artifact steps and dependencies, configured options, package owners/hashes, discovered lazy dependencies, test-root descriptors, source/generated path identities, target flags and native framework requests. Additional configuration flags can follow `--`. Lint takes its test roots from those facts; the sources are `glint.json`'s. Embedded WriteFile test sources are read from the compiler configuration, without executing or guessing generator paths. Dynamic producer content is unavailable at configure time and is reported as generated; if lint requires that content it fails `GeneratedTestRootUnavailable` rather than substituting handwritten roots.

This adapter reads the installed `lib/compiler/Maker.zig`, `configurer.zig`, `std/zig/{Server,Client}.zig` and `std/Build/Configuration.zig` contracts: `zig build --listen=-` sends build-system handshake version 1 and a serialized configuration-file path. Compiler `zig_version` messages are a different protocol. The file is read while the child lives, because poisoned configurations are deleted on clean exit; the adapter then sends the supported exit message. It requests no artifact execution. Zig configuration is a native serialized internal format, **not a stable external API**, and does not provide the compiler's analyzed source-level dependency graph. Gantry still owns source boundaries and their declarations. `ci-check` already projects the configured `std.Build` graph directly; that compiler-owned graph remains its source, and `ci-link` retains native SDK linking.

Compiling and invoked Zig must be the same build, and one `src/zig_version.zig` names the builds the adapter accepts: the 0.17.0 and 0.17.1 releases, and master builds leading to 0.18.0 (`0.18.0-dev.<n>`), whose configuration format and protocol are the same today and which only the non-blocking master leg runs; any other Zig is refused with a message naming them. The protocol version must be 1. Unknown/version-mismatched messages, configuration failures, malformed lengths/indices/tags/reserved fields, truncation, child signals/nonzero exits, cancellation, capture/write failures and budget exhaustion are explicit failures. Limits are 64 frames, 8 MiB per frame, 32 KiB paths/strings, 64 MiB each for protocol accumulation, each capture stream and the configuration file, one million validation words/references and 64 nested decoding levels. No failure falls back to the previous guessed root list. Unsupported non-CLI build inputs are refused because their configuration cannot be faithfully replayed.

### Test runs

A green run's `proof` job uploads the proof artifact, `preflight-<tier>-<sha>`, named for the
tier and the exact commit it tested: `bay release` finds a head's green runs by it, of whatever
tier.
A red run uploads none.

The run's last job, `runners`, names each job GitHub never gave a runner. A job queued
until GitHub cancelled it ("not acquired by Runner") ends cancelled with no runner and no
step, and a cancelled result is no job's red, and the run could end with
a platform's tests never run and nothing failing by name. `runners` reads the run attempt's
jobs from the Actions API itself (`preflight runners`, with `GITHUB_TOKEN`'s `actions: read`)
and fails on each, with the minutes it was queued; a non-blocking job (Zig master's, an
advisory declared job's) is reported and fails nothing. In a scheduled run it names the job and
does not fail: that run ends cancelled and leaves no proof. A non-blocking job's own failure is
its report's to name. A page of the listing GitHub answers 5xx is asked again, three tries
in all; the run itself is never retried: whoever reads why dispatches it again.
The shared runner shuffles test order using the test seed in every tier and in local
runs. A direct run prints the seed; under `zig build` a passing run prints
nothing, each failure line names the seed, and a crash shows it as the failed
command's `--seed`. Set `PREFLIGHT_TEST_SEED` to reproduce an order. Direct
test binaries also accept `--seed=<number>`.
A test that logs an error (`std.log.err`) fails. One that means to says how many first, and fails
on any other number, fewer as more, counted until its Io has ended:

```zig
@import("root").expectErrors(2);
```

A second call adds to the first, and each fuzz input counts its own. preflight's runner is the root
of the tests it runs; under another runner the root has no `expectErrors`, so a package whose tests
also run without preflight asks `@hasDecl(@import("root"), "expectErrors")` and skips the test there.

Tests that share what only one may use at a time, a port or a device, are a group, each naming it first:

```zig
try @import("root").aloneIn("ports");
```

The test waits there until no other of the group runs, in this binary's processes or in another
binary of the build in the same clone, and the group is its own until it has ended or its process
has. The wait counts neither as the test's time nor as a stall. A test is in one group at most, and
tests of none are never held up. A waiting test keeps the process it runs in, so a large group is
better made to need no turn: a port the system chooses, a directory of the test's own.

`-Dci-unpassed` runs only what has not passed: the tests that failed, crashed or never had their
turn, and new ones. Each run at the desk keeps what its tests did, a filtered or sharded run too, so
a test that failed in any of them since runs, and a whole run begins anew. The run says how many
tests it left out, and that it does not see what code changed since they passed: a whole run does.
Where every test passed and the run was red as it ended (a process a test left behind), all run
again. `preflight run`, which stands for the package, refuses the option, and so does a test binary
with a runner of its own.

`-Dci-repeat=100` runs each test a hundred times, and `-Dci-repeat=30s` as often as thirty seconds
hold, once at least: for a test that fails now and then, beside the package's own test filter. Each
run has an allocator, an Io, a watchdog and a seed of its own. The first failure ends the binary's
run, naming the test, which run of it failed and that run's seed; `PREFLIGHT_TEST_SEED` with it
gives the first run the same. A test is never run again for having failed.

`-Dci-results=zig-out/results` writes what each test did, where another program reads it: for each
run of a test binary a JUnit XML file, as GitLab, Jenkins and GitHub's report actions take it, and a
JSON one. Each holds every test with its outcome and its seconds, a failed one with all it wrote, one
that crashed too; a test that did not run is a skipped one that says why. They are written as the run
ends, whatever its tests did, so a service reads them of a red job. The files are named by the binary,
its system and mode, and its shard.

Custom runners can import `preflight_order`, whose `init` seeds, selects the
shard's tests (by a hash of each test's fully qualified name, with the shard's seed) and orders them.
Test runs carry no environment from the build: Zig keeps a run's environment in
its cached configuration, so the runner reads the shard and seed when it runs.
Test artifacts that share a root module share its runner options and count record.

`-Dci-vm` runs what a build makes for riscv64 Linux, which no hosted runner is, on a
riscv64 Linux kernel under QEMU's system emulation (`qemu-system-riscv64` on the PATH),
where QEMU's user mode would emulate one process and leave out what a kernel does:
reaping, pidfds, io_uring, file maps. The machine is Alpine Linux's kernel and root
file system, pinned by hash in preflight's manifest and fetched only by a build that
asks for it, with a first process of preflight's own. Each test or program run boots
it (about a second), runs the program as the build's user with the host's directories
it names (where it runs, where it is, what its arguments point to) at their paths and
its scratch in the machine's memory (`TMPDIR` is `/tmp`, and `.zig-cache/tmp` and the tmp
of the cache the build names to the tests are tmpfs: the host's directories reach the
machine over 9p, which drops a shared mapping's write a read should see, FIFOs and a
directory's sync; what an argument names in there, as a temporary input the build made for the
run, and the directory the program runs in are the host's; an argument that names a file of the
system, `/dev/null` or `/bin/sh`, names the machine's own), and ends as the program ended: its exit code, or its signal, or 128 +
a signal no process can catch (SIGKILL, SIGSTOP), named. A run the build ends (a test past
its `--test-timeout`) ends its machine too. Its standard streams are pipes, as on any host. The watchdog's
bound is ten times as long there. The nightly tier's riscv64 job runs its ReleaseSafe suite
this way: emulated, warp's and xenoglyph's Debug suites ran out of the job's twenty minutes.

What a build makes for x86_64 FreeBSD runs the same way on FreeBSD's own kernel and
notoolchain image (its base system without the compilers) under KVM (`ci-vm=freebsd`): `qemu-system-x86_64` on the PATH and
`/dev/kvm` open to the build's user, on an x86_64 Linux host only; a build on any other host is
refused by name. The program sees FreeBSD's system read-only, its own devices with every
open descriptor at `/dev/fd` (fdescfs), its own `/tmp` and scratch as on the riscv64
machine, an empty home, and the host's directories it names at their paths. A directory
of the host's with a scratch beneath it is the machine's own, the build user's, holding a
bind of each of the host's entries (nullfs mounts a file on a file), so the scratch is
mounted on the machine's own directory, never on one of the share. A mount on a directory
of the share does not hold: FreeBSD's p9fs knows a vnode by its 9p qid's path and version,
and QEMU makes a directory's version of its mtime and size, so once the host makes or
removes an entry in `.zig-cache/tmp` (its build does, throughout) the machine's next lookup
of it is a new vnode, past any mount on the old one. What the program makes in a split
directory (a file, a directory, a link that stays inside it) is carried to the host's
directory when the program ends, and the run fails naming what could not be (a FIFO, a link
out of it, a name or a size the share refuses). The machine checks, before the program
starts, that each scratch is a mount of its own that names itself, and stops otherwise,
saying which. The machine stops a boot
that has not started the program in 180 seconds, or in 50 where the program is a test binary
the build serves, which Zig waits a minute for; a run that ends without the
program's ending (a panic, the deadline, QEMU ending) keeps its directory, console
among it, under `.zig-cache/tmp`, and writes the console's last lines to the build's
output. The nightly tier's FreeBSD job runs every package's Debug suite this way, so a
package that claims FreeBSD has a kernel's evidence of it, not only a cross-compile's.

On either machine, an argument that is the build's Zig (`.zig_exe`, `b.graph.zig_exe`) or a
path in its library (`.zig_lib`) is the machine's own Zig: ziglang.org's build of the same
version for the machine's target, pinned by hash in preflight's manifest and fetched only
by a run that names it. A program that
compiles with the Zig it is handed (glint's soundness suite) runs it there; the host's
would not start. preflight pins each machine's Zig for every release it verifies (0.17.0
and 0.17.1), and the machine takes the build's own: a build of another Zig is refused by
name.

The machine is Alpine's minimal system. Tests that need more of it, such as `git` or
`openssl`, name Alpine's packages in `vm_packages`; Alpine's own `apk` installs them
on the machine, over QEMU's user network, when the build first makes it. They come
from the release's repositories, verified by its signing keys. Alpine keeps only the
newest build of a package there, so a fresh cache takes the release's current build,
as a hosted runner's tools are its image's. An entry from a tagged repository
(`git@edge`) is refused: edge drops the build an entry names, so the machine would
stop being made. A package whose tests need a git newer than the release's names its
held git (below), which is on the machine already; `git` in `vm_packages` beside it is
refused.

### Held git

A package whose tests compare against git names git's latest release in `ci/workflow.json`,
the oldest git its tests run against, and every job that runs its tests runs that release or a
newer git, on every host and the riscv64 machine:

```json
{"git": {"version": "2.56.0", "sha256": "<the release tarball's>",
         "windows": {"x86_64": "<PortableGit-2.56.0-64-bit.7z.exe's>", "aarch64": "<PortableGit-2.56.0-arm64.7z.exe's>"}}}
```

`preflight held-git-pin 2.56.0` writes it: it fetches git's release tarball from
kernel.org and Git for Windows' two portable builds of that release, and writes their sha256s,
so a move to another git is a diff that shows them. A run reads no checksum from the
network: a download that does not match the configuration fails by name. A package that
names no git keeps the runner's.

A job runs the runner's own git, the first `git` on its path, where it is that release or
newer: `preflight prepare --held-git` asks it for its release and names it in `PREFLIGHT_GIT`,
and nothing is configured, fetched or built for it. A hosted job asks first, in a step of its
own (`preflight prepare --find-git`, whose output `build` says whether the job builds), and
restores, builds and saves the store only where it does, so a job that runs the runner's git
has no store to keep. A build says why before it starts, the machine's git and the release
named, and is timed as a phase of its own in the job's log and summary; a job that replays its
compile's runs finds its git the same way. preflight provides the release only where
the runner's is older, or where the machine has no git of its own (the riscv64 and FreeBSD
machines, whose git the tests' step builds), as follows.

On Windows the job unpacks Git for Windows' release into the store from its portable build
(`PortableGit`, the installer's files in a self-extracting archive), checked against the
hash, and puts it first on the path. No installer runs: one refuses to put an older release
beside the runner's newer Git, and over it could not replace the programs of the bash that
runs the job's steps. Everywhere else `zig build ci-held-git` builds git from the
tarball with `zig cc` for a target named outright (`aarch64-macos.13.0`,
`x86_64-linux-gnu.2.31`, `aarch64-linux-gnu.2.31`, `riscv64-linux-musl`), against zlib,
LibreSSL and curl built from the releases `build.zig.zon` pins by hash, fetched by any build
of a package that names a held git (its `zig build` reads them while it configures, whatever
step it runs) and by no other. No compiler, header or library of the host's enters: the build reads
what each of its programs links (Mach-O load commands, ELF `DT_NEEDED`) and fails on a
library that is neither a pinned source nor the platform's base (the SDK's on macOS,
glibc's on Linux; the riscv64 build is static and links none), and on one named twice. git keeps its own
assert()s (`-UNDEBUG`: zig cc's -O2 defines NDEBUG), as distributions build it; its libraries keep their flags.
A download is read to the length its response states: a body cut short is a failed transfer, retried, and only a
whole one whose hash differs refuses the pin. A build is kept in a store
(`PREFLIGHT_GIT_STORE`, else `preflight-git` in Zig's global cache) by release, recipe and
target, which a hosted job caches under that name, and is first on the path of the steps
after it, its program in `PREFLIGHT_GIT`. On the machine at hand `zig build ci-held-git`
builds it; a hosted job builds it in a step of its own (`preflight prepare --held-git`, 30 minutes),
before its tools' attempts.

It holds what an interop suite runs through git: HTTP and HTTPS as a client
(TLS and a SOCKS proxy through curl), the daemon, `http-backend`, credential helpers,
iconv (the platform's own) and, on macOS, the fsmonitor daemon. Perl's, Python's and Tcl's
commands, translations, PCRE and expat are left out, and a test that asks for one fails by
the command's name.

### Held toolchain

A package that pins preflight by a release tag (`?ref=vX.Y.Z#<commit>`) runs the checks and
bay that release carries, the ones its release tier ran, and builds none of them. preflight's
own release run packs each runner's toolchain for each Zig release it supports as
`toolchain-<runner>-zig-<version>.tar.gz`, names the package hash of each in `toolchains.json`,
and `bay release` attaches them to the GitHub Release. When the pin moves to another tag,
`bay generate` reads that file, no toolchain, and records in `ci/preflight.lock.json` the
release's tag and the hash of each toolchain the package's jobs take. A release without the
file, or whose file names no toolchain for a runner the package needs, stops it, named:

```json
{"toolchain": {"tag": "v0.29.0", "hashes": {"linux-zig-0.17.1": "N-V-__8A...", "macos-zig-0.17.1": "N-V-__8A..."}}}
```

and copies the record into the caller. The toolchain job `zig fetch`es its runner's asset and
refuses one whose package hash is not the recorded one, naming the asset, the tag and both
hashes. A package pinned by a commit records nothing and builds or takes the toolchain of
that commit as before. The pin's kind picks the path, and neither is the other's fallback.
The lint refuses a record for another tag, one under a commit pin, and none under a tag pin.

### Hosted gate

The gate has three tiers, and a dispatched fuzz run. Every job of the ci tier ends within ten
minutes, every job of release and nightly within twenty. The plan sizes each job's work to its
tier from what the lock records (below), deals a runner's work into as few jobs as hold it, and
refuses a job past its minutes by name. How many jobs a run holds at once is bounded only by what
the package says (`at_most`, below). A package that compiles apart (below) runs its suites and its
artifact checks (the cross job's shards and the links) once every compile has ended. In the release
and nightly tiers they wait for the source checks, the documented snippets and the option values
too, whatever those say, so a run holds the more of what is waited for and what waits: relic's
release its 9 compiles and 3 checks, or 12 later jobs with a third Windows shard, 12. Any other job of the gate need not
end first, and is counted beside both. The ci tier's suites wait for their compiles alone, as a
landing waits for them.

- **ci**: what every push to a `land/` branch and every pull request runs, on that commit: the source
  checks and the documented snippets (each a leg of its own, so a red lint never hides a broken
  snippet), the suite in Debug on every host, the package's compile in each of its
  `configurations`, and its own jobs that name the tier. A job's `shards` divide its run, never
  its compile, which each shard does whole, so the ten minutes go to the mode that compiles
  fastest and smallest: relic's suite compiled in a minute at 4.35 GB in Debug, and in four at
  6.9 GB in ReleaseSafe, past what the 7 GB macOS runner holds. A Debug run is about twice
  ReleaseSafe's (warp's macOS suite: 682 s against 308), and a package whose run is long takes
  `shards`. It has no cross compile: its suites compile the package for each system a landing can break, and
  every configured target compiles in the release tier alone, which a tag cannot skip. Main is
  kept green: a red push is fixed forward at once.
- **release**: dispatched on the head a release is cut from: the ci tier's jobs (its source
  checks at the release bar) with the macOS and Windows suites in ReleaseSafe in place of
  Debug, which the head's ci run ran on that commit, and the ReleaseSafe suite on Linux beside
  its Debug one, so ReleaseSafe, which keeps every safety check, on every host; the ReleaseFast
  suite on Linux, the one cross job, one link job per system whose
  SDK a target needs
  (`SDK link (Windows)` on the Windows runner; `SDK link (macOS)` on a Mac where a macOS
  target's build links a framework, else `link (macOS)` on Linux), a link of every other target
  but the Linux runner's own, in turn within the documented snippets' job and the source
  checks', which end first (the ones whose suite is the nightly's too, as a release waits for no
  nightly; `x86-linux-musl`'s Debug suite runs there as well, once the job's links are made; the
  cross job names a target Zig ships no libc for, which no job links), the hardened safety-on run,
  and the package's own jobs that name the tier.
- **nightly**: the heavy legs, once a week on the package's own day and on any head it is
  dispatched for: the suites of the ARM runners (Linux
  on aarch64 in Debug, Windows on aarch64 in ReleaseSafe), the Debug suite of each configured
  target a runner executes on an ABI not its own (msvc on the Windows runners, musl on the
  Linux ones; an entry whose `cpu` is past `x86_64_v3`, or past the baseline on ARM, is one some
  of those runners lack, and is checked and linked alone), the ReleaseSafe suite on a riscv64 Linux kernel under QEMU and the Debug suite
  on FreeBSD's kernel under KVM, the Intel Mac's ReleaseSafe suite for a package that names
  `x86_64-macos` in `systems`, the hardened ThreadSanitizer run and, where the package
  declares shakedown and its `fuzz_minutes` are not 0, the hardened fuzz campaign (in ReleaseSafe)
  and the fuzz job (that many minutes of its properties), the package's own jobs that name the tier, and the
  Debug suite on Linux with Zig master. With them, every suite the release tier runs and the ci
  tier does not, as the release run would: the source checks at the release bar,
  the ReleaseSafe suites on macOS and Windows, Linux's ReleaseSafe and ReleaseFast suites (the
  macOS runner's three nightly jobs hold one mode's shards, and ReleaseSafe is what ships; the
  ReleaseFast suite runs each benchmark once as it is built to run), the hardened safety-on run and the
  package's own jobs that name release and not ci, so that a release run meets no failing test
  for the first time. Each check lives in one tier: the release tier's artifact checks, the cross
  job and the links, which run nothing, are its own, run before every release, and the nightly's
  runners go to its runtime checks, the benchmarks' smoke run among them: no release ships the
  benchmarks. A package whose nightly cannot hold them is refused by name,
  as any tier past what `at_most` gives it is.

A package whose suite's compile outgrows a test job compiles apart: it sets
`compile_timeout_minutes` in ci/workflow.json, its measured compile with room, and its release
and nightly suites are each compiled once in a job of their own and run in jobs that compile
nothing. relic's whole suite in ReleaseSafe is one LLVM module of about 15 minutes on the hosted
Linux runner and 10.3 GB at its peak, past the 7 GB macOS runner, and every shard compiled it
again. For each suite job (each host, mode and step; each leg of the Linux legs' job) a compile
job (`compile (ubuntu-latest, ReleaseSafe)`) builds the job's step with its arguments and
`-Dci-compile-only`, running none of it, within `compile_timeout_minutes`, and hands on Zig's
caches as an artifact, with each run of the tests recorded; the suite's jobs replay their shard
of those runs with no Zig build. The Linux legs' job replays each of its legs so, the hardened run
and the coverage run among them: each leg's compile records under the leg's place in the job, and
the coverage leg reports from the counters its replayed runs dump. A leg that fails fails the job
by name once the others ran. The ThreadSanitizer job (`hardened-tsan`) replays its compile's runs
as a suite job does. A leg built again compiled each binary that reaches C or assembly
sources again, as Zig keys those by the files' identity on disk, never the same in two jobs
(9 of its 20 minutes). A package with a `before_tests_step` builds
the same step with the same arguments instead, and finds the compiles of its Zig sources there.
Zig's cache digest takes each input's path as
its system writes it, so Linux and Windows compile on their own runners, and macOS on Linux for
`aarch64-macos` (`-Dtarget`, which its jobs take too), both with the caches at one path, as a
macOS binary's debug information stays in the objects it names by path; a package whose build
links a framework for that target keeps the Mac's compile on the Mac, which only there has
Apple's SDK.

Zig's build runner starts compiles in a shuffled order, so a suite's, the most of its job, began
minutes late behind small ones (relic's ReleaseSafe suite, 8 minutes of a 13-minute job, began 4
to 5 minutes in). The package names the order in `addCi`'s `compiles`: `first`, the suite's one
or two, start as the job does; the rest wait on one another in chains beside them, the ones in
`then` ahead, longest first, and any it names in neither after those. A name the tests do not
reach fails them. No other job's order changes. The tools the build runs to make what it compiles
wait on one another too, in four chains: 64 of Cupola's shader compilers at once took 12 GB.

```zig
.compiles = .{ .first = &.{tests}, .then = &.{ servers, contract } },
```

A replayed run finds what its job has: the caches, the package as checked out, preflight, Zig,
and a copy of each other package it names a file of. The compile job refuses, by name, a run
that needs more: one that names a path in none of these, that waits on a step which writes
outside the caches (an install, so give an example `b.tmpPath()` to run in and not `zig-out`),
that makes or captures what another step reads, that checks a snapshot or that expects a signal.
The lint refuses the same runs on every host, before a push.
A run the tests' run waits for that names an output (a generator, `addNestedBuild`'s step, a check
that writes a stamp) runs in the compile job, on its runner, and fails it when it fails.
A path compiled into a test binary (`addOptionPath`) is the compile job's, which no replay can
change: hand it to the run instead, as `--preflight-env=NAME=` does. A path that must be baked is
baked resolved: bay's development build names the package's root `.zig-cache/bay/../..`, which
Zig keeps as written, and a replayed job, where bay never made `.zig-cache/bay`, cannot walk it.

A test machine's suite (`shards.riscv64`, `shards.freebsd`) compiles apart once it is sharded,
whether or not the package sets `compile_timeout_minutes`: its compile makes the machine's kernel
and image, the package's held git in it, and each shard boots them and replays its tests. In one
job it compiles where it runs, unless its package compiles apart.

A package that compiles apart compiles every job that runs its suite apart: its test shards,
its machines' suites, the suites on a target its runner runs on an ABI not its own (on their
own runner, for the target's CPU, building rather than replaying), ThreadSanitizer, coverage
and both fuzz runs. relic's hardened-fuzz compiled its ReleaseSafe suite for its whole job, and
the fuzzer never ran an input. A fuzz run's compile builds its campaign's tests the two ways
Zig's `--fuzz` builds them, plain and instrumented for the fuzzer (`-Dci-fuzz-instrumented`), and
fuzzes nothing, so the campaign compiles no test; the fuzz job's store is then under the caches
it is handed. A plan where a job would still compile its suite in its own minutes is refused by
name.

The ci options compile (each value of the package's boolean and enum options that no
configuration gives, or the builds that hold them in combination, `option_values` below) runs in jobs of its own, `options`, in the ci and release tiers, never
beside a job's own work, whose minutes count only that work (a release's links may join them once
both are measured, `steps_seconds` below): glint's four values, 285 to 300 s
each, took its Debug suite's job past its ten minutes beside it. The lock's `options_seconds` lists each
value by `name=value`, with its measured seconds or `null` until it is measured
(`{"ref-formats=files": 433, "large-objects=false": 436, "mode=small": null}`, each value's
compile in its options job, which compiles four side by side at -j1 on a 4-core runner). The
plan reads the file alone. `generate` lists the values the build declares, keeps each one's
measured seconds and drops one that is gone or that a configuration gives; the lint, which
configures the build too, names each the list lacks or holds past it. A package whose build
declares none has no options job. Each tier compiles them
in the fewest jobs whose parts fit its job: `options`, or `options (1/2)` and
`options (2/2)`, each compiling its part alone (`-Dci-options-part=1/2`, `preflight options --part 1/2`),
whatever the package compiles in. The values are dealt the longest first, each to the part with
the fewest seconds so far; a value with none measured, a new option's, weighs the mean of those
measured, so it lands in one part as any other value does. A part fits when its values, run
four at a time, the longest first, each in the first slot free, take no more than its tier's
job less what an options job spends outside them (`setup_seconds`, below): 255 s in ci and 855
in the release tier for a package that measured no setup. A value past that alone compiles in the tiers it fits, and the other tiers' jobs leave it
(`-Dci-options-tier=ci`, `preflight options --tier ci`); `generate` names each such value. One
past every tier's is refused by name. The parts are fixed by the file, never by a run, and each
job deals them alike. `at_most` counts each of them.

A runner's suite whose binaries are past one compile job's memory or minutes compiles in
several, as `compile_jobs` says by host and mode, as `shards` do (`{"macos": {"ReleaseSafe": 2}}`):
the suite's own binaries (the package's `compiles.first`) are dealt one to a job, then
`compiles.then` and every other compile in turn, each job named for its share,
`compile (macos-latest, ReleaseSafe) 1/2`. Each records the runs of its own binaries, the first
the setup step's too, and the suite's jobs take every share's caches. relic's two ReleaseSafe
suite parts for the Mac peak at 7.4 GB each: both beside its programs are past a 16 GB runner,
and one after the other about 21 minutes. Each compile job's log prints every binary's time and
peak memory (`--summary all`), which is what the count is chosen from. The count is fixed. Every suite compiled apart takes its count the
same way: a leg of the Linux legs' job by `linux` and the leg's mode, a machine's suite by its
machine, `riscv64` or `freebsd` (relic's `{"linux": {"ReleaseFast": 2}, "riscv64":
{"ReleaseSafe": 2}}`, whose two compiled for 16 of their 19 minutes). The ThreadSanitizer run takes its own by
`tsan`, a number or `{"Debug": 2}`: its one build is Debug's, and the binaries dealt are those of the step it runs.

Each suite job compiled apart takes its own compiles and no other's: its matrix entry holds how
many (`compiles`), and its unpack refuses fewer, naming the compile that made none. A compile
that fails fails its own suites, and the run's other suites take theirs and run; the run's proof
still needs every compile. Every suite job of relic's nightly was skipped for one
compile's red, as each waited on every compile.

A compile job holds a runner as every other; a package without
the key compiles in its test jobs and spends none.

A release needs every job of its release tier green on the head it is cut from, in any run. Each
green run leaves its proof, `preflight-<tier>-<sha>`, by which `bay release` and `bay audit
releases` find it. No release
waits for a nightly: what the nightly alone runs is read after the next scheduled one, unless it
is dispatched on the release's head.

A release pins each package at a release: on the commit that makes one (the CHANGELOG's newest
release is the manifest's version and nothing waits under Unreleased), the release tier refuses a
git pin that is not at a tag, `?ref=<tag>#<commit>`. On any other commit it names such a pin and
passes, so work built on a package's unreleased commit is proved before that package is released.
A pin that no branch or tag of its remote holds is refused in every tier.

The matrix is fixed: each job is the one this list names, each suite in the jobs `shards` gives
its host. How many of them a run may hold at once is the package's to say, as only it knows the
account's runners and what else asks for them:

```json
{"at_most": {"ci": {"jobs": 8, "macos": 2}, "release": {"jobs": 14, "macos": 3}, "nightly": {"jobs": 19, "macos": 3}}}
```

A tier it gives no number, or a package with no `at_most`, is refused no plan for its size:
GitHub queues what the account cannot run. A plan past a number is refused by name at `generate`,
naming each runner's jobs: lower a host's `shards`, move a job of the package's own to another
tier, or raise the number. The nightly's 19 leaves an account of 20 the runner Zig master's job
takes, which `at_most` does not count. These three leave landings room on a free account's 20
runners, 5 of them macOS. A job queued too long for a runner is cancelled by GitHub, and its run is
red unless a schedule started it, so packages that share an account do well to say them.

The nightly tier's Zig master job, the next release in development, never blocks: the run's
summary reports its result, and a break is a note for the next port's rewrite table.
Every hosted job builds with the package's own Zig, the one bay builds it with on the
machine: build.zig.zon's `.zig_version`, else its `.minimum_zig_version`, exactly, which
`generate` writes into the caller (`zig:`), or a verified release a job of the package's own
names (`zig` in ci/workflow.json). A tool's run, the fuzz campaigns (`fuzz`, `hardened-fuzz`)
and ThreadSanitizer's (`hardened-tsan`), builds with the newest release preflight verifies of
that Zig's minor instead: what it finds is the package's on any patch of the minor, and its
tool is Zig's own, which a patch fixes (0.17.0's build runner panicked in some fuzz campaigns;
0.17.1's does not). The suites, checks, compiles and links prove the package's own Zig.
Each job takes its runner's toolchain built with its Zig,
`<runner>-zig-<version>`, and no workflow names a Zig of its own, so the hosted jobs and a
local gate never build with different ones. A package whose manifest names no Zig, or one
preflight does not verify, is refused at `generate`. The setup action takes `zig-version`
(the job's Zig, or master), and its cache keys carry it, and its output `tools-hit` says whether the external tools came from
their cache. The shared workflow runs external-tool setup separately, with up to
three attempts of five minutes each; on a tools-cache miss the first attempt has
thirty, since the setup step then builds the tools cold. A hung `apt-get update`
therefore expires at a step deadline and can be retried. Exhausted attempts fail
blocking jobs. A guest leg's QEMU install gives apt deadlines and retries of its
own, under a fifteen-minute step. Every Zig master step has a deadline, with their
total below its job timeout, so a hang remains an advisory failure and the blocking
jobs decide the run's conclusion. Its setup has thirty minutes, since it compiles
preflight's checks with Zig master, and its suite twenty.

Call `.github/workflows/zig.yml` pinned by the same commit as the package. Pass
that commit as `preflight-ref` and the tier as `tier`. A run checks it before it builds
anything (`preflight pin --ref`): a manifest that pins another preflight than the caller
runs, a re-pin whose caller was not made again, stops the run by name, since its jobs
would run an older preflight than the build calls. So does a git pin of the manifest, any
dependency's, that no branch or tag of its remote holds: a host serves such a commit only as
long as it keeps it, so a pin to a deleted branch's commit builds until the host collects it,
then fails to fetch in every consumer at once. Each remote is fetched once, its commits alone.
A release run (`--release`) also holds each git pin, `dependencies`, `dev_dependencies`,
`tools` and `overrides` alike, to a release of its package: `git+<remote>?ref=<tag>#<commit>`, the tag's commit
the pin's. A bare commit, a branch, or a tag at another commit is refused by name, with the tag at
the pinned commit where there is one; an archive's pin is judged by its hash.
Every action `zig.yml` and its
composite actions use is pinned by commit, its release in a comment beside it, and the gate
holds a repository's own workflows to the same: a `uses:` under `.github` that names a tag
or a branch, which the action's owners can move, fails it by file and line. The sample caller in this
repository shows the trigger and concurrency policy:

- Each push to a `land/` branch runs the ci tier on its own commit, and a landing
  fast-forwards main only from a green head, so every commit on main has the status its
  landing's run gave it; a push to main runs nothing, which would run the same commit twice. A
  push that changes only `docs/**` and top-level Markdown (`paths-ignore`) runs nothing, and
  other branches' pushes start no run.
- Pull requests run the ci tier, the status check to require; a newer push to a pull
  request cancels the run of the older.
- A schedule runs the nightly tier once a week, on the package's own day, never Monday, and at
  its own minute (from its manifest's fingerprint), so the account's runners never take every package's heavy legs at
  once. Dispatch runs the tier it names, ci by default: bay dispatches the release and nightly
  tiers on a release's head.

The options of `ci/workflow.json`, all off or defaulted in a new project. Any other key is
refused, so a misspelt option fails the plan instead of quietly changing nothing.

- `jobs`: the package's own jobs, each a build step the gate runs beside its own:

  ```json
  {"jobs": [
    {"name": "conformance", "step": "test", "directory": "conformance", "os": ["ubuntu-latest", "macos-latest"]},
    {"name": "report formats", "step": "check-reports", "setup": "reports-setup", "tiers": ["release"]},
    {"name": "corpus sizes", "step": "check-sizes", "tiers": ["ci", "release"], "setup": false, "timeout": 8},
    {"name": "ThreadSanitizer", "step": "test", "args": ["-Dthread-sanitizer=true"], "tiers": ["nightly"], "shards": 3},
    {"name": "git master", "step": "ci-git-master", "advisory": true}
  ]}
  ```

  `os` defaults to Ubuntu, and takes another image of a system the plan has by GitHub's label
  (`["macos-latest", "macos-15"]`), whose job is planned and counted as that system's; `tiers` defaults to ci and release (each of ci, release and nightly; any
  other name is refused); `args` holds whitespace-free `-D`
  flags (the package's `build_args` are its own builds', not a declared job's), and `-j<N>` where the job's build is to run more steps at once than
  Zig's default, the machine's cores less one: a job of several long runs, which else may wait for one another; `directory` is
  relative to the repository and defaults to the package; `setup` runs the package's
  `setup_step` (true, the default), nothing (false) or a step of the job's own; `timeout` is
  in minutes, at most each named tier's (its own when shorter); `shards` splits a test step over that many jobs on each host, a fixed count, each running the
  share `PREFLIGHT_SHARD` names, as the hosts' own test jobs are split. A declared job has the gate's setup, caches and toolchain, and a landing waits for
  it. `advisory: true` runs it and shows its result without taking it, as the Zig master job
  is run: each of its steps continues on error and has a budget, so the job ends "success"
  whatever they did, its name ends in `(non-blocking)`, as no other job's may, and its last step names each outcome in the
  run's summary and warns on the run when its suite did not pass (a package's tests against a
  dependency's unreleased head, such as relic's against git's). Its `timeout` is its run's,
  at most 232 minutes; its job has that and 128 more for its other steps, and it runs on a
  runner of its own, counted among the run's jobs. `within` names a job of the same tier on
  the job's own runner (one of the planner's, or another declared job), and the job runs inside
  it as a step, after that job's own step, in its directory, with its packages fetched and its
  `setup` run first:
  a small job takes no runner of its own (preflight's sample builds run so, inside its own suite
  jobs and the macOS ReleaseSafe job). It runs whole, whichever shard of a sharded suite holds
  it. Such a job has no `shards`, `timeout`, `zig` or
  `advisory` of its own, and one that names no job of the tier on its runner is refused by name.
  It runs in the tiers it names alone (a release job of the package's own also runs nightly; one
  run within another does not), and inside whichever job holds the job it names once the Linux
  legs (`legs_seconds`) or a system's links (`links_in_one_job`) share jobs: `within`
  `hardened`, folded with another leg, runs in that legs' job, after hardened.
  Work that is not a check, such as a measurement dispatched by hand, belongs in a workflow
  of its own.
- `systems`: the systems the package runs on, each a machine its suites run on, as
  `["x86_64-linux", "aarch64-linux", "aarch64-macos", "x86_64-macos", "x86_64-windows",
  "aarch64-windows"]`: `x86_64-linux` (the Linux runner), `aarch64-macos` (the Mac),
  `x86_64-windows` (the Windows runner), `aarch64-linux` and `aarch64-windows` (the ARM
  runners), `riscv64-linux` (its kernel under QEMU), `x86_64-freebsd` (its kernel under KVM)
  and `x86_64-macos` (the Intel Mac, `macos-26-intel`). The plan runs suites on those and no
  other: a system left out has no job, and the lint configures no build for it, so a package
  whose build refuses riscv64 or FreeBSD names the systems it supports. A package that names
  none runs on every one but `x86_64-macos`, which holds one of the account's macOS runners
  and so runs only for a package that names it, in the nightly tier as the ARM runners do,
  its jobs counted among the macOS ones. A target the package only compiles for is
  `targets`'. Refused, by what is wrong: a name of no system here, one named twice, an empty
  list, a list whose landing would run no suite (none of x86_64-linux, aarch64-macos,
  x86_64-windows left in the ci tier), and a setting of a system left out (its `shards`,
  `compile_jobs`, `suite_args` or `nightly_suites` entry). The hardened runs, the fuzz job,
  coverage, the Linux release legs and Zig master's job run on x86_64 Linux: a package
  without it runs none of them, and its hardened profile or fuzz minutes are refused. The
  source checks, compiles and links stay on Linux, where they run none of the package's
  code. Each release's `site.json` names the systems with the runner each one's suites ran on
  (docs/release-data.md).
- `targets`, `build_args`, `hardened`: what the tiers build and run, described below;
  `hardened` only without the strict policy, under which every package is.
- `at_most`: the jobs a run of each tier may hold at once, `jobs` in all and `macos` of them on
  macOS, by `ci`, `release` and `nightly`, each tier and each number optional (above).
- `option_values`: how the values of the package's options are compiled (`options`, above).
  `depth` is how many options' values are compiled together: 1, each value alone, unless it says;
  from 2 to 4, builds that each give every option a value and between them hold every value of any
  that many options together, as few as a greedy choice finds (four flags at `"depth": 2` are about six
  builds, and not the sixteen of their product). `exclude` names what no build gives, each with its
  reason: a value (`"tls=true"`), an option, left at its default (`"docs"`), or values kept apart
  (`"http=false,tls=true"`), which want a depth from 2. What the build does not declare is refused.
  `generate` lists the builds in the lock, `one=value,other=value` where one gives several.

  ```json
  "option_values": {"depth": 2, "exclude": {"http=false,tls=true": "TLS is HTTP's own"}}
  ```
- `shards`: the jobs a host's suites run in, by host, where the package chooses them (below).
  A host it does not name takes the count measured (the lock's), or one job.
- `suite_args`: flags the standard suite jobs take over `build_args`, keyed by tier (`ci`,
  `release` or `nightly`), by one suite's name (below) or by leg, the `shards` keys of the suites
  (`linux`, `macos`, `windows`, `linux_arm`, `windows_arm`, `riscv64`, `freebsd`, `macos_intel`),
  as `{"ci": ["-Dref-formats=files"], "riscv64": ["-Dsuite=quick"]}`: a quick form of the suite
  on every landing, the whole one everywhere else, and a leg whose whole suite outruns its jobs
  where a smaller one proves what the leg is for (relic's riscv64 suite under QEMU ran its whole
  suite out of two jobs' twenty minutes, its quick one in 9 to 10 in one). A leg's flags reach
  its suite jobs in every tier it runs in, a tier's its suite jobs of that tier; only suite jobs
  take them. A suite's name, as `within` takes it (`{"test (ubuntu-latest, ReleaseSafe)":
  ["-Dlarge-objects=true"]}`), gives its flags to that suite in every tier it runs in, to its
  compile and its replay alike, in place of a tier's or a leg's value of the same option: a test
  too heavy for every suite runs in one, and compiles it once. A name the plan has no suite for
  is refused, with the names it has. None of these reach another job (not the source checks,
  snippets, compiles, links, hardened runs, the fuzz job or the package's own jobs). Another key
  is refused, so is an option a leg and a tier it runs in both give, and the flags are checked as
  `build_args`' are. A suite job given them is a record of its own, its arguments being in its
  key.
- `nightly_suites`: the hosts, `macos` or `windows`, whose ci suite runs in the nightly tier
  instead, as `["windows"]`: for a suite that cannot finish in a ci job's 10 minutes from cold
  caches whatever its `shards`. It runs there in the mode and shards the ci tier gave it, in a
  nightly job's 20 minutes, and `at_most` counts it there.
  Linux's suite always runs in the ci tier; a package that names none runs all three there.
- `macos_image`: the GitHub image the package's Apple Silicon jobs run on, by its label, its
  own `jobs` on `macos-latest` among them; `macos-latest` otherwise. A package that needs an SDK
  newer than that image's names one that holds it (`xcode-27`). A job's name still says
  `macos-latest`: it is what the measured seconds and `within` know the job by.
- `links_in_one_job`: the systems, `macos` and `windows`, whose links share one job, as
  `["macos"]`; each target's link is a job of its own otherwise, as a link to a system's SDK
  takes minutes (relic's two Windows links ran 12 each, and out of time in one job).
- The plan folds nothing to fit the runners: the legs are laid out as their seconds fit
  (the lock's `legs_seconds`), the Linux links by theirs (`steps_seconds`), and each macOS or
  Windows link is the job the release tier runs and measures, unless
  `links_in_one_job` says otherwise, and a tier past what `at_most` gives it is refused by
  name, naming both.
- `compile_step` (default `check`): the step the ci tier's configurations compile.
- `setup_step`: a build step that installs the package's external tools, run before its tests
  with three attempts of five minutes (the first thirty on a tools-cache miss); `before_tests_step`: a step run before the tests.
- `git`: the oldest git every test job runs, git's latest release (above), written by `preflight held-git-pin`.
- `fuzz_minutes`: the nightly tier's fuzz job's minutes, 10 by default and at most; 0 for no
  fuzz job and no hardened fuzz campaign (`hardened-fuzz`), as a package that takes shakedown for
  its benchmarks alone says. A dispatched fuzz run (tier `fuzz`) can give its own.
- `pages`: `true` where the package publishes its site on GitHub Pages (The package's site,
  above); none by default, and its caller then grants no Pages permission.

What the planner reads elsewhere is no key here, and is refused by name with where it is read:
the package's Zig (build.zig.zon), its policy (`ci/preflight.json`), whether it is fuzzed (its
manifest declares shakedown), the targets that link a framework (its build), and what the lock
records.

#### The lock

`ci/preflight.lock.json` is written by `generate` and `measured`, and by nothing else: what they
found of the package that the plan is made from beside `ci/workflow.json`. It is committed, a
package with nothing to record has none, and one that is taken away is written again.

```json
{
  "schema_version": 1,
  "toolchain": {"tag": "v0.23.4", "hashes": {"linux-zig-0.17.1": "N-V-__8A..."}},
  "measured": {
    "setup_seconds": 96,
    "legs_seconds": {"ReleaseSafe": 199, "ReleaseFast": 190, "hardened": 288, "coverage": 250},
    "steps_seconds": {"source checks": 212, "documented snippets": 4, "lint-types": 155, "link x86_64-linux-musl": 180},
    "options_seconds": {"http=true": 41, "http=false": null},
    "shards": {"windows": {"Debug": 2}},
    "shards_seed": 17
  }
}
```

- `toolchain`: the held toolchain of the release preflight is pinned at (above).
- `setup_seconds`: the steps before its gate of a job that holds Linux legs or option values,
  as the package's cold jobs measured them
  (checkouts, Zig, the setup's restores and the Maker's build, a compile's unpack), from 1 to
  300; 150 where none is given (glint's cold options job took 142, relic's legs job 96). A job
  spends that, the three minutes its watchdog leaves the caches' save on the default branch,
  and 15 s of its build's end outside its work: a release or nightly job gives its legs, and
  an options job its values, 20 minutes less that, 855 s with none given; a ci options job 10
  minutes less it, 255 s. A plan is the same on every branch, so it holds the default branch's.
- `legs_seconds`: each Linux release leg's measured seconds, by `ReleaseSafe`, `ReleaseFast`,
  `hardened` and `coverage` (the nightly's), what runs within its job (`within`) included, as
  `{"ReleaseSafe": 199, "ReleaseFast": 190, "hardened": 288, "coverage": 250}`. The nightly's
  ThreadSanitizer run is one of them where `hardened-tsan` is given its seconds here and the package's
  Zig is the newest patch of its minor, with which that run is built, and a job of its own
  otherwise; `preflight measured` keeps the entry, and adds none. Each tier
  folds its legs into the fewest jobs whose legs, run one after another, end within what a job gives
  them (its 20 minutes less what it spends outside them, `setup_seconds`) on a runner 1.45 times
  slower than the one measured: 589 s measured where a job gives 855. They are dealt the longest
  first; one past that alone has a job of its own. Where that takes more jobs than `at_most` gives the
  tier, they are dealt by the seconds measured alone, and `preflight measured` names each job a slower
  runner would not end. A leg with no seconds weighs the
  mean of those given; with none, the legs take two jobs, ReleaseSafe with hardened and
  ReleaseFast with coverage. A leg past that alone is refused: split it with `shards`, and
  measure a run of its shards. A leg split into shards keeps its jobs.
- `steps_seconds`: the measured seconds of each step of the release tier's Linux jobs that take
  links, by its name: a job's own step by the job, a step of the package's own run `within` it by
  its name, and a link as `link x86_64-linux-musl`. The release links every target its own suites do
  not, and those Linux links are steps of jobs it has already, `documented snippets` and `source
  checks`, each run whatever the others did. They are dealt the longest first, each to the job
  whose steps take the least, the package's own among them; once links are measured, the options
  job takes them too, where its values are. A step with no seconds weighs the mean of those given;
  with none, the lint's types half weighs as five links and the 32-bit x86 suite as eight, so
  the two are in different jobs. A job whose measured steps are past what a release job
  gives its work (`setup_seconds`) is refused, with each step's seconds.
- `options_seconds`: each value of the build's options that compiles in the options job (above).
- `shards`: the jobs each host's suites need, by host and mode, for the hosts `ci/workflow.json`
  gives no count.
- `shards_seed`: what the names of the tests are hashed with to deal them to the shards (below), one
  number for every host and count. Of 256 it is the one whose worst deal is the least: over all the
  package's sharded suites, what the tests of the heaviest shard take over an even share. relic's two
  Windows shards, dealt with none, took 1.07 to 1.14 of one. With none here, the names are hashed as
  they are.

`setup_seconds`, `legs_seconds`, `steps_seconds`, `options_seconds`, `shards` and `shards_seed` are measured, not guessed:
`bay measured -- DIR` (`zig build measured -- DIR` without bay) writes them into the lock from a hosted run's
timings, which every job uploads (`timings-<tier>-<job>`;
`gh run download RUN -p 'timings-*' -D DIR`). Each job records each step it runs, its seconds
whole (fetch, setup, compile and tests), the seconds before its gate and whether its setup's
and its compile's caches came back, and each test's seconds, when it ended and when its binary
was compiled. Only a cold step sizes anything, the most the run's cold jobs took: the steps
before the gate of a job that holds Linux legs or option values, a leg's seconds with what runs
within it, an option value's compile, and for each `shards` entry the fewest jobs that hold,
for each suite it sizes, its compile, what runs within it and an even share of the seconds its
tests ran in, side by side, in what its tier's job leaves beside its own setup. A step whose
cache came back, one that failed, and a suite with a job not measured cold are named and left
out, but for those that passed: whatever their caches gave them, what a leg's or an option value's
took together raises a size here it is past. A step of `steps_seconds` nothing cold measured is
written at what it took, and named: the source checks restore the default branch's cache in a
release's run too. A step the job's time ran out on is written with the seconds it had taken, and
named as a lower bound: it may be the longest of all, and with no size it would weigh as the mean of
the others. What a run measured in part raises a size and never lowers it: a setup or an entry one of
whose jobs, in any tier, was not measured cold, so give it each tier's run to lower one (`DIR`
holds one run's artifacts, or a folder of them for each of several runs). A compile that is no test binary's
and runs beside the tests throughout is counted as theirs. A host whose `shards` are given in `ci/workflow.json` is named where its suites need more, and
left as it is. It says of each sharded
suite how evenly the seed in force deals it and how evenly the one it chooses would, so a seed grown
old is seen. It chooses one only from a run of every sharded suite, in each tier, whose shards all
passed, and the same times choose the same seed on every machine. Each shard's times are those of the
runner it had, and one runner takes the same tests in up to 1.45 times another's: how evenly a seed
deals is as exact as the runners were alike, while the seed chosen holds across them (relic's, chosen
from three tiers' runs, deals each Windows run apart within a hundredth of even). It prints each change and writes the lock. Sizes a tier's plan would refuse (a leg a longer setup leaves no job for, or
more jobs than `at_most` gives the tier) are not written, and it fails with why; the shards' seed, which adds no job, is
written all the same. A run never tunes itself.

`ci/workflow.json` and the lock are the declarative input, and the caller is wholly generated
from them:
both reusable-workflow references, the checkout pin, triggers, concurrency policy and
each tier's matrix, with the declared jobs. Make it, and make it again after a pin moves,
with:

```sh
bay generate
```

(`zig build generate` without bay.) It finds the package's caller under the repository's
`.github/workflows` and writes it again where it is, or writes `.github/workflows/ci.yml` at
the repository's top when there is none; where that file is the caller of another package of
the repository, it writes one named for its own directory beside it (`ci-<directory>.yml`).
The lock is brought up to date first: the toolchain of the release pinned, and the option values
the build declares. A caller that is current is left as it is. A train
(`bay --workspace release`) runs it after moving a member's pins.

It writes the repository's `.gitattributes` beside it: every text file LF on every system
(`* text=auto eol=lf`), so a Windows checkout writes no CRLF into a file a test reads byte for
byte; the files the package holds as bytes, named as patterns from its directory in
`ci/preflight.json`'s `binary` (`"binary": ["testdata/**", "src/zone/tzdb.bin"]`), those of
every package of the repository that has a caller; and
`CHANGELOG.md merge=union`, so two changes that add entries under one group both keep them.
The lint and the gate hold the file to what `generate` makes, as they hold the caller. A file the
package wrote before it had preflight is replaced once it holds no rule the new one lacks;
`generate` names each. Such a rule may stand in the `.gitattributes` of a directory below the top.

It writes the plan file too, `ci/plan.json` in the package's directory: each tier's jobs, what each
does as a hash equal in two tiers where the work is, the runners a run holds at once, and the
name of the artifact a green run leaves. bay reads it at a commit to know which runs prove a
release. The format is its own, with a version, and described in [docs/plan.md](docs/plan.md):
another CI that writes the file is read the same. The lint and the gate refuse one that is not the
caller's plan.

The generator reads the manifest's full immutable preflight URL pin; it never uses an old
workflow's pin. It refuses to replace a caller holding a job the configuration does not
declare, naming it, so nothing is dropped unseen; `--drop <job>`, repeated, lets go of a job
the configuration now declares under `jobs`. A `ci.yml` preflight did not generate is replaced
only once every job it holds is let go so, whatever its name. It refuses traversal and symlinks and renders
and validates all inputs before writing. Repeated generation is byte identical. There is no
package-local planner or Python dependency. This is an offline regeneration write, not a
crash-atomic or durable publication API. `--working-directory <relative-directory>` makes
a caller whose jobs run in another directory (its release's `site.json` and API docs stay the
package's own, and it carries no `coverage.json`, which would be the other directory's),
`--config <file>` names its configuration and
`--manifest <file>` the manifest whose pin it names; the caller's first line records them,
so generating it again needs none of them. Preflight alone uses `--self` to call its own
reusable workflows at `github.sha`. Its self-caller gates the sample, made once with:

```sh
zig build generate -- --self --config sample/ci/workflow.json --working-directory sample
```

`zig build plan -- --tier <tier> --output <file>` emits a tier's matrix records for
inspecting a plan; it appends hosted-output records. Consumer repositories keep only
declarative inputs, their generated caller and its plan file, never copied planner code.

### Releasing

preflight verifies; it neither versions, tags nor pushes. A package releases with bay
(`bay release`), which writes the release from `CHANGELOG.md`'s `[Unreleased]` section and
tags it only once every job of the release tier ran green on the head it is cut from (`ci/plan.json`
names the tiers, their jobs and each run's proof). Before you ask for that run, run the package's
tests and lint at its bar, `zig build ci -Dci-release` (`bay ci -Dci-release`): the everyday lint
leaves some systems' code, and what only theirs holds would fail the run first. That run is what
holds a release to it; nothing at the desk does. The gate (`zig build gate`, `bay gate` under bay), a step `addCi` adds, checks
in seconds what a release needs beside that run, each refusal naming its fix:

1. the caller and `.gitattributes` are what `generate` makes for the package's pins and
   configuration, so the hosted runs check the package with the preflight it pins (the
   lint checks this too, in a git work tree, so a stale caller fails the local gate and
   the ci tier before a push, not first at a release). A workflow that calls `zig.yml` and is
   not one `generate` makes, its first line or its gate's directory changed by hand, is
   refused by name; a package with no caller passes, and the gate says it has none;
2. the manifest's `.version` is the CHANGELOG's newest release, and the release README.md and every
   Markdown page below `docs/` say to install: each `<repository>#vX.Y.Z` of the repository with the
   manifest's name, another repository's left alone. A command that names a release as
   `?ref=vX.Y.Z` is refused: `zig fetch` takes the head of the default branch for it, under the
   tag's name, and with bay (`bay add`, `bay install`) it is a form of the package's own release
   that `bay release` does not move. Each release the last
   `v*` tag recorded is as the tag recorded it: every `## [X.Y.Z]` section of the CHANGELOG at
   that tag, heading and body, is the one now, so an entry written after a release goes under
   `[Unreleased]`, never into a section a Release already says (a rebase across a release's cut
   can move one there). A package with no tag has nothing to compare; where git cannot say (a
   tag that held no CHANGELOG, git failing) the check compares nothing and reports so, with
   git's reason;
3. the CHANGELOG says what the public API changed since the last `v*` tag: a change to the
   surface needs an entry in `[Unreleased]` or in a release made since, and a removed or
   changed public declaration of a module the package exports (`b.addModule`), or of its
   `build.zig`, which a build depending on it imports, a breaking one (`### Breaking` or
   `### Removed`), each declaration named in code form with its container (`` `S.y` ``). A container that is
   gone is named alone (`` `S` ``), and what it held is gone with it. A container moved or
   renamed is named once, its old path and then its new one in one entry (`` `S` is now
   `new.S` ``): that covers what it holds unchanged there, and what changed elsewhere only by
   naming a type of it. The modules are read from `build.zig`'s
   `b.addModule("name", .{ .root_source_file = b.path("...") })` calls at the last tag and now,
   those in a public function that makes a module for its dependents among them,
   so a module moved or no longer exported is compared too; a build that names a module or its
   root through anything but a literal is refused, since what its tag exported cannot be read.
   The surface is read with glint's project model from the modules' root files, following
   their relative imports and the types a function returning `type` makes. A line per
   declaration: a function's parameter and return types, a field's type, the fields a struct
   literal must name, what a public constant aliases, a constant's value, a tag's number (`enum(u8)`), the
   place of an extern or packed struct's field, and an exhaustive
   enum's tags and a tagged union's fields as one set, which every exhaustive switch names. A
   type is written as what it names, a container by the public path it is listed under, so
   respelling one through an alias is no change, and changing what a private alias names is. A
   private type a public function takes or returns is listed too, under `private.<name>`, since a caller writes or reads its fields; one only a public type's field names is that type's own state, and is not.
   Compared with a tag, a type is written by a path both sides have, so a second, shorter name
   for it, or a private type made public, is an addition alone.
   Layout, comments and parameter names are not part of it (a type that names a parameter is
   written with its place, `#1`), nor is the way an error set is written: it is compared by what it holds; an addition is no break, nor is a
   field given a default, and a constant's new value, or a tag's new number, needs an entry, not a breaking one. `zig
   build surface` lists the surface, `zig build surface -- --since <tag>` what changed (`-`
   removed or changed, `+` added). A shallow clone, or git failing, fails the check rather than
   compare with nothing. The last tag is the newest `v*` tag in the commit's history, whatever
   the CHANGELOG's headings say, and the CHANGELOG must name its release (`## [X.Y.Z]`). What it cannot see: an inferred error set (`!T`), which only the
   compiler's analysis of both revisions knows, and the members of what another package's
   module declares. A change of behaviour it cannot see at all: its author names it. CHANGELOG.md is read as bay reads it (bay's `changelog` module):
   an entry is a line under one of Keep a Changelog's groups or `### Breaking`.

The lint checks 2 and 3 on every commit too. The gate runs no job: the hosted tiers run them,
and `bay ci` runs the ci tier's checks on the machine at hand. `--working-directory <dir>`
reads the caller of a package whose planned jobs run in `dir` (preflight's own runs its
sample there).

### The linked graph

A package has two graphs. Its *linked* graph is the code an artifact of it links: its own
modules and what they import. Its *tooling* edges are the packages only its CI and checks
use: preflight itself, a linter, test support it pins for its own tests. A tooling edge is
a lazy dependency only CI steps ask for, so a project depending on the package never fetches
it, the way Cargo and Go leave out a dependency's dev-dependencies. A tool is a separate
program: it reads the package and links none of it, so it may be built with any revision of
anything, including an older one of the package it checks. That is how a tool checks itself:
its CI runs the revision of itself it pins, and moving a library the tool uses never waits for
the tool to move.

The lint reads the package's build with its own options at their defaults, and only preflight's
of the run's (`-Dci-…`): a run's selection of its tests (`-Dsuite=quick`, `-Dtest-filter`)
changes what the run builds, not the package the lint judges, so `zig build test -Dsuite=quick`
lints what `zig build test` does.

`lint` reads the configured build and holds every artifact the package builds to two rules,
for any project:

- **One revision of each package.** Two revisions of a package in one artifact are two sets
  of types that do not unify, and two sets of any state it holds once per program. The message
  names the package, both revisions and who pulls each. A package taken by path goes by the name
  its manifest gives it, so its copy and a fetched one are two revisions:

  ```
  core is linked in 2 revisions:
    core-0.1.0-rsxouifg... pulled by net, store
    core-0.1.0-rsxoutrd... pulled by testkit
  ```

- **No cycle between packages.** A package linked by another must not link it back: then a
  move of either ripples through both. The package under test is held to both rules as much as
  any other. It cannot pin its own commit, so a second revision of itself in its own artifact is
  always a cycle through a dependency's pin, and it is reported as one:

  ```
  the linked packages form a cycle: core -> testkit -> core
  ```

A test dependency that is built on the package's own types (test doubles taking the package's
ids, say) is the usual way in. Under bay the package under development wins over every release
of itself, so the dependency's import of the package is the package's own module: one copy,
neither a second revision nor a cycle. Without bay, the dependency's pin of the package is a
second revision of it in the package's own tests, and lint says so: a package that a test
dependency is built on develops with bay. Programs built in the package's graph from another package's sources
(a checker's own tools) are not the package's artifacts and are not counted.

What preflight adds to a package's artifacts follows the same rule. Its test runner, shard
order and watchdog link std alone; benchmarks and fuzzing measure through the package's own
`shakedown`, which the build that calls `addCi` declares, and are refused by name when it does
not. With bay, shakedown itself declares shakedown like any package: its development build
holds the package as a dependency, as it holds every package's. Nothing of preflight's own pins reaches a package's artifact.

A package two lines of which may meet in one artifact (a new major, or below 1.0 a new minor,
beside the old) is named in the manifest's `.coexist = .{ .name }`, the field bay reads to select
both lines and Zig ignores. It allows one revision per line: two revisions on one line are still
reported, as bay never selects them.

Every other manifest in the repository, a fixture's or a conformance build's, must pin each
package the root manifest also pins exactly as the root does: a fixture with its own pin goes
stale at the next re-pin and tests a revision nothing ships. Better, a fixture takes the
package from the root's dependency at build time, as `addConsumerCheck` does, and cannot drift.

### Hosted gate options

Targets are strings or objects with `target`, optional `cpu`, and optional
`args` (an array of `-D` feature flags). A triple may have several entries, each with a CPU
or `args` of its own: every one is checked and linked, and a job names those after the first by
their place (`x86_64-linux-musl#2`). An entry that one system alone can build, as only it holds
what the build needs, names that system in `built_on`
(`{"target": "x86_64-windows-msvc", "built_on": "x86_64-windows"}`, whose C needs the Windows
SDK), one of `systems`' names with a hosted runner. Its suite runs there, Debug in the ci tier (in
the nightly where `nightly_suites` names that runner) and ReleaseSafe in the nightly, unless the
runner cannot run it, and the Debug suite's first job links its benchmarks and helpers. The
release tier checks it there, in Debug and in ReleaseSmall, within that system's first suite job,
or in a job of its own where the tier has none there; it links there too a target whose suite no
runner runs.
Elsewhere the cross job leaves it out, and the lint and `zig build check` pass over it by name.
A system of `systems` whose build cannot be configured where the lint runs, and that no entry
gives a `built_on`, fails the lint.
An MSVC target that names no `built_on` builds anywhere while the package compiles no C for it; a build
of one that fails without the SDK is told of the key.
Any other key of an entry than `target`, `cpu`, `args` and `built_on` is refused. `build_args` supplies flags to every
host and target, but for an option the job's own flags give (a target's `args`, a configuration's
`options`, `suite_args`), whose value takes its place; target/CPU configuration belongs in its explicit fields.
For example:

```json
{"build_args":["-Dfeature=true"],"targets":[{"target":"x86_64-macos","cpu":"baseline","args":["-Dtrust-store=true"]},"aarch64-macos","x86_64-windows-gnu"]}
```

These flags must be individual whitespace-free `-D` arguments. Malformed
triples, arrays, CPUs, shard counts and booleans are refused, and so is `windows_git_latest` (the held git replaces it). A
workflow-level `test_timeout` is refused: `Config.test_timeout` bounds each test.
The source checks and the cross compile are jobs of their own. The cross compile is the release
tier's alone, one job. Static jobs explicitly distinguish `execute`, `objects` and
`link` operations; SDK links stay on their system's runner.

`ci-check` emits objects for the configured test graph, installed artifacts,
the `check` graph and public modules, the benchmarks and every program another step holds
for this machine in Debug, where every module it imports is built for this machine too,
helpers, generated inputs and transitive native libraries. The benchmarks as
they are built to run, in ReleaseFast, are the release tier's Linux ReleaseFast
suite's, which compiles them and runs each once (`--smoke`): that optimizing
compile took longer than all of a target's other objects together. The compile
projection carries target, CPU, optimization and source/header options; SDK
link requests stay on the original native modules. Zig resolves framework and
system-library names even in object mode, so those link-only requests are not
passed to the compile projection. `ci-link` links the original artifacts without
running them, the benchmarks in Debug; `ci` and `test` retain their required libraries
and framework declarations. No compile-only success certifies a native link.
On macOS the shared setup discovers `SDKROOT` and passes its identity as an
explicit build option, so configuration caches cannot retain another SDK; `-Dci-sdk=<SDK path>` is an explicit
local build option for native links, including an explicit macOS target or CPU.
The SDK search paths also reach transitive native dependencies. Foreign object
jobs do not require an Apple SDK.

The first job of a dispatched ci run filters changes. A dispatched branch whose commits
since it left `origin/main` touch only Markdown outside `src`, LICENSE or images runs the
documented-snippet check alone. Mixed changes, source Markdown and an unavailable base
keep the test gate. A push to a `land/` branch that changes only `docs/**` and top-level
Markdown starts no run; a pull request and the release and nightly tiers always run the whole gate, documentation or
not, so what a landing passes does not depend on a path filter.

Each host's suites run in the jobs `"shards"` gives it, a number per host, one by default:
`"shards": {"windows": 2, "macos": 2}` (keys `linux`, `macos`, `windows`, `linux_arm`,
`windows_arm`, `riscv64`, `freebsd`, `macos_intel`, and `tsan` for the hardened ThreadSanitizer run), or a
number per mode where a host's modes take their own time: `"shards": {"windows": {"Debug": 2}}`
gives the Debug suite two jobs and every other mode one (warp's Windows Debug suite takes 411 s
to ReleaseSafe's 188). A count is fixed, never tuned by a run: the one `ci/workflow.json` gives
a host, else the one `measured` wrote in the lock. A
count past what `at_most` gives the tier is refused at `generate`, naming each runner's jobs.
`cross` deals the release tier's cross job's targets into that many jobs, each target's
builds (its Debug and ReleaseSmall checks, and its objects where it builds them) in one, by
what they weigh: a build to objects, code generation through LLVM for a CPU no suite builds,
weighs four checks (warp's powerpc64 compile took 9 minutes, its checks 2 to 4). The heaviest
target goes first, each to the lightest job, and a job starts its builds to objects first, as
many builds at once as its runner holds. A package with more than one job's minutes takes
shards: warp's nine targets, past one job's 17.
Every job compiles the whole suite once, and the test runner picks its share of the test
cases: a test runs on the shard a hash of its fully qualified name picks, so every shard
computes the same split, each test runs exactly once, and a test's shard does not move when
others are added. Where the lock has a `shards_seed`, the hash takes it, and the plan writes it in each
shard's own text (`PREFLIGHT_SHARD=2/2@17`), so no shard is dealt by another than its fellows; a
new seed moves tests between shards and leaves every cache and job as it was. A hosted job prints the
command that runs its tests at the desk, its shard and seed before it. A test binary whose tests answer each other, or a step of the
host's beside the run, is named in `Config.unsharded` and runs whole on shard 1/n and not at
all on the others: split, one side waits on a side another shard holds (the sample's FreeBSD
machine tests, whose host's side waits for a test's word and reads what it made). Its host
steps act where the tests do, on shard 1/n or where `PREFLIGHT_SHARD` is unset.
Each test binary's tests are dispatched to workers: in a hosted job one per core of the runner, or
as many as `-Dci-workers=n` says, which the desk takes too: unasked, it runs each binary in one process. Zig's build runner asks a binary for its tests one at a time,
so one process would hold one core. The run the build talks to starts the workers, each the
binary again as a supervised runner with its own watchdog, hands each the next test as it
finishes one and answers the build in its order, each test with what it wrote, fenced so no
output lands on another test; the cores stay busy until the last test, however long each takes,
with no record of past times. A worker that ends mid-test, a crash or its watchdog, fails that
test with what it wrote and is started again for the rest. `shards` counts jobs; the workers
are the run's own, counted as it starts, never recorded. `-Dci-workers=1` runs a binary's tests one
after another in one process in a job too. An unsharded binary, one with a test runner
of its own, a run that captures or names an output, the riscv64 machine's leg and the fuzzing
build run in one process; the FreeBSD machine's leg has its workers inside the machine, whose
memory grows with its cores. Tests that collide when they run at once on one machine are isolation bugs,
fixed in their package, and `-Dci-workers=n` finds them at the desk as a job does. A path the tests read that only the build knows once it has made it, a
helper program the tests start, comes with the run: `run.addPrefixedFileArg("--preflight-env=NAME=",
helper.getEmittedBin())`, which the runner puts in the tests' environment as NAME, absolute
against the directory the run starts in, in each worker alike. A build option naming the path
makes the tests' compile wait on the helper's; the argument lets both compile side by side, and
resolves where the run runs, as a job that takes another's compiles runs it. A package's own jobs are declared in `ci/workflow.json`
`jobs` and run in the tiers they name (see the options below).
In the release tier, the one cross job on Linux checks every configured target, each keeping its optional CPU and flags, by Zig's analysis alone (`ci-check -Dci-semantic=true`, which emits nothing: `-fno-emit-bin`), in Debug and in ReleaseSmall, and compiles to objects, in Debug, one target of each CPU no suite of the tier builds (the suites build x86_64 and aarch64; warp's powerpc64 is such a CPU). Analysis catches what a target's or a mode's branches hold, a Windows-only error and a ReleaseSmall-only one alike, and in each public module's whole API, as glint's compiled roots name it, a public function no test calls among it, but no instruction: inline assembly compiles only in a build for its CPU, the suites' and the job's own. A target's C and assembly sources compile there in Debug only, once, in its Debug check; a package whose C must build in ReleaseSmall declares a job of its own that builds it so (`{"name": "ReleaseSmall", "step": "test", "args": ["-Doptimize=small"], "tiers": ["release"]}` in `jobs`). A declaration that exists to refuse its use is left unnamed in that API: one whose value is a bare `@compileError`, a function whose body is one, and one a target conditional gives a `@compileError` branch (`pub const waitTree = if (supported) waitTreeImpl else @compileError("...")`, its mirror, or a `switch` prong), which is how a public function some targets do not have is written, since a body that refuses some targets fails their check. Full builds of every target took warp's job past its limit, their objects thrown away. The builds run side by side, as many at once as the runner's cores and memory hold (`PREFLIGHT_JOBS` where the plan sets it), each at its share of them as `-j` (a build to objects, about four checks' work, a larger one where few checks run beside it, so that it does not run on alone on one core once they have ended), each one's output written whole once it ends; one that fails while the system ends a process for memory, the build itself or a compiler it started, runs again alone once the others end. The checks run on their host's baseline CPU target, so a
binary built once serves every runner model.

Every job takes the checks as a binary, and none compiles them. The first jobs of a
run, `toolchain`, build `preflight` and `bay`, one job per runner the tier's jobs run on
(Linux always; the ARM runners only for a tier that has a job there), which the planner
lists beside each tier's matrix in the caller (`<tier>-runners`), with `zig build toolchain
-Dtoolchain-runners=<runner>`, cross compiled, so the run waits for the slowest build and not
their sum. Each runner's build is cached under the commit and the runner, so a release or
nightly run of a commit takes what its ci run built, or takes the build that preflight's own
run made of the pinned commit: that run keeps it ninety days, one artifact per runner,
`toolchain-<commit>-<runner>`, and a caller reads it from there. `pinned` then checks the
package pins that preflight and, for a dispatched ci run, whether only documentation changed.
Each other job downloads its own runner's build, which its matrix entry names
(`toolchain`), and puts it on the path; their `fetch`, `prepare` and
`run` are its subcommands, and its `run` hands the build it starts as `-Dci-checks`,
which `addCi` takes in place of compiling the checks, and the bay beside it as `-Dci-bay`
(a build without the options compiles them, as local runs do). preflight's own suite takes
both for its tests, its warm runs and every fixture's build, so a shard spends its minutes on
its tests. The Zig master leg builds its own, since the checks
read the configuration of the Zig that compiled them.

Fetched packages, what Zig builds for itself, the package's own compile and pinned
external tools have separate caches. The fetched packages are one entry for every kind of
job on a system, keyed by the manifests; a re-pin falls back to the newest earlier entry,
and before the fetch such a store keeps only the packages the dependency tree names. The fetch
(`preflight fetch`) asks for what the job's own build does and, where the job's step runs the
lint, for what each build the lint configures does: every hosted job's, each target's and
system's, and the compiled roots'. Each try is bounded, and a network that refuses one is waited
out, so no check meets the network once the job's step has started. The cross, link and option
jobs fetch the same way for each of their builds before it runs. What
Zig builds for itself is the build runner and each target's runtime, which every `zig build`
compiles first, for the CPU model it runs on (the hosted runners have several, and a runner
built on one is of no use on another, so the cache is keyed by the model), each kind of job's
own and renewed weekly, falling back to another model's of the runner's kind. The package's own
compile (`.zig-cache`'s `o`, `h` and `z`) is each kind of job's with its arguments, weekly and
the model's, falling back to the newest earlier entry of its kind from any model: every suite
builds for a CPU each runner of its kind has (`-Dcpu`: x86_64_v3 on the x86_64 runners, the
baseline on ARM and the Mac), so what one model compiled the next finds; before its save the job deletes what no run made in 14 days and saves nothing past
2 GiB, named in its summary. These, the held git, a test
machine's packages (its emulator's, by the packages the runner has) and the package's external tools are saved
by runs on main alone, the scheduled nightly and a dispatched release, whose jobs build the
ci tier's kinds on each system (all but the ci lint's, which reads fewer systems than theirs and
which the weekly ci run saves), and every branch restores main's: a `land/` branch's and a
pull request's jobs restore the runner instead of compiling it, and the tools instead of
building them. A run elsewhere saves nothing, since GitHub keeps a branch's caches for that
branch alone and they crowded main's out of the repository's 10 GB. The tools are keyed by
the package's `ci/` directory, where its setup program names each tool's release, and no
other change renews them. The setup restores each cache, and the job saves it after its run whatever
the run's outcome (`.github/actions/save`), where it did not come back whole under its own
key: a job that ran out of its minutes cold still warms the next run, since Zig's caches are
addressed by content and what a job ended early had made is whole. The gate ends a job's
tests three minutes before its limit (`after_tests_s`), which leaves the save its two, and a ci
job off the default branch, a landing's or a pull request's, which saves nothing, one minute
before it (`after_tests_unsaved_s`).
Each job fetches what its own build asks for: it configures the build with the
job's arguments (`zig build --list-steps`) and builds nothing. A fetch that fails is tried three
times, 5 and then 10 s apart. One the network refused (a 403, a 429, a 5xx, a connection turned away, in
Zig's words or git's) waits 10 to 20 s, then twice that each time, at random within the range so
that jobs refused together come back apart, for up to 300 s or a quarter of the job's limit; a
`Retry-After` is kept to where preflight reads the answer itself. A try that brought a package
starts that time again, as such a network is not down, for five refusals at the most and never past
half the job's limit; the line that gives up says which bound ended it and how many packages are
missing. The toolchain, the packages of
preflight's own build, the git pins and the held git's sources wait the same way. Zig compiles the build script of every package a
manifest names once it is in the package cache, lazy and unasked for or not, so a
dependency only one job needs, such as the emulator a conformance job feeds, is named
in a build of its own under `conformance/`, with its own manifest, and that job runs
there (`working-directory: conformance` for the setup and the build). Named in the
package's own manifest, even behind an option, it would reach every build of the
package, and of a program on it, whose cache holds it: the Zig master leg among them.
The format and source checks pass over the `zig-out` and `zig-pkg` such a build keeps
beside its manifest. `zig build ci-setup` may install a repository's external tools
into the cached runner temp directory.

The design uses GitHub's standard [reusable workflows](https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows):
repository facts stay with the caller and common mechanics have one owner.

### Following a Zig release

`zig build fix` writes glint's deterministic fixes into the sources, each file whole or not at
all, then reports what is left, and names a file that changed while it ran, which it leaves as it
is; `bay fix` runs it again until a pass changes nothing, as each pass compiles its types
from the code the one before wrote. What the Zig release that builds the package deprecated
is among them, as glint's Z011 reads it from std's own source: a deprecated alias becomes the
declaration it stands for (`std.fs.path` becomes `std.Io.Dir.path`), a deprecated function
whose body only calls the replacement its doc names becomes that call
(`std.fmt.allocPrint(a, ...)` becomes `a.print(...)`, `run.addArtifactArg(exe)`
`run.addArtifactArg2(exe, .{})`, `b.lazyDependency(...) orelse x` `b.dependencyLazy(...)
catch x`), and the release's own set covers what no source says how to follow
(`std.mem.copyForwards` becomes `@memmove`, `@import("builtin").os` `builtin.target.os`).

A form the release took out of the language does not parse, so before the build is read
`fix` rewrites it over the file's tokens (`glint.Dropped`): `[_]T{e} ** n`, array
repetition, which 0.17 took out, becomes `@as([n]T, @splat(e))`. A repetition of anything
but a one-element array literal is named, line by line, for a person.

## API

`build.zig` exports what a package's own `build.zig` calls:

| Declaration | What it does |
|---|---|
| `addCi(b, package, Config)` | Gives the tests preflight's runner, adds to `check`, and adds the gate's steps ([Usage](#usage) names them), the benchmarks', the fuzzing and the hardened ones among them where the package has them |
| `Config`, `TestTimeout`, `Bench`, `Hardened`, `Compiles` | The gate's paths, unsharded binaries, the order of a suite compiled apart, watchdog, test log level and benchmarks |
| `addConsumerCheck(b, package, ConsumerOptions)` | Adds `check-consumer`, which the lint runs after itself, over the modules `.modules` names and those `.functions` make, which refuses a package whose `build` asks for a lazy dependency, and `fetch-consumer`, which fetches what it reads |
| `addNestedBuild(b, package, NestedBuild)` | Returns the step that assembles a nested build under the cache, its manifest from the package's own pins, and runs it |
| `addCheck(b, package, name, source)` | Builds, tests and runs a repository check program as step `name`, built for `toolTarget(b)`, so its sites are decided on every host |
| `toolTarget(b)` | The target to build a tool the build runs for, in place of `b.graph.host`: the host's, and x86_64 Linux in the lint's compiled roots, so the tool's sites are decided on every host |

A test runner of a package's own can import `preflight_order`. `preflight_order.init(io, process, args, tests, announce, unsharded)`
seeds, selects the shard's tests and orders them, returning `InitError` for a seed that is
no `u32` or a shard that is not `i/n` or `i/n@seed`. Its `assign(gpa, names, shard)` is the shard split
by itself: the tests whose fully qualified names hash to the shard. `Shard` holds a zero-based `index` below a
nonzero `count`; construct one with `Shard.init(index, count)` or parse hosted `i/n` or `i/n@seed` text; its `seed` is 0 where none is named.
The module links std alone, as everything preflight adds to a test binary does.
`assign` rejects invalid shards in every build mode. `TestTimeout.duration()` returns a checked `std.Io.Duration`; a custom bound
above `u64` nanoseconds fails configuration. Public waits keep std's Io vocabulary.
The tests step counts the binaries on preflight's own runner; one on a runner of its package's own
is not counted.

## Scope

- It is a build dependency only: no module a consumer compiles imports it.
- It does not format code: `zig fmt` does, and the gate checks the result.
- It starts no containers and schedules no runs.
- It rewrites code only when asked, with `zig build fix` (`bay fix`).
- It does not pick the files a gate checks: the package's `.paths` and `glint.json` name them.

## Built with

**tycho**, every coding agent in one folder (in development), and the Zig packages it
is built from.

## Testing

Run `bay test` for the check regression suite, `cd sample && zig build ci` to exercise the helper on a tiny package without bay, and `cd sample/bay && bay ci` on one developed with it.
preflight gates itself: `ci/layers.zig`, `glint.json` and `ci/preflight.json` hold its own
structure, and `zig build verify` runs its lint, tests and format check.
Cross object validation retains a compile step's `expect_errors` and diagnostic
limit. Zig matches the caller's expected diagnostics; wrong diagnostics and
unexpected success fail. Expected-failure steps request no emitted binary.
Ordinary positive artifacts still emit objects, and native SDK links retain the
original artifact graph.

glint and gantry are lazy build dependencies, built in ReleaseSafe for the checks and used
as libraries; the checks are a tool, and nothing of them reaches a package's artifacts.

## Rules a package declares

A package's own token and reference rules are ordinary gantry rules in its `ci/layers.zig`,
next to its layers; packages that only tests may import are `test_dependencies` in
`ci/preflight.json`, which no production file may import.

Gantry owns path syntax, compilation and matching. Preflight compiles configured
patterns through `gantry.rules.Globs`, returning malformed-pattern errors even for
empty sources or after an earlier pattern matches. It has no direct sweep dependency.
Generic Zig lint rules belong to glint: Z009 owns file-name case, Z011 deprecations
and their fixes, and Z013 dead private imports. Gantry's declaration liveness still
reports an import in a declaration nothing reaches.

## Licence

MIT. See [LICENSE](LICENSE).
