Use define `USE_SCRIPTS`.

A script is a stored program executed by a stack machine in the device's main loop. Its values live in a flat cell space private to the script, its bindings name the block fields it reads before a run and writes after it, and its types exist only in the app's metadata. A script is stored as its own file, `SCR_XXX`, and is preloaded into RAM before it runs.
### Model
A script is a cell space, a stack, a set of bindings and a body of 16-bit instruction words.
- A cell is 32 bits and carries no type on the device. `Number`, `Index`, `Bool`, `Colour` and the containers are compile-time views of the same cells ([[Data Formats]]).
- The stack carries the operands and results of the instruction being executed. It holds no frame: a call pops its arguments into the callee's cells, and a return pushes the callee's result cells.
- A binding is one block field and the cell range that mirrors it, of kind read or write ([[Services/Register|Register]]).
- The body is 16-bit instruction words with the operand words that follow them, the data section behind them, a block table and binding records. The description block appended to the file carries the names, types and prose the app shows.

A script is not a block: it has no Register block, no fields and no keys of its own, and its outputs are writes to fields the receiving blocks already expose. It is not typed at run time: no instruction reads a type, converts by one or dispatches on one. It is not migrated: a file written for the previous instruction format is refused by name, and the app recompiles stored scripts from the setup archive instead.

The Scripts range is retired, and the addresses it held are absorbed into the dynamic range. A script's values are addressed through its description block and its binding records, never through [[Services/Register|Register]].
### Memory Layout
#### Cell Space
The cell space is `CellCount` cells of 4 bytes, little endian, indexed from 0 and 4-byte aligned by construction. A cell holds one scalar or one cell of a flattened container: a container occupies adjacent cells from its declared index, with no padding between elements. `CellCount` is a `uint8`, so a script has at most 255 cells.

| Type | Cells | Note |
| ---- | ----- | ---- |
| `Number` | 1 | Q16.16, the fixed point type of the system. |
| `Index` | 1 | Signed 32-bit integer. |
| `Uint32` | 1 | Unsigned 32-bit integer. |
| `Bool` | 1 | 0 or 1; a store of any other value writes 1. |
| `Enum` | 1 | A dictionary key, signed 32-bit. |
| `Char` | 1 | One byte in the low 8 bits. |
| `Colour` | 1 | R in the lowest byte, then G, B and A. |
| `BlockInfo` | 1 | Type 10bit, instance 6bit, field `uint8`, key `uint8`. |
| `Vector<N>` | N | Element 0 in the lowest cell. |
| `Matrix<N,M>` | N x M | Row-major, row 0 first. |
| `Name` | 4 | 16 bytes, null-padded. |
| `Filename` | 2 | 8 bytes, null-padded. |
| `Text` | Derived | Its declared length in bytes, rounded up to whole cells. |

The dictionary and device types of [[Data Formats]] are not cell types and do not appear in a script. A value occupies whole cells from its declared index, and no value crosses the end of the cell space.
#### Stack
The stack is 16 cells of 4 bytes, 64 B per script, and the file declares the depth it needs. A script that declares `StackDepth` as 0, or above the 16 cells a script receives, is refused at load, and every push checks the depth against `StackDepth` at run time.

Every instruction has one fixed stack effect, so the depth at a given word is one number for every path that reaches it. The app proves that property and places the depth it computed in the header; the device only compares a depth against `StackDepth`.

The stack is short by design and carries one instruction's work: operands, partial results and return words. Every value that outlives an instruction lives in a cell. A callee's arguments land in the callee's cells at the call, so a call adds one stack word per nesting level and nothing else.
#### Function Records
A function record is 6 bytes.

| Name | Size | Note |
| ---- | ---- | ---- |
| `entry` | uint16 | Instruction-word offset of the body's first instruction word, in its owner's instruction-word array. |
| `in_base` | uint8 | First cell of the callee's input range. |
| `in_count` | uint8 | Cells in the input range. |
| `out_base` | uint8 | First cell of the callee's output range. |
| `out_count` | uint8 | Cells in the output range. |

No record is reserved for an unlinked body: a record exists only for a function the script can call. `Call` reads `in_count`, and `Return` reads `out_count`, from the record its operand names, so both effects are fixed at the site.
#### Frames and Locals
A function's frame is its input range, its output range and its local cells, all in the script's one cell space. The app allocates every frame and decides the layout; the device allocates nothing per call.

Two frames share cells only when neither function can reach the other in the call graph. Recursion is refused, so a frame is never live twice, and the machine is single-threaded, so two functions on different branches of the graph are never live at once. Frame memory is therefore the deepest chain of the graph rather than the sum of its frames.
#### Loaded Script
A loaded slot holds the cell space, the stack, the block table's pass marks and a copy of the body, all allocated once at load and never resized or aliased.

| Part | Size | Note |
| ---- | ---- | ---- |
| Cell space | `CellCount` x 4 B | Cells of the script and of every body it links. |
| Stack | 16 x 4 B | Fixed size, `StackDepth` cells in use at most. |
| Instruction words | (`WordCount` + linked) x 2 B | The code the VM executes: this file's words plus every linked body's. |
| Data words | (`DataCount` + linked) x 4 B | The constants behind the code, this file's plus every linked body's. |
| Block table | (`BlockCount` + linked) x 2 B | Instruction-word offsets, ascending: the file's `BlockCount` entries plus one per linked block. |
| Function records | `FunctionCount` x 6 B | Entry instruction-word offsets and cell ranges. |
| Binding records | `BindingCount` x 12 B | Field, cell range and kind. |
| Pass marks | (blocks + 7) / 8 B | One bit per block, 1 while the block ran this pass; blocks is the loaded block-table count. |
| Fault record | 6 B | Instruction-word offset `uint16`, code `uint8`, depth `uint8`, reserved `uint16`. |

