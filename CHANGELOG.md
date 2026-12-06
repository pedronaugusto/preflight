# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Breaking

- `ConsumerOptions.packages` is gone (`addConsumerCheck`'s `.packages`): the consumer's build reads what a fetch of the package brings, its manifest's dependencies (`.dependencies`, never a development build's), each with what it depends on, gathered from Zig's package graph. A list by hand drifted from the manifest: cloak's named aegis and ladar and not almanac, which its code imports, so its consumer could not build with fetching off. Migration: drop `.packages` from the call.
- The `deprecations` step and the `preflight deprecations` command are gone: `zig build fix` (`bay fix`) migrates a package to the Zig release that builds it, as glint's Z011 fixes what that release deprecates, read from std's own source and its release set (glint 0.9: an alias's target, a forwarding function's replacement call, `copyForwards` as `@memmove`, `builtin.os` as `builtin.target.os`). A package that ran `zig build deprecations -- --write` runs `zig build fix`.

### Added

- A package pinned to a preflight release by its tag runs the toolchain that release carries and builds none (the held toolchain): `bay generate` records the tag and each runner's package hash in ci/workflow.json (`toolchain`) and the caller (`held-toolchain`), and the toolchain job `zig fetch`es its runner's `toolchain-<runner>.tar.gz` and refuses another hash, naming the asset, the tag and both hashes. preflight's release and nightly runs offer each runner's toolchain to the release as `release-toolchain-<runner>.tar.gz`, which `bay release` attaches. A commit pin records nothing and builds as before; `preflight pin --config` reads the record, and the lint refuses one that does not follow the pin.
  1. Run `bay generate` after pinning a release by its tag: it records the toolchain and regenerates the caller.
- `zig build fix` rewrites each source in a form the Zig release took out of the language (`[_]T{e} ** n`, as `@as([n]T, @splat(e))`) before the configured build and the compiled roots read it, as neither could while it does not parse (`glint.Dropped`); a repetition glint does not rewrite is named for a person, line by line. The `deprecations` codemod did this as a step of its own.

