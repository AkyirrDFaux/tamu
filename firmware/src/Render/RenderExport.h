#pragma once

// Turning the renderer's RGBA buffer into a picture a human can look at, and into a name two runs
// can be compared by (Docs/Services/Render.md, "Paint" and "Determinism").
//
// The buffer is RGBA8888 with rows packed and alpha stored; a PPM is 8-bit RGB, so alpha is
// resolved by compositing over black exactly as scanout does ("the buffer is composited over
// black (alpha resolved)"). Nothing here writes the file: it produces the bytes, and the harness
// beside it puts them on disk.

#include <cstdint>

#include "Render/RenderDefs.h"

// Bytes a P6 file of this size occupies: the header plus three bytes per pixel. "P6\n", the two
// dimensions as decimal with a space, then "\n255\n".
static constexpr uint32_t RenderPpmDigits(uint32_t Value)
{
	uint32_t Digits = 1;
	while (Value >= 10)
	{
		Value /= 10;
		++Digits;
	}
	return Digits;
}

static constexpr uint32_t RenderPpmSize(uint16_t Width, uint16_t Height)
{
	return 3u + RenderPpmDigits(Width) + 1u + RenderPpmDigits(Height) + 5u +
		   3u * (uint32_t)Width * Height;
}

// Writes the PPM into Out and returns the number of bytes the picture wants. Callers size Out
// with RenderPpmSize; a short buffer is filled as far as it goes and the needed count is still
// returned, so the caller can tell it was short.
static inline uint32_t RenderWritePpm(const uint8_t *Rgba, uint16_t Width, uint16_t Height,
									  char *Out, uint32_t Cap)
{
	RenderText Text;
	Text.Out = Out;
	Text.Cap = Cap;
	Text.PutText("P6\n");
	Text.PutUInt(Width);
	Text.Put(' ');
	Text.PutUInt(Height);
	Text.PutText("\n255\n");
	// The header is ASCII; the pixels start where it ended. RenderText.Finish() would terminate
	// the header, so the pixel write below reuses Len, not the terminator.
	uint32_t At = Text.Len < Cap ? Text.Len : Cap;
	const uint32_t Pixels = (uint32_t)Width * Height;
	for (uint32_t I = 0; I < Pixels; ++I)
	{
		const uint8_t *Pixel = &Rgba[I * 4];
		const uint32_t Alpha = Pixel[3];
		for (uint8_t Channel = 0; Channel < 3; ++Channel)
		{
			// Over black: a channel's contribution is its own alpha, so a transparent pixel of a
			// bright colour darkens rather than inventing a colour.
			const uint8_t Value = (uint8_t)(((uint32_t)Pixel[Channel] * Alpha + 127) / 255);
			if (At < Cap)
				Out[At] = (char)Value;
			++At;
		}
	}
	return At;
}
