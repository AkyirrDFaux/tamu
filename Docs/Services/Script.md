Use define `USE_SCRIPTS`.

A script is a stored program run by a stack machine in the device's main loop, held in its own file `SCR_XXX` with a file id in 0x000-0xFFF and preloaded into RAM before it runs. The machine has a cell space of untyped 32-bit cells, a 32-cell stack, links to block fields, and a data section of constants behind its code. Its types exist only in the app's metadata, and its values are reachable through its description block and the fields its links name, never through [Register](Register.md). It has no runtime types: no instruction reads a type, converts by one or dispatches on one. It has no fields and no keys of its own; its outputs are writes to fields that [Register](Register.md) already holds. It has no migration: the app recompiles stored scripts from the setup archive, and a file in the previous instruction format is refused at load. The source language that compiles to this format is [Script Language](Script%20Language.md).
### Model
A script is a cell space, a stack, a set of links, a body and a data section.
- A cell is 32 bits and carries no type on the device. `Number`, `Index`, `Bool`, `Colour` and the containers are compile-time views of the same cells ([Data Formats](../Data%20Formats.md)).
- The stack carries the operands and results of the instruction being executed. It holds no frame, and every value that outlives an instruction lives in a cell.
- A link is one block field, named by a block index, a field index and key, a byte offset into the field and a byte length. It is a description of an address: a read moves the field's bytes onto the stack and a write moves cells into the field, so the field itself is what changes ([Register](Register.md)).
- The body is a run of 4-byte instructions, each an opcode word and a parameter word; the data section sits behind it, and the description block appended to the file carries the names, types and prose the app shows.

The Scripts range is retired, and the addresses it held are absorbed into the dynamic range.
### Memory Layout
#### Cell Space
The cell space is `CellCount` cells of 4 bytes, little endian, indexed from 0 and 4-byte aligned by construction. A cell holds one scalar or one cell of a flattened container: a container occupies adjacent cells from its declared index, with no padding between elements. `CellCount` is a `uint16` and covers the cells of the script's own bodies and of every linked body; a link occupies no cell, because it holds an address rather than a copy. The loader checks it against the target's cell budget `SCR_CELL_BUDGET`, 4096 cells, and the app checks that total at compile time. The budget is a chosen limit, not a figure the format derives.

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

The dictionary and device types of [Data Formats](../Data%20Formats.md) are not cell types and do not appear in a script, and no value crosses the end of the cell space. A function's frame is the cell range its body uses for its locals: the app allocates every frame in the one cell space and the device allocates nothing per call. Two frames share cells only when neither function can reach the other in the call graph, and recursion is refused, so a frame is never live twice.
#### Stack
The stack is `SCRIPT_STACK_CELLS` cells of 4 bytes: a constant of 32 cells, 128 B per loaded script. The file declares `StackDepth` in its header, the maximum depth the app proved, and a file that declares 0 or more than 32 cells is refused at load. Only the loaded file's `StackDepth` is authoritative: the app proves the combined depth across the whole call graph, libraries included, and writes that one number here. A library's own `StackDepth` is checked only to confirm it does not exceed the calling file's, and it never adds to it. Every push compares the depth against `StackDepth`.

A vector operation holds both its operands and its result on this stack, so it needs `2n` cells plus its own temporaries, and the app splits a vector wider than the stack allows into runs: a bare vector addition reaches about `n` = 15 before the temporaries run out. The size is the named constant `SCRIPT_STACK_CELLS`, 32 cells; a per-script size is a change to that one constant.

Every instruction has one fixed stack effect, so the depth at a given instruction is one number for every path that reaches it. The app proves that depth at every instruction before the file is written and places the maximum in the header; the device only compares each push against it. The stack carries one instruction's work: operands, partial results and the results a callee leaves. The return word of a call lives on the call stack, which holds 8, and a ninth nested call faults.
#### Function Entries
A library file carries an entry table of 4-byte entries, one per function it exports; a script carries none, because a local function is compiled into its own body.

| Name | Size | Note |
| ---- | ---- | ---- |
| `entry` | uint16 | Instruction index of the body's first instruction, in the library's own instruction array. |
| `in_count` | uint8 | Words the caller pushes before the call. |
| `out_count` | uint8 | Words the callee leaves on the stack. |

An entry table is what a caller links to: `CallLib` names an entry by its library's slot and the entry's index, and the loader resolves `entry` from the table the library itself carries, so a caller states no count about a file it does not own. A local function needs no entry at run time, because `Call` carries its instruction index and the arguments are already on the stack.

An entry carries no argument or result address: with a stack, the arguments are where the calling convention puts them. Arguments are pushed left to right before the call, results are left on the stack left to right, and the callee pops its arguments in push order. A call site therefore pops `in_count` words and pushes `out_count`, fixed by the callee the app compiled in; a library's entry states the two numbers for it, and a local body's are the app's alone.
#### Loaded Script
A loaded slot holds the cell space, the `SCRIPT_STACK_CELLS` cells of the stack, the fault record and a copy of the body: this file's instructions, data words and link descriptions, sized as in the file, plus the instructions and data of every linked body, and one resolved address and one writability flag per link, in the slot's own address table. It is allocated once at load, as one block, and never resized or shared; a failed allocation is refused with `SCRIPT_REFUSE_MEMORY` and the byte count it asked for as its item. The appended bodies share this file's address spaces and each of those is 16 bits, so a file and its libraries above 65,535 instructions or 65,535 data words in total cannot be represented and are refused with `SCRIPT_REFUSE_MEMORY` and item `0xFFFF`.

The body is copied into RAM at load and the VM executes that copy. Rewriting the stored file under a running script cannot reach it.
### Execution Model
#### States
| State | Value | Definition |
| ----- | ----- | ---------- |
| Stopped | 0 | At instruction 0, waiting to be started. |
| Running | 1 | Executing instructions. |
| Paused | 2 | Halted by a request, instruction pointer above 0. |
| Waiting | 3 | Parked on a time or a condition. |
| Finished | 4 | Reached a `Halt`. |
| Error | 5 | Stopped by a fault; the fault record names the instruction and the code. |
| Reserved-but-not-ready | 6 | The slot exists and cannot run yet; it leaves by becoming Stopped or by being released. |
| Load-failed | 7 | The load was refused and the slot holds the refusal record only: no cells, no stack, no words. |
#### One Pass
The script service is ticked once per main-loop pass, after the subscription tick. Each active slot is dispatched once per pass, in slot order, and no slot is skipped.