The body is copied into RAM at load and the VM executes that copy. Rewriting the stored file under a running script cannot reach it.
### Execution Model
#### States
| State | Value | Definition |
| ----- | ----- | ---------- |
| Stopped | 0 | At word 0, waiting to be started. |
| Running | 1 | Executing words. |
| Paused | 2 | Halted by a request, word pointer above 0. |
| Waiting | 3 | Parked on a time, a condition or a field operation. |
| Finished | 4 | Reached a `Halt`. |
| Error | 5 | Stopped by a fault; the fault record names the word and the code. |
| Reserved-but-not-ready | 6 | The slot exists and cannot run yet; it leaves by becoming Stopped or by being released. |
| Load-failed | 7 | The load was refused and the slot holds the refusal record only: no cells, no stack, no words. |
#### One Pass
The script service is ticked once per main-loop pass, after the subscription tick. Each active slot is dispatched once per pass, in slot order, and no slot is skipped.

A dispatch runs words from the current one until one of four things happens: the script reaches `Halt`, an instruction parks it, a word that already ran this pass comes up again, or a fault stops it. The third rule is the one-iteration rule: a backward branch - a `While` body's return to its condition, a `Jump` back - ends the pass, so a loop advances exactly one iteration per pass.

The mark is one bit per block, cleared at the start of every pass. The word that starts a block is checked before it runs: a block already marked in this pass ends the pass before it runs, and runs on the next one.
#### Slot Order
Slot order decides what a script sees in a pass. A script's outputs reach their fields at the end of its own dispatch, so a lower slot's write is visible to a higher slot in the same pass and to a lower slot in the next pass. Two scripts writing one field resolve to the higher slot per pass, and the app flags the pair as a warning.
#### Binding Refresh
A read binding copies its field into the bound cells immediately before that script's dispatch, and a write binding copies the bound cells into its field immediately after it. Neither is a device-wide barrier, and neither runs for a slot that does not execute.

A parked script is not refreshed: a script in `Waiting`, `Paused`, `Finished` or `Error` keeps the values it had, and its inputs are read again only when it runs again.

A read binding's cells are ordinary cells, and the script may write them. A field changes only through a write binding, so a script that clamps or corrects its input declares a read binding and a write binding on the same field.

A read binding copies its field on every dispatch of the script, never only when the field carries a new value or a changed stamp.
#### Waiting
`Delay` parks the script until a wake time and yields; each pass costs one comparison and, when due, the script returns to Running at the next word. A span of 0 parks the script until the next pass.

`WaitUntil` pops its condition, and on a zero it parks the script with the word pointer at its target, so the condition is recomputed from the target on every pass; the first non-zero result returns the script to Running.

A field read or write with no answer yet parks the script for the reply or a 500 ms deadline. On the deadline the operation completes with `SCRIPT_ERR_TIMEOUT` as its status word and the script resumes.

An instruction that parks does no further work in that pass, and a parked slot costs what its check costs: one comparison for time, one condition for `WaitUntil`, one answer check for a field operation.
#### Faults
A fault sets the state to Error, records the offending word and its code on the slot, writes one log entry through [[Services/Log Handler|Log Handler]], and stops the slot at the fault.

A faulted dispatch writes no outputs, so a script that faults leaves the fields it binds as they were. `Start` clears the fault and restarts at word 0, and `Unload` discards the slot.

An instruction that faces the outside world never faults: a field operation, a `Log` and a script verb carry their outcome as a status word, and only an internal failure sets Error.
#### Proven by the App
Before the file is written, the app proves: the stack depth at every instruction word and that one depth reaches each block; every branch target and every call; that no two live frames share a cell; that every cell index and constant offset exists; that every body ends with `Return` and the main body with `Halt`.

The device re-checks what the file makes cheap at load: index ranges, branch and entry targets, block-table order, function records, constant offsets, and every binding against the block registry. It trusts the depth the app computed and guards it with one comparison per push.
### Instruction Encoding
#### Instruction Format
An instruction is one 16-bit instruction word followed by its 16-bit operand words, little endian: one operand word per operand the opcode carries in the stream. The instruction word carries the opcode byte in bits 15-8 and an inline field in bits 7-0. `Copy` alone uses the inline field, for its count of cells; every other opcode holds 0 there and takes its operands from operand words alone.

The opcode fixes the number of operand words and with it the length of every instruction: an instruction is 2 B when it takes no operand, and each operand word adds 2 B. `Push`, `Store`, `PushConst`, `PushImm`, `If`, `While`, `Jump`, `WaitUntil`, `Call`, `Return`, `Delay` and `Error` are 2 words and 4 B; `Copy`, `ReadField` and `WriteField` 3 words and 6 B; `ReadFieldForeign` and `WriteFieldForeign` 4 words and 8 B.

The rig's eight scripts come to about 6.1 KB in the flat 4-byte form and about 3.0 KB when every instruction is one 16-bit instruction word. This form is the 3.0 KB core plus 2 B for every operand word, so its size is 3.0 KB plus the operand-word total, and that total follows from the per-opcode counts in the tables. The 6.1 KB and 3.0 KB figures come from the instruction count of those eight scripts; this form's size is derived from that count and the per-opcode counts, not measured. The operand-stream form comes to about 4.3 KB and the previous 4-byte symbols to about 8.6 KB.
#### Operands
An operand word is 16 bits, little endian, and the opcode fixes how many follow the instruction word: no operand word is decoded as an instruction and no end-of-instruction word exists.

