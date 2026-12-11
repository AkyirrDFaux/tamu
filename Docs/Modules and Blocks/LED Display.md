A generic LED display interface that draws a render buffer. The LEDs are addressable and connected in series; the layout, or at least the size, must be specified.
### Static Settings Block
Contains the overall settings.

| Name                    | F.K | Flags | Size      | Note |
| ----------------------- | --- | ----- | --------- | ---- |
| Brightness              | 0   |       | Number    | 0-100 %; mapped linearly onto the layout's brightness limit |
| Offset                  | 1   | P     | `Matrix<2,3>` | A transformation that defines the 0,0 screen position and the default rotation. It is 24 B, not 28: a matrix field is exactly its cells, with no prefix. |
| Render Buffer Index     | 2   | P     | `Index`   | Index of the render buffer this display draws; -1 draws nothing |
| Layout File Name        | 3   | TR, P | `Filename` | The file containing the layout |
| Refresh Rate            | 4   | RO    | Number    | In FPS, averaged |
### Layout File
| Name                  | Size           | Note |
| --------------------- | -------------- | ---- |
| Brightness limit      | uint8          | 0-255, read as a percentage: the physical ceiling the 0-100 % Brightness setting maps onto (178 = 70 %) |
| Display width         | uint8          |      |
| Display height        | uint8          |      |
| Table of LED indexes  | uint16[W x H]  | Row first |

An index of `0xFFFF` means a missing LED. Index 0 is the first LED in the chain, 1 the second, and so on.
### Rendering
The display draws the buffer that field 2 names, and nothing else. There is no parameters block: the picture is the buffer's instructions, [the render stack](../Services/Render.md) states what they mean, and the render service is how they are written.

- **Size.** The buffer is one pixel per layout cell, so the layout's width and height are the buffer's width and height, and the display refuses to draw a buffer whose size disagrees with the layout rather than scaling it.
- **Offset is the starting transform.** Every execution begins with the transform at `Offset`, which is what `ResetTransform` returns to; it is the display's placement and rotation, not an instruction in the buffer.
- **Scanout.** The buffer's RGBA pixel is composited over black and written through the layout's LED table to the strip. The strip is three-channel; the buffer stays RGBA8888 and its alpha still composites over black. Brightness scales each channel at this point, not in the buffer.
- **Refresh rate** is measured over the frames the display actually writes, so a paused buffer shows the rate the display is free to run at.
