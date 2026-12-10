#pragma once

// Execution: the buffer's instructions become an RGBA picture, with a one-byte coverage mask in
// between (Docs/Services/Render.md, "Semantics").
//
// Three categories: transformation (Transform, ResetTransform), masking (ResetMask, Rect,
// Ellipse, Poly) and colouring (Fill, BlendLinear, BlendRadial). The opcodes the doc lists but
// this phase leaves out (Outline, Points, Noise, HalfPlane, Parabola, DualParabola, Curve, Nop)
// are not in the dispatch: the decoder refuses them as unknown before execution is reached.
//
// Fixed point throughout: every operand and every intermediate is Q16.16 (Number), the coverage
// is one byte and the picture is RGBA8888. Nothing here allocates - the RGBA buffer and the
// coverage buffer are the caller's.
//
// The shape's geometry is transformed BEFORE it is rasterised (the doc's "Coordinates"), and the
// way that is done here is the exact equivalent: the current transform maps local cells to panel
// cells, so the rasteriser inverts it once per instruction and asks, for each pixel centre, where
// that centre lies in the shape's own space. No pixel is resampled and a rotated shape's edges are
// the transformed edges.

#include <cstdint>

#include "Core/Types/Number.h"
#include "Render/RenderDefs.h"

// --- affine transforms, Q16.16 --------------------------------------------------------------
//
//	panel = [M00 M01 M02; M10 M11 M12] * local
//
// which is the display's own Offset shape (Blocks/Vysi1Layout.h: Matrix<2,3>, identity by
// default), so the transform state begins wherever the display block says the buffer sits.
struct RenderAffine
{
	Number M00 = Number(1);
	Number M01 = Number(0);
	Number M02 = Number(0);
	Number M10 = Number(0);
	Number M11 = Number(1);
	Number M12 = Number(0);
};

static inline RenderAffine RenderAffineIdentity()
{
	RenderAffine Out;
	return Out;
}

// Resolves the current transform's inverse once per instruction, plus the factor that turns a
// distance measured in the shape's own space into one measured in panel cells. For a rotation or
// a translation the factor is exactly 1; for a scale it is sqrt(|det|), which is the uniform
// measure of that scale. A singular transform has no inverse, so its instruction covers nothing.
struct RenderLocalMap
{
	Number A, B, C; // local x = A*px + B*py + C
	Number D, E, F; // local y = D*px + E*py + F
	Number Scale;   // local distance -> panel distance
	bool Valid = false;
};

// Q16.16 square root by binary digit extraction (integer only, so it behaves the same on every
// target - Number's own sqrt() is compiled out on SCALAR_ONLY builds).
static inline uint32_t RenderIsqrt64(uint64_t Value)
{
	if (Value == 0)
		return 0;
	uint64_t Result = 0;
	uint64_t Bit = (uint64_t)1 << 62;
	while (Bit > Value)
		Bit >>= 2;
	while (Bit != 0)
	{
		if (Value >= Result + Bit)
		{
			Value -= Result + Bit;
			Result = (Result >> 1) + Bit;
		}
		else
		{
			Result >>= 1;
		}
		Bit >>= 2;
	}
	return (uint32_t)Result;
}

// sqrt of a Q16.16 value, in Q16.16. Negative input is 0 (there is no distance to take).
static inline Number RenderSqrt(Number Value)
{
	if (Value.Value <= 0)
		return Number(0);
	// Value = v * 2^16, so sqrt(Value * 2^16) = sqrt(v) * 2^16.
	return Number::FromRaw((int32_t)RenderIsqrt64((uint64_t)(uint32_t)Value.Value << 16));
}

static inline Number RenderLength(Number X, Number Y)
{
	return RenderSqrt(X * X + Y * Y);
}

