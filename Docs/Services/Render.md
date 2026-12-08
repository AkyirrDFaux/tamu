A display draws by executing an instruction stack it owns, not by reading a block of parameters. The stack is a byte stream of self-describing instructions in the display's own memory, built and changed at runtime by scripts, persisted as a file and loaded at boot.

The pipeline is unchanged in kind: primitives are specified by **coordinates and distances**, painted with **alpha and colour**, rasterised into an RGB buffer, and the layout file maps buffer pixels to physical LEDs at scanout. Nothing in the stack knows about LED order, and nothing in the layout knows what drew a pixel.
### Model
A render stack is a **buffer**, a **handle table**, a **header** and a **program counter**.
- The **buffer** is a byte stream of instructions, variable in length, decoded sequentially from the start.
- Every instruction carries a **handle**: a 16-bit identity assigned when it is created and never reused. Handles are ordered, and allocated with gaps, so an instruction can be inserted between two neighbours without renaming anything.
- The **table** maps a handle to its byte offset in the buffer. It is sparse: a pulled instruction leaves a dead entry, never a renumbering.
- The **header** states the buffer's length, its instruction count, the next handle to allocate and a hash over the buffer, so a truncated or stale push is refused rather than executed.
- The **program counter** is the renderer's only state beyond the current transform and paint. There is no call stack, no recursion and no nesting: composition happens in whatever writes the list, not in the display.
### Instruction Format
Every instruction begins with a 4-byte header, and its operand words follow:

```
[opcode u8][operand words u8][handle u16][operands ...]
```

An instruction's length is `4 + 4 * operandWords`, so the decoder advances by a count it has just read. Operand words are little endian and carry the type the opcode states.

| Field | Size | Note |
| ----- | ---- | ---- |
| Opcode | uint8 | The operation, listed below. |
| Operand words | uint8 | Count of 4-byte words that follow the header. |
| Handle | uint16 | The instruction's identity. Never zero, never reused. |
| Operands | 4 x n B | The instruction's own parameter space. |
#### Handles and the Table
Handles are allocated from `NextHandle` in steps of 16, so fifteen insertions fit between any two neighbours before a gap runs out. Order in the buffer is handle order, and the renderer never depends on it: execution is buffer order.

```
handle 16   Rect     ...
handle 32   Rect     ...
handle 48   Nop      ...
```

The table is `uint16 Offset` per handle, `0xFFFF` for a dead or never-used handle. A 1 024-instruction list costs 2 KB of table.

- `Push` inserts at the next free handle after a named one, or at the end.
- `Pull` marks the handle dead and removes its bytes; the handles after it keep their identities.
- A **renumber** is an explicit operation, never implicit: it walks the list in order and reassigns handles in steps of 16, and it is the only thing that changes a handle's number. It runs at a frame boundary.
### Initialisation
The stack is loaded from a file at boot, not built from scratch:

```
RNR_XXX
  header     length u16 | count u16 | nextHandle u16 | hash u32
  buffer     instructions
  table      handle -> offset
```

A load that fails to parse, disagrees with its own hash, or declares more instructions than the buffer holds is **refused by name**, and the display keeps the stack it had. A display with no file starts with an empty stack that draws nothing - not a default picture.

`Save` writes the current buffer, table and header back to the file. Saving is what makes a stack survive a power cut; it is not implied by editing.
### Operations
Coordinates are panel cells in Q16.16. A shape is drawn with the current transform, paint and clip, and lands in the RGB buffer.
#### Drawing
| Opcode | Name | Operands | Note |
| ------ | ---- | -------- | ---- |
| 0x01 | `Nop` | - | A reserved slot a patch may turn into a draw op. |
| 0x02 | `Transform` | matrix 2x3 (6 words) | Sets the current transform, absolute. |
| 0x03 | `Colour` | colour (1 word) | Fill and stroke colour, RGBA8888. |
| 0x04 | `Alpha` | number (1 word) | Multiplies the colour's own alpha. |
| 0x05 | `Clip` | x, y, w, h (4 words) | Sets the scissor in panel cells. |
| 0x06 | `ClipNone` | - | Clears the scissor. |
| 0x07 | `Blend` | mode (1 word) | `Replace`, `Mix`, `Add`. |
| 0x10 | `Rect` | w, h (2 words) | Uses the current transform. |
| 0x11 | `Ellipse` | rx, ry (2 words) | |
| 0x12 | `Poly` | n, then 2n coordinates | Closed polygon. |
| 0x13 | `Path` | n, then n segments | Open path: x, y, curve flag per segment. |
| 0x14 | `Rounding` | r (1 word) | Corner radius for the next shape. |
| 0x20 | `Fill` | - | Rasterises the current path. |
| 0x21 | `Stroke` | width (1 word) | |
| 0x22 | `Sprite` | w, h, source (3 words) | Textured quad. |
| 0x30 | `End` | - | Ends the list. Nothing after it executes. |

Every shape is clipped to the current scissor and to the panel. A shape that lies entirely outside draws nothing; a shape that straddles the edge is clipped per scanline, never rejected.
#### Editing
| Opcode | Name | Operands | Note |
| ------ | ---- | -------- | ---- |
| 0x8000 | `Rewrite` | handle, word offset, value | Writes one operand word. |
| 0x8001 | `Peek` | handle, word offset | Returns one operand word. |
| 0x8002 | `Push` | after handle, opcode, operands | Inserts a new instruction. |
| 0x8003 | `Pull` | handle | Removes an instruction. |
| 0x8004 | `Renumber` | - | Reassigns handles in steps of 16. |

