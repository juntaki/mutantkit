#!/usr/bin/env bash
# Self-test for assert-tests-ran.sh: synthetic Swift Testing xunit files, no
# build. Each case states the verdict the helper must reach.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tool="$here/assert-tests-ran.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

# write_results <name> <testcase-xml...>
write_results() {
  local name="$1"; shift
  { echo '<?xml version="1.0" encoding="UTF-8"?><testsuites><testsuite name="TestResults">'
    printf '%s\n' "$@"
    echo '</testsuite></testsuites>'; } > "$work/$name-swift-testing.xml"
}
ok()   { echo "<testcase classname=\"M.$1\" name=\"$2()\" time=\"0.1\" />"; }
skip() { echo "<testcase classname=\"M.$1\" name=\"$2()\"><skipped>gated</skipped></testcase>"; }
bad()  { echo "<testcase classname=\"M.$1\" name=\"$2()\"><failure message=\"x\"/></testcase>"; }

# expect <pass|fail> <description> <name> [suites...]
expect() {
  local want="$1" desc="$2" name="$3"; shift 3
  local got=pass
  "$tool" "$work/$name.xml" "$desc" "$@" > "$work/out.txt" 2>&1 || got=fail
  if [ "$got" = "$want" ]; then
    echo "ok   - $desc"
  else
    echo "FAIL - $desc (wanted $want, got $got)"; sed 's/^/       /' "$work/out.txt"; failures=$((failures + 1))
  fi
}

write_results full "$(ok A a)" "$(ok A b)" "$(ok B c)"
expect pass "all expected suites ran" full A B
expect pass "no expected suites: any executed test passes" full
expect pass "glob matches a suite" full 'A*'

expect fail "missing results file" absent A
write_results empty
expect fail "zero test cases" empty
write_results gated "$(skip A a)" "$(skip A b)"
expect fail "every test skipped (opt-in gate off)" gated A
write_results partial "$(ok A a)" "$(skip B c)"
expect pass "partially skipped suite still executed" partial A
expect fail "expected suite fully skipped while another ran" partial A B
expect fail "expected suite absent while another ran" partial A Z
write_results broken "$(ok A a)" "$(bad A b)"
expect fail "a failing test case" broken A
echo '<not xml' > "$work/garbled-swift-testing.xml"
expect fail "unparsable results" garbled A

[ "$failures" -eq 0 ] || { echo "$failures case(s) failed"; exit 1; }
echo "assert-tests-ran selftest: all cases ok"
