#!/usr/bin/env bash
# Guard for the schemata runtime's host->big-endian macros.
#
# `mutantkit_protocol_v3.c` spells the conversion with Apple's libkern
# functions on Apple platforms and with <endian.h> htobe* elsewhere. The whole
# runtime is Mach-O specific and is not built on Linux, so no SwiftPM target can
# exercise the non-Apple branch there. This extracts exactly that macro block
# from the source and checks the bytes it produces on the machine running it:
# the on-wire record is big-endian, so 0x01020304 must serialize as 01 02 03 04.
set -euo pipefail
cd "$(dirname "$0")/.."
source_file=Sources/MutantKitSchemataRuntimeC/mutantkit_protocol_v3.c
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
{
  printf '#include <stdint.h>\n#include <stdio.h>\n#include <string.h>\n'
  # Only the conditional block that defines the macros: the source has other `__APPLE__` blocks.
  awk '/^#if defined\(__APPLE__\)/ { block = ""; inside = 1 }
       inside { block = block $0 "\n" }
       inside && /^#endif/ { inside = 0; if (block ~ /MUTANTKIT_V3_HOST_TO_BIG64/) printf "%s", block }' "$source_file"
  cat <<'C'
int main(void) {
    uint16_t a = MUTANTKIT_V3_HOST_TO_BIG16(0x0102);
    uint32_t b = MUTANTKIT_V3_HOST_TO_BIG32(0x01020304u);
    uint64_t c = MUTANTKIT_V3_HOST_TO_BIG64(0x0102030405060708ull);
    const uint8_t e16[2] = {1, 2};
    const uint8_t e32[4] = {1, 2, 3, 4};
    const uint8_t e64[8] = {1, 2, 3, 4, 5, 6, 7, 8};
    int ok = memcmp(&a, e16, 2) == 0 && memcmp(&b, e32, 4) == 0 && memcmp(&c, e64, 8) == 0;
    puts(ok ? "protocol v3 byte order OK" : "protocol v3 byte order WRONG");
    return ok ? 0 : 1;
}
C
} > "$tmp/check.c"
grep -q MUTANTKIT_V3_HOST_TO_BIG64 "$tmp/check.c" || { echo "macro block not found in $source_file" >&2; exit 2; }
compiler="$(command -v cc || command -v clang || command -v gcc || true)"
[ -n "$compiler" ] || { echo "no C compiler (cc/clang/gcc) found" >&2; exit 2; }
"$compiler" -Wall -Werror -o "$tmp/check" "$tmp/check.c"
"$tmp/check"
