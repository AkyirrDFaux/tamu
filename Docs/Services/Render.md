A display draws by executing an instruction stack it owns, not by reading a block of parameters. The stack is a byte stream of self-describing instructions in the display's own memory, built and changed at runtime by scripts, persisted as a file and loaded at boot.

The pipeline is stated in one direction: primitives are specified by **coordinates and distances**, painted with **alpha and colour**, rasterised into an RGBA buffer, and the layout file maps buffer pixels to physical LEDs at scanout. Nothing in the stack knows about LED order, and nothing in the layout knows what drew a pixel.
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
| Invert | 5 | Flips the whole mask: `cov = 255 - cov`. |

**Invert is how a side is chosen.** An open curve has a stated inside, and `... Invert` is the other side of it - so no instruction needs a side operand, and every mask gets the flip rather than only the two that would have taken one.

The mask operation is a property of the instruction, not hidden state: `Rect ... Intersect` is a clip, and a rounded rectangle is a rectangle whose edge is stated.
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
| 0x13 | `Poly` | mode, edge, coordinates | Closed polygon, non-zero winding. The point count is the operand count. |
| 0x14 | `Outline` | mode, width | The boundary of the last shape, widened to `width` and applied with `mode`. |
| 0x15 | `Points` | mode, cells | Coverage exactly at the cells named - one word each, row in the high byte, column in the low. |
| 0x16 | `Noise` | mode, kind, seed, threshold | Coverage from a hashed field: texture a shape cannot give. |
| 0x17 | `HalfPlane` | mode, edge | The straight split: everything on one side of the transform's x axis. |
| 0x18 | `Parabola` | mode, edge, k | One parabola, apex at the transform origin, `y = k * x^2`, covering the side it opens toward. |
| 0x19 | `DualParabola` | mode, edge, k, separation | Two mirrored parabolas, `separation` apart, covering the lens between them. |
| 0x1A | `Curve` | mode, edge, points | An open quadratic chain: it splits the panel, it does not enclose it. |

**No instruction states how many elements it carries.** The operand-word count in the header already says it, so a list of points, a coordinate pair set or a stack of cells is exactly as long as its count says and not a byte more - which also means the buffer cannot disagree with itself about a length.

**`edge` is the width of the mask's own edge**, and it exists because a hard edge on a 16-cell display reads as blocks: this panel is sparse enough that anything drawn without an edge reads as squares rather than shapes. A mask with `edge = 0` is a hard step; with `edge > 0`, coverage ramps across that many cells at the boundary, inward. The parameter is per mask rather than global because a background wants a hard edge and a flake does not.
#### Noise kinds
`Noise` names a **kind** because one hashed field is not enough to be useful:

| Kind | Value | Coverage |
| ---- | ----- | -------- |
| White | 0 | A hash of `(x, y, seed)` per cell, compared to the threshold. Grain with no structure. |
| Value | 1 | A hashed lattice, bilinearly interpolated, compared to the threshold. Soft blobs, closer to a cloud. |
| Fbm | 2 | Two octaves of Value, so structure holds at both scales: what reads as a snow drift rather than a sprinkle. |

The seed selects which field, and the same seed is the same pattern forever, so a picture is reproducible and the harness can compare bytes.
#### Splitting shapes
`HalfPlane`, `Parabola`, `DualParabola` and `Curve` are **open**: they divide the panel into two halves rather than enclosing a region. Each has a defined **inside**, and `Invert` is how you take the other half.

`HalfPlane` is the straight split - everything on one side of the transform's x axis, at the transform's origin. It is the primitive every curved splitter degenerates to, and it earns its opcode because the common case (a horizon, a mask edge that is simply a line) should not pay for a curvature operand it does not use.

`Parabola` is `y = k * x^2` with its apex at the transform's origin and its axis along the transform's +y, so `k` is curvature and nothing else - orientation is the transform's, as it is for every mask. Its inside is the **concave side**, the one it opens toward; `Parabola ... Invert` is everything above it. `k = 0` is `HalfPlane`, which is why the two can never disagree about a limit.

`DualParabola` places that parabola at `+separation/2` and its mirror at `-separation/2` along the transform's x axis. Its inside is the **lens between them** - the eye, the leaf, the petal - and `Invert` keeps both cups instead. This is the shape a snowflake arm actually is, and it is one instruction instead of a polygon that approximates it at whatever vertices someone happened to pick.

