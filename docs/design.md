# Preflight design

Preflight owns repository gates, build and process orchestration, and the canonical hosted workflow planner. Gantry owns semantic architecture checks. Code-level rules belong to glint, which preflight runs for the repository: which files, with which imports and under which policy are preflight's; what a rule finds is glint's.

## Code rules

Preflight runs glint as a library in its own process, in one in-memory project, not as a child process. A child would need a result protocol to be told from a crash, and what the build alone knows (what each import binds, which modules it exports, which test is only a harness) has no surface on a command line. In-process, a file that cannot be read is an error, a panic is a failed step, and the verdict is read from the report itself, so no outcome has to be recovered from text or a receipt. The cost is that glint's runtime, and aegis under it, is built for every repository's checks.

Files are every Zig file `build.zig.zon`'s `.paths` ships, those in the directories a repository keeps code in beside them, and `build.zig`; `paths` in `glint.json` adds to them and never narrows them, so what ships is always linted, and a benchmark is gated without being shipped. Every import is resolved from the build's configuration, the same facts the structure and toolchain checks use: `std` from the compiler's library, a relative path as itself, a named module as the configuration binds it in each module that compiles the file. A name two modules bind to different files, or none binds, stays unresolved, never guessed. The cost is one read of every file the selection imports, standard library included, once per run.

A module whose bytes the configuration holds (a source file, a copied file, `addWriteFiles` contents, an `addOptions` module) is read and linted; a module whose bytes exist only after a build step runs (translate-c's output, a Run step's output file) is external to glint (`Project.Input.external`): its imports resolve to it, its members are opaque, and it is never linted, for generated code is no part of the package's hand-written source, which the bans govern. The roots of the modules the package exports (`b.addModule`'s) are glint's `Project.Input.exported`, from which it reads the public surface; a test compiled with a runner of the package's own and never run is a harness, owed no run.

The policy is glint's, read by glint's own `Policy` from the package's `glint.json` and `build.zig.zon`: the profile and the levels set over it, what the package's sources and its test code are, the files it holds unchanged from an upstream, and what it ships. An editor and `glint` on the command line read the same file by the same code, so they flag what the gate flags, and preflight holds no second reading of it: the fuzz check, the namespace layout, the package's paths and the structure check ask that one policy what a file is. The structure check's program holds no glint, since a hosted job compiles it where the checks' program comes built; that program writes down the source directories and the test patterns for it (`preflight sources`).

What preflight adds is a floor. Under the strict policy no rule stands below glint's profile `strict`, and each one that does is refused by name. The floor is judged once the packages of the run have declared their rules, so an aegis ban turned off is refused as one of glint's own is. Without the strict policy the levels are the project's, and a release fails on what every other run fails on. Above the floor the strict policy only reports: four opt-in rules (A012, A021, Z072, Z073) are raised from off in every package, count their sites and fail nothing, and the lint names each with no place left. A package gates one in its own `glint.json`, so a rule never turns a package red that did not choose it.

A run is complete or it is not a pass. The run fails on a file that does not parse or lower, on an exhausted fact budget, on a site a gating rule could not decide, on a file that cannot be read, and on a suppression that suppresses nothing (the default; a repository may turn it off). A finding the policy allows never hides one of these. A setting glint cannot honour fails by name rather than turn a gate off.

Exceptions are glint's inline `glint-ignore` with a reason, one site each. A key preflight does not read fails the repository that names it, and one that is glint's is told so.

