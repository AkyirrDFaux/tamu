#!/bin/bash
# The render harness on a hand-authored buffer: build it, write the demo buffer, run it twice and
# check that the second run's bytes are the first's (Docs/Services/Render.md, "Determinism").
#
#   bash test/native/render_harness_run.sh [output-dir]
#
# run.sh calls this with its own temporary directory; on its own it uses a directory of its own,
# so the PPM and its sha are left behind to look at.
set -e

cd "$(dirname "$0")/../.."   # firmware/
ROOT="$PWD"
OUT="${1:-$ROOT/.pio/probe/render_harness}"
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
CXX="${CXX:-g++}"

"$CXX" -std=c++17 -O1 -Wall -Wextra -Werror -DTAMU_INT32_IS_INT -I"$ROOT/src" \
    "$ROOT/test/native/render_harness.cpp" -o "$OUT/render_harness"

BUFFER="$OUT/demo.render"
"$OUT/render_harness" --write-demo "$BUFFER"

FIRST=$("$OUT/render_harness" "$BUFFER" 16 16)
SECOND=$("$OUT/render_harness" "$BUFFER" 16 16)
echo "$FIRST"

SHA_FIRST=$(printf '%s\n' "$FIRST" | sed -n 's/^sha256 //p')
SHA_SECOND=$(printf '%s\n' "$SECOND" | sed -n 's/^sha256 //p')
PPM=$(printf '%s\n' "$FIRST" | sed -n 's/^ppm \([^ ]*\) .*/\1/p')

fail=0
if [ -z "$SHA_FIRST" ]; then
    echo "FAIL: the harness printed no sha256"
    fail=1
fi
if [ "$SHA_FIRST" != "$SHA_SECOND" ]; then
    echo "FAIL: the same buffer gave two different pictures ($SHA_FIRST vs $SHA_SECOND)"
    fail=1
fi
if [ ! -s "$PPM" ]; then
    echo "FAIL: the harness wrote no PPM at $PPM"
    fail=1
elif [ "$(head -c 2 "$PPM")" != "P6" ]; then
    echo "FAIL: $PPM is not a P6 PPM"
    fail=1
fi
# The masking picture: the same determinism, on a buffer that uses Outline, Points and Noise.
MASKS="$OUT/masks.render"
"$OUT/render_harness" --write-masks "$MASKS"
MASK_FIRST=$("$OUT/render_harness" "$MASKS" 16 16)
MASK_SECOND=$("$OUT/render_harness" "$MASKS" 16 16)
echo "$MASK_FIRST"
MASK_SHA=$(printf '%s\n' "$MASK_FIRST" | sed -n 's/^sha256 //p')
MASK_SHA_SECOND=$(printf '%s\n' "$MASK_SECOND" | sed -n 's/^sha256 //p')
MASK_PPM=$(printf '%s\n' "$MASK_FIRST" | sed -n 's/^ppm \([^ ]*\) .*/\1/p')
if [ -z "$MASK_SHA" ] || [ "$MASK_SHA" != "$MASK_SHA_SECOND" ]; then
    echo "FAIL: the masking buffer gave two different pictures ($MASK_SHA vs $MASK_SHA_SECOND)"
    fail=1
fi
if [ ! -s "$MASK_PPM" ]; then
    echo "FAIL: the harness wrote no PPM at $MASK_PPM"
    fail=1
fi
# A refusal is a refusal: the harness must name it and write nothing. 0x18 is Parabola, which is a
# doc opcode this phase still refuses - so this is also the check that refusals still work.
BAD="$OUT/unknown.render"
printf '\x18\x03\x10\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00' > "$BAD"
if "$OUT/render_harness" "$BAD" 16 16 > "$OUT/refused.txt" 2>&1; then
    echo "FAIL: a buffer with an unknown opcode was executed instead of refused"
    fail=1
else
    echo "refusal: $(cat "$OUT/refused.txt")"
    if [ -s "$OUT/unknown.ppm" ]; then
        echo "FAIL: a refused buffer still wrote a picture"
        fail=1
    fi
fi

[ "$fail" = 0 ] && echo "PASS: the harness writes a P6 PPM beside the buffer and the same sha256 for the same bytes"
exit "$fail"
