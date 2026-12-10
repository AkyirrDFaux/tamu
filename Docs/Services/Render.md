A display draws by executing an instruction stack it owns, not by reading a block of parameters. The stack is a byte stream of self-describing instructions in the display's own memory, built and changed at runtime by scripts, persisted as a file and loaded at boot.

The pipeline is unchanged in kind: primitives are specified by **coordinates and distances**, painted with **alpha and colour**, rasterised into an RGB buffer, and the layout file maps buffer pixels to physical LEDs at scanout. Nothing in the stack knows about LED order, and nothing in the layout knows what drew a pixel.
### Model
A render stack is a **buffer**, a **table** and a **program counter**.
- The **buffer** is a byte stream of instructions, variable in length, in **handle order**.
- Every instruction carries a **handle**: a 16-bit identity assigned when it is created and never reused.
- The **table** maps handle to byte offset as `(handle u16, offset u16)` - 4 bytes per live instruction - and is kept sorted by handle, so execution is a forward walk and a search is a binary one. It is **derived**, never stored: it is rebuilt by decoding the buffer at load.
- The **buffer's length** is the only header, and it is also the terminator: the end of the last instruction is the end of the buffer, so no instruction has to mark it and nothing can disagree with it.
- The **program counter** is the renderer's only state beyond the current transform and mask. There is no call stack, no recursion and no nesting: composition happens in the transformation instructions, not in the display.
- **Execution begins with the transform at the display's `Offset` and the mask included everywhere**, so a stack's first instruction always works on a known state, and `ResetTransform` and `ResetMask` return to exactly that.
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

The **table is not in the file**, because it is redundant: decoding the buffer produces it. Neither is a count nor a hash - both are read from the buffer, and a client that wants a hash can compute one in the same pass.

A load is refused **by name** when the length disagrees with the bytes present, an opcode is unknown, an instruction's operand count disagrees with its opcode, an instruction would run past the declared length, or two instructions share a handle. A refused stack is never executed and the display keeps the stack it had. A display with no file starts empty and draws nothing - not a default picture.

`Save` writes the length and the buffer back. Saving is what makes a stack survive a power cut; it is not implied by editing.
### Operations
Three categories: **transformation**, **masking**, **colouring**. A control slot remains for `Nop`; anything further waits until something needs it.

**Editing and script access are not opcodes in this set.** They change the list rather than execute in it, and they are reached the way any other service or script operation is (see below).

Coordinates are panel cells in Q16.16. Every masking instruction carries a **mask operation** and an **edge width**:

| Mask operation | Value | Effect on the current mask |
| -------------- | ----- | -------------------------- |
| Replace | 0 | The shape becomes the mask. |
| Add | 1 | Union, coverage saturating. |
| Cut | 2 | The shape is removed from the mask. |
| Xor | 3 | Symmetric difference. |
| Intersect | 4 | Only where both cover. |

The mask operation is a property of the instruction, not hidden state - `Rect ... Intersect` **is** a clip, which is why there is no separate clip opcode, and a rounded rectangle is a rectangle whose edge is stated, which is why there is no rounding opcode.
#### Transformation
| Opcode | Name | Operands | Note |
| ------ | ---- | -------- | ---- |
| 0x01 | `Transform` | matrix 2x3 (6 words) | **Composes onto the current transform**: post-multiplied, so instructions nest by accumulation instead of by a stack. |
| 0x02 | `ResetTransform` | - | Returns to the display's own `Offset`, which is where every execution begins. |
#### Masking
| Opcode | Name | Operands | Note |
| ------ | ---- | -------- | ---- |
| 0x10 | `ResetMask` | - | Coverage becomes **included everywhere** - the whole panel, as at the start of a frame. The counterpart of `ResetTransform`. |
| 0x11 | `Rect` | mode, edge, w, h | Rectangle under the current transform. |
| 0x12 | `Ellipse` | mode, edge, rx, ry | |
| 0x13 | `Poly` | mode, edge, n, 2n coordinates | Closed polygon, non-zero winding. |
| 0x14 | `Path` | n, n segments | States a curve. **Changes no coverage** - it is the outline `Outline` needs. |
| 0x15 | `Outline` | mode, width | The current outline, widened to `width` and applied with `mode`. |
| 0x16 | `Points` | mode, n, n cells | Coverage exactly at the cells named - one word each, row in the high byte, column in the low. |
| 0x17 | `Dither` | mode, threshold, pattern | Coverage by a fixed pattern and a threshold: the cheap fade on a sparse panel. |