The lint compiles a set of roots for each system the package builds for or runs on, and Linux's always; an everyday one compiles those of `everyday_systems` (`src/checks/glint.zig`), and the others wait for the release tier's bar, `-Dci-release`. Each is configured as its x86_64 target in `ci/workflow.json` is where it names one, else as x86_64 with its own entry's options, since a system's code is mostly every processor's. A named target has to compile; one tried is said where it does not, as no one promised it, with its first error, as code without types is code those rules never read. A target another system alone builds (`built_on`) is not tried here, nor its system in its stead, and the lint says whose code that leaves without types. Each is an x86_64 ELF whatever its system: Zig's self-hosted x86_64 backend writes ELF with DWARF for any of them, and glint reads no other format. Its aarch64 Mach-O backend took 34 GB on 22 lines, so arm64-only branches have no types and count as sites not reached. The build chooses its modules and artifacts by processor and system, and preflight gives each root ELF itself, on the module's copy: std.Build hands a dependency its target as a triple, which has no object format, and a build need not declare `-Dofmt`. A root holds its modules' Zig alone, as C and import libraries for Windows are COFF whatever the format asked, and is position-independent, as Zig refuses an `extern` of a library nobody links otherwise. What Zig settles for a whole compile it settles for a root as the build does: the mode, whether it is a test's, and libc, which a module may have only through a library the root leaves out; two roots share a compile only where they agree on all of it. `toolTarget`'s tools stay Linux's. glint owns which objects it reads and why not; preflight owns which systems are configured and says what was left out. One system's roots are in memory at a time (`glint.Runner`), so more systems cost time and disk, not memory. Measured on relic 0.32.0, whose roots are about 3 GB of objects a system: glint's part of the lint takes 20 s on Linux's roots alone, 36 s with Windows', 49 s with macOS' and 63 s with FreeBSD's; its largest process is 7.4 GB in each; and Linux alone leaves 204 conversions no root holds, where Windows' code brings that to 63 and the other two change nothing. The compiles are the most of it: after a line more in one file relic's lint took 98 s of CPU time on Linux's roots, 180 s with Windows', 275 s with macOS' and 349 s with FreeBSD's; cold, 236 s on Linux's and about twice that with Windows'. In a cold ci job, where Linux's took 178 s, all four could outgrow its ten minutes. Windows' code is worth its cost each day: of eleven packages that have some, it brought at least a tenth of the unchecked and deprecated calls Linux alone leaves within reach in nine, half or more in six, and it held findings Linux had passed in four. So the everyday lint reads Linux's and Windows' code, leaves the other systems' and says so in its last line, and the nightly finds what only they hold within a day. It is one list and no setting: which systems a landing's lint reads is no trait of a package. A runner that reads them all holds the disk for them, about 3 GB a system for relic.

The compiled roots are built by the step glint names, `compiled-roots`, and installed where glint names, so the roots a build gives glint's `addCompiledRoots` and those preflight finds are one step's. preflight declares its own, from the build it already reads (the tests the gate runs, the modules the package exports, its programs, its build scripts): glint's function lives in glint's build script, and a build given preflight's program (`-Dci-checks`) would fetch glint for it alone.

## A package's own checks

What only the package can check is a step of its build, and `checks` in `ci/preflight.json` names it. The lint's run ends before they start and they are one build, so none waits on another and a red lint starts none. They are names and not commands: the configured build then answers for each, whether it is there and whether the lint sits under it, before anything runs, and a check's options are written once, in the step. `check-consumer` needs no name there. A build that adds the consumer check wants it run, so the step joins the lint's checks where it is added, before `addCi` or after it, and `preflight fetch` fetches what it reads for any build that lists the step.

## Configured builds and target projection

`addCi` consumes the caller's actual `std.Build` graph. Foreign target checks project configured artifacts to objects, including test, helper, benchmark and transitive native-source modules. Native `ci-link` retains the original artifacts and their SDK libraries/frameworks. The machine's `check` analyzes each foreign target (`-Dci-semantic`) and builds objects for the first of each CPU other than its own (`matrix.deskObjects`), as the release tier's cross job does: a fault only code generation or inline assembly shows on a further target of a CPU is the hosted suites' and that job's to find. Object compilation certifies compilation; only native linking and execution certify those operations. Benchmark modules include the selected ordinary graph, which `ci-check` compiles in Debug for every target. Their ReleaseFast graph is built and run once, natively, by the release tier's Linux ReleaseFast suite (`-Dci-bench-smoke=true`): a benchmark's optimizing compile outweighs every other object of its target, so no target's objects repeat it.

The checks are one binary per runner kind, built once per commit by `zig build toolchain` and passed to every job and to the build as `-Dci-checks`; a build without the option compiles them from source (`tool.zig`). One job per run owns the build, so the only compile of the checks in a run is the one a commit has not had yet.

The `facts` adapter asks the installed Zig (0.17.0, 0.17.1 or a 0.18.0-dev build of master) to configure through `zig build --listen=-`. Build-system handshake version 1 and configuration notifications differ from compiler messages. The serialized configuration is read while the child lives, then the supported exit message ends the session without requesting artifact execution. Both compiling and invoked compiler versions are exact gates; this native internal format is not a stable external API.

Facts preserve configured module identities and scoped imports, step dependencies and artifact/test roots, package owners, options, lazy dependencies, generated/source path identities, target flags and native framework requests. They describe the configured artifact graph, not the compiler's analyzed source-level graph. Gantry declarations remain its owner. Lint reads these configured test roots, the root files of test artifacts some run under a step CI runs runs (a test artifact only compiled holds tests that never run, and fails the lint by name), and embedded WriteFile source content; unavailable dynamic producer content fails clearly when required. It never substitutes the old handwritten root reconstruction. CLI configuration options are replayed; unsupported non-CLI inputs fail rather than implying parity.