`Curve` is the same idea with an arbitrary outline: an open quadratic chain, `(x, y, kind)` per point, `kind = 1` marking a control point for the next. Its inside is **the left of the direction of travel** - the same handedness the polygon winding uses - so a chain that turns one way and a chain that turns the other are the two halves of the panel, stated the same way. It does not close, and it does not enclose: a chain of curves that closes is an area, which is a different thing and is not in this set.

Other shapes are composed from these: a rotated or skewed rectangle is `Rect` under a `Transform`, a ring is `Ellipse Add` then `Ellipse Cut`, and a straight line is a thin `Rect` or `HalfPlane`'s edge.
#### Outline
`Outline` reads the boundary of the **last shape** - `Rect`, `Ellipse`, `Poly` or `Curve` - widens it symmetrically by `width`, and applies that band to the mask with its own `mode`. So `Rect` then `Outline` is a border without restating the rectangle, `Ellipse Cut` then `Ellipse Outline Add` is a ring, and `Curve` then `Outline` is a curved line of a stated width - which is what a line is, since a straight one is `HalfPlane`'s edge or a thin `Rect`.

There is no path instruction: a path that only states a line is a `Curve`, and one that closes is an area this set does not have.
#### Points and Noise
- **`Points`** names cells directly. A glyph, an arrow, a single lit pixel has no smaller description on a 16x16 panel, and every geometric mask would only approximate it.
- **`Noise`** takes coverage from a hash of `(x, y, seed)` against a threshold. It is the one texture this panel can afford: dithering needs resolution to be read as tone and there is none to spare at 16 cells, while a hashed sprinkle across a mask reads as grain at any resolution. Two `Noise` with different seeds are two different patterns; the same seed is the same pattern, always.

Everything else that looks like another mask opcode is already one: a rotated or skewed rectangle is `Rect` under a `Transform`, and a ring is `Ellipse Add` then `Ellipse Cut`.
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

The buffer carries **no terminator instruction**: its length ends it, and a second statement of that fact could only disagree with it.

The colouring category carries **no alpha multiplier**: each blend states its own colours with alpha, and a multiplier on top of them is one more opcode when a picture needs it.
### Editing and Script Access
One read, one write, one insert, one remove - and **no commit**: a write is one operation applied as a whole, so the renderer never sees half of it and there is nothing to publish.

| Operation | Note |
| --------- | ---- |
| Read | Reads a range of the buffer, or one operand word of a named instruction. |
| Write | Writes one operand word, or a range. Applied as one, at the frame boundary. |
| Push | Inserts an instruction **behind** a named handle; behind handle 0 to place it first. |
| Pull | Removes the instruction with that handle. |

**Script opcodes `0x9000-0x9300`** are the script machine's, not the renderer's: they exist so a script can reach these four. They never appear in a render buffer. Their rows are in [Script](Script.md)'s instruction table, in the Service category.
### Service
The service carries the same four plus create, delete, save, load and **list**. A device states whether it carries this service in its capabilities; a client that does not find that statement must not send it. Its command range is assigned in [Command ID Table](../Command%20ID%20Table.md).

| Name | Request | Response | Note |
| ---- | ------- | -------- | ---- |
| List | - | index, length, count per buffer | **Which buffers exist** - what a client asks first. |
| Read | index, offset, length | Buffer bytes | **What is in one of them.** |
| Write | index, offset, length, bytes | Success flag | Applied as one; the renderer never sees a partial write. |
| Push | index, behind handle, instruction | New handle | Insert behind that handle. |
| Pull | index, handle | Success flag | Remove that instruction. |
| Create | index | Success flag | Empties the stack and allocates the buffer. |
| Delete | index | Success flag | Frees the buffer; the display draws nothing. |
| Save | index | Success flag | Writes `.RD_XX`, `XX` the index in hex. |
| Load | index | Success flag | Reads `.RD_XX` and replaces the stack. |

A buffer is addressed by **index**, the same number a display block names, so a client never has to know which block draws which buffer.

A **write larger than one packet's payload** carries its own fragment index, because offset and length are already in every packet: `[index u8][offset u16][length u16][fragment index u8][content ...]`. The renderer applies a write as one operation regardless of how many packets carried it, so a reader never sees a half-written instruction.

