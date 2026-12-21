#pragma once

// Execution: the buffer's instructions become an RGBA picture, with a one-byte coverage mask in
// between (Docs/Services/Render.md, "Semantics").
//
// Three categories: transformation (Transform, ResetTransform), masking (ResetMask, Rect, Ellipse,
// Poly, Curve, Outline, Points, Noise, HalfPlane, Parabola, DualParabola) and colouring (Fill,
// BlendLinear, BlendRadial), with Nop as the control slot that executes and changes nothing. Every
// opcode Docs/Services/Render.md lists is in the dispatch, so the decoder refuses only what the
// doc does not describe.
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
#include <cstring>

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

// floor(sqrt(sqrt)) for a 32-bit integer X: floor(sqrt(X)).
static inline uint32_t RenderIsqrt32(uint32_t X)
{
	uint32_t Rem = X;
	uint32_t Root = 0;
	uint32_t Bit = (uint32_t)1 << 30;
	while (Bit > Rem)
		Bit >>= 2;
	while (Bit != 0)
	{
		if (Rem >= Root + Bit)
		{
			Rem -= Root + Bit;
			Root = (Root >> 1) + Bit;
		}
		else
		{
			Root >>= 1;
		}
		Bit >>= 2;
	}
	return Root;
}

// floor(sqrt((uint64_t)X << 16)) for a 32-bit X, exact: the low 8 bits of the root on top of
// floor(sqrt(X)) << 8, settled by eight square comparisons. Bit for bit the same answer as
// RenderIsqrt64 of the shifted value, at about a quarter of the cycles on a 32-bit target.
static inline uint32_t RenderSqrtShift16(uint32_t X)
{
	if (X == 0)
		return 0;
	const uint32_t Y = RenderIsqrt32(X);
	const uint32_t Hi = Y << 8;
	const uint64_t Target = (uint64_t)X << 16;
	uint32_t Lo = 0, Step = 128;
	while (Step != 0)
	{
		const uint32_t Mid = Lo + Step;
		const uint64_t S = (uint64_t)(Hi + Mid) * (uint64_t)(Hi + Mid);
		if (S <= Target)
			Lo = Mid;
		Step >>= 1;
	}
	return Hi + Lo;
}

// sqrt of a Q16.16 value, in Q16.16. Negative input is 0 (there is no distance to take).
static inline Number RenderSqrt(Number Value)
{
	if (Value.Value <= 0)
		return Number(0);
	// Value = v * 2^16, so sqrt(Value * 2^16) = sqrt(v) * 2^16.
	return Number::FromRaw((int32_t)RenderSqrtShift16((uint32_t)Value.Value));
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
	// A unit determinant is the common case for the composed rotations/reflections in a
	// picture: dividing by +-1.0 in 16.16 is an exact sign change, so the four 64-bit
	// divisions (and the root of |det|, which is exactly 1.0) are skipped. Same values.
	Number A, B, D, E, Scale;
	if (Det.Value == 65536)
	{
		A = M.M11;
		B = -M.M01;
		D = -M.M10;
		E = M.M00;
		Scale = Number::FromRaw(65536);
	}
	else if (Det.Value == -65536)
	{
		A = -M.M11;
		B = M.M01;
		D = M.M10;
		E = -M.M00;
		Scale = Number::FromRaw(65536);
	}
	else
	{
		A = M.M11 / Det;
		B = -M.M01 / Det;
		D = -M.M10 / Det;
		E = M.M00 / Det;
		const Number AbsDet = Number::FromRaw(Det.Value < 0 ? -Det.Value : Det.Value);
		Scale = RenderSqrt(AbsDet);
	}
	Out.A = A;
	Out.B = B;
	Out.C = -(A * M.M02 + B * M.M12);
	Out.D = D;
	Out.E = E;
	Out.F = -(D * M.M02 + E * M.M12);
	Out.Scale = Scale;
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
	// The last Rect/Ellipse/Poly/Curve this execution rasterised, which is what Outline reads. Only
	// the instruction's opcode and its byte offset in the buffer are kept, and the operands are read
	// back from there when the Outline runs: the band is that shape's own boundary, not a copy of
	// its numbers, so the two cannot drift apart. 0 (no shape yet) is not an opcode.
	uint8_t LastShapeOpcode = 0;
	uint16_t LastShapeOffset = 0;
};

// Turns the canvas back into the state every execution begins from: a transparent-black buffer,
// the mask included everywhere, the transform at the display's Offset, and no last shape.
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
	C.LastShapeOpcode = 0;
	C.LastShapeOffset = 0;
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