**`edge` is the width of the mask's own edge**, and it exists because a hard edge on a 16-cell display reads as blocks: this panel is sparse enough that anything drawn without an edge reads as squares rather than shapes. A mask with `edge = 0` is a hard step; with `edge > 0`, coverage ramps across that many cells at the boundary, inward. The parameter is per mask rather than global because a background wants a hard edge and a flake does not.
#### Path and Outline
A `Path` is a **curve, not an area**, which is why it has no `mode` and touches no coverage. It states the current outline and nothing else:

- each segment is `(x, y, kind)`, in cells;
- `kind = 0` is a point the curve passes through, joined to the previous one by a straight line;
- `kind = 1` is a **control point** for the next segment, so a quadratic bend is stated as `control, end` - two segments;
- the path ends on a `kind = 0` point, and it is refused by name if it does not.

`Outline` then gives that outline an area: it widens the curve symmetrically by `width` (square ends, a filled square at each vertex, as `Stroke` used to) and applies the result to the mask with its own `mode`. So a line is `Path` with two points and `Outline` - which is why there is no separate line opcode, and a border around a rectangle is `Rect` (Replace) followed by `Outline`.

`Outline` also works on the boundary of the last filled shape, so `Rect`, `Outline` is a border without restating the rectangle. The state it reads is one outline: the last `Path`, or the boundary of the last `Rect`, `Ellipse` or `Poly`.
#### The two options that are not geometry
- **`Points`** names cells directly. On a 16x16 panel a shape that is genuinely a set of cells - an arrow, a glyph, a single lit pixel - has no smaller description, and every other mask would have to approximate it.
- **`Dither`** takes coverage from a fixed pattern against a threshold, so a fade is a threshold ramp rather than an alpha ramp. It exists because the panel is too sparse for a smooth alpha gradient to read: at 16 cells an ordered dither is what a fade actually looks like.

Everything else that looks like another mask opcode is already one: a rotated or skewed rectangle is `Rect` under a `Transform`, a ring is an `Ellipse Add` followed by an `Ellipse Cut`, and a line is `Path` + `Outline`.
#### Colouring
A colouring op **always blends onto the current buffer**, across its full extent, with the mask's coverage as the weight. There is no mode to choose: the three operations differ only in how the colour varies across the extent.

| Opcode | Name | Operands | Note |
| ------ | ---- | -------- | ---- |
| 0x20 | `Fill` | rgba8888 | One colour over the whole mask. With no mask it fills the whole buffer, which is the background case. |
| 0x21 | `BlendLinear` | colour A, colour B, extent | Ramps A to B across `extent` cells. |
| 0x22 | `BlendRadial` | colour A, colour B, extent | Ramps A to B from the centre out to `extent`. |

**The orientation and origin come from the transform**, not from operands: the ramp runs along the current transform's +x axis, starting at its origin, so a rotated or translated gradient needs no extra field - `Transform` already said it. That is what "the transformation is given from before" buys: the geometry of a colouring op is the transform it inherits.

`extent` is in cells and is the width the ramp covers; beyond it the far colour holds. Colours are RGBA8888, and the blend is source-over, so the alpha of a colour is what lets a background show through a flake.
#### Control
| Opcode | Name | Operands | Note |
| ------ | ---- | -------- | ---- |
| 0x00 | `Nop` | - | A reserved slot a write may turn into a drawing op. |

There is **no `End`**: the buffer's length is the terminator, so a terminator instruction would state the same fact a second time - and be able to disagree with it.

There is **no `Alpha` yet**: each blend carries its own two colours with alpha, and nothing in the picture has needed a multiplier on top of them. It is one opcode in the colouring category when something does - a cheaper thing to add than to remove.
### Editing and Script Access
One read, one write, one insert, one remove - and **no commit**: a write is one operation applied as a whole, so the renderer never sees half of it and there is nothing to publish.

| Operation | Note |
| --------- | ---- |
| Read | Reads a range of the buffer, or one operand word of a named instruction. |
| Write | Writes one operand word, or a range. Applied as one, at the frame boundary. |
| Push | Inserts an instruction **behind** a named handle; behind handle 0 to place it first. |
| Pull | Removes the instruction with that handle. |

**Script opcodes `0x8300-0x8303`** are the script machine's, not the renderer's: they exist so a script can reach these four. They never appear in a render buffer.
### Service
The service carries the same four plus create, delete, save, load and **list**. Its command range is assigned in [Command ID Table](../Command%20ID%20Table.md).