A write past the buffer, a handle that does not exist, a word offset past an instruction's operands, and a push that would exceed the buffer are each refused **by name**, with the shortfall or the offending handle, and the stack is left as it was.
### Limits
Each limit is a named ceiling, refused by name when exceeded, never clamped.

| Limit | Provisional | Note |
| ----- | ----------- | ---- |
| `RenderMaxBytes` | 8 192 | Buffer, in bytes. |
| `RenderHandleStep` | 16 | Insertion gap. |
| `RenderMaxHandles` | 65 535 | The handle space, exclusive of zero. |
| `RenderMaxEdge` | 4 | Mask edge width, in cells. |
| `RenderMaxBuffers` | 4 | Buffers that can exist at once, each up to `RenderMaxBytes`; a fifth `Create` is refused by name. |

The byte ceiling is the binding one: a list is refused when it does not fit, whatever it holds.
### Semantics
These are the rules two implementations must share. Everything here is stated in panel cells, and every quantity is Q16.16 unless it says otherwise.
#### Coordinates
The panel's origin is the top-left cell, x to the right and y downward. Cell `(x, y)` covers the square `[x, x+1) x [y, y+1)`, and its centre is `(x + 0.5, y + 0.5)`.

A shape's geometry is transformed **before** it is rasterised: the current transform is applied to the shape's vertices and edges, and the rasteriser then works in panel cells. There is no per-pixel transform, so a rotated shape is not resampled - its edges are transformed and filled exactly. Because `Transform` composes, a run of them is one accumulated matrix by the time a mask is built.
#### Coverage
Coverage is **8 bits per pixel**, produced by the mask and consumed by the paint:

- `edge = 0`: a pixel is inside the shape or it is not - 255 or 0, decided by its centre.
- `edge > 0`: the signed distance from the pixel centre to the shape's edge ramps over the edge width, `cov = clamp(255 * d / edge)`, so the boundary is a ramp rather than a step. Distance is exact for `Rect` and `Ellipse`, exact to the nearest named cell for `Points`, and measured to the nearest edge segment for `Poly`, `Curve` and `Outline`. A parabola has no closed-form distance, so it is measured against the curve sampled at the panel's cell pitch, which is the resolution the ramp is for anyway. `Noise` is binary: it has no edge to ramp, so `edge` is ignored.

Mask operations combine coverage values: `Replace` copies, `Add` saturates the sum, `Cut` subtracts, `Xor` is the absolute difference, `Intersect` takes the minimum, and `Invert` flips the finished mask - `cov = 255 - cov` over the whole panel, which is how an open curve's other side is taken.

There is no separate anti-aliasing stage: the edge width is the only thing that softens a boundary, and a hard edge is what `edge = 0` asks for. That keeps the picture deterministic and lets the host harness compare buffers byte for byte.
#### Paint
- The buffer is **RGBA8888**, one pixel per layout cell, rows packed with no padding. `A` is **alpha: opacity, the inverse of transparency** — 255 is fully opaque, 0 fully transparent. Alpha is stored, because a picture is composed in layers and the layers have to survive to the scanout.
- A colouring op carries either one RGBA colour or two plus an `extent`; its weight at a pixel is `a = colour_alpha * cov / 255`, with `cov` from the mask.
- The blend is **source-over** on the whole buffer: `dst = src*a + dst*(255-a)`, per channel including alpha, `dst_alpha = a + dst_alpha*(255-a)/255`.
- **Scanout is three channels.** The strip is three-channel; the buffer stays RGBA8888 and its alpha still composites over black, so the resolved r, g and b are what the strip receives at scanout, not in the buffer. There is no RGBW conversion.
- A shape wholly outside the panel paints nothing. A shape that straddles an edge is clipped **per scanline** - the span is intersected with the panel, never rejected.
#### Determinism
The same list executed against the same starting buffer produces the **same bytes**, always. That is the property the host harness tests, and the reason the semantics above are stated rather than left to the implementation.
### Relationship to the Display Blocks
A display block does not carry a block of parameters. It carries an **index**: the buffer it draws is the one with that index, and the layout block beside it says how the buffer's pixels reach the strip. A display with index 0 and no buffer draws nothing, which is the empty-display case and needs no flag of its own.

The pixel pipeline is the same one the strip already expects - an RGBA buffer, rows packed, one pixel per layout cell - so a layout file and a scanout do not change when the picture comes from a stack. Geometry that a script wants to build procedurally it emits as instructions; the values it reads to build them are the block's business, not the renderer's.