An operand carries no type tag: the opcode before it fixes what it means. `Copy`'s source word is the one operand with a bit that selects a space: bit 15 set makes it a data-word offset rather than a cell index, and `CellCount` is a `uint8`, so a cell index is at most 254 and the bit carries no other meaning. The spaces are these.
- A branch target and a function entry are instruction-word offsets in the file's instruction-word part, which holds at most 65,535 instruction words - 128 KB at 2 B per word.
- A cell index is 16 bits, so the addressable cell space is 65,536 cells; `CellCount` is a `uint8`, so a file declares at most 255.
- A constant is a data-word offset in the data section, and one constant is one 4-byte data word.
- A literal is a 16-bit operand word, sign-extended into the 32-bit cell; a value outside -32,768 to 32,767 is a constant in the data section.

Where an instruction's effect is read from an operand - a field operation's cell count - the number is in the stream, so the effect at every site is static and the app's depth analysis uses the operand rather than a run-time value.
### Instruction Set
An opcode is one byte, held in bits 15-8 of the instruction word: the category in bits 7-5 and the instruction number in bits 4-0, so the byte is `category << 5 | number`. A binary operation takes its left operand from the deeper cell and its right operand from the top of the stack.

| Category | Value | Note |
| -------- | ----- | ---- |
| Math | 0 | Arithmetic and the trigonometry opcode. |
| Logic | 1 | Booleans, comparison and selection. |
| Flow | 2 | Branches, calls and halting. |
| Time | 3 | Parking, waiting and the clock. |
| Service | 4 | Field access, logs and script verbs. |
| Compose | 5 | Retired with the container symbols. |
| Stack | 6 | Stack manipulation. |
| Conversion | 7 | Representation changes the writer's type forces. |

An opcode number keeps its value reserved when it is retired and is never reused. A retired or unassigned opcode is refused at load, never executed.
#### Math
| Mnemonic | Opcode | Operands | Pop | Push | Note | Fault |
| -------- | ------ | -------- | --- | ---- | ---- | ----- |
| `Modulo` | 0x05 | - | 2 | 1 | Integer remainder, the left operand the dividend. | `OPERAND` on a zero modulus |
| `Minimum` | 0x06 | - | 2 | 1 | The smaller of the two cells. | - |
| `Maximum` | 0x07 | - | 2 | 1 | The larger of the two cells. | - |
| `Absolute` | 0x09 | - | 1 | 1 | The magnitude of a Q16.16 value. | - |
| `Limit` | 0x0A | - | 3 | 1 | Clamp; the order is value, minimum, maximum with the maximum on top. | - |
| `Transform` | 0x0B | - | 6 | 6 | 2x3 matrix from rotation, offset x, offset y, scale x, scale y, skew; result row-major, first cell deepest. | `TYPE` on a result outside the Q16.16 range |
| `Add` | 0x0C | - | 2 | 1 | Q16.16 addition. | - |
| `Subtract` | 0x0D | - | 2 | 1 | Q16.16 subtraction. | - |
| `Multiply` | 0x0E | - | 2 | 1 | Q16.16 multiplication. | - |
| `Divide` | 0x0F | - | 2 | 1 | Q16.16 division. | `OPERAND` on a zero divisor |
| `Power` | 0x10 | - | 2 | 1 | Base, exponent; the exponent's integer part is at most 64. | `TYPE` on a negative base with a fractional exponent or an exponent above 64 |
| `Negate` | 0x11 | - | 1 | 1 | Sign change. | - |

The app pushes 0 for `Transform` skew when the transform has none, so the arity stays six. A vector or matrix arithmetic operation is one instruction per element, emitted by the app.
#### Logic
| Mnemonic | Opcode | Operands | Pop | Push | Note | Fault |
| -------- | ------ | -------- | --- | ---- | ---- | ----- |
| `Select` | 0x2C | - | 3 | 1 | Condition, value for true, value for false with the last on top. | - |
| `And` | 0x2D | - | 2 | 1 | Boolean and of two 0 or 1 cells. | - |
| `Or` | 0x2E | - | 2 | 1 | Boolean or. | - |
| `Xor` | 0x2F | - | 2 | 1 | Boolean exclusive or. | - |
| `Not` | 0x30 | - | 1 | 1 | 1 for a zero cell, 0 otherwise. | - |
| `Equal` | 0x31 | - | 2 | 1 | 1 when the cells are equal. | - |
| `NotEqual` | 0x32 | - | 2 | 1 | 1 when they differ. | - |
| `Less` | 0x33 | - | 2 | 1 | Signed comparison of the two cells. | - |
| `LessOrEqual` | 0x34 | - | 2 | 1 | Signed comparison. | - |
| `Greater` | 0x35 | - | 2 | 1 | Signed comparison. | - |
| `GreaterOrEqual` | 0x36 | - | 2 | 1 | Signed comparison. | - |