The adapter validates native serialized storage before calling std's loader. Frames are bounded to 64 messages and 8 MiB each; paths/strings to 32 KiB; protocol accumulation, each child capture stream and the configuration file each to 64 MiB. Validation limits traversal to one million words/references and depth 64, with deduplicated references. No wait on the build is timed: what it writes next may come after a compile of its build script, minutes from cold, so a read ends when the build writes or ends, and a build that hangs is ended by the hosted job's deadline or by the bound of the run that started preflight. Unknown messages, wrong versions, malformed indices/tags/flags, truncation, cancellation, child signal/nonzero exit and reader/writer failures are infrastructure failures. None falls back to guessed facts.

`preflight fetch` reads the job's build as the job configures it, finds each `preflight lint` run the job's step reaches, and fetches for every build that lint configures: each hosted job's options, each declared target and system, the compiled roots. The lint's own functions name those builds, so the two lists cannot differ, and no configure in the middle of the tests asks the network for a package. It is neither a step of the build nor a half of the lint: the graph already says which lint the job reaches. A build that returns for want of a lazy package before `addCi` declares none of preflight's options, and Zig refuses an undeclared option before it fetches anything, so the package's own options go first there. The cross, link and option builds each fetch right before they run.

## Measurement ownership

`Config.bench` configures ReleaseFast programs, injects the published shakedown module and actual commit/physical host CPU/OS provenance, and installs shakedown's comparator. Callbacks describe work and observable results. Shakedown owns warmup, clock resolution, batching, samples, statistics, JSONL and noise comparison. Preflight owns artifact builds and child processes; it implements no timer or statistical algorithm.

`bench-build` only builds. `bench` explicitly measures, and gives each program what follows `--`: `zig build bench -- --smoke` invokes each row once. Local `test` runs each program once with `--smoke`, invoking each row once; ordinary hosted CI disables those executions and compiles benchmarks. `bench-ab` requires a clean candidate and a caller-selected immutable base/program/row, builds the detached base in owned temporary storage, and alternates base/candidate order with fresh working directories. Both revisions must implement the benchmark contract; earlier revisions fail rather than being patched. Provenance is checked against actual commits and Zig. Invalid inputs, signal/nonzero exit, malformed/truncated JSONL, smoke output, capture/output failures and child timeout fail infrastructure. Capture is bounded to 64 MiB per stream and execution to 600 seconds. Comparisons report changes and noise without timing pass/fail thresholds.

## Hardened profile