A dispatch runs instructions from the current one until the script reaches `Halt`, a `Yield` ends it, an instruction parks it, a fault stops it, or it runs past its instruction budget. A loop therefore advances as far as its author allows in one pass, and `Yield` is the only word that gives the rest of the pass up.

`Yield` parks the script until the next pass and does no further work in this one, and its stack effect is empty.

The backstop is a per-dispatch budget of 2,048 instructions, and the counter resets at the start of every dispatch. A dispatch that would run past it faults with `SCRIPT_ERR_BUDGET` rather than parking, so a loop the app failed to yield is visible instead of looking like smooth running.
#### Slot Order
Slot order decides what a script sees in a pass. A write lands at the instruction that runs it, and each slot is dispatched once in order, so a lower slot's write is visible to a higher slot in the same pass and to a lower slot in the next pass. Two scripts writing one field resolve to the higher slot per pass, and the app flags the pair as a warning.
#### Waiting
`Delay` parks the script until a wake time and yields; each pass costs one comparison and, when due, the script returns to Running at the next word. A span of 0 parks the script until the next pass.

`WaitUntil` pops its condition, and on a zero it parks the script with the instruction pointer at its target, so the condition is recomputed from the target on every pass; the first non-zero result returns the script to Running.

A foreign field operation answers in its own dispatch with its status word, and that status carries `SCRIPT_ERR_TIMEOUT` when the reply does not come within 500 ms. An instruction that parks does no further work in that pass, and a parked slot costs what its check costs: one comparison for time, and one condition for `WaitUntil`.
#### Faults
A fault sets the state to Error, records the offending instruction and its code on the slot, writes one log entry through [Log Handler](Log%20Handler.md), and stops the slot at the fault. The writes before the fault have landed and the ones after it never run, so a fault is not undone. `Start` clears the fault and restarts at instruction 0, and `Unload` discards the slot.

An instruction that faces the outside world reports its outcome as a status word and does not fault, with one exception: a local field access whose link no longer resolves faults with `SCRIPT_ERR_ACCESS`, because it has no value to give. Only an internal failure and that access set Error.
#### Proven by the App
Before the file is written, the app proves the stack depth at every instruction and that one depth reaches every branch target and every call, that no two live frames share a cell, that every cell index and constant offset exists, and that every body ends with `Return` and the main body with `Halt`. A file that fails these proofs is never written, so a load refusal means the device found something the app could not see. The device re-checks what the file makes cheap at load: index ranges, branch and call targets, library function indices, constant offsets, and every link against the metadata [Register](Register.md) holds. It trusts the depth the app computed and guards it with one comparison per push.
### Instruction Encoding
#### Instruction Format
An instruction is exactly two words, 4 bytes: an opcode word and a parameter word, each 16 bits and little endian. The opcode word carries the opcode byte in bits 15-8 and 0 in bits 7-0. The parameter word carries the instruction's one parameter, and 0 where the opcode has none, so every instruction is 4 bytes and the instruction part is addressed by index.

A parameter carries no type tag: the opcode fixes its space and its width. The spaces are these.
- A branch target is an instruction index in the instruction-word part, which holds at most 65,535 instructions - 256 KB at 4 B per instruction. A `Call`'s parameter is one, and so is every entry a library's table holds.
- A library function reference is the library slot in the high 4 bits and the function index in the low 12: the slot indexes this file's library table, so a file names at most 16 libraries, and the index counts entries in that library's own table, so it addresses at most 4,096 functions of one library.
- A cell index is 16 bits, so the addressable cell space is 65,536 cells, and `CellCount` is a `uint16` that counts the whole loaded cell space.
- A constant is a data-word offset in the data section. One data word is 4 bytes and holds one constant or one cell of a wide literal.
- A literal is the parameter word, sign-extended into the 32-bit cell; a value outside -32,768 to 32,767 is a constant in the data section.
- A transfer count is the parameter word, up to 65,535 cells; the instruction's stack effect fixes how many it moves.
- An operand count is the parameter word, which allows up to 65,535; the stack bounds it far below that, since a vector operation needs `2n` cells of the 32-cell stack. It is `n` cells for a scalar operation whose fold is well defined and stated - `Subtract` and `Divide` fold left to right from the deepest cell - and `2n` for a vector operation, whose stack effects the instruction table carries.
- A field access is the link index in the high byte and the cells to move in the low byte, so a file declares at most 255 links and one access moves at most 255 cells. The load bounds the count by the link's length and by `StackDepth`.

A field access names a link and the cells it moves. The load checks that count against the link's own byte length, which [Register](Register.md) holds, so no access moves more than its field and the effect at every site is static.
### Instruction Set
An opcode is one byte, held in bits 15-8 of the opcode word: the category in bits 7-5 and the instruction number in bits 4-0, so the byte is `category << 5 | number`. A binary operation takes its left operand from the deeper cell and its right operand from the top of the stack; an operation that takes a count pops its operands in the same order, the first operand deepest.

The categories are Math 0, Logic 1, Flow 2, Time 3, Service 4, Compose 5, Stack 6 and Conversion 7. Math holds arithmetic and the trigonometry opcode, Logic booleans and comparison, Flow branches and halting, Time parking and the clock, Service field access and script verbs, Stack the stack manipulation opcodes, and Conversion the representation changes the writer's type forces; Compose is retired with the container symbols.