A comparison pushes 0 or 1 and compares the cells as signed 32-bit values; the app guarantees both sides carry the same representation, so Q16.16 and integer cells are never mixed at one site.
#### Flow
| Mnemonic | Opcode | Operands | Pop | Push | Note | Fault |
| -------- | ------ | -------- | --- | ---- | ---- | ----- |
| `If` | 0x40 | Instruction-word offset of the target | 1 | 0 | Jumps to the target when the popped cell is 0. | `BOUNDS` on a target outside the instruction-word part |
| `While` | 0x41 | Instruction-word offset of the target | 1 | 0 | Jumps to the target when the popped cell is 0; a non-zero cell falls through into the body. | `BOUNDS` on a target outside the instruction-word part |
| `Jump` | 0x43 | Instruction-word offset of the target | 0 | 0 | Unconditional jump. | `BOUNDS` on a target outside the instruction-word part |
| `Call` | 0x44 | Function record index | in_count | 1 | Pops the arguments into the callee's input cells, pushes the return word and jumps to the record's entry. | `STACK` on a ninth nested call |
| `Return` | 0x45 | Function record index | 1 | out_count | Pushes the record's output cells, then pops the return word and jumps to it. | `STACK` on an empty stack |
| `Halt` | 0x46 | - | 0 | 0 | The script enters Finished at this word. | - |

`Call` fills its input range from the top down: the last argument, the top of the stack, lands in `in_base + in_count - 1` and the first in `in_base`. `Return` pushes `out_base` first, so the first declared result is the deeper one.

An `If` block needs no terminator, because its target is the word after the block. A `While` body ends with a `Jump` to the first word of the loop header block, which is the condition code: that code runs again and pushes a condition for the `While` word that follows it, so every iteration pops a condition of its own.
#### Time
| Mnemonic | Opcode | Operands | Pop | Push | Note | Fault |
| -------- | ------ | -------- | --- | ---- | ---- | ----- |
| `Delay` | 0x60 | Span in ms | 0 | 0 | Parks the script until the span has elapsed and yields. | - |
| `WaitUntil` | 0x61 | Instruction-word offset of the target | 1 | 0 | Parks the script on a zero condition with the word pointer at the target; a non-zero condition falls through. | `BOUNDS` on a target outside the instruction-word part |
| `GetTime` | 0x62 | - | 0 | 1 | Pushes the millisecond counter as a signed 32-bit integer. | - |

`GetTime` pushes a plain integer. The app converts it where a `Number` is expected, and refuses the conversion where the count would exceed a Q16.16 integer part of 32,767 s. `Delay`'s operand word is the span, 0-65,535 ms.
#### Service
| Mnemonic | Opcode | Operands | Pop | Push | Note | Fault |
| -------- | ------ | -------- | --- | ---- | ---- | ----- |
| `Log` | 0x80 | - | 1 | 0 | Writes one log entry carrying the popped 32-bit code. | - |
| `ReadField` | 0x81 | Constant offset, Cells | 0 | Cells + 1 | Copies the field's cells onto the stack and pushes the status on top. | - |
| `WriteField` | 0x82 | Constant offset, Cells | Cells | 1 | Writes the cells into the field and pushes the status. | - |
| `Nop` | 0x84 | - | 0 | 0 | Does nothing. | - |
| `ReadFieldForeign` | 0x85 | Address, Constant offset, Cells | 0 | Cells + 1 | Reads a field on another device and pushes the values then the status. | - |
| `WriteFieldForeign` | 0x86 | Address, Constant offset, Cells | Cells | 1 | Writes a field on another device and pushes the status. | - |
| `LoadScript` | 0x87 | - | 2 | 1 | Loads a file into a slot; the file id is deeper, the slot on top, and the result is Management CID 1. | - |
| `UnloadScript` | 0x88 | - | 1 | 1 | Unloads a slot; the result is Management CID 2. | - |
| `Start` | 0x89 | - | 1 | 1 | Starts a slot, clearing its fault, its word pointer, its stack and its call depth. | - |
| `Stop` | 0x8A | - | 1 | 1 | Stops a slot. | - |
| `Pause` | 0x8B | - | 1 | 1 | Pauses a slot. | - |
| `Resume` | 0x8C | - | 1 | 1 | Resumes a slot. | - |
| `Error` | 0x8D | Code | 0 | 0 | Writes the log entry and enters Error with the operand as its code. | - |
| `ReportInfo` | 0x8E | - | 0 | 0 | Logs the script's state and carries on. | - |

A field operation pushes the values it fetched and then its status, so the status is the first word an author reads and the values survive beneath it. An operation with no value of its own - a write, a script verb - pushes the status alone.

A field operation that cannot complete pushes its full effect: the status word carries `SCRIPT_ERR_TIMEOUT` or `SCRIPT_ERR_REGISTER` and the value words carry the field's previous content or a blank. A script verb that fails pushes its refusal code as the status word (see Refusal and Fault Codes).

`Error`'s operand word holds the code, and its low 8 bits are the fault code, because the fault record's code is a `uint8`.
#### Stack
| Mnemonic | Opcode | Operands | Pop | Push | Note | Fault |
| -------- | ------ | -------- | --- | ---- | ---- | ----- |
| `Drop` | 0xC0 | - | 1 | 0 | Discards the top word, used for a status the author ignores. | `STACK` on an empty stack |
| `Push` | 0xC1 | Cell index | 0 | 1 | Pushes the cell's value. | `OPERAND` on an index at or above `CellCount` |
| `Store` | 0xC2 | Cell index | 1 | 0 | Pops the value into the cell. | `STACK` on an empty stack; `OPERAND` on an index at or above `CellCount` |
| `PushConst` | 0xC3 | Constant offset | 0 | 1 | Pushes the data word at that offset in the data section. | `OPERAND` on an offset at or above `DataCount` |
| `PushImm` | 0xC4 | Literal | 0 | 1 | Pushes the operand word, sign-extended to 32 bits. | - |
| `Copy` | 0xC5 | Count (inline), Source, Destination | 0 | 0 | Moves the given count of consecutive cells without touching the stack; the destination is a cell index, and the source is a cell index or, with bit 15 set, a data-word offset in the data section. | `OPERAND` on a range outside the cell space or the data section |