// The ramp, for a cell that is INSIDE a shape: cov = clamp(255 * d / edge), 255 once the cell is
// `edge` (or more) deep, so the ramp runs inward from the boundary and a pixel exactly on it is
// half covered. `edge = 0` never reaches here - that is a hard step taken at the pixel centre,
// which is what makes the picture comparable byte for byte.
//
// Membership is the caller's, and that is the point of this signature: a cell that is outside a
// shape has coverage 0 whether the shape carries an edge (its signed distance is negative) or not
// (the hard step answers 0), so an outside cell never needs a distance at all. The mask is one bit
// wherever membership already decides it; only the band - the cells within `edge` of the boundary,
// which are exactly the cells that reach this function - pays for the graded value.
//
// The clamps come BEFORE the multiply, and that is not a micro-optimisation: 255 << 16 times a
// distance of 129 cells overflows int32, so the old order (multiply, then clamp) read the wrapped
// product as negative and answered 0 - a graded-edge shape wider than ~258 cells covered nothing
// at all in its interior, which is the opposite of "a shape that straddles an edge is clipped per
// scanline, never rejected". With 0 < d < edge here, 255 * d is at most 255 * 4 cells (the decode
// refuses an edge above RenderMaxEdge), 66.8 M, and cannot overflow.
static inline uint8_t RenderInsideCoverage(Number Distance, Number Edge)
{
	if (Distance.Value <= 0)
		return 0;
	if (Distance.Value >= Edge.Value)
		return RenderCoverageIncluded;
	const Number Cov = (Number(255) * Distance) / Edge;
	return (uint8_t)Cov.RoundToInt();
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

// --- the instruction's own reach ---------------------------------------------------------------
//
// A shape covers nothing outside its own extent, so a walk never reaches past the box the shape
// spans: a cell whose centre does not map into that box is outside the shape by construction, and
// an outside cell is written exactly as the empty shape is (0 under Replace and Intersect, "leave
// the mask alone" under Add, Cut and Xor). Bounding the walk to that box is what stops a 1.4-cell
// mark from paying for every cell of a 16x16 panel, and it is not an approximation: the cells it
// leaves out are written exactly as the empty shape is, and every cell it walks is evaluated by
// the same arithmetic it always was.
//
// The extent is in the shape's own units and is mapped through the transform - the axis-aligned box
// around the transformed corners, so a rotated shape's window is its rotated box's own bounds. A
// shape whose reach is the whole panel (a half plane, a parabola, a noise field, a fill) has no
// bounded extent and is walked whole.
struct RenderExtent
{
	bool Bounded = false;
	Number MinX = 0, MinY = 0, MaxX = 0, MaxY = 0;
};

static inline void RenderExtentAdd(RenderExtent &E, Number X, Number Y)
{
	if (!E.Bounded)
	{
		E.Bounded = true;
		E.MinX = E.MaxX = X;
		E.MinY = E.MaxY = Y;
		return;
	}
	if (X < E.MinX)
		E.MinX = X;
	if (X > E.MaxX)
		E.MaxX = X;
	if (Y < E.MinY)
		E.MinY = Y;
	if (Y > E.MaxY)
		E.MaxY = Y;
}

// The cells a walk visits, half open: [X0, X1) x [Y0, Y1). The panel's own size is the default.
struct RenderWindow
{
	uint16_t X0 = 0, X1 = 0, Y0 = 0, Y1 = 0;
};

static inline void RenderWindowAll(const RenderCanvas &C, RenderWindow &W)
{
	W.X0 = 0;
	W.Y0 = 0;
	W.X1 = C.Width;
	W.Y1 = C.Height;
}

static inline bool RenderWindowIsAll(const RenderCanvas &C, const RenderWindow &W)
{
	return W.X0 == 0 && W.Y0 == 0 && W.X1 >= C.Width && W.Y1 >= C.Height;
}

// floor and ceil of a Q16.16 value in whole cells, rounding outward: the window may hold a cell too
// many (it is then evaluated and found to be the empty shape) but never one too few.
static inline int32_t RenderCellFloor(Number V)
{
	return V.Value >= 0 ? (V.Value >> 16) : -(((-V.Value) + 0xFFFF) >> 16);
}

static inline int32_t RenderCellCeil(Number V)
{
	return V.Value >= 0 ? ((V.Value + 0xFFFF) >> 16) : -((-V.Value) >> 16);
}

// The panel cells a local extent reaches: its four corners through the transform, the box around
// them, and then the cells whose CENTRE (cell + 1/2) can lie in that box, clipped to the panel:
// X + 1/2 in [LoX, HiX] is X in [ceil(LoX - 1/2), floor(HiX - 1/2) + 1). It is the exact set of
// cells that can be inside the shape: a cell centre in the shape means its local position is in
// the extent box, so its panel position is in the box's image, which is inside the axis-aligned
// box the corners span. Nothing outside this set can have nonzero coverage under any mask
// operation, so the walk may leave it alone (RenderMaskClearAway writes the empty shape there
// where Replace or Intersect needs it). `edge` does not widen it: the ramp runs inward from the
// shape's boundary, so a cell outside the shape is 0 however close it is.
static inline void RenderWindowOf(const RenderCanvas &C, const RenderAffine &M, Number Edge,
								  const RenderExtent &E, RenderWindow &W)
{
	(void)Edge;
	if (!E.Bounded)
	{
		RenderWindowAll(C, W);
		return;
	}
	const Number Half = Number::FromRaw(1 << 15);
	const Number X0r = M.M00 * E.MinX, X1r = M.M00 * E.MaxX;
	const Number Y0r = M.M01 * E.MinY, Y1r = M.M01 * E.MaxY;
	const Number Ux0r = M.M10 * E.MinX, Ux1r = M.M10 * E.MaxX;
	const Number Uy0r = M.M11 * E.MinY, Uy1r = M.M11 * E.MaxY;
	const Number Pxs[4] = {X0r + Y0r + M.M02, X1r + Y0r + M.M02, X0r + Y1r + M.M02,
						   X1r + Y1r + M.M02};
	const Number Pys[4] = {Ux0r + Uy0r + M.M12, Ux1r + Uy0r + M.M12, Ux0r + Uy1r + M.M12,
						   Ux1r + Uy1r + M.M12};
	Number LoX = 0, HiX = 0, LoY = 0, HiY = 0;
	for (uint8_t I = 0; I < 4; ++I)
	{
		const Number Px = Pxs[I];
		const Number Py = Pys[I];
		if (I == 0 || Px < LoX)
			LoX = Px;
		if (I == 0 || Px > HiX)
			HiX = Px;
		if (I == 0 || Py < LoY)
			LoY = Py;
		if (I == 0 || Py > HiY)
			HiY = Py;
	}
	int32_t X0 = RenderCellCeil(LoX - Half);
	int32_t Y0 = RenderCellCeil(LoY - Half);
	int32_t X1 = RenderCellFloor(HiX - Half) + 1;
	int32_t Y1 = RenderCellFloor(HiY - Half) + 1;
	X0 = X0 < 0 ? 0 : (X0 > (int32_t)C.Width ? (int32_t)C.Width : X0);
	Y0 = Y0 < 0 ? 0 : (Y0 > (int32_t)C.Height ? (int32_t)C.Height : Y0);
	X1 = X1 < 0 ? 0 : (X1 > (int32_t)C.Width ? (int32_t)C.Width : X1);
	Y1 = Y1 < 0 ? 0 : (Y1 > (int32_t)C.Height ? (int32_t)C.Height : Y1);
	W.X0 = (uint16_t)X0;
	W.Y0 = (uint16_t)Y0;
	W.X1 = (uint16_t)X1;
	W.Y1 = (uint16_t)Y1;
}

// The cells a bounded walk leaves out carry the empty shape's coverage: 0 under Replace (the shape
// IS the mask) and 0 under Intersect (the lesser of the mask and nothing), while Add, Cut and Xor
// combine nothing onto the mask and so leave it exactly as it was. A window over the whole panel
// leaves nothing out.
static inline void RenderMaskClearAway(RenderCanvas &C, RenderMaskOp Op, const RenderWindow &W)
{
	if (Op != RenderMaskOp::Replace && Op != RenderMaskOp::Intersect)
		return;
	if (RenderWindowIsAll(C, W))
		return;
	if (Op == RenderMaskOp::Replace)
	{
		// The walk overwrites every cell it visits, so the mask can start empty everywhere.
		std::memset(C.Coverage, 0, (uint32_t)C.Width * C.Height);
		return;
	}
	// Intersect keeps what the mask already holds inside the window, so only the cells the walk
	// does not visit are written: the rows above and below it whole, and both ends of the rows it
	// spans.
	for (uint16_t Y = 0; Y < W.Y0; ++Y)
		std::memset(C.Coverage + (uint32_t)Y * C.Width, 0, C.Width);
	for (uint16_t Y = W.Y1; Y < C.Height; ++Y)
		std::memset(C.Coverage + (uint32_t)Y * C.Width, 0, C.Width);
	for (uint16_t Y = W.Y0; Y < W.Y1; ++Y)
	{
		uint8_t *Row = C.Coverage + (uint32_t)Y * C.Width;
		std::memset(Row, 0, W.X0);
		if (W.X1 < C.Width)
			std::memset(Row + W.X1, 0, (uint32_t)C.Width - W.X1);
	}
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
								  Number Edge, Number Width, Number Height, const RenderWindow &W)
{
	// Width / 2 as a Number division: the quotient truncates toward zero, and C++'s int32
	// division by 2 has exactly the same semantics - but the compiler turns it into a shift
	// and a sign fix instead of a 64-bit software division, which the setup used to pay twice
	// per Rect (here and in RenderShapeExtent).
	const Number HalfX = Number::FromRaw(Width.Value / 2);
	const Number HalfY = Number::FromRaw(Height.Value / 2);
	const bool IdentityZero = Op == RenderMaskOp::Add || Op == RenderMaskOp::Cut ||
							  Op == RenderMaskOp::Xor;
	// A cell whose mask already decides the combination needs no shape at all: Add saturates at
	// 255 (255 + Shape clamps to 255 for every Shape), and Cut/Intersect leave 0 at 0. Skipping
	// the cell is the same arithmetic as computing it and combining; the walk still advances.
	const bool SkipSaturated = Op == RenderMaskOp::Add;
	const bool SkipEmpty = Op == RenderMaskOp::Cut || Op == RenderMaskOp::Intersect;
	const Number Px0 = RenderPixelCentre(W.X0);
	const Number Py0 = RenderPixelCentre(W.Y0);
	// The pixel centre advances by exactly 1.0 in a fixed point, and Number's multiply floors, so
	// adding the affine coefficient per step is the same value the full product would give - the
	// walk pays for one multiply per shape instead of one per cell. (floor(a*(p + k*2^16)/2^16) =
	// floor(a*p/2^16) + a*k for any sign of a and k.)
	Number QxRow = L.A * Px0 + L.B * Py0 + L.C;
	Number QyRow = L.D * Px0 + L.E * Py0 + L.F;
	for (uint16_t Y = W.Y0; Y < W.Y1; ++Y)
	{
		Number Qx = QxRow;
		Number Qy = QyRow;
		uint8_t *const Row = C.Coverage + (uint32_t)Y * C.Width;
		for (uint16_t X = W.X0; X < W.X1; ++X)
		{
			uint8_t &Pixel = Row[X];
			if ((SkipSaturated && Pixel == RenderCoverageIncluded) || (SkipEmpty && Pixel == 0))
			{
				Qx += L.A;
				Qy += L.D;
				continue;
			}
			const Number Dx = abs(Qx) - HalfX;
			const Number Dy = abs(Qy) - HalfY;
			// Membership first. Inside, the nearest edge is min(hx - |qx|, hy - |qy|) and needs no
			// root at all; outside, the coverage is 0 whatever the distance would have been, so the
			// square root an outside cell used to pay for is not computed - and on a panel mostly
			// made of outside cells that was every root this shape took.
			uint8_t Shape = 0;
			if (Dx.Value <= 0 && Dy.Value <= 0)
				Shape = Edge.Value <= 0
							? RenderCoverageIncluded
							: RenderInsideCoverage((-(Dx > Dy ? Dx : Dy)) * L.Scale, Edge);
			// The empty shape combines onto the mask as the mask itself under Add, Cut and Xor;
			// only Replace and Intersect (and an unknown operation, which is taken as Replace)
			// write it out.
			if (Shape != 0)
				Pixel = RenderMaskCombine(Pixel, Shape, Op);
			else if (!IdentityZero)
				Pixel = 0;
			Qx += L.A;
			Qy += L.D;
		}
		QxRow += L.B;
		QyRow += L.E;
	}
}

static inline void RenderMaskEllipse(RenderCanvas &C, const RenderLocalMap &L, RenderMaskOp Op,
									 Number Edge, Number RadiusX, Number RadiusY,
									 const RenderWindow &W)
{
	if (RadiusX.Value <= 0 || RadiusY.Value <= 0)
		return;
	const Number MinRadius = RadiusX < RadiusY ? RadiusX : RadiusY;
	for (uint16_t Y = W.Y0; Y < W.Y1; ++Y)
	{
		const Number Py = RenderPixelCentre(Y);
		for (uint16_t X = W.X0; X < W.X1; ++X)
		{
			const Number Px = RenderPixelCentre(X);
			const Number Qx = (L.A * Px + L.B * Py + L.C) / RadiusX;
			const Number Qy = (L.D * Px + L.E * Py + L.F) / RadiusY;
			// Normalised radius: 1 exactly on the boundary, so the ramp crosses it at 1. It is also
			// the membership test, so a cell outside the shape pays for one root and stops there -
			// its coverage is 0 whatever the distance to the boundary would have been.
			const Number Radius = RenderLength(Qx, Qy);
			uint8_t Shape = 0;
			if (Radius.Value <= Number(1).Value)
			{
				// The distance to the boundary is the shortfall in the normalised radius divided
				// by the gradient of that radius: d = (1 - r) / |grad r|, and |grad r| is
				// sqrt((qx / rx)^2 + (qy / ry)^2) / r, so d = (1 - r) * r / that length. It is
				// exact along both axes (rx - |x| and ry - |y|) and the first-order distance in
				// between, which is what makes `edge` the width it says on a shape that is not a
				// circle. Scaling the shortfall by the smaller radius, as this did, is exact only
				// when rx == ry: rx 8 / ry 2 measured a four-cell ramp on the long axis where one
				// cell was asked for, the soft edge the edge paragraph exists to prevent.
				const Number Gradient = RenderLength(Qx / RadiusX, Qy / RadiusY);
				// A vanishing gradient is the exact centre, where the direction the ramp is
				// measured in is not defined: the nearest boundary there is the smaller radius,
				// which is also the limit of the expression above along the short axis.
				const Number Distance = Gradient.Value > 0
					? ((Number(1) - Radius) * Radius) / Gradient
					: MinRadius;
				Shape = Edge.Value <= 0 ? RenderCoverageIncluded
										: RenderInsideCoverage(Distance * L.Scale, Edge);
			}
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


// --- the polygon cache -------------------------------------------------------------------------
//
// A Poly carries its points as words in the instruction, so the plain walk reads them out of the
// buffer again for every cell and every edge. The cache reads them once per instruction: the
// vertices, the edge vectors, squared lengths and lengths. It is only taken for a polygon the
// cheap bounds below can prove things about - 3..16 points, every coordinate in a guarded range
// (so the 64-bit geometry and the 16.16 cross products cannot overflow), every edge at least
// 0.25 cell long - and everything else keeps the plain walk, bit for bit.
#define RenderPolyMaxCached 16
#define RenderPolyCoordGuard (1 << 20) // raw Q16.16: 16 cells

struct RenderPolyCache
{
	uint16_t Points = 0;
	bool Fast = false;      // built and inside the guarded range
	bool Convex = false;    // strictly convex, turns all of one sign
	int8_t Orientation = 0; // +1 counter-clockwise, -1 clockwise, 0 not convex
	int32_t MaxAbsCoord = 0;
	int32_t MinLengthSq = 0;
	Number MaxLength = 0;
	uint32_t CrossThr[RenderPolyMaxCached]; // |cross| that proves the line is >= Threshold away
	Number Ax[RenderPolyMaxCached];
	Number Ay[RenderPolyMaxCached];
	Number Ex[RenderPolyMaxCached];
	Number Ey[RenderPolyMaxCached];
	Number LengthSq[RenderPolyMaxCached];
	Number Length[RenderPolyMaxCached];
};

static inline bool RenderPolyBuild(const uint8_t *Buffer, uint16_t FirstWord, uint16_t Points,
								   RenderPolyCache &K)
{
	if (Points < 3 || Points > RenderPolyMaxCached)
		return false;
	K.Points = Points;
	int32_t MaxAbs = 0;
	for (uint16_t I = 0; I < Points; ++I)
	{
		Number X, Y;
		RenderPolyPoint(Buffer, FirstWord, I, X, Y);
		if (X.Value < -RenderPolyCoordGuard || X.Value > RenderPolyCoordGuard ||
			Y.Value < -RenderPolyCoordGuard || Y.Value > RenderPolyCoordGuard)
			return false;
		K.Ax[I] = X;
		K.Ay[I] = Y;
		const int32_t Ax = X.Value < 0 ? -X.Value : X.Value;
		const int32_t Ay = Y.Value < 0 ? -Y.Value : Y.Value;
		if (Ax > MaxAbs)
			MaxAbs = Ax;
		if (Ay > MaxAbs)
			MaxAbs = Ay;
	}
	K.MaxAbsCoord = MaxAbs;
	int32_t MinLengthSq = 0;
	Number MaxLength = 0;
	for (uint16_t I = 0; I < Points; ++I)
	{
		const uint16_t J = (uint16_t)((I + 1) % Points);
		const Number Ex = K.Ax[J] - K.Ax[I];
		const Number Ey = K.Ay[J] - K.Ay[I];
		const Number LengthSq = Ex * Ex + Ey * Ey;
		// The distance bound's error budget is only worth carrying on edges of at least a quarter
		// cell; shorter edges keep the plain walk.
		if (LengthSq.Value < 4096)
			return false;
		K.Ex[I] = Ex;
		K.Ey[I] = Ey;
		K.LengthSq[I] = LengthSq;
		// |Ex| + |Ey| is an exact upper bound on the edge's length, so the far test stays
		// conservative without a per-edge square root in the build. (The bound is at most
		// sqrt(2)x the true length; a shorter prove-far path would cost roots every shape.)
		const int32_t AbsEx = Ex.Value < 0 ? -Ex.Value : Ex.Value;
		const int32_t AbsEy = Ey.Value < 0 ? -Ey.Value : Ey.Value;
		K.Length[I] = Number::FromRaw(AbsEx + AbsEy);
		if (I == 0 || LengthSq.Value < MinLengthSq)
			MinLengthSq = LengthSq.Value;
		if (I == 0 || K.Length[I].Value > MaxLength.Value)
			MaxLength = K.Length[I];
	}
	K.MinLengthSq = MinLengthSq;
	K.MaxLength = MaxLength;
	// Convexity by exact 64-bit geometry on the raw vertices: the guarded range keeps the products
	// inside 64 bits, so this decides the polygon's true geometry, not a truncated one. Matching
	// turn signs alone is not enough - a star polygon turns the same way at every vertex - so
	// every vertex must also lie strictly on the interior side of every edge. That makes the
	// polygon the intersection of its edges' half-planes, which is what the sign test relies on.
	int64_t First = 0;
	bool Convex = true;
	for (uint16_t I = 0; I < Points && Convex; ++I)
	{
		const uint16_t J = (uint16_t)((I + 1) % Points);
		const uint16_t L = (uint16_t)((I + 2) % Points);
		const int64_t Vx0 = K.Ax[I].Value, Vy0 = K.Ay[I].Value;
		const int64_t Vx1 = K.Ax[J].Value, Vy1 = K.Ay[J].Value;
		const int64_t Vx2 = K.Ax[L].Value, Vy2 = K.Ay[L].Value;
		const int64_t Turn = (Vx1 - Vx0) * (Vy2 - Vy1) - (Vy1 - Vy0) * (Vx2 - Vx1);
		if (Turn == 0)
			Convex = false;
		else if (First == 0)
			First = Turn;
		else if ((Turn > 0) != (First > 0))
			Convex = false;
	}
	for (uint16_t I = 0; I < Points && Convex; ++I)
	{
		const uint16_t J = (uint16_t)((I + 1) % Points);
		const int64_t Ax = K.Ax[I].Value, Ay = K.Ay[I].Value;
		const int64_t Ex = K.Ax[J].Value - Ax, Ey = K.Ay[J].Value - Ay;
		for (uint16_t V = 0; V < Points; ++V)
		{
			if (V == I || V == J)
				continue;
			const int64_t Px = K.Ax[V].Value, Py = K.Ay[V].Value;
			const int64_t Side = Ex * (Py - Ay) - Ey * (Px - Ax);
			if (Side == 0 || ((Side > 0) != (First > 0)))
			{
				Convex = false;
				break;
			}
		}
	}
	K.Convex = Convex;
	K.Orientation = Convex ? (int8_t)(First > 0 ? 1 : -1) : 0;
	K.Fast = true;
	return true;
}

// The winding rule on the cached vertices: the plain walk's arithmetic, in the same order, so the
// answer is the same bit for bit.
static inline bool RenderPolyWindingCached(const RenderPolyCache &K, Number Px, Number Py)
{
	int32_t Winding = 0;
	const uint16_t Points = K.Points;
	for (uint16_t I = 0; I < Points; ++I)
	{
		const Number Ay = K.Ay[I];
		const uint16_t J = (uint16_t)((I + 1) % Points);
		const Number By = K.Ay[J];
		if (Ay.Value <= Py.Value)
		{
			if (By.Value > Py.Value)
			{
				const Number Cross = K.Ex[I] * (Py - Ay) - (Px - K.Ax[I]) * K.Ey[I];
				if (Cross.Value > 0)
					++Winding;
			}
		}
		else
		{
			if (By.Value <= Py.Value)
			{
				const Number Cross = K.Ex[I] * (Py - Ay) - (Px - K.Ax[I]) * K.Ey[I];
				if (Cross.Value < 0)
					--Winding;
			}
		}
	}
	return Winding != 0;
}

// Membership for a cached polygon. A strictly convex polygon is the intersection of its edges'
// left half-planes, so the sign of every edge cross settles it - provided no cross sits so close
// to zero that the 16.16 truncation could have moved its sign. That margin is 8 raw units; inside
// it the exact winding walk answers instead, so the result is always the plain walk's own.
static inline bool RenderPolyInside(const RenderPolyCache &K, Number Qx, Number Qy,
									int32_t *CrossOut = nullptr)
{
	if (!K.Convex)
		return RenderPolyWindingCached(K, Qx, Qy);
	const int8_t S = K.Orientation;
	bool Unsure = false;
	for (uint16_t I = 0; I < K.Points; ++I)
	{
		const Number Cross = K.Ex[I] * (Qy - K.Ay[I]) - (Qx - K.Ax[I]) * K.Ey[I];
		if (CrossOut != nullptr)
			CrossOut[I] = Cross.Value;
		if (Cross.Value > 8)
		{
			if (S < 0)
				return false;
		}
		else if (Cross.Value < -8)
		{
			if (S > 0)
				return false;
		}
		else
		{
			Unsure = true;
		}
	}
	if (Unsure)
		return RenderPolyWindingCached(K, Qx, Qy);
	return true;
}

// The squared distance the plain walk's segment step ends in, without its root: the same T, clamp,
// projection and squares in the same 16.16 arithmetic, so RenderSqrt of the smallest of these is
// the plain walk's Nearest (the root is monotonic).
static inline Number RenderPolySegmentX(const RenderPolyCache &K, uint16_t I, Number Qx, Number Qy)
{
	const Number Ax = K.Ax[I];
	const Number Ay = K.Ay[I];
	const Number Ex = K.Ex[I];
	const Number Ey = K.Ey[I];
	Number T = ((Qx - Ax) * Ex + (Qy - Ay) * Ey) / K.LengthSq[I];
	if (T.Value < 0)
		T = Number(0);
	if (T.Value > Number(1).Value)
		T = Number(1);
	const Number Dx = Qx - (Ax + T * Ex);
	const Number Dy = Qy - (Ay + T * Ey);
	return Dx * Dx + Dy * Dy;
}

// Cheap proof that an edge's exact distance is at least `Threshold`: the true segment distance in
// 64-bit integer arithmetic, with conservative truncations and a caller-supplied error budget
// (which covers the 16.16 arithmetic's own drift from the true distance). False means "compute it
// exactly", never "it is close": a false negative costs a division, a false positive would change
// the picture, so every bound is rounded the safe way.
static inline bool RenderPolyEdgeFar(const RenderPolyCache &K, uint16_t I, Number Qx, Number Qy,
									 int64_t Threshold, bool HaveCross = false,
									 int32_t KnownCross = 0)
{
	// Cheapest proof first, and the only one most edge/cell pairs need: the distance to the
	// edge's infinite line is never larger than the distance to the segment, so if the line is
	// far, so is the edge. The precomputed CrossThr is the |cross| that puts (|cross| - 2), the
	// truncation-safe lower bound, at least Threshold * (Length + 8) / 2^16 - the same relation
	// RenderPolyEdgeFar always used, but with the per-edge factor folded out of the cell loop.
	const uint32_t LineThr = K.CrossThr[I];
	if (LineThr != 0xFFFFFFFFu)
	{
		const int32_t C = HaveCross ? KnownCross
									: (K.Ex[I] * (Qy - K.Ay[I]) - (Qx - K.Ax[I]) * K.Ey[I]).Value;
		const uint32_t Cabs = C >= 0 ? (uint32_t)C : (uint32_t)(-(int64_t)C);
		if (Cabs >= LineThr)
			return true;
	}
	// The line is not provably far: decide which end of the edge is nearest, and prove the
	// nearest end is far. An interior foot is left to the exact distance (false = compute it).
	const int64_t Ux = (int64_t)Qx.Value - (int64_t)K.Ax[I].Value;
	const int64_t Uy = (int64_t)Qy.Value - (int64_t)K.Ay[I].Value;
	const int64_t Ex = (int64_t)K.Ex[I].Value;
	const int64_t Ey = (int64_t)K.Ey[I].Value;
	const int64_t Dot = Ux * Ex + Uy * Ey;
	if (Dot > 0)
	{
		const int64_t LenSq = Ex * Ex + Ey * Ey;
		if (Dot < LenSq)
			return false;
		const uint16_t J = (uint16_t)((I + 1) % K.Points);
		const int64_t Vx = (int64_t)Qx.Value - (int64_t)K.Ax[J].Value;
		const int64_t Vy = (int64_t)Qy.Value - (int64_t)K.Ay[J].Value;
		const int64_t Ax = Vx < 0 ? -Vx : Vx;
		const int64_t Ay = Vy < 0 ? -Vy : Vy;
		if (Ax >= Threshold || Ay >= Threshold)
			return true;
		return Vx * Vx + Vy * Vy >= Threshold * Threshold;
	}
	const int64_t Ax = Ux < 0 ? -Ux : Ux;
	const int64_t Ay = Uy < 0 ? -Uy : Uy;
	if (Ax >= Threshold || Ay >= Threshold)
		return true;
	return Ux * Ux + Uy * Uy >= Threshold * Threshold;
}

// The plain walk: every cell in the window, the buffer read per point, the exact distance per edge.
static inline void RenderMaskPolyPlain(RenderCanvas &C, const RenderLocalMap &L, RenderMaskOp Op,
									   Number Edge, const uint8_t *Buffer, uint16_t FirstWord,
									   uint16_t Points, const RenderWindow &W)
{
	for (uint16_t Y = W.Y0; Y < W.Y1; ++Y)
	{
		const Number Py = RenderPixelCentre(Y);
		for (uint16_t X = W.X0; X < W.X1; ++X)
		{
			const Number Px = RenderPixelCentre(X);
			const Number Qx = L.A * Px + L.B * Py + L.C;
			const Number Qy = L.D * Px + L.E * Py + L.F;
			// Membership first, because it is the cheap half: the winding walk is integer
			// cross-products, while the distance the ramp needs costs a division and a root per
			// edge - and an outside cell has coverage 0 without either of them.
			const bool Inside = RenderPolyWinding(Buffer, FirstWord, Points, Qx, Qy);
			uint8_t Shape = 0;
			if (Inside)
			{
				if (Edge.Value <= 0)
				{
					Shape = RenderCoverageIncluded;
				}
				else
				{
					Number Nearest = 0;
					for (uint16_t I = 0; I < Points; ++I)
					{
						const Number D = RenderSegmentDistance(Buffer, FirstWord, Points, I, Qx, Qy);
						if (I == 0 || D < Nearest)
							Nearest = D;
					}
					Shape = RenderInsideCoverage(Nearest * L.Scale, Edge);
				}
			}
			uint8_t &Pixel = C.Coverage[(uint32_t)Y * C.Width + X];
			Pixel = RenderMaskCombine(Pixel, Shape, Op);
		}
	}
}

static inline void RenderMaskPoly(RenderCanvas &C, const RenderLocalMap &L, RenderMaskOp Op,
								  Number Edge, const uint8_t *Buffer, uint16_t FirstWord,
								  uint16_t Points, const RenderWindow &W)
{
	RenderPolyCache K;
	if (!RenderPolyBuild(Buffer, FirstWord, Points, K))
	{
		RenderMaskPolyPlain(C, L, Op, Edge, Buffer, FirstWord, Points, W);
		return;
	}
	const Number Px0 = RenderPixelCentre(W.X0);
	const Number Py0 = RenderPixelCentre(W.Y0);
	Number QxRow = L.A * Px0 + L.B * Py0 + L.C;
	Number QyRow = L.D * Px0 + L.E * Py0 + L.F;
	const int32_t SpanX = (int32_t)W.X1 - (int32_t)W.X0 - 1;
	const int32_t SpanY = (int32_t)W.Y1 - (int32_t)W.Y0 - 1;
	// The local coordinates of the walk's four corner centres: |Q| is linear in the cell, so its
	// largest magnitude over the walked rectangle is at a corner.
	const Number C00x = QxRow, C00y = QyRow;
	const Number C10x = QxRow + L.A * SpanX, C10y = QyRow + L.D * SpanX;
	const Number C01x = QxRow + L.B * SpanY, C01y = QyRow + L.E * SpanY;
	const Number C11x = C10x + L.B * SpanY, C11y = C10y + L.E * SpanY;
	int32_t MaxQ = 0;
	{
		const Number Cs[8] = {C00x, C00y, C10x, C10y, C01x, C01y, C11x, C11y};
		for (int I = 0; I < 8; ++I)
		{
			const int32_t V = Cs[I].Value < 0 ? -Cs[I].Value : Cs[I].Value;
			if (V > MaxQ)
				MaxQ = V;
		}
	}
	if (MaxQ > RenderPolyCoordGuard)
	{
		RenderMaskPolyPlain(C, L, Op, Edge, Buffer, FirstWord, Points, W);
		return;
	}
	// The distance threshold that settles coverage 255 without a root: Nearest*Scale >= Edge
	// (floor) holds from Nearest = ceil(Edge * 2^16 / Scale) on. Two more effects of the 16.16
	// arithmetic have to be paid for before an edge can be called far:
	//  - the projection can sit short of the true nearest point by the division/floor drift, and
	//  - the final squares are floored: X = floor(dx^2 / 2^16) + floor(dy^2 / 2^16) loses up to
	//    2 raw units of a raw Q16.16 squared distance, which is 2 * 2^16 raw^2 - a big deal when
	//    the distance itself is a few thousandths of a cell (the band). So a true distance d only
	//    guarantees a value V with V^2 >= d^2 - 2*2^16, and the threshold is raised by the
	//    square root of that, plus the projection drift.
	int64_t Threshold = 0;
	bool UseBounds = false;
	if (Edge.Value > 0 && L.Scale.Value > 0)
	{
		const int64_t Num = (int64_t)Edge.Value << 16;
		const int64_t Thr = (Num + (int64_t)L.Scale.Value - 1) / (int64_t)L.Scale.Value;
		const int64_t DeltaT = (int64_t)(262144 / (int64_t)K.MinLengthSq) + 1;
		const int64_t DeltaMove =
			((DeltaT * (int64_t)K.MaxLength.Value) / 65536 + 2) * 2 + 4;
		const int64_t SqNeed = Thr * Thr + 131072;
		const int64_t Root = (int64_t)RenderIsqrt64((uint64_t)SqNeed) + 1;
		const int64_t Total = Root + DeltaMove + 2;
		if (Thr > 0 && Thr <= (1 << 26) && Total <= (1 << 28))
		{
			Threshold = Total;
			UseBounds = true;
		}
	}
	for (uint16_t I = 0; I < K.Points; ++I)
		K.CrossThr[I] = 0xFFFFFFFFu;
	if (UseBounds)
	{
		for (uint16_t I = 0; I < K.Points; ++I)
		{
			// (|Cross| - 1) * 2^16 >= Threshold * Length  <=>  |Cross| >= ceil(...) + 1
			const uint64_t Product = (uint64_t)Threshold * (uint64_t)K.Length[I].Value;
			const uint64_t Qthr = (Product + 65535u) / 65536u;
			if (Qthr < 0x7FFFFFFFull)
				K.CrossThr[I] = (uint32_t)Qthr + 1u;
		}
	}
	const bool IdentityZero = Op == RenderMaskOp::Add || Op == RenderMaskOp::Cut ||
							  Op == RenderMaskOp::Xor;
	const bool EdgeNoRamp = Edge.Value <= 0;
	const bool ScaleZero = L.Scale.Value <= 0;
	const bool SkipSaturated = Op == RenderMaskOp::Add;
	const bool SkipEmpty = Op == RenderMaskOp::Cut || Op == RenderMaskOp::Intersect;
	for (uint16_t Y = W.Y0; Y < W.Y1; ++Y)
	{
		Number Qx = QxRow;
		Number Qy = QyRow;
		uint8_t *const Row = C.Coverage + (uint32_t)Y * C.Width;
		for (uint16_t X = W.X0; X < W.X1; ++X)
		{
			uint8_t &Pixel = Row[X];
			if ((SkipSaturated && Pixel == RenderCoverageIncluded) || (SkipEmpty && Pixel == 0))
			{
				Qx += L.A;
				Qy += L.D;
				continue;
			}
			uint8_t Shape = 0;
			int32_t CellCross[RenderPolyMaxCached];
			const bool PolyIn = RenderPolyInside(K, Qx, Qy, K.Convex ? CellCross : nullptr);
			const bool HaveCross = K.Convex && PolyIn;
			if (PolyIn)
			{
				if (EdgeNoRamp)
				{
					Shape = RenderCoverageIncluded;
				}
				else if (ScaleZero)
				{
					Shape = 0; // Distance = Nearest * 0 = 0, which has no coverage
				}
				else if (UseBounds)
				{
					Number BestX = 0;
					bool Any = false;
					for (uint16_t I = 0; I < K.Points; ++I)
					{
						if (RenderPolyEdgeFar(K, I, Qx, Qy, Threshold, HaveCross,
											   HaveCross ? CellCross[I] : 0))
							continue;
						const Number X2 = RenderPolySegmentX(K, I, Qx, Qy);
						if (!Any || X2 < BestX)
						{
							BestX = X2;
							Any = true;
						}
					}
					if (!Any)
					{
						Shape = RenderCoverageIncluded; // every edge is at least Thr away
					}
					else
					{
						const Number Nearest = RenderSqrt(BestX);
						Shape = RenderInsideCoverage(Nearest * L.Scale, Edge);
					}
				}
				else
				{
					Number BestX = 0;
					for (uint16_t I = 0; I < K.Points; ++I)
					{
						const Number X2 = RenderPolySegmentX(K, I, Qx, Qy);
						if (I == 0 || X2 < BestX)
							BestX = X2;
					}
					const Number Nearest = RenderSqrt(BestX);
					Shape = RenderInsideCoverage(Nearest * L.Scale, Edge);
				}
			}
			if (Shape != 0)
				Pixel = RenderMaskCombine(Pixel, Shape, Op);
			else if (!IdentityZero)
				Pixel = 0;
			Qx += L.A;
			Qy += L.D;
		}
		QxRow += L.B;
		QyRow += L.E;
	}
}

// The unsigned distance from a point to a straight edge, in the shape's own units: the
// perpendicular when the foot of it lies on the edge, the distance to the nearer end when it does
// not. The foot is tested without dividing - the projection's dot product against the squared
// length is a sign test - and the perpendicular is a cross product over the edge's length, which is
// why a horizontal edge's distance is exactly the vertical gap.
static inline Number RenderEdgeDistance(Number Ax, Number Ay, Number Bx, Number By, Number Px,
										Number Py)
{
	const Number Ex = Bx - Ax;
	const Number Ey = By - Ay;
	const Number LengthSq = Ex * Ex + Ey * Ey;
	if (LengthSq.Value == 0)
		return RenderLength(Px - Ax, Py - Ay);
	const Number Along = (Px - Ax) * Ex + (Py - Ay) * Ey;
	if (Along.Value < 0)
		return RenderLength(Px - Ax, Py - Ay);
	if (Along.Value > LengthSq.Value)
		return RenderLength(Px - Bx, Py - By);
	Number Cross = Ex * (Py - Ay) - Ey * (Px - Ax);
	if (Cross.Value < 0)
		Cross = -Cross;
	const Number Length = RenderSqrt(LengthSq);
	return Length.Value > 0 ? Cross / Length : RenderLength(Px - Ax, Py - Ay);
}

// --- the curve chain ---------------------------------------------------------------------------
//
// A Curve is an open quadratic chain: `(x, y, kind)` per point in the shape's own units, with
// `kind = 1` marking the point as the control point of the segment that follows it - so the chain
// runs point, [control], point, [control], point ... and stops at the last point rather than
// closing. Nothing is stored: the chain is read out of the instruction's operands as it is walked,
// the same way a Poly's points are, so a curve costs no memory on the render path.
//
// A quadratic segment is flattened into RenderCurveSteps chords and the distance is measured to
// those chords - the doc's "measured to the nearest edge segment" - at a step finer than the panel's
// cell pitch for every panel this tree has (16 cells across, 64 in the harness). The inside is the
// left of the direction of travel, decided by the same cross product the winding pass calls "to the
// left of the edge", so a chain and the same chain reversed are the two halves of the panel.
#define RenderCurveSteps 8

struct RenderCurveWalk
{
	const uint8_t *Buffer = nullptr;
	uint16_t FirstWord = 0; // the first point's x word
	uint16_t Points = 0;
	uint16_t Start = 0;     // the point the current segment starts at
	uint8_t Step = 0;       // the chord within the current segment
	bool Quadratic = false; // the current segment carries a control point
	bool Done = true;
	Number Ax, Ay;          // the segment's start
	Number Cx, Cy;          // its control point (equal to the end when it has none)
	Number Bx, By;          // its end
};

// One point of the chain: its two coordinates and its kind.
static inline void RenderCurvePoint(const uint8_t *Buffer, uint16_t FirstWord, uint16_t Index,
									Number &X, Number &Y, uint32_t &Kind)
{
	const uint16_t At = (uint16_t)(FirstWord + 12 * Index);
	X = Number::FromRaw((int32_t)RenderWord(Buffer, At));
	Y = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(At + 4)));
	Kind = RenderWord(Buffer, (uint16_t)(At + 8)) & 0xFF;
}

// The segment that starts at point Start: its end is the next point, unless that point is marked as
// a control point, in which case it shapes the segment and the end is the point after it.
static inline void RenderCurveLoad(RenderCurveWalk &W)
{
	Number NextX, NextY;
	uint32_t Kind = 0;
	RenderCurvePoint(W.Buffer, W.FirstWord, W.Start, W.Ax, W.Ay, Kind);
	RenderCurvePoint(W.Buffer, W.FirstWord, (uint16_t)(W.Start + 1), NextX, NextY, Kind);
	W.Bx = NextX;
	W.By = NextY;
	W.Cx = NextX;
	W.Cy = NextY;
	W.Quadratic = false;
	if (Kind == 1 && (uint32_t)W.Start + 2 < W.Points)
	{
		uint32_t EndKind = 0;
		RenderCurvePoint(W.Buffer, W.FirstWord, (uint16_t)(W.Start + 2), W.Bx, W.By, EndKind);
		W.Quadratic = true;
	}
	W.Step = 0;
}

static inline void RenderCurveBegin(RenderCurveWalk &W, const uint8_t *Buffer, uint16_t FirstWord,
									uint16_t Points)
{
	W.Buffer = Buffer;
	W.FirstWord = FirstWord;
	W.Points = Points;
	W.Start = 0;
	W.Done = Points < 2;
	if (!W.Done)
		RenderCurveLoad(W);
}

// The point at parameter T along the current segment: a straight interpolation when the segment has
// no control point, and de Casteljau's two interpolations when it has one.
static inline void RenderCurveAt(const RenderCurveWalk &W, Number T, Number &X, Number &Y)
{
	if (!W.Quadratic)
	{
		X = W.Ax + (W.Bx - W.Ax) * T;
		Y = W.Ay + (W.By - W.Ay) * T;
		return;
	}
	const Number Px = W.Ax + (W.Cx - W.Ax) * T;
	const Number Py = W.Ay + (W.Cy - W.Ay) * T;
	const Number Qx = W.Cx + (W.Bx - W.Cx) * T;
	const Number Qy = W.Cy + (W.By - W.Cy) * T;
	X = Px + (Qx - Px) * T;
	Y = Py + (Qy - Py) * T;
}

// The next chord of the chain in the shape's own units; false when the chain has run out.
static inline bool RenderCurveNext(RenderCurveWalk &W, Number &FromX, Number &FromY, Number &ToX,
								   Number &ToY)
{
	if (W.Done)
		return false;
	const Number T0 = Number::FromRaw((int32_t)(((uint32_t)W.Step << 16) / RenderCurveSteps));
	const Number T1 = Number::FromRaw((int32_t)((((uint32_t)W.Step + 1) << 16) / RenderCurveSteps));
	RenderCurveAt(W, T0, FromX, FromY);
	RenderCurveAt(W, T1, ToX, ToY);
	if (++W.Step >= RenderCurveSteps)
	{
		// The segment is flattened: the next one starts where this one ended.
		W.Start = (uint16_t)(W.Start + (W.Quadratic ? 2 : 1));
		if ((uint32_t)W.Start + 1 >= W.Points)
			W.Done = true;
		else
			RenderCurveLoad(W);
	}
	return true;
}

static inline void RenderMaskCurve(RenderCanvas &C, const RenderLocalMap &L, RenderMaskOp Op,
								   Number Edge, const uint8_t *Buffer, uint16_t FirstWord,
								   uint16_t Points, const RenderWindow &W)
{
	for (uint16_t Y = W.Y0; Y < W.Y1; ++Y)
	{
		const Number Py = RenderPixelCentre(Y);
		for (uint16_t X = W.X0; X < W.X1; ++X)
		{
			const Number Px = RenderPixelCentre(X);
			const Number Qx = L.A * Px + L.B * Py + L.C;
			const Number Qy = L.D * Px + L.E * Py + L.F;
			RenderCurveWalk Walk;
			RenderCurveBegin(Walk, Buffer, FirstWord, Points);
			Number FromX, FromY, ToX, ToY;
			Number Nearest = 0;
			int32_t Side = 0;
			bool Any = false;
			while (RenderCurveNext(Walk, FromX, FromY, ToX, ToY))
			{
				const Number Distance = RenderEdgeDistance(FromX, FromY, ToX, ToY, Qx, Qy);
				if (!Any || Distance < Nearest)
				{
					// The side comes from the nearest chord, and it is the winding pass's own
					// cross product: (B - A) x (P - A) > 0 is "to the left of the edge".
					const Number Ex = ToX - FromX;
					const Number Ey = ToY - FromY;
					const Number Cross = Ex * (Qy - FromY) - Ey * (Qx - FromX);
					Side = Cross.Value > 0 ? 1 : (Cross.Value < 0 ? -1 : 0);
					Nearest = Distance;
					Any = true;
				}
			}
			// The chain's side and its distance come out of the same walk, so the membership is
			// free here; the coverage is not, and only an inside cell has any of it.
			const bool Inside = Side > 0;
			uint8_t Shape = 0;
			if (Inside)
				Shape = Edge.Value <= 0 ? RenderCoverageIncluded
										: RenderInsideCoverage(Nearest * L.Scale, Edge);
			uint8_t &Pixel = C.Coverage[(uint32_t)Y * C.Width + X];
			Pixel = RenderMaskCombine(Pixel, Shape, Op);
		}
	}
}

// --- the rest of the masking category ----------------------------------------------------------

// The boundary distance a band is measured against: how far a point lies from a segment, in the
// square metric - the larger of its distance off the segment's line and its distance beyond either
// end. The doc asks Outline for "square ends, and a filled square at each vertex", and this is
// exactly that: the round metric would leave a disc at a join, the square metric leaves a square.
static inline Number RenderSegmentSquareDistance(Number Ax, Number Ay, Number Bx, Number By,
												 Number Px, Number Py)
{
	const Number Ex = Bx - Ax;
	const Number Ey = By - Ay;
	const Number LengthSq = Ex * Ex + Ey * Ey;
	if (LengthSq.Value == 0)
		return RenderLength(Px - Ax, Py - Ay);
	const Number Length = RenderSqrt(LengthSq);
	// Off the line: |E x (P - A)| / |E|.
	Number Cross = Ex * (Py - Ay) - Ey * (Px - Ax);
	if (Cross.Value < 0)
		Cross = -Cross;
	const Number Perpendicular = Cross / Length;
	// Along the line, so the two ends can be squared rather than rounded.
	const Number Along = ((Px - Ax) * Ex + (Py - Ay) * Ey) / Length;
	Number Overhang = 0;
	if (Along.Value < 0)
		Overhang = -Along;
	else if (Along > Length)
		Overhang = Along - Length;
	return Perpendicular > Overhang ? Perpendicular : Overhang;
}

// Outline: the last shape's boundary, widened symmetrically to `Width` - so the band is Width / 2
// either side of it, and a Curve-then-Outline is "a curved line of a stated width" as the doc puts
// it. Coverage is a hard step: Outline carries a width and no edge, so the band has no ramp and a
// pixel centre is in it or out of it. Square ends and square joins come from the square metric.
//
// The shape is read from `Buffer` at the offset the canvas recorded - its opcode and operands, not
// a copy of its geometry - and rasterised under the transform current at the Outline, the same way
// every other mask is. `Width` is in panel cells, so with a scaled transform the band is the stated
// panel width and not the stated shape-space width: the half is converted into the shape's own
// units once, not per pixel. No last shape, or a width of zero, is an empty band - which combines
// as any empty shape does, so `Replace` leaves nothing and `Add` leaves the mask alone.
static inline void RenderMaskOutline(RenderCanvas &C, const RenderLocalMap &L, RenderMaskOp Op,
									 Number Width, const uint8_t *Buffer, uint8_t ShapeOpcode,
									 uint16_t ShapeOffset)
{
	const uint16_t ShapeOperand = (uint16_t)(ShapeOffset + 4);
	const Number Half = Width / 2;
	const Number LocalHalf = L.Scale.Value > 0 ? Half / L.Scale : Half;
	const bool BandExists = ShapeOpcode != 0 && Width.Value > 0;
	Number HalfX = 0, HalfY = 0, RadiusX = 0, RadiusY = 0, MinRadius = 0;
	uint16_t Points = 0;
	bool Chain = false;
	if (BandExists && ShapeOpcode == (uint8_t)RenderOpcode::Rect)
	{
		HalfX = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(ShapeOperand + 8))) / 2;
		HalfY = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(ShapeOperand + 12))) / 2;
	}
	else if (BandExists && ShapeOpcode == (uint8_t)RenderOpcode::Ellipse)
	{
		RadiusX = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(ShapeOperand + 8)));
		RadiusY = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(ShapeOperand + 12)));
		if (RadiusX.Value <= 0 || RadiusY.Value <= 0)
			return;
		MinRadius = RadiusX < RadiusY ? RadiusX : RadiusY;
	}
	else if (BandExists && ShapeOpcode == (uint8_t)RenderOpcode::Poly)
	{
		const uint16_t Words = Buffer[(uint16_t)(ShapeOffset + 1)];
		Points = (uint16_t)((Words - 2) / 2);
	}
	else if (BandExists && ShapeOpcode == (uint8_t)RenderOpcode::Curve)
	{
		// A Curve's chain, not a Poly's closed loop: the band follows the same points, but the
		// last one is not joined to the first.
		Points = RenderCurvePoints(Buffer[(uint16_t)(ShapeOffset + 1)]);
		Chain = Points >= 2;
	}

	for (uint16_t Y = 0; Y < C.Height; ++Y)
	{
		const Number Py = RenderPixelCentre(Y);
		for (uint16_t X = 0; X < C.Width; ++X)
		{
			const Number Px = RenderPixelCentre(X);
			const Number Qx = L.A * Px + L.B * Py + L.C;
			const Number Qy = L.D * Px + L.E * Py + L.F;
			bool Covered = false;
			if (BandExists && ShapeOpcode == (uint8_t)RenderOpcode::Rect)
			{
				// The four sides as band rectangles squared off at both ends. This is the segment
				// metric above for an axis-aligned rectangle, without the divisions: a side covers
				// where the point is within LocalHalf of it and no more than that past a corner.
				const Number AbsX = abs(Qx);
				const Number AbsY = abs(Qy);
				const bool NearLeftRight =
					abs(AbsX - HalfX).Value <= LocalHalf.Value &&
					AbsY.Value <= (HalfY + LocalHalf).Value;
				const bool NearTopBottom =
					abs(AbsY - HalfY).Value <= LocalHalf.Value &&
					AbsX.Value <= (HalfX + LocalHalf).Value;
				Covered = NearLeftRight || NearTopBottom;
			}
			else if (BandExists && ShapeOpcode == (uint8_t)RenderOpcode::Ellipse)
			{
				// The same normalised radius the ellipse itself is filled by: 1 is the boundary.
				const Number Radius = RenderLength(Qx / RadiusX, Qy / RadiusY);
				Covered = abs((Number(1) - Radius) * MinRadius).Value <= LocalHalf.Value;
			}
			else if (BandExists && Chain)
			{
				// The chain's own chords, open: the doc's "Curve then Outline is a curved line of
				// a stated width".
				RenderCurveWalk Walk;
				RenderCurveBegin(Walk, Buffer, (uint16_t)(ShapeOperand + 8), Points);
				Number FromX, FromY, ToX, ToY, Nearest = 0;
				bool Any = false;
				while (RenderCurveNext(Walk, FromX, FromY, ToX, ToY))
				{
					const Number D = RenderSegmentSquareDistance(FromX, FromY, ToX, ToY, Qx, Qy);
					if (!Any || D < Nearest)
					{
						Nearest = D;
						Any = true;
					}
				}
				Covered = Any && Nearest.Value <= LocalHalf.Value;
			}
			else if (BandExists && Points != 0)
			{
				Number Ax, Ay, Bx, By, Nearest = 0;
				RenderPolyPoint(Buffer, (uint16_t)(ShapeOperand + 8), (uint16_t)(Points - 1), Ax, Ay);
				for (uint16_t I = 0; I < Points; ++I)
				{
					RenderPolyPoint(Buffer, (uint16_t)(ShapeOperand + 8), I, Bx, By);
					const Number D = RenderSegmentSquareDistance(Ax, Ay, Bx, By, Qx, Qy);
					if (I == 0 || D < Nearest)
						Nearest = D;
					Ax = Bx;
					Ay = By;
				}
				Covered = Nearest.Value <= LocalHalf.Value;
			}
			const uint8_t Shape = Covered ? 255 : 0;
			uint8_t &Pixel = C.Coverage[(uint32_t)Y * C.Width + X];
			Pixel = RenderMaskCombine(Pixel, Shape, Op);
		}
	}
}