Every package runs it (aegis's design §7); `Config.hardened` chooses its steps, and a package with nothing to fuzz names `.fuzz_step = null`. Selected test artifacts retain Debug or use ReleaseSafe, with LLVM selected for native instrumentation. Normal builds retain caller-selected modes. Safety remains on; any source loop exception requires its own measured justification. This design does not force startup allocation policy onto callers or police source text with regexes.

`hardened` executes tests. `hardened-fuzz` executes Zig 0.17's bounded native fuzzer on eligible 64-bit non-Windows hosts, through `preflight fuzz-campaign`: Zig exits 0 from a bounded campaign whose fuzzer crashed, so the campaign is judged on the cache it ran on, failing on an input saved to `f/crash` during the run or on coverage that counts no new run. Dedicated test steps must execute tests, and absent fuzz tests fail the campaign. Callers supply seeds through std.testing.fuzz; Zig owns corpus, failing-input reproduction and instrumented coverage. Hosted jobs retain the actual configured local-cache fuzz directory for seven days, including on failure. Reported campaign coverage is not a comprehensive-coverage guarantee.

`hardened-tsan` executes LLVM ThreadSanitizer tests only on native x86_64 or aarch64 Linux or macOS; every selected module must be eligible. Unsupported hosts and sanitizer startup failures fail explicitly. The test runner keeps std.testing.allocator and std SafeAllocator's checks (leaks, double frees, footers, write-after-free) and, in the hardened run, backs it with the package's own shakedown's quarantine instead of the page allocator: a mapping per block with an inaccessible page after it, whose address is not handed out again while the quarantine lasts, one quarantine per test and one per fuzz input, which gives back what the input freed when it ends. A block SafeAllocator takes whole (past three quarters of its bucket size) then faults at the line on a read or write after free, and a bucket once all of it is freed; a lifetime bug fails the same way every run. The runner imports the package's shakedown as `preflight_quarantine`, the one the test module's graph holds when it holds one, so it is the one copy, else the one the package declares; every other run keeps the page allocator. Regression consumers exercise an actual freed-storage write and read and, on Linux, a real intentional race alongside a synchronized control.

## Canonical orchestration and costs

One Zig planner owns every workflow tier and matrix; callers regenerate through `bay generate` (`zig build generate`), and `plan` prints a tier's matrices for the hosted workflow. A macOS target's link runs on a Mac only when the build configured for that target links a framework, which only Apple's SDK holds; `plan`, `generate` and `gate` read that from the build (a fact of the plan, `matrix.Facts`, never a key of the configuration), and Zig links any other macOS program on Linux with the libSystem it ships. CI controls have one declaration owner, including early root lazy-discovery returns. A run's tests record their timings where its environment asks (`PREFLIGHT_TIMINGS`), as every hosted job's does; no build option switches it. Declarative repository facts stay with the caller. The hardened profile adds a native safety-on run to every package's release and nightly tiers, and two runs, ThreadSanitizer's and a fuzz campaign, to the nightly tier alone; ordinary planning adds one option lookup. The hosted runner queries compiler-derived available options before injecting benchmark smoke control, preserving older custom steps that never declare it. That costs one configure-only request per execution. Serialized validation scales with configured storage and references, outside package runtime hot paths. Matched measurements belong in private trials beside their driver; correctness and required safety checks are retained regardless of their cost.

Runner protocol, timeout, test ordering, allocation ownership and shard records remain separate from benchmark measurement. A package's own runtime dependencies take nothing from it; shakedown is lazy test/benchmark support. Configuration and driver fault tests use deterministic child/input/output failures, rather than timing thresholds.

Cross projections retain each compile step's expected-error union and diagnostic limit. Zig's build runner owns matching (`contains`, `exact`, `starts_with`, `stderr_contains`) and failure outcomes. Deliberate failures do not request emitted binaries, since Zig returns after matching rather than producing a file. Positive projections still emit objects; original native artifacts retain their diagnostic and SDK-link contracts. The integration fixture exercises expected failures, wrong diagnostics and unexpected success across Linux, both macOS architectures and both Windows architectures, with a positive object beside each rejection.

## The linked graph and tooling

A package has two graphs. The linked graph is what its artifacts link; tooling edges are what
only its CI uses (the checker, test support it pins), lazy, so a project depending on the
package never fetches them. A tool is a program that reads the package and links none of it,
so it may be built with any revision of anything, the package itself included: a tool checks
itself with the revision of itself it pins, and a library it uses moves without waiting for it.
The pins of the tooling graph may therefore form cycles; the linked graph may not.

`lint` holds every artifact the package's build configures to one revision of each package, the
package under test included, and to no cycle between packages. A package cannot pin its own
commit, so a cycle back to it always shows as a second revision of it; a dependency given the
package's own module (test support built on its types, which bay gives the package under
development) is one copy, and is neither. Programs built from another package's sources are that
package's tools and not counted. The check reads Zig's configuration of the build, by package
hash and module import table, not manifests, so a revision that an injected module or a
dependency's pin brings is seen where it is linked. A family of packages whose tools check each
other stays a DAG to every consumer this way, and its moves are a release train: re-pin in
dependency order, each released on its own green gate (`bay --workspace release`).

