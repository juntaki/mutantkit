#!/usr/bin/env bash
#
# Hermetic test of summarize-gate.sh's verdict contract: a "passed" heading
# is rendered only when the run step's outcome is exactly `success` AND the
# gate result says passed. A failed, cancelled, skipped or unobserved run is
# never summarized as passed, whatever gate-result.json says.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
summarize="$here/summarize-gate.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

PASS_JSON='{"schemaVersion":1,"passed":true,"violations":[]}'
FAIL_JSON='{"schemaVersion":1,"passed":false,"violations":[{"kind":"effectiveScore","detail":"x"}]}'
ERR_JSON='{"schemaVersion":1,"ok":false,"error":{"code":"reportUnreadable","message":"m","remedy":"r"}}'

# case <name> <gate-json|MISSING> <outcome|UNSET> <must-match> <must-not-match>
run_case() {
  local name="$1" json="$2" outcome="$3" want="$4" unwanted="$5"
  local gate="$work/$name.json" out="$work/$name.md"
  : > "$out"
  if [ "$json" = MISSING ]; then rm -f "$gate"; else printf '%s' "$json" > "$gate"; fi
  if [ "$outcome" = UNSET ]; then
    env -u MUTANTKIT_RUN_STEP_OUTCOME GITHUB_STEP_SUMMARY="$out" "$summarize" "$gate"
  else
    MUTANTKIT_RUN_STEP_OUTCOME="$outcome" GITHUB_STEP_SUMMARY="$out" "$summarize" "$gate"
  fi
  if ! grep -q -- "$want" "$out"; then
    echo "FAIL $name: summary lacks '$want'"; sed 's/^/    /' "$out"; failures=$((failures+1)); return
  fi
  if [ -n "$unwanted" ] && grep -qi -- "$unwanted" "$out"; then
    echo "FAIL $name: summary must not contain '$unwanted'"; sed 's/^/    /' "$out"; failures=$((failures+1)); return
  fi
  echo "ok   $name"
}

run_case pass-observed-success   "$PASS_JSON" success ':white_check_mark: Mutation quality gate passed' 'not a pass'
run_case run-failed-gate-passed  "$PASS_JSON" failure 'Mutation run did not succeed' 'quality gate passed'
run_case run-cancelled-gate-ok   "$PASS_JSON" cancelled 'Mutation run did not succeed' 'quality gate passed'
run_case run-skipped-gate-ok     "$PASS_JSON" skipped 'Mutation run did not succeed' 'quality gate passed'
run_case outcome-unobserved      "$PASS_JSON" UNSET 'not verified' 'quality gate passed'
run_case outcome-empty           "$PASS_JSON" "" 'not verified' 'quality gate passed'
run_case run-failed-gate-failed  "$FAIL_JSON" failure 'Mutation run did not succeed' 'quality gate passed'
run_case gate-failed-run-ok      "$FAIL_JSON" success ':x: Mutation quality gate failed' 'quality gate passed'
run_case run-failed-no-gate      MISSING failure 'Mutation run did not succeed' 'quality gate passed'
run_case run-ok-gate-missing     MISSING success 'did not produce a result' 'quality gate passed'
run_case run-ok-gate-malformed   'not json' success 'unreadable output' 'quality gate passed'
run_case run-failed-gate-error   "$ERR_JSON" failure 'operational failure' 'quality gate passed'

if [ "$failures" -ne 0 ]; then echo "$failures case(s) failed"; exit 1; fi
echo "summarize-gate selftest: all cases passed"