An opcode number keeps its value reserved when it is retired and is never reused. A retired or unassigned opcode is refused at load, never executed.
#### Instructions
| Category | Mnemonic | Opcode word | Parameter | Pop | Push | Note | Fault |
| -------- | -------- | ----------- | --------- | --- | ---- | ---- | ----- |
| Math | `Modulo` | 0x0500 | 0 | 2 | 1 | Integer remainder, the left operand the dividend. | `OPERAND` on a zero modulus |
| Math | `Minimum` | 0x0600 | `Count` | `n` | 1 | The smallest of the `n` cells. | - |
| Math | `Maximum` | 0x0700 | `Count` | `n` | 1 | The largest of the `n` cells. | - |
| Math | `Absolute` | 0x0900 | 0 | 1 | 1 | The magnitude of a Q16.16 value. | - |
| Math | `Limit` | 0x0A00 | 0 | 3 | 1 | Clamp; the order is value, minimum, maximum with the maximum on top. | - |
| Math | `Transform` | 0x0B00 | 0 | 6 | 6 | 2x3 matrix from rotation, offset x, offset y, scale x, scale y, skew; result row-major, first cell deepest. | `TYPE` on a result outside the Q16.16 range |
| Math | `Add` | 0x0C00 | `Count` | `n` | 1 | Q16.16 addition of the `n` cells. | - |
| Math | `Subtract` | 0x0D00 | `Count` | `n` | 1 | Q16.16 subtraction of the `n` cells, folded left to right from the deepest, so the order matters. | - |
| Math | `Multiply` | 0x0E00 | `Count` | `n` | 1 | Q16.16 multiplication of the `n` cells. | - |
| Math | `Divide` | 0x0F00 | `Count` | `n` | 1 | Q16.16 division of the `n` cells, folded left to right from the deepest, so the order matters. | `OPERAND` on a zero divisor |
| Math | `Power` | 0x1000 | 0 | 2 | 1 | Base, exponent; the exponent's integer part is at most 64. | `TYPE` on a negative base with a fractional exponent or an exponent above 64 |
| Math | `Negate` | 0x1100 | 0 | 1 | 1 | Sign change. | - |
| Math | `AddV` | 0x1200 | `Count` | `2n` | `n` | Element-wise Q16.16 addition of two vectors of `n` elements. | - |
| Math | `SubV` | 0x1300 | `Count` | `2n` | `n` | Element-wise Q16.16 subtraction. | - |
| Math | `MulV` | 0x1400 | `Count` | `2n` | `n` | Element-wise Q16.16 multiplication. | - |
| Math | `DivV` | 0x1500 | `Count` | `2n` | `n` | Element-wise Q16.16 division. | `OPERAND` on a zero divisor element |
| Math | `MinV` | 0x1600 | `Count` | `2n` | `n` | The smaller of each pair of elements. | - |
| Math | `MaxV` | 0x1700 | `Count` | `2n` | `n` | The larger of each pair of elements. | - |
| Logic | `Select` | 0x2C00 | 0 | 3 | 1 | Condition, value for true, value for false with the last on top. | - |
| Logic | `And` | 0x2D00 | `Count` | `n` | 1 | Boolean and of the `n` 0 or 1 cells. | - |
| Logic | `Or` | 0x2E00 | `Count` | `n` | 1 | Boolean or of the `n` 0 or 1 cells. | - |
| Logic | `Xor` | 0x2F00 | 0 | 2 | 1 | Boolean exclusive or. | - |
| Logic | `Not` | 0x3000 | 0 | 1 | 1 | 1 for a zero cell, 0 otherwise. | - |
| Logic | `Equal` | 0x3100 | 0 | 2 | 1 | 1 when the cells are equal. | - |
| Logic | `NotEqual` | 0x3200 | 0 | 2 | 1 | 1 when they differ. | - |
| Logic | `Less` | 0x3300 | 0 | 2 | 1 | Signed comparison of the two cells. | - |
| Logic | `LessOrEqual` | 0x3400 | 0 | 2 | 1 | Signed comparison. | - |
| Logic | `Greater` | 0x3500 | 0 | 2 | 1 | Signed comparison. | - |
| Logic | `GreaterOrEqual` | 0x3600 | 0 | 2 | 1 | Signed comparison. | - |
| Flow | `If` | 0x4000 | Branch target | 1 | 0 | Jumps to the target when the popped cell is 0. | `BOUNDS` on a target outside the instruction-word part |
| Flow | `While` | 0x4100 | Branch target | 1 | 0 | Jumps to the target when the popped cell is 0; a non-zero cell falls through into the body. | `BOUNDS` on a target outside the instruction-word part |
| Flow | `Jump` | 0x4300 | Branch target | 0 | 0 | Unconditional jump. | `BOUNDS` on a target outside the instruction-word part |
| Flow | `Call` | 0x4400 | Branch target | `in_count` | `out_count` | Pushes the return word on the call stack and jumps to the callee's entry; the callee pops its arguments in push order and leaves `out_count` results, both counts the app proved when it compiled the body in. | `STACK` on a ninth nested call; `BOUNDS` on a target outside the instruction-word part |
| Flow | `Return` | 0x4500 | 0 | 0 | 0 | Pops the return word from the call stack and jumps to it, with the callee's results on the stack. | `STACK` on an empty call stack |
| Flow | `Halt` | 0x4600 | 0 | 0 | 0 | The script enters Finished at this instruction. | - |
| Flow | `CallLib` | 0x4700 | Library slot, function index | `in_count` | `out_count` | Pushes the return word on the call stack and jumps to the entry the loader resolved for the pair; the counts are that entry's, and the callee pops its arguments in push order and leaves `out_count` results. | `STACK` on a ninth nested call |
| Time | `Delay` | 0x6000 | Span | 0 | 0 | Parks the script until the span has elapsed and yields. | - |
| Time | `WaitUntil` | 0x6100 | Branch target | 1 | 0 | Parks the script on a zero condition with the instruction pointer at the target; a non-zero condition falls through. | `BOUNDS` on a target outside the instruction-word part |
| Time | `GetTime` | 0x6200 | 0 | 0 | 1 | Pushes the millisecond counter as a signed 32-bit integer. | - |
| Time | `Yield` | 0x6300 | 0 | 0 | 0 | Parks the script until the next pass and does no further work in this one. | - |
| Service | `Log` | 0x8000 | 0 | 1 | 0 | Writes one log entry carrying the popped 32-bit code. | - |
| Service | `ReadField` | 0x8100 | Link, cells | 0 | `count` | Reads `count` cells through the link onto the stack, the first cell deepest. | `ACCESS` on a link with no address |
| Service | `WriteField` | 0x8200 | Link, cells | `count` | 0 | Writes `count` cells through the link into the field, the first cell lowest. | `ACCESS` on a link with no address or on a field that is read-only |
| Service | `Nop` | 0x8400 | 0 | 0 | 0 | Does nothing. | - |
| Service | `ReadFieldForeign` | 0x8500 | Constant offset | `count + 1` | `count + 1` | Reads a field on another device and pushes the values then the status; the device address is the deepest of the `count + 1` words it pops. | - |
| Service | `WriteFieldForeign` | 0x8600 | Constant offset | `count + 1` | 1 | Writes a field on another device and pushes the status; the device address is the deepest of the `count + 1` words it pops. | - |
| Service | `LoadScript` | 0x8700 | 0 | 2 | 1 | Loads a file into a slot; the file id is deeper, the slot on top, and the result is Management CID 1. | - |
| Service | `UnloadScript` | 0x8800 | 0 | 1 | 1 | Unloads a slot; the result is Management CID 2. | - |
| Service | `Start` | 0x8900 | 0 | 1 | 1 | Starts a slot, clearing its fault, its instruction pointer, its stack and its call depth. | - |
| Service | `Stop` | 0x8A00 | 0 | 1 | 1 | Stops a slot. | - |
| Service | `Pause` | 0x8B00 | 0 | 1 | 1 | Pauses a slot. | - |
| Service | `Resume` | 0x8C00 | 0 | 1 | 1 | Resumes a slot. | - |
| Service | `Error` | 0x8D00 | Code | 0 | 0 | Writes the log entry and enters Error with the parameter as its code. | - |
| Service | `ReportInfo` | 0x8E00 | 0 | 0 | 0 | Logs the script's state and carries on. | - |
| Service | `RenderRead` | 0x9000 | 0 | 3 | 1 | Reads one operand word of a render instruction; the buffer index, the handle and the word offset are popped, index deepest. Pushes the word. | `LINK` when the index, the handle or the offset is not one the buffer holds | - |
| Service | `RenderWrite` | 0x9100 | 0 | 4 | 1 | Writes one operand word; index, handle, word offset and value are popped, index deepest. The renderer applies it as one operation. | `LINK` on a handle or an offset the buffer does not hold | - |
| Service | `RenderPush` | 0x9200 | `Count` | `count + 3` | 1 | Inserts an instruction behind a handle: index, the handle to insert behind (0 is the front), then `count` words of the instruction itself, deepest first. Pushes the new handle. | `LINK` on a missing handle; `OPERAND` when the instruction does not fit the buffer | - |
| Service | `RenderPull` | 0x9300 | 0 | 2 | 1 | Removes an instruction: the buffer index and the handle are popped. Pushes 1 when it was removed, 0 when the handle was not there. | - |
| Stack | `Drop` | 0xC000 | 0 | 1 | 0 | Discards the top word, used for a status the author ignores. | `STACK` on an empty stack |
| Stack | `Push` | 0xC100 | Cell index | 0 | 1 | Pushes the cell's value. | `OPERAND` on an index at or above `CellCount` |
| Stack | `Store` | 0xC200 | Cell index | 1 | 0 | Pops the value into the cell. | `STACK` on an empty stack; `OPERAND` on an index at or above `CellCount` |
| Stack | `PushConst` | 0xC300 | Constant offset | 0 | 1 | Pushes the data word at that offset in the data section. | `OPERAND` on an offset at or above `DataCount` |
| Stack | `PushImm` | 0xC400 | Literal | 0 | 1 | Pushes the parameter word, sign-extended to 32 bits. | - |
| Stack | `Copy` | 0xC500 | Count | 2 | 0 | Copies `count` cells within the cell space, from the source index the deeper of the two words it pops to the destination index on top, the first cell into the lowest destination cell. | `OPERAND` on a range outside the cell space |
| Stack | `PushN` | 0xC600 | Count | 1 | `count` | Pushes `count` consecutive cells from the index on top of the stack, the first cell deepest. | `STACK` on a push beyond `StackDepth`; `OPERAND` on a range outside the cell space |
| Stack | `PullN` | 0xC700 | Count | `count + 1` | 0 | Pops `count` words into consecutive cells from the index, which is the deepest word it pops; the first cell receives the word above it. | `STACK` on an empty stack; `OPERAND` on a range outside the cell space |
| Stack | `CopyFromConst` | 0xC800 | Count | 2 | 0 | Copies `count` data words into cells from the destination index on top of the stack, the constant offset beneath it, the first data word into the lowest cell. | `OPERAND` on a range outside the data section or the cell space |
| Conversion | `IntToNumber` | 0xE000 | 0 | 1 | 1 | `Index` to Q16.16. | `TYPE` on a value beyond the Q16.16 range |
| Conversion | `NumberToInt` | 0xE100 | 0 | 1 | 1 | Q16.16 to `Index`, rounding toward zero. | - |
| Conversion | `ToBool` | 0xE200 | 0 | 1 | 1 | 0 stays 0, any other cell becomes 1. | - |
| Conversion | `ByteGet` | 0xE300 | 0 | 2 | 1 | Cell and byte index 0-3, pushes the byte as 0-255. | `OPERAND` on an index above 3 |
| Conversion | `BytePut` | 0xE400 | 0 | 3 | 1 | Cell, byte index and byte, pushes the edited cell. | `OPERAND` on an index above 3 |