static inline void RenderLocalMapPrepare(const RenderAffine &M, RenderLocalMap &Out)
{
	Out.Valid = false;
	const Number Det = M.M00 * M.M11 - M.M01 * M.M10;
	if (Det.Value == 0)
		return;
	const Number A = M.M11 / Det;
	const Number B = -M.M01 / Det;
	const Number D = -M.M10 / Det;
	const Number E = M.M00 / Det;
	Out.A = A;
	Out.B = B;
	Out.C = -(A * M.M02 + B * M.M12);
	Out.D = D;
	Out.E = E;
	Out.F = -(D * M.M02 + E * M.M12);
	const Number AbsDet = Number::FromRaw(Det.Value < 0 ? -Det.Value : Det.Value);
	Out.Scale = RenderSqrt(AbsDet);
	Out.Valid = true;
}

// Post-multiplied composition: A then B is B * A in this notation, i.e. the new instruction's
// matrix applies to the shape first and the accumulated transform carries the result - which is
// what makes a run of Transform instructions "one accumulated matrix" instead of a stack.
static inline RenderAffine RenderAffineCompose(const RenderAffine &Left, const RenderAffine &Right)
{
	RenderAffine Out;
	Out.M00 = Left.M00 * Right.M00 + Left.M01 * Right.M10;
	Out.M01 = Left.M00 * Right.M01 + Left.M01 * Right.M11;
	Out.M02 = Left.M00 * Right.M02 + Left.M01 * Right.M12 + Left.M02;
	Out.M10 = Left.M10 * Right.M00 + Left.M11 * Right.M10;
	Out.M11 = Left.M10 * Right.M01 + Left.M11 * Right.M11;
	Out.M12 = Left.M10 * Right.M02 + Left.M11 * Right.M12 + Left.M12;
	return Out;
}

// --- the canvas ------------------------------------------------------------------------------

struct RenderCanvas
{
	uint8_t *Rgba = nullptr;     // Width * Height * 4, RGBA8888, rows packed
	uint8_t *Coverage = nullptr; // Width * Height, 255 = included
	uint16_t Width = 0;
	uint16_t Height = 0;
	RenderAffine Transform;      // the current transform
	RenderAffine DisplayOffset;  // where every execution begins and ResetTransform returns
};

// Turns the canvas back into the state every execution begins from: a transparent-black buffer,
// the mask included everywhere, and the transform at the display's Offset.
static inline void RenderCanvasReset(RenderCanvas &C)
{
	const uint32_t Pixels = (uint32_t)C.Width * C.Height;
	for (uint32_t I = 0; I < Pixels; ++I)
	{
		C.Rgba[I * 4 + 0] = 0;
		C.Rgba[I * 4 + 1] = 0;
		C.Rgba[I * 4 + 2] = 0;
		C.Rgba[I * 4 + 3] = 0;
		C.Coverage[I] = RenderCoverageIncluded;
	}
	C.Transform = C.DisplayOffset;
}

static inline void RenderCanvasBegin(RenderCanvas &C, uint8_t *Rgba, uint8_t *Coverage,
									 uint16_t Width, uint16_t Height, const RenderAffine &DisplayOffset)
{
	C.Rgba = Rgba;
	C.Coverage = Coverage;
	C.Width = Width;
	C.Height = Height;
	C.DisplayOffset = DisplayOffset;
	RenderCanvasReset(C);
}

// --- coverage --------------------------------------------------------------------------------

// cov = clamp(255 * d / edge) with d the signed distance to the boundary, so the ramp runs
// inward from the edge and a pixel exactly on it is half covered. edge = 0 is a hard step taken
// at the pixel centre, which is what makes the picture comparable byte for byte.
static inline uint8_t RenderShapeCoverage(bool Inside, Number Distance, Number Edge)
{
	if (Edge.Value <= 0)
		return Inside ? 255 : 0;
	const Number Cov = (Number(255) * Distance) / Edge;
	const int32_t Value = Cov.RoundToInt();
	if (Value < 0)
		return 0;
	if (Value > 255)
		return 255;
	return (uint8_t)Value;
}