| Name | Request | Response | Note |
| ---- | ------- | -------- | ---- |
| List | - | block, instance, length, count per stack | **Which stacks exist** - what a client asks first. |
| Read | block, instance, offset, length | Buffer bytes | **What is in one of them.** |
| Write | block, instance, offset, length, bytes | Success flag | Applied as one; the renderer never sees a partial write. |
| Push | block, instance, behind handle, instruction | New handle | Insert behind that handle. |
| Pull | block, instance, handle | Success flag | Remove that instruction. |
| Create | block, instance | Success flag | Empties the stack and allocates the buffer. |
| Delete | block, instance | Success flag | Frees the buffer; the display draws nothing. |
| Save | block, instance | Success flag | Writes `.RD_XX`. |
| Load | block, instance | Success flag | Reads `.RD_XX` and replaces the stack. |

A write past the buffer, a handle that does not exist, a word offset past an instruction's operands, and a push that would exceed the buffer are each refused **by name**, with the shortfall or the offending handle, and the stack is left as it was.
### Limits
Each limit is a named ceiling, refused by name when exceeded, never clamped.

| Limit | Provisional | Note |
| ----- | ----------- | ---- |
| `RenderMaxBytes` | 8 192 | Buffer, in bytes. |
| `RenderHandleStep` | 16 | Insertion gap. |
| `RenderMaxHandles` | 65 535 | The handle space, exclusive of zero. |
| `RenderMaxEdge` | 4 | Mask edge width, in cells. |

The byte ceiling is the binding one: a list is refused when it does not fit, whatever it holds.
### Semantics
These are the rules two implementations must share. Everything here is stated in panel cells, and every quantity is Q16.16 unless it says otherwise.
#### Coordinates
The panel's origin is the top-left cell, x to the right and y downward. Cell `(x, y)` covers the square `[x, x+1) x [y, y+1)`, and its centre is `(x + 0.5, y + 0.5)`.

A shape's geometry is transformed **before** it is rasterised: the current transform is applied to the shape's vertices and edges, and the rasteriser then works in panel cells. There is no per-pixel transform, so a rotated shape is not resampled - its edges are transformed and filled exactly. Because `Transform` composes, a run of them is one accumulated matrix by the time a mask is built.
#### Coverage
Coverage is **8 bits per pixel**, produced by the mask and consumed by the paint:

- `edge = 0`: a pixel is inside the shape or it is not - 255 or 0, decided by its centre.
- `edge > 0`: the signed distance from the pixel centre to the shape's edge ramps over the edge width, `cov = clamp(255 * d / edge)`, so the boundary is a ramp rather than a step. Distance is analytic for `Rect` and `Ellipse`, and measured to the nearest segment for `Poly`, `Path` and `Outline`.

Mask operations combine coverage values: `Replace` copies, `Add` saturates the sum, `Cut` subtracts, `Xor` is the absolute difference, and `Intersect` takes the minimum.

There is no separate anti-aliasing stage: the edge width is the only thing that softens a boundary, and a hard edge is what `edge = 0` asks for. That keeps the picture deterministic and lets the host harness compare buffers byte for byte.
#### Paint
- The buffer is **RGBA8888**, one pixel per layout cell, rows packed with no padding. Alpha is stored, because a picture is composed in layers and the layers have to survive to the scanout.
- A colouring op carries either one RGBA colour or two plus an `extent`; its weight at a pixel is `a = colour_alpha * cov / 255`, with `cov` from the mask.
- The blend is **source-over** on the whole buffer: `dst = src*a + dst*(255-a)`, per channel including alpha, `dst_alpha = a + dst_alpha*(255-a)/255`.
- The strip's **RGBA to RGBW** conversion happens at scanout, not in the buffer: the buffer is composited over black (alpha resolved), then `w = min(r, g, b)` with the three channels reduced by `w` - the rule the panel's white LED needs to show a neutral white without tinting the coloured parts.
- A shape wholly outside the panel paints nothing. A shape that straddles an edge is clipped **per scanline** - the span is intersected with the panel, never rejected.
#### Determinism
The same list executed against the same starting buffer produces the **same bytes**, always. That is the property the host harness tests, and the reason the semantics above are stated rather than left to the implementation.
### Relationship to the Display Blocks
The dynamic block that carries geometry today (`Snowflake`, its fields and keys) is **not read by the renderer** once a stack exists. It remains as an authoring input: a script or the app may read it and emit instructions from it, which is how the current picture becomes a stack without a compiler.

Both paths can run while that happens: a display executes its stack when it has one, and falls back to the parameter renderer when it does not. The fallback is retired when the two produce byte-identical RGB for the same picture.
