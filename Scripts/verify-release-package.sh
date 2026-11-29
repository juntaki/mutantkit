#!/usr/bin/env bash
#
# verify-release-package.sh — verify an EXTRACTED release package against what
# Scripts/release-build.sh is supposed to have produced.
#
# Checks (each a hard failure):
#   1. the file layout equals an explicit allowlist (nothing missing, nothing extra);
#   2. `mutantkit --version` reports <version> and `commit: <commit>`;
#   3. lib/mutantkit/schemata/manifest.json has the shape SchemataRuntimeManifest
#      expects, with schemaVersion / runtimeABIVersion re-read from their sources;
#   4. every manifest archive exists, its sha256 equals the manifest's digest, and
#      its `lipo -archs` slices equal the manifest's declared architectures (and
#      contain the required slices per platform).
#
# Usage: Scripts/verify-release-package.sh <package-dir> <version> <commit-sha> [repo-root]
#   <package-dir> — the extracted `mutantkit-macos-arm64` directory.
#   [repo-root]   — checkout holding the ABI header / manifest source (default: this repo).
#
# release.yml runs it on the tarball release-build.sh just produced, before
# attestation and upload; verify-release-package-selftest.sh proves it rejects
# a wrong digest, layout, version, commit and architecture list.

set -euo pipefail

PACKAGE_DIR="${1:?usage: verify-release-package.sh <package-dir> <version> <commit-sha> [repo-root]}"
VERSION="${2:?missing <version>}"
COMMIT="${3:?missing <commit-sha>}"
REPO_ROOT="${4:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

fail() {
    echo "::error::release package verification failed: $1" >&2
    exit 1
}

[[ -d "$PACKAGE_DIR" ]] || fail "$PACKAGE_DIR is not a directory"

# 1. Layout allowlist (derived from release-build.sh's package construction).
EXPECTED_FILES="LICENSE
lib/mutantkit/schemata/iphonesimulator/libMutantKitSchemataRuntime.a
lib/mutantkit/schemata/macosx/libMutantKitSchemataRuntime.a
lib/mutantkit/schemata/manifest.json
mutantkit"
ACTUAL_FILES="$(cd "$PACKAGE_DIR" && find . ! -type d | sed 's|^\./||' | LC_ALL=C sort)"
if [[ "$ACTUAL_FILES" != "$(echo "$EXPECTED_FILES" | LC_ALL=C sort)" ]]; then
    echo "expected:" >&2; echo "$EXPECTED_FILES" >&2
    echo "actual:" >&2; echo "$ACTUAL_FILES" >&2
    fail "package layout does not match the allowlist"
fi
BIN="$PACKAGE_DIR/mutantkit"
[[ -x "$BIN" ]] || fail "$BIN is not executable"
echo "layout OK"

# 2. --version carries the stamped version and commit.
VERSION_OUTPUT="$("$BIN" --version)" || fail "mutantkit --version exited non-zero"
[[ "$(echo "$VERSION_OUTPUT" | head -n1)" == "mutantkit $VERSION" ]] \
    || fail "expected first --version line 'mutantkit $VERSION', got: $VERSION_OUTPUT"
echo "$VERSION_OUTPUT" | grep -qxF "commit: $COMMIT" \
    || fail "expected 'commit: $COMMIT' in --version output, got: $VERSION_OUTPUT"
echo "--version OK"

# 3. Manifest shape, expected versions read from their sources of truth.
ABI="$(grep -Eo '#define +MUTANTKIT_V3_RUNTIME_ABI_VERSION +[0-9]+' "$REPO_ROOT/Sources/MutantKitSchemataRuntimeC/include/mutantkit_protocol_v3.h" | grep -Eo '[0-9]+$')"
[[ -n "$ABI" ]] || fail "could not read MUTANTKIT_V3_RUNTIME_ABI_VERSION"
SCHEMA="$(grep -Eo 'static let supportedSchemaVersion = [0-9]+' "$REPO_ROOT/Sources/AppleBuildAdapters/SchemataRuntimeManifest.swift" | grep -Eo '[0-9]+$')"
[[ -n "$SCHEMA" ]] || fail "could not read supportedSchemaVersion"

SCHEMATA="$PACKAGE_DIR/lib/mutantkit/schemata"
MANIFEST="$SCHEMATA/manifest.json"
jq -e --argjson s "$SCHEMA" --argjson a "$ABI" '
    .schemaVersion == $s and .runtimeABIVersion == $a and
    (.archives | type == "array" and length == 2) and
    ([.archives[].platform] | sort == ["iphonesimulator", "macosx"]) and
    all(.archives[];
        (.path == (.platform + "/libMutantKitSchemataRuntime.a")) and
        (.sha256 | type == "string" and test("^[0-9a-f]{64}$")) and
        (.architectures | type == "array" and length > 0 and all(type == "string")))
' "$MANIFEST" >/dev/null || fail "manifest.json does not match the expected shape (schemaVersion=$SCHEMA runtimeABIVersion=$ABI)"
echo "manifest shape OK"

# 4. Per-archive digest and architectures.
verify_archive() {
    local platform="$1" rel declared actual archs manifest_archs actual_archs
    rel="$(jq -r --arg p "$platform" '.archives[] | select(.platform == $p) | .path' "$MANIFEST")"
    declared="$(jq -r --arg p "$platform" '.archives[] | select(.platform == $p) | .sha256' "$MANIFEST")"
    [[ -f "$SCHEMATA/$rel" ]] || fail "$platform archive declared at '$rel' is missing"
    actual="$(shasum -a 256 "$SCHEMATA/$rel" | awk '{print $1}')"
    [[ "$actual" == "$declared" ]] \
        || fail "$platform archive digest mismatch: manifest declares $declared, file is $actual"
    archs="$(lipo -archs "$SCHEMATA/$rel")" || fail "lipo could not read the $platform archive"
    actual_archs="$(echo "$archs" | tr -s ' ' '\n' | LC_ALL=C sort | paste -sd, -)"
    manifest_archs="$(jq -r --arg p "$platform" '.archives[] | select(.platform == $p) | .architectures | sort | join(",")' "$MANIFEST")"
    [[ "$actual_archs" == "$manifest_archs" ]] \
        || fail "$platform: manifest declares architectures [$manifest_archs] but lipo reports [$actual_archs]"
    case "$platform" in
        macosx) [[ ",$actual_archs," == *,arm64,* ]] || fail "macosx archive has no arm64 slice ([$actual_archs])" ;;
        iphonesimulator) [[ "$actual_archs" == "arm64,x86_64" ]] || fail "iphonesimulator archive must be arm64+x86_64, got [$actual_archs]" ;;
    esac
    echo "$platform: sha256 and architectures [$actual_archs] OK"
}
verify_archive macosx
verify_archive iphonesimulator
echo "release package OK"
