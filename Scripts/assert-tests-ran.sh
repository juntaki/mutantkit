#!/usr/bin/env bash
# `swift test --filter <pattern>` exits 0 and reports "passed" even when the
# filter matched zero tests, and a suite gated by `.enabled(if:)` (for example
# on MUTANTKIT_ACCEPTANCE) is reported as skipped, not failed. A typo'd or
# renamed filter, a missing opt-in environment variable, or a suite that fell
# out of the filter would otherwise produce a silently green job that
# validated nothing.
#
# Usage: assert-tests-ran.sh <xunit-base> <description> [suite-glob ...]
#
# `<xunit-base>` is the path passed to `swift test --xunit-output`; SwiftPM
# writes the Swift Testing results next to it as `<base>-swift-testing.xml`
# (the XCTest half is written only in parallel mode, so it is not read).
# Fails closed unless that file parses and
#   - at least one test case actually executed (was not skipped), and
#   - no test case failed or errored, and
#   - every named suite (matched against the suite's own type name, glob
#     allowed) executed at least one test case.
# A missing file, an unparsable file and zero executed tests are all failures.
set -euo pipefail

if [ "$#" -lt 2 ]; then
  echo "usage: assert-tests-ran.sh <xunit-base> <description> [suite-glob ...]" >&2
  exit 2
fi
base="$1"
description="$2"
shift 2

exec python3 -I - "$base" "$description" "$@" <<'PY'
import fnmatch
import os
import sys
import xml.etree.ElementTree as ET

base, description, *expected = sys.argv[1:]
if base.endswith(".xml"):
    base = base[: -len(".xml")]
path = base + "-swift-testing.xml"


def fail(message):
    print("::error::%s: %s" % (description, message))
    sys.exit(1)


if not os.path.isfile(path):
    fail("expected structured results '%s' do not exist -- cannot confirm any test ran" % path)
try:
    root = ET.parse(path).getroot()
except ET.ParseError as error:
    fail("structured results '%s' are unreadable (%s)" % (path, error))

ran = {}
skipped = {}
problems = []
for case in root.iter("testcase"):
    suite = (case.get("classname") or "").rsplit(".", 1)[-1]
    name = case.get("name") or "?"
    if case.find("failure") is not None or case.find("error") is not None:
        problems.append("%s.%s" % (suite, name))
    if case.find("skipped") is not None:
        skipped[suite] = skipped.get(suite, 0) + 1
    else:
        ran[suite] = ran.get(suite, 0) + 1

if problems:
    fail("%d test case(s) failed: %s" % (len(problems), ", ".join(sorted(problems)[:10])))
total = sum(ran.values())
if total == 0:
    fail("no test case executed (%d skipped) -- a filter, opt-in gate or classifier error must fail CI, not silently pass" % sum(skipped.values()))
for pattern in expected:
    if not any(fnmatch.fnmatchcase(suite, pattern) for suite in ran):
        detail = "all %d of its test(s) were skipped" % sum(
            count for suite, count in skipped.items() if fnmatch.fnmatchcase(suite, pattern)
        )
        if not any(fnmatch.fnmatchcase(suite, pattern) for suite in skipped):
            detail = "it does not appear in the results at all"
        fail("expected suite '%s' did not execute: %s" % (pattern, detail))

print("assert-tests-ran: %s ran %d test(s) in %d suite(s)%s -- OK" % (
    description, total, len(ran), " (expected: %s)" % ", ".join(expected) if expected else ""))
PY