// Points: coverage is 255 exactly on a named cell and 0 everywhere else, so `Replace` leaves
// nothing but the named cells. A cell word carries the row in its high byte and the column in its
// low, in panel cells - a glyph has no geometry for a transform to move, so the transform is not
// consulted. The count is the instruction's operand-word count less the mode word, never an
// operand, so a cell word that happens to look like a count cannot shorten or lengthen the list. A
// cell outside the panel covers nothing (the same clipping every shape gets).
static inline void RenderMaskPoints(RenderCanvas &C, RenderMaskOp Op, const uint8_t *Buffer,
									uint16_t FirstWord, uint16_t Cells)
{
	for (uint16_t Y = 0; Y < C.Height; ++Y)
	{
		for (uint16_t X = 0; X < C.Width; ++X)
		{
			bool Named = false;
			for (uint16_t I = 0; I < Cells && !Named; ++I)
			{
				const uint32_t Word = RenderWord(Buffer, (uint16_t)(FirstWord + 4 * I));
				const uint16_t Row = (uint16_t)((Word >> 8) & 0xFF);
				const uint16_t Column = (uint16_t)(Word & 0xFF);
				Named = Row == Y && Column == X;
			}
			const uint8_t Shape = Named ? 255 : 0;
			uint8_t &Pixel = C.Coverage[(uint32_t)Y * C.Width + X];
			Pixel = RenderMaskCombine(Pixel, Shape, Op);
		}
	}
}

