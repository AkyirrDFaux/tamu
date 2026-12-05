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
| `fields` | Optional block fields, by their `BlockInfo` target: the declared `type` (`DataType`), `size` in bytes, whether it is `writable`, the cell `value`s it holds, and the `status` a read or write answers (`0`, `6` REGISTER, `7` TIMEOUT). A binding's declared type and size must match its field or the load is refused, which is the loader's own rule. **This is the native runner's world.** A case may name a target the core's Register really has (`binding_system` names System field 0); then the values here are only the runner's stand-in and `expect` must assert what a device answers too - `binding_system` asserts statuses and a relation, never the build stamp. |
| `ticks` | How many dispatches to run (default 1). One tick is one `ScrTick`. |
| `tick_ms` | Milliseconds added to the clock per tick, so tick `n` runs at `n * tick_ms` (default 0). `Delay` and `GetTime` use it. |
| `expect.state` | A `ScrState` name: `Stopped`, `Running`, `Paused`, `Waiting`, `Finished`, `Error`, `ReservedNotReady`, `LoadFailed`. |
| `expect.fault` | `SCRIPT_ERR_*` code left in the fault record (`0` is none). |
| `expect.fault_ip` | Optional: the instruction index the fault names. |
| `expect.cells` | Cells that must hold these values at the end. Cells not named are not compared. |
| `expect.stack` | Optional: the `StackDepth`-cell operation stack, **deepest first**. Omitted means "do not compare". |
| `expect.words` | Optional: the parameter word the **loaded** copy holds at an instruction index (`index` -> value). It is how a case pins what the loader did to a word: `call_lib_good` states `{"1": 7, "4": 10}`, the instruction indices the loader resolved two `CallLib` pairs to. |
| `expect.log` | Optional: the log codes, in order. |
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
| `call_two_args` | `Call` a local function by its instruction index (the file has no entry table): two arguments in, one result out. |
| `call_lib_good` | Two `CallLib` calls into a two-function library: slot 0 index 0 adds 1.0, slot 0 index 1 doubles. The loaded copy's words show the pairs resolved to instructions 7 and 10. |
| `call_lib_bad_slot` | `CallLib` naming slot 1 of a one-library file: refused `TARGET` (7) with the parameter word. |
| `call_lib_bad_index` | `CallLib` naming function index 2 of a two-function library: refused `TARGET` (7) with the parameter word. |
| `vector_add` | `AddV 3`: two 3-element vectors in (`2n`), one out (`n`), element 0 deepest. |
| `conversion` | `IntToNumber` then `NumberToInt`. |
| `copy` | `Copy 2` within the cell space, source index deeper than the destination. |
| `binding_read_status` | A read binding refreshed before the dispatch, a `ReadField` that succeeds, and a `ReadField` that is refused (a blank value plus status 6). **Native runner only** - see "Rig-only cases" below. |
| `binding_system` | The same mechanism against a field the device really has: a read binding on System field 0 (BlockInfo 0, 12 B) and a `ReadField` of it (status 0), a `ReadField` of an absent target (status 6 alone), and a cell proving the bound copy equals the values read. Runs natively **and** on the rig. |
| `load_refused_target` | An `If` whose target lies outside the body: the loader refuses `TARGET` (7) with item 9. |

## Rig-only cases

`binding_read_status` runs **only** in the native runner. Its `fields[]` entries name targets 257,
258, 259 (`0x101`-`0x103`), which exist in this runner's declared world and in no core Register: a
core resolves a binding against its own block tables, so it has no such row. Measured on the xmas rig
(head 6a2f64c, 2026-12-04): the same image is refused at load with CID 1 answering `0c 00 00`
(`BINDING`, item 0) and CID 3 reporting `07 00 00 00 0c 00 00 00` (`LoadFailed`, `Error` 12), while
a Register read of `0x101` answers `FLAG_FAIL` with no payload. The case is kept because what it
pins - the value words plus status 6 for a field that *exists but refuses a read* - cannot be
reproduced from a device: there an unresolvable target answers status 6 **alone**, with no value
words, and the loader never lets a binding name it.

`binding_system` closes that gap: it binds and reads System field 0, a real 12-byte read-only row
(type 1: device type, capability, software version), and is deterministic in both worlds because it
asserts only statuses (`ReadField` of a real field 0, of an absent target 6) and the equality of the
binding's copy with the values the `ReadField` pushed - never the build stamp itself. On a device the
uploaded image is the case's `image` words verbatim, loaded through CID 1, started with CID 4 action
9, then CID 3 (state `Finished`) and CID 5 (cells 3, 10, 11) are read back; the bound cells 0-2 must
also equal a CID 2 read of System field 0.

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