A build that watches a directory of a fetched package names it from the working directory
(`cwdRelativePath` of the package's root), never by `package.path`, which fails only where the
package is fetched and not a workspace's.

What preflight adds to an artifact obeys the same rule. The test runner, its shard order and its
watchdog link std alone; benchmarks and fuzzing measure through the package's own shakedown,
declared by the package. Nothing of preflight's pins reaches a package's artifact.

A package pins preflight in `.tools`, whose packages bay builds in a graph of their own, so
the two may hold one package at two versions. The lint keeps them apart too: it reads the tool's
package that a file of the package imports (gantry, from `ci/layers.zig`), and what that one is
built on is external to it, so a package both graphs hold declares its `lint_rules` once.

Zig fetches a lazy package for every build whose configuration asks for it, used or not, so a
package that asks in `build` gives all its consumers the download. The consumer check cannot see
this in the project that calls the package's functions, which needs the packages, nor in the
package's own build, which has fetched them. So it builds a second project that calls none, from a
store without them, and reads the refusal from what Zig says: a lazy package it lacks, by its hash.
It is a run beside the others, one configure and one compile, and only for a package whose manifest
has a lazy dependency.

A `build.zig` function that calls `lazyImport` raises the branch quota before it: std compares every package of the tree at comptime, so the failure depends on the size of the tree and not on the code, and it appears in whichever function calls it. `lint` reads the function bodies and reports the call with no earlier `@setEvalBranchQuota`.

A nested manifest (a fixture's, a conformance build's) pins each package the root also pins
exactly as the root does; the check names the drift. A fixture generated at build time from the
root's dependency cannot drift at all: `addConsumerCheck` writes its project under the cache, and
`addNestedBuild` assembles a build whose sources live in the tree under the cache, its manifest written
from the root's own pins when the build is configured, and runs it there: the tree holds no output.
The lint check stays as the backstop for a manifest kept by hand.

## Releases are verified, not made

A package releases with bay (`bay release`): bay owns versions, pins and the release train, so it
writes the release from the changelog, commits it, and tags and pushes it once a gate passed on
that commit. preflight verifies. Its gate checks, before any job, what a release needs beside the
jobs: the caller as `generate` makes it, the manifest's version as the changelog's newest release,
and the changelog against the API diff since the last `v*` tag, so a removed or changed public
declaration that the changelog does not call breaking is refused, never bumped silently. The lint
checks the last two on every commit. The changelog is read with bay's own reader of it, so the
checker reads what the writer writes. preflight is run through the package's development build,
not linked into bay: the preflight that judges a package is the one its manifest pins.

An install line names a release as `<repository>#v<x.y.z>`, which Zig and bay both resolve to the tag. `?ref=v<x.y.z>` alone has `zig fetch` take the head of the default branch and record it under the tag's name, so a command that says it is refused. The package's own repository is told by the manifest's name alone: another owner's or host's repository of that name is held to the version too, where bay, which reads the remote, leaves it.

## Where a release is proven

A release is proven by the hosted runs of the head it is cut from: `bay release` tags once every
job of the release tier ran green there, in any run, and names each job that did not with the
command that dispatches its tier (`ci/plan.json` names the tiers, and the proof artifact each
leaves). `gate` runs no job: it checks in seconds what a release
needs beside those runs (the caller `generate` makes, the version the CHANGELOG's newest
release, the public API's changes named there). Every push to main and to a `land/` branch and every pull request runs
the ci tier, and `bay ci` runs its checks on the machine at hand. The nightly tier also runs
daily at the package's own minute of the day.

A preflight release needs a release run on the commit it tags, even where the jobs of its ci and
nightly runs there would prove it. That run alone compiles the Makers preflight publishes
(`zig-maker-<commit>-<runner>`, and `-copy-<n>`), so a tag without one leaves a member's job
that has no Maker of its own to compile it, about 90 s on Windows. GitHub keeps them ninety
days, and a Maker serves only the OS version and CPU it was compiled on. Past either, a job
takes the Maker its own repository's cache keeps for that machine, or compiles one. The
toolchain job does the same by a program of std alone (`src/kept_maker.zig`), as it has none of
preflight's before it built them. Nothing
fails.

## Tiers and bounds

A landing never waits on GitHub at the Mac. It
pushes a `land/` branch after the Mac's fast checks, the branch's ci run is read, and main
fast-forwards to it only when it is green. So every push runs the ci tier, a handful of jobs of
at most ten minutes; the release tier runs once per release, on the head it is cut from; and
the heavy legs (emulated architectures, VM kernels, sanitizers, fuzz campaigns) run nightly
on main, and on a release's head when they are dispatched for it. No job of the
release or nightly tier passes twenty minutes, so a run's wall time is a job's.

The matrix is fixed, by no record: each tier is the jobs `matrix.zig` names, each host's suites
in the jobs `shards` gives it, the tests split by a hash of their names. The plan before it
sized jobs from what runs measured (a record on a branch, legs, a margin), and every landing
waited on a run that might move it; a fixed matrix is read once and holds. preflight knows no
account: how many runners there are, and what else asks for them, is the package's to say, by tier
(`at_most` in `ci/workflow.json`), and with no number no plan is refused for its size. A run that
asks for more than its account gives queues until GitHub cancels the jobs it never gave a runner
(seen twice), so a plan past the number is refused by name, at
`generate`, never queued.

Since a landing reads its run after it pushes, a refusal the hosted run makes before it runs
anything has a counterpart on the machine. A job's refusals are the build's, read from its
configured graph: the lint configures the build with each planned job's options and walks the
job's step for the `Fail` steps it reaches, a step it builds again under `--step` included, as
the fuzz job builds the properties (ladar's `ci-fuzz`, refused for properties not written with
shakedown, was red first on its hosted run). A refusal the configuring machine decides is named
apart (`configure.hostRefusal`): the planner runs that job on a host where it holds, and the
lint counts it only for a job on a machine of its own system.

The VM legs are the nightly tier's, on GitHub's Linux runners: riscv64 Linux on its own kernel
under QEMU's system emulation, and x86_64 FreeBSD on its own kernel under KVM. No machine that
gates a release runs a VM, and preflight reads no machine's
configuration to decide it, so a release cannot pass or fail on what a machine happens to have
installed. It is a rule, not a
limit: the riscv64 leg would run on macOS, since QEMU's 9p file sharing, which gives the machine
the host's files at their paths, its user network and its serial ports all work on a macOS
host; only Windows lacks the 9p sharing it needs. FreeBSD's leg runs under KVM, so on an x86_64
Linux host.

## Generated caller

The caller is generated whole from `ci/workflow.json`, what a person decides, and
`ci/preflight.lock.json`, what preflight recorded (the held toolchain, the sizes measured, the
option values), which no person writes: the gate call with every tier's matrices,
the package's declared jobs among them, the triggers and the concurrency groups. A package's own
job is a build step with hosts, tiers, a directory and a setup step, run by the gate's job with
its setup and caches, so its refs, inputs and `needs` cannot go stale and a change waits for it
like any job of the gate. The generator refuses to replace a caller holding a job the
configuration does not declare. A caller lands, tags, releases and writes nothing: its token reads.

With it `generate` writes `ci/plan.json`, the same plan for a reader that is no workflow's
(docs/plan.md). The caller's text is GitHub's to shape and preflight's to change, so nothing
outside reads it. What bay needs of a run is a format of its own with a version, which any CI can
write.

## The runner's streams

Zig's Run step serves the test runner its protocol on the runner's stdin and stdout, and
ends the runner only when both its stdout and stderr reach their end, allowing 60 s of
silence outside a test. Every process a test starts inherits those streams unless the
test says otherwise, so one still running after the last test held the build's end open
and the build killed the runner a minute later, outside any test and past the watchdog;
one that read its stdin took the protocol's bytes, and one that wrote its stdout wrote
into it. Serving the build, the process the build starts (the supervisor) starts the
tests' process with its own stdin and stdout and a pipe as stderr. That process moves
the protocol to descriptors (handles, on Windows) no child inherits, takes the null
device as stdin and its stderr as stdout. The supervisor forwards the pipe to its own
stderr while it waits for the tests' process, so what that process wrote, a crash's
report included, is in the pipe before its ending is seen: once it has ended, the
forwarding stops, its read canceled through `std.Io.Batch`, which still yields a read
that completed as it was canceled, and never between a read and its write; the rest is
read until the pipe ends. A process that still holds the pipe two seconds after the
tests' process ended, writing or not, is named (Linux: the descriptors in `/proc`; macOS: libproc's pipe peers) and
fails a run that would have passed. The tests' ending becomes the supervisor's: its exit
status, Windows' whole, or its signal raised again. The tests' process ends with the
supervisor however that ends (the build kills the process it started when a test
outlasts a `--test-timeout` given by hand): it holds the read end of a pipe whose write
end only the supervisor holds, and a thread of its own ends it when that pipe ends.

The supervisor also takes the watchdog's readings of the tests' process tree, and the
runner starts one wherever it can start a process, run by hand as well as serving the
build. The watchdog asks over two pipes the tests' process holds from its start, closed
on exec there: a byte asks, and sixteen bytes answer, the tree's CPU time and its time
waiting for a processor (Linux's run delay, macOS's runnable time) in nanoseconds, read by the tests' process's id (POSIX) or the job that holds it (Windows). Read in the
tests' process, Linux's reading opened `/proc` and each process's stat there, and a test
that counted its process's descriptors saw them move under it (airlock 0.8.0's leak
tests); read outside, the tests' process holds the same
descriptors through a test, and a child a test starts holds none of the supervisor's.
Another byte asks what the tree is made of, and its text answers, after its length: what
the tree used, what of it processes that have ended used, and each live process with its
number, its own CPU time, its resident memory and its command line, from `/proc`, libproc
or the job's list of its processes. The watchdog asks it when it names a test that runs
on, at its limit or a minute and each time the test has run twice as long, so two such
times say which process worked between them and which waited.
The supervisor takes threads and a spawn, so a single-threaded build or a system that
cannot start a process runs the tests in the one process, with the protocol still moved;
a watchdog there has no reading, and fails to compile, by name.