`Push`, `Store`, `PushImm` and `PushConst` are the only transfers between the stack and the cells. An assignment is one of the three pushes followed by a `Store`, and a value used twice is pushed twice.

`PushConst` reads one constant onto the stack: its operand word is the data-word offset of that constant in the data section, and one constant is one data word.

`Copy` is the block copy, and pop 0 push 0 is why it is a copy and not a push. Its count is the instruction word's low 8 bits, so a run is at most 255 cells. A container store and a multi-value binding use it, and a block whose source is a constant in the data section is the same instruction with bit 15 of its source word set.
#### Conversion
| Mnemonic | Opcode | Operands | Pop | Push | Note | Fault |
| -------- | ------ | -------- | --- | ---- | ---- | ----- |
| `IntToNumber` | 0xE0 | - | 1 | 1 | `Index` to Q16.16. | `TYPE` on a value beyond the Q16.16 range |
| `NumberToInt` | 0xE1 | - | 1 | 1 | Q16.16 to `Index`, rounding toward zero. | - |
| `ToBool` | 0xE2 | - | 1 | 1 | 0 stays 0, any other cell becomes 1. | - |
| `ByteGet` | 0xE3 | - | 2 | 1 | Cell and byte index 0-3, pushes the byte as 0-255. | `OPERAND` on an index above 3 |
| `BytePut` | 0xE4 | - | 3 | 1 | Cell, byte index and byte, pushes the edited cell. | `OPERAND` on an index above 3 |

Every other conversion is statically decidable and is lowered to nothing by the app. Q8.8 does not appear: a literal that was Q8.8 is a Q16.16 constant, and the eight distinct values the rig uses are exact in Q16.16.
#### Retired and Reserved
| Category | Values | Retired as |
| -------- | ------ | ---------- |
| Math | 0x00 | `Set`, replaced by `Push`, `PushImm`, `PushConst` and `Store`. |
| Math | 0x01-0x04 | The previous Add, Subtract, Multiply and Divide. |
| Math | 0x08 | `Neg`. |
| Logic | 0x20-0x2B | The expression comparison and logic operators. |
| Flow | 0x42 | `End block`, replaced by `Jump`. |
| Service | 0x83 | The previous state instruction. |
| Compose | 0xA0-0xA1 | `Compose` and `Extract`, replaced by cell arithmetic. |
| Compose | 0xA0-0xBF | Retired with both of its opcodes. |
| Stack, Conversion | Every other value | Unassigned; only a retired number is reserved. |

`Set` is not an instruction in this model. An assignment is a `Push`, `PushImm` or `PushConst` followed by a `Store`, and an expression is its pushes and its operators in postfix order.
#### Emitted by the App
These instructions are produced by the app rather than written by an author.
- Every branch target, every `Jump` that closes a `While` body, and the whole block table.
- The `Push` words of a call's arguments and the record index of `Call` and `Return`, plus `Halt` at the end of the main body and `Return` at the end of every function body.
- `Drop` for a status the author ignores.
- A conversion word where the written representation differs from the stored one, which is `IntToNumber`, `NumberToInt`, `ToBool`, `ByteGet` or `BytePut` and nothing else.
- Container element access as cell arithmetic: an element read is a `Push` of the cell at the container's index plus the element offset, and a container store is one `Store` per cell in descending cell order or one `Copy` of a block. No `Compose` or `Extract` word exists.
- An authored n-ary `Minimum`, `Maximum`, `And` or `Or` fold as a chain of binary words, and an element-wise container operation as one instruction per element.
- The `PushImm` of a zero for `Transform` when the transform has no skew, and the data section: one data word per constant, one data word per cell of a wide literal, and the offset each `PushConst` and `Copy` carries.
### File Format
#### Script File
A script file is a 24-byte header followed by its parts, each starting on a 4-byte boundary. A part that would end on a 2-byte boundary is followed by one `0xFFFF` padding halfword.

| Part | Size | Note |
| ---- | ---- | ---- |
| Header | 24 B | Below. |
| Library table | `LibraryCount` x 2 B | File ids, in link order. |
| Function records | `FunctionCount` x 6 B | Local bodies first, then the linked ones in library order. |
| Instruction words | `WordCount` x 2 B | The code: this file's instruction words, 2 B each, one instruction being one or more of them. |
| Data section | `DataCount` x 4 B | The constants, one 4-byte data word each. |
| Block table | `BlockCount` x 2 B | Ascending instruction-word offsets, one per basic block. |
| Binding records | `BindingCount` x 12 B | Binding Record below. |
| Description block | `DescriptionLength` B | Absent when the length is 0. |

The code comes first and the data section directly behind it. The code starts at 24 plus the library table and the function records, rounded up to a 4-byte boundary; the data section starts at the code's end, `2 x WordCount` bytes later, plus the padding halfword when that end is not 4-byte aligned. A constant's offset counts data words from the first data word, so the first constant is offset 0 and the last is `DataCount` - 1. A block table entry and a branch target count instruction words from the first instruction word in the same way.

