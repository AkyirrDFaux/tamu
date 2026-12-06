# The script golden corpus

One JSON file per case, each holding a whole hand-assembled `SCR_XXX` file and what running it must
leave behind. The device-free runner is `firmware/test/native/script_corpus_test.cpp`; the app's
Dart test reads the same files, so this schema is a contract between the two lanes.

## Schema

```json
{
  "name": "add_nary",
  "description": "one line of prose",
  "image": ["0x0008", "0x0008", "0x0000"],
  "libraries": [{"id": "0x020", "image": ["0x000C", "0x0002"]}],
  "cells": {"0": 65536, "1": 131072},
  "stack_depth": 4,
  "fields": [
    {"target": 257, "type": 6, "size": 4, "writable": false, "value": [458752], "status": 0}
  ],
  "ticks": 1,
  "tick_ms": 0,
  "expect": {
    "state": "Finished",
    "fault": 0,
    "fault_ip": 2,
    "cells": {"4": 655360},
    "stack": [],
    "words": {"1": 7},
    "log": [3],
    "refusal": 7,
    "item": 9
  }
}
```

| Key | Meaning |
| --- | --- |
| `name` | The case and its file name (`<name>.json`). |
| `description` | One line saying what the program does. |
| `image` | The **whole file** as 16-bit words in file order, each little endian: word `i` is bytes `2i` (low) and `2i+1` (high). This is the artefact - a compiler output can be compared with it word for word. |
| `libraries` | Optional: the library files the script links, each with its own file `id` and word `image` in the same form. The script's own library table (its `LibraryCount` ids, right behind the header) names them, and a `CallLib` slot is an index into that table. |
| `cells` | Initial cell contents after the load (`index` -> 32-bit value). Cells not named read 0. |
| `stack_depth` | The `StackDepth` the header carries; the runner asserts the loaded slot agrees (so a case cannot silently disagree with its own image). |
| `fields` | Optional block fields, by the `BlockInfo` their block and Field&Key make: the declared `type` (`DataType`), `size` in bytes, whether it is `writable`, the cell `value`s it holds, and the `status` a foreign read or write answers (`0`, `6` REGISTER, `7` TIMEOUT). A link resolves to the field's bytes, and a link whose offset and length do not fit the field is refused at load, which is the loader's own rule. **This is the native runner's world.** |
| `ticks` | How many dispatches to run (default 1). One tick is one `ScrTick`. |
| `tick_ms` | Milliseconds added to the clock per tick, so tick `n` runs at `n * tick_ms` (default 0). `Delay` and `GetTime` use it. |
| `expect.state` | A `ScrState` name: `Stopped`, `Running`, `Paused`, `Waiting`, `Finished`, `Error`, `ReservedNotReady`, `LoadFailed`. |
| `expect.fault` | `SCRIPT_ERR_*` code left in the fault record (`0` is none). |
| `expect.fault_ip` | Optional: the instruction index the fault names. |
| `expect.cells` | Cells that must hold these values at the end. Cells not named are not compared. |
| `expect.stack` | Optional: the `StackDepth`-cell operation stack, **deepest first**. Omitted means "do not compare". |
| `expect.words` | Optional: the parameter word the **loaded** copy holds at an instruction index (`index` -> value). It is how a case pins what the loader did to a word: `call_lib_good` states `{"1": 7, "4": 10}`, the instruction indices the loader resolved two `CallLib` pairs to. |
| `expect.log` | Optional: the log codes, in order. |
| `expect.fields` | Optional: the cells a field must hold after the run, by its `BlockInfo` (`{"0x00000102": [458752]}`). This is how a write-only alias is checked - it has no cell of its own to compare. |
| `expect.refusal` / `expect.item` | A loader-side case: instead of a run, the load must return this refusal code and item, and leave a `LoadFailed` slot. |

Any 32-bit value - a cell, a stack word, a field value, a log code - may be written as a decimal
JSON number or as a hex string (`"0x00010000"`). Words in `image` are always `"0x...."` strings.

## What the cases cover