An operation is n-ary when its fold is well defined and stated: it takes its count from the parameter word and reduces `n` cells to one, `n` of 1 returns the top cell, and the app emits at least 2. `Add`, `Multiply`, `Minimum`, `Maximum`, `And` and `Or` fold in any order, and `Subtract` and `Divide` fold left to right from the deepest cell, so `Subtract 4` over `a b c d` is `(((a - b) - c) - d)` and `Divide 4` likewise. `Modulo`, `Power`, `Negate`, `Limit`, `Select`, `Transform`, `Xor`, `Not`, the six comparisons and every conversion keep the arity the table gives, because a chained remainder means nothing and a chained exponent is a right fold nobody means.

A comparison pushes 0 or 1 and compares the cells as signed 32-bit values; the app guarantees both sides carry the same representation, so Q16.16 and integer cells are never mixed at one site. A matrix arithmetic operation is one vector instruction per row, emitted by the app, and the app pushes 0 for `Transform` skew when the transform has none, so the arity stays six.

A vector instruction takes its element count in the parameter word and both operand vectors from the stack: the two vectors are pushed first, element 0 of each deepest, and the operation pops `2n` cells and pushes the `n` cells of the result in element order, element 0 deepest. A vector operation addresses nothing, and its result arrives on the stack where its operands were. `AddV`, `SubV`, `MulV`, `DivV`, `MinV` and `MaxV` are the whole vector set: `And`, `Or`, `Xor`, `Not`, the comparisons and `ToBool` stay scalar, so no vector logical operation exists.

A basic block is a run of instructions with one entry and one exit: a branch target starts one, and a jump, a return or a branch ends one. An `If` needs no terminator, because its target is the instruction after the region it guards. A `While` body ends with a `Jump` to the first instruction of the loop header, which is the condition code: that code runs again and pushes a condition for the `While` instruction that follows it, so every iteration pops a condition of its own.

`GetTime` pushes a plain integer, and the app converts it where a `Number` is expected, refusing the conversion where the count would exceed a Q16.16 integer part of 32,767 s. `Delay`'s parameter word is the span, 0-65,535 ms.

A local field access pushes the cells it read or consumes the cells it writes, and neither kind pushes a status: the load proved the link, so the instruction either runs or faults. The two foreign operations keep a status word and carry their values beneath it, so a read of another device's field pushes its values and then its status, and a write pushes the status alone. A foreign operation that cannot complete pushes its full effect: the status word carries `SCRIPT_ERR_TIMEOUT` or `SCRIPT_ERR_REGISTER` and the value words are 0, so the stack effect is identical whichever path ran. A script verb that fails pushes its refusal code as the status word (see Refusal and Fault Codes).

