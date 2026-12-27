# The plan file

`ci/plan.json` says what a package's hosted workflow runs, for whoever reads it from outside:
which jobs each tier has, which of them are the same work in another tier, how many runners a run
holds at once, and the artifact by which a run says it was green. bay reads it at a commit to know
which runs prove a release; a dashboard or another release tool can too.

`preflight generate` writes it with the caller, from the plan the caller is made from, and the
lint and the gate refuse a file that is not that plan. It is committed. It is in the package's own
`ci/`, whatever repository directory that is, and the workflow it names is in the repository's
`.github/workflows`. The file of this repository, [ci/plan.json](../ci/plan.json), is the plan of
[the sample](../sample), and an example of the format.

preflight's caller is one way to run what it says. A package with another CI writes the file
itself, by this page, and a reader takes it the same.

## Version

`schema_version` is `1`. It is raised when a field is taken away or changes what it means. A
field added keeps it, so a reader passes over fields it does not know, and refuses a
`schema_version` it does not.

## The file

```json
{
  "schema_version": 1,
  "workflow": "ci.yml",
  "proof": "preflight-{tier}-{commit}",
  "tiers": [
    {
      "name": "release",
      "dispatch": true,
      "at_once": {
        "jobs": 13,
        "macos": 1
      },
      "jobs": [
        {
          "name": "source checks",
          "os": "ubuntu-latest",
          "work": "b759bfdaa21f7bb858547440e762871e8e012f402c5433cd1469ee52f7d0f4e0"
        }
      ]
    }
  ]
}
```

Every field is there, and none is `null`.

- `schema_version`: a whole number.
- `workflow`: the workflow's file name, in the repository's `.github/workflows`. The tiers are
  runs of it.
- `proof`: the name of the artifact a green run of a tier leaves, kept by GitHub for the
  repository. `{tier}` stands for a tier's `name` and `{commit}` for the full commit the run
  tested, in lowercase hex; no other field stands in it. A commit with that artifact, uploaded by
  a run of the repository's own code at that commit, passed the tier whole. A red run leaves none.
- `tiers`: each tier whose green run proves something of a commit, its `name` unlike any other's.
  preflight writes `ci`, `release` and `nightly`, in that order. A tier with no job has an empty
  `jobs`. The dispatched fuzz run leaves no proof and is not listed.

Of a tier:

- `name`: what `{tier}` is in `proof`.
- `dispatch`: whether the workflow runs the tier when it is dispatched (`workflow_dispatch`) with
  the input `tier` set to its `name`. `false` for a tier only a push or a schedule runs.
- `at_once`: the most runners a run of the tier holds at the same time for its `jobs`: `jobs` on
  every system, `macos` those of them that are Macs. It is less than the count of `jobs` where
  some wait for others: compiles that run apart end before the suites that take them begin. The
  short jobs the workflow runs before and after them, the toolchain's build and the proof's
  upload, are not counted, nor is the nightly's Zig master job, which proves nothing: a reader that
  shares out an account's runners keeps one more for them.
- `jobs`: each job, in the order of the workflow's matrices.

Of a job:

- `name`: as the run shows it, after the name of the calling job (`gate / source checks`). One
  shard of a suite is a job of its own, named for it.
- `os`: the runner's label (`runs-on`).
- `work`: what the job does, as 64 lowercase hex digits. Two jobs with one `work` do the same
  thing, in whichever tier, so at one commit one of them green is the other green.

## `work`

A reader compares `work` and never needs to make it. preflight's is the SHA-256 of these bytes:

1. what the job is: `compile` (a suite's compile apart), `compiled` (what starts once every
   compile has ended) or `gate` (every other, in whichever matrix it is),
2. one space,
3. the job's entry in that matrix less its `name`, `job_timeout` and `cache_key`, as canonical
   JSON (RFC 8785).

So the same step with the same arguments, machine, Zig and folded steps has one `work`, whatever
the job is called and however long it is given. The release tier's source checks, which run at the
release bar, have another than the ci tier's of the same name. A shard's `work` is that shard's
alone.

Another CI that writes the file makes `work` however it likes, as long as equal means the same
work.
