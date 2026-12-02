#!/usr/bin/env bash
# Install the exact Swift toolchain pinned in Scripts/tool-versions.env on an Ubuntu 24.04 x86_64 host.
#
# Usage: Scripts/install-swift-linux.sh [--prefix DIR]
#   --prefix DIR  extract the toolchain into DIR (default: $HOME/.local/swift); DIR/usr/bin holds swift.
#
# The release tarball is downloaded, verified against the pinned sha256, extracted, and its reported version must
# equal the pin: any mismatch fails. Nothing is taken from a package manager's "latest".
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$here/tool-versions.env"

prefix="$HOME/.local/swift"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix) prefix="${2:?--prefix needs a directory}"; shift 2 ;;
        -h|--help) sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "error: unknown argument $1" >&2; exit 2 ;;
    esac
done
[[ "$(uname -s)-$(uname -m)" == "Linux-x86_64" ]] || {
    echo "error: the pinned artifact is Linux x86_64 only (this host: $(uname -s)-$(uname -m))" >&2; exit 1; }

name="swift-${SWIFT_LINUX_VERSION}-RELEASE-ubuntu24.04"
url="https://download.swift.org/swift-${SWIFT_LINUX_VERSION}-release/ubuntu2404/swift-${SWIFT_LINUX_VERSION}-RELEASE/${name}.tar.gz"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "Downloading $url"
curl -fsSL --retry 3 --retry-delay 5 -o "$work/swift.tar.gz" "$url"
echo "${SWIFT_LINUX_X86_64_SHA256}  $work/swift.tar.gz" | sha256sum -c - || {
    echo "error: sha256 of the downloaded toolchain does not match the pin" >&2; exit 1; }

mkdir -p "$prefix"
tar -xzf "$work/swift.tar.gz" -C "$prefix" --strip-components=1
reported="$("$prefix/usr/bin/swift" --version 2>&1)"
reported="${reported%%$'\n'*}"
echo "$reported"
[[ "$reported" == *"Swift version ${SWIFT_LINUX_VERSION} "* ]] || {
    echo "error: installed toolchain is not Swift ${SWIFT_LINUX_VERSION}" >&2; exit 1; }