The description block's hash covers the header, the code and the data section together, so a body and the constants it reads cannot drift apart.
#### Header
| Offset | Name | Size | Note |
| ------ | ---- | ---- | ---- |
| 0 | Properties | uint16 | Below. |
| 2 | `CellCount` | uint8 | Cells, including those of linked bodies. |
| 3 | `StackDepth` | uint8 | Cells the app proved, 1-16. |
| 4 | `FunctionCount` | uint8 | Records in the table. |
| 5 | `LocalFunctionCount` | uint8 | Records that address this file's own words. |
| 6 | `LibraryCount` | uint8 | Files in the library table. |
| 7 | `BindingCount` | uint8 | Records in the binding table. |
| 8 | `BlockCount` | uint16 | Entries in the block table. |
| 10 | `LocalCellCount` | uint8 | Cells of this file's own bodies. |
| 11 | Reserved | uint8 | 0. |
| 12 | `WordCount` | uint32 | Instruction words, 2 B each, this file's own. |
| 16 | `DataCount` | uint16 | Data words in the data section. |
| 18 | Reserved | uint16 | 0. |
| 20 | `DescriptionLength` | uint32 | Bytes of the description block, 0 when absent. |

| Flag | Description |
| ---- | ----------- |
| Load on boot (bit 0) | Loads the script at boot into the slot in bits 8-15. |
| Run on load (bit 1) | Runs the script as soon as it is loaded. |
| Function library (bit 2) | The file is a function library, not a script. |
| Encoding (bit 3) | Set by this format; a file without it is refused. |
| Reserved (bit 4) | Not used by a script file. |
| Slot (bits 8-15) | The uint8 slot a load-on-boot script loads into. |

The header's cell counts relate as `CellCount` = `LocalCellCount` + the sum of the `CellCount` of every file in the library table; a `LocalCellCount` above `CellCount` is refused.
#### Body
The instruction words are the body, and the data section behind them is read from the same file. A word is decoded by the opcode in its high byte, and the opcode fixes the number of operand words that follow, so no end-of-instruction word exists: an instruction is one instruction word plus its operand words.

The block table holds the instruction-word offset of every basic block, ascending, and the first entry is 0. A branch target is an entry of this table, so a target inside an instruction is impossible by construction. The pass marks of the loaded copy are one bit per entry.

A library body is linked, not copied into the file. The file's own function-record part already lists the linked bodies' records after the local ones, in library order. At load the loader appends the library's instruction words after the script's own, its data after the script's own data, its cells after the script's own, and its block starts after the file's own entries, so the loaded block table holds the file's `BlockCount` entries plus those of every linked body. The cell base of the first linked body is the header's `LocalCellCount`, and each later one is the previous library's cell base plus its `CellCount`; the data base of the first linked body is the file's `DataCount`, and each later one is the previous library's data base plus its `DataCount`. It then rebases the appended range in full: the instruction-word base is added to every branch target, to each appended block-table entry and to each appended record's `entry`; the data base is added to every `PushConst` data-word offset and to the source word of every `Copy` whose bit 15 is set; the cell base is added to every `Push` and `Store` index, to both cell operands of every `Copy` and to each record's `in_base` and `out_base`; the record base - the index of the library's first record in the calling file's table - is added to every `Call` and `Return` record operand. Appended words follow the local ones, so the block table stays ascending. A library that a record needs and does not find refuses the load.
#### Description Block
| Offset | Name | Size | Note |
| ------ | ---- | ---- | ---- |
| 0 | Body hash | uint32 | Over the file's bytes from offset 0 through the last binding record. |
| 4 | Payload | `DescriptionLength` - 4 | App-only; the device treats it as opaque bytes. |

The description block is optional. Its hash covers the compiled body and the data section behind it, so a body edited outside the app no longer matches the metadata the app holds, and the load logs that mismatch. **OPEN** - the hash algorithm and the payload's fields are undecided.

The block carries the names, types, prose, input UI specifications and struct view of the script ([[App/Service Views/Script|the app]]); none of it reaches the device's execution.
#### Data Section
The data section holds every constant a body reads, one 4-byte data word each and in no fixed order. A literal wider than a cell occupies consecutive data words in cell order, so a `Name` occupies four data words and a `Matrix` one data word per element in row-major order. A constant is read by its data-word offset from the first data word: `PushConst` pushes one data word, and a `Copy` whose source bit 15 is set copies a run of them into cells.

A constant is written once by the app, at compile time, and the file's bytes are its only copy; the loaded slot carries its own copy of the data section beside the code that reads it.

**OPEN** - whether a device-scope shared constant file, `CON_XXX`, survives alongside the data section is undecided. This format reads constants from the data section alone, and refusal codes 9-11 and warning 0x80 stay reserved for a shared file.
#### Identifiers and Ranges
| Thing | Range | Note |
| ----- | ----- | ---- |
| File id | 0x000-0xFFF | `SCR_XXX`, three hex digits; `CON_XXX` stays reserved pending the shared constant file decision. |
| Slot | 0-`MAX_SCRIPTS` - 1 | 256 on the core and 16 on the Valu; the app queries the count. |
| Cell | 0-254 | `CellCount` is a `uint8`. |
| Stack depth | 1-16 | Cells; a declared 0 or a value above 16 is refused. |
| Function record | 0-255 | `FunctionCount` is a `uint8`. |
| Binding | 0-255 | `BindingCount` is a `uint8`. |
| Block | 0-`BlockCount` - 1 | Entries in the block table. |
| Instruction word | 0-0xFFFE | A branch target is a 16-bit instruction-word offset; the part holds at most 65,535 instruction words, 128 KB at 2 B per word. |
| Constant | 0-`DataCount` - 1 | A data-word offset in the data section. |

