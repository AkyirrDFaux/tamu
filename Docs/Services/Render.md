A display draws by executing an instruction stack it owns, not by reading a block of parameters. The stack is a byte stream of self-describing instructions in the display's own memory, built and changed at runtime by scripts, persisted as a file and loaded at boot.

The pipeline is unchanged in kind: primitives are specified by **coordinates and distances**, painted with **alpha and colour**, rasterised into an RGB buffer, and the layout file maps buffer pixels to physical LEDs at scanout. Nothing in the stack knows about LED order, and nothing in the layout knows what drew a pixel.
### Model
A render stack is a **buffer**, a **table**, a **header** and a **program counter**.
- The **buffer** is a byte stream of instructions, variable in length, in **handle order**.
- Every instruction carries a **handle**: a 16-bit identity assigned when it is created and never reused.
- The **table** maps handle to byte offset as `(handle u16, offset u16)` - 4 bytes per live instruction - and is kept sorted by handle, so execution is a forward walk and a search is a binary one. It is **derived**, never stored: it is rebuilt by decoding the buffer at load.
- The **header** is the buffer's **length**, and nothing else. The instruction count is what the decode finds, so it is not written down twice.
- The **program counter** is the renderer's only state beyond the current transform and paint. There is no call stack, no recursion and no nesting: composition happens in the transformation instructions, not in the display.
- **Handle 0 is the beginning**: never a valid instruction, only the marker a client names to place something in front of everything.
### Instruction Format
Every instruction begins with a 4-byte header, and its operand words follow:

```
[opcode u8][operand words u8][handle u16][operands ...]
```

An instruction's length is `4 + 4 * operandWords`, so the decoder advances by a count it has just read. Operand words are little endian and carry the type the opcode states.

| Field | Size | Note |
| ----- | ---- | ---- |
| Opcode | uint8 | The operation, from the categories below. |
| Operand words | uint8 | Count of 4-byte words that follow the header. |
| Handle | uint16 | The instruction's identity. Never zero, never reused. |
| Operands | 4 x n B | The instruction's own parameter space. |
#### Handles and the Table
Handles need not be created in order, but the buffer **is** in handle order and the table with it, which is what makes execution a single walk and a search a binary one.

Insertion between two neighbours needs a gap, so handles are allocated in steps (`RenderHandleStep`) and there are fifteen free numbers between any two live ones. Running out is what a renumber is for: it walks the buffer in order and reassigns handles in steps, and it is the only operation that changes a handle's value. It runs at a frame boundary.

The table holds a 4-byte entry per live instruction, sorted, and nothing for a handle that is not live:

```
handle 16  -> offset 0
handle 32  -> offset 24
handle 48  -> offset 40
```

Two bytes of handle and two of offset keep it flat: a thousand instructions cost 4 KB however the handles are scattered, and a list whose handles reach 60 000 costs the same as one whose handles stop at 48. A pulled instruction's entry is removed and the table closed up - nothing is tombstoned, so the table never grows past the buffer.
### Initialisation
The stack is loaded from a file at boot:

```
.RD_XX
  length   u16
  buffer   length bytes
```

The **table is not in the file**, because it is redundant: decoding the buffer produces it. Neither is a count nor a hash - both are read from the buffer, and a hash that a client wants for a comparison it can compute itself. A load is refused **by name** when the length disagrees with the buffer, an opcode is unknown, an instruction's operand count disagrees with its opcode, the buffer does not end with `End`, or two instructions share a handle. A refused stack is never executed and the display keeps the stack it had. A display with no file starts empty and draws nothing - not a default picture.

`Save` writes the length and the buffer back. Saving is what makes a stack survive a power cut; it is not implied by editing.
### Operations
There are three categories, and they are deliberately few. A **fourth exists for control** and anything further is left until something needs it.

**Editing and script access are not opcodes in this set.** They change the list rather than execute in it, and they are reached the way any other service or script operation is (see below). Earlier drafts mixed them in and that was the mess.

Coordinates are panel cells in Q16.16.
#### Transformation
| Opcode | Name | Operands | Note |
| ------ | ---- | -------- | ---- |
| 0x01 | `Transform` | matrix 2x3 (6 words) | **Composes onto the current transform**: post-multiplied, so instructions nest by accumulation instead of by a stack. |
| 0x02 | `ResetTransform` | - | Returns to the display's own `Offset`, which is where every execution begins. |
#### Masking
A mask says *where* pixels are painted. It carries no colour of its own: it selects coverage, and a colouring operation paints it.
| Opcode | Name | Operands | Note |
| ------ | ---- | -------- | ---- |
| 0x10 | `Rect` | w, h (2 words) | Replaces the mask with a rectangle under the current transform. |
| 0x11 | `Ellipse` | rx, ry (2 words) | |
| 0x12 | `Poly` | n, then 2n coordinates | Closed polygon, non-zero winding. |
| 0x13 | `Path` | n, then n segments | Open path: x, y, curve flag per segment. |
| 0x14 | `Rounding` | r (1 word) | Corner radius applied to the next shape. |
| 0x15 | `Stroke` | width (1 word) | Converts the current outline into a band of that width. |
| 0x16 | `Clip` | x, y, w, h (4 words) | Intersects the mask with a rectangle until `ClipNone`. |
| 0x17 | `ClipNone` | - | Removes the clip. |
#### Colouring
| Opcode | Name | Operands | Note |
| ------ | ---- | -------- | ---- |
| 0x20 | `Colour` | rgba8888 (1 word) | Sets the paint. |
| 0x21 | `Texture` | source, w, h (3 words) | Samples a texture instead of a flat colour. The source is named by the texture types and is still to be defined. |
| 0x22 | `Blend` | mode (1 word) | `Replace`, `Mix`, `Add`. |
| 0x23 | `Fill` | - | Paints the current mask with the current paint. |
#### Control
| Opcode | Name | Operands | Note |
| ------ | ---- | -------- | ---- |
| 0x00 | `Nop` | - | A reserved slot a rewrite may turn into a drawing op. |
| 0x30 | `End` | - | Ends the buffer. Nothing after it executes. |