## Shard and watchdog boundaries

`Shard.init` and `Shard.parse` establish a nonzero count and an index below it.
`assign` rechecks those contracts because Zig permits direct field construction. The modules link std alone: they
are compiled into every package's test binaries, where any package they imported could
be a second copy beside the package's own.

The build helper retains `std.Io.Duration` through `TestTimeout.duration`, validates
the generated options' `u64` nanosecond range and exports that schema once; the runner
reads it back as a `std.Io.Duration`. The disabled
watchdog remains zero; nonpositive custom durations retain their one-nanosecond
floor. Missing reasons and oversized custom durations fail configuration.

The watchdog is a thread that waits for the test's end, a `std.Io.Event`, on the awake
clock, and reads the CPU time of the tests' process tree at each eighth of the limit, once a
second where that is longer. It ends the process where the tree made no progress for the
limit, used five times the limit in CPU time, or ran into the job's deadline, and never for
the time on the wall: a test on a busy machine is slow and not hung. The test thread sets the
event and joins the watchdog before it reclaims the storage the two share, so there is no lock
beside borrowed data. Std's clock-tagged timestamps and timeouts keep clock and scale together.

A run `bounded.zig` bounds is a process group of its own, which the terminal's signals to its
foreground group do not reach, so its bounding process holds it to its own life as the
supervisor holds the tests' process: a second process of the same program, in a group of its
own, reads a pipe whose write end the bounding process alone holds, and kills the run's group
when the pipe ends with no word that the run has. It covers KILL, which no handler sees, and
so a bound whose own process an outer bound killed. On Windows the run's job does it.

