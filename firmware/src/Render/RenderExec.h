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
// A shape covers nothing outside its own extent, and reaches no further than `edge` past it - the
// ramp runs inward from the boundary, so a cell more than `edge` outside the box the shape spans is
// outside the shape by more than the ramp can travel. Bounding the walk to that box is what stops
// a 1.4-cell mark from paying for every cell of a 16x16 panel, and it is not an approximation: the
// cells it leaves out are written exactly as the empty shape is (0 under Replace and Intersect,
// "leave the mask alone" under Add, Cut and Xor), and every cell it walks is evaluated by the same
// arithmetic it always was.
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
// them, widened by `edge` plus one cell (the ramp's width, and the pixel centre's half cell), and
// then clipped to the panel. A cell centre lies in the box exactly when its cell index does, up to
// the outward rounding, so the window is a superset of the cells the shape can touch.
static inline void RenderWindowOf(const RenderCanvas &C, const RenderAffine &M, Number Edge,
								  const RenderExtent &E, RenderWindow &W)
{
	if (!E.Bounded)
	{
		RenderWindowAll(C, W);
		return;
	}
	const Number Wide = Number::FromRaw((Edge.Value > 0 ? Edge.Value : 0) + (1 << 16));
	const Number Lx[4] = {E.MinX, E.MaxX, E.MinX, E.MaxX};
	const Number Ly[4] = {E.MinY, E.MinY, E.MaxY, E.MaxY};
	Number LoX = 0, HiX = 0, LoY = 0, HiY = 0;
	for (uint8_t I = 0; I < 4; ++I)
	{
		const Number Px = M.M00 * Lx[I] + M.M01 * Ly[I] + M.M02;
		const Number Py = M.M10 * Lx[I] + M.M11 * Ly[I] + M.M12;
		if (I == 0 || Px < LoX)
			LoX = Px;
		if (I == 0 || Px > HiX)
			HiX = Px;
		if (I == 0 || Py < LoY)
			LoY = Py;
		if (I == 0 || Py > HiY)
			HiY = Py;
	}
	const int32_t X0 = RenderCellFloor(LoX - Wide) - 1;
	const int32_t Y0 = RenderCellFloor(LoY - Wide) - 1;
	const int32_t X1 = RenderCellCeil(HiX + Wide) + 1;
	const int32_t Y1 = RenderCellCeil(HiY + Wide) + 1;
	W.X0 = (uint16_t)(X0 < 0 ? 0 : X0);
	W.Y0 = (uint16_t)(Y0 < 0 ? 0 : Y0);
	W.X1 = (uint16_t)(X1 > (int32_t)C.Width ? C.Width : X1);
	W.Y1 = (uint16_t)(Y1 > (int32_t)C.Height ? C.Height : Y1);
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
	const Number HalfX = Width / 2;
	const Number HalfY = Height / 2;
	for (uint16_t Y = W.Y0; Y < W.Y1; ++Y)
	{
		const Number Py = RenderPixelCentre(Y);
		for (uint16_t X = W.X0; X < W.X1; ++X)
		{
			const Number Px = RenderPixelCentre(X);
			const Number Qx = L.A * Px + L.B * Py + L.C;
			const Number Qy = L.D * Px + L.E * Py + L.F;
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
			uint8_t &Pixel = C.Coverage[(uint32_t)Y * C.Width + X];
			Pixel = RenderMaskCombine(Pixel, Shape, Op);
		}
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

static inline void RenderMaskPoly(RenderCanvas &C, const RenderLocalMap &L, RenderMaskOp Op,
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
		const Number HalfX = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 8))) / 2;
		const Number HalfY = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 12))) / 2;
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
			RenderLocalMapPrepare(C.Transform, Local);
			if (!Local.Valid)
				break;
			// This is now "the last shape" an Outline reads: the instruction, not its numbers.
			C.LastShapeOpcode = Opcode;
			C.LastShapeOffset = Offset;
			const Number Edge = Number::FromRaw((int32_t)RenderWord(Buffer, (uint16_t)(Operand + 4)));
			const uint16_t Words = Buffer[Offset + 1];
			RenderExtent Extent;
			RenderShapeExtent(Opcode, Buffer, Operand, Words, Extent);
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
				break;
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
				break;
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
				break;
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
				break;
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
				break;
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
