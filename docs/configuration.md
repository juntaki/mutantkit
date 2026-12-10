# Configuration reference

Full `mutantkit.yml` field reference. See the [README](../README.md) for a
short example and for how a config is discovered (`setup`/`init` write one
for you). See [Execution](execution.md) for `execution.profile` and the
recommended production tuning.

The example below is a hand-maintained reference showing every field with
its default or a representative value; `Sources/CLI/ConfigurationLoader
.swift`'s own `template(for:)` is the actual generator `setup`/`init` run,
and can drift from this example independently (each is maintained by
hand — there is no test comparing them field-for-field). If a field looks
present in one but not the other, that is worth double-checking against
the source of truth, `Sources/MutationModel/Configuration.swift`, rather
than assuming either document is complete.

```yaml
version: 1

project:
  kind: auto                 # or swiftPackageMacOS | swiftPackageApple | xcodeProject | xcodeWorkspace
  scheme: App
  destination: platform=iOS Simulator,name=<device name>   # must match an installed simulator

sources:
  include: [Sources/**]
  exclude: ["**/Generated/**", "**/*Mock.swift"]

tests:
  # Xcode projects may also list `Target/Class` or `Target/Class/method` (as for
  # `-only-testing:`). For Swift Testing, name the suite types (`Outer/Inner` when
  # nested), not `@Suite` display names. An entry matching no test skips per-test coverage with a warning.
  targets: [AppTests]
  # Swift packages only. Off by default. SwiftPM writes the XCTest half of its
  # structured report only in parallel mode, so every ordinary test run (the
  # baseline, each mutant, retests and controls) asks for parallel mode with a
  # single XCTest worker (`--parallel --num-workers 1`): XCTests still run one
  # at a time, and the report names each XCTest that failed. In that mode each
  # XCTest runs in its own process, so a test that only passes after another
  # test left state behind fails, in the baseline as well. Coverage
  # measurement runs get neither flag.
  # An exit 1 that leaves no report naming any test (the test process ended
  # before either framework wrote its report) is an infrastructure failure,
  # not a kill.
  # Turning this on runs XCTests concurrently (SwiftPM's default worker count).
  # That is a real trade: a suite that is not parallel-safe flakes, and a flaky
  # failure during a mutant's run is recorded as that mutant being killed —
  # silently inflating the score. Only enable it if `swift test --parallel`
  # already passes reliably.
  parallel: false

operators:
  profile: default           # default | stronger | all  (legacy: conservative | experimental)

execution:
  strategy: isolated
  # `auto` (half the core count; one per eight cores for `strategy: schemata`, whose chunk
  # builds stop scaling with `-j` early: measured on 16 cores, 2 workers were 22% faster
  # than 1, 14% faster than 4, 35% faster than 8) for a host-only SwiftPM package. For an
  # Xcode project/workspace or an Apple-platform SwiftPM package — anything
  # that leases a real Simulator — `init` writes `2` explicitly instead: see
  # "Recommended production profile" in docs/execution.md for why.
  workers: auto
  budget:
    # Applied by `plan`. `run` also applies it to a plan holding more mutants
    # that no budget has cut yet; `run --max-mutants` applies to any plan. From
    # a plan no budget has cut, `run` picks what `plan` would pick; from a
    # budgeted one it picks among that plan's mutants. The rest are recorded as
    # `budgetExceeded` skips, the score is partial and the plan that ran is
    # saved as `.mutantkit/plan-<workUnitID>.json`. A shard narrowed this way
    # cannot be merged: set the limit on `plan` instead.
    maxMutants: 50
  # Off by default. When on, a mutant that looks killed is re-run once before
  # the verdict is trusted; if the second run does not fail the same way, it is
  # reported `flaky` and excluded from the score instead of silently inflating
  # it. Doubles the test invocation for every mutant that looks killed, which is
  # the common case in a well-tested project — real cost for a suite you already
  # suspect of flaking under `tests.parallel`. A kill whose retest reproduces the
  # failure is also checked against the unmutated build: the same tests must
  # pass there, otherwise the failure is not shown to come from the mutation
  # and the kill is not counted. That control run is shared by kills with the
  # same test selection, so it adds one run per distinct selection, not one per
  # kill.
  # The default stays false. A measured limit of turning it on: the
  # unmutated control runs in a clone of the built products, so a test that
  # reaches a built binary through a path relative to the original products
  # directory fails in the clone; if it is among the tests that caught the
  # mutant, a genuine kill is demoted to `flaky`. That direction is safe (a
  # kill is lost, never invented).
  retestKilledMutants: false
  # On by default. A mutant whose test run crashes, or times out, is re-run
  # once before the verdict is trusted, the same "prove it reproduces"
  # discipline retestKilledMutants applies to an ordinary failure — a crash
  # or hang is exactly as easy to mistake for a real kill from one
  # observation as an assertion failure is. Real re-run cost on every crash/
  # timeout, same trade-off as retestKilledMutants above.
  confirmCrashKills: true
  confirmTimedOutMutants: true
  # Narrows each mutant's test run to only the tests that cover its mutated
  # line, measured once against the unmutated baseline. A mutant on a line no
  # test reaches is `noCoverage` without ever being built. Without it, nothing
  # is classified `noCoverage`: such a mutant runs against the whole suite and
  # is reported as `survived`. The single largest
  # speedup available before touching incrementalBuild/simulatorPool below —
  # cached against an unchanged source tree, test suite, scheme, test targets
  # and toolchain, and reused across runs that differ in anything else
  # (strategy, budget, operators, timeouts, reports), since none of those
  # changes what the unmutated baseline measures.
  #
  # Measuring it means running every test once on its own, which is the most
  # expensive thing a baseline does — on a large suite it can exceed the
  # mutant run itself. The run says which of the two it is doing before it
  # starts ("coverage cache: hit" / "coverage cache: miss — ..."), and reports
  # live progress with an ETA while measuring:
  #
  #   per-test coverage [128/647] 20% — elapsed 19m34s, ETA ~79m12s
  #
  # A test that cannot be proven in isolation (order-dependent, crashed,
  # timed out) is retried once, and if it still cannot be proven it is simply
  # included in every mutant's selection instead — the rest of the
  # measurement is kept and cached. When that happens the run says so, on
  # stderr and in `report.json`'s `operationalIssues`, and no mutant is
  # classified `noCoverage` from that map.
  selectCoveringTests: true
  # Swift packages (macOS) only. How many runs of the one-time per-test
  # measurement above may be in flight at once (1 to 256). Unset, it is half the
  # host's active processors, at least 1 and at most 8. Set or unset, the count is
  # lowered when the open-file limit cannot carry it (about 44 descriptors per
  # run, after 80 for mutantkit itself; the run says so on stderr). Each extra
  # run works on its own clone of the build products, so runs never share
  # coverage output, and the attribution has the same shape as the serial
  # one. Measured on the mutantkit package (3245 tests, 4 workers): 14m53s
  # became 4m38s. The trade is load: a test that depends on timing can fail
  # under it, and a test that still cannot be proven after its retry is
  # included in every mutant's selection, so a higher number can make the
  # later mutant runs slower, never wrong.
  # coverageWorkers: 4
  #
  # Job budget: mutantkit gives every `swift build`, `swift test` and
  # `xcodebuild build-for-testing` it launches an explicit job count (`-j` /
  # `-jobs`) instead of letting each take every core. The total is the host's
  # core count, divided by `workers` for the builds of mutants (at least 1
  # each). So `workers: 4` on 8 cores gives each build `-j 2`. A phase that runs fewer
  # builds at once than there are workers (the baseline, a hybrid run's isolated fallbacks,
  # fewer chunks than workers) divides the cores by that number instead. The one
  # instrumented coverage build is the only compile of its phase (the
  # `coverageWorkers` slots just clone and run it), so it gets every core.
  # There is no separate setting: lower `workers` to use fewer cores.
  # Test processes are unaffected (`-j` only sizes builds). The budget
  # in effect is recorded as `jobBudget` in `run-manifest-<id>.json`. It never
  # changes a verdict.
  # Reuses one persistent, incrementally-recompiled sandbox per worker across
  # its mutants instead of a fresh build for each — real Swift incremental
  # compilation savings on a project with more than a handful of mutants.
  incrementalBuild: true
  # Off by default. Routes every isolated-backend SwiftPM sandbox's Clang/
  # Swift module cache (system frameworks only, never project code) to one
  # external directory shared across sandboxes instead of each rebuilding
  # its own — a speedup on cold system-framework compilation with Xcode 26
  # and earlier, wiped and rebuilt fresh at the start of every process. Not
  # expected to help on Xcode 27, where SwiftPM no longer stores module files
  # in this cache. Not safe to combine with
  # concurrent `mutantkit run`s against the same project on different
  # destinations — see `ExecutionSettings.sharedModuleCache`'s doc comment.
  # sharedModuleCache: true
  # Provisions one real simulator clone per worker (`simctl clone`) so
  # `workers > 1` genuinely parallelizes test execution across distinct
  # devices, instead of every worker serializing on one shared destination.
  # Xcode project/workspace and Apple-platform SwiftPM only — no effect for a
  # host-only macOS package. See "Recommended production profile" in
  # docs/execution.md.
  simulatorPool: true
  # An older way to amortize the fixed simulator install/launch cost: merges
  # several mutants' test runs into one xcodebuild invocation instead of one
  # per mutant. Requires selectCoveringTests and an Xcode project or
  # workspace destination. Measured on a large iOS app, `simulatorPool: true`
  # with `workers: 2` was faster than this at the same scale (see
  # docs/execution.md) — kept available since it does not require
  # provisioning extra simulator clones, which some CI runners restrict.
  # Mutually exclusive in practice: `simulatorPool` has no effect once
  # `testBatchSize` is set, since a batch already shares one lane.
  # testBatchSize: 10

timeouts:
  # How long the unmutated baseline (dry-run) may take before it's treated
  # as hung, not merely slow. 10 minutes by default.
  baseline: 10m
  mutant:
    strategy: adaptive      # baseline × multiplier + overheadAllowance
    multiplier: 3
    overheadAllowance: 60s
    minimum: 30s
    maximum: 5m

reports: [console, xcode, stryker-json, html]

# Off by default. When on, a run also writes the full observations behind
# each result it evaluated to `.mutantkit/evidence/<run-id>/`, so `mutantkit
# verify-run` and `mutantkit trust` can re-run the verifier offline instead of
# trusting the report's own outcomes. What is archived, per mutant: the
# command records of its build and test runs (executable, arguments, the
# ABSOLUTE working directory, the environment variables the tool itself set,
# exit codes), the paths of the result artifacts, the source diff and file
# hashes, and the diagnoses. These can reveal machine-local paths and project
# source, so the directories are created owner-only (0700) and the files 0600.
# `mutantkit init` does not add a `.gitignore` entry: ignore `.mutantkit/`
# yourself, and do not share an archive without reviewing it. Command
# records only ever carry environment variables the tool itself set (today
# none), already redacted; the archive stores them as recorded.
# The archive can be large and never changes a verdict or a score. Results
# resumed from a checkpoint or served from the cache have no observations in
# this run and stay "not verifiable".
# Archives accumulate: each run with `archive: true` adds a new directory
# under `.mutantkit/evidence/` and nothing removes it by default (there is no
# `clean` command; delete directories by hand if you prefer). `keep: N`
# prunes after a run writes its own archive, leaving the newest N (the run's
# own included); unset keeps every archive. Pruning counts and removes only
# sealed archives (those with a readable manifest), ordered by the seal time the
# manifest records. An archive whose run died unsealed is removed once the OS
# proves it is abandoned. An archive still being written is always kept. A
# legacy archive (written before run state was recorded, so of unknown age and
# liveness) is kept and named in an operational issue of the run's report, so
# more than N directories can remain; `pruneLegacy: true` (needs `keep`)
# removes them instead. Set it only when no other run is writing to that
# evidence directory. A report whose archive was pruned goes back to Tier A.
# If archive writes fail, the run reports one operational issue with a count
# and warns on stderr once; retention failures are reported the same way.
# evidence:
#   archive: true
#   keep: 10
#   pruneLegacy: false
```

`overheadAllowance` is additive for a reason. The baseline measures a suite
that *passes*; a mutant that gets killed makes it *fail*, and failing costs
extra fixed time — xcodebuild collects diagnostics and finishes writing the
result bundle. That cost does not shrink with the suite, so on a small suite
a pure multiplier under-budgets exactly the mutants that were about to be
killed, reporting them as `timedOut` and dropping them from the score
entirely. Budget generously: a `timedOut` should mean "this mutant hangs",
not "the limit was tight", because the result cannot tell you which.

Precedence: CLI > project config > environment > defaults, with no
exception for any field, `operators.profile` included: an environment
override is only consulted for a value the project config file left
unset, no matter how it compares to that field's own built-in default.

**An environment override this tool recognizes fails closed if its value
cannot be interpreted.** `MUTANTKIT_WORKERS=abc` or an unrecognized
`MUTANTKIT_OPERATOR_PROFILE` value refuses to run rather than silently
falling back to the config file's or the built-in default — the same
"fail loud, not quiet" contract a malformed `mutantkit.yml` itself
already gets.

**An explicit `null` on a list or scalar key is an error.** `exclude:` with
every entry commented out, `parallel: ~` or `reports:` left empty is YAML
`null`, and the loader rejects it instead of quietly using the default: omit
the key to get the default. Only keys documented as optional (such as
`project.scheme` or `execution.budget.maxMutants`) accept `null`, meaning "unset";
a whole section left empty (`execution:`) still means its defaults.

## Configuration versioning

`version` (top of the file) identifies the shape of `mutantkit.yml` itself,
separately from the tool's own release version. It defaults to `1` when
omitted, so every config written before this field existed is still valid.

**A version mismatch fails closed.** If a config ever declares a `version`
this build does not recognize, loading it is refused with an error naming
the file, the version found, and the version expected — the run does not
proceed with a guess at what the file meant.

**There is currently no automatic migration between config versions**,
because there has only ever been one: version 1 has not changed shape since
it was introduced, so there is nothing to migrate *to* yet. This is a
deliberate decision, not an oversight — building a migrator ahead of an
actual format change would mean writing conversion logic against a target
that does not exist and cannot be tested against a real old file. If an
incompatible version 2 ever ships, a real migrator (and a documented upgrade
path) will be built at that point, against the actual difference between
the two versions.

`mutantkit migrate --from-muter` (see [Coming from Muter](#coming-from-muter)
below) is unrelated to this: it imports a *Muter* config, which has no
version concept of its own, into a fresh MutantKit config. The file it
writes is stamped with `version: 1` explicitly, and its report says so —
distinguishing a tool-authored file with a known, deliberate version from a
hand-written one that reaches the same default implicitly.

**An unrecognized *key*, at any level, is rejected.** A typo (`workerz`
instead of `workers`, say) or a leftover key from a hand-edited file fails
the load with an error naming the key and the section it appeared in, and
listing the keys that section allows. A key written twice in one mapping is
rejected as well. The allowed keys are exactly those in the JSON Schema this
project publishes (`mutantkit config --schema`); the user-chosen keys of
`execution.budget.weight` are the one open map. Renaming or
removing a key *within* `version: 1` (the only precedent so far:
`execution.budget`'s old `sampling`/`stratifyWithinOperatorBy` keys) is
handled case by case with an explicit, named error pointing at the
replacement — not a silent version bump and not silent reinterpretation.

## Coming from Muter

```bash
mutantkit migrate --from-muter muter.conf.yml
```

The importer reports every field it translated, every field it dropped, and
why. It does not silently discard settings it cannot carry.

**MutantKit does not aim for behavioural compatibility with Muter, and will
not reproduce its mutation scores.** MutantKit requires explicit
application/execution evidence before scoring, while Muter uses a different
scoring and evidence model. The resulting scores are therefore not directly
comparable — expect different numbers. That difference is deliberate: see
[What makes this one different](../README.md#what-makes-this-one-different).
