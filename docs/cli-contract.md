# CLI contract

The exit-code, `--json`, and stdout/stderr rules every `mutantkit` subcommand
is meant to follow. This is a contract in the sense that CI depends on it —
not aspirational prose. See [docs/json-output-contracts.md](json-output-contracts.md)
for the shape of each `--json` document itself.

## Exit codes

Defined once, in `Sources/CLI/MutantKit.swift`'s `MutantKitExit`, and reused
everywhere rather than improvised per command:

| Code | Name | Meaning |
| --- | --- | --- |
| `0` | `success` | The run completed and its results are trustworthy. A surviving mutant does **not** make this non-zero by default — a survivor is a finding, not a tool failure. |
| `1` | `operationalError` | The tool could not do its job: bad config, unreadable plan, no project found, bad CLI input. |
| `2` | `integrityFailure` | The run happened but its own invariants did not reconcile, so no score was produced. Kept distinct from `operationalError` because the difference matters to whoever reads the CI log — this is "the evidence doesn't add up," not "the tool crashed." |
| `3` | `survivorsFound` | Mutants survived and the caller asked for that to fail the build (e.g. `run --fail-on-survivors`). |
| `4` | `qualityGateFailure` | A trusted report missed an explicit CI mutation-quality threshold (`mutantkit gate`). `gate` with no threshold configured at all is not this: it checks nothing, so it exits `1` and names the flags and `qualityGate` keys to set. |
| `5` | `notFullyVerified` | `mutantkit trust` found no mismatch but could not verify every required check (typically because the plan the report names was not found, or because the report's results were verified by an older verifier version than the current one), so it does not call the report trustworthy. Distinct from `2`, which means a check failed. |
| `6` | `qualificationFailed` | `run --require-schemata` asked for a valid schemata measurement and the run did not deliver one: schemata was not requested, the whole run degraded, no mutation executed through schemata, or more mutations fell back to isolated execution than `--max-unexpected-fallbacks` (default `0`) allows. `buildReceiptUnavailable` and `sharedChunkBuildFailure` fallbacks always fail it. Meant for qualification, benchmarks and acceptance tests; ordinary runs should keep tolerating fallback. |
| `7` | `interrupted` | `run` was stopped by `SIGINT`, `SIGTERM` or `SIGHUP`. Finished mutants are in the checkpoint, a report marked partial was written when any mutant had a result, and the exact resume command was printed. Never `0`: the plan was not fully measured. |
| `8` | `infrastructureDominated` | `run` finished and wrote its reports, but more than 10% of the mutants it attempted (everything except `skipped`) ended as `infrastructureFailure`, so the score describes only the few that reached a test. See [Runs dominated by infrastructure results](#runs-dominated-by-infrastructure-results). |

`MutantKitExit.onFailure` is the one place that maps an uncaught Swift error
to `operationalError` explicitly, so a plain file-I/O or JSON-decode failure
that reaches the top of a command doesn't fall through to
`ArgumentParser`'s own default failure exit code by accident. An error that
already carries a deliberate `ExitCode` (any of the non-zero codes
above) passes through unchanged.

## Runs dominated by infrastructure results

An `infrastructureFailure` result (toolchain, simulator, missing runtime) says nothing about the test
suite, so it is excluded from every score denominator. One stray failure is noise; a run where most
mutants never reached a test is not a measurement, and must not look green. One rule, applied by both
`run` and `gate`:

- **Summary.** Whenever a report has any infrastructure result, the console and CI summaries lead with
  `N of M mutants (P%) ended as infrastructure failures` before the baseline and the scores, flagged as a
  caution when the limit below is exceeded.
- **Limit.** More than 10% of attempted mutants (`skipped` ones are not attempted). Exactly 10% passes.
  The limit is fixed, not configurable.
- **`run`** writes its reports and history as usual, prints the reason on stderr and exits `8`. It is checked
  after integrity (`2`) and `--require-schemata` qualification (`6`), and before `--fail-on-survivors` (`3`).
  Healthy runs and runs at or under the limit keep their exit code.
- **`gate`** fails such a report with an `infrastructureResults` violation (exit `4`), even with no
  thresholds configured, so a green gate never rests on a mostly-unmeasured run.
- **Schemata runtime.** `run` with the `schemata` strategy checks the runtime before any sandbox, build or
  mutant, and exits `1` with the remedy (use a released install, or set the override variable) when it is
  missing or unusable. The `isolated` strategy needs no runtime.

## Passing having checked nothing

A verdict command never reports success for a check that could not fail.

- **`gate`** with no threshold from flags or `mutantkit.yml` exits `1` (`--json`: error code
  `noThresholdsConfigured`) and names `--minimum-tested`, `--minimum-effective`, `--maximum-survivors`,
  `--regression-maximum-drop`, `--new-survivors-maximum` and the `qualityGate` keys. Exit `4` stays
  reserved for a report that missed a threshold.
- **An empty scope** (a plan with no mutations, a report with no results) can be legitimate, for example a
  diff-scoped run that touches no mutable line, so the verdict of `gate` and `verify` is unchanged; each
  writes a warning on stderr that the pass checked nothing. `verify-run` and `trust` already fail a report
  with no results.

## Interrupting `run`

With the default `isolated` execution strategy, `SIGINT` (Ctrl-C), `SIGTERM` and
`SIGHUP` stop `mutantkit run` gracefully instead of killing it:

1. **First signal**: no new mutant is started. Mutants already running finish
   (bounded by the mutant timeout) and are checkpointed as usual.
2. **Second signal**: in-flight work is cancelled; the child process trees are
   terminated through the same path a timeout uses. A mutant cut short this way
   is not checkpointed or reported, so it simply runs again on resume.
3. **Third signal**: the process exits immediately. Nothing is lost: every
   finished mutant was already flushed to the checkpoint.

This holds for both strategies, and for a signal during the baseline. The same signal arriving
again within 1.5 seconds of the one just acted on counts as that same request, not the next
step (a plain `timeout -s TERM N mutantkit run ...` delivers `SIGTERM` to the process and
then to its process group). A different signal, or the same one after that window, escalates
as above; a second Ctrl-C pressed within 1.5 seconds of the first is therefore ignored.

Afterwards `run` writes its usual reports for the mutants that finished, prints
the checkpoint path and the exact command to resume (the command you typed,
without `--no-resume`), and exits with `7`. The report is **partial**:
`report.json` carries an `interruption` object (`signal`, `completedMutants`,
`plannedMutants`), the console and CI-summary reports say "PARTIAL RESULT", and
the report has no score and its integrity record lists the unfinished mutants
as one collapsed planned-mutation-without-result entry, so `gate`, `trust` and `verify-run`
refuse it. Every report format states this as a partial result (no score, how
many planned mutants did not run), never as a broken invariant to fix, and the HTML report styles
it as a warning rather than a failure. The `sonar` and `stryker-json` files have no field that can carry
that statement and an empty one reads as "nothing found", so for an interrupted run they are not written
(a leftover file from an earlier run is removed) and `run` prints a line saying so; the SARIF file carries
it in its invocation notification. A partial run is not recorded to `.mutantkit/history`. A signal that
arrives after the last mutant finished changes nothing: that report is complete.

A signal during the baseline waits for the baseline to finish unless repeated;
the run then stops before starting any mutant. Runs that cannot fingerprint
their inputs (for example outside a git repository) never resume from a
checkpoint, and say so instead of printing a resume command. Such a run, and
any `--no-resume` run, removes the old checkpoint first and exits with an
operational error if it cannot.

The `schemata` strategy does not checkpoint or resume, and says so when the
run starts. Its schemata-scored mutants reuse cached results when the tree is
unchanged, unless `--no-resume` is given; the mutants it runs in isolation as a
fallback are evaluated again every run. It has no graceful stage: the first
signal cancels the run and the exit code is `7`. The partial report holds the
mutants that had finished, none of which is saved for a later run; every other
planned mutant is listed as not run, and there is no score. A signal that
arrives before any mutant had a result to keep (during the shared baseline, say)
records nothing.

## Re-verifying a finished report: `verify-run` and `trust`

Both commands re-run the verifier's checks over a report instead of believing
what it says about itself. They check internal consistency and
re-derivability, not authenticity: the report is still assumed to be the one
the run produced.

```bash
mutantkit verify-run report.json [--plan plan.json] [--evidence <dir>] [--json]
mutantkit trust --report report.json [--plan plan.json] [--evidence <dir>] [--json]
```

- **Tier A** (always): plan identity, source anchors and recorded source evidence, per-result provenance,
  and a recomputation of the integrity block and the score from the results.
  `--plan` supplies the plan the report was produced from; `trust` also looks
  for it next to the report and in the project root, `verify-run` does not.
  Checks that need the plan are "not verifiable" without it.
- **Tier B** (only with an evidence archive, see `evidence.archive` in
  [configuration](configuration.md)): results are re-judged from the raw
  observations the run archived. `--evidence <dir>` selects an archive; by
  default the one the report records is used. Without an archive the checks
  that need raw observations stay "not verifiable".
- A check that cannot be verified is never counted as passed.

| Command | Result | Exit |
| --- | --- | --- |
| `verify-run` | no check failed, every check passed ("Fully verified") | `0` |
| `verify-run` | no check failed, but some could not be verified (`PARTIAL`; `complete: false` in `--json`) | `0` |
| `verify-run` | a check failed ("MISMATCH") | `2` |
| `verify-run` | report, plan or `--evidence` directory unreadable | `1` |
| `trust` | every required check verified and passed (`trustworthy`) | `0` |
| `trust` | a check failed, or the stored integrity did not pass (`mismatch`) | `2` |
| `trust` | nothing failed but a required check could not be verified (`notFullyVerified`) | `5` |

`verify-run` exits `0` for a partial verification, so a script that needs a
full one must read `complete` from `--json` (or the text line `Fully verified`)
rather than the exit code alone. `trust` is the fail-closed one: a report is
`trustworthy` only when every required check was re-verified. A report whose
results were judged by an older MutantKit verifier version than the current
one can never be `trustworthy`: it exits `5` with "produced by an older
verifier", and a fresh run is the way out. The `--json` shapes are in
[json-output-contracts](json-output-contracts.md).

## `clean-legacy-simulator-clones`

With `simulatorPool`, `run` clones simulators and records every clone it creates in a
per-user ownership ledger, so it only ever deletes clones it can prove it made. Clones
left behind by versions that predate the ledger carry no such proof and are no longer
removed automatically. This command is the explicit, opt-in way to clean them.

- **Without `--delete`** it only lists: every simulator named like an old clone
  (`mutantkit-clone-…`) that it would delete, and every one it would leave alone with the
  reason. Nothing is changed.
- **With `--delete`** it deletes exactly the listed candidates: devices with that name
  pattern that are in the `Shutdown` state (re-checked right before each delete) and are not
  recorded by any ledger session, live or abandoned, and not stamped by a still-running
  process.
- **It never deletes** a device that is booted or in any state other than `Shutdown`, a
  device a ledger session records (those are removed by `run` itself), a device whose name
  does not match the pattern, or anything at all when a ledger cannot be read.
- Two cleanups never run at once; the second one fails without deleting anything.

Exit codes: `0` when it listed or deleted without error (including "nothing found");
`1` (`operationalError`) when another cleanup is running, a ledger is unreadable, the
simulator list is unavailable, or a delete failed. Messages go to stderr, the listing to
stdout. It has no `--json` form.

## stdout vs. stderr

**Diagnostics go to stderr. On a `--json` invocation, the `--json` document
is the only thing written to stdout.** An agent parsing `--json` output must
never be handed prose on a path it did not anticipate — this is stated
directly in `Sources/CLI/JSONOutput.swift`'s own doc comment, and is the
reason `JSONOutput.emitError` exists: a command that cannot proceed still
emits exactly one JSON document (a `JSONErrorEnvelope`), not an uncaught
error that prints to stdout or stderr as unstructured text.

Every diagnostic in `Sources/CLI` that is printed before a `throw ExitCode`
goes to stderr; separate developer tools are not part of this contract. Treat
"diagnostics to stderr" as a checked, call-site-verified invariant for this
command's own diagnostics, not just an intended one.

Unstructured stderr diagnostics share one lowercase prefix convention: `warning: ` and `error: ` (written through `StderrDiagnostics`); other lines are plain messages. Earlier builds printed the top-level failure and the run-abort line as `Error: ...`; scripts matching stderr text should match `error:` case-insensitively.

## `--json` vs. `--format agent`

These are two different, orthogonal things:

- **`--json`**: machine-readable JSON, described in
  [docs/json-output-contracts.md](json-output-contracts.md). Every
  `--json`-supporting command checks this flag first; when it is set, no
  other output format applies.
- **`--format agent`**: a *plain-text*, not JSON, terser rendering aimed at
  an LLM reading the command's output directly — available on `fix-plan` and
  `next` only. It exists because the default human-readable text output is
  verbose (headers, spacing, prose framing) in ways that cost tokens without
  adding information an agent needs; `--format agent` strips that framing
  down to the same facts in a denser layout. It is not a JSON encoding and
  is not covered by the schema-version/compatibility rules in
  `docs/json-output-contracts.md`.

Both flags exist on `fix-plan`/`next`; `--json` wins if both would apply
(each command validates `format` — only `nil` or `"agent"` are accepted —
before branching on `json`, and the `json` branch returns before `format` is
ever consulted). `--format` on any other command, or any value other than
`agent`, is rejected as an operational error (JSON-enveloped under `--json`,
printed to stderr otherwise).