// --- noise ----------------------------------------------------------------------------------
//
// The hash is a 32-bit integer mix - multiply, shift-xor, multiply, shift-xor - so it is the same
// field on every target and needs no table. It takes the panel cell and the seed, and is reduced
// modulo 255: a field value is then 0..254, which is what makes threshold 0 cover the whole panel
// and threshold 255 cover none of it, in every kind.
static inline uint32_t RenderNoiseHash(uint32_t X, uint32_t Y, uint32_t Seed)
{
	uint32_t H = (X * 0x9E3779B1u) ^ ((Y + 0x85EBCA77u) * 0x165667B1u) ^ (Seed * 0xC2B2AE3Du);
	H ^= H >> 15;
	H *= 0x2C1B3C6Du;
	H ^= H >> 12;
	H *= 0x297A2D39u;
	H ^= H >> 15;
	return H % 255u;
}

// One octave of value noise: a hashed lattice of `Pitch` cells, bilinearly interpolated. The
// lattice point (i, j) is the cell (i * Pitch, j * Pitch), so the weights are exact fractions and
// the result stays an integer in 0..254. The pitch is a power of two (4 cells for the first
// octave, 2 for Fbm's second), which keeps "cell modulo pitch" exactly representable.
static inline uint32_t RenderNoiseValue(uint32_t X, uint32_t Y, uint32_t Seed, uint32_t Pitch)
{
	const uint32_t I = X / Pitch;
	const uint32_t J = Y / Pitch;
	const uint32_t Fx = ((X % Pitch) * 256u) / Pitch;
	const uint32_t Fy = ((Y % Pitch) * 256u) / Pitch;
	const uint32_t V00 = RenderNoiseHash(I, J, Seed);
	const uint32_t V10 = RenderNoiseHash(I + 1, J, Seed);
	const uint32_t V01 = RenderNoiseHash(I, J + 1, Seed);
	const uint32_t V11 = RenderNoiseHash(I + 1, J + 1, Seed);
	const uint32_t Near = (V00 * (256u - Fx) + V10 * Fx) >> 8;
	const uint32_t Far = (V01 * (256u - Fx) + V11 * Fx) >> 8;
	return (Near * (256u - Fy) + Far * Fy) >> 8;
}