A mask that is never painted draws nothing, and a paint with no mask paints nothing.

**There is no `Alpha`.** `Colour` already carries an alpha channel and nothing in the picture has needed a second one; when something does, it is one opcode in the colouring category rather than a decision taken early.
### Editing and Script Access
Editing is four operations, reached two ways - from the service and from a script - and both name a **handle** and an operand **word offset**, never a raw byte address.

| Operation | Note |
| --------- | ---- |
| Push | Inserts an instruction **behind** a named handle; behind handle 0 to place it first. |
| Pull | Removes the instruction with that handle. |
| Peek | Reads an operand word of that instruction. |
| Rewrite | Writes an operand word of that instruction. |

An edit is **staged and committed at a frame boundary**. The renderer never executes a half-edited buffer, and a failed commit leaves the previous one live. A multi-word write is staged as one, so a script that sets a pose writes six words the renderer sees together or not at all.

**Script opcodes `0x8300-0x8303`** are the script machine's, not the renderer's: they exist so a script can reach the four operations above. They never appear in a render buffer.
### Service
The service carries the four editing operations plus create, delete, save, load and inspect. Its command range is assigned in [Command ID Table](../Command%20ID%20Table.md).

| Name | Request | Response | Note |
| ---- | ------- | -------- | ---- |
| Create | block, instance | Success flag | Empties the stack and allocates the buffer. |
| Delete | block, instance | Success flag | Frees the buffer; the display draws nothing. |
| Info | block, instance | length, count | Both read from the buffer. |
| Read | block, instance, handle, word offset, word count | Operand words | Inspect; the app renders this as a structured view. |
| Write | block, instance, handle, word offset, words | Success flag | `Rewrite`, one or more words. |
| Push | block, instance, after handle, instruction | New handle | Insert behind that handle. |
| Pull | block, instance, handle | Success flag | Remove that instruction. |
| Commit | block, instance | Success flag | Publishes a staged edit set. |
| Save | block, instance | Success flag | Writes `.RD_XX`. |
| Load | block, instance | Success flag | Reads `.RD_XX` and replaces the stack. |

A write that does not fit the buffer, a handle that does not exist, a word offset past an instruction's operands, and a push that would exceed the buffer are each refused **by name**, with the shortfall or the offending handle, and the stack is left as it was.
### Limits
Each limit is a named ceiling, refused by name when exceeded, never clamped.

| Limit | Provisional | Note |
| ----- | ----------- | ---- |
| `RenderMaxBytes` | 8 192 | Buffer, in bytes. |
| `RenderHandleStep` | 16 | Insertion gap. |
| `RenderMaxHandles` | 65 535 | The handle space, exclusive of zero. |

The byte ceiling is the binding one: a list is refused when it does not fit, whatever it holds.
### Semantics
These are the rules two implementations must share. Everything here is stated in panel cells, and every quantity is Q16.16 unless it says otherwise.
#### Coordinates
The panel's origin is the top-left cell, x to the right and y downward. Cell `(x, y)` covers the square `[x, x+1) x [y, y+1)`, and its centre is `(x + 0.5, y + 0.5)`.

A shape's geometry is transformed **before** it is rasterised: the current transform is applied to the shape's vertices and edges, and the rasteriser then works in panel cells. There is no per-pixel transform, so a rotated shape is not resampled - its edges are transformed and filled exactly. Because `Transform` composes, a run of them is one accumulated matrix by the time a mask is built.
#### Rasterisation
- `Rect` and `Ellipse` are filled analytically against their transformed outline.
- `Poly` and `Path` use the **non-zero winding** rule.
- Coverage is **one bit per pixel**: a pixel is either painted or not, decided by whether its centre is inside the mask. There is no anti-aliasing, because a 16-cell panel cannot show it and a 4 096-pixel panel cannot afford the supersample. This is a stated property, not an omission: it is what makes the host harness able to compare buffers byte for byte.
- A mask wholly outside the panel or the clip paints nothing. A mask that straddles an edge is clipped **per scanline** - the span is intersected with the clip rectangle and the panel, never rejected.
- `Stroke` widens the outline symmetrically about the path, in cells, with square ends and no joins beyond a filled square at each vertex.
#### Paint
- The buffer is **RGB888**, one pixel per layout cell, rows packed with no padding.
- `Colour` is RGBA8888; its alpha is applied when the colour is painted through a mask.
- `Mix` is `dst = round((src * a + dst * (255 - a)) / 255)` per channel, `Add` is saturating addition per channel, and `Replace` writes the source channel values and ignores the destination.
- The strip's **W** channel is derived at scanout, not in the buffer: `w = min(r, g, b)` and the three channels are reduced by `w`, which is the rule the panel's white LED needs to show a neutral white without tinting the coloured parts.
#### Determinism
The same list executed against the same starting buffer produces the **same bytes**, always. That is the property the host harness tests, and the reason the semantics above are stated rather than left to the implementation.
### Relationship to the Display Blocks
The dynamic block that carries geometry today (`Snowflake`, its fields and keys) is **not read by the renderer** once a stack exists. It remains as an authoring input: a script or the app may read it and emit instructions from it, which is how the current picture becomes a stack without a compiler.

Both paths can run while that happens: a display executes its stack when it has one, and falls back to the parameter renderer when it does not. The fallback is retired when the two produce byte-identical RGB for the same picture.