`Error`'s parameter word holds the code, and its low 8 bits are the fault code, because the fault record's code is a `uint8`. Start, stop, pause and resume are separate verbs, not values of one instruction.

`Push`, `PushN` and `PushConst` move cells onto the stack, `Store` and `PullN` move them back, and `PushImm` pushes a literal. An assignment is one of the pushes followed by a `Store`, and a value used twice is pushed twice.

`Copy` and `CopyFromConst` are the two range copies, and pop 2 push 0 is why they are copies and not pushes: the destination index is on top of the stack and the source index or constant offset beneath it. A container store and a move of several cells between cells use `Copy`, and a copy whose source is a run of data words uses `CopyFromConst`. The count is the parameter word, so one copy moves up to 65,535 cells.

`Call` and `CallLib` both push the return word on the call stack and jump to a first instruction, and the parameter is the whole difference: `Call` carries the instruction index of a function compiled into this body, patched like a branch target, and `CallLib` carries the library slot in the high 4 bits and the function index in the low 12. The loader refuses a `CallLib` whose slot is at or above `LibraryCount` or whose index is at or above that library's `FunctionCount`, with `SCRIPT_REFUSE_TARGET` and the parameter word as its item, so a bad pair never reaches execution; it then replaces the pair with the instruction index of the resolved entry, so the call costs one jump whichever opcode names it.

Every other conversion is statically decidable and is lowered to nothing by the app. Q8.8 does not appear: a literal that was Q8.8 is a Q16.16 constant, and the eight distinct values the rig uses are exact in Q16.16.
#### Retired and Reserved
| Category | Opcode bytes | Retired as |
| -------- | ------------ | ---------- |
| Math | 0x00 | `Set`, replaced by `Push`, `PushImm`, `PushConst` and `Store`. |
| Math | 0x01-0x04 | The previous Add, Subtract, Multiply and Divide. |
| Math | 0x08 | `Neg`. |
| Logic | 0x20-0x2B | The expression comparison and logic operators. |
| Flow | 0x42 | The previous loop terminator, replaced by `Jump`. |
| Service | 0x83 | The previous state instruction. |
| Compose | 0xA0-0xBF | `Compose` and `Extract` retired; the category is unassigned. |
| Stack, Conversion | Every other value | Unassigned; only a retired number is reserved. |
#### Emitted by the App
These instructions are produced by the app rather than written by an author.
- A `Yield` at every loop back edge, which reproduces one iteration per pass, and a `Yield` wherever an author asks for one.
- Every branch target, every `Jump` that closes a `While` body, the cell indices a `Copy` reads from the stack, the arguments a call site pushes, the instruction index a `Call` carries, the library slot and function index a `CallLib` carries, plus `Halt` at the end of the main body and `Return` at the end of every function body.
- `Drop` for a status the author ignores, and a conversion word where the written representation differs from the stored one, which is `IntToNumber`, `NumberToInt`, `ToBool`, `ByteGet` or `BytePut` and nothing else.
- Container element access as cell arithmetic: an element read is a `Push` of the cell at the container's index plus the element offset, and a container store is one `Store` per cell in descending cell order or one `Copy` of a cell range. No `Compose` or `Extract` word exists.
- An authored n-ary `Minimum`, `Maximum`, `And` or `Or` is one instruction whose parameter is its operand count, and an element-wise container operation is one vector instruction of the container's element count, whose two operand vectors the app pushes before it and whose result it stores.
- The `PushImm` of a zero for `Transform` when the transform has no skew, and the data section: one data word per constant, one data word per cell of a wide literal, and the offset each `PushConst` and `CopyFromConst` carries.
### File Format
#### Script File
A script file is a 32-byte header followed by its parts in the order below. The header and the library table run together with no padding between them, so an odd `LibraryCount` leaves the code at 2 mod 4 and the padding lands once, before the code. Instructions and data words are 4 bytes and a binding record is 8 bytes, so every part behind the code is a whole number of 4-byte units and no further padding falls between them. The description block alone is arbitrary bytes, and it is last, so nothing follows it that needs aligning.

| Part | Size | Note |
| ---- | ---- | ---- |
| Header | 32 B | Below. |
| Library table | `LibraryCount` x 2 B | File ids, in link order. |
| Code | `InstructionCount` x 4 B | The code: this file's instructions, an opcode word and a parameter word each. |
| Data section | `DataCount` x 4 B | The constants, one data word each. |
| Binding records | `BindingCount` x 8 B | The link descriptions, Binding Record below. |
| Description block | `DescriptionLength` B | Absent when the length is 0. |

A library file carries no library table and no binding records, so its entry table of `FunctionCount` x 4 B entries starts at offset 32, directly behind its header, and its code follows it.

The code comes first and the data section directly behind it. The code starts at 32 plus the library table, rounded up to a 4-byte boundary; the data section starts at the code's end, `4 x InstructionCount` bytes later. A constant's offset counts data words from the first data word, so the first constant is offset 0 and the last is `DataCount` - 1. A branch target and a library's entry index instructions from the first instruction in the same way.
#### Header
| Offset | Name                 | Size   | Note                                                                            |
| ------ | -------------------- | ------ | ------------------------------------------------------------------------------- |
| 0      | Properties           | uint16 | Below.                                                                          |
| 2      | `CellCount`          | uint16 | Cells of the loaded cell space, this file's own bodies and every linked body; a link occupies none. |
| 4      | `LocalCellCount`     | uint16 | Cells of this file's own bodies.                                                |
| 6      | `StackDepth`         | uint8  | Cells the app proved across the whole call graph, 1-32.                         |
| 7      | `FunctionCount`      | uint8  | Entries in this file's entry table: a library's own functions, 0 in a script.   |
| 8      | Reserved             | uint8  | 0.                                                                              |
| 9      | `LibraryCount`       | uint8  | Files in the library table, 0 in a library and at most 16.                      |
| 10     | `BindingCount`       | uint8  | Records in the binding table.                                                   |
| 11     | Reserved             | uint8  | 0.                                                                              |
| 12     | `InstructionCount`   | uint16 | This file's own instructions, 4 B each, at most 65,535.                         |
| 14     | Reserved             | uint16 | 0.                                                                              |
| 16     | `DataCount`          | uint16 | Data words in the data section, 4 B each.                                       |
| 18     | `ConstantFileId`     | uint16 | The device-scope constant file the script shares, `0xFFFF` when it shares none. |
| 20     | `DescriptionLength`  | uint32 | Bytes of the description block, 0 when absent.                                  |
| 24     | `ConstantHash`       | uint32 | Hash of the constant file `ConstantFileId` names, 0 when that id is `0xFFFF`.   |
| 28     | Reserved             | uint32 | 0.                                                                              |