Under the build runner's protocol a passing test run and a passing lint write nothing: Zig 0.17
shows any stderr of a passing build step under a "failed command:" line. A failure names its
seed, and lint prints all it held when it fails.

## The FreeBSD test machine

A program built for x86_64 FreeBSD runs on FreeBSD's own kernel under QEMU with KVM, on
an x86_64 Linux host only (vm/freebsd.zig refuses any other by name); it is the nightly tier's,
for what no hosted runner is and a cross-compile cannot show: FreeBSD's kernel TLS and
its sockets. The machine is FreeBSD's own release files, pinned by hash in preflight's
manifest and fetched only by a build that asks for it, as the riscv64 machine's Alpine
files are: the kernel distribution set (`kernel.txz`) and the notoolchain OCI image, whose
one layer is the base system without its compilers: what a program needs (`ld-elf.so.1`,
libc, libthr, `sh`) and what a package's tests start (the base utilities, `iconv` and its
tables). The machine's first process names it `preflight-freebsd` and sets the core-file
limit to zero for everything it runs.

There is no loader. The release's `base.txz`, the one archive holding `loader.efi`,
cannot be a dependency (below), and pkgbase's `.pkg` files are not an archive type Zig
fetches. QEMU starts the kernel at its PVH entry (`-kernel`; FreeBSD's amd64 kernel
carries `XEN_ELFNOTE_PHYS32_ENTRY`) with its environment on the command line:
`vfs.root.mountfrom`, `init_path`, the serial console and its port's hints. A PVH
boot keeps none of the command line's flags, only its variables, so the serial console is
`boot_serial=YES` (`-h` would be dropped and vt, outranking the uart, would take the
console to no display). The
processor's TSC is invariant (`-cpu host,+invtsc`): a PVH boot sets FreeBSD 15.1's early
`DELAY` to Xen's, which reads Xen's shared page, NULL on KVM, so the console's first
`DELAY` faulted and the boot ended in a double fault before printing; with an invariant
TSC whose frequency QEMU reports, `DELAY` counts the TSC instead. Without a loader no module is
preloaded, so the root is a file system GENERIC builds in: an ISO 9660 image with Rock
Ridge (vm/iso9660.zig, cpio.zig's counterpart) that the host writes from the layer's
members as they are (modes, owners, symbolic and hard links), the kernel and its modules
under `/boot/kernel`, and preflight's first process at `/preflight/init`
(vm/freebsd/guest.zig), which loads the modules the run needs from there
(virtio_console, virtio_p9fs, nullfs). The writer is checked against libarchive's
reader on FreeBSD's own layer, member for member, and against FreeBSD's cd9660 by the
machine's every boot.

A run is the riscv64 machine's: the host writes it in a directory shared over 9p (the
program, its arguments and environment, the directories it names, its scratch
directory, its user), and the program's stdin and stdout are a virtio port, its stderr
another, its ending a third. The ISO root cannot be written, so the program's root is the
machine's memory: the first process mounts a tmpfs, nullfs-mounts FreeBSD's system
directories into it read-only (`bin`, `boot`, `etc`, `lib`, `libexec`, `sbin`, `usr`),
and gives it its own devfs, `/tmp` and `/var/tmp`. The run's share and the host's are
mounted outside it, at directories of the ISO image (`/preflight/run`,
`/preflight/host`); the host's directories are made at their host paths in it and bound
there from the host's share (one inside another already bound is there already: nullfs
refuses it, `EDEADLK`), and the scratch directory is a tmpfs of its own, with what the run's
arguments name in it (a temporary input of the build's) bound over that. Only then does
the first process take it as its root, so the program reaches the host's directories
it names and no other, as on the riscv64 machine, which detaches its share. The
loopback interface is up with `127.0.0.1/8` (and `::1`, which bringing it up gives), as
rc makes it on any running system: tests listen on it. FreeBSD's virtio ports are
terminals,
which drop what arrives before they are opened and mangle it until they are set raw, so
the first process opens them raw and writes `started` to the status port, and the host
sends the program's input only after it. `started` ends the one deadline the machine
has of its own (the boot's: 180 s, or 50 s for a test binary Zig's build serves, as that
ends a run silent for 60 s and shows no console); the program after it is bounded as it is on any host,
by the test runner's watchdog. Every way a run ends is named: the program's exit code
or signal (FreeBSD's number, which the host ends by under Linux's number for that
signal, or by 128 plus it for one Linux has not), the first process's error, a panic
on the console, the deadline, or QEMU ending without any of them; for all but the
first, the run's directory is kept, its console among it, and the console's last lines
are written to the build's output. A FreeBSD run on a host other than x86_64 Linux is refused
when the build is configured, naming `ci-vm=freebsd`, and one on a Linux host without
KVM open to its user, or whose CPU shows no invariant TSC (the CPU's own CPUID), when it
runs. vm/freebsd/probe_test.zig is the machine's own proof: tests in preflight's suite, run
on FreeBSD through this path by the nightly tier's FreeBSD job, skipped on every other
system. That job's runner is made ready by `preflight machine freebsd`: QEMU's x86_64
system emulation, the one package installed, and /dev/kvm opened by a udev rule. What the
install downloads is what the runner lacked, so it is cached by the packages the runner had, each
with its version (`preflight machine freebsd --packages`), and a later job on a runner with the same
installs those archives as they are (`dpkg`), reading no index and no server. The image's name and
version do not say them: runners of one version differ. Archives that do not install all the same
are let go: apt first completes what they left half installed, then installs. They are saved once the machine is ready,
before the tests, so a job a slow mirror leaves too few minutes still spares the next one.

A test machine's Zig comes from ziglang.org alone, where the host's comes from mirrors too. It is a
lazy package that only a run naming Zig asks for, known once the build is configured: mirrors would
have every machine job end its first fetch by the clock and carry a list of third parties. The
hosted cache keeps it instead, saved after a red job too, so a slow answer costs one job at each new
pin and that job's rerun finds the package.

Rock Ridge readers disagree on a symbolic link whose SL entries split between two
components (libarchive starts each entry without a `/`; FreeBSD follows the last
component's continue flag), so the writer ends an entry only inside a continued name,
where both agree, and refuses the rare target it cannot split that way.

**A gap in Zig 0.17.0: tar hard links.** Zig's package fetch fails on any archive with a
hard link (ustar type `1`), and `std.tar.Iterator` skips one, reporting it as
unsupported without its target. FreeBSD's `base.txz` has 13,021 of them (`/rescue`,
`/bin/[`), so it cannot be a dependency; the OCI image's outer archive has none, and
the host reads the layer inside it with hold's tar reader, which keeps them.
The repro, two members:

    printf 'x\n' > a && ln a b && bsdtar --format ustar -cf one-hardlink.tar a b
    zig fetch one-hardlink.tar
    # error: unable to unpack tarball
    #     note: file 'b' has unsupported type '1'

When Zig's fetch takes hard links, `base.txz` could replace the OCI image and bring
FreeBSD's loader with it; the ISO root and PVH boot would not need to change.

## Comments

A comment gives what was seen, the words of the error, the times or the sizes, and never the number of a hosted run or job, which tells its reader nothing and is gone after a while.