// The field a kind names: White 0 is the hash itself, Value 1 the interpolated lattice, Fbm 2 two
// octaves of it (the second at half the pitch and half the weight, on a lattice of its own so the
// scales are not correlated). A kind outside the three is taken as White, the same way a mask
// operation outside the six is taken as Replace: no refusal is named for an operand's value, and
// the picture has to stay defined.
#define RenderNoiseKindWhite 0
#define RenderNoiseKindValue 1
#define RenderNoiseKindFbm 2
#define RenderNoiseOctave2 0x9E3779B9u

static inline uint32_t RenderNoiseField(uint32_t X, uint32_t Y, uint8_t Kind, uint32_t Seed)
{
	if (Kind == RenderNoiseKindValue)
		return RenderNoiseValue(X, Y, Seed, 4);
	if (Kind == RenderNoiseKindFbm)
	{
		const uint32_t Coarse = RenderNoiseValue(X, Y, Seed, 4);
		const uint32_t Fine = RenderNoiseValue(X, Y, Seed ^ RenderNoiseOctave2, 2);
		return (2u * Coarse + Fine) / 3u;
	}
	return RenderNoiseHash(X, Y, Seed);
}

// Noise: the field against the threshold, binary because it has no edge to ramp. `Threshold` is
// Q16.16 and the field is a whole number on the same 0..255 scale, so a fractional threshold is
// honoured. The field is indexed by the panel cell - "a hash of (x, y, seed) per cell" - so a
// transform moves the shapes a picture is masked by, not the grain over them.
static inline void RenderMaskNoise(RenderCanvas &C, RenderMaskOp Op, uint8_t Kind, uint32_t Seed,
								   int32_t Threshold)
{
	for (uint16_t Y = 0; Y < C.Height; ++Y)
	{
		for (uint16_t X = 0; X < C.Width; ++X)
		{
			const uint32_t Field = RenderNoiseField(X, Y, Kind, Seed);
			const uint8_t Shape = ((int32_t)(Field << 16) >= Threshold) ? 255 : 0;
			uint8_t &Pixel = C.Coverage[(uint32_t)Y * C.Width + X];
			Pixel = RenderMaskCombine(Pixel, Shape, Op);
		}
	}
}

