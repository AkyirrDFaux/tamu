#!/usr/bin/env python3
"""Rebuild the golden corpus images for the header as it is today (Docs/Services/Script.md).

Every case in `firmware/test/corpus/` carries a whole SCR_XXX file as 16-bit words. The header
counts 4-byte instructions (`InstructionCount`, uint16 at offset 12) and keeps the two bytes at
offset 14 reserved, so the images written against the older 4-byte word count at 12 no longer
describe themselves. This rewrites them the way the format says to: it derives the instruction
count from each image's own layout - the file's length, `DataCount`, `BindingCount`,
`DescriptionLength`, `FunctionCount` and `LibraryCount` - and re-emits the header, rather than
dividing the old field by two.

The corpus is hand-assembled, so this tool is the only thing that may touch those bytes: it
asserts that the image it wrote agrees with every part offset the spec computes, and that no byte
outside the header's 12-15 pair changed. Re-running it is a no-op on an up-to-date corpus.

    python3 firmware/test/tools/corpus_header_rebuild.py [--check] [corpus-dir]
"""

import json
import os
import re
import sys

HEADER = 32
ALIGN = 4


def align4(n):
    return (n + (ALIGN - 1)) & ~(ALIGN - 1)


def u16(b, off):
    return b[off] | (b[off + 1] << 8)


def u32(b, off):
    return u16(b, off) | (u16(b, off + 2) << 16)


def parts(b):
    """The part offsets the spec computes for the header `b` carries."""
    library = HEADER
    function = library + b[9] * 2
    code = align4(function + b[7] * 4)
    data = code + u16(b, 12) * 4
    binding = data + u16(b, 16) * 4
    description = binding + b[10] * 12
    end = description + u32(b, 20)
    return library, function, code, data, binding, description, end


def instruction_count(b):
    """Derive InstructionCount from the file's length and the other counts, not from offset 12."""
    description = len(b) - u32(b, 20)
    binding = description - b[10] * 12
    data = binding - u16(b, 16) * 4
    code = HEADER + b[9] * 2
    code = align4(code + b[7] * 4)
    return (data - code) // 4, code, data, binding, description


def rebuild(name, words):
    b = bytearray()
    for w in words:
        b += bytes((w & 0xFF, (w >> 8) & 0xFF))
    if len(b) < HEADER:
        raise SystemExit(f"{name}: shorter than the 32-byte header")

    count, code, data, binding, description = instruction_count(b)
    if count < 0 or count > 0xFFFF:
        raise SystemExit(f"{name}: derived instruction count {count} is not a uint16")
    old = u32(b, 12)
    if old not in (count, 2 * count):
        raise SystemExit(f"{name}: offset 12 reads {old}, which is neither {count} instructions "
                         f"nor the {2 * count} words it replaced")

    b[12:16] = bytes((count & 0xFF, count >> 8, 0, 0))

    # The rebuilt header must describe the same file: the code part it now declares has to end
    # exactly where the data section starts, and every part behind it has to land where it was.
    got = parts(b)
    if got[2] != code or got[3] != data or got[4] != binding or got[5] != description:
        raise SystemExit(f"{name}: rebuilt header lays out {got[2:]}, the tail sits at "
                         f"{(code, data, binding, description)}")
    if got[6] != len(b):
        raise SystemExit(f"{name}: the rebuilt file ends at {got[6]}, not {len(b)}")

    return [b[i] | (b[i + 1] << 8) for i in range(0, len(b) - 1, 2)]


def rewrite(text, words):
    """Replace the `image` array's tokens with `words`, keeping the file's own formatting."""
    m = re.search(r'("image"\s*:\s*\[)(.*?)(\n\s*\])', text, re.S)
    if not m:
        raise SystemExit("no image array")
    body = m.group(2)
    tokens = re.findall(r'"(0x[0-9A-Fa-f]{1,4})"', body)
    if len(tokens) != len(words):
        raise SystemExit(f"image has {len(tokens)} words, rebuilt {len(words)}")
    indent = re.search(r'\n(\s*)"', body)
    ind = indent.group(1) if indent else "    "
    rendered = ",\n".join(f'{ind}"0x{w:04X}"' for w in words)
    return text[:m.start(2)] + "\n" + rendered + text[m.end(2):]


def main(argv):
    check = "--check" in argv
    args = [a for a in argv[1:] if not a.startswith("--")]
    here = os.path.dirname(os.path.abspath(__file__))
    corpus = args[0] if args else os.path.join(here, "..", "corpus")

    changed = 0
    for name in sorted(os.listdir(corpus)):
        if not name.endswith(".json"):
            continue
        path = os.path.join(corpus, name)
        with open(path, encoding="utf-8") as f:
            text = f.read()
        raw = re.search(r'"image"\s*:\s*\[(.*?)\]', text, re.S).group(1)
        words = [int(t, 16) for t in re.findall(r'"(0x[0-9A-Fa-f]+)"', raw)]
        out = rebuild(name, words)
        if out == words:
            print(f"{name}: up to date")
            continue
        changed += 1
        diff = [i for i, (a, b) in enumerate(zip(words, out)) if a != b]
        print(f"{name}: {len(diff)} word(s) change (word {diff[0]} = instruction count "
              f"{out[diff[0]]}, was the word count {words[diff[0]]})")
        if check:
            continue
        new = rewrite(text, out)
        json.loads(new)  # the file must still parse
        with open(path, "w", encoding="utf-8") as f:
            f.write(new)
    if check and changed:
        print(f"{changed} image(s) would change")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