// How a masking instruction combines its shape with the mask (the doc's "Mask operation" table).
// A value outside the six is not one of them; it is taken as Replace so the picture stays
// defined rather than depending on uninitialised state.
static inline uint8_t RenderMaskCombine(uint8_t Dest, uint8_t Shape, RenderMaskOp Op)
{
	switch (Op)
	{
	case RenderMaskOp::Add:
	{
		const uint16_t Sum = (uint16_t)Dest + (uint16_t)Shape;
		return (uint8_t)(Sum > 255 ? 255 : Sum);
	}
	case RenderMaskOp::Cut:
		return (uint8_t)(Dest > Shape ? Dest - Shape : 0);
	case RenderMaskOp::Xor:
		return (uint8_t)(Dest > Shape ? Dest - Shape : Shape - Dest);
	case RenderMaskOp::Intersect:
		return Dest < Shape ? Dest : Shape;
	case RenderMaskOp::Replace:
	default:
		return Shape;
	}
}

// Invert flips the finished mask over the whole panel - "how a side is chosen", and the reason no
// instruction carries a side operand. It is not about the shape at all.
static inline void RenderMaskInvert(RenderCanvas &C)
{
	const uint32_t Pixels = (uint32_t)C.Width * C.Height;
	for (uint32_t I = 0; I < Pixels; ++I)
		C.Coverage[I] = (uint8_t)(255 - C.Coverage[I]);
}

// --- shapes ----------------------------------------------------------------------------------
//
// Each shape walks the panel's pixel centres, asks where the centre lies in the shape's own space
// (the inverse transform), takes the signed distance to the shape's boundary there, converts it to
// panel cells and combines the resulting coverage. A shape wholly outside paints nothing; one that
// straddles an edge is clipped by the walk itself, per scanline.

static inline Number RenderPixelCentre(uint16_t Cell)
{
	return Number((int32_t)Cell) + Number::FromRaw(1 << 15);
}

static inline void RenderMaskRect(RenderCanvas &C, const RenderLocalMap &L, RenderMaskOp Op,
								  Number Edge, Number Width, Number Height)
{
	const Number HalfX = Width / 2;
	const Number HalfY = Height / 2;
	for (uint16_t Y = 0; Y < C.Height; ++Y)
	{
		const Number Py = RenderPixelCentre(Y);
		for (uint16_t X = 0; X < C.Width; ++X)
		{
			const Number Px = RenderPixelCentre(X);
			const Number Qx = L.A * Px + L.B * Py + L.C;
			const Number Qy = L.D * Px + L.E * Py + L.F;
			const Number Dx = abs(Qx) - HalfX;
			const Number Dy = abs(Qy) - HalfY;
			const bool Inside = Dx.Value <= 0 && Dy.Value <= 0;
			Number Distance;
			if (Inside)
			{
				// Nearest edge, positive inward: min(hx - |qx|, hy - |qy|).
				Distance = -(Dx > Dy ? Dx : Dy);
			}
			else
			{
				const Number Ox = Dx.Value > 0 ? Dx : Number(0);
				const Number Oy = Dy.Value > 0 ? Dy : Number(0);
				Distance = -RenderLength(Ox, Oy);
			}
			const uint8_t Shape = RenderShapeCoverage(Inside, Distance * L.Scale, Edge);
			uint8_t &Pixel = C.Coverage[(uint32_t)Y * C.Width + X];
			Pixel = RenderMaskCombine(Pixel, Shape, Op);
		}
	}
}

static inline void RenderMaskEllipse(RenderCanvas &C, const RenderLocalMap &L, RenderMaskOp Op,
									 Number Edge, Number RadiusX, Number RadiusY)
{
	if (RadiusX.Value <= 0 || RadiusY.Value <= 0)
		return;
	const Number MinRadius = RadiusX < RadiusY ? RadiusX : RadiusY;
	for (uint16_t Y = 0; Y < C.Height; ++Y)
	{
		const Number Py = RenderPixelCentre(Y);
		for (uint16_t X = 0; X < C.Width; ++X)
		{
			const Number Px = RenderPixelCentre(X);
			const Number Qx = (L.A * Px + L.B * Py + L.C) / RadiusX;
			const Number Qy = (L.D * Px + L.E * Py + L.F) / RadiusY;
			// Normalised radius: 1 exactly on the boundary, so the ramp crosses it at 1.
			const Number Radius = RenderLength(Qx, Qy);
			const bool Inside = Radius.Value <= Number(1).Value;
			const Number Distance = (Number(1) - Radius) * MinRadius;
			const uint8_t Shape = RenderShapeCoverage(Inside, Distance * L.Scale, Edge);
			uint8_t &Pixel = C.Coverage[(uint32_t)Y * C.Width + X];
			Pixel = RenderMaskCombine(Pixel, Shape, Op);
		}
	}
}