// --- the curved splitters --------------------------------------------------------------------
//
// HalfPlane, Parabola and DualParabola are the straight split and its two curved forms: the inside
// is the side the curve opens toward, the concave one, so k = 0 - the parabola flattened to the x
// axis - is the half plane. HalfPlane carries its own opcode because the common case should not pay
// for a curvature operand, but the two are written out separately here and the native test compares
// their coverage pixel for pixel, which is the doc's claim that they "can never disagree about a
// limit" made measurable.
//
// A parabola has no closed-form distance to its boundary, and the doc says how it is measured
// instead: "measured against the curve sampled at the panel's cell pitch". The sampling below is
// one sample per panel cell along the transform's x, which in the shape's own units is a pitch of
// 1 / L.Scale - L.Scale being what turns a local distance into panel cells - on a grid anchored at
// the transform's origin, and the boundary is the polyline through those samples: the distance is
// the nearest point of that polyline, exactly as a Poly's is the nearest of its edges. Both
// parabola opcodes sample the same way on the same grid, so a pair cannot disagree with the single
// curve about where a boundary is. k = 0 is the one case with a closed form - the curve is the x
// axis itself - and it takes it, which is what keeps it equal to HalfPlane to the bit; that is not
// an approximation being special-cased, it is the limit the doc names.

