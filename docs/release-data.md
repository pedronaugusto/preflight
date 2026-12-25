# A release's data

Each release of a package that develops on preflight carries, beside its notes, up to three
files at fixed names, for whoever reads releases: a catalogue, a site, a tool. They are the
GitHub Release's assets, so each is at

```
https://github.com/<owner>/<repo>/releases/download/v<version>/<file>
https://github.com/<owner>/<repo>/releases/latest/download/<file>
```

| File | What it is | Made by |
| --- | --- | --- |
| `site.json` | What the package is: name, version, license, pins, systems, modules | the source checks job (`ci-api-docs`) |
| `api-docs.tar.gz` | Each module's API docs, as Zig's autodoc emits them | the same job; none for a package that exports no module |
| `coverage.json` | Lines and branches the tests ran, in total and per file | the nightly's coverage leg |

The release run's source checks leave the first two as the run's `release-<file>` artifacts,
each a zip of the one file, and so does a nightly, which runs every release-only job; only a
nightly leaves `coverage.json`. `bay release` attaches each `release-<file>` artifact of the
release's proving runs as `<file>`. So a release whose proofs include a nightly carries all
three, and one proved by its release run alone carries `site.json` and the docs.

A package whose jobs run in another directory (`generate --working-directory`) has its own
`site.json` and docs, and no `coverage.json`: the tests measured are the other directory's.

The schema is `src/checks/release/data.zig`'s types; this page describes them for readers.

The package's GitHub Pages site holds the same files at its root: the `site.json` its docs
came with (the release run's own, or the latest release's on a nightly) and the nightly's
`coverage.json`, as they are. A file that does not read as this schema fails the pages job.

## Versions

Every file has `schema_version`, now `1`. It grows only when a field is taken away or changes
what it means. A field added keeps the version, and a reader ignores fields it does not know.
A field that is absent means the package does not say it; a reader never sees `null`.

## `site.json`

```json
{
  "schema_version": 1,
  "name": "warp",
  "description": "Compression, one call each way.",
  "version": "0.5.1",
  "minimum_zig_version": "0.17.1",
  "license": "MIT",
  "repository": "https://github.com/pedronaugusto/warp",
  "category": "compression",
  "dependencies": [
    {"name": "aegis", "development": false, "version": "0.5.0",
     "url": "git+https://github.com/pedronaugusto/aegis?ref=v0.5.0", "ref": "f52eabe..."},
    {"name": "preflight", "development": true, "version": "0.21.0",
     "url": "git+https://github.com/pedronaugusto/preflight?ref=v0.21.0", "ref": "6600e60..."}
  ],
  "systems": [
    {"name": "x86_64-linux", "runner": "ubuntu-latest"},
    {"name": "riscv64-linux", "runner": "riscv64 Linux's kernel under QEMU, on ubuntu-latest"}
  ],
  "modules": [{"name": "warp", "docs": "warp/"}],
  "docs": "api-docs.tar.gz",
  "released": "2026-12-20",
  "commit": "<the commit the run built>",
  "notes": "https://github.com/pedronaugusto/warp/releases/tag/v0.5.1"
}
```

- `name`, `version`, `minimum_zig_version`: build.zig.zon's.
- `description`, `category`, `license`: the package's own words, `site` in
  `ci/preflight.json` (below). `license` is an SPDX expression, `NOASSERTION` where the
  package names none. Nothing is read from the README or the LICENSE file.
- `repository`: the repository's page, from the run.
- `dependencies`: build.zig.zon's `.dependencies`, then its `.dev_dependencies`, then its
  `.tools`, each in the order written. `development` is true for one of the last two, which a
  consumer never fetches. `version` is the version its package hash names; `url` is where it is
  fetched from, up to the `#`; `ref` is what follows the `#`, a commit. A path dependency has
  `path` in their place. `.overrides` names no dependency and is not listed.
- `systems`: each system the package runs on, `<arch>-<os>`, as `systems` in
  `ci/workflow.json` names them (every system preflight proves but x86_64-macos where it names
  none), with where the release's runs ran its suites: the hosted runner, or the kernel and
  the runner under it. A release's runs passed every one.
- `modules`: each module the package exports (`b.addModule`), by name, and its directory in
  the docs' archive. Empty for a package that exports none, a program's.
- `docs`: the docs' archive, `api-docs.tar.gz`, beside this file in the Release. Absent for a
  package that exports no module: it has no docs, and its Release holds no archive.
- `released`: the date CHANGELOG.md's section for `version` gives, `## [0.5.1] - 2026-12-20`;
  absent where it gives none.
- `commit`: the commit the run built.
- `notes`: the Release's page, which holds its notes.

A package says what it is in `ci/preflight.json`:

```json
{"site": {"description": "Compression, one call each way.", "category": "compression", "license": "MIT"}}
```

Each of the three keys is optional and one line of text. Any other key, an empty value or a
value of more than one line is refused by the lint, by name.

## `api-docs.tar.gz`

A gzip tar of `index.html`, naming the modules, and each module's autodoc under `<module>/`,
Zig's viewer as Zig emits it (`index.html`, `main.js` and `main.wasm`) and the sources it reads,
`sources.tar`, as preflight writes them. A nightly's Pages site takes its docs from the latest
release's archive.

`sources.tar` holds the files the module's docs reach: its root file first, which the viewer opens
on, then each it imports, and those of the package's other modules it imports, each at
`<module>/<path in the package>` and once. Every one is a file git tracks: a module whose docs
would publish another is refused, by its name and the file's. Zig's standard library and the
package's dependencies are not in it. The viewer needs neither: a type of theirs is shown by its
name, without a link, and a declaration that re-exports one shows its value and not its docs.

## `coverage.json`

```json
{
  "schema_version": 1,
  "commit": "<the commit the nightly measured>",
  "date": "2026-12-20",
  "totals": {"lines": {"covered": 9120, "total": 11034}, "branches": {"covered": 6233, "total": 8410}},
  "files": [
    {"path": "src/warp.zig", "lines": {"covered": 812, "total": 901}, "branches": {"covered": 510, "total": 602}}
  ]
}
```

- `date`: the day the nightly measured, UTC.
- `totals` and each of `files`, in path order: lines and branches, each `covered` of `total`.
  Functions are not measured; a later schema version adds them.