// One edge of a polygon, read straight out of the buffer's operands: a Poly carries its points as
// (x, y) words and nothing stores them, so both the winding pass and the distance pass read the
// instruction again rather than allocating a list.
static inline void RenderPolyPoint(const uint8_t *Buffer, uint16_t FirstWord, uint16_t Index,
								   Number &OutX, Number &OutY)
{
	OutX = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(FirstWord + 8 * Index)));
	OutY = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(FirstWord + 8 * Index + 4)));
}

static inline bool RenderPolyWinding(const uint8_t *Buffer, uint16_t FirstWord, uint16_t Points,
									 Number Px, Number Py)
{
	int32_t Winding = 0;
	Number Ax, Ay, Bx, By;
	RenderPolyPoint(Buffer, FirstWord, (uint16_t)(Points - 1), Ax, Ay);
	for (uint16_t I = 0; I < Points; ++I)
	{
		RenderPolyPoint(Buffer, FirstWord, I, Bx, By);
		if (Ay.Value <= Py.Value)
		{
			// Upward crossing, and the point is to the left of the edge.
			const Number Cross = (Bx - Ax) * (Py - Ay) - (Px - Ax) * (By - Ay);
			if (By.Value > Py.Value && Cross.Value > 0)
				++Winding;
		}
		else
		{
			const Number Cross = (Bx - Ax) * (Py - Ay) - (Px - Ax) * (By - Ay);
			if (By.Value <= Py.Value && Cross.Value < 0)
				--Winding;
		}
		Ax = Bx;
		Ay = By;
	}
	return Winding != 0;
}

static inline Number RenderSegmentDistance(const uint8_t *Buffer, uint16_t FirstWord,
										   uint16_t Points, uint16_t Index, Number Px, Number Py)
{
	Number Ax, Ay, Bx, By;
	RenderPolyPoint(Buffer, FirstWord, Index, Ax, Ay);
	RenderPolyPoint(Buffer, FirstWord, (uint16_t)((Index + 1) % Points), Bx, By);
	const Number Ex = Bx - Ax;
	const Number Ey = By - Ay;
	const Number LengthSq = Ex * Ex + Ey * Ey;
	if (LengthSq.Value == 0)
		return RenderLength(Px - Ax, Py - Ay);
	Number T = ((Px - Ax) * Ex + (Py - Ay) * Ey) / LengthSq;
	if (T.Value < 0)
		T = Number(0);
	if (T.Value > Number(1).Value)
		T = Number(1);
	return RenderLength(Px - (Ax + T * Ex), Py - (Ay + T * Ey));
}

static inline void RenderMaskPoly(RenderCanvas &C, const RenderLocalMap &L, RenderMaskOp Op,
								  Number Edge, const uint8_t *Buffer, uint16_t FirstWord,
								  uint16_t Points)
{
	for (uint16_t Y = 0; Y < C.Height; ++Y)
	{
		const Number Py = RenderPixelCentre(Y);
		for (uint16_t X = 0; X < C.Width; ++X)
		{
			const Number Px = RenderPixelCentre(X);
			const Number Qx = L.A * Px + L.B * Py + L.C;
			const Number Qy = L.D * Px + L.E * Py + L.F;
			const bool Inside = RenderPolyWinding(Buffer, FirstWord, Points, Qx, Qy);
			Number Nearest = 0;
			for (uint16_t I = 0; I < Points; ++I)
			{
				const Number D = RenderSegmentDistance(Buffer, FirstWord, Points, I, Qx, Qy);
				if (I == 0 || D < Nearest)
					Nearest = D;
			}
			const Number Distance = Inside ? Nearest : -Nearest;
			const uint8_t Shape = RenderShapeCoverage(Inside, Distance * L.Scale, Edge);
			uint8_t &Pixel = C.Coverage[(uint32_t)Y * C.Width + X];
			Pixel = RenderMaskCombine(Pixel, Shape, Op);
		}
	}
}