An edit is **staged and committed at a frame boundary**. The renderer never executes a buffer that is half-edited, and a failed commit leaves the previous buffer live. `Rewrite` and `Peek` address an operand **word** inside a named instruction, so no edit can land in the middle of an opcode.
### Script Operations
A script reaches the stack through four opcodes, all of which take a handle and an operand word offset rather than a raw address, so a script never has to track a byte offset that the compiler did not give it.

| Opcode | Name | Note |
| ------ | ---- | ---- |
| 0x8300 | `RenderRewrite` | Writes an operand word by handle. |
| 0x8301 | `RenderPeek` | Reads an operand word by handle into a cell. |
| 0x8302 | `RenderPush` | Inserts an instruction after a named handle. |
| 0x8303 | `RenderPull` | Removes an instruction by handle. |

A multi-word write is staged and committed as one, so a script that sets a pose writes six words that the renderer sees together or not at all.
### Service
The service is the same four operations over the wire, plus create, delete, save and inspect. Its command range is assigned in [Command ID Table](../Command%20ID%20Table.md).

| Name | Request | Response | Note |
| ---- | ------- | -------- | ---- |
| Create | block, instance | Success flag | Empties the stack and allocates the buffer. |
| Delete | block, instance | Success flag | Frees the buffer; the display draws nothing. |
| Info | block, instance | length, count, nextHandle, hash | What a client needs before it reads. |
| Read | block, instance, handle, word offset, word count | Operand words | Inspect; the app renders this as a structured view. |
| Write | block, instance, handle, word offset, words | Success flag | `Rewrite`, one or more words. |
| Push | block, instance, after handle, instruction | New handle | Insert. |
| Pull | block, instance, handle | Success flag | Remove. |
| Commit | block, instance | Success flag | Publishes a staged edit set. |
| Save | block, instance | Success flag | Writes `RNR_XXX`. |
| Load | block, instance | Success flag | Reads `RNR_XXX` and replaces the stack. |

A write that does not fit the buffer, a handle that does not exist, a word offset past an instruction's operands, and a push that would exceed the buffer are each refused **by name**, with the shortfall or the offending handle, and the stack is left as it was.
### Limits
Each limit is a named ceiling, refused by name when exceeded, never clamped.

| Limit | Provisional | Note |
| ----- | ----------- | ---- |
| `RenderMaxBytes` | 8 192 | Buffer, in bytes. |
| `RenderMaxInstructions` | 1 024 | Count in the buffer. |
| `RenderHandleStep` | 16 | Insertion gap. |
| `RenderMaxHandles` | 65 535 | The handle space, exclusive of zero. |

The byte ceiling is the binding one: a list is refused when it does not fit, whatever its instruction count.
### Semantics
These are the rules two implementations must share. Everything here is stated in panel cells, and every quantity is Q16.16 unless it says otherwise.
#### Coordinates
The panel's origin is the top-left cell, x to the right and y downward. Cell `(x, y)` covers the square `[x, x+1) x [y, y+1)`, and its centre is `(x + 0.5, y + 0.5)`.

A shape's geometry is transformed **before** it is rasterised: the current transform is applied to the shape's vertices and edges, and the rasteriser then works in panel cells. There is no per-pixel transform, so a rotated shape is not resampled - its edges are transformed and filled exactly.
#### Rasterisation
- `Rect` and `Ellipse` are filled analytically against their transformed outline.
- `Poly` and `Path` use the **non-zero winding** rule.
- Coverage is **one bit per pixel**: a pixel is either painted or not, decided by whether its centre is inside the shape. There is no anti-aliasing, because a 16-cell panel cannot show it and a 4 096-pixel panel cannot afford the supersample. This is a stated property, not an omission: it is what makes the host harness able to compare buffers byte for byte.
- A shape wholly outside the panel or the scissor paints nothing. A shape that straddles an edge is clipped **per scanline** - the span is intersected with the clip rectangle and the panel, never rejected.
- `Stroke` widens the outline symmetrically about the path, in cells, with square ends and no joins beyond a filled square at each vertex.
#### Paint
- The buffer is **RGB888**, one pixel per layout cell, rows packed with no padding.
- `Colour` is RGBA8888; `Alpha` multiplies its alpha component. Straight (non-premultiplied) alpha throughout.
- `Mix` is `dst = round((src * a + dst * (255 - a)) / 255)` per channel, with `a` the source alpha after `Alpha`.
- `Add` is saturating addition per channel. `Replace` writes the source channel values and ignores the destination.
- The strip's **W** channel is derived at scanout, not in the buffer: `w = min(r, g, b)` and the three channels are reduced by `w`, which is the rule the panel's white LED needs to show a neutral white without tinting the coloured parts.
#### Determinism
The same list executed against the same starting buffer produces the **same bytes**, always. That is the property the host harness tests, and the reason the semantics above are stated rather than left to the implementation.
#### Load-time refusals
A stack is refused, by name, when: an opcode is unknown; an instruction's operand count disagrees with its opcode; the buffer does not end with `End`; the declared count or length disagrees with what the decode finds; or the hash disagrees with the buffer. A refused stack is never executed, and the display keeps what it had.
### Relationship to the Display Blocks
The dynamic block that carries geometry today (`Snowflake`, its fields and keys) is **not read by the renderer** once a stack exists. It remains as an authoring input: a script or the app may read it and emit instructions from it, which is how the current picture becomes a stack without a compiler.

Both paths can run while that happens: a display executes its stack when it has one, and falls back to the parameter renderer when it does not. The fallback is retired when the two produce byte-identical RGB for the same picture.