| Flag | Description |
| ---- | ----------- |
| Load on boot (bit 0) | Loads the script at boot into the declared slot, never the identity slot or the first free one. |
| Run on load (bit 1) | Runs the script as soon as it is loaded. |
| Function library (bit 2) | The file is a function library, not a script. |
| Encoding (bit 3) | Set by this format; a file without it is refused. |
| Reserved (bit 4) | Not used by a script file. |
| Slot (bits 8-15) | The uint8 slot a load-on-boot script loads into. |

The header's fields fill its 32 bytes exactly, and there is one count relation, the cell one: `CellCount` = `LocalCellCount` + the sum of the `CellCount` of every file in the library table. A broken relation, or a `LocalCellCount` above `CellCount`, is refused with `SCRIPT_REFUSE_STACK` and the value that failed. The function count is no relation between files: a caller states no count of a file it does not own, so `Call` carries the callee's instruction index and `CallLib` a slot and an index the loader resolves against the callee's own entry table. A script states 0 in `FunctionCount` and a library states 0 in `LibraryCount`, because the entry table belongs to a library and the library table to a script; a `LibraryCount` above 16 exceeds the 4-bit slot a `CallLib` carries, and either is refused with `SCRIPT_REFUSE_HEADER` and the file id. A library's `entry` indexes that library's own instruction array, so the loader checks an entry against the array it belongs to.

A header whose `Reserved` field is not 0, or whose `DescriptionLength` is 1-3 - too short for the description block's 4-byte hash - is inconsistent and refused with `SCRIPT_REFUSE_HEADER`.
#### Body
The instructions are the body, and the data section behind them is read from the same file. An instruction is decoded by the opcode in the high byte of its first word, and its second word is the parameter, so the body decodes from its first word alone.

A branch target, a `Call` target and a library entry are instruction indices, and every instruction is two words, so a target inside an instruction is impossible by arithmetic. The loader checks that a target lies inside the instruction-word part and nothing more.

A body's addresses are checked against its own counts: this file's cell indices against `LocalCellCount` and its constant offsets against `DataCount`, a library's against that library's own `CellCount` and `DataCount`. A link is checked against the field instead, because it names no cell of the loaded space: its offset and length lie inside the field's value, which [Register](Register.md) holds.

A library body is linked, not copied into the file. At load the loader appends the library's instructions after the script's own, its data after the script's own data, and its cells after the script's own. The cell base of the first linked body is the header's `LocalCellCount`, and each later one is the previous library's cell base plus its `CellCount`; the data base of the first linked body is the file's `DataCount`, and each later one is the previous library's data base plus its `DataCount`. It then rebases the appended range in full: the instruction-word base is added to every branch target and every `Call` target; the data base is added to every constant offset a parameter carries; the cell base is added to every cell index a parameter carries, that is to every `Push` and `Store`; and each `CallLib` pair is replaced by that library's instruction-word base plus the `entry` its own table holds for it. An address the script forms on the stack - the source and destination of a `Copy`, the index of a `PushN` or `PullN`, the constant offset of a `CopyFromConst` - is a cell or data value rather than a parameter, so the loader neither rebases nor range-checks it and the app writes it against the whole loaded cell space; its range is a runtime `OPERAND` fault, and only a constant offset a parameter carries, in `PushConst` and the two foreign field operations, is checked at load. A `CallLib` slot is checked against `LibraryCount` and every library the table names is checked for presence, so no call reaches a body that was not appended.

Linking is one level deep, a chosen limit rather than one the format derives: a library that names a library of its own, which is a `LibraryCount` above 0, or that declares binding records is refused with `SCRIPT_REFUSE_HEADER` and that library's file id. A link table is a script's own block I/O and the header has one `BindingCount` with no local counterpart, so a library's links could only be dropped.
#### Description Block
| Offset | Name | Size | Note |
| ------ | ---- | ---- | ---- |
| 0 | Body hash | uint32 | Over the file's bytes from offset 0 through the last binding record. |
| 4 | Payload | `DescriptionLength` - 4 | App-only; the device treats it as opaque bytes. |

The description block is optional. Its hash covers the file's bytes from offset 0 through the last binding record, so a body edited outside the app no longer matches the metadata the app holds, and the load logs that mismatch.

The hash is CRC-32 in the ISO-HDLC form the image CRC uses: reflected polynomial `0xEDB88320`, initial value `0xFFFFFFFF` and the register inverted at the end, so `CRC32("123456789")` is `0xCBF43926`. `ConstantHash` in the header is the same function over the whole `CON_XXX` file. **OPEN** - the payload's fields are undecided. The payload carries the names, types, prose, input UI specifications and struct view of the script, and the names, in and out counts and scope of its local functions ([the app](../App/Service%20Views/Script.md)); none of it reaches the device's execution, because a local function is compiled into the body and no table on the device describes it.
#### Data Section
The data section holds this file's own constants, one data word each and in no fixed order. A literal wider than a cell occupies consecutive data words in cell order, so a `Name` occupies four data words and a `Matrix` one data word per element in row-major order. A constant is read by its data-word offset from the first data word: `PushConst` pushes one data word, and `CopyFromConst` copies a run of them into cells. A constant is written once by the app, at compile time, and the file's bytes are its only copy; the loaded slot carries its own copy of the data section beside the code that reads it.