// --- colouring -------------------------------------------------------------------------------

static inline uint8_t RenderColourChannel(uint32_t Colour, uint8_t Channel)
{
	return (uint8_t)((Colour >> (8 * Channel)) & 0xFF);
}

// Source-over, exactly as the doc states it: a = colour_alpha * cov / 255, then
// dst = src * a + dst * (255 - a) per channel with dst_alpha = a + dst_alpha * (255 - a) / 255.
static inline void RenderBlendPixel(uint8_t *Pixel, uint32_t Colour, uint8_t Coverage)
{
	const uint32_t Alpha = ((uint32_t)RenderColourChannel(Colour, 3) * (uint32_t)Coverage + 127) / 255;
	const uint32_t Inverse = 255 - Alpha;
	for (uint8_t Channel = 0; Channel < 3; ++Channel)
	{
		const uint32_t Source = RenderColourChannel(Colour, Channel);
		Pixel[Channel] = (uint8_t)((Source * Alpha + Pixel[Channel] * Inverse + 127) / 255);
	}
	Pixel[3] = (uint8_t)(Alpha + (Pixel[3] * Inverse + 127) / 255);
}

// The colour a two-colour ramp states at a position: t = 0 is A, t = 255 is B.
static inline uint32_t RenderRampColour(uint32_t ColourA, uint32_t ColourB, uint8_t T)
{
	uint32_t Out = 0;
	const uint32_t Inverse = 255 - T;
	for (uint8_t Channel = 0; Channel < 4; ++Channel)
	{
		const uint32_t Value = (RenderColourChannel(ColourA, Channel) * Inverse +
								RenderColourChannel(ColourB, Channel) * T + 127) /
							   255;
		Out |= (Value & 0xFF) << (8 * Channel);
	}
	return Out;
}

// 0..255 from a Q16.16 position along the ramp's extent. Beyond the extent the far colour holds,
// which is why the clamp is at both ends.
static inline uint8_t RenderRampPosition(Number Along, Number Extent)
{
	if (Extent.Value <= 0)
		return 255;
	const Number Scaled = (Along / Extent) * 255;
	const int32_t Value = Scaled.RoundToInt();
	if (Value <= 0)
		return 0;
	if (Value >= 255)
		return 255;
	return (uint8_t)Value;
}

static inline void RenderPaintFill(RenderCanvas &C, uint32_t Colour)
{
	const uint32_t Pixels = (uint32_t)C.Width * C.Height;
	for (uint32_t I = 0; I < Pixels; ++I)
		RenderBlendPixel(&C.Rgba[I * 4], Colour, C.Coverage[I]);
}

static inline void RenderPaintRamp(RenderCanvas &C, const RenderLocalMap &L, uint32_t ColourA,
								   uint32_t ColourB, Number Extent, bool Radial)
{
	for (uint16_t Y = 0; Y < C.Height; ++Y)
	{
		const Number Py = RenderPixelCentre(Y);
		for (uint16_t X = 0; X < C.Width; ++X)
		{
			const Number Px = RenderPixelCentre(X);
			const Number Qx = L.A * Px + L.B * Py + L.C;
			const Number Qy = L.D * Px + L.E * Py + L.F;
			// The ramp runs along the current transform's +x axis from its origin, so its
			// position is the local x (linear) or the local radius (radial): the transform
			// already stated the orientation, which is why no colouring op carries one.
			const Number Along = Radial ? RenderLength(Qx, Qy) : Qx;
			const uint8_t T = RenderRampPosition(Along, Extent);
			RenderBlendPixel(&C.Rgba[((uint32_t)Y * C.Width + X) * 4],
							 RenderRampColour(ColourA, ColourB, T), C.Coverage[(uint32_t)Y * C.Width + X]);
		}
	}
}