// One panel cell's worth of sample index, as a Q16.16 coordinate. The shift is done on the raw
// value so a negative index is spelled out rather than shifted as a negative number.
static inline Number RenderWhole(int32_t Value)
{
	return Number::FromRaw((int32_t)((uint32_t)Value << 16));
}

// floor(A / B) and ceil(A / B) for B > 0, on values that are already scaled alike: the sample grid
// is indexed by whole cells, so the ends of the panel's own x range are rounded outward, never
// toward zero.
static inline int32_t RenderFloorDiv(int32_t A, int32_t B)
{
	const int32_t Quotient = A / B;
	return (A % B != 0 && A < 0) ? Quotient - 1 : Quotient;
}

static inline int32_t RenderCeilDiv(int32_t A, int32_t B)
{
	const int32_t Quotient = A / B;
	return (A % B != 0 && A > 0) ? Quotient + 1 : Quotient;
}

// A ceiling on the sampled walk, not a limit of the format: a panel-sized transform samples about
// as many chords as the panel is wide, and this only keeps a transform that squashes one axis from
// turning one instruction into a long walk.
#define RenderParabolaMaxSamples 96

// The sample grid: the panel's own local x range, one cell further out at each end so that no pixel
// centre lies past the polyline's ends - its nearest point would then be an endpoint, and the
// boundary would be the wrong curve.
static inline void RenderParabolaGrid(const RenderCanvas &C, const RenderLocalMap &L, Number Pitch,
									  int32_t &First, int32_t &Last)
{
	const Number Width = Number::FromRaw((int32_t)((uint32_t)C.Width << 16));
	const Number Height = Number::FromRaw((int32_t)((uint32_t)C.Height << 16));
	Number Min = L.C;
	Number Max = Min;
	Number X = L.A * Width + L.C;
	if (X < Min)
		Min = X;
	else if (X > Max)
		Max = X;
	X = L.B * Height + L.C;
	if (X < Min)
		Min = X;
	else if (X > Max)
		Max = X;
	X = L.A * Width + L.B * Height + L.C;
	if (X < Min)
		Min = X;
	else if (X > Max)
		Max = X;
	First = RenderFloorDiv(Min.Value, Pitch.Value) - 1;
	Last = RenderCeilDiv(Max.Value, Pitch.Value) + 1;
	if (Last - First > RenderParabolaMaxSamples)
		Last = First + RenderParabolaMaxSamples;
}

// The nearest point of the parabola y = k * (x - Offset)^2 sampled at the panel's cell pitch: the
// nearest chord of the polyline through the samples at x = i * Pitch, First..Last. `Offset` is
// where the curve's apex sits along local x, which is what the dual's two placements differ in;
// the grid they are sampled on is the same for both.
static inline Number RenderParabolaNearest(Number K, Number Offset, Number Pitch, int32_t First,
										   int32_t Last, Number Qx, Number Qy)
{
	Number Ax = RenderWhole(First) * Pitch;
	Number Ay = K * (Ax - Offset) * (Ax - Offset);
	Number Best = 0;
	for (int32_t I = First + 1; I <= Last; ++I)
	{
		const Number Bx = RenderWhole(I) * Pitch;
		const Number By = K * (Bx - Offset) * (Bx - Offset);
		const Number Distance = RenderEdgeDistance(Ax, Ay, Bx, By, Qx, Qy);
		if (I == First + 1 || Distance < Best)
			Best = Distance;
		Ax = Bx;
		Ay = By;
	}
	return Best;
}

// HalfPlane: everything on the transform's +y side of its x axis. The signed distance is the local
// y itself, positive inward, so `edge` ramps coverage across the axis and nothing else softens it.
static inline void RenderMaskHalfPlane(RenderCanvas &C, const RenderLocalMap &L, RenderMaskOp Op,
									   Number Edge)
{
	for (uint16_t Y = 0; Y < C.Height; ++Y)
	{
		const Number Py = RenderPixelCentre(Y);
		for (uint16_t X = 0; X < C.Width; ++X)
		{
			const Number Px = RenderPixelCentre(X);
			const Number Qy = L.D * Px + L.E * Py + L.F;
			const bool Inside = Qy.Value >= 0;
			// The local y IS the signed distance, so membership and the ramp are the same number:
			// an outside cell is negative and stops at 0, the band ramps, and only a cell `edge`
			// or more inside answers 255.
			const uint8_t Shape = Inside
				? (Edge.Value <= 0 ? RenderCoverageIncluded : RenderInsideCoverage(Qy * L.Scale, Edge))
				: 0;
			uint8_t &Pixel = C.Coverage[(uint32_t)Y * C.Width + X];
			Pixel = RenderMaskCombine(Pixel, Shape, Op);
		}
	}
}

// Parabola: y = k * x^2, apex at the transform's origin and axis along its +y, inside the side it
// opens toward. A positive k opens toward +y and a negative one toward -y, so the side is the sign
// of the gap between the point and the curve, and the distance to the boundary is the sampled one
// described above. At k = 0 the gap is the local y itself and the distance is the half plane's own,
// which is what makes the two agree to the bit.
static inline void RenderMaskParabola(RenderCanvas &C, const RenderLocalMap &L, RenderMaskOp Op,
									  Number Edge, Number K)
{
	const bool Flat = K.Value == 0;
	const bool OpensPositive = K.Value >= 0;
	// A transform whose scale rounds to zero has no pitch to sample at; it covers nothing, the same
	// way a singular one does. k = 0 needs no pitch, so it never takes this path.
	if (!Flat && L.Scale.Value <= 0)
		return;
	const Number Pitch = Flat ? Number(0) : Number(1) / L.Scale;
	int32_t First = 0, Last = 0;
	if (!Flat)
		RenderParabolaGrid(C, L, Pitch, First, Last);
	for (uint16_t Y = 0; Y < C.Height; ++Y)
	{
		const Number Py = RenderPixelCentre(Y);
		for (uint16_t X = 0; X < C.Width; ++X)
		{
			const Number Px = RenderPixelCentre(X);
			const Number Qx = L.A * Px + L.B * Py + L.C;
			const Number Qy = L.D * Px + L.E * Py + L.F;
			const Number Gap = Qy - K * Qx * Qx;
			const bool Inside = OpensPositive ? Gap.Value >= 0 : Gap.Value <= 0;
			// The gap's sign is the membership; the sampled distance is only the ramp's, so a
			// cell outside the curve (or one inside it with no edge to ramp) never walks the
			// sampled polyline at all.
			uint8_t Shape = 0;
			if (Inside)
			{
				if (Edge.Value <= 0)
				{
					Shape = RenderCoverageIncluded;
				}
				else
				{
					const Number Distance = Flat
						? abs(Qy)
						: RenderParabolaNearest(K, Number(0), Pitch, First, Last, Qx, Qy);
					Shape = RenderInsideCoverage(Distance * L.Scale, Edge);
				}
			}
			uint8_t &Pixel = C.Coverage[(uint32_t)Y * C.Width + X];
			Pixel = RenderMaskCombine(Pixel, Shape, Op);
		}
	}
}