A script that shares constants with other scripts names a device-scope constant file, `CON_XXX`, in its header: `ConstantFileId` is the file's id in 0x000-0xFFF and `ConstantHash` is the hash of the bytes the app compiled the body against. At load the device checks that the file is present and that its hash matches, and refuses with `SCRIPT_REFUSE_CONSTANT` for an absent file and `SCRIPT_REFUSE_CONSTANT_HASH` for a mismatch. The app holds the hash of each device's constant file and warns when that hash changes, because every script compiled against the old file is then stale.
#### Load Order
A load checks in this order and refuses at the first failure, naming the code and the item.
1. The file id is inside the file table and the file is present.
2. The header is complete, the parts its counts imply are inside the file, and its counts fit its kind: a script states 0 in `FunctionCount`, a library states 0 in `LibraryCount`, and no file names more than 16 libraries.
3. Properties bit 3 is set: a previous-format file is refused rather than decoded.
4. The named slot is below `MAX_SCRIPTS` and free: a slot at or above `MAX_SCRIPTS` refuses with `SCRIPT_REFUSE_OPERAND` and the slot as its item, and an occupied slot with `SCRIPT_REFUSE_OCCUPIED`, the item the slot, leaving the occupant untouched and creating no record.
5. `CellCount` and `StackDepth` fit this target, and `LocalCellCount` fits inside `CellCount`: a `StackDepth` outside 1-32, a `CellCount` above this target's cell budget or a `LocalCellCount` above `CellCount` refuses with `SCRIPT_REFUSE_STACK`.
6. Every library file in the table is present.
7. The constant file `ConstantFileId` names is present and its bytes hash to `ConstantHash`: an absent file refuses with `SCRIPT_REFUSE_CONSTANT`, a mismatch with `SCRIPT_REFUSE_CONSTANT_HASH`, and an id of `0xFFFF` skips the check.
8. Every branch target, every `Call` target and every `CallLib` slot lies inside its space: a slot at or above `LibraryCount`, or a target outside the instruction-word part, refuses with `SCRIPT_REFUSE_TARGET` and the parameter word.
9. Every instruction decodes: its opcode is assigned and its parameter lies inside its space.
10. Every constant offset is below `DataCount`.
11. Every link resolves and every access names one: the block is registered, the block holds the field and key, the field's value covers the link's offset and length, and the access moves between 1 and the link's cells. A block that is not registered refuses with `SCRIPT_REFUSE_BINDING`, a block without that field or key with `SCRIPT_REFUSE_BINDING_FIELD`, a link that reaches past its field with `SCRIPT_REFUSE_BINDING_TYPE`, and a write through a read-only field with `SCRIPT_REFUSE_BINDING`; the item is the link index. A count of 0, above the link's cells or above `StackDepth` refuses with `SCRIPT_REFUSE_OPERAND` and the parameter word.
12. Every library file's header is complete, the parts its counts imply are inside the file, its `LibraryCount` is 0, its own `StackDepth` does not exceed the calling file's `StackDepth`, its cells close this file's cell relation exactly, and its cells fit: a short header, a declared part outside the file, a library that names a library of its own or a library that declares binding records refuses with `SCRIPT_REFUSE_HEADER`; a `StackDepth` outside 1-32 or one above the calling file's, or a cell sum that does not equal `CellCount`, with `SCRIPT_REFUSE_STACK`.
13. Every library file passes the body checks before it is appended: its words decode, every index is inside its own space, its branch targets lie inside its own instruction-word part, and every constant offset is inside its own data section; every `CallLib` into it names a function index below its `FunctionCount`, and the entry that index holds is resolved here. An unassigned opcode refuses with `SCRIPT_REFUSE_ENCODING`, an index or constant offset outside its space with `SCRIPT_REFUSE_OPERAND`, and a branch target outside its instruction-word part, or a `CallLib` pair that library cannot resolve, with `SCRIPT_REFUSE_TARGET`.
14. The cells, the stack, the word copy and the data copy are allocated in one block, the body is copied, the linked bodies are appended and rebased - branch targets, `Call` targets, cell indices, constant offsets, and each `CallLib` pair replaced by the instruction index of its entry - every link is resolved into the slot's address table with its writability flag, and the slot becomes Stopped or Running.
15. A description block whose hash does not match the file is logged and the load proceeds.
### Binding Record
A binding record is a link description: 8 bytes of four `uint16`, one per field region a script reaches, and the header's `BindingCount` sizes the table. A record carries no type, no cell and no kind - the block's own metadata supplies the type and the writability, and the instruction says whether it reads or writes.

| Offset | Name | Size | Note |
| ------ | ---- | ---- | ---- |
| 0 | Block | uint16 | The block index: type 10bit, instance 6bit. |
| 2 | Field | uint16 | The block table's field and key: field `uint8`, key `uint8`. |
| 4 | Offset | uint16 | The byte offset into the field's value, 4 per cell. |
| 6 | Length | uint16 | The bytes the link covers, 1 to the field's length. |

The block index and the field make the `BlockInfo` the Register speaks. A link is an address, not a copy: at load the loader resolves every record and puts the address of the field's value plus the record's offset in the slot's address table, one entry per link, with one flag byte that records whether that field is writable. An access carries the link index and the cells to move and uses that address, so a field is read or written at the instruction that names it and nothing is copied in or out around a dispatch. The description outlives resolution for the load check, for a fault that names its block and field, and for a link that resolves a second time.

A static block's address cannot move, so its link resolves once and is never touched again. A dynamic block's link resolves again when the registry's structural generation moves - a block created or removed, a field added, removed or resized - once for every slot, before any slot is dispatched in that pass. A value written to a field moves no address and resolves nothing.

Every link resolves, or the load fails with the link's index as its item, and the code says which part failed (see Refusals). Two scripts may link one field and nothing arbitrates between them; a link names a field by its block, field and key, and there is no name binding and no file versioning. A script that links no field still runs, and its values are reachable through the management CIDs.
### Refusal and Fault Codes
A failure names its kind. A refusal is a load result of `uint8` where 0 is a loaded script, and its record carries the offending item as a `uint16`. Every refusal leaves the slot's `LoadFailed` record when the slot is empty, so the app reads the refusal back through CID 3; an occupied slot keeps its occupant and its record, and a slot at or above `MAX_SCRIPTS` has no record to leave.
#### Refusals
| Code | Name | Fires when |
| ---- | ---- | ---------- |
| 0 | `SCRIPT_REFUSE_NONE` | The script loaded. |
| 1 | `SCRIPT_REFUSE_ID` | The file id is outside the file table or no such file exists. |
| 2 | `SCRIPT_REFUSE_HEADER` | The header is short, a part it declares lies outside the file, or a count contradicts the file's kind. |
| 3 | `SCRIPT_REFUSE_ENCODING` | Properties bit 3 is clear, or an opcode is unassigned. |
| 4 | `SCRIPT_REFUSE_OCCUPIED` | The named slot already holds a loaded script. |
| 5 | `SCRIPT_REFUSE_STACK` | `StackDepth` is 0 or above this target's limit, `CellCount` is above this target's cell budget, or the cell space cannot be allocated. |
| 6 | `SCRIPT_REFUSE_LIBRARY` | A library file in the table is absent. |
| 7 | `SCRIPT_REFUSE_TARGET` | A branch target, a `Call` target or a library entry lies outside the instruction-word part, or a `CallLib` pair names no function. |
| 8 | `SCRIPT_REFUSE_OPERAND` | A cell index, constant offset or immediate lies outside its space, or an access moves 0 cells, more than its link covers, or more than `StackDepth`. |
| 9 | `SCRIPT_REFUSE_CONSTANT` | `ConstantFileId` names a constant file that is not present. |
| 10 | `SCRIPT_REFUSE_CONSTANT_HASH` | The constant file is present and its bytes hash to a value other than `ConstantHash`. |
| 11 | Reserved | Not used by this format; no load produces it. |
| 12 | `SCRIPT_REFUSE_BINDING` | A link's block is not registered, or an access writes a link whose field is read-only. |
| 13 | `SCRIPT_REFUSE_BINDING_TYPE` | A link's offset and length do not fit its field's value. |
| 14 | `SCRIPT_REFUSE_MEMORY` | A loaded part cannot be allocated. |
| 15 | `SCRIPT_REFUSE_BINDING_FIELD` | The block is registered and holds neither that field nor that key. |
| 16-255 | Reserved | Not used by this format; no load produces it. |