// --- dispatch --------------------------------------------------------------------------------

static inline RenderMaskOp RenderMaskOpOf(uint32_t Operand)
{
	return (RenderMaskOp)(uint8_t)(Operand & 0xFF);
}

static inline void RenderExecute(const uint8_t *Buffer, const RenderTable &Table, RenderCanvas &C)
{
	for (uint16_t Index = 0; Index < Table.Count; ++Index)
	{
		const uint16_t Offset = Table.Entries[Index].Offset;
		const uint8_t Opcode = Buffer[Offset];
		const uint16_t Operand = (uint16_t)(Offset + 4);
		RenderLocalMap Local;
		switch (Opcode)
		{
		case (uint8_t)RenderOpcode::Transform:
		{
			RenderAffine Next;
			Next.M00 = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 0)));
			Next.M01 = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 4)));
			Next.M02 = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 8)));
			Next.M10 = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 12)));
			Next.M11 = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 16)));
			Next.M12 = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 20)));
			C.Transform = RenderAffineCompose(C.Transform, Next);
			break;
		}
		case (uint8_t)RenderOpcode::ResetTransform:
			C.Transform = C.DisplayOffset;
			break;
		case (uint8_t)RenderOpcode::ResetMask:
			for (uint32_t I = 0; I < (uint32_t)C.Width * C.Height; ++I)
				C.Coverage[I] = RenderCoverageIncluded;
			break;
		case (uint8_t)RenderOpcode::Rect:
		case (uint8_t)RenderOpcode::Ellipse:
		case (uint8_t)RenderOpcode::Poly:
		{
			const RenderMaskOp Mode = RenderMaskOpOf(RenderWord(Buffer, Operand));
			if (Mode == RenderMaskOp::Invert)
			{
				// The flip is over the whole mask and the shape is not part of it.
				RenderMaskInvert(C);
				break;
			}
			RenderLocalMapPrepare(C.Transform, Local);
			if (!Local.Valid)
				break;
			const Number Edge = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 4)));
			if (Opcode == (uint8_t)RenderOpcode::Rect)
			{
				const Number Width = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 8)));
				const Number Height = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 12)));
				RenderMaskRect(C, Local, Mode, Edge, Width, Height);
			}
			else if (Opcode == (uint8_t)RenderOpcode::Ellipse)
			{
				const Number RadiusX = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 8)));
				const Number RadiusY = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 12)));
				RenderMaskEllipse(C, Local, Mode, Edge, RadiusX, RadiusY);
			}
			else
			{
				const uint16_t Words = Buffer[Offset + 1];
				const uint16_t Points = (uint16_t)((Words - 2) / 2);
				RenderMaskPoly(C, Local, Mode, Edge, Buffer, (uint16_t)(Operand + 8), Points);
			}
			break;
		}
		case (uint8_t)RenderOpcode::Fill:
			RenderPaintFill(C, RenderWord(Buffer, Operand));
			break;
		case (uint8_t)RenderOpcode::BlendLinear:
		case (uint8_t)RenderOpcode::BlendRadial:
		{
			RenderLocalMapPrepare(C.Transform, Local);
			if (!Local.Valid)
				break;
			const uint32_t ColourA = RenderWord(Buffer, Operand);
			const uint32_t ColourB = RenderWord(Buffer, (uint16_t)(Operand + 4));
			const Number Extent = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 8)));
			RenderPaintRamp(C, Local, ColourA, ColourB, Extent,
							Opcode == (uint8_t)RenderOpcode::BlendRadial);
			break;
		}
		default:
			// The decoder refuses an unknown opcode, so execution never sees one.
			break;
		}
	}
}