The slot count is a per-target decision, since the registry is static.
#### Load Order
A load checks in this order and refuses at the first failure, naming the code and the item.
1. The file id is inside the file table and the file is present.
2. The header is complete and the parts its counts imply are inside the file.
3. Properties bit 3 is set: a previous-format file is refused rather than decoded.
4. The named slot is free.
5. `CellCount` and `StackDepth` fit this target, and `LocalCellCount` fits inside `CellCount`: a `StackDepth` outside 1-16, a `CellCount` above the cell space or a `LocalCellCount` above `CellCount` refuses with `SCRIPT_REFUSE_STACK`.
6. Every library file in the table is present.
7. `LocalFunctionCount` is at most `FunctionCount`, every record's entry is a block start, and every branch target is a block-table entry.
8. Every word decodes: its opcode is assigned, its operand words lie inside the instruction-word part, and every cell index and constant offset is inside its space; a `WordCount` above 65,535 words is refused.
9. Every constant offset is below `DataCount`, and every `Copy` source in the data section names a range that ends at or below it.
10. Every binding's block field exists, its type and length match the field, and a write binding names a writable field.
11. Every library file's header is complete, the parts its counts imply are inside the file, and its `StackDepth` and cells fit this target: a short header or a declared part outside the file refuses with `SCRIPT_REFUSE_HEADER`, and a `StackDepth` outside 1-16 or a cell range that does not fit below the calling file's `CellCount` with `SCRIPT_REFUSE_STACK`.
12. Every library file passes the body checks before it is appended: its words decode, every index is inside its own space, its branch targets and record entries are entries of its own block table, and every constant offset is inside its own data section. An unassigned opcode refuses with `SCRIPT_REFUSE_ENCODING`, an index or constant offset outside its space with `SCRIPT_REFUSE_OPERAND`, and a branch target or record entry that is not a block start with `SCRIPT_REFUSE_TARGET`.
13. The cells, the stack, the word copy, the data copy, the block table and the records are allocated, the body is copied, the linked bodies are appended and rebased - branch targets, block-table entries, cell indices, constant offsets, record `entry` and bases, and record operands - and the slot becomes Stopped or Running.
14. A description block whose hash does not match the file is logged and the load proceeds.
### Binding Record
A binding record is 12 bytes.

| Offset | Name | Size | Note |
| ------ | ---- | ---- | ---- |
| 0 | Target | uint32 | The field's `BlockInfo`: type 10bit, instance 6bit, field `uint8`, key `uint8`. |
| 4 | Cell | uint16 | The first cell of the range. |
| 6 | Length | uint8 | Cells in the range, at least 1. |
| 7 | Kind | uint8 | 0 reads the field into the cells, 1 writes the cells into the field. |
| 8 | `ValueInfo` | uint32 | The declared type `uint16`, size `uint8`, flags 8bit. |

A read binding copies `Length` cells from the field into the cells immediately before the script's dispatch, and a write binding copies them back immediately after it. The declared type and length are the compile-time view; the device compares them with the field's own metadata at load and never again.

Every binding in a file resolves, or the load fails by item: the refusal names the binding's index and the code (`SCRIPT_REFUSE_BINDING`, `SCRIPT_REFUSE_BINDING_TYPE`). Every other binding rule is the app's: several scripts may read one field, more than one write binding on a field is a warning, and no binding conflict is a device refusal. A write binding to a read-only field is the one exception, because the write cannot succeed.

A script that binds no field still runs: a script with only cells and a body is valid, and its values are reachable through the management CIDs.
### Refusal and Fault Codes
A failure names its kind. A refusal is a load result of `uint8` where 0 is a loaded script, and its record carries the offending item as a `uint16`.
#### Refusals
| Code | Name | Fires when |
| ---- | ---- | ---------- |
| 0 | `SCRIPT_REFUSE_NONE` | The script loaded. |
| 1 | `SCRIPT_REFUSE_ID` | The file id is outside the file table or no such file exists. |
| 2 | `SCRIPT_REFUSE_HEADER` | The header is short, or a part it declares lies outside the file. |
| 3 | `SCRIPT_REFUSE_ENCODING` | Properties bit 3 is clear, or an opcode is unassigned. |
| 4 | `SCRIPT_REFUSE_OCCUPIED` | The named slot already holds a loaded script. |
| 5 | `SCRIPT_REFUSE_STACK` | `StackDepth` is 0 or above this target's limit, or the cell space cannot be allocated. |
| 6 | `SCRIPT_REFUSE_LIBRARY` | A library file in the table is absent. |
| 7 | `SCRIPT_REFUSE_TARGET` | A branch target or a function entry is not a block-table entry, or lies outside the instruction-word part. |
| 8 | `SCRIPT_REFUSE_OPERAND` | A cell index, constant offset, function record index, block index or immediate lies outside its space. |
| 9 | `SCRIPT_REFUSE_POOL` | Reserved pending the shared constant file decision; no load produces it. |
| 10 | `SCRIPT_REFUSE_POOL_KEY` | Reserved pending the shared constant file decision; no load produces it. |
| 11 | `SCRIPT_REFUSE_POOL_TYPE` | Reserved pending the shared constant file decision; no load produces it. |
| 12 | `SCRIPT_REFUSE_BINDING` | A binding's block field is absent, or a write binding names a read-only field. |
| 13 | `SCRIPT_REFUSE_BINDING_TYPE` | A binding's declared type or length does not match its field. |
| 14 | `SCRIPT_REFUSE_MEMORY` | A loaded part cannot be allocated. |

| Code | Name | Note |
| ---- | ---- | ---- |
| 0x80 | `SCRIPT_WARN_POOL_CHANGED` | Reserved pending the shared constant file decision; no load logs it. |
| 0x81 | `SCRIPT_WARN_BODY_CHANGED` | Logged at load; the description block's hash differs from the file. |
#### Faults
A fault is a code with the word that produced it, held in the slot's fault record and returned by Management CID 3.