The item that travels with a refusal is the offending thing rather than a message, so the app resolves it against its own copy of the file.

| Code | Item |
| ---- | ---- |
| 1, 2 | The file id whose header or part table failed. |
| 3 | The instruction index of the offending instruction, or the file id of the file the failure belongs to when properties bit 3 is clear: the file being loaded, or a library it links. |
| 4 | The slot. |
| 5 | The value that failed: `StackDepth`, `CellCount`, `LocalCellCount` or a library's `StackDepth`. |
| 6 | The absent library's file id. |
| 7 | The branch target, `Call` target or `CallLib` parameter word. |
| 8 | The cell index, constant offset, slot or access parameter word. |
| 9, 10 | The constant file id. |
| 12, 13, 15 | The link index. |
| 14 | The bytes the load asked for, `0xFFFF` above 65,535. |

| Code | Name | Note |
| ---- | ---- | ---- |
| 0x80 | Reserved | Not used by this format; no load logs it. |
| 0x81 | `SCRIPT_WARN_BODY_CHANGED` | Logged at load; the description block's hash differs from the file. |
#### Faults
A fault is a code with the instruction that produced it, held in the slot's fault record and returned by Management CID 3.

| Code | Name | Fires when |
| ---- | ---- | ---------- |
| 0 | `SCRIPT_ERR_NONE` | No error, and every result and fault code space starts at 1. |
| 1 | `SCRIPT_ERR_UNKNOWN_OP` | An unassigned word reached execution. |
| 2 | `SCRIPT_ERR_TYPE` | A domain failure: a negative base with a fractional exponent, an exponent above 64, or a `Number` result beyond the Q16.16 range. |
| 3 | `SCRIPT_ERR_OPERAND` | An operand outside its space: a zero divisor or modulus, a byte index above 3. |
| 4 | `SCRIPT_ERR_BOUNDS` | An instruction, cell or branch target outside the loaded copy. |
| 5 | `SCRIPT_ERR_STACK` | A push beyond `StackDepth`, a pop of an empty stack, or a ninth nested call. |
| 6 | `SCRIPT_ERR_REGISTER` | The status of a foreign field operation that [Register](Register.md) refused. |
| 7 | `SCRIPT_ERR_TIMEOUT` | The status of a foreign field operation that met its 500 ms deadline. |
| 8 | `SCRIPT_ERR_NOT_IMPL` | An instruction the loader accepted and this build does not implement. |
| 9 | `SCRIPT_ERR_BUDGET` | A dispatch ran past its 2,048-instruction budget, which no yielded loop reaches. |
| 10 | `SCRIPT_ERR_ACCESS` | A local access whose link has no address - the block or field is gone, or the field no longer covers the link - or a write through a field that has become read-only. The record names the link, the block index and the field. |

`SCRIPT_ERR_REGISTER` and `SCRIPT_ERR_TIMEOUT` reach a script as status words and never as faults, because a foreign operation reports its outcome rather than faulting. `SCRIPT_ERR_ACCESS` is the one access failure that is a fault: a local access has no value to give and no status to push. Code 0 is universally no error, for a status and for a fault.
### Management Commands (050x)
| Name | ID | Request | Response | Note |
| ---- | -- | ------- | -------- | ---- |
| Get currently loaded scripts | 0 | - | Fragmentation, slot map (uint16 per slot) | A file id per slot, `0xFFFF` for an empty slot, in slot order. |
| Load Script | 1 | Script File ID (uint16), Slot (uint8) | Refusal code (uint8), Item (uint16) | Fails on an occupied slot; loading is never destructive, and the app unloads first. |
| Unload script | 2 | Script ID | Result code (uint8) | Reports the code only. |
| Read state | 3 | Script ID | Report record | See Report Record. |
| Set state | 4 | Script ID, action | Result code (uint8) | The action drives start, stop, pause and resume; start clears the fault. |
| Read internal state | 5 | Script ID | Fragmentation, Cell space, Operation stack, Call stack (stream) | Editor debug; every buffer carries its depth. |
| Move to instruction | 6 | Script ID, Instruction index (uint16) | Result code (uint8) | Editor debug; the index counts instructions, not words. |
| Write Variable | 7 | Script ID, First cell index (uint16), Count (uint8), Cell values (uint32 each, stream) | Result code (uint8) | Editor debug; writes `count` cells, which the script's next store overwrites, so the app uses it for debug only. |

In CIDs 3-7 the script id is the loaded slot id. A slot holds one loaded script or nothing, and a file id and a slot are independent: slots run from 0 to `MAX_SCRIPTS` - 1, 256 on the core and 16 on the Valu, a per-target number the app queries.

CIDs 0, 5 and 7 all exceed one frame and stream through [the app interface](App%20Interface.md)'s fragmentation. CIDs 2, 4, 6 and 7 answer with a result code: 0 when the request was carried out, `SCRIPT_REFUSE_ID` for a slot that holds no script, and `SCRIPT_REFUSE_OPERAND` for an argument outside its space, including a cell range that ends above `CellCount`.

CID 5 returns the cell space, the operation stack and the call stack, each with its depth, deepest first in the two stacks; the data section is code-side, so no CID reads it. A CID 7 write lands between dispatches, so it cannot tear an instruction or a cell range the script reads.
#### Report Record
A report record is 8 bytes.

| Name | Size | Note |
| ---- | ---- | ---- |
| State | uint8 | Script state. |
| Depth | uint8 | Call depth. |
| Word | uint16 | The instruction pointer, an instruction index in the loaded body of the deepest frame. |
| Error | uint32 | The fault code, 0 when there is none; the refusal code at a `load-failed` slot. |

A fault outside any instruction reports `Word` = `0xFFFF`. At a `load-failed` slot the record carries the refusal instead: `Error` holds the refusal code and `Word` the item.