- The lint refuses an option ci/workflow.json hands a tier's job (in `build_args`, a tier's `suite_args`, a target's or a job's `args`) that the build does not declare, naming the job and where the option is given: the job's configure refuses it, on the hosted run and nowhere before (strand's legs passing `-Dschema` after strand dropped it). The lint dropped such an option from its reading of the job without a word.
- `zig build check` compiles each value of each boolean and enum option the package declares that no configuration and no `build_args` give it, once each and never their product, as cargo-hack's `--each-feature` does (`preflight options`): one build of `ci-check` per value on the machine's target by Zig's analysis alone (`-Dci-semantic`), side by side and sharing the cores; a value that does not compile fails `check`, named (`check -Dmode=broken: failed`). Of the planned jobs only one runs it, beside its own work: the ci tier's first configuration's compile, else its Linux suite's first job (`-Dci-options=true`, which leaves the job's compile key as it was). A package's new option adds no job and needs no workflow edit.
  1. Run `bay generate`: the chosen job's arguments gain `-Dci-options=true`.

### Changed

- The lint reports glint's P015 by default: a container whose teardown frees each element on its own, where a pool or an arena frees them at once. glint leaves the rule off until a run names it; preflight names it at report, so it fails no run, and a package gates it in its `glint.rules`.
- The configured-build reader's protocol, loader and module table are gantry's (`gantry.zig`'s `build`: `build.notification`, `build.load`, `build.modules`), pinned at wip/gantry-configured-build-reader 758f7e7: one reader serves preflight and the language server comlink. preflight still starts the build and reads its own facts from the configuration (steps, refusals, test roots); `src/facts/configuration.zig` is gone.
- The lint's compiled roots compile once what would be one object: a test two steps share, and a module the build makes again alike for each step that builds it (warp's `warpModule` for each program and check), compared by root file, target, mode, flags and imports, an options module by its source but for its text values and paths, which name records and choose no code. Each root re-analyzes std and what it reaches, so every duplicate was a cold lint's time twice.
- The lint's compiled roots wait on no program the build makes: a test's options module that names a path (`addOptionPath` and its kin, preflight's tests naming the programs they run) is compiled in the roots with a placeholder for the path, a copy of each module reaching it importing the copy. A root is compiled for its types and never run, and a path chooses no code, so a cold lint no longer builds preflight's own bay and preflight programs (three one-minute ReleaseSafe builds) before it can read a type.
- preflight reads and writes JSON with strand (pinned at land/strand-train 4506032): every parse is bounded in depth, items and memory, converts each number from its digits and refuses a key given twice, and every write refuses a string that is no UTF-8. A configuration is strand's own `strand.json.Value`, its numbers the digits written and its objects' members in their order, which no check changes in place: no outside API preflight calls takes std's. What runs in the build runner (the build helper, the configuration's reads there) and the test runner keep std, each saying why: they are built into every package's build and tests, which fetch strand only for preflight's programs. The generated callers are byte for byte what they were, so no cache key moves.
- A workflow's `uses` are read by strand's YAML parser, not preflight's own scanner: an escaped or quoted key, an alias, an explicit `?` key and a folded scalar are read as YAML decodes them, and then held to a commit as any `uses` is, where the scanner refused them as unreadable. A workflow YAML refuses fails at its line.
- A hosted job's tests run on a `std.testing.allocator` that records no stack trace per allocation: std records seven frames for each, a DWARF unwind on macOS, which was most of probe's proof runs (5 min to 37 s, peak 2 GiB to 16 MiB). Leaks, double frees and a damaged footer are still found, and a test that leaks runs again at once with the traces, so its failure still says where each block was allocated. A local run keeps them.
- A hosted job's test step dispatches each test binary's tests to workers instead of splitting them into parts: the run the build talks to starts one worker per core of the runner (`--preflight-workers=n`), each the binary again as a supervised runner with its own watchdog, hands each worker the next test as it finishes one, and answers Zig's build runner in its order, each test with the output its worker fenced for it. A hash split into parts gave each part the same count of tests, not the same time: warp's Windows Debug job (land/decompress-reset, run 46882778713) ended three parts at 293 to 309 s and ran out of its job's time with the fourth still running at 404 s. Dispatched, the cores stay busy until the last test, bounded by the longest one, with no record of past times. A worker that ends mid-test, a crash or its watchdog, fails that test with what it wrote and is started again for the tests after it; the build runner counts it as a failure, not a crash. The binary is one run and one record to the build again (`--preflight-part` stays the runner's, for a run by hand). Tests that collide when they run at once on one machine are isolation bugs of their package's, as across jobs.
- The ci tier runs on a push to a `land/` branch and on a pull request, not on a push to main: main takes only the fast-forwards of green `land/` heads, and documentation, so each landing ran the same commit twice, and the second run's macOS jobs queued behind the account's 5 (22 of the family's runs in three days had macOS jobs cancelled before a runner took them, 10 of them ci on main). The member migration is `bay generate`, which writes the caller's new trigger.
- The caches are saved by runs on main alone, the scheduled nightly and a dispatched release, and every branch restores main's: GitHub keeps a branch's caches for that branch alone, so what a `land/` run saved no landing after it restored, and it crowded main's out of the repository's 10 GB. The held git, the packages, what Zig builds for itself, the package's compile cache, the external tools and the fuzz corpora each save only where `github.ref` is the default branch.
- The external tools' cache is keyed by the package's `ci/` directory alone, where its setup program names each tool's release (relic's `ci/setup.zig`), not by its build script and manifest too: every landing that touched either installed every tool again in every job.
- A job's compile cache is keyed on what changes its compile, the planner's `compile_key` in each matrix entry: its arguments less those that change only how the build's steps run (`-Dci-release`, which passes `--release` to the source checks' run), its targets (the cross compile's, and those of them it builds whole) and its directory, where it was keyed on every argument. A release run on main saves the key a landing's ci run restores for its source checks, which no run on main saved before (the nightly runs none, and release's carry `-Dci-release`); a cross compile's key names its targets, where every target group shared one. A caller made before this keys on its arguments as before; `bay generate` writes the new matrices.
- Every caller runs the ci tier on main weekly, Monday at 03 UTC at the minute of the hour its nightly takes (`ci.yml`'s second schedule; a scheduled run takes the tier of the cron that started it): the caches' keys carry the week, so the week's first landing found none of the ci tier's own. A warm-up only: a landing's run fits its minutes cold. `bay generate` writes it.

- A package's `extra_checks` run after the lint, as a run of their own (`preflight extra-checks`), and no longer one after another inside it: one build of every check's steps that share their options, which Zig's build runner runs side by side. A check with options of its own (cloak's filtered ReleaseFast `test`) builds alone, as its options would reach every other step. warp's seven ran serially inside a cold lint of 8m9s on its release run, where the ci tier's source checks job leaves the lint 7 minutes. `fix` runs none: it changes sources, and the lint after it reports.
- A passing lint prints each of its stages' phases to stderr (`preflight: phase glint: …`), not only to the job's summary: the stages are held with the lint's report, which prints only on a failure, and the summary is not in the job's log.

- The nightly tier runs every job the release tier runs and the ci tier does not, as the release run would: the source checks at the release bar, the cross job, Linux's ReleaseSafe and ReleaseFast suites, the links, the hardened safety-on run, and the package's own jobs that name release and not ci. A release run met them for the first time on a release's head, where a red one stopped the train. A package whose nightly cannot hold them within its 19 jobs and 3 macOS is refused by name.
  1. Run `bay generate`. A package refused there lowers a host's `shards`, or moves a job of its own out of the nightly tier.

- A job of the package's own may run `within` another job of its tier on its runner, as a step after that job's own step (`ci/workflow.json`'s `jobs`), and takes no runner of its own. preflight's own nightly runs its sample builds so, inside its own suite jobs and the macOS ReleaseFast job, and its own suite in one job per system, whose integration tests the test runner's dispatcher spreads over the runner's cores: 19 jobs, where the release tier's jobs joining the nightly made 27. Its release tier's suite without fixtures, a subset of the nightly's suite, is gone.
- The release and nightly tiers run Linux's ReleaseSafe and ReleaseFast suites and the hardened run as one job, `Linux release legs (…)`, one step each, timed each as a phase: every step runs when one before it fails, and the job fails when any did. Each took about a minute on its own runner, beside the setup each repeated; one job saves two of the 19 in each package's release and nightly. preflight's own Windows suite stays in two parts (its one part ran out of its 20 minutes, nightly 46997002645), as a Linux runner's one part held.

### Fixed

- The run's last job, `runners`, reads the run attempt's jobs from the Actions API itself, each page asked again when GitHub answers 5xx (three tries in all), and no longer in one shell `gh api` call: a single 502 from that call turned relic's all-green gate red (run 47230952269). `preflight runners` takes no `--jobs` file; it reads `GITHUB_REPOSITORY`, `GITHUB_RUN_ID`, `GITHUB_RUN_ATTEMPT`, `GITHUB_API_URL` and the job's `GITHUB_TOKEN`.
- A program's output that something it started still holds when the drain ends is the program's, not a stream too long (`error.StreamTooLong`): conduit, pinned at 57f07d3, says such a stream is held (`stdoutHeld`), and truncated only where bytes past the limit were dropped, where both were one flag; relic's credential test failed git's two lines as too long on riscv64, its credential helper still holding the stream.
- `zig build fix` (`bay fix`) leaves an upstream's unchanged copy as its upstream wrote it: a vendored file whose bytes are the SHA-256 its entry records takes neither glint's fixes nor the rewrite of a form this Zig took out of the language, each named (`preflight: fix: <path>: <upstream>'s file, kept as it wrote it`), and every finding there, whatever the rule, is carried by its upstream's verification, as go vet and cargo leave vendored code to its authors (`preflight: vendored: <path>: <n> findings, carried by <upstream>'s verification`). cloak's fiat-crypto files, which read `@import("builtin").mode`, were rewritten, so the lint after the fix refused them as the package's own code, and restored they failed Z011 with nothing the package could change.
- The changelog check reads both sides of the public surface as this Zig spells them, Z011's fixes made, so a declaration `bay fix` respelt (`builtin.os` as `builtin.target.os`, `builtin.mode` as `builtin.optimize`) is the one the tag had, not a breaking change. What the fixes read is the package's files: `@import("builtin")`'s renames and what the package's own declarations deprecate. shuttle's and reactor's fields typed by `builtin.os.tag` and their constants switching on `builtin.cpu.arch` were read as removed.
- The compiled API roots reach a type function's instance as a type, its members unnamed, where they named every method of each instance a public declaration reached: one some of whose methods refuse its arguments (a `std.HashMapUnmanaged` whose context holds state, whose `init` and `put` cannot infer it; an `aegis.Atomic` of an enum, whose `fetchAdd` refuses it) failed the roots' compile, and the lint stopped at its compiled roots. Zig compiles such a method where a program calls it, and so do the roots. A fixture test holds both shapes.
- A test machine's program has an account: both machines' first processes write the user it runs as (the host's uid and gid) into the machine's user database with the home they make at the host's HOME path and the machine's shell, and a group for its gid (vm/account.zig, one writer for both): /etc/passwd and /etc/group on the riscv64 machine, which musl reads as text, and on the FreeBSD machine /etc/master.passwd, whose databases pwd_mkdb makes, and /etc/group, in a copy of /etc in the machine's memory. The machine's uid had no entry, so a program that looks itself up failed there and nowhere else: ssh-keygen's signing on the riscv64 machine ended "No user exists for uid 1001" (relic's release run 47158037236). A test on each machine holds it: the program's uid has an entry whose home is HOME.
- Every test machine is given the package's held git, built for that machine, as every hosted job is: the FreeBSD machine now carries it too, built with zig cc for x86_64 FreeBSD (libc's own iconv; its programs link libc, libm and libthr alone) and put under its root image's /usr/local, first on its path and named in PREFLIGHT_GIT, as on the riscv64 machine (vm.zig's `heldGit`, one composition for both). The FreeBSD machine had no git at all, so relic's check of its held git ended "this hosted job has no git that runs (git: FileNotFound)" (release run 47158037236). A test holds every machine to it: a held git is built for each machine's system.
- The held git takes no directory of the machine that builds it: git's FreeBSD (and other BSDs') defaults add /usr/local/include and /usr/local/lib, which the work copy's `config.mak` leaves out, and its Makefile adds Homebrew's gettext and libiconv wherever the environment names a Homebrew (`HOMEBREW_PREFIX`, which `brew shellenv` exports), which the build empties. The build's check reads only what each program links, so a header of the host's would have passed unseen. The recipe is 4: a new name in the store and the hosted jobs' cache.
- The lint holds a job's host refusals against the machine it runs on only where the job's runner is that machine's system and CPU, not its system alone: on an aarch64 Linux host the nightly's FreeBSD job, which runs under KVM on ubuntu-latest (x86_64), was read as this machine's, and its refusal failed the lint. GitHub's runner labels name the CPU (`-arm`, and macOS's Intel images).
- The test of a child's CPU time in the tree holds the tree to the child's time as the kernel counted it (its rusage from the wait), not to the CPU limit that ended it: Linux enforces RLIMIT_CPU on whole ticks charged to whichever task holds the CPU when each fires, and reports a reaped child's time as the scheduler measured it, so on a loaded runner the spin was ended with 870 ms run and the test failed a correct reading (nightly 46925684235).
- A ci run dispatched on main runs its whole gate: the path filter, which compares a dispatched ci run's branch with main and skips a documentation-only change, found nothing to compare on main and skipped the gate as documentation alone. It runs on other branches only. bay dispatches a ci run on main after a train's re-pins, and the caller's weekly schedule runs one, which save the keys the ci tier alone restores (its Debug suites' among them, which neither the nightly nor a release with `suite_args` of its own builds).
- A hosted job's hardened fuzz campaign ends 30 s before the job's deadline and passes on what it fuzzed ("ended at the job's deadline after N runs"): it ran to the deadline itself, where the gate's bound kills the job's build, so a campaign whose `--fuzz` count outlasted the job failed as a job out of time (warp's nightly 46968648297, 16m49s into the build). The end takes under a second (the fuzzers end on TERM, then the judging reads their coverage); the gate's bound stays the hard stop for a hang.
- A hosted job that holds a git its store already keeps (restored from its cache), or Git for Windows' release, holds it with no build of the package: `prepare --held-git` ran `zig build ci-held-git` first in every such job, compiling the package's build runner cold only to name the pinned sources a kept git does not need. Only a git still to build runs that build.
- A fetch attempt that makes no progress for 60 s (its process tree uses no CPU time) is ended and tried again, as a failed one is: a fetch stalled on the network sat silent until the job's time ran out (warp's documented snippets, run 46899732754: 588 s in its fetch, where the other jobs' took 15 to 33 s from the same packages). A bounded child takes its own no-progress limit (`Child.limit`).
### Added

- `vm_trees` in `addCi`'s options: trees the package puts under `/usr/local` on the riscv64 machine (`-Dci-vm`), after its held git, each as it is laid out (`bin/<program>`, first on the machine's path), for a program its tests need at a release Alpine's repositories do not carry (relic's git-lfs 3.8.0, which its LFS comparisons are held to, where Alpine's v3.24 has 3.7.1). A tree is the package's to make, from a lazy dependency on the release's build for the machine, so a build that runs nothing on the machine fetches nothing. The FreeBSD machine is not given them. The sample's build puts a program of its own on the machine this way, and a test runs it there.

## [0.20.0] - 2026-12-01

### Breaking

- preflight holds no list of other packages' doors: the family policy's durability door (std's syncs, atomic files and `File.sync`, airlock's) and whole-file read (`Dir.readFileAlloc`, aegis's) are gone from P006. Each is its package's declared rule (aegis's A009 today, airlock's table with its next release), which glint applies to the files whose module graph imports that package.
  1. Drop each `// glint-ignore: P006 -- <reason>` that answered the durability door or the whole-file read: it now suppresses nothing, which fails the run. A site the package's own rule judges takes that rule's id.
- `ci-check-bench` is gone: no tier compiles the benchmarks ReleaseFast as a target's objects. The release tier's Linux ReleaseFast suite compiles them as they are built to run and runs each once (`-Dci-bench-smoke=true`, which `preflight run` passes through for that job alone), and the cross job checks each target in Debug and in ReleaseSmall, its one optimized mode. Per target the ReleaseFast benchmarks had taken 168 to 267 s of cloak's release cross, beside 14 to 151 s for all its other objects (release run 46115907167), so twelve targets could not fit the jobs the release tier has room for.
  1. Nothing to change for a package whose gate is preflight's. A command that ran `zig build ci-check-bench -Dtarget=…` runs `zig build bench-build -Dtarget=…`, which builds the same benchmarks in ReleaseFast, linked.
- The lint refuses a build with no target option, naming `b.standardTargetOptions`: it builds the compiled roots glint takes its types from configured for x86_64 Linux (`-Dtarget=x86_64-linux`), so the package picks its modules for that target itself on any host. `check`'s compiles for each target take `-Doptimize` too, and run where the build declares both options.
  1. In `build.zig`, declare the target with `b.standardTargetOptions(.{})` where the build hard-codes it, and build the modules for the target it gives.

- The release tier has one cross job, and it checks every configured target by Zig's analysis alone, in Debug and in ReleaseSmall (`ci-check -Dci-semantic=true`: `-fno-emit-bin`, nothing emitted), and compiles to objects, in Debug, one target of each CPU no suite of the tier builds (the suites build x86_64 and aarch64; warp's powerpc64 is such a CPU). Analysis catches a Windows-only and a ReleaseSmall-only error alike on Zig 0.17.0, but no instruction: inline assembly and C sources compile only in a build for their CPU. Full LLVM builds of each target, their objects thrown away, took warp's release cross job to 17 minutes and its end, at about 5.6 minutes a target (release run 46777988202). The builds run side by side, as many at once as the runner's cores and its memory hold (3 GiB a compile, warp's heaviest tree; `PREFLIGHT_JOBS` where the plan sets it), each at its share of them as `-j`, each one's output written whole once it ends, where their lines interleaved; a build the system kills (Linux's out-of-memory killer) runs again alone once the others end. `cross_jobs` is gone and refused by name: dealt into more jobs, warp's nine targets broke the release tier's 14 jobs.
- The ci tier's macOS and Windows suites, windows-11-arm's, the riscv64 suite under QEMU and the hardened fuzz campaign run in ReleaseSafe, which keeps every safety check; Linux's suites stay Debug, where the package compiles fastest, and the release tier adds the ReleaseSafe suite on Linux alone, macOS's and Windows' being the ci tier's. warp's macOS Debug suite outran a ci job's ten minutes by runner speed (ci run 46882778713), ReleaseSafe ran in about half Debug's time on macOS and Windows (release run 46777988202), and its riscv64, windows-11-arm and fuzz legs ran out at 16 to 18 minutes in Debug (nightly run 46654453850). The jobs' names say their mode (`test (macos-latest, ReleaseSafe)`); a check required by name moves with it.
  1. Drop `cross_jobs` from `ci/workflow.json`, and run `bay generate`.

- The hosted gate has three tiers of fixed jobs: `ci` on every push to main and to a `land/` branch and on every pull request, each job within 10 minutes; `release`, dispatched on the head a release is cut from: the ci tier's jobs, the ReleaseSafe suite on Linux, the ReleaseFast suite on Linux, the cross job, one link job per system whose SDK a target needs (`SDK link (Windows)`; `SDK link (macOS)` on a Mac where a macOS target links a framework, else `link (macOS)` on Linux), the hardened run and the package's own jobs that name it; and `nightly`, the heavy legs: ReleaseFast on macOS and Windows, the ARM runners' suites, each configured target's suite on its runner, riscv64 under QEMU, FreeBSD under KVM, the hardened ThreadSanitizer run and fuzz campaign, the fuzz job and Zig master. `fuzz` stays a dispatch. Every job of `release` and `nightly` ends within 20 minutes, room for a first run on cold caches. Each tier holds its share of GitHub Free's 20 jobs and 5 macOS, leaving bay room for the landings' ci runs: `ci` at most 8 jobs, 2 on macOS; `release` 14, 3 on macOS; `nightly` 20 with Zig master's, 5 on macOS; a plan past its tier's is refused by name at `generate`. A declared job's `tiers` names ci, release or nightly, and any other name is refused with them. A tag needs green release and nightly runs on its commit (`attest` finds `preflight-release-<sha>` and `preflight-nightly-<sha>`, which the gate's `proof` job uploads for a green run).
- The matrix is fixed: each host's suites run in the jobs `shards` gives it in `ci/workflow.json`, a plain count (`"shards": {"windows": 2}`), and a declared job's `shards` is a fixed count; a sharded job's tests split by a hash of each test's fully qualified name, so a test runs on one shard whatever else its binary holds. The record that sized jobs is gone: `ci/durations.json` and `ci/costs.json`, `Config.durations`, `preflight profile`, the `preflight-durations` branch and the profile job that wrote it, legs, `cross_seconds`, the duration-balanced split and the timing records. A `ci/durations.json` or `ci/costs.json` beside the configuration, `cross_seconds`, and a `shards` floor or cap object (`{"min": 2, "max": 6}`) are each refused by name.
- `ci/workflow.json` loses `test_job_timeout`, `windows_job_timeout`, `source_job_timeout`, `cross_job_timeout`, `riscv64_seconds` and `portable_hosts`; each is refused as a key the file does not hold. `fuzz_minutes` is 10 by default and at most, which leaves a 20-minute nightly job room for its build; a longer campaign is a dispatched fuzz run's. A declared job's `timeout` is at most each named tier's minutes.
- Portable tests are gone: `Config.portable_tests`, `addTestProgram`, `addTestZigLib`, the `ci-build` and `ci-run` steps, the release tier's link and replay jobs and `preflight executable`. Each runner builds the tests it runs. The member migration, in the commit that moves the dev pin onto 0.20.0:
  1. In `build.zig`, drop `.portable_tests = true` from the `addCi` options.
  2. Replace each `preflight.addTestProgram(b, options, "name", program)` with `options.addOptionPath("name", program.getEmittedBin())` (parley's `server` fixture), and each `preflight.addTestZigLib(b, options, "name")` with `options.addOptionPathDirectory("name", .zig_lib)`, a test then reading the library's path from the option itself rather than from a file holding it.
  3. In `ci/workflow.json`, drop the six removed keys (relic: `test_job_timeout`, `windows_job_timeout`, `source_job_timeout`; cloak and gantry: `test_job_timeout`; lookout: `portable_hosts`), and lower a declared job's `timeout` past its tier's minutes, raising its `shards` instead.
  4. Delete `ci/durations.json` and `ci/costs.json`, drop `cross_seconds` from `ci/workflow.json`, and write each `shards` floor or cap object as the number of jobs that host's suites run in (`"linux": {"min": 2, "max": 6}` becomes `"linux": 2`, or what its tier's cap leaves room for).
  5. Drop `-Dci-timings=true` from any job's `args` in `ci/workflow.json` (relic's ThreadSanitizer job) and `.timings_enabled` from the `addCi` options.
  6. `bay generate`, and commit the caller with the rest; a `land/` branch's push then runs the ci tier.
- `-Dci-timings` and `Config.timings_enabled` are gone, with the timing record they asked for. A job whose `args` pass `-Dci-timings` fails where its build refuses the option, as for any option the build does not declare.
- preflight passes glint no fact budget: glint's analysis runs at glint's own (100 000 facts a file in glint 0.8; glint 0.9 has none), where preflight raised it to 4 000 000, and a `fact_budget` in `glint.json` is refused as glint refuses a key its configuration does not hold. glint 0.9 deletes the option, and a preflight that set it would not compile against it.

### Added

- glint's compiled roots: glint 0.9 takes its types from the DWARF of compiled objects alone and counts a ban site no object holds as not reached, never decided. `addLint` declares `preflight-compiled-roots`, which the lint runs for x86_64 Linux: each test the gate runs, compiled again as an object by Zig's self-hosted backend, never linked or run, and an API root for each exported module and each test's root module that names every public declaration of it and of each public container reached through them, at any depth. A generic function stays uncompiled, and a declaration whose value is a bare `@compileError` (aegis's `Choice.format`) unnamed, listed from the sources by the new `preflight poisoned`. The lint prints the not-reached sites by rule.
- `suite_args` in `ci/workflow.json`: flags one tier's standard suite jobs take after `build_args`, keyed by tier (`{"ci": ["-Dref-formats=files"]}`), so a package runs a quick form of its suite in the ci tier and the whole one in release and nightly, release's Debug jobs included. Every suite job took only `build_args`, the same in every tier, and relic could not keep both ref formats out of its ten-minute landings without dropping one from its releases. Only that tier's suite jobs take them; a key that is no tier running the suites is refused, and the flags are checked as `build_args`' are. A suite job given them is a record of its own, its arguments being in its key; with none declared every tier's jobs are as before, byte for byte.
- Zig 0.17.1 is verified beside 0.17.0: preflight's adapters over the configured build and the build-system protocol read it, and a preflight compiled with either reads that Zig alone, refusing the other by name, as before. 0.17.1's `std.Build.Configuration` serializes its path bases differently (four `deployed_*` bases before `libc_runtimes`), which each reads through its own compiling Zig. Packages keep `minimum_zig_version = "0.17.0"`.
- A job of a package's own in `ci/workflow.json` may name `zig`, a verified Zig release other than the hosted jobs' 0.17.0 (`"zig": "0.17.1"`); `generate` refuses any other, the hosted Zig itself and a build of master by name. The job installs that Zig, and takes its runner's toolchain built with it, once a run, in a toolchain job of its own (`<runner>-zig-<version>`, which `zig build toolchain` builds only with that Zig); the tier's count of jobs is unchanged. preflight's own macOS suite parts run on Zig 0.17.1, the rest on 0.17.0, so a nightly run proves each.

### Added

- `Config.lint_rules`: a project's own compiled glint rules, a module whose root declares `pub const rules: []const glint.ProjectRule`, given preflight's glint as its `glint` import. The lint and `fix` run them in the same glint run as glint's rules and those the packages declare, each a finding by default; `ci/preflight.json`'s `rules` names one to set its level, any level, the rule being the project's own, and a name no rule has is refused as before. A rule glint would refuse the whole run for (an id below 1000, a name of glint's form or another rule's, no purpose, version 0) is refused by name. A build that gives them compiles preflight's program with them for its lint, the prebuilt one (`-Dci-checks`) holding none: about 100 s on a Mac at 3 cores, cold.

### Changed

- The README claims the Zig releases the hosted jobs prove, 0.17.0 and 0.17.1, and says a 0.18.0-dev master build is accepted but unsupported (its leg never blocks); it pins preflight at a release tag rather than a bare commit, and has a Stability section: breaking changes in a minor release under `### Breaking` with steps, unknown keys refused by name with no table of old ones, the caller regenerated at a re-pin.
- The `runners` job reads the Actions API's timestamps as exactly RFC 3339 through almanac (`text.strict`, `text.parseTimestamp`), where a hand parser took any day up to 31 in any month (February 31 read as March 3). Pins almanac 0.1.0.
- preflight reads `glint.json` as glint does (`glint.cli.configure`): a key glint's configuration does not hold, a profile glint does not have and a limit out of range are refused with glint's own reason, and preflight keeps no table of keys an earlier release read. A configuration that names an option 0.20.0 removed is refused as any unknown key is, with no hint naming what replaced it.
- The test machines decode gzip with warp and read FreeBSD's image layer with hold, the family's codecs, where preflight held three copies of std's gzip reader and a tar reader of its own (`vm/ustar.zig`, gone): hold reads the layer's pax and GNU long names and its hard links, which std.tar leaves out. preflight depends on warp and hold, pinned as bay pins them.
- preflight runs its child processes with conduit, the family's: every check's program through the input seam, the gate's builds, the configured-build reader's protocol, the fuzz sessions (a contained tree, asked to end at the budget's end and killed after its grace, where a process group and a watch thread of preflight's own did it), the consumer check, the nested build and the test machines' QEMU. A run abandoned ends the tree it started. The test runner, preflight-bound, the benchmark driver and the build helper keep std: each is built into every package, which takes no conduit with it. The hosted toolchain builds Linux's preflight and bay for musl, linked statically, as conduit links libc: one binary still runs on every runner model.
- preflight's programs read their command lines with ensign, which preflight's own command line already did: the consumer check, the nested build, the structure check, preflight-vm, the Zig-argument check and the suite's helpers, each a declared struct with its help, refusing an unknown option by name. The nested build's program takes each path to copy as `--copy <path>`, its build's arguments after `--`. The test runner and preflight-bound read the build's arguments with std, as libtest does: Zig's test-runner protocol, not a command line. `src/library_path.zig`, which nothing compiled since `addTestZigLib` went, is gone.
- The test machines decode gzip with warp and read FreeBSD's image layer with hold, the family's codecs, where preflight held three copies of std's gzip reader and a tar reader of its own (`vm/ustar.zig`, gone): hold reads the layer's pax and GNU long names and its hard links, which std.tar leaves out. preflight depends on warp and hold, pinned as bay pins them and lazy: a build fetches them only when it boots a machine (`-Dci-vm`). A package's `check` no longer compiles the machines' programs (preflight-vm and each machine's first process, three ReleaseSafe compiles of preflight's code in every package's check): preflight's own `check` does, on every host.
- A job keeps the package's own compile cache (`.zig-cache`'s `o`, `h` and `z`): four minutes of strand's macOS Debug job were its own compile on every run (ci 46527913866). Each kind of job, with its arguments, CPU and Zig, keeps its own, renewed weekly and falling back to the newest earlier entry of its kind; Zig's cache is addressed by content, so what a run finds only spares it work. Before its save the job deletes what no run made in 14 days, and saves nothing past 2 GiB (near 1 GiB compressed), named in the job's summary; strand's macOS Debug ci-test makes 576 MiB, 141 MiB compressed.
- The fetched packages are one cache entry for every kind of job on a system, keyed by the manifests, and a re-pin falls back to the newest earlier entry and fetches only what changed: each kind of job and its arguments kept the same 126 MiB of sources apart, 75 entries on Linux alone of preflight's 10 GB. Before the fetch, a store restored from an earlier entry keeps only the packages the dependency tree names (each `.hash` of the package's and preflight's manifests and, transitively, of the named packages' own), since Zig compiles the build script of every package it finds there.
- What Zig builds for itself (the build runner, the compiler's runtime) is each kind of job's own, weekly, falling back to the newest of any kind: under one key for every kind the first job of a week saved what it alone had built, and every other kind lost the race to save its own ("Unable to reserve cache", cloak's ci 46517243697).
- A held git is the least a job runs: `ci/workflow.json`'s `git.version` is git's latest release, and a job runs the runner's own git, the first on its path, where it is that release or newer, named in `PREFLIGHT_GIT`, with nothing configured, fetched or built (`preflight prepare --held-git`, which configured the package and fetched the pinned sources before it looked for a kept build). preflight builds or unpacks the release only where the runner's git is older, or on the riscv64 and FreeBSD machines, which have none. A hosted job finds its git first (`preflight prepare --find-git`, its step output `build`), and restores, builds and saves the held git's store only where it builds.
- An advisory job's other steps take 119 minutes, two more for finding the job's git, and the Zig master leg's bound is 107 minutes, 137 with a held git's build.
- The ci tier has no cross compile: its Debug suites on Linux, macOS and Windows compile the package for each system a landing can break. Every configured target compiles in the release tier alone, which a tag cannot skip, in its one cross job; the nightly keeps its slots for the heavy legs. A ci cross of every target, then of one target per operating system, did not fit the tier's ten minutes cold (strand's ci 46517234047, Windows alone past four minutes; cloak's 46517243697, eight systems), and seven targets asked for jobs the ci and release tiers had no room for. `zig build check` still compiles every configured target on the machine at hand.
- A job saves its package, product and tool caches whatever its outcome: the setup action restores them, and the new `.github/actions/save` saves each after the gate where it did not come back whole under its own key and the job made it. A cold job that ran out of its minutes saved nothing before, so a member's first run under a new pin, cold, could never warm the next. The gate ends a job's tests three minutes before its limit (`after_tests_s`, two before), which leaves the save its two; an advisory job's other steps take 117 minutes.
- preflight's own suite runs in three fixed parts on Linux and on Windows alike in the nightly tier (`-Dsuite-part=k/3`), and whole on the Mac it is developed on in every local run: no hosted run held the runner's integration tests on Linux, where the watchdog's reading moved a test's descriptors (airlock 0.8.0's release run 46459979916), and the nightly tier has room for three parts of one host more, not two, each running the integration tests its part lists in `build.zig` (`suite_parts`), balanced once from a Mac's per-test times, hosted Windows' own (nightly run 46212325903, whose first of two Windows parts ran out at 752 s) and hosted macOS's on cold caches (nightly run 46286474880): 794, 797 and 799 s a macOS part from the setup's start, of a nightly job's 1080 to its watchdog, and Windows' near 480, 640 and 570 s. A unit test holds every integration test in exactly one part. A warm run that one test reads (a package developed with bay, the ThreadSanitizer fixture) runs only in the part that holds the test, and the source checks, the format check and the unit tests in part 1. The nightly tier keeps its 19 jobs: sample/zero's run without configuration leaves Windows, where a consumer's whole path is proven by the package developed with bay's Windows job (fetch, configure, the ci step), the unconfigured path has no Windows-only branch, and Linux's ci and macOS's nightly still run it. The cross compiles and the macOS benchmark's ReleaseFast build in the cross-objects test run on the Mac alone, which they compile the same from; Windows keeps its native legs. The three non-family-policy lint tests are one fixture read by three lints, and the error-log test builds its fixture at most twice: seed 1, then a seed computed from seed 1's recorded order by the runner's own shuffle (`order.shuffle`).
- Pins aegis 0.5.0, glint 348f7d7 (its 0.8 line), gantry 2d693f6, bay 8620042 and ensign c2c13f5, each on aegis 0.5.0. Development on shakedown fc6717c, on aegis 0.5.0, and the sample and its bay with it.
- The integration tests' fixtures are the sample as the suite shapes it once, before the tests (`src/testing/fixture_shape.zig`: without the benchmarks and the FreeBSD machine's tests), and a warm run builds that shape under ThreadSanitizer beside the suite's compile, on the hosts whose TSan the tests run: the TSan consumer test compiled TSan's runtime and its fixture's build from cold inside its own time (149 s of a hosted macOS shard, nightly run 46172530602; 33 s on a Mac, 13.6 s now). Its race-free leg, which compiles the sample's whole suite under TSan, runs on Linux, where the hosted ThreadSanitizer job runs; the racing leg runs on every host TSan runs on.
- The watchdogs judge progress, not wall time: a test's bound (120 s by default) and every bounded run's (300 s, or its own) end a process tree that used no CPU time for that long, every process it started counted (Linux's `/proc`, macOS's `proc_pid_rusage`, FreeBSD's, NetBSD's, OpenBSD's and DragonFly's `kinfo_proc`, Windows' job object). A deadlock, or a wait nothing completes, fails by name as before; a test a loaded machine or a throttle slows still uses CPU time and runs on, where the wall-clock bound ended it. A test that spins uses CPU time without end: a hosted job's deadline ends it, named.
- `-Dci-bay`: a hosted job hands the build the bay the toolchain built beside preflight, as it hands `-Dci-checks`, for a build that would compile one; unset, the build compiles it. The toolchain is one job per runner the tier's jobs run on, Linux always, which the planner lists beside each tier's matrix in the caller as a JSON list (`ci-runners`, `release-runners`, `nightly-runners`, `fuzz-runners`; `zig build toolchain -Dtoolchain-runners=<runner>`, every runner when not given), so a run waits for the slowest build and not their sum; each runner's build is cached and published apart (`toolchain-<commit>-<runner>`), a release or nightly run of a commit takes the runners its ci run built, and each gate job downloads its own runner's alone (`toolchain` in its matrix entry). The pin check and the documentation filter run in a job of their own, `pinned`, after the builds. A caller made before this builds all five, as before; `bay generate` writes the lists.
- preflight's own release run leaves out the integration tests, which build fixture packages: they are a heavy leg, as riscv64 and FreeBSD are, and run in the nightly tier (`-Dfixtures=false` leaves out the tests and their fixtures' warm runs). The release tier proves the release-mode builds and links, the units and the tests that build no fixture; a release still needs its commit's release run green and the last nightly run green (rules/packages.md), so the fixtures still gate every tag.
- `check-consumer` hands its program each package's path, and the program gathers them for the consumer's build as links (a copy only where the system refuses a link, which the check says in one line): the build copied them itself, hashing every file every run, a gigabyte for a package whose closure is preflight's (25 s of a check on the Mac, the consumer tests' most).
- `check-consumer`'s builds take what the build's own Zig cache compiled: the consumers' global cache links its compiled directories (`h`, `o`, `z`, `b`, `tmp`) to the build's, and keeps its packages (`p`) apart, as Zig 0.17's `--system` needs. A cache of their own compiled Zig's `maker` and compiler_rt from cold in each job's first consumer build (54 s of it on a Mac at rest, more on a hosted runner); where the system refuses a link, the consumers' cache keeps directories of its own, as before, and the check says so in one line.
- A hosted job prints its tests' time as they end: preflight's runner writes a line for each test over a second and one for each binary (its tests, its time, and the time of the tests under a second) to a file the job's `preflight run` prints from as the lines land (`PREFLIGHT_PROGRESS`), so a job its deadline ends still shows where its time went; the build's own summary comes only at its end.
- A hosted job's build prints its whole summary (`--summary all`): each compile's and each run's time and peak memory, what a job spends besides its tests.
- `Config.unsharded`: test binaries that run whole, on shard 1/n of a sharded job, and not at all on the others: tests that answer each other or a step of the host's beside the run, which a split left waiting on a side another shard held (the sample's FreeBSD machine tests: a shard without them left the host's side waiting 600 s for a test that never ran, nightly run 46034286893). Their host steps act on shard 1/n alone, or where `PREFLIGHT_SHARD` is unset.
- The nightly tier runs daily at the package's own minute of the day, in place of the weekly release run.
- The lint refuses what a hosted run would refuse of each tier's jobs before they run: the step each job runs of the package's build, configured with the job's options, must be one the build has, give preflight's runner every test it runs, and reach no step the build fails by name, nor may a step of the same build that it builds again (the fuzz job's properties: ladar's `ci-fuzz` was refused for properties not written with shakedown first on its hosted run). A refusal the configuring machine decides (the FreeBSD machine's x86_64 Linux host, the fuzzer's and ThreadSanitizer's hosts) counts only for a job on a machine of the same system.
- Durations and sizes print through their units (`{f}`): a phase's length and memory, the cache's size and cap, glint's read budget, a cross target's compile time, and the watchdog's limit (`exceeded 300ms`).
- A hosted job's test step runs each test binary as one process per core of its runner, side by side, each its hash share of the job's tests (`--preflight-part=i/n`, composed with the job's shard as part `i` of `n` of shard `k` of `s` is shard `k + s·i` of `s·n`). Zig's build runner asks one binary for its tests one at a time, so a run of a binary used one core of the runner's three or four. `shards` stays the count of jobs; the processes are each job's own, the host's CPU count read where the build configures, never recorded; the build runner's `-j` bounds how many run at once, as it does any run. `preflight run` asks for the parts in a hosted job (`-Dci-parts`, its own option, not a package's to set); a local `zig build test` or `ci` runs each binary whole, its one summary line as before. A binary in `Config.unsharded`, one with a test runner of its own (which knows no `--preflight-part`), a run that captures its output or names an output of its own, the machine legs (riscv64 and FreeBSD) and the fuzzing build run whole, in one process. The counts read each part's record (`<stem>-<shard>-<i>of<n>.json`) and add them: `preflight counts --expect name --parts n`, a missing part failed by name. Tests that collide when run at once on one machine are isolation bugs of their package's, fixed there.
- Pins glint 0.9.0 at 4fad448, a commit pin (each local typed by its own declaration where its function declares the name twice; a package's rules bound where it is imported; a package's lint_rules read as declaration data, never a use), gantry 0.5.0, bay 0.3.1, ensign 0.4.1 and almanac 0.1.0.

### Fixed

- The watchdog takes a process that ends while it reads the tests' tree for ended, whatever the error says: a failed open or read of one `/proc/<pid>/stat` whose `/proc/<pid>` is gone, or no longer a directory, is a process that ended, and one still there a reading that failed. procfs answered a process torn down mid-walk with ENOTDIR, which the watchdog took for a tree it could not read and ended the test (conduit's nightly run 46422883802, riscv64: "its processes' CPU time is unread (NotDir)"). The read is libc's or Linux's own, so its test runs against a `/proc` of its own on every POSIX host.
- The test runner's own lines (the watchdog's, its reports and the tests' logs) go to a copy of the process's stderr it takes when it starts, above 2 and closed on exec, not to descriptor 2, which a test may hold: conduit's tests that hand a child this process's own descriptors put files at 1 and 2, and a watchdog's line then went into the test's file, the run showing a bare "exited with code 1" (conduit's fuzz job, run 46422883802).
- The watchdog's reading of the tests' process tree is the supervisor's, outside the tree, and the runner starts a supervisor wherever it can start a process, run by hand or serving the build: read in the tests' process, Linux's reading opened `/proc` and each process's stat there, so a test counting its process's descriptors saw them move under it (airlock 0.8.0's release run 46459979916, "expected 15, found 13"). The tests' process asks over two pipes it holds from its start, closed on exec: its descriptors stay as they are through a test, and a child a test starts holds none of the supervisor's.
- A job building with a verified Zig release other than the hosted one restores the fetched packages a job of its kind saved under any verified release: the packages' cache is keyed by the job's kind, its build arguments and the manifests, not by its Zig, since the sources are addressed by their hashes (a 0.17.1 job fetched again every package it had under 0.17.0, nightly run 46286474880). Zig master keeps its own. The cache of Zig's own products, keyed by the Zig, is saved by a passing job's miss on main: the ci run's for the hosted Zig, the scheduled nightly run's for a release only its jobs build with.
- The watchdog's reading of a test's process tree on Linux takes a process that ends between opening its `/proc/<pid>/stat` and reading it for ended, as it took one gone before the open: the read answers ESRCH, which Zig's reader counted unexpected, and the watchdog failed the test whose processes it could no longer read (bay's nightly run 46188321682, "unexpected errno: 3" under ThreadSanitizer and in a train's plan).
- A package with benchmarks configures on a branch git keeps packed, whose directory packing pruned (`wip/x` after `git pack-refs`, which leaves no `refs/heads/wip/`): the benchmarks' provenance watched that directory, which was not there; it now watches the nearest directory on the way to the branch's loose ref that exists, so a commit that makes the ref configures the build again.
- Only a missing file reads as absent: the build's `exists`, the held git's kept build and the guest's network marker took any `access` error, cancellation among them, as no file; a denied, failed or cancelled access now stops the build, naming the path, or returns its error. The watchdog's scan of a process's descriptors returns a cancellation instead of ending the scan.
- The workflow reader measures a block scalar (`run: |`) from its entry's indentation, as YAML does, not from its key's column: an anchor before the key (`- &name run: |`) put the script's end past the anchor's name, and a `uses:` line inside the script read as a key.
- A declared job marked `advisory` never fails the run, as Zig master's does not, by the same means: each of its steps continues on error and has a budget, a step needing an earlier one runs only where it passed, and the report both jobs share (`.github/actions/advisory-report`) names each outcome in the run's summary and warns on the run when the suite did not pass. Its job-level `continue-on-error` still concluded a called workflow's run "failure", which `bay release` refuses. Its `timeout` is its run step's, at most 245 minutes, and its job has 115 more for its other steps, so a stalled step ends before the job's bound; in the release tier it runs on a macOS runner of its own, where it was a leg of the blocking macOS job, whose result its failure became. The `runners` job no longer names non-blocking jobs that failed: none concludes "failure" now, and the report's warning names it.

## [0.19.0] - 2026-11-25

### Breaking

- A key of `ci/preflight.json`, `ci/workflow.json` or the `glint` object that preflight does not read is refused as unknown, with the nearest key it does read. `generate` writes nothing into `ci/workflow.json`.
- `zig build fix` applies glint's fixes and takes no argument. A rule id that is neither glint's nor a package's fails as "`<id>` is not a rule glint has".
- `generate` writes the repository's `.gitattributes` beside the caller, and the lint and the gate refuse one that is missing or not what it makes, as they refuse a stale caller: every text file LF on every system (`* text=auto eol=lf`), the files named in `ci/preflight.json`'s new `binary` (patterns from the package's directory) held as bytes, and `CHANGELOG.md merge=union`. datapad's first ci run was red on Windows with no such file, its checkout writing the spec texts its tests split line by line with CRLF; six members still had none. A package runs `bay generate` at its re-pin and names its binary files in `binary`.
- One planner sizes every host's test jobs by its record: each host's count is as few jobs as hold half their time limit of the tests its columns in `ci/durations.json` record, the most any mode it runs needs (riscv64's job holds `riscv64_seconds`), for Linux, macOS, Windows, both ARM runners, riscv64, FreeBSD, ThreadSanitizer and the ci tier's Linux Debug alike. `shards.<host>` is a floor, a cap or both a package means, `{"min": n}` and `{"max": n}`; a count there is refused. A column a finished run measured is `complete` (written by `profile`, kept through a cut run), and only the tests it records are weighed: a test it lacks does not run there. A column no finished run measured weighs every test, one it lacks at its Linux Debug time scaled, so a suite whose run never finished is still sized by what it did run. bay's riscv64 job runs its 132 unit tests, and its 75 end-to-end tests, weighed at Linux Debug's minutes scaled, planned it seven jobs. Upgrading: write the floors and caps you mean, and at the re-pin fold the package's last finished release run again with this `profile` (its jobs' `timings-*` artifacts, kept 7 days: `gh run download <run> -p 'timings-*'`, then `profile -- --input <dir>`), which marks its columns `complete`, so the first plan is sized by what each job runs. A package whose last finished run is older runs one first.
- `compile_once` in `ci/workflow.json` is gone: whether the tests compile once and link on each host is the build's one fact, `addCi`'s `.portable_tests`, which the build's own `plan`, `gate` and `generate` steps pass (`--portable-tests`); a gate run in another build's directory (preflight's sample) asks that build for its `ci-build` step. The caller passes `compile-once` no more: the shared workflow's link jobs run exactly when the release tier's compile matrix holds any. The two switches disagreed: with `compile_once` and no portable tests, every native link job ran a `ci-build` the build never defined and failed with "no such step: ci-build" (riverrun, cairn, tide; ztreesitter's scheduled runs). `plan` and `gate` refuse the key as unknown. A package with portable tests and no `compile_once` now compiles once too.
- The fuzz steps fuzz the package's own property tests when it names no step and its hardened run fuzzes its tests: `ci-properties`, the runs of the test binaries the tests run that the package builds and whose modules import shakedown, and no other run. A session of Zig's fuzzer runs every Run step its step reaches again, so fuzzing the whole tests step ran each generator and fixture in every session, and two of hull's table generators wrote one output path (hull 7623e71 named a step of its own for it). A package with no such binary is refused by name; one fuzzing `std.testing.fuzz` tests outside shakedown names its step (`.fuzz_step`).
- `windows_git_latest` in `ci/workflow.json` is refused as unknown: it upgraded Git for Windows to whatever release was newest that day, so two runs of one commit could run two gits. A package that needs a git of its own names it (`git`, below), on every host. An entry of `vm_packages` from a tagged repository (`git@edge=2.56.0-r0`) is refused: edge drops the build it names, and the riscv64 machine stopped being made. `git` in `vm_packages` beside a held git is refused too. Each refusal names the entry; the caller is generated again (`bay generate`), which drops the `windows-git-latest` input.
- The fuzz steps build the package as a fuzzing session's, by name: `fuzz` and `ci-fuzz` give each session's build `-Dci-fuzzing=true` (`shakedown-fuzz --build-arg`), an option `addCi` declares, which builds the tests the fuzz step runs with LLVM. Zig's fuzzer reads a test's coverage from what its instrumentation lists, and the self-hosted x86_64 backend lists nothing: on x86_64 Linux the fuzz job stopped on an empty coverage file and fuzzed nothing (uplink's run 43494285972). Without the option the backend is the package's, as before. Both steps need the package's shakedown at bee3c3e or later (`--build-arg`); an older one stops with its usage.
- A package's configurations are one list, `configurations` in `ci/workflow.json` (`{"name", "options", "modules"}` each), read by the consumer check, which builds a consumer in each, and by the ci tier, which compiles the package's own `check` in each in a job named for it (`check (no-http)`). The build checks each entry against what the package declares; an unknown option, a value of another type or a module it does not export fails `check` and `check-consumer`, naming the entry.
- The hosted test jobs run `ci-test`, the tests alone, where they ran `ci`: the source checks read the same files on every system, so they run once, in the source checks job, not again in each test job. `ci` and the package's test step still run them beside the tests, as a gate here does. `ci-test` is a step `addCi` adds; regenerate the caller (`bay generate`).
- `-Dci-lint=false` leaves out glint's lint and nothing else: formatting, the declared structure (`check-imports`), test imports, namespace layout, package paths and the documented snippets run beside the tests either way (`preflight lint --skip-glint`). It turned all of them off, so a gate run with it while the lint was red by ruling let import errors through (uplink). A build green only because they were off fails now, naming each.
- The hosted tiers are `ci` and `release`. Every push to main and every pull request runs `ci` on that commit: the source checks, the Linux Debug suite with an object compile of every configured target, and the macOS and Windows Debug suites. `release`, the full matrix, runs weekly at the package's own minute of the week (from its manifest's fingerprint, so the account's runners never take every package's matrix at once) and by dispatch, and a tag needs a green `release` run on its commit (`attest`). Gone: the `fast` and `merge` tiers, `merge_group`, the job a push to main ran to look for another run's proof, the nightly and the weekly cache-warming job; the ci run of each push to main saves the caches a branch restores. `attest` and `nightly` in `ci/workflow.json` are refused by name, and a declared job's `tiers` take `ci` and `release` (both by default). Moving to this preflight is `bay generate` (`zig build generate`) after the pin: it takes `attest` and `nightly` out of `ci/workflow.json`, naming each, and makes the caller again.
- The documented snippets are a check of their own, out of the lint: `zig build snippets` (`preflight snippets`), which `ci` and `test` run beside the lint, and a hosted job, "documented snippets", beside "source checks" (named "source checks and documented snippets" before). A lint that failed, or refused its configuration, stopped before the snippets and hid a broken one.
- `gate` runs no job: it checks in seconds what a release needs beside its hosted release run (the caller `generate` makes, the version the CHANGELOG's newest release, the public API's changes named there). `bay ci` (`zig build ci`) runs the ci tier's checks on the machine at hand: the source checks and its tests. `gate --jobs` and `-Dci-job`, added since 0.18.6, went with the gate's jobs.
- `attest` counts only a `release` run's proof (`preflight-release-<sha>`), never that of the run it is asked from; `bay release` asks it before it tags.
- The family's policy is opted into: `"policy": "family"` in `ci/preflight.json`, read by the build and the checks alike; any other value is refused by name. Without it preflight adapts to the project, as a stranger's tool does: the release tier runs the hardened profile only when `ci/workflow.json` says `"hardened": true`, and its run takes std's allocator when the package declares no shakedown; a rule may be set below its default, `off` included, and the lint names each one so set; an installed ReleaseFast or ReleaseSmall artifact is the project's choice; the CHANGELOG is checked in bay's format only for a package developed with bay; benchmarks without shakedown are built, smoke-run and run, with nothing compared and no `bench-ab`. Under the policy each holds as before. A family package adds the key at its pin of this preflight, or it is held to a stranger's defaults (bay's train refuses a family car without it).
- The family's two doors hold under its policy alone: P006's durability door (airlock's) and the whole-file read (aegis's) are not governed in a project without `"policy": "family"`, where they gated in every repository. Under it the durability door also governs std's `Io` publish and sync, `Io.Dir.createFileAtomic`, `Io.File.sync` and an atomic file's `link` and `replace`, which say nothing of what reached the disk; they were read as the designed path.
- The aegis pack runs where the program imports aegis, as glint finds it by aegis's identity (its manifest's name and fingerprint) under whatever name the program imports it, and under the family's policy whatever the program imports; it ran in every repository. Without it the lint says `glint: aegis pack: off, no file imports aegis`, and reads no `glint.unresolved` or `glint.escapes`.
- A caller generated for a package developed without bay says `zig build generate` in its first line, and the refusal of a stale one names that command; `generate` reads both forms. Such a package generates its caller again at its pin of this preflight.
- The API surface check reads what the last tag exported from its own `build.zig` (`b.addModule("name", .{ .root_source_file = b.path("...") })`), so a module moved or no longer exported is compared, where the tag was read at today's roots and a removal there went unseen; a build that names a module through anything but a literal is refused by name. An exhaustive enum's tags and a tagged union's fields are one line each, so one added (or `_` added or taken away), which breaks exhaustive switches, needs a breaking entry where it passed as an addition; a constant's value is compared and needs an entry; a type is compared as what it names, so a private alias that names another type is a change and a respelling is not; a field given a default is no break. A shallow clone, a failed `git describe` and a failed `git show` fail the check, where each passed as a package with no tag or a file not there. An inferred error set is still not compared: only the compiler's analysis of both revisions knows it. The release compared with is the newest `v*` tag in the commit's history, whatever the CHANGELOG's headings say, and the CHANGELOG must name it (`## [X.Y.Z]`); the tags are the repository's top package's, so one below it (a sample) reads none: headings without brackets, with a `v`, or none compared the surface with nothing and passed, and so did a clone fetched without tags while the CHANGELOG named a release. Each removed or changed public declaration is named in code form with its container (`S.y`, `S.run(...)`, or its module before it) in a `### Breaking` or `### Removed` entry since that release, where one entry covered them all, and then a word in prose (`y`) did.
- Every action `zig.yml` and its composite actions use is pinned by commit (actions/checkout 4.4.0, upload-artifact 4.6.2, download-artifact 4.3.0, cache 4.3.0, mlugg/setup-zig 2.2.1: the commits their `v4` and `v2` tags name today), where a tag let the action's owners change what every package's CI ran. The gate refuses a `uses:` under a repository's `.github` that names a tag or a branch, by file and line: a caller pinning `zig.yml` by commit pinned nothing it took in turn. A `uses: ./.preflight/...` names one of preflight's own actions in the checkout `zig.yml` makes there: in preflight's repository, whose caller runs its own commit, the gate follows it at the top; in any other, the run's `preflight-ref` pins it. The gate reads each `uses` from the workflow's YAML structure, block or flow style, quoted or not, an alias resolved through its anchor, a block scalar's text left as text, and refuses what it cannot read for certain (an explicit key, a tab in indentation, a `uses` naming no scalar, a quoted key or `uses` value with an escape or a line break, an alias as a key, a `uses` value continued on the next line): a flow mapping evaded the line-by-line reading.
- glint reads every Zig file the package ships (`build.zig.zon`'s `.paths`), those under `examples`, `ci`, `conformance` and `bench`, and `build.zig`; `glint_paths` adds to them, where it replaced them and could leave shipped code unread. What ships is read whole: a nested `build.zig.zon` inside it ships too, so its directory is linted; beside what ships, a nested package is still left to its own build.
- A repository may only raise a rule in `ci/preflight.json`: `off` or `report` below preflight's default fails by name (`report` on a finding rule did nothing in silence), P006 is a gated default like any other, and `strict_suppressions` is retired: suppressions are strict everywhere. The danger rules' scope is what `build.zig.zon`'s `.paths` ships, the build script included, not the `sources` a repository writes.
- A planned job names the machine its tests run on, `machine` (`none`, `riscv64` or `freebsd`), where it said `qemu`, and `zig.yml` installs a machine's tools by it: a caller generated by an earlier preflight would run its riscv64 job without QEMU. Every package's `.github/workflows/ci.yml` is generated again at its pin of this preflight (`bay dev plan -- --workflow .github/workflows/ci.yml`), and gains the FreeBSD row.
- The release tier holds the aegis pack's bar in the tool: its source checks (`-Dci-release`, `preflight lint --release`) fail on every aegis-pack finding, the flow rules' (A006, A009, A010, A012, A013, A018, A020, A021) included, which the default policy only reports. A landing's lint still reports them; `bay release`, which gates the release tier, refuses them.
- The lint is glint 0.7.5's: the rule batch from the family's survey, which reads the false alarms it found as the checks they are (A007, A008, A009, A010, A012, A014, A015, A020), reads a literal a parser returns as the parse refines it, finds two that went unreported (A008 through an alias, A011 through a constant one), and nests Z034's fix. A struct's fields are read by the values stored in them only while nothing writes its bytes where no store shows it (viewed as bytes, reinterpreted, handed outside the program, a computed `@field`), which went unseen since glint 0.7.1, so a package may see findings it had not.
- The lint is glint 0.8.0's, so a package may see findings it had not: glint's CHANGELOG names what 0.8.0 reads anew.
- gantry takes no build option: `gantry.zig` is always declared, and preflight asks for gantry without `.zig` at each of its four sites. A library's build options make a second instance per argument set, which Zig refuses for one file in two modules.
- The lint calls glint 0.8's one `run(gpa, project, options)`, which replaces `runConfigured`. glint 0.8's Z057 is a default ban on a compound assignment whose right side calls a function handed the place the left side updates (`at.* += (try f(bytes, at)).bytes` adds to the value from before the call), and glint writes the paths of its generated aegis tree with `/` on every host.
- `Bench.imports` is a `?*const Bench.Imports`, a typed hook whose `make(hook, b, target, optimize)` builds the modules the benchmarks import: a package embeds `Bench.Imports` in its own state and gets that state back with `@fieldParentPtr`, where a bare `fn (*std.Build, ResolvedTarget, Optimize)` with no context made a package keep what its modules need in a container-level `var` (conduit's `forked`). A package whose imports need no state gives its function as it was: `.imports = Bench.importsFrom(benchImports)` (`tools.preflight.Bench.importsFrom` under bay), one line.

### Added

- A declared job in `ci/workflow.json` may be advisory (`"advisory": true`): the gate runs it and shows its result without taking it, as it runs the Zig master job. Its matrix entry carries the flag, the gate runs it with `continue-on-error`, its name says `non-blocking`, and the `runners` job names each non-blocking job that failed, in its log and the run's summary, failing nothing. relic's tests against git's unreleased head are such a job: a declared job could only block the run, and Zig master's was the one leg that did not. A value other than true or false is refused naming the job. The caller passes no new input; a package marks the job and generates its caller again (`bay generate`).
- Every child process preflight starts runs under one bound (`bounded.zig`), with its whole process tree: the runs of its steps that are no test, and the builds the gate runs itself (a cross-compile job's targets, the setup and before-tests steps, the extra checks, legs, the held git's build). Past its bound, or at the hosted job's deadline when that comes sooner, the tree is ended and the run fails naming its step or target, its command and the last line it printed, before the host cancels the job and keeps no log (two strand cross-compile jobs hung to GitHub's 40 minutes; blackbox's example ran 45 hours). A package's runs of the tests step (an example, a generator, a benchmark's smoke run) are bounded locally too, at 300 s or the bound `Config.run_bounds` names for the run by its step's name, with its reason; one naming no such run is refused. The rest have the job's deadline. Lint reads the configured graph with `-Dci-bound=false`, as the build wrote it, never with the bound program in it. Test runs keep the runner's watchdog, the fuzz job its budget, and a program the host runs only through an emulator the job's bound alone.
- The run's last job, `runners`, names each job GitHub never gave a runner and fails: a job queued until GitHub cancelled it ("not acquired by Runner of type hosted") ended cancelled with no runner and no step, a result no job read as red, so hull's, cairn's and strand's release runs (43891655054, 43896073872, 43877949215) ended with their macOS tests never run, queued 78 to 111 minutes, and nothing failing by name. It reads the run attempt's jobs with the token's `actions: read` and names each with its minutes queued (`preflight runners --jobs`); a non-blocking job (Zig master's) is reported and fails nothing. Nothing is retried, and the caller asks no `actions: write`.
- A hosted run checks first that the package's manifest pins the preflight its caller runs (`preflight pin --ref`, the toolchain job's step before it builds anything), and stops by name when it does not, naming `bay generate`: a re-pin whose caller was not made again ran the caller's older preflight under the build's newer one, which failed every test job on an option the older binary did not know (`preflight lint: unknown option --skip-glint`, shakedown's run 43546396875 and conduit's 43545971523). A manifest naming preflight by path, as preflight's own sample does, is not compared. It guards every caller generated from this preflight on.
- The held git: a package names one git release in `ci/workflow.json` (`"git": {"version", "sha256", "windows": {"x86_64", "aarch64"}}`, written by `preflight held-git-pin <version>`), and every job that runs its tests runs it, on every host and the riscv64 machine, where each ran its image's git (relic's interop suites compare against git's output, and the image's moved under them). On Windows it is Git for Windows' release, unpacked into the store from its portable build (`PortableGit-<version>-<arch>.7z.exe`, the installer's files) checked against the hash, with no installer run; elsewhere `zig build ci-held-git` builds it from git's release tarball, checked against the hash, with `zig cc` for a target named outright, against zlib 1.4, LibreSSL 4.4.1, nghttp2 1.71.0 and curl 8.23.0 (with HTTP/2) built from releases `build.zig.zon` pins (lazy: fetched only by a build that makes one), and reads what each program it made links, failing on a library outside the pinned sources and the platform's base (the SDK on macOS, glibc on Linux) or on one named twice: on a Mac a native target let Homebrew's OpenSSL headers into curl. A build is kept by release, recipe and target, and hosted jobs cache it under that name; a job holds it in a step of its own (`preflight prepare --held-git`, 30 minutes) before the tools' attempts, first on the path, its program in `PREFLIGHT_GIT`. What it leaves out (Perl's, Python's and Tcl's commands, translations, PCRE, expat) fails by the command's name. The riscv64 machine has its own build at `/usr/local`. A run reads no checksum from the network. A package that names no git keeps the runner's.
- The fuzz job: the release tier (weekly, and the run a tag requires) fuzzes the package's properties on GitHub's runners for `fuzz_minutes` in `ci/workflow.json` (15 unless it says, at most 330, 0 for none), in a job named "fuzz" of its own (`ci-fuzz`, that many minutes and 20 more). Zig's `--fuzz` counts runs, never time, so `preflight fuzz-budget` spends the minutes in shakedown-fuzz sessions one after another, each paced to what is left; the first finding fails the job with each finding's file printed (the test, the error, the tape found and the shrunk one to add to the property's `.regressions`), in the log and the job's summary, and so does an input that crashed the fuzzer, kept at `f/crash`. The corpora are cached from run to run, and the findings and corpora kept as the run's artifact (`fuzz-findings-*`, 30 days). A dispatch of the caller with tier `fuzz` runs that job alone, for its own `fuzz-minutes` when given, so a session fuzzes a package on GitHub and not on the machine at hand. A package has the job where its build has the step, which it has when it declares shakedown (`plan` reads it from the build, as `sdk_targets`); a fuzz dispatch of one with none fails saying so. There is no nightly. `bay generate` adds the tier and its matrix to a caller.
- `PREFLIGHT_JOBS=N` holds the build `check` starts for each target, and a hosted cross-compile job's, to N jobs (`-jN`). Each ran on every core whatever the outer build's `-j`, which Zig reads after the build script and so no step sees: relic's check peaked at 35 GiB, 5.4 GiB at one job.
- `addTestZigLib(b, options, name)`: Zig's library for tests that read it (a checker of sources reading std). `name` in `options` is the path, from the package root, of a file holding the library's absolute path, which a program given the library writes before the tests compile; a replaying runner writes it again for its own Zig before they run. Zig's test runner takes no argument a test reads, and a path from `addOptionPath` is the building runner's, which portable tests refuse, so a test had no way to its Zig's library.
- A portable test may name the Zig executable (`addFileArg(.zig_exe)`): the replaying runner names its own Zig there, as it names its own library, so a test that compiles with Zig replays.
- A portable test may name a path in its package, in a dependency fetched into it, or in Zig's library: the manifest names it from the run's directory, or from the library, which the replaying runner's own Zig resolves. Any path argument was refused; any other path still is, since only the building runner has it.
- The release tier runs the Debug suite of each configured target a hosted runner executes as it is but whose ABI is not the runner's own: `x86_64-windows-msvc` on `windows-latest`, `aarch64-windows-msvc` on `windows-11-arm`, a `-musl` Linux target on its architecture's Ubuntu runner (`test (x86_64-windows-msvc on windows-latest, Debug)`, in that runner's `shards`). A target was only compiled and linked, so a package shipping on msvc had no suite run on it. The job builds where it runs, outside the compile-once split, and its durations share the runner's column. A package with such a target generates its caller again; one without has the same caller as before.
- `riscv64_seconds` in `ci/workflow.json`: the seconds of tests one riscv64 job holds, half of `test_job_timeout` by default. `profile --partial` folds the records of a run that did not finish, every test they do not record keeping its earlier durations, and a red merge or release run's profile job uploads that fold as `records-<tier>-<sha>`, which proves nothing; only a green run's is `preflight-<tier>-<sha>`.
- `-Dci-vm` runs what a build makes for x86_64 FreeBSD on FreeBSD's own kernel under KVM, as it runs riscv64 Linux on its kernel: FreeBSD 15.1's kernel set and runtime image, pinned by hash and fetched only by a build that runs on the machine, with preflight's own first process. The program runs as the build's user with the host's directories it names at their paths, its scratch directory and `/tmp` in the machine's memory, loopback up (`127.0.0.1`, `::1`), its standard streams as pipes, and ends as it ended there, by its exit code or its signal. A host other than x86_64 Linux is refused by name (`ci-vm=freebsd`), and one without KVM open to its user when the run starts. A run that ends otherwise is named (a panic, a boot that has not started the program in 180 seconds, QEMU ending) and keeps its directory and console.
- The release tier runs every package's Debug suite on x86_64 FreeBSD's kernel (`test (x86_64-freebsd on its kernel under KVM, Debug)`; the runner installs `qemu-system-x86` and opens KVM; `shards.freebsd` splits it), and keeps a failed job's machine runs as its artifact. It is a VM leg, the nightly's: a gate at hand names it and runs it nowhere, as it does riscv64's.

### Changed

- A cross job runs as many compiles at once as its runner's memory holds: each compile phase records its job tree's peak memory and the most any one process of it held, beside its seconds and the `-j` it ran at (`ci/costs.json`'s `peaks`, from Linux's and Windows' runs), and the plan gives each cross job as many of its largest single compiles at once as fit three quarters of the runner's 16 GB, at most its CPUs, the fewest any of its targets allows; a target with no recorded peak runs one compile at a time until its run records one. relic's x86_64-windows-gnu held 15 GiB at the runner's default -j4, 8.6 GB of it in one compile, and its hosted cross jobs died: it runs one at a time.
- Pins ensign 0.4.0, aegis 0.4.0 and bay 0.3.0 (on aegis 0.4.0, ensign 0.4.0 and the releases of airlock, hold and warp), and develops with shakedown on aegis 0.4.0 (1f3fdcc): the graph Zig fetches through preflight holds one hash of each package at a version, where glint 0.7.5, ensign 0.3.1, airlock 0.6.0 and warp 0.4.5 each came under two (Zig master refuses that graph: "contradictory hash"). The held git's zlib is v1.4's commit as GitHub archives it (99623ef), where it was the release asset.
- `addCi` fails the tests and the lint by name for each option the package's build passes one of its dependencies that the dependency does not declare ("the build passes the dependency gantry the option `zig`, which gantry does not declare (Zig only logs it, and builds on): drop it"). Zig 0.17 logs such an option (`invalid option`, with a stack trace) only on a configuration it does not take from its cache, and builds on, so an option a dependency removed was passed unseen: preflight's own `.zig` to gantry after gantry 0.4.0, the same class as strand's legs passing `-Dschema`. A dependency of a dependency is that package's to check. Under bay the whole package build has run when `addCi` looks; a package that calls `addCi` in its own build is checked for the dependencies it made before the call.
- The lint refuses a caller that is not what `generate` makes for the package's pins and `ci/workflow.json`, by name ("run `bay generate` and commit it"), as the gate does: a stale caller fails the local gate and the ci tier before a push, where only a release's gate refused it. strand's caller ran two legs passing `-Dschema` for 2 days after its build dropped the option, because `ci/workflow.json` was right and the caller was never generated again; only the hosted run found it. A caller generated for another directory (`--working-directory`, preflight's sample) is checked by the lint of the directory it was generated from, and outside a git work tree nothing is checked. The lint takes `--portable-tests`, which the build's lint steps pass as the gate's does.
- The release tier asks for one macOS runner per run: its macOS jobs (each mode and shard, ReleaseSmall, the package's own jobs on macOS) are legs of one job, run in sequence by `preflight run` (`PREFLIGHT_LEGS`), each with its own fetch, build, limit and timing records, every leg run whatever another's outcome and each failure named. GitHub drops a job it cannot give a runner ("not acquired by Runner of type hosted"), and a release run that asked for four to seven macOS runners at once lost them, cancelled with no step (almanac 44324896023, strand 44137916154). macOS builds its tests where they run, outside the portable link and replay split; a leg that would take the job past 360 minutes starts another. The ci tier is unchanged.
- A push to main that changes only `docs/**` and top-level Markdown starts no run (`paths-ignore` in the caller `generate` makes); a pull request, a dispatch and the release tier run as before. Every caller is made again at its re-pin (`bay generate`).
- preflight adopts glint 0.8: its 160 findings are fixed, and it holds no suppression. The reads come through one input seam per layer (`src/build/input.zig`, `src/runner/input.zig`, `src/structure/input.zig`, `src/vm/freebsd/input.zig` beside the checks' and the test machine's), and the dropped errors are handled. The test runner, its modules, the build module and the build script are seams for the aegis-type rules (A007, A011, A015): they are std alone by design, since every package compiles them. The checks' `Context.dir` names its directory as one its caller keeps (`?aegis.own.Unowned(std.Io.Dir)`). A malformed target in `ci/workflow.json` now fails the lint instead of being skipped.
- The consumer check builds the package as a fetch gives it: only what `build.zig.zon`'s `.paths` lists, copied under the consumer's project, with the manifest's path dependencies made relative to there. It read the package by path, where `.paths` does not apply, so a build file the manifest left out passed the check and failed for every consumer. A manifest that ships its whole directory (`""`) is read where it is.
- Pins glint 0.8.0 and gantry 0.4.0.
- The sample names the held git (git 2.56.0, with Git for Windows' two portable builds by digest), which the hosted run builds or unpacks on every runner.
- `check` compiles, running nothing, all `ci-check` does on the machine at hand: the tests, the programs they run (an example among them), the installed artifacts, the public modules and the benchmarks in Debug, beside the ci tier's cross compiles. A benchmark that no longer compiled failed only `test`'s smoke run, which `check` never reached (uplink).
- The riscv64 suite under QEMU is sized by its record, as cross targets are by theirs: as few jobs as hold `riscv64_seconds` of its tests each, by `ci/durations.json` (which the planner now reads beside `ci/costs.json`), where it was one job unless `shards.riscv64` said otherwise, and a 20-minute job ran out of time with most of a suite unstarted (xenoglyph and strand among them on the 2026-10-30 nightly); `shards.riscv64` still fixes the count. A test with no record in its column, there or on any shard, weighs its Linux Debug record times the ratio of the two columns over the tests both recorded, and only failing that the mean of the column's own: a suite measured on Linux is weighed under emulation before its first full run there. The planner and the runner weigh through one function, `order.estimate`.
- Internal, no consumer's: the checks' `alignNested`, which nothing has called since `land` left preflight, is gone, and so is the escape on the runner's pipe `file`, which glint 0.7.5 reads as handing over no owner (a literal naming the handle it is given).
- Internal, no consumer's: glint 0.8's findings on preflight's own code. The test runner's watchdog waits on std's `Io.Event`, its buffers read by std calls start zeroed, the fuzz header is taken whole from its reader, and the configuration decoder asserts at compile time that each field's flags come before it.

### Fixed

- A portable test given a file of a fetched dependency names it where every replaying runner fetches it, `zig-pkg/<its hash>/<path>`, wherever this build found the package: in a workspace, where bay hands Zig a member's own tree for that hash outside the package, the configuration panicked ("portable tests must not name a path the building runner has alone"), so glint's soundness run, which reads aegis's root, stopped every build of its development. A path dependency, whose hash is its path, is still judged by where it lies.
- The Zig master job never fails the run: every step that can fail continues, a step that needs an earlier one runs only where it passed, and the report names each outcome (setup, tools, suite) in the job's summary and as a warning. Its job-level `continue-on-error` still concluded a called workflow's run "failure", and a release needs its run's "success": a Zig master that breaks the build (as `bitpack` does on 0.17's sources) refused every release.
- `preflight-vm` compiles: the program's ending was declared twice, once for each machine, and one was passed where the other was taken, so a `-Dci-vm` job failed to build it. The ending is declared once, in `vm/ending.zig`, with the status line's parse. `check`, preflight's own and every package's, compiles `preflight-vm` for x86_64 Linux and both machines' first processes, which only a `-Dci-vm` job on the hosted x86_64 Linux runner built: a gate on any host now fails where that job would.
- The FreeBSD probe's QEMU install (`freebsd-boot.yml`) has the shared workflow's bound, apt's deadlines and three retries under 15 minutes, where 5 ended an install still downloading from a slow mirror.
- `check-consumer` names a pin whose `zig fetch` fails, with how the fetch ended and what it printed, where it failed with a bare `error.FetchFailed` (glint's gate, glint 66915ae0, named neither the pin nor the cause).
- The consumer check takes a package whose manifest names no name (a tarball with no `build.zig.zon`: a grammar, a C library's release) for itself alone: Zig hashes every such package `N-V-<digest>`, and the check read the `N` as their one name, so ztreesitter, which pins its 309 grammars that way, was refused as holding package `N` at 309 revisions.
- The fuzz report reads the fuzz targets of a test root the source checks do not walk (an integration suite under `tests/`, against the module a consumer gets), where it read only `sources`: under the family's policy ztreesitter's `parseSlice` failed as reached by no target, though `tests/tests.zig` fuzzes it. A parser declared there is no parser of the package's.
- `gate` and the lint change nothing in the package: a retired key in `ci/workflow.json` (`attest`, `nightly`, `compile_once`) is refused by name ("run `bay generate`, which takes it out"), where the gate rewrote the file to drop it. Only `generate` writes.
- The pinned-actions check follows each `./` use to its `action.yml` wherever it lives, and that action's own `./` uses in turn, checking every `uses:` line it reaches; it read only `.github`, so a local action under another directory used an unpinned action unseen. A `./` use that names no action is refused. Each file is named by its path from the repository's top with `/` on every system, as the workflows write it.
- `ci/preflight.json` and `ci/workflow.json` refuse a key they do not hold, by name, with the file it belongs in or the nearest key of their own ("`hardened` is not a key of this file: `hardened` belongs in ci/workflow.json"). ci/preflight.json took any key and ignored the ones nothing read, so a misplaced or misspelt setting did nothing, silently; ci/workflow.json refused one naming only the key, and under the gate and the lint not even that.
- A container image is pinned only by a digest that ends the value: `@sha256:` and exactly 64 lowercase hex digits. Any `@sha256:` anywhere passed.
- A guest machine keeps `HOME`, which it makes at that path, and the user directories under it (`XDG_*`); other paths under it (a runner's temp and tool cache live in its home) still pass only where the machine binds them.
- A guest machine (`-Dci-vm`: riscv64 Linux, x86_64 FreeBSD) inherits no host path: its Zig's global cache is its own (`ZIG_GLOBAL_CACHE_DIR=/tmp/zig-global-cache`, on its tmpfs), and a forwarded variable naming host paths (an absolute path, or a `:`-separated list of them) passes only when each lies in a directory the machine binds or makes at that path; any other is left out, and the run names each one it leaves out on one line (`preflight-vm: left out of the machine's environment, ...`), never its value. Every variable but `PATH`, `TMPDIR` and `ZIG_PROGRESS` went through, so the guest's own Zig was handed setup-zig's cache under the runner's temp, which the machine cannot open, and every soundness compile in the riscv64 and FreeBSD guests failed with `unable to open global cache directory ... AccessDenied` for a directory under the runner's temp (glint 7161abbd's run 44580336459).
- No hosted step's time limit counts a cold build. The first "Set up test tools" attempt has a build's 30 minutes on a tools-cache miss, where the setup step builds the tools cold, and 5 on a hit (the setup action's new output `tools-hit`); the second passed warm where the first ran out. The Zig master leg's setup has 30 minutes, since it compiles preflight's checks with Zig master, and the leg's bound moves with its steps (105 minutes, 135 with a held git's build). A guest leg's QEMU install gives apt deadlines and three retries of its own under a 15-minute step, where 5 minutes ended clearance's install as apt finished it (run 44479604996).
- Under `-Dci-vm`, a run's argument that is the build's Zig (`.zig_exe`, `b.graph.zig_exe`) or a path in its library (`.zig_lib`) is the machine's own Zig, ziglang.org's 0.17.0 build for riscv64 Linux or x86_64 FreeBSD (`zig_riscv64_linux`, `zig_x86_64_freebsd`, lazy), as a portable replay names the replaying runner's. The machine was handed the host's x86_64 Linux Zig, and a program that compiles with the Zig it is given ended InvalidExe on both machines (glint-0.8's soundness suite). A build whose Zig is another version than the machines' is refused by name. preflight's own tests run a program given the Zig on each machine.
- The sample's FreeBSD handshake counts the machine's boot and tests alone: the host's side (`sample-machine change`) starts once the tests and the machine's image are built, where it started with the build, and a cold one (741 s on preflight's run 44308680866) used up its ten minutes before the machine booted.
- `test`, `ci-test` and `ci` refuse arguments after `--`, naming them (`preflight test-arguments`): Zig filters tests as it compiles them, so `bay dev test -- --test-filter X` ran the whole suite with the filter unread. Name tests with `-Dtest-filter=NAME`. The steps that pass `--` on (`fix`, `gate`, `plan` and the rest) keep their arguments.
- The FreeBSD machine's scratch holds: a tmpfs mounted on a nullfs directory over 9p did not, and the program's writes under `.zig-cache/tmp` reached 9p (reactor's FIFO, shakedown's shared mapping, run 43867718536). The mount fell away: p9fs knows a vnode by its qid's path and version, and QEMU makes a directory's version of its mtime and size, so once the host's build made or removed an entry in `.zig-cache/tmp` the machine's next lookup of it was a new vnode, past the tmpfs. A host directory with a scratch beneath it is now the machine's own, the build user's, holding a bind of each of the host's entries (a file through nullfs's mount of a file), so the scratch is mounted on the machine's own directory, as `/tmp` is. What the program makes in such a directory (the test runner's counts and timing records in the build's cache among it) is carried to the host's directory when the program ends; what cannot be (a FIFO, a link out of the directory, a name or a size the share refuses) fails the run naming it (`carrying <path> to the host's <directory>: <error>`), where the runner's count of the tests was refused. The machine also checks each scratch directory as the program will reach it, after it takes the program's root: it must be a mount of its own (another device than the directory above it) and name itself by its own path, or the run stops saying which (`scratch <path> is on the device of <above>`, `scratch <path> names itself <other>`), where a scratch that did not take ran the tests on the host's 9p share in silence (reactor's FIFO opened over 9p, run 43867718536).
- The held git keeps git's own assert()s: zig cc defines NDEBUG at -O2, so git was built with them compiled out, where distributions and Homebrew keep them, and relic's merge-ort tests, which pin where git's assert stops a merge, failed against it (relic's run 44118395187, ubuntu Debug 1/2). git is built with `-UNDEBUG` (its libraries keep their flags); the recipe is 3, so stores and the hosted cache build it again.
- The held git's downloads are read to the length their response states: Zig 0.17's content-length reader takes a connection that ends mid-body for the body's end, so a cut download came back short and was refused as a pin it is not (`PortableGit-2.56.0-arm64.7z.exe has sha256 edd9bd32…`, 3 of 14 Windows shards of relic's run 44118395187, the others of the same jobs green on the same pin). A short body is a failed transfer, retried as one (three attempts), naming the bytes received of those stated; only a whole body whose hash differs refuses the pin, naming its length.
- The held git's curl speaks HTTP/2: it is built with nghttp2 1.71.0, a pinned source like the others, where it was built without, so git's `http.version=HTTP/2` fell back to HTTP/1.1 and relic's HTTP/2 fetch test failed against the held git (run 43807094616).
- Portable tests built on Windows that read Zig's library (`addTestZigLib`) replay with it: the build keeps the library file's install path with `\` there, which the manifest's check compared with `preflight/zig-lib` and missed, so the manifest left out `zig_lib_place` and the replaying runner never wrote the file (preflight's own suite on Windows, run 43881395258).
- preflight's own suite compiles on Windows again: the machine's host named SIGKILL and SIGSTOP through `std.posix.SIG`, which Windows lacks; it reads Linux's numbers, which the program's signal is, on any host.
- The test runner names a process holding the tests' output on macOS by its arguments read into a buffer of `kern.argmax`, as `ps` reads them: a fixed 1 KiB one names nothing when the arguments and environment outgrow it, and a hosted macOS run named no holder (run 43794141206).
- The hardened fuzz campaign ends at the hosted job's deadline (`PREFLIGHT_DEADLINE`, its limit less the report), whatever its runs cost: `--fuzz` counts runs, never time, and warp's, chronicle's and strand's campaigns were cancelled at their 20 minutes with nothing said (43783174223, 43783866546). The build's whole process group is ended there, and the campaign passes on what the fuzzer ran with no crash saved, or fails by name when the deadline came before it ran an input.
- The held git's hosted proof (run 43773076157) failed on every host. The pinned sources' copies now get one time for every file before they are built: a package's files carry the time they were unpacked, in no order, so make took LibreSSL's generated `Makefile.in` and `configure` for stale and ran automake and autoconf, which runners lack (exit 127 on every Linux and macOS job). Git for Windows is unpacked into the store from its portable build, apart from the runner's own Git: an install over that Git cannot replace the programs of the bash running the step (every Windows job's installer exited 1, run 43773076157), and an install beside it is refused as a downgrade of the runner's newer release ("InitializeSetup returned False", run 43794141206). No installer runs. It is first on the path with `PREFLIGHT_GIT`, and a kept one is used as it is. zlib 1.4 comes from zlib's own release asset, with the same SHA-256 and the same pin: zlib.net answered riscv64's fetch with an HTML page.
- A test's scratch on preflight's machines is the machine's memory, never the host's 9p share, which drops what a test of files relies on (shakedown's shared-mapping write a read did not see, reactor's FIFO). The program's `TMPDIR` is `/tmp`, and the tmp of the cache the build names to the tests (`--cache-dir`) is tmpfs, beside `.zig-cache/tmp`.
- The FreeBSD machine mounts fdescfs at the program's `/dev/fd`, as FreeBSD's fstab does. With devfs alone it listed descriptors 0 to 2, and conduit's close_all test reads the others from it.
- A program killed by SIGKILL ends its run by SIGKILL: `preflight-bound` and the test runner raise it with no action set, and `preflight-vm` raises the machine's on a Linux host. std's sigaction asserts it is not asked to set KILL's action, so the run panicked (warp's release tier 43761910797). A program the machine's kernel stopped (SIGSTOP), which ends no process, ends `preflight-vm` with 128 + the signal, named on standard error.
- The held git's build copies its pinned sources by their absolute paths: a build names them inside the package (`./zig-pkg/<hash>`) and the copy ran in the build's work directory, so every hosted job's `Hold the package's git` failed at its first copy (run 43743567048).
- The release tier's ReleaseSmall compiles and its link jobs take `cross_job_timeout`, as the cross compiles do: they kept a fixed 20 minutes no option raised, so strand's release run (43741335353) was red only on its two ReleaseSmall compiles, at 20m44s and 20m19s.
- One budget rule for every job: a job that runs slower than a native runner takes its kind's budget times a slowdown preflight sets once (ThreadSanitizer 3, the FreeBSD machine under KVM 2, the riscv64 machine under QEMU 4; at most 360), where those jobs took the plain `test_job_timeout` and ran out of time (spectra's TSan, xenoglyph's riscv64). A cross job holds at most `cross_job_timeout` less 300 s of setup; a target, or a `cross_jobs` count, that cannot fit is refused by name (relic's 975 s target, run 43737703239).
- A cross target no run has measured (none in `ci/costs.json`) has a job of its own, `Cross compile <target>, unmeasured`, of GitHub's 360 minutes, and `cross_jobs` counts it: it was packed at a guess of 90 s, so a package with no records passed the bound whatever its targets cost, and strand's windows-gnu target shared a job of the default 20 minutes (run 43777274923). A package keeps its targets packed by committing the `costs.json` its release run's proof carries; preflight's sample does (`sample/ci/costs.json`, from run 43773076157).
- The fuzz job reports no earlier run's crash as this run's: it clears `cache/f/crash` with the earlier findings before its first session. The job restores `cache/f` from the Actions cache, so a crash input kept by an older run could be named as the input a failed session crashed on.
- The held git's sources are pinned at the hashes their releases fetch to: zlib 1.4 (its tarball matches zlib.net's published SHA-256), LibreSSL 4.4.1 (its release's `SHA256` file) and curl 8.23.0 (its signature, Daniel Stenberg's key). The pins written with the held git were hashes of a local cache entry that `zig fetch` of a downloaded tarball had stored, which unpacks to other hashes, so a build that fetched the releases themselves refused them (relic's `bay generate`).
- The test machines take no `PREFLIGHT_GIT` from the host's job, whose path names a host program: the riscv64 machine's is the held git overlaid at `/usr/local/bin/git`, when the package names one; the FreeBSD machine has none.
- The README said the held git's sources were fetched only by a build that makes one: every build of a package that names a held git fetches them as it configures, whatever step it runs.
- A run whose gate went red is folded, as the README says (`profile --partial`, `records-<tier>-<sha>`): the profile job ran only on a green gate, and the gate holds the test jobs, so a test that failed or ran out of time left no records to size the next plan (relic's run 43621719158). The proof (`preflight-<tier>-<sha>`) still needs the gate's success with the rest.
- The fuzz job names a shakedown older than the options it gives it, before any session: a shakedown-fuzz without `--build-arg` (before bee3c3e) printed its usage and stopped, which read as "session 1 failed with no finding written and no input kept" (ladar's run 43630558654); `ci-fuzz` asks the fuzzer's usage first and fails naming the option and the shakedown to pin.
- The fuzz job keeps to its minutes: a session still running when they are spent is ended there, its whole process group (the session, its build, the build's fuzzers), and the job passes on what it fuzzed, the corpus written as it grew; a finding written before the end still fails it, printed with its shrunk tape. The first session asks for 1,000 runs, and each after it the runs its predecessor's measured rate fits in what is left: a run's cost is no constant across a package's properties, so the pace is no guarantee and the deadline is. Its first session asked for 100,000 runs, which uplink's properties took past the job's 35 minutes, cancelled with nothing reported.
- The public surface reads a facade through: an import of a module of the package's own (`const core = @import("relic_core"); pub const archive = core.archive;`, or `@import("relic_core").archive`) leads where the configured build binds the name in a module that compiles the file, so the declaration is listed with its shape. It stopped at the module's name, so a package whose root re-exports an internal module listed each such declaration as an alias of a name, and every one of its members as removed since the last release (relic: 9,002 lines since v0.29.1, where 1,601 are real). The bindings are the ones glint's lint reads (`assembly.ModuleMap`, factored out of the assembly, one reading for both); a revision's files are read with the build's bindings of now; another package's module stays a line. `surface` and `gate` configure the build for them; a revision's tree is listed once and each file read once.
- `gate` lost its lines when its standard output was a file: each line was written at the file's start, over the one before.
- The lint reads a package's `build.zig` in the module Zig compiles it in: each dependency it imports by name (`@import("preflight")`) is that dependency's build script, as Zig's build runner binds it, and the scripts those import in turn; the build passes them (`preflight lint --build-scripts FILE`). Its calls into a dependency's build were left undecided. glint is told which compilations compile each file (the build runner's, the program's, or both), so a dependency's build script a build script imports by aegis's name is never aegis's module, and no file that imports aegis is left undecided by it. An import of a `.zon` file (`@import("build.zig.zon")`) is a file, never a module the build lacks.
- The test step runs the suite beside the lint, not after it: a red lint skipped every unit test, so a gate on a package whose lint fails reported without its tests having run. Both run now, and the step reports and fails on each.
- The lint gives glint each file's package by the nearest `build.zig.zon` above it, by name and fingerprint: the checked package's own, a dependency's in its own tree, none for std's. Only the selected files had one, by name alone, so glint could not know aegis imported as a dependency by its identity.
- The README's wiring without bay, and `sample/zero`, guard `lazyImport` with `b.pkg_hash.len == 0`: built as a dependency, a package wired so asked for its lazy preflight, and its consumers fetched it.
- The lint reads an options module the build generates whole as it configures (`b.addOptions`, no option naming a path) as its module's file, its text from the configuration: an import of it, `release` in most of the family, named a module glint was told nothing of, so every site reading it was undecided.
- A red run's timing records reach the next plan: the profile job ran only when every job passed, so a riscv64 job that ran out of time never left the record its shards are sized by (relic had 1 of 2010 tests recorded there).
- The watchdog says a test did not start when the job's time had run out before its turn, where it said the test was running when the time ran out, "0 ms into it".
- A C library of several sources and no Zig root (a grammar's parser and scanner) keeps its first source as its own object's on a COFF target, its other sources each an object beside it: moving all of them out left its object nothing to compile ("the linker needs one or more objects to link", ztreesitter's grammars on x86_64-windows-gnu).
- The VM host's input forwarding ends at once on a cancel; it read a cancel as the end of the input and sent the program an end-of-input frame first.
- A package developed with bay balances its shards by its own `ci/durations.json`, read from its repository; it was looked for in the development build's root, which holds none. The development build's configuration no longer depends on that root, so it configures with the cache outside the package (a hosted job's `ZIG_LOCAL_CACHE_DIR`), where Zig 0.17 failed it with `configuration failed: FileSystemFailure`.
- Only a missing file reads as absent: the build's `exists`, the held git's kept build and the guest's network marker took any `access` error, cancellation among them, as no file; a denied, failed or cancelled access now stops the build, naming the path, or returns its error. The watchdog's scan of a process's descriptors returns a cancellation instead of ending the scan.
- The workflow reader measures a block scalar (`run: |`) from its entry's indentation, as YAML does, not from its key's column: an anchor before the key (`- &name run: |`) put the script's end past the anchor's name, and a `uses:` line inside the script read as a key.
- A test's pending cancel is no longer lost to a stack capture on macOS. The shared runner gives each test build std.debug's `Io` (`std_options_debug_io`) with every operation under the calling task's cancel protection blocked, as std's `debug.lockStderr` runs its own. std's macOS unwinder (`SelfInfo/MachO.findModule`) takes a cancelable lock, and a `Threaded` task's cancel state is its thread's, so a contended lock took the pending cancel of a test allocating through `std.testing.allocator`, the unwinder dropped it, and the test's next waits could no longer be canceled: reactor's Deadlines watcher hung relic's lfs tests so. An integration test runs a cancel through a contended capture under preflight's runner and under std's, where the cancel is still lost; once std takes that lock uncancelably the second leg fails, and the wrapper goes.
- The configured build's reader (every lint and gate reads the build through it) waits on no clock: each wait ends when the build writes or ends. It waited 120 s for each protocol frame after the first, but Zig 0.17's build sends its handshake before it compiles the configurer, the build script with it, so the 120 s timed that compile, and a lint on a loaded machine ended in `error: Timeout`. `zig version` is no longer bounded at 30 s either. A build that hangs ends at the job's deadline or a run's bound, which end its tree and name it.
- A declared job marked `advisory` never fails the run, as Zig master's does not, by the same means: each of its steps continues on error and has a budget, a step needing an earlier one runs only where it passed, and the report both jobs share (`.github/actions/advisory-report`) names each outcome in the run's summary and warns on the run when the suite did not pass. Its job-level `continue-on-error` still concluded a called workflow's run "failure", which `bay release` refuses. Its `timeout` is its run step's, at most 240 minutes, and its job has 120 more for its other steps, so a stalled step ends before the job's bound; in the release tier it runs on a macOS runner of its own, where it was a leg of the blocking macOS job, whose result its failure became. The `runners` job no longer names non-blocking jobs that failed: none concludes "failure" now, and the report's warning names it.

## [0.18.6] - 2026-10-31

### Fixed

- A C library of several sources and no Zig root (a grammar's parser and scanner) keeps its first source as its own object's on a COFF target, its other sources each an object beside it: moving all of them out left its object nothing to compile ("the linker needs one or more objects to link", ztreesitter's grammars on x86_64-windows-gnu, and zrecast's C++ libraries, which no module links and the tests step builds).
- The lint writes its lists (`.zig-cache/preflight-lint/findings.txt`, `incomplete.txt`, `escapes.txt`) on every run, whole and empty when the run has none, where each was written only when the run printed less than all of it (or held an escape) and otherwise kept the list an earlier run wrote: a clean run after a failing one still listed 126 findings. A list that cannot be written is reported.

## [0.18.5] - 2026-10-28

### Added

- `check` compiles the package for every target the fast tier names, as its cross-compile jobs do (`ci-check` per target, without linking or running), so a test behind another system's branch fails on the machine at hand: `bay check` built the tests for that machine alone, and a Linux-only test body of reactor 0.8.6 was first compiled in the hosted run. A build that takes `-Dtarget` gets them: one that defines `check` before `addCi` keeps its own, with the targets added, and one without gets preflight's. A planned job (`PREFLIGHT_PLANNED`, which `run` and `gate` set) leaves them to the plan's cross-compile jobs.

### Changed

- Pins glint 0.7.4 and gantry 0.3.4.

### Fixed

- `ci-check` and `ci-check-bench` compile a module's C, assembly and resource sources for a COFF target, each to an object of its own with the module's flags, include paths and macros. Each artifact compiled to one object, and on COFF Zig cannot merge a module's source objects into it ("coff does not support linking multiple objects into one"): a package with preprocessed `.S` files beside its Zig root failed every object on x86_64-windows-gnu (cloak's s2n-bignum routines).

## [0.18.4] - 2026-10-27

### Changed

- The default policy gates Z034 (glint 0.7.3): two operators Zig 0.18 refuses to order without parentheses. glint's fix parenthesizes each as Zig 0.17 reads it.
- A `vendored` file is left out of the house style and dead code: the Zig style rules, P003, Z016, D001 and Z013, which only an edit of its text clears and which claim nothing of what it does. Only P003 was, so a generated file's unused helpers were reported against a package that may not edit it (cloak's fiat-crypto files, D001 4 times). The rules on what it does and whether it builds, and the danger rules, still hold it.
- Pins glint 0.7.3 and gantry 0.3.3.

### Fixed

- Two expressions Zig 0.18 refuses as ambiguous operator precedence are parenthesized as Zig 0.17 reads them: `cross_seconds`'s check (`(number(budget) orelse 0) > 0`) and the runner's environment block length.

## [0.18.3] - 2026-10-27

### Changed

- preflight's own suite runs on Windows in the release tier, in two shards, so its Windows reds are seen before a release; on Linux it has 30 minutes.
- Pins glint 0.7.2 and gantry 0.3.2.

### Fixed

- Files are named with `/` on Windows too. Zig keeps a module's paths with `\` there (`std.Build.Graph.dupePath`), and lint took them as they came: a Windows package's compiled-never-run artifact was named `src\compiled.zig` beside its `src/compiled.zig` read from disk, so the two never met, the empty-run-root failure named `src\empty.zig`, a file of another package reached through the checked one was named with both separators, and `facts` printed `src\\sample.zig`. Every path the configured build hands over is named once, at the facts adapter, as lint names files.
- The gate prints the tests counted per root wherever the build keeps its cache. It read the counts from the package's own `.zig-cache`, while the count is written into the build's cache, which `--cache-dir` or `ZIG_LOCAL_CACHE_DIR` can put anywhere: a hosted job names the workspace's, so a package in a subdirectory (preflight's sample jobs) printed no counts. The gate names the file in `PREFLIGHT_COUNTS`, and the count writes there.
- A test's environment holds none of preflight's controls (the variables named `PREFLIGHT_` and something). A build a test starts inherited the run's shard and ran its share of its own tests alone, passing with the rest unrun, and the hosted job's deadline and key with it. preflight's runner reads its controls before the first test and gives the tests an environment without them (on Windows, where the environment is the process's own, they leave it).
- On Windows, a configured build that fails mid-protocol (a refused write, a frame too long, a timeout) is reported, where preflight waited for it forever: the build is ended before its output's readers are, since Windows waits for every pending read of a pipe the build still holds and a build waiting for its next message never ends one (the build protocol fault test, which ran into the 300 s watchdog on windows-latest).
- Checkouts keep LF line endings again (`* text=auto eol=lf`): 0.16.0 replaced the line in `.gitattributes` with the CHANGELOG's merge rule, so a Windows checkout of the sample projects had CRLF and failed `zig fmt --check`.

## [0.18.2] - 2026-10-27

### Changed

- Pins aegis 0.2.1, the 0.2 line: `SecretBytes` holds no allocator.
- glint reads a package's ranges at the pointer widths of the targets `ci/workflow.json` names and of the machine the tests run on (glint's `pointer_widths`): a `u32` count times a small constant widened to `usize` is A010's finding only where a target has a 32-bit `usize` (cloak's `wasm32-freestanding`), never for a package whose targets are all 64-bit (relic). A package that names no targets is read at both widths, as before.
- The hardened jobs are sized as the test jobs are: `hardened`, `hardened-fuzz` and `hardened-tsan` take `test_job_timeout`, where they had a fixed 20 minutes; `hardened` splits into the Linux jobs' shards and `hardened-tsan` into `shards.tsan`'s (else the Linux count), each running its share as the test jobs do; the fuzz campaign stays one job. relic's suite ran past 20 minutes under ThreadSanitizer in one job.
- Pins glint 0.7.1, gantry 0.3.1, bay 0.2.2 and ensign 0.3.1.

### Fixed

- The riscv64 job installs `qemu-system-riscv` where the runner's Ubuntu has it (26.04, the hosted `ubuntu-latest` since October 2026, ships `qemu-system-riscv64` in a package of its own), else `qemu-system-misc`, and fails the install step when no `qemu-system-riscv64` is on the PATH. It failed later, at `preflight-vm: starting qemu-system-riscv64: FileNotFound`.
- `src/main.zig` parenthesizes `mode | ((mode & 0o444) >> 2)`, which Zig master refuses as ambiguous precedence.
- The VM's cpio reader refuses an archive cut short after a member whose data ends unaligned, where the next read underflowed past the end and stopped the program, and checks a name's length against what is left before adding it to a position.
- A hosted job's deadline (`PREFLIGHT_STARTED` plus `PREFLIGHT_JOB_TIMEOUT` minutes) is computed checked: values past `i64`'s seconds are `InvalidJobTimeout` or `InvalidJobStart`, not an overflow.
- preflight's own lint under glint 0.7.1 reports nothing: configuration counts convert checked (`fact_budget`, `function_limits`, a ceiling's `sites`), and each remaining site says why it is safe where it is.
- The lint's release-mode check reads what the default build installs: an artifact an install step copies out. It read every compile below the install step, so a test the default build compiles in ReleaseFast (shuttle runs its suite again optimized, where its switch's bugs were found) failed the lint as if it shipped.

## [0.18.1] - 2026-10-25

### Fixed

- `gate` runs the jobs that say the same on any machine here, whatever this machine's system: the source checks and documented snippets, and the compiles of named targets. It ran them only where the hosted gate's runner system was, Linux, so a release gated on one Mac ran no source checks: bay 0.1.21 went out green with its lint red. A caller that gates on several machines sets `PREFLIGHT_PORTABLE=elsewhere` for all but the one that runs them, and they run once; any other value is refused. ReleaseSmall's compile and the SDK links stay their runner's system's, and a declared job runs as declared.
- The list of every finding (`.zig-cache/preflight-lint/findings.txt`) named a vendored file's carried danger sites like failing ones, though they never counted against the gate; each now ends `(vendored: carried by <upstream>'s verification)`. (cloak-c read its fiat files' 79 carried A019 sites as failures.)

## [0.18.0] - 2026-10-25

### Breaking

- The default policy weighs glint's aegis pack in every repository (aegis's design §7). A001-A005 and the danger rules A007, A008, A011, A014-A017 and A019 are findings. The rules that read the input or peer fact (A006, A009, A010, A012, A013, A018, A020) and A021 (lock order) are reported until a fresh sample of each shows its noise near zero. A danger site uses aegis's type or carries `// aegis: <reason>: <why>`.
- The hardened profile is every package's: `Config.hardened` defaults to it (null only in a configuration that runs no native tests), and the planner schedules the hardened jobs in the release tier whatever `ci/workflow.json` says (`"hardened"` may only be `true`). A package with nothing to fuzz writes `.fuzz_step = null`.
- An installed artifact the build makes ReleaseFast or ReleaseSmall, when the caller chose no mode, fails the lint unless `Config.release_fast` names it with its measurement.
- The default policy holds every package's production code to aegis's whole-file read (P006, beside the durability door): std 0.17's `Dir.readFileAlloc` and `readFileAllocOptions` lose a cancel that lands on the file's length, so `aegis.own.readFile` (or `readFileSentinel`) reads a file whole, with a limit the caller gives.
- P001, P002 and P004 leave the default policy with glint 0.7.0, folded into A010 (a conversion of input; the safe build every package ships checks the program's own), A019 and A013. A repository naming one in `glint.rules` is told where its sites went. `glint.casts` and `glint.cast_scope` are retired.
- A `vendored` entry names the upstream file it keeps: `{"upstream": ..., "verification": ..., "sha256": ...}`, the SHA-256 of the upstream's copy, where it was one string. While the file is that copy, its verification is the reason every danger site in it carries, as an escape's is for its line, and the run counts them by file; an undecided site in it still is one. A changed file fails the run: it is the package's own code, and its sites need their own reasons. It stays exempt from the house style.

### Added

- preflight depends on aegis, and reads every file whole through `aegis.own.readFile`: its checks and the programs it builds (consumer, nested, structure, the test machine's guest and host) take aegis as a module, and its build helpers reach the read through aegis's `build.zig`, which a build runner compiles only as far as it is used.
- `glint.peer_writers`: the functions a package owns whose result writes to a peer, A018's sinks; a lint reads its own and its dependencies'.
- A `fix` step (`preflight lint --fix`): glint's deterministic fixes written into the package's sources, then the lint's report of the run before them.
- `glint.unresolved`: a finding rule's ceiling of undecided sites, none by default. Above it the run fails, and below it the run asks for the ceiling to come down.
- The run prints every aegis escape with the rules it covers, a count by rule and reason, and all of them in `.zig-cache/preflight-lint/escapes.txt`. A line of findings, escapes and undecided sites by rule follows the glint summary. Where a rule finds more than the 25 printed, every finding is in `.zig-cache/preflight-lint/findings.txt`.
- A malformed suppression or escape is an incomplete site at its comment.
- `vm_packages` takes a package from Alpine's edge, with its build stated exactly (`git@edge=2.56.0-r0`), for a package newer than the release the machine is: edge joins the release's repositories under its tag, signed by the same keys, when an entry names it. An edge entry without `=` and a version, or another tag, is refused by name; when edge has moved on from the build named, apk fails making the machine, naming the package. relic holds its tests to git 2.56.0, which Alpine 3.24 does not have (2.54.0).

### Changed

- `bench-ab` reads its arguments through ensign, as preflight's own command line does: `zig build bench-ab -- --help` lists them, and a mistake is named with the flag it concerns. A flag given twice takes its last value; it was refused.
- A ThreadSanitizer build records and reads its test durations in a column of its own (`linux-debug-tsan`, `preflight_order.key`), where it shared the column of the same mode without it and could not record without overwriting that column's times. A declared TSan job balances its shards by its own times once it records them (`-Dci-timings=true` in its `args`).

### Fixed

- The consumer check of a package whose own build holds preflight (without bay) gives the consumer preflight and what preflight depends on, which a consumer of that package fetches: aegis, now that preflight depends on it. A package reached by path is read where it is, never copied among the consumer's packages.
- `preflight profile` named nothing when a job's timing record was not JSON: it failed with a bare `error: SyntaxError` (chronicle's and morse's nightlies of 2026-10-24, on preflight 0.5, which merged every job's records into one directory and so could interleave two). It now names the file and line, `profile: <dir>/<file>.ndjson:3: not a JSON record (SyntaxError)`, and a record without its seconds the same way; a durations or costs file that is not JSON is named too.
- A test that crashes no longer erases the timing records of the tests run before it. Zig starts the test process again after a crash, and each new process truncated the shard's record, so a run with crashes or watchdog kills kept only the tests after the last one: relic's windows-11-arm and riscv64 jobs recorded 1 test of 2000. The record is now cleared once per run, when the build asks for the tests (`preflight_timings.Recorder.begin`, which a custom runner calls where its run begins), and a restarted process appends to it.
- A configuration that is there and cannot be read (`ci/preflight.json`, `ci/workflow.json`) is the error, where any failure to reach it read as no file and every option at its default; and a value of the wrong type is `InvalidConfiguration` (`"compile_step": 3` ran `check`), only an absent or `null` one taking the default.
- The glint check and the API surface give glint the run's `Io` (glint 0.6.0's `Options.io`), so a canceled run ends with `Canceled` at the next file glint builds or lints, where it ran the whole project out; a cancel there was reported as the run not finishing, a failure.

## [0.17.3] - 2026-10-25

### Fixed

- Lint takes a test root in a directory the repository keeps beside what it ships (`ci`, `examples`, `conformance`, `bench`, as glint already lints them) and follows its imports there, without that directory joining `sources`. A package whose only Zig is its repository checks, a C library's, failed with "configure test_roots" unless it shipped `ci/`. Only the shipped files' tests must still be reached.
- Every instance of the checked package in a development build is the package. A build that makes the package once per configuration (`b.dependency(name, args)` with other arguments) gave lint whichever instance came first, and when that was one only built, no test counted and lint failed with `MissingConfiguredTestRoot`.
- The local gate leaves `hardened-fuzz` to another machine on a host where Zig's fuzzer does not run, Windows or a 32-bit one, and names why, as it does `hardened-tsan`. It ran the job there, where `hardened-fuzz` fails by design, so every local release of a package with `.hardened` on Windows went red.
- The suite compiles on Windows: two tests named a child killed by `SIGKILL`, which Windows' signal set in Zig 0.17 lacks, so `zig build test` failed to compile there before any test ran. They name `SIGTERM`, which every system has; what they check is unchanged.

## [0.17.2] - 2026-10-24

### Fixed

- The test runner compiles for OpenBSD: it copied its protocol streams with `F_DUPFD_CLOEXEC`, which Zig 0.17's OpenBSD table lacks, so a package whose cross compile builds its tests for x86_64-openbsd failed there (cloak's, in the family's re-pin train). It carries OpenBSD's value, 10, where std has none.

## [0.17.1] - 2026-10-24

### Changed

- Pins glint 0.5.2, gantry 0.2.11, bay 0.1.19 and ensign 0.2.4.
## [0.17.0] - 2026-10-24

### Breaking

- `generate` makes the caller, in place of `plan -- --workflow <path>`: it finds the package's caller under `.github/workflows` and writes it again where it is, or writes `.github/workflows/ci.yml` at the repository's top when there is none, and leaves a current one as it is (`bay generate`, `zig build generate` without bay; `--self`, `--config`, `--working-directory`, `--manifest` and `--drop` as `plan` took them). The caller's first line records it as `<config>: bay generate`, with what it was given beyond the defaults, so generating it again needs no flags; a caller `plan` generated is still found, and the gate refuses it until it is generated again. `plan` keeps the tier matrices (`--tier`, `--output`). A train (`bay --workspace release`, bay 0.1.18) runs `generate` after moving a member's pins, so the caller follows the preflight the member pins.

## [0.16.0] - 2026-10-22

### Breaking

- Releasing is bay's (`bay release`, bay 0.1.16): preflight verifies and neither versions, tags nor pushes. `release`, `land`, `ready`, `publish` and `version` are gone, with their steps, the caller's `land` job and dispatch input, `.github/actions/land`, and `zig.yml`'s `package-directory` input and `version` output. `ci/workflow.json`'s `land`, `release` and `programs_step` are refused as unknown keys: drop them, and generate the caller again (`plan -- --workflow`), which drops its `land` job.
- The gate checks, before any job, what a release needs beside the jobs: the caller as `plan` generates it (as before), the manifest's version as the CHANGELOG's newest release, and the CHANGELOG against the API diff since the last `v*` tag: a change to the public surface needs an entry in `[Unreleased]` or in a release made since, a removed or changed public declaration a breaking one (`### Breaking` or `### Removed`). The lint checks the last two on every commit. CHANGELOG.md is read with bay's `changelog` module, so an entry under no group is refused with its line.

### Changed

- The gate runs the planned jobs in the directory the package's caller runs its gate in when given no `--working-directory`, so preflight's own gate needs none.
- Pins bay 0.1.16, whose `changelog` module the checks read CHANGELOG.md with.

## [0.15.2] - 2026-10-22

### Fixed

- The riscv64 job installs QEMU's system emulation without its recommended packages (`--no-install-recommends`): the GUI, SPICE, OpenGL and network-boot extras made the download 87 MB, which a slow mirror took past the step's five minutes (relic's nightly, 4 min 47 s at 303 kB/s). The OpenSBI firmware `-bios default` boots comes with `qemu-system-data`, a dependency.

## [0.15.1] - 2026-10-22

### Fixed

- A test's bound scales under ThreadSanitizer however the tests are built with it: a package's own option that sets a test module's `sanitize_thread` too, where only `-Dci-tsan` did, so such a run held its heavy tests to the unscaled bound (`hardened.sanitizesThreads`).
- ThreadSanitizer runs on macOS too, x86_64 and aarch64, where Zig 0.17 ships its runtime: `-Dci-tsan`, `hardened-tsan` and the local runner's choice of jobs, where only Linux was taken (`hardened.sanitized`).

## [0.15.0] - 2026-10-22

### Breaking

- The lint fails a test artifact compiled and never run: a root file whose test artifacts no run under a step CI runs (`ci`, the fuzz and hardened steps, the release tier's own jobs, `extra_checks`) runs, named with its artifacts. Such a root no longer counts as one, so a file only it reaches has unreachable tests too. strand's json and jsonl tests were compiled under `check` and stopped running, 29 of them, while the lint took their roots as reaching them. `lint` takes `--test-step`, which `addCi` passes.
- The tests step counts the tests per root after its runs, and fails a run whose binary holds no test, unfiltered: its tests are in modules it imports, which Zig never runs, or it has none. preflight's runner writes the count when the build asks a binary which tests it holds (`preflight-counts/` in the build's cache, under its `--cache-dir`); a run with no record fails by name. `ci-run` counts the tests it replays the same way.

### Added

- The gate and a hosted job print the counts per root after a step that ran tests (`preflight: tests per root: ...`), into the job's summary too; `counts` is the command the tests step runs.
- `preflight_timings.count` and `preflight_timings.Shard`: the count record a custom runner can write, and the shard part of a record's name.

### Fixed

- A test artifact run by two runs took the second as one of a runner of its own (refused with the watchdog on, and checked for shards): the second run now takes preflight's runner as the first did.

## [0.14.0] - 2026-10-22

### Breaking

- glint 0.5.1 runs the lint, of glint's new 0.5 line: a package that pins glint itself moves to that line, or names it in `.coexist` (gantry 0.2.10 is on 0.5.0). Its aegis pack decides more sites (`anytype` copies where bound, what a generic passes on of its parameter read at each binding, an owner's address given to a function that releases it, whole allocations through callers and returns, types built by `@Struct`/`@Union`/`@Tuple`, function types reflected), so a package gating A001-A005 may now see a finding its sites hid.

### Changed

- A suppression that suppresses nothing is listed where it is, with the incomplete sites (glint's `Report.stale`), where a count was printed.
- A nested build with a manifest of its own (a directory with its own `build.zig.zon`, shakedown's `ci/bench-consumer/`) is left out of the default lint, as the manifest checks already treat it: only its own build compiles its files and binds the modules they import, so its imports would not resolve here.

## [0.13.1] - 2026-10-21

### Added

- The lint refuses a manifest whose `.version` is not CHANGELOG.md's newest release, naming both: a tag of the commit names the one the manifest declares, and a fetch of it names itself by it (uplink 0.9.0 and 0.9.1 were tagged with the manifest at 0.8.7, cut by hand). `publish` refuses the same before it tags or pushes. A package that has released nothing yet has nothing to match.

## [0.13.0] - 2026-10-21

### Breaking

- `ci-build` (and every build of a package with `.portable_tests`, which configures it) refuses a portable test given a path by `addOptionPath`, `addOptionPathDirectory` or `addOptionPathUntracked`: the path is the building runner's, which the runner replaying the tests has not. A program the tests run goes through `addTestProgram`.

### Added

- `addTestProgram(b, options, name, program)`: a program the tests run, named to them as `name` in `options` by its path from the package root (`zig-out/preflight/programs/<file>`), installed before they compile. Portable tests replay with it: the replaying runner downloads it with them and preflight restores its permission to run.

### Fixed

- A `build.zig.zon` that is not UTF-8 crashed the checks that read it (std's char literal parsing reads past a UTF-8 sequence cut short, Zig 0.17.0): every manifest read is refused as not UTF-8 first, and the ones read through `ZonGen` also refuse an AST with errors. gantry's fuzz target found it in gantry's own reader (the 2026-10-21 nightly).
- A portable test given a program by `addOptionPath` failed where it replayed, the path naming the building runner's cache (parley's process tests on every macOS and Windows leg since 2026-10-18, `FileNotFound`). `ci-build` now refuses a portable test given any path by `addOptionPath` (or its directory and untracked kinds), naming `addTestProgram`.

## [0.12.3] - 2026-10-21

### Added

- `deprecations` follows the language's changes as it follows std's: the release's table holds the forms the language dropped, each checked against the parser that built preflight, which must refuse it. A file that does not parse is repaired over its tokens first. 0.17's entry is array repetition: `[_]T{e} ** n` becomes `@as([n]T, @splat(e))`, and a repetition of anything else is listed by hand (`a ** n`), line by line. The summary counts them as `dropped forms`.

### Changed

- preflight's own code follows 0.17's deprecations (`builtin.os` and `builtin.cpu` are `builtin.target.os` and `builtin.target.cpu`), written by `deprecations --write`.

## [0.12.2] - 2026-10-21

### Changed

- The default policy reports glint's D001, a private declaration its file never names: dead code, or a use that went missing. It never fails a run; a package gates it in `glint.rules`.
- The assertion count is glint's: each call counted by the declaration it resolves to (std's `debug.assert`, aegis's `assert` contracts), and calls spelled like one whose callee does not resolve counted apart (`preflight: assertions: N in F functions, A of them with one; U calls spelled like one unresolved`). preflight's own count of the spelling `assert(` goes, and with it the per-function table; a hosted job's summary gets glint's per-file table.

## [0.12.1] - 2026-10-21

### Changed

- glint 0.4.3: comptime path conditions and generic copies decided at the binding (A002), a choice of types per build in the aegis pack, Z006 accepting a declaration a generic reads on its type parameter.

## [0.12.0] - 2026-10-20

### Breaking

- `ci-check` compiles the tests and the public modules a second time linking libc, for each target Zig ships a libc for, unless they link it already, since a consumer may build the package with libc and `builtin.link_libc` selects other code (visor 0.5.7 broke on x86_64-windows-gnu with libc, a path no compile reached). The objects are named `<name>-libc`. A program's libc is its own: the installed artifacts and the benchmarks compile as they are built. A package whose code does not compile with libc fails `ci-check` from this release.

### Added

- A fuzz campaign names a fuzz test two test runs of it would fuzz, before any fuzzer starts: Zig keeps a fuzz test's corpus by the test's name alone, so the second fuzzer panicked mid-campaign ("corpus of ... is in use by another fuzzer"; visor's widget binary held its base tests twice). `fuzz-campaign` gives the build a directory of its own in `PREFLIGHT_FUZZ_NAMES`, where each test run claims its fuzz tests' names in its unfuzzed run, and a name another run holds fails the test, naming both executables.

### Changed

- glint 0.4.2: it decides 134 of the family's 372 undecided aegis-pack sites, so a package can gate A001-A003.
- The lint's summary line counts the incomplete sites always (`N sites incomplete`), and a run with more than the 25 it prints writes every one to `.zig-cache/preflight-lint/incomplete.txt`, named on the line that counts the rest, and in a hosted job into the job's summary too. A survey reading the printed lines undercounted aegis (236 sites, not 18) and strand (79, not 23).

### Fixed

- A test the watchdog ends no longer leaves the processes it started running: the test runner's supervisor runs the tests in a process tree of their own (a process group the tests' process leads on POSIX, a job that ends its processes when it closes on Windows) and ends what is left of it once the tests' process has ended, however it ended, after naming the processes that still hold the tests' output. When the supervisor itself is killed, the tests' process ends its group with it. An integration test's `zig build` once outlived its test and held a fixture cache's lock.

## [0.11.1] - 2026-10-20

### Fixed

- A fuzz test that ends without calling `std.testing.fuzz` in the fuzzing build, as one that skips when `builtin.fuzz` is set does, fails the campaign by name. The build finds its fuzz tests in their unfuzzed build, and a test spends its share of a bounded campaign only inside the fuzzer, so upstream's runner, which returns from such a skip quietly, had the fuzzer select it again forever (visor's `hardened-fuzz` never ended). The runner now serves the fuzzing build itself, upstream's protocol but for that, and gives a test there `std.testing.environ`, which upstream's leaves empty.
- The step a package fuzzes (`fuzz_step`, else the hardened run's) runs its tests on preflight's runner as `tests` does, so a dedicated fuzz step has the watchdog and the check above too.

## [0.11.0] - 2026-10-20

### Breaking

- The default policy holds every package to the family's durability door: P006 gates, in production code, std's sync declarations (`posix.fdatasync`, `posix.syncfs`, `os.linux.fsync`, `os.linux.fdatasync`, `os.linux.syncfs`, `os.linux.IoUring.fsync`, `c.F.FULLFSYNC`, `c.F.BARRIERFSYNC`) and the external functions `fsync`, `fdatasync`, `syncfs`, `FlushFileBuffers`, `NtFlushBuffersFile` and `NtFlushBuffersFileEx` however a program declares them, decided by what each reference resolves to (glint 0.4.1). Its owners, airlock and reactor (whose `Io` backends implement `fileSync`), are named in the entries and carry no suppression; a sync through an `Io` (`std.Io.File.sync`, an atomic file's commit) is the designed path and is not governed. Any other site that must make the call says why with `// glint-ignore: P006 -- <reason>`. The copied `durability belongs to airlock` token rules in `ci/layers.zig` can go.

### Added

- A `glint.disallowed` entry with no `source` names an external function by its symbol, and `scope` (`all` or `production`) leaves test code out. An entry's `owners` name the packages it does not govern; glint is told the checked package by its `build.zig.zon` name.

### Changed

- Pins glint 0.4.1 and gantry 0.2.7, both on glint's 0.4 line, so no `.coexist` is owed.

## [0.10.2] - 2026-10-20

### Fixed

- The consumer check reads `.coexist` as bay writes it (`.{ .name }`); it refused every manifest that named one.

## [0.10.1] - 2026-10-18

### Changed

- The command line is ensign's (0.2.3, a new dependency): one declaration (`src/cli.zig`) gives every command its options, `--help` and the mistakes' messages, which name the nearest option and exit with status 2. Each command takes exactly its options, so one a command ignored before (`gate --date`) is refused; the forms the build's steps and the generated workflows call are held by tests. `plan --full`, refused since `--tier` replaced it, is an unknown option like any other.

## [0.10.0] - 2026-10-17

### Breaking

- A release that removes or changes a public declaration without a `### Breaking` entry is refused (`release`, `ready`, `land`), naming each one. The public surface of the modules the package exports and of its `build.zig` is read with glint's project model, at the last tag and now: a line per declaration (a function's parameter and return types, a field's type, the fields a struct literal must name, what a public constant aliases), following relative imports, aliases and the types a function returning `type` makes. `zig build surface` lists it; `-- --since <tag>` lists what changed.

### Added

- `publish` releases a package's programs: `"programs_step"` in `ci/workflow.json` names the step of its own build that installs them, one per host; `publish` builds it before anything moves, then makes the tag's GitHub release with each file attached and the changelog's entry as its notes.

## [0.9.3] - 2026-10-17

### Changed

- glint 0.2.15 (the aegis contract's five waiting fields, `Atomic`, task contexts, ordered locks and `Counter`; receivers through type information, builtins, destructuring and loop values), which selects aegis 0.1.14.

## [0.9.2] - 2026-10-17

### Fixed

- The Zig master leg puts bay on the path before its setup, whose fetch configures the package's build (`bay dev` for a package bay develops): it failed every night at `preflight fetch` with `FileNotFound`, the `bay` it could not start.

## [0.9.1] - 2026-10-17

### Added

- glint is told the module names a file's build binds in no module that compiles it (`Project.Input.absent`, glint 0.2.14): code that needs one is not compiled in this build, so a call that passes something from it binds nothing. warp's CRC folding, whose x86 kernels are modules only an x86 build has, lints decided on ARM.
- `addConsumerCheck` also checks the consumer's program against the package's own modules in the configured build (an object nothing installs), which tells lint what each name the program imports is: clearance's `ci/consumer.zig` read `clearance` unmapped.

### Changed

- glint 0.2.14.
- The riscv64 machine's runner is passed to a test's run step with `addArtifactArg2`: Zig 0.17 deprecates `addArtifactArg`, which glint 0.2.14 now resolves (Z011).

## [0.9.0] - 2026-10-17

### Breaking

- A process a test started that still holds the tests' output two seconds after they ended fails the run, named with its arguments on Linux and macOS. The build used to wait for it, up to a minute, and then killed the runner outside any test with no name (`test runner failed to respond`, conduit's ThreadSanitizer job); one that let go within the minute passed.

### Fixed

- Serving the build, the test runner runs the tests in a process of its own and keeps the build's streams: the tests' process holds the protocol on descriptors no child inherits, with the null device as stdin and its stderr as stdout, and its output reaches the build through a pipe the runner forwards. A process a test started no longer holds the build's streams, reads the protocol's bytes or writes into it, and a crash's report reaches the build whole. A single-threaded build, or a system that cannot start a process, keeps the tests in one process, with the protocol still moved.

## [0.8.2] - 2026-10-17

### Added

- `vm_packages` in `addCi`'s configuration: the Alpine packages a package's tests need on the riscv64 machine (`-Dci-vm`), such as `git` or `openssl`. Alpine's `apk` installs them on the machine when the build makes it, from the release's own repositories over QEMU's user network, verified by the release's own keys, and the boot image carries them; a build that runs nothing on the machine fetches nothing.

## [0.8.1] - 2026-10-17

### Changed

- Pins glint 0.2.13: A003 follows an owner through `while` and `for` loops and reads one returned held as its caller's; the aegis rules decide receivers through std's lists (`ArrayList(T).items`), `if` and `switch` expressions whose other branches leave, labeled blocks and function pointer fields; A002 finds a copy of an owner that resolves to one by value.

## [0.8.0] - 2026-10-17

### Breaking

- `ready` (and `land`) and `gate` refuse a package whose caller is not what `plan -- --workflow <caller>` generates for its pins and configuration, naming the command that generates it again: a caller left stale has the hosted runs check the package with another preflight than it pins, or other jobs than `ci/workflow.json` declares.

## [0.7.1] - 2026-10-17

### Changed

- Pins glint 0.2.12 (0.2.11's changes with it): the aegis rules know `BlockingGuarded`, `RwGuarded`, `SpinRwGuarded` and their guards, `Condition`, `Once`, `Lazy` and `Confined`; A003 follows a guard lent to a call that hands it back held, checks acquisitions whose failure is caught, and reads a guard's `handOff()` (aegis 0.1.12) as a declared transfer; A001 decides receivers by what the program does with a field (a member read off it, a literal's fields, its use as a truth value or operand). A package that gates A001-A003 and holds these owners now has their releases checked.

## [0.7.0] - 2026-10-17

### Breaking

- A hosted job, and `gate`, refuse a test the step runs without preflight's runner, naming it: one the build gave its tests after `addCi` read them, which ran with no watchdog, shard, timing record or riscv64 machine (conduit's `containment-tests` ran on the riscv64 leg's host, where it cannot). Add it to the tests before `addCi`.
- The runner takes its watchdog as a module of the test, `preflight_watchdog`, as it takes `preflight_order`; preflight's own order and watchdog tests import both so and run under the runner, as the refusal above asks.

### Added

- A hosted test job keeps a deadline, its start and limit less two minutes for its report and upload, and the runner ends a test still running then, named (`preflight: watchdog: <test> was running when the job's time ran out`), where the host would cancel the job and name nothing. The runner reads it from `PREFLIGHT_DEADLINE`, which `preflight run` sets from `PREFLIGHT_STARTED` and `PREFLIGHT_JOB_TIMEOUT`.
- The riscv64 leg records its tests' durations (`-Dci-timings=true`), a column of its own, and splits into `shards.riscv64` jobs balanced by it: emulated, a suite takes several times as long as on a runner (shakedown's passed the job's limit two nights running).

### Fixed

- The release tier's `profile` job failed now and then with `SyntaxError`: it merged every job's timing records into one directory, where jobs on one OS and mode (x86_64 and aarch64, Debug) write records of one name, so one job's records replaced another's and two downloads writing one file at once interleaved it. Each job's records keep a directory of their own.

## [0.6.3] - 2026-10-17

### Added

- A declared job's `shards` splits its test step over that many jobs on each host (`<name> shard i/n`), each running the share `PREFLIGHT_SHARD` names, balanced as the hosts' test jobs are: a sanitizer run of a suite that outgrew one job's time limit.

## [0.6.2] - 2026-10-15

### Changed

- Pins glint 0.2.10: the aegis rules decide receivers inside generics, through the arguments the project's own calls pass, a generic call's result and `@TypeOf`/`@typeInfo`.

## [0.6.1] - 2026-10-15

### Added

- `-Dci-vm`: what a build makes for riscv64 Linux runs on a riscv64 Linux kernel under QEMU's system emulation, booted for each test or program run (about a second): Alpine Linux's kernel and root file system, pinned by hash and fetched only by a build that asks, with preflight's own first process. The program runs as the build's user, with its standard streams as pipes, the host's directories it names at their paths and its scratch directory in the machine's memory, and ends as it ended there, by its exit code or its signal. The watchdog's bound is ten times as long on it.

### Changed

- The release tier's riscv64 job runs its Debug suite on that kernel (`-Dci-vm`; the runner installs `qemu-system-misc`), in place of QEMU's user mode, which emulates one process and not a kernel: a subreaper, pidfds and io_uring failed there and would on no riscv64 machine (shakedown, conduit and reactor pass on the kernel). `gate` runs it where `qemu-system-riscv64` is on the PATH.
- `gate --working-directory <dir>` runs the planned jobs in `dir` and the declared ones in their own directories, as the hosted caller does: preflight gates itself from its root with `--working-directory sample`, where every planned job passed preflight's own build an `-Doptimize` it does not declare.
- Pins alpine_riscv64 V and alpine_riscv64_rootfs V.

## [0.6.0] - 2026-10-15

### Breaking

- The default policy gates Z026: an empty `catch` with no reason written at the site fails the lint, where it was reported. A discarded error is a result nobody read; a best-effort cleanup is a fine reason, silence is not. A repository that wants it reported names it (`{"id": "Z026", "level": "report"}`).

### Changed

- Pins glint 0.2.9.

## [0.5.6] - 2026-10-14

### Changed

- The per-test watchdog's bound is ten times as long under ThreadSanitizer, which runs a test several times slower: a heavy test under the sanitizer was taken for a hang.
- Pins bay 0.1.13, which gives Zig a relative package directory: Zig 0.17 refuses the path dependencies of a package unpacked under an absolute one, which a nested build met in ghostty's `pkg/` (morse's conformance in the VM).
- `gate` runs the source checks and every target's compile on the Linux machine alone, where the hosted gate runs them, since they say the same on any system; a Mac runs its suites and the hardened runs. Each compile of every target was made twice.
- `gate` runs every job it can, where the first failure ended it, and names every job that failed: a red on one leg no longer hides the rest.

## [0.5.5] - 2026-10-14

### Changed

- Pins glint 0.2.8: A002 decides copies of plain vectors, payloads, `if` expressions and labeled blocks.

## [0.5.4] - 2026-10-14

### Changed

- Pins glint 0.2.7: the aegis rules decide receivers reached through arrays, slices, joined literals and generic results written around `T`.

### Fixed

- Lint binds an import to the checked package's own module when the build reaches that package a second time, as a benchmark built in another mode does: the module's root was named by the second package's directory (`.zig-cache/bay/../..`), two modules bound one name to two paths, and every import of it from such a file was left unresolved.

## [0.5.3] - 2026-10-14

### Changed

- `hardened-tsan` runs on aarch64 Linux too, where Zig ships ThreadSanitizer's runtime as on x86_64: a package's race checks run on an ARM Linux machine, where they were refused.

### Added

- A landing by hand, gated on the machines at hand rather than by a hosted run (`ready`, `gate`, `publish`): `ready` makes the landing commit on the branch as `land` makes it in its worktree (rebase, tidy, nested manifests aligned and samples tidied, the caller generated again when its preflight moved, re-pins noted, the release cut and committed); `gate` runs the release tier's jobs this machine can, each as the hosted job runs it, and names the ones it cannot; `publish` pushes the gated commit onto main with its release's tag in one atomic push, never forced, and refuses a tag that names another commit.

## [0.5.2] - 2026-10-14

### Fixed

- The toolchain carries bay 0.1.12, which fetches a package pinned by an archive URL as a build does: under bay 0.1.8 to 0.1.11 a nested build (morse's and visor's conformance) left the emulator's dependencies in Zig's cache with one directory too many, and the build refused every one of them for a hash mismatch.

### Changed

- The aegis rules come from glint 0.2.6, which decides a receiver by the type it resolves to where 0.2.5 left it undecided: a package gating A001-A004 may meet findings at sites that were undecided.
- Pins bay 0.1.12, glint 0.2.6.

## [0.5.1] - 2026-10-14

### Fixed

- An error one test logs fails that test alone: the runner's log counted it in upstream's runner as well, whose count only upstream's own loop resets, so the next test that fuzzed panicked with "error logs detected" and took every test after it in the process down with it (relic's Windows nightly, 2026-10-14).

## [0.5.0] - 2026-10-14

### Breaking

- The hardened run backs `std.testing.allocator` with the package's shakedown's quarantine (`shakedown.alloc.Quarantine`, an inaccessible page after each block, no address reused), one per test, where it took the page allocator: a read or write after free of a block the allocator takes whole faults at the line, in every run. A package with a hardened run declares shakedown.

### Added

- The consumer check reads the graph plain `zig build` fetches for the package, each dependency's manifest as published with no selection over the pins, and fails when it holds a package at two revisions (two lines a package names in `.coexist` aside), naming the package, each revision and who pins it: a package developed with bay is still a plain Zig package, and bay's one selection hid a consumer's two copies (bay 0.1.10 pinned aegis 0.1.5 beside ensign 0.2.1's 0.1.4).
- The unfuzzed-parser report follows calls across the package's files, eight deep, where it looked only in the fuzz test's own file: a property that drives a whole pipeline (gantry's scan, which hands each manifest to its parser) reaches the parsers through it, and they are no longer reported.
- Every package that declares shakedown has the `fuzz` step: it fuzzes `Config.fuzz_step`, else the step the hardened run fuzzes, else `test`, where a package had to name one to have any.
- `land` runs again, up to three times, the jobs of its run that GitHub found no runner for ("The job was not acquired by Runner of type hosted even after multiple attempts", macOS when its runners are short): such a job is cancelled before a step runs and says nothing of the change, where the landing reported it red.
- The release tier runs the Debug and ReleaseSafe suites on GitHub's ARM runners, `ubuntu-24.04-arm` and `windows-11-arm` (Windows on ARM links once and replays, as Windows does), and the Debug suite on riscv64 Linux under QEMU's user mode (`-Dtarget=riscv64-linux-musl -fqemu` on the Linux runner, which installs it). The toolchain carries the checks and bay for both ARM runners; `shards` takes `linux_arm` and `windows_arm`.

### Changed

- Pins bay 0.1.11 and glint 0.2.5.
- preflight's own suite shares one Zig cache across every fixture's build, where each fixture built preflight's checks, its runner and its tools from cold, about a minute apiece: the suite takes 12 minutes on an M-series Mac where it took 25.
- The release tier links a macOS target on Linux, as `link (<target>)`, unless the build for it links a framework: Zig links a macOS program with the libSystem it ships, and only a framework needs Apple's SDK on a Mac. `plan` and `land` read that from the build configured for each macOS target, so a package that links none uses no Mac runner for its links.

### Fixed

- `land` gives every other manifest of the repository (a fixture, a sample) the package's own pin of each package both pin, the drift `lint` reports, so no train syncs them by hand.
- A build that fails to configure when preflight reads its facts says why: what it wrote to stderr is reported with the command, where only `BuildConfigurationFailed` was.
- Every hosted job gives bay the Zig the job installed (`ZIG`), so bay no longer downloads a second copy of it in each job.
- `land` tidies, with bay, each build in the repository that takes the package by `.path` (a sample), as it tidies the package: such a build has the package in its graph, and a pin left behind what the package now asks for (`sample/bay`'s aegis 0.1.3 under glint 0.2.4) failed the landing's run, as bay refuses it.
- `land` on a repository whose default branch does not hold the caller (a new one, its main made first) pushes the branch's caller there alone, in a commit of its own, then lands: GitHub dispatches only a workflow the default branch holds, and the dispatch failed with "HTTP 404: workflow not found on the default branch".
- A program the build makes for the host and the tests run (a table check's generator) is built for the baseline CPU where compile-once replays it: built for the compiling runner's own CPU, it died with an illegal instruction on a runner of another model. Only the replayed artifact's graph is changed; another artifact sharing its modules keeps its CPU.

## [0.4.5] - 2026-10-13

### Fixed

- `addConsumerCheck` gives the consumer's build every package its listed dependencies need in turn, not only the listed ones: with fetching off, a package whose dependency gained one of its own (reactor 0.3.0 on shuttle) failed its consumer check with "package not found".

## [0.4.4] - 2026-10-13

### Changed

- Pins glint 0.2.4.

## [0.4.3] - 2026-10-13

### Fixed

- preflight's own suite: the default-policy test is one test per rule, every fixture's lint shares one build cache (each built preflight's checks from cold in a fresh directory), and its tests are bounded at 300 s with the reason stated, as a cold first build of the checks can pass 120 s on a hosted runner.
- A package's first release is the version its manifest names: with no v* tag before it, `release` bumped it, so a new package could not be released as 0.1.0 without a Breaking entry that was not true.

### Changed

- The Zig master leg takes bay from the toolchain, as every other job does, and sets `ZIG` to Zig master: a package developed with bay ran there with no bay at all, and bay builds with `ZIG` over the manifest's version.
- A change confined to the manifest's `.dev_dependencies` releases nothing, and `land` notes only re-pins of `.dependencies`: no consumer's build reads development pins, so a tool the package develops with moving (preflight, shakedown) lands without a version, where it re-released every package.

## [0.4.2] - 2026-10-13

### Added

- `lint` fails a function of `build.zig` that calls `lazyImport` without an earlier `@setEvalBranchQuota` in it: std's `lazyImport` compares every package of the tree at comptime, and a large tree passes the default 1000 branches.

## [0.4.1] - 2026-10-13

### Added

- `sample/bay`, a project developed with bay that ships with aegis and tests on shakedown, passing aegis's types between them, so its build links one aegis or does not compile, whatever revisions the two pin; preflight's gate runs it on Linux, macOS and Windows.

## [0.4.0] - 2026-10-13

### Breaking

- `revision_exceptions` in `ci/preflight.json` is gone: a package two lines of which may meet in an artifact is named in the manifest's `.coexist`, the field bay reads for the same choice, so one declaration serves both. It allows one revision per line, as bay selects; two on one line are still reported, and a package naming itself is refused. The one-revision message says to build with bay or pin one revision, where it said to bind a dependency by hand.
- A benchmark's `imports` that gives `shakedown` is refused: preflight adds the shakedown the package declares, so a benchmark has it one way.

### Changed

- A generated caller's first line is the `plan` command that wrote it, `--config`, `--working-directory` and `--self` included, and `land` reads its configuration and directory there: a package whose gate runs elsewhere, as preflight's own runs in its sample, lands with no flags. preflight's own caller said it was planned from `ci/workflow.json`, which it was not.
- A nested build (`addNestedBuild`) run from a development build runs through `bay build`, so its graph has one version of each package as the package's does; under `zig build` a shared package's own pins could bring a second revision unnoticed.
- The tests take shakedown as bay gives it, with no `.aegis = .consumer` or `useAegis` binding: bay gives a graph one aegis, so shakedown's is this package's.

## [0.3.4] - 2026-10-12

### Added

- `land` takes `--config` and `--working-directory`, as `plan` does, for a gate configured and run in another directory than the package's: preflight lands itself through its own train.

### Fixed

- `bay land` (`zig build land`) dispatches the merge tier without reading what gh answers. gh 2.100 answers a dispatch with the run's URL, which the landing took for a failure once it had pushed its ref; the run is found by listing, as before.

## [0.3.3] - 2026-10-12

### Fixed

- The test watchdog writes its line without the stderr lock. A test stalled in a crash handler that hangs holds that lock, and the watchdog waited on it too: the run said nothing until the job's own limit ended it.

## [0.3.2] - 2026-10-12

### Fixed

- `hardened-fuzz` fails a campaign whose fuzzer crashed or ran no input. Under `--fuzz=<limit>` Zig prints a failure the fuzzer finds and still exits 0, so every campaign passed; `preflight fuzz-campaign` now runs it and judges it on what the fuzzer leaves in the cache: an input saved to `f/crash` during the run, and the runs the coverage files count.
- The hardened profile leaves a module that takes its artifact's mode taking it, and raises only a mode set apart from Debug to ReleaseSafe. It raised the test runner's own modules too, and Zig gives each mode its own `builtin`, so the runner of a Debug test found no tests: the fuzz campaign started none.

## [0.3.1] - 2026-10-12

### Changed

- Pins bay 0.1.2, which names forks to Zig by absolute path, so a cold development build of a package its own tools pin configures.

## [0.3.0] - 2026-10-12

### Breaking

- `addNestedManifest` is `addNestedBuild(b, package, NestedBuild)`: the nested build is assembled under the cache (its files copied from its directory, its manifest written from the package's own pins, each path dependency made relative to where it is assembled) and run there with `.args`. The step it returns runs the build. It wrote the manifest into the package's tree, which Zig refuses from any package but the root, so it could not work in a development build, where the package is a dependency; nothing is written into the tree now, and no generated file needs ignoring.

## [0.2.2] - 2026-10-12

### Changed

- Pins bay 0.1.1, whose development build runs in the package's directory.

## [0.2.1] - 2026-10-12

### Fixed

- The caller generator and `land` read a preflight pinned by release, `?ref=v0.2.0#<commit>` as `zig fetch` and bay write it; they refused every pin but a bare commit.

## [0.2.0] - 2026-10-12

### Breaking

- Development dependencies through [bay](https://github.com/pedronaugusto/bay). `addCi(b, package, config)` takes two builders: `b`, which owns the steps and their options and declares `preflight` and `shakedown`, and `package`, whose sources, manifest, artifacts and modules are checked. With bay, a package calls it from `dev(b, tools)`, its development build, over the package as a dependency of it; without bay, from `build` as `addCi(b, b, config)`. `addConsumerCheck` and `addCheck` take the package the same way; `addOwnCi` is gone, since preflight's development build finds itself as `preflight`. The tests the gate runs must be a step of `b`.
- A package whose manifest declares `.dev_dependencies` runs through bay: the hosted runner runs its steps and configures its build as `bay dev`, so a step named like one of bay's commands is still the step, the toolchain builds bay beside the checks, and builds the gate starts again (the hardened runs, the benchmark comparison's base, shakedown's fuzzer) go through the same bay. A package without the field runs through `zig build` as before.
- Under bay, the configured build's facts take the checked package's root from the development build's root, which `bay locate --dev` names, so a package developed with bay needs a bay that has `locate`. With one that does not, the read fails with `BayLocateFailed` and what bay said.
- preflight's own shakedown is a dev dependency, and bay a lazy dependency, which the toolchain and preflight's tests build.
- The default policy reports a cast without its written reason (P001) and a function over the reading budget (P003) instead of gating them: they are a house style, which a package gates in its `glint.rules`. What can hide undefined behaviour still gates by default: safety turned off without a reason (P002) and `catch unreachable` without an invariant (P004).
- The merge tier compiles the objects of every configured cross target, as the fast tier does: a landing runs the merge tier alone, so a change can no longer move main past a target it breaks.
- The linked graph is held to one revision of each package and no cycle between packages, the package under test included: a test dependency that links the package back takes the package's own module, bound by the build script. `ci/toolchain.zig`, `check-toolchain` and the toolchain closure policy are gone; this general check replaces them, and preflight needs no `revision_exceptions`. preflight no longer pins aegis.
- Nothing of preflight's own pins reaches a package's artifact. The test runner, `preflight_order` and the watchdog link std alone: `Shard` holds a plain `index` below a nonzero `count` (`Shard.init(index, count)`). Benchmarks and fuzzing use the package's own `shakedown`, which the build that calls `addCi` must declare; `Config.fuzz_step` is opt-in (null by default), and without it there is no `fuzz` step and nothing is fetched for one.
- The family rule sets leave preflight: the `rules` module and `preflight_rules` are gone. Test-only packages are `test_dependencies` in `ci/preflight.json`; token rules are a package's own, in its `ci/layers.zig`.
- `ci/workflow.json` `jobs` declares a package's own CI jobs as build steps (hosts, tiers, directory, arguments, setup step, timeout), rendered into the gate's matrices; a landing waits for them. The generator owns the whole caller and refuses to replace one holding a job the configuration does not declare; the earlier splice of hand-written jobs is gone. `sanitizer` and `sanitizer_job_timeout` are refused: declare the run in `jobs`, or use `hardened`. Every key is validated, and an unknown one (`package` among them) is refused.
- Landing moves into the caller: one `land` job that needs the gate and alone may write, rendered with its input only when `land` is set, so a caller without `land` asks for no write permission (before, every caller pinned to a commit with landing failed to start unless it set `land`). zig.yml loses its `land`, `test-job-timeout` and `windows-job-timeout` inputs. Pull requests queue by number, so two of them never cancel each other or a run on main.
- `addCi` claims a step named `land`, which lands the branch checked out (see Added): a package with a `land` step of its own fails its tests naming it, as with every step preflight claims, until it renames its own.
- The caller's `land` job moves the repository's default branch, whatever its name, as `preflight land` lands onto origin's: it no longer assumes `main`.
- A step name preflight claims that the package already has fails the package's tests with a message naming it, instead of crashing the build.
- attest finds the proof by its artifact name, in whichever workflow file the caller lives, one request per tier.

### Added

- `land` (`zig build land`, `bay land` under bay), the step that lands the branch checked out, for a package whose `ci/workflow.json` sets `land` and `release`. It makes the landing commit in a worktree of its own, detached at the branch, so the branch, its checkout and its tree are never touched: it rebases on origin's default branch moving no other branch, runs `bay tidy` under bay, generates the caller again as `plan` does when it names another preflight than the manifest pins, adds a `### Changed` line naming each dependency pinned at another revision than at the last tag when `[Unreleased]` names none of them (and not when `[Unreleased]` is empty beside other shipped changes, which the release refuses), makes and commits the release, and pushes it to a branch of its own, `land/vX.Y.Z-<commit>` (`land/<branch>-<commit>` with no release). It dispatches the caller's merge tier with `land` through the GitHub CLI, naming origin's repository on every call, prints the run as soon as it is listed and waits, asking gh again through passing failures. Green checks that the default branch holds the tested commit and the tag is on it, moves the branch there when it has not moved, and deletes the attempts at that version no landing needs; what it cannot do after a green run is reported, and the landing stands. Red names the failed jobs, keeps the attempt's branch and leaves everything as it was, so landing again makes the same version. Landing again after a landing whose end the clone missed finishes it.
- A test of preflight's own holds the watchdog's `io_teardown` phase: a test that leaves a task running through its Io teardown fails by name and that phase. A package no longer needs a probe of its own for it.
- `addNestedManifest` writes the `build.zig.zon` of a build nested in the package (a conformance build, a consumer fixture) at build time, taking the packages the root also pins from the root's own manifest, so a nested manifest does not have to be committed or kept in step.
- Versions on landing, opt-in (`release` in `ci/workflow.json`, with `land`): the step `release` gives a package that changed since its last `v*` tag (any file under `.paths`) its next version from the `[Unreleased]` headings, a `### Breaking` entry bumping the minor below 1.0 and the major from 1.0 and anything else the patch, writes it to `build.zig.zon` and cuts the changelog with its link references; an unchanged package gets no release, an empty `[Unreleased]` or an existing tag fails naming the fix. The caller's `land` job tags the landed commit `vX.Y.Z` when the manifest's version has no tag, never moving one.
- A project with no `ci/preflight.json`, `ci/workflow.json` or `ci/layers.zig` gets every default; `.paths` need not name a README or changelog the package does not have. `sample/zero`, such a project, runs in preflight's own gate on every host.
- `lint` checks that every nested manifest pins each package the root also pins exactly as the root does.
- A passing test run and a passing lint write nothing under `zig build`, which shows any stderr of a passing step under "failed command:"; a failure prints all of it. A hosted job keeps lint's report in its summary.
- The merge tier is the gate a landing passes, four jobs: the source checks and the Debug suite on Linux, macOS and Windows. The cross compile, the ReleaseFast benchmarks, the SDK links, ThreadSanitizer, the hardened checks and the Zig master leg move to the release tier, which a nightly schedule runs (`nightly` in `ci/workflow.json`: `false`, or `{ "cron", "tier" }`). Regenerate callers.
- `land` in `ci/workflow.json` (default off): a merge-tier dispatch whose jobs are all green fast-forwards main to the commit it tested, never forced, with the run's own token, whose push starts no run. `attest` (default off) adds the push-to-main job that checks for a recorded merge or release run. A caller kept by hand no longer loses its own jobs: regeneration keeps every job the generator does not write.
- `lint` fails an artifact that links two revisions of one package, naming both and who pulls each; `revision_exceptions` in `ci/preflight.json` names a package with the reason. The test runner and benchmark programs take the package's own aegis and shakedown when it declares them.
- `addConsumerCheck` takes `.options`, the options a consumer gives the package.
- `deprecations` no longer panics on a name bound to a deprecated `builtin` field.
- The hosted workflow is restructured, and every caller regenerates its workflow with `zig build plan -- --workflow .github/workflows/ci.yml` after taking this commit. The `skip` workflow is gone: the first job of a run, `toolchain`, filters documentation-only changes. The fast tier is three kinds of job that run side by side, not one: the source checks (`lint`), the Linux Debug tests (`ci`, in `fast_shards` shards) and the cross compile (`preflight-cross`, in as many jobs as hold `cross_seconds` of compiling, or `cross_jobs`). The step `preflight-fast` and the matrix field it was named in are gone; matrices carry `targets`.
- The ReleaseFast benchmark objects move from the fast tier to the merge and release tiers: `ci-check` compiles a benchmark in Debug, `ci-check-bench` in ReleaseFast. The ReleaseFast compile took longer than every other object of a target together (relic: 1m45s of 2m10s on a 16-core machine), and the Debug object holds what a target accepts of the source; a benchmark that fails only when optimized (`builtin.mode == .fast`) is now found by the merge tier.
- A package's build output is no longer cached between runs, only Zig's own: the next run changes the sources, and a gigabyte per job evicted the rest of the repository's caches. `.preflight/.zig-cache` is no longer cached either; no job compiles the checks.
- The code rules are glint's, run as a library over the repository's Zig files in one project, with every import resolved from the build's own configuration. The ziglint fork is gone: its dependency, its output parser, the `--ziglint` argument, and `ziglint_paths` and `ziglint_exceptions` with them. preflight's own cast-reason, function-length, `catch unreachable` and debug-print scans are glint's P001, P003, P004 and P005 (same predicates; P001 stays the four pointer casts in production code, and a test-support file's casts need their reason as production's do), so each is found once. The new gate covers Z011 across calls ziglint could not follow (`Run.enableTestRunnerMode`, deprecated container aliases), Z013, P002 and, for a repository that adopts them, glint's aegis rules at their gate. Policy: correctness and the family's own rules gate, the Zig style rules and Z026 (glint finds about three times the discarded errors the fork did) report until a package gates them, Z024 stays off. Z011 and P005 are *findings*: a finding fails, a call glint cannot resolve does not. Move each `// ziglint-ignore: Z0nn reason` to `// glint-ignore: Z0nn -- reason`; the rules glint removed (Z015, Z017 to Z023 and others) need no suppression.
- An analysis that did not finish is never a pass (review F04). A file that does not parse or lower, an exhausted fact budget, a site a gating rule could not decide, an unreadable file and a suppression that suppresses nothing (the default; `glint.strict_suppressions` turns it off) each fail the run, whatever the findings policy allows.
- Retired and failing by name: `ziglint_exceptions`, `unreachable_exceptions`, `debug_print_exceptions`, `ziglint_paths`, `glint_config`. The exact-match ledgers and their shrinking budget are gone with git-base history: `PREFLIGHT_LEDGER_BASE`, `PREFLIGHT_ADOPT`, the reusable workflow's `adopt` input and the `findings` step and command. `zig build findings` is replaced by the lint step's own report.
- `glint` in `ci/preflight.json` amends the family's policy by rule (`rules`: `off`, `report` or `gate`), `casts`, `cast_scope`, `strict_suppressions`, `fact_budget`, `max_line_length` and `disallowed`; an unknown setting fails, and there is no `profile`. `glint_paths` selects the files to check, separate from `sources`, so benchmarks, examples, CI code and the build script are linted and gated without being shipped; without it the selection is `sources` plus `examples`, `ci`, `conformance`, `bench` and `build.zig` where they exist.
- Zig is read through gantry's frontend module: gantry 9cf62da, whose Zig reading takes glint's token tier. The checks fetch glint, and aegis under it, for every repository.
- Pin glint ce01c5e, aegis 104b1c0 and shakedown caf3803. glint is one module (the token facts are `glint.token`), so the checks executable takes gantry's Zig frontend and glint built the same way, in ReleaseSafe. A conversion aegis cannot fail carries no error set: the runner's timeout report no longer has a `catch` on it.
- `ci/toolchain.zig` follows a name the module binds as a module, whatever it ends with (`gantry.zig`), and names the file it cannot read.
- `preflight_order.Shard.index` and `.count` use aegis-backed `ShardIndex` and `ShardCount`. `Shard.init(index, count)` checks the index/count relation; `assign` also checks load-storage bounds; `assign` adds `InvalidShard` and `InvalidWeights` to `AssignError`, and `init` adds `InvalidWeights` to `InitError`. Shard syntax and selected test indices are unchanged.
- `TestTimeout.nanoseconds() ?u64` becomes `TestTimeout.duration() ?std.Io.Duration`. Configuration rejects custom bounds above `u64` nanoseconds in every mode, retaining the existing one-nanosecond floor and reason requirement. Public `TestTimeout.bound.limit` and watchdog waits keep `std.Io.Duration`.
- Benchmark programs can use injected published `shakedown.bench` and build provenance directly. `bench-build` builds ReleaseFast programs/comparison without executing; hosted gates disable benchmark smoke. `bench-ab` builds immutable revisions, interleaves caller-selected workloads and delegates comparison to shakedown. Both revisions must implement this contract.
- `Config.hardened` and workflow `hardened` opt into safety-on test configurations, executed native Zig fuzzer campaigns and x86_64 Linux LLVM ThreadSanitizer jobs. Unsupported targets and compile-only profile steps fail explicitly; existing allocator ownership is preserved.
- The own toolchain closure gate validates recursive resolved content-hash pins and fetched package identities, then follows gantry production/test import facts through actual configured module bindings. Pinned lazy bootstrap versions remain distinct; unsupported facts and unresolved inputs fail clearly.
- `facts` reads Zig 0.17.0's build-system protocol and bounded serialized configured graph. Lint uses actual configured test roots, including embedded WriteFile roots, instead of the handwritten `test_roots` list. Unavailable dynamic generated test content and unsupported versions/inputs fail clearly. This is a version-specific internal-format adapter, not a stable Zig external graph API. Existing object/native-link graphs and legacy ziglint behavior remain.
- Cross object projections retain expected compile-error diagnostics and limits, omit emitted binaries for deliberate failures, and keep wrong diagnostics or unexpected success failing through Zig's own matching. Positive object and original native SDK-link validation remain intact.
- `ci-check` emits root, test, benchmark, helper and transitive native objects instead of linking binaries. `ci-link` retains the native link gate. Portable test artifacts are linked on their destination SDK runner; regenerate callers to update every matrix. Required libraries and Apple frameworks remain on native modules.
- `addCi` exposes `zig build plan -- --workflow .github/workflows/ci.yml`: the canonical Zig generator replaces the caller and all tier matrices using the immutable preflight pin in `build.zig.zon`. No package-local planner, Python or hand-edited workflow pin is needed. Declarative `build_args`, target `args` and `windows_git_latest` are supported; malformed inputs and unsafe output paths are refused.
- Refresh lazy test-only shakedown to green main 9357a9a and the green gantry prerequisite to 3677ee0.
- Pin shakedown 99418ac, the `shakedown.bench` injected into benchmark programs and read by `bench-ab`: a row's `fixture` (`setup`, `teardown`) now has a `lifetime`, `.row` or `.batch`, in place of `setup` and `teardown` fields that surrounded every batch, and a row may `stage` and `settle` each batch and refuse to grow. A program written against the earlier rows names its fixture's lifetime.
- File-name case is owned by ziglint Z009; preflight's `file-name-case` check and `file_name_exceptions` ledger are removed. Move any needed naming exceptions to the Z009 ziglint ledger. Gantry's deeper declaration liveness owns unused imports, so the ziglint invocation disables Z013. Z011 remains the deprecation gate; the separate codemod stays.
- Path compilation and matching use gantry's exported `Globs` exclusively, with malformed patterns returned as errors even on empty inputs. The direct sweep dependency is removed.
- Pin gantry ce7061e, which reads path patterns as git's globs through sweep: in layers, `test_support`, `function_limits` and every other path pattern `src/**` no longer matches `src` itself, brackets (`[ch]`) and `\` escapes are syntax, and a pattern sweep refuses fails the check. A layer pattern with a bracket or escape is a glob, not one file's name.
- `build.zig.zon`'s `.paths` ships exactly `build.zig`, `build.zig.zon`, the source roots, `LICENSE`, `README.md` and `CHANGELOG.md`; lint fails any other path, and any it names that does not exist. Name a further path a consumer's build reads in `ci/preflight.json` `shipped` with its reason.
- A file with tests is reached only when a test block names it: the alias itself (`_ = corpus;`), a whole `@import`, or `refAllDecls(@This())` over a public alias. A member a test uses (`corpus.seed()`, `@import("event.zig").Key`) no longer reaches the file's tests.
- A repository with a `bench/` directory gives `addCi` its `.bench`; without it the tests fail by name.
- Pin ziglint 924b6b5: Z015 counts a merged error set (`A || B`) as named and finds public declarations in every enclosing container, tagged unions included; Z023 finds the receiver of a struct nested in another. An exception `ziglint_exceptions` records for one of those findings is now unused and fails; drop it.
- `preflight_timings.Recorder` keeps no `Io`: `deinit(io)` and `record(io, name, nanoseconds, status)` take it. `init` returns `Recorder.InitError` and `record` `Recorder.RecordError`.
- `preflight_order.init` returns `InitError`: a seed that is no `u32` is `InvalidSeed` (it was `Overflow` or `InvalidCharacter`), and durations that do not parse are `InvalidDurations`, as from `weigh`, which returns `WeighError`. `assign` returns `std.mem.Allocator.Error`.
- Pin gantry 6599037, where a reader is `read(context, scratch, io, path)` and `manifests` names its error sets after their functions; before it, gantry dc53715, where `scan` takes an `io` and hands it to the reader, `Options.diagnostics` replaces `scanWithDiagnostic`, and every public error set is named. A package's `ci/layers.zig` needs no change.
- The hosted gate has tiers: `fast`, `merge` (fast plus the Debug suite on macOS and Windows; pull requests and the merge queue run it) and `release` (the former full matrix). `zig.yml` takes `tier` in place of `full`, and `merge-*` and `release-*` matrices in place of `full-matrix`, `compile-matrix` and `run-matrix`; `zig build plan` takes `--tier` in place of `--full`, and `skip.yml` takes `tier`. The proof artifact is `preflight-merge-<sha>` or `preflight-release-<sha>`, and a main push accepts either for its exact commit.
- Requires Zig 0.17.0. ziglint is pinned at pedronaugusto/ziglint, v0.5.3 ported to 0.17.
- `zig build ci-linux`, its Debian image `src/checks/linux.Dockerfile` and the `container` command are removed; preflight starts no containers.
- Timing keys and record names use Zig 0.17's mode names: `linux-debug`, `windows-safe`, `test-linux-debug-all.ndjson`. Rename the columns of `ci/durations.json` (`-Debug` to `-debug`, `-ReleaseSafe` to `-safe`, `-ReleaseFast` to `-fast`, `-ReleaseSmall` to `-small`).
- Test runs carry no environment from the build, since Zig 0.17 keeps a run's environment in its cached configuration: the runner reads `PREFLIGHT_SHARD` and `PREFLIGHT_TEST_SEED` when it runs, and `preflight_runner_options` carries the recorded durations and the timing record's name. `PREFLIGHT_TIMINGS` and `PREFLIGHT_DURATIONS` are gone; `preflight_order.init` takes the durations' text and `preflight_timings.Recorder.init` the record's name. Test artifacts that share a root module share its runner options and timing record.
- A test runner of its own fails by name when the tests run sharded, at run time rather than when the build is configured.
- Check layers, cycles and entries over the production graph only. Test code sits in no layer: a test file or `test_support` file listed in `ci/layers.zig` fails as "test source in a layer". Remove test files and test-only layers from the table.
- Ownership reads the layer patterns: every production source matches exactly one layer. `required` only names paths that must exist; it no longer has to list every source.
- New structure rules: "production reaches tests" fails a production edge into test code, and "test layers" fails an inline-test import of a higher layer than its file.
- Fail an import in a declaration nothing reaches (no public, exported or comptime member, field, `main` or test leads to it), in test code too.
- Path patterns use gantry's dialect everywhere, including `test_support` and `function_limits`: `*` no longer crosses `/`. Write `src/testing/**` for nested support; that is now the default.
- The structure runner reads `test_support` from the configured `ci/preflight.json`.
- The source checks no longer refuse a production declaration that imports a test file by name; "production reaches tests" replaces it and lets a declaration only tests reach import test code.
- Pin gantry 665538e, where Zig imports in test context are test edges, `check` returns owned `Findings`, a dead import is marked on its reference, and a token rule takes `.tokens = &.{...}` in place of `.token`: owned token rules in `ci/layers.zig` change with it.
- Unused imports are the structure runner's, read from gantry's dead marks, so lint and structure share one reachability: a decl literal (`return .default;`) or `@field(@This(), "name")` now reaches its declaration. They read `imports: unused imports: <file>: @import("<name>")`.
- A test file matched only through a glob layer pattern is in no layer; a literal pattern naming one still fails. An `entries` path that is test code fails, since the entry rule reads only the production graph.
- The structure runner walks the configured `sources` roots, not `src` alone.
- A per-test watchdog of 120 s is on by default. `Config.test_timeout` is a `TestTimeout`: `.default`, `.{ .bound = .{ .limit, .reason } }` or `.{ .off = reason }`; an empty reason fails the build. preflight passes the build runner no `--test-timeout`, and a `test_timeout` in `ci/workflow.json` fails the plan.
- A test artifact with a runner of its own fails the build by name while the watchdog is on or the build is sharded; a single-threaded test build fails while the watchdog is on.
- `addConsumerCheck` takes no `.use_llvm`: Zig 0.17 builds what its own backend could not.
- A test run that carries an environment of the build's (`setEnvironmentVariable`, `getEnvMap`) fails by name: Zig 0.17 keeps the whole environment in the cached configuration, where a later shard, seed or tool path finds it stale. Read such values when the tests run.
- The setup action's `install-zig` input is gone with the containers; it takes `zig-version` (default 0.17.0), which its cache keys carry.
- Timing records carry their `shard`; a test that two shards of one column both recorded fails `zig build profile`. Two test runs with one name get distinct record files.
- Shard by test case, not by named case. `ci/workflow.json` takes `"shards": {"windows": n, "macos": n, "linux": n}` and `"fast_shards": n`; `windows_shards`, `fast_windows_shards`, `shard_jobs`, `fast_linux_shards`, `fast_linux_jobs` and `priority` fail the plan. Each shard job compiles the whole suite once and the test runner runs its share, balanced by `ci/durations.json`. Matrix jobs carry `shard` instead of `cases`, and the runner no longer passes `-Dtest-case`; drop the case options from the package's build.
- The reusable workflow drops the `measured-plan` input and its planning job; the static matrices are complete. The `preflight-full-<sha>` proof artifact holds the refreshed `durations.json` instead of `summary.json`.
- `preflight_order.init` takes the test functions rather than their count, and returns only this shard's indices. The module file is `src/order.zig`.
- The shared runner's `fuzz` is upstream's; it reports a fuzz test only in a build with fuzzing, as upstream's runner does.
- Timing records carry a `key` (`windows-Debug`), and shard timing files end `-2of5.ndjson` rather than with a case name.
- `package-directory` on the reusable workflow: the package a landing releases when the gate runs in another directory. preflight's own caller names the repository's root, since its gate runs its sample, so preflight is released by its own landing like any package.
- `zig build fuzz`: shakedown's continuous fuzzing of the package's `check` properties,
  off the landing path, its corpora and findings outside the repository
  (`-- --limit 50M --sessions 4 --store ~/fuzz`).
- `zig build lint` reports the parsers of untrusted input with no fuzz target, without
  failing: public parser-named functions taking bytes or a reader, and `fuzz.parsers`;
  `fuzz.trusted` leaves one out with its reason.
- The protocol fuzzer of preflight's own suite is a shakedown `check` property.
- `toolchain`, the first job of a hosted run, builds the checks once for Linux, macOS and Windows (`zig build toolchain`) or takes the build that preflight's own run made of the pinned commit (the artifact `toolchain-<commit>`, kept ninety days), and every other job downloads it. A cold job spent four to six minutes compiling the checks, two or three times (the docs filter, the lint, the driver); none does now. The Zig master leg builds its own, since the checks read the configuration of the Zig that built them.
- `addCi` takes `-Dci-checks=<path>`, a preflight built from the same commit, in place of compiling the checks into the consumer's graph; the hosted `run` passes its own path. A local build compiles them as before.
- Every command the gate runs and every source check reports its seconds in the log, the job summary and a record (`phases-<job>.ndjson` in the timings artifact). The merge and release tiers' profile job folds them into `ci/costs.json` beside `ci/durations.json`, in the proof artifact, and the plan balances the cross jobs by them: the longest target first onto the job with the least, a target nobody measured at the mean of the others (90 s with none). `cross_seconds` (200) is the compile each job may hold; `cross_jobs` fixes the count instead.
- The `warm` job: a run on main does a gate job's setup, on four Linux, three Windows and one macOS runner, once a week, so that its caches hold the build runner every `zig build` compiles first (a minute and a half cold, in every job of a new branch) and the package's external tools (relic builds Git: two minutes). A branch restores the caches of main and its own. Zig's own cache is keyed by the CPU model, since the build runner is built for the CPU it runs on and the hosted runners have four or more of them: a cache from another model cost a job the same minute and a half as no cache.
- Family rule sets imported as `preflight_rules` in `ci/layers.zig`: `durability` outside airlock, `shakedown` for test-only imports, and `no_async` for packages whose callers own spawning. The dependency exports them as its `rules` module too. The sample and preflight adopt them.
- `Config.bench`: `zig build bench` builds every program in ReleaseFast under `zig-out/bench` and runs the timed ones one after another with no arguments; `zig build test` runs each once with `--smoke`.
- `ci/layers.zig` `reexports`: a namespace file's imports of the files in its own directory, which layers and cycles do not read.
- `ci/preflight.json` `test_dependencies`: packages only tests may import; an import of one outside test code fails the structure check.
- `zig build deprecations` follows std's deprecations: it rewrites every reference to what the building Zig release deprecated, through std's own aliases and a table per release checked against that std, and lists what needs a person. `-- --write` applies it.
- `Config.test_timeout`: a watchdog in the shared runner fails a test that outlasts it, Io teardown included, with its name, phase and seed.
- `Config.test_log_level`: the `std.log` level tests print at, so a library sets it here rather than writing `std.testing.log_level`.
- `addConsumerCheck` generates and builds the consumer project, replacing each package's `ci/consumer/` build and manifest; the build has a Zig cache of its own; `addCheck` builds, tests and runs a repository check program.
- `zig build profile` folds timing records into `ci/durations.json`, keeping targets a run did not measure.
- preflight gates itself with its own `ci/layers.zig` and lint; `zig build verify` runs them.
- Keep exact exception ledgers shrinking, reject stale debt, check unreachable reasons, debug prints and file case, shuffle tests by seed, and report assertion density.
- Share source checks and fast and full CI gates through Zig alone, with a build helper and a reusable workflow.
- Run fast CI in one stage per host and plan only measured full-tier shards.
- The merge and release tiers run the Debug suite on Linux with Zig master, never blocking; the run's summary reports it.
- `zig build deprecations` moves `@import("builtin")`'s `os`, `cpu`, `abi`, `object_format` and `mode` to `target.*` and `optimize`; replaces a deprecated `std.Build.Step.Run` method that only forwards (`addArtifactArg`, `addDirectoryArg`, `addOutputFileArg` and the rest) with the call it makes; follows std's method aliases (`getLastOrNull` to `last`) on values of a std type, generic types and values a std method returned included; and follows a deprecated decl literal (`Optimize.ReleaseFast` to `.fast`).
- `zig build test -Dtest-filter=...` runs part of preflight's own suite.

### Changed

- The configured-build reader, the hardened checks and the own toolchain gate accept Zig master builds leading to 0.18.0 (`0.18.0-dev.<n>`) beside the 0.17.0 release; any other Zig is refused with a message naming the two. One file, `zig_version.zig`, lists them. The configuration and protocol formats are the same on both today, so the Zig master leg of the hosted gate now runs the Debug suite instead of stopping at `UnsupportedConfigurationVersion`. `zig build facts` and the toolchain record name the Zig that produced them instead of a fixed `0.17.0`.
- Pin gantry 3ce6836 and sweep 394604e, where one path pattern matches a path in half the time: the source checks match `test_files`, `test_support` and `function_limits` patterns that way.
- The structure check compiles each pattern once and matches each path against the test patterns once.
- Each job fetches what its own build asks for, configuring it with the job's arguments, instead of every dependency: a lazy dependency only another job asks for, such as a terminal emulator that builds with exactly one Zig, no longer stops the Zig master leg. The package cache key changes with it.
- The package ships its CHANGELOG, beside the README and LICENSE.
- The README reads in the packages' order: install, usage, design, API, scope, built with, testing, licence.
- The generated matrices pass Zig 0.17's `-Doptimize=debug`, `safe`, `fast` and `small`; regenerate a caller's with `zig build plan`.
- Pins glint 0.2.0, gantry 0.2.0, bay 0.1.0 and shakedown 0.2.0.

### Fixed

- A build with benchmarks configures in a linked git worktree. The benchmarks record the commit, and read the branch's ref from the worktree's own git directory, where git does not keep it, so Zig failed the configuration with `FileSystemFailure`.
- The cross compile validates a helper program that a test names by path (an option of `addOptionPath`) as an object, like every other artifact. It linked the program for the target, which fails where the program links a framework and the host has no SDK for it.
- The hosted gate passes `-Dci-sdk` on a macOS runner only to a build that declares it. A declared job's nested build does not, and Zig refused the option. A build that ends before it has said what it configured reports what it wrote to stderr; the gate named only `TruncatedProtocolFrame`.
- Under `zig build` the test runner no longer writes the seed line on a passing run. Zig 0.17's build runner shows any stderr of a successful run step under `failed command:` (its `Run` step keeps the command it records before spawning), so every package's passing `zig build test` read as failed. A direct run still prints the seed; failures name it. `preflight_order.init` takes `announce`.
- The test runner says which tests called `std.testing.fuzz`, so `zig build test --fuzz`
  finds them: a build learns its fuzz tests from an unfuzzed run first, where the runner
  answered that none was one, and every fuzzing session ended with `no fuzz tests found`.
- Hosted external-tool setup has three attempts, each bounded by a five-minute step timeout, so a hung `apt-get update` cannot consume the whole job. Zig master's step deadlines total less than its job timeout, keeping a hung advisory job from cancelling an otherwise successful run. The master suite uses `test-job-timeout` as a step deadline capped at twenty minutes; blocking job timeouts keep their configured values.
- The format and source checks pass over the `zig-out` and `zig-pkg` directories a build of its own under a checked directory keeps beside its manifest, such as a conformance build's under `conformance/`; a run of that build no longer fails the next lint on a package it fetched.
- A dispatched fast tier compares the branch with `origin/main` from their merge base, not with `HEAD^`: a docs-only last commit no longer skips the gate for the code before it.
- The structure check fails on a source gantry could not read, which gave the graph none of its imports.
- Tests run git without the user's or the system's configuration.
- The full tier's ThreadSanitizer job leaves the source checks to their own job, as every other test job does.
- `catch unreachable` and `std.debug.print` checks skip the configured `test_support`, not always `src/testing/`.

[Unreleased]: https://github.com/pedronaugusto/preflight/commits/main