| Case | Program |
| --- | --- |
| `add_nary` | `Add 4` over four cells (`1.0 + 2.0 + 3.0 + 4.0`), the result stored once. |
| `div_zero` | `Divide 2` with a zero divisor: `OPERAND` (3) at instruction 2, logged once. |
| `if_true`, `if_false` | The same `If` with a non-zero and a zero condition: falls through, or jumps past the guarded region. |
| `loop_yield` | A counted loop with `Yield` on its back edge: one iteration per dispatch, still `Running` after three dispatches. |
| `call_two_args` | `Call` a local function by its instruction index (the file has no entry table): two arguments in, one result out. The "callee" adds the two pushed words in place, so no `PullN` runs. |
| `call_param_one` | A parameter prologue: `f(x) = x + 2`, `b = f(a) + a` with `a = 3.0`. The call site pushes f's frame base (cell 2) FIRST as `PullN`'s index, the argument above it, and the callee's single `PullN 1` lands x in cell 2; the result is stored in cell 1 and written through link 0. This is the case that catches the pre-`acd4546` order, where the callee pushed the base after the arguments and `PullN` read the argument (196608) as the index. |
| `call_param_two` | The same with two parameters: `add2(x, y) = x + y`, `b = add2(a, 7)`. `PullN 2` lands x at cell 2 and y at cell 3, and both cells are asserted, so an argument order swap that still totals 10.0 cannot pass. |
| `call_lib_good` | Two `CallLib` calls into a two-function library: slot 0 index 0 adds 1.0, slot 0 index 1 doubles. The loaded copy's words show the pairs resolved to instructions 7 and 10. |
| `call_lib_bad_slot` | `CallLib` naming slot 1 of a one-library file: refused `TARGET` (7) with the parameter word. |
| `call_lib_bad_index` | `CallLib` naming function index 2 of a two-function library: refused `TARGET` (7) with the parameter word. |
| `vector_add` | `AddV 3`: two 3-element vectors in (`2n`), one out (`n`), element 0 deepest. |
| `conversion` | `IntToNumber` then `NumberToInt`. |
| `copy` | `Copy 2` within the cell space, source index deeper than the destination. |
| `access_scalar` | A read-only alias and a write-only alias: `ReadField` of link 0 puts the read-only row's value in a cell, and a `WriteField` of link 1 stores it through the writable row. |
| `access_vector` | A multi-cell alias: one read and one write instruction over a `Vector<3>` field's three cells, so nothing can interleave between them. |
| `access_struct` | A struct alias: the four cells of a 16-byte region read in one instruction and written back in one, reversed, pinning the count and the order. |
| `access_element` | An element link: link 1 covers the field four bytes in, and a one-cell write through it lands on element 1 alone. |
| `access_vector_sum` | A multi-cell alias consumed in one expression: the `Vector<3>`'s three cells are read in one instruction and added, and the script keeps one cell. |
| `access_refused_block` | A link whose block is not registered: refused `BINDING` (12) with the link's index. |
| `access_refused_field` | A link whose block has no such field: refused `BINDING_FIELD` (15) with the link's index. |
| `access_refused_length` | A link that reaches past its field: refused `BINDING_TYPE` (13) with the link's index. |
| `access_refused_readonly` | A `WriteField` naming a link to a read-only field: refused `BINDING` (12) with the link's index. The same link is readable, so only the write is refused. |
| `access_full_stack` | A count EQUAL to `StackDepth`: a 32-cell field read at depth 0 loads and pushes all 32 cells, which is the owner's ceiling. |
| `load_refused_target` | An `If` whose target lies outside the body: the loader refuses `TARGET` (7) with item 9. |

## Links, and what a case's `fields` are

A script reaches a block through a LINK: an 8-byte description (`block index u16 | field u16 |
offset u16 | length u16`) that the loader resolves into the slot's address table, one pointer per
link. A case's `fields` entries describe the memory a link resolves to, so a read is a copy from that
field's bytes and a write lands in them - `expect.fields` then checks what the write left there.

A case runs on the host always; the device runs the same image when the block and field it names are
on that device. None of the cases names a static block, because a static row's value is the device's
own (a build stamp, an uptime) and a case cannot state it: the rig proves the same instructions
through `access_scalar`'s shape against a dynamic block, whose value the setup writes.

## Running it

```sh
cd firmware
./test/native/run.sh          # the corpus runner is part of the native suite
```

or on its own, after building the runner:

```sh
g++ -std=c++17 -O1 -Wall -Wextra -Werror -DTAMU_INT32_IS_INT -Isrc -DUSE_SCRIPTS \
    test/native/script_corpus_test.cpp -o /tmp/corpus && /tmp/corpus test/corpus
```