| Code | Name | Fires when |
| ---- | ---- | ---------- |
| 0 | `SCRIPT_ERR_NONE` | No error, and every result and fault code space starts at 1. |
| 1 | `SCRIPT_ERR_UNKNOWN_OP` | An unassigned word reached execution. |
| 2 | `SCRIPT_ERR_TYPE` | A domain failure: a negative base with a fractional exponent, an exponent above 64, or a `Number` result beyond the Q16.16 range. |
| 3 | `SCRIPT_ERR_OPERAND` | An operand outside its space: a zero divisor or modulus, a byte index above 3. |
| 4 | `SCRIPT_ERR_BOUNDS` | A word, cell or branch target outside the loaded copy. |
| 5 | `SCRIPT_ERR_STACK` | A push beyond `StackDepth`, a pop of an empty stack, or a ninth nested call. |
| 6 | `SCRIPT_ERR_REGISTER` | The status of a field operation the block registry refused. |
| 7 | `SCRIPT_ERR_TIMEOUT` | The status of a field operation that met its 500 ms deadline. |
| 8 | `SCRIPT_ERR_NOT_IMPL` | An instruction the loader accepted and this build does not implement. |

`SCRIPT_ERR_REGISTER` and `SCRIPT_ERR_TIMEOUT` reach a script as status words and never as faults, because an instruction that faces the outside world does not fault. Code 0 is universally no error, for a status and for a fault.
### What the App Owns
The app compiles, lays out and checks; the device executes what it is given.
- The cell layout, the frame overlay, the stack depth at every word, and the proof that one depth reaches each block.
- The block table, every branch target, every function record and the order of the records.
- Where a function is inlined and where it is linked, the `Call` and `Return` sites, and every word the author does not write.
- Container element arithmetic, conversions and folds.
- The data section: every constant, its data-word offset, the deduplication of equal values and the split of a wide literal into one data word per cell.
- The description block's payload, the hash comparison, and every warning: a field written by two scripts, or a value the device would silently reinterpret.
- Upload refusal: a file that fails the proofs above is never written, so a load refusal means the device found something the app could not see.
### Management Commands (050x)
| Name | ID | Request | Response | Note |
| ---- | -- | ------- | -------- | ---- |
| Get currently loaded scripts | 0 | - | Fragmentation, slot map (uint16 per slot) | A file id per slot, `0xFFFF` for an empty slot, in slot order. |
| Load Script | 1 | Script File ID (uint16), Slot (uint8) | Refusal code (uint8), Item (uint16) | Fails on an occupied slot. |
| Unload script | 2 | Script ID | Result code (uint8) | Reports the code only. |
| Read state | 3 | Script ID | Report record | See Report Record. |
| Set state | 4 | Script ID, action | Result code (uint8) | The action drives start, stop, pause and resume; start clears the fault. |
| Read internal state | 5 | Script ID | Fragmentation, Call stack, Cell space (stream) | Editor debug; fragmented. |
| Move to instruction | 6 | Script ID, Instruction word offset (uint32) | Result code (uint8) | Editor debug. |
| Write Variable | 7 | Script ID, Cell index (uint16), Value (uint32) | Result code (uint8) | Editor debug. |

In CIDs 3-7 the script id is the loaded slot id, and the file id and the slot are independent. CIDs 0 and 5 both exceed one frame and stream through [[Services/App Interface|the app interface]]'s fragmentation. CIDs 2, 4, 6 and 7 answer with a result code: 0 when the request was carried out, `SCRIPT_REFUSE_ID` for a slot that holds no script, and `SCRIPT_REFUSE_OPERAND` for an argument outside its space.
#### Report Record
| Name | Size | Note |
| ---- | ---- | ---- |
| State | uint8 | Script state. |
| Depth | uint8 | Call depth. |
| Word | uint16 | The instruction-word pointer, the deepest frame's position. |
| Instruction | uint32 | Only on a fault: the 16-bit instruction word that faulted in bits 15-0, 0 above; 0 for an engine-level fault. |
| Error | uint32 | Only on a fault: the fault code. |

No valid instruction word has an opcode of 0, because `Set` is retired, so 0 in the instruction field means the engine faulted outside any instruction. At a `load-failed` slot the record carries the refusal instead: `Error` holds the refusal code and `Instruction` the item.

CID 5 returns the cell space and the call stack of return words, deepest first.
### Rules That Carry Over
| Rule | In This Model |
| ---- | ------------- |
| One iteration per pass | A backward branch ends the pass: a `While` body advances one iteration. |
| Recursion refused | The app refuses a cyclic call graph and a depth above 8; a ninth call faults. |
| Functions linked, not copied | A library body's words and cells are appended at load; the file does not contain them. |
| Reserved opcode numbers | A retired number stays reserved, is never reused, and is refused at load. |
| External instructions never fault | A field operation, a `Log` and a script verb carry a status word. |
| Outputs are a safe provider surface | A script writes only the fields it binds, and a second writer is an app warning. |
| State verbs stay separate | Start, stop, pause and resume are actions, not values of one instruction. |
| Start resets | `Start` clears the fault, the word pointer, the stack and the call depth. |
| Boot load is deterministic | The declared slot, never the identity slot or the first free one. |
| An occupied slot refuses a load | Loading is never destructive; the app unloads first. |
| References stay positional | A binding names a `BlockInfo`; there is no name binding and no file versioning. |
| UI information stays app-only | The description block's payload is opaque to the device. |
| A loaded script is copied into RAM | The VM executes its own copy and never aliases storage. |