// DualParabola: that parabola at +separation/2 and its mirror at -separation/2 along the transform's
// x, and the inside is the lens between them - the region that is inside neither cup, so the
// distance to its boundary is the nearer of the two (a point leaves the lens by crossing either
// curve). `Invert` therefore keeps both cups: the two parabolas' own insides are exactly the
// complement of the lens.
//
// separation = 0 is the degenerate case, and it is spelled out rather than approached: the lens
// between a curve and itself is the curve's own other side, which is not the single parabola's
// inside, so a zero separation IS the single parabola - the same function over the same canvas, and
// so the same pixels by construction.
static inline void RenderMaskDualParabola(RenderCanvas &C, const RenderLocalMap &L, RenderMaskOp Op,
										  Number Edge, Number K, Number Separation)
{
	if (Separation.Value == 0)
	{
		RenderMaskParabola(C, L, Op, Edge, K);
		return;
	}
	const bool OpensPositive = K.Value >= 0;
	if (L.Scale.Value <= 0)
		return;
	const Number Pitch = Number(1) / L.Scale;
	int32_t First = 0, Last = 0;
	RenderParabolaGrid(C, L, Pitch, First, Last);
	const Number Half = Separation / 2;
	for (uint16_t Y = 0; Y < C.Height; ++Y)
	{
		const Number Py = RenderPixelCentre(Y);
		for (uint16_t X = 0; X < C.Width; ++X)
		{
			const Number Px = RenderPixelCentre(X);
			const Number Qx = L.A * Px + L.B * Py + L.C;
			const Number Qy = L.D * Px + L.E * Py + L.F;
			const Number RightGap = Qy - K * (Qx - Half) * (Qx - Half); // apex at +separation/2
			const Number LeftGap = Qy - K * (Qx + Half) * (Qx + Half);  // apex at -separation/2
			const bool InRight = OpensPositive ? RightGap.Value >= 0 : RightGap.Value <= 0;
			const bool InLeft = OpensPositive ? LeftGap.Value >= 0 : LeftGap.Value <= 0;
			// The lens is the region inside neither cup, so two sign tests settle membership; the
			// sampled distances are the ramp's alone and are taken only for a cell in the lens.
			const bool Inside = !InRight && !InLeft;
			uint8_t Shape = 0;
			if (Inside)
			{
				if (Edge.Value <= 0)
				{
					Shape = RenderCoverageIncluded;
				}
				else
				{
					const Number RightDistance =
						RenderParabolaNearest(K, Half, Pitch, First, Last, Qx, Qy);
					const Number LeftDistance =
						RenderParabolaNearest(K, -Half, Pitch, First, Last, Qx, Qy);
					// min(-right, -left): the near boundary's distance, positive in the lens.
					const Number RightSigned = -RightDistance;
					const Number LeftSigned = -LeftDistance;
					const Number Distance =
						-((RightSigned > LeftSigned) ? RightSigned : LeftSigned);
					Shape = RenderInsideCoverage(Distance * L.Scale, Edge);
				}
			}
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
	const uint32_t ColourAlpha = (Colour >> 24) & 0xFF;
	// The blend is the definition and a fully opaque colour under a full mask is its exact
	// value, as is coverage 0: a = colour_alpha * cov / 255, so cov 0 gives a = 0 (dst unchanged)
	// and colour_alpha = cov = 255 gives a = 255, 255 - a = 0 and every channel src. Those two
	// cases are the bulk of every mask and save the four blends each cell would pay.
	if (ColourAlpha == 255)
	{
		for (uint32_t I = 0; I < Pixels; ++I)
		{
			const uint8_t Cov = C.Coverage[I];
			if (Cov == 0)
				continue;
			uint8_t *Pixel = &C.Rgba[I * 4];
			if (Cov == 255)
			{
				Pixel[0] = (uint8_t)(Colour & 0xFF);
				Pixel[1] = (uint8_t)((Colour >> 8) & 0xFF);
				Pixel[2] = (uint8_t)((Colour >> 16) & 0xFF);
				Pixel[3] = 255;
				continue;
			}
			const uint32_t Alpha = ((uint32_t)ColourAlpha * Cov + 127) / 255;
			const uint32_t Inverse = 255 - Alpha;
			Pixel[0] = (uint8_t)(((Colour & 0xFF) * Alpha + Pixel[0] * Inverse + 127) / 255);
			Pixel[1] = (uint8_t)((((Colour >> 8) & 0xFF) * Alpha + Pixel[1] * Inverse + 127) / 255);
			Pixel[2] = (uint8_t)((((Colour >> 16) & 0xFF) * Alpha + Pixel[2] * Inverse + 127) / 255);
			Pixel[3] = (uint8_t)(Alpha + (Pixel[3] * Inverse + 127) / 255);
		}
		return;
	}
	for (uint32_t I = 0; I < Pixels; ++I)
		if (C.Coverage[I] != 0)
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

// The extent a shape states for itself, read out of the instruction that carries it: a rectangle's
// half width and half height, an ellipse's two radii, a polygon's or a chain's own points. These
// are the shapes whose reach is a bounded box in their own space; the rest - a half plane, a
// parabola and its dual, an outline band, a points glyph, a noise field - reach the whole panel or
// an extent only the mask knows, so their extent stays unbounded and they are walked whole.
static inline void RenderShapeExtent(uint8_t Opcode, const uint8_t *Buffer, uint16_t Operand,
									 uint16_t Words, RenderExtent &E)
{
	if (Opcode == (uint8_t)RenderOpcode::Rect)
	{
		const Number HalfX = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 8)) / 2);
		const Number HalfY = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 12)) / 2);
		RenderExtentAdd(E, -HalfX, -HalfY);
		RenderExtentAdd(E, -HalfX, HalfY);
		RenderExtentAdd(E, HalfX, -HalfY);
		RenderExtentAdd(E, HalfX, HalfY);
	}
	else if (Opcode == (uint8_t)RenderOpcode::Ellipse)
	{
		const Number RadiusX = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 8)));
		const Number RadiusY = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 12)));
		RenderExtentAdd(E, -RadiusX, -RadiusY);
		RenderExtentAdd(E, -RadiusX, RadiusY);
		RenderExtentAdd(E, RadiusX, -RadiusY);
		RenderExtentAdd(E, RadiusX, RadiusY);
	}
	else if (Opcode == (uint8_t)RenderOpcode::Poly)
	{
		const uint16_t Points = (uint16_t)((Words - 2) / 2);
		for (uint16_t I = 0; I < Points; ++I)
		{
			Number X, Y;
			RenderPolyPoint(Buffer, (uint16_t)(Operand + 8), I, X, Y);
			RenderExtentAdd(E, X, Y);
		}
	}
	// A Curve states no extent, and that is not an omission: its points bound the boundary, not
	// the region - an open chain's inside is the whole side of it, which reaches the panel's
	// edge however short the chain is - so its walk is the panel.
}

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
			const Number Edge = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 4)));
			const uint16_t Words = Buffer[Offset + 1];
			RenderExtent Extent;
			RenderShapeExtent(Opcode, Buffer, Operand, Words, Extent);
			RenderLocalMapPrepare(C.Transform, Local);
			if (!Local.Valid)
			{
				break;
			}
			// This is now "the last shape" an Outline reads: the instruction, not its numbers.
			C.LastShapeOpcode = Opcode;
			C.LastShapeOffset = Offset;
			if (Opcode == (uint8_t)RenderOpcode::Rect)
			{
				const Number Width = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 8)));
				const Number Height = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 12)));
				RenderWindow Window;
				RenderWindowOf(C, C.Transform, Edge, Extent, Window);
				RenderMaskClearAway(C, Mode, Window);
				RenderMaskRect(C, Local, Mode, Edge, Width, Height, Window);
			}
			else if (Opcode == (uint8_t)RenderOpcode::Ellipse)
			{
				const Number RadiusX = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 8)));
				const Number RadiusY = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 12)));
				// A radius of nothing is an ellipse that covers nothing AND touches nothing - not
				// even under Replace, whose empty shape would otherwise clear the mask - so it is
				// skipped before the walk would have been windowed.
				if (RadiusX.Value > 0 && RadiusY.Value > 0)
				{
					RenderWindow Window;
					RenderWindowOf(C, C.Transform, Edge, Extent, Window);
					RenderMaskClearAway(C, Mode, Window);
					RenderMaskEllipse(C, Local, Mode, Edge, RadiusX, RadiusY, Window);
				}
			}
			else
			{
				const uint16_t Points = (uint16_t)((Words - 2) / 2);
				RenderWindow Window;
				RenderWindowOf(C, C.Transform, Edge, Extent, Window);
				RenderMaskClearAway(C, Mode, Window);
				RenderMaskPoly(C, Local, Mode, Edge, Buffer, (uint16_t)(Operand + 8), Points, Window);
			}
			break;
		}
		case (uint8_t)RenderOpcode::Outline:
		{
			// Reads the last shape's boundary - so it inherits that shape's own mode and nothing
			// else - and applies its own mode to the band.
			const RenderMaskOp Mode = RenderMaskOpOf(RenderWord(Buffer, Operand));
			if (Mode == RenderMaskOp::Invert)
			{
				RenderMaskInvert(C);
				break;
			}
			RenderLocalMapPrepare(C.Transform, Local);
			if (!Local.Valid)
			{
				break;
			}
			const Number Width = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 4)));
			RenderMaskOutline(C, Local, Mode, Width, Buffer, C.LastShapeOpcode,
							  C.LastShapeOffset);
			break;
		}
		case (uint8_t)RenderOpcode::Points:
		{
			const RenderMaskOp Mode = RenderMaskOpOf(RenderWord(Buffer, Operand));
			if (Mode == RenderMaskOp::Invert)
			{
				RenderMaskInvert(C);
				break;
			}
			const uint16_t Words = Buffer[Offset + 1];
			RenderMaskPoints(C, Mode, Buffer, (uint16_t)(Operand + 4), (uint16_t)(Words - 1));
			break;
		}
		case (uint8_t)RenderOpcode::Noise:
		{
			const RenderMaskOp Mode = RenderMaskOpOf(RenderWord(Buffer, Operand));
			if (Mode == RenderMaskOp::Invert)
			{
				RenderMaskInvert(C);
				break;
			}
			// kind and seed are identities, not quantities: the word's own bits are what they name.
			// The threshold is a quantity, so it is Q16.16 like every other operand that is one.
			const uint8_t Kind = (uint8_t)(RenderWord(Buffer, (uint16_t)(Operand + 4)) & 0xFF);
			const uint32_t Seed = RenderWord(Buffer, (uint16_t)(Operand + 8));
			const int32_t Threshold = (int32_t)RenderWord(Buffer, (uint16_t)(Operand + 12));
			RenderMaskNoise(C, Mode, Kind, Seed, Threshold);
			break;
		}
		case (uint8_t)RenderOpcode::HalfPlane:
		{
			const RenderMaskOp Mode = RenderMaskOpOf(RenderWord(Buffer, Operand));
			if (Mode == RenderMaskOp::Invert)
			{
				RenderMaskInvert(C);
				break;
			}
			RenderLocalMapPrepare(C.Transform, Local);
			if (!Local.Valid)
			{
				break;
			}
			const Number Edge = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 4)));
			RenderMaskHalfPlane(C, Local, Mode, Edge);
			break;
		}
		case (uint8_t)RenderOpcode::Parabola:
		{
			const RenderMaskOp Mode = RenderMaskOpOf(RenderWord(Buffer, Operand));
			if (Mode == RenderMaskOp::Invert)
			{
				RenderMaskInvert(C);
				break;
			}
			RenderLocalMapPrepare(C.Transform, Local);
			if (!Local.Valid)
			{
				break;
			}
			const Number Edge = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 4)));
			const Number K = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 8)));
			RenderMaskParabola(C, Local, Mode, Edge, K);
			break;
		}
		case (uint8_t)RenderOpcode::DualParabola:
		{
			const RenderMaskOp Mode = RenderMaskOpOf(RenderWord(Buffer, Operand));
			if (Mode == RenderMaskOp::Invert)
			{
				RenderMaskInvert(C);
				break;
			}
			RenderLocalMapPrepare(C.Transform, Local);
			if (!Local.Valid)
			{
				break;
			}
			const Number Edge = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 4)));
			const Number K = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 8)));
			const Number Separation =
				Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 12)));
			RenderMaskDualParabola(C, Local, Mode, Edge, K, Separation);
			break;
		}
		case (uint8_t)RenderOpcode::Curve:
		{
			const RenderMaskOp Mode = RenderMaskOpOf(RenderWord(Buffer, Operand));
			if (Mode == RenderMaskOp::Invert)
			{
				RenderMaskInvert(C);
				break;
			}
			RenderLocalMapPrepare(C.Transform, Local);
			if (!Local.Valid)
			{
				break;
			}
			// The doc's Outline list names Curve beside Rect, Ellipse and Poly, so the chain is
			// "the last shape" while it is here.
			C.LastShapeOpcode = Opcode;
			C.LastShapeOffset = Offset;
			const Number Edge = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 4)));
			const uint16_t Points = RenderCurvePoints(Buffer[Offset + 1]);
			RenderExtent Extent;
			RenderShapeExtent(Opcode, Buffer, Operand, Buffer[Offset + 1], Extent);
			RenderWindow Window;
			RenderWindowOf(C, C.Transform, Edge, Extent, Window);
			RenderMaskClearAway(C, Mode, Window);
			RenderMaskCurve(C, Local, Mode, Edge, Buffer, (uint16_t)(Operand + 8), Points, Window);
			break;
		}
		case (uint8_t)RenderOpcode::Nop:
			// The reserved slot: it executes and changes nothing, and it is in the table like any
			// other instruction, so an editor can turn it into a drawing op by writing its opcode
			// and operands.
			break;
		case (uint8_t)RenderOpcode::Fill:
			RenderPaintFill(C, RenderWord(Buffer, Operand));
			break;
		case (uint8_t)RenderOpcode::BlendLinear:
		case (uint8_t)RenderOpcode::BlendRadial:
		{
			RenderLocalMapPrepare(C.Transform, Local);
			if (!Local.Valid)
			{
				break;
			}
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
