#pragma once

// The whole pipeline in one call: bytes in, an RGBA buffer out - decode (which produces the
// handle table), then execute. No display, no device, and no allocation: the table, the picture
// and the coverage buffer are all the caller's.
//
// A buffer the decoder refuses is NEVER executed and the caller's picture is left untouched,
// which is the doc's rule that "a refused stack is never executed and the display keeps the stack
// it had" - the same rule one layer down, at the buffer instead of the file.

#include <cstdint>

#include "Render/RenderDecode.h"
#include "Render/RenderExec.h"

static inline bool RenderRun(const uint8_t *Buffer, uint32_t Given, uint32_t Declared,
							 uint16_t Width, uint16_t Height, const RenderAffine &DisplayOffset,
							 RenderHandleEntry *Entries, uint16_t Capacity, uint8_t *Rgba,
							 uint8_t *Coverage, RenderTable &Table, RenderRefusalInfo &Refusal)
{
	Table.Entries = Entries;
	Table.Capacity = Capacity;
	Table.Count = 0;
	if (!RenderDecode(Buffer, Given, Declared, Table, Refusal))
		return false;
	RenderCanvas Canvas;
	RenderCanvasBegin(Canvas, Rgba, Coverage, Width, Height, DisplayOffset);
	RenderExecute(Buffer, Table, Canvas);
	return true;
}
