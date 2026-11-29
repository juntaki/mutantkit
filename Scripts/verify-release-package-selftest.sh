#!/usr/bin/env bash
# Self-test for verify-release-package.sh: builds a tiny synthetic package
# (real Mach-O archives via clang/libtool, a stub `mutantkit`) and requires
# the verifier to accept it and to reject each single corruption. macOS only.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/.." && pwd)"
tool="$here/verify-release-package.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
VERSION="9.9.9-selftest"
COMMIT="0123456789abcdef0123456789abcdef01234567"

echo 'int f(void){return 0;}' > "$work/f.c"
clang -c -arch arm64 "$work/f.c" -o "$work/arm64.o"
clang -c -arch arm64 -arch x86_64 "$work/f.c" -o "$work/fat.o"

# make_pkg <dir>: a package that must verify.
make_pkg() {
  local p="$1" s="$1/lib/mutantkit/schemata"
  mkdir -p "$s/macosx" "$s/iphonesimulator"
  printf '#!/bin/sh\necho "mutantkit %s"\necho "commit: %s"\n' "$VERSION" "$COMMIT" > "$p/mutantkit"
  chmod +x "$p/mutantkit"; echo license > "$p/LICENSE"
  libtool -static -o "$s/macosx/libMutantKitSchemataRuntime.a" "$work/arm64.o" 2>/dev/null
  libtool -static -o "$s/iphonesimulator/libMutantKitSchemataRuntime.a" "$work/fat.o" 2>/dev/null
  local abi schema msha ssha
  abi="$(grep -Eo '#define +MUTANTKIT_V3_RUNTIME_ABI_VERSION +[0-9]+' "$repo/Sources/MutantKitSchemataRuntimeC/include/mutantkit_protocol_v3.h" | grep -Eo '[0-9]+$')"
  schema="$(grep -Eo 'static let supportedSchemaVersion = [0-9]+' "$repo/Sources/AppleBuildAdapters/SchemataRuntimeManifest.swift" | grep -Eo '[0-9]+$')"
  msha="$(shasum -a 256 "$s/macosx/libMutantKitSchemataRuntime.a" | awk '{print $1}')"
  ssha="$(shasum -a 256 "$s/iphonesimulator/libMutantKitSchemataRuntime.a" | awk '{print $1}')"
  cat > "$s/manifest.json" <<JSON
{"schemaVersion":$schema,"runtimeABIVersion":$abi,"archives":[
{"platform":"macosx","path":"macosx/libMutantKitSchemataRuntime.a","sha256":"$msha","architectures":["arm64"]},
{"platform":"iphonesimulator","path":"iphonesimulator/libMutantKitSchemataRuntime.a","sha256":"$ssha","architectures":["arm64","x86_64"]}]}
JSON
}

# expect <pass|fail> <description> <mutation-command run inside the package dir> [expected-substring]
n=0
expect() {
  local want="$1" desc="$2" mutate="$3" needle="${4:-}" got=pass p
  n=$((n + 1)); p="$work/pkg$n"; mkdir -p "$p"; make_pkg "$p"
  (cd "$p" && eval "$mutate")
  "$tool" "$p" "$VERSION" "$COMMIT" "$repo" > "$work/out.txt" 2>&1 || got=fail
  if [ "$got" = "$want" ] && { [ -z "$needle" ] || grep -qF -- "$needle" "$work/out.txt"; }; then
    echo "ok   - $desc"
  else
    echo "FAIL - $desc (wanted $want${needle:+ with '$needle'}, got $got)"; sed 's/^/       /' "$work/out.txt"; failures=$((failures + 1))
  fi
}

S=lib/mutantkit/schemata
expect pass "well-formed package" ':'
expect fail "wrong archive digest in manifest" \
  "sed -i '' 's/\"sha256\":\"[0-9a-f]\{4\}/\"sha256\":\"0000/' $S/manifest.json" "digest mismatch"
expect fail "archive bytes changed after manifest was written" \
  "printf x >> $S/macosx/libMutantKitSchemataRuntime.a" "digest mismatch"
expect fail "manifest architectures disagree with lipo" \
  "sed -i '' 's/\"architectures\":\[\"arm64\"\]/\"architectures\":[\"arm64\",\"x86_64\"]/' $S/manifest.json" "lipo reports"
expect fail "extra file in package" "echo x > stray.txt" "allowlist"
expect fail "missing archive" "rm $S/iphonesimulator/libMutantKitSchemataRuntime.a" "allowlist"
expect fail "wrong version" \
  "printf '#!/bin/sh\necho \"mutantkit 1.0.0\"\necho \"commit: $COMMIT\"\n' > mutantkit" "--version line"
expect fail "wrong commit" \
  "printf '#!/bin/sh\necho \"mutantkit $VERSION\"\necho \"commit: (development build)\"\n' > mutantkit" "commit:"
expect fail "symlink in package" "ln -s mutantkit link" "allowlist"
expect fail "manifest path escapes the package" \
  "sed -i '' 's#\"path\":\"macosx/#\"path\":\"../macosx/#' $S/manifest.json" "expected shape"
expect fail "wrong runtimeABIVersion" \
  "sed -i '' 's/\"runtimeABIVersion\":[0-9]*/\"runtimeABIVersion\":999/' $S/manifest.json" "expected shape"
expect fail "non-executable binary" "chmod -x mutantkit" "not executable"
expect fail "wrong schemaVersion" \
  "sed -i '' 's/\"schemaVersion\":[0-9]*/\"schemaVersion\":999/' $S/manifest.json" "expected shape"

[ "$failures" -eq 0 ] || { echo "verify-release-package selftest: $failures case(s) failed" >&2; exit 1; }
echo "verify-release-package selftest: all cases ok"
