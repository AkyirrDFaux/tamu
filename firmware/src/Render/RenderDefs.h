#pragma once

// The render stack's byte format, its opcode set and its refusals
// (Docs/Services/Render.md, "Instruction Format" and "Initialisation").
//
// A buffer is a flat byte stream in handle order. There is no header beyond the length and no
// terminator instruction: the end of the last instruction is the end of the buffer. Every
// instruction is
//
//	[opcode u8][operand words u8][handle u16][operands ...]
//
// so its length is 4 + 4 * operandWords and the decoder advances by a count it has just read.
//
// The handle table is DERIVED, never stored: it is rebuilt by decoding the buffer, one 4-byte
// (handle u16, offset u16) entry per live instruction, sorted by handle. Nothing here writes a
// table into the buffer or reads one out of it.
//
// This file carries the format only. Decoding is RenderDecode.h, execution RenderExec.h.

#include <cstdint>

// Every limit is a named ceiling, refused by name when exceeded, never clamped (the doc's
// "Limits"). RenderHandleStep and RenderMaxHandles belong to handle allocation (Push/renumber),
// which lives in Render/RenderStore.h; they are stated here so the numbers live in one place.
// RenderMaxBuffers is the buffer count: four buffers of up to RenderMaxBytes each, and a fifth
// Create is refused by name (the doc's "Limits" table).
#define RenderMaxBytes 8192
#define RenderHandleStep 16
#define RenderMaxHandles 65535
#define RenderMaxEdge 4
#define RenderMaxBuffers 4

// The opcode set of Docs/Services/Render.md. Every opcode the doc lists is here: an opcode that
// is not in this table is unknown and the buffer using it is refused by name.
enum class RenderOpcode : uint8_t
{
	Nop = 0x00,           // - (a reserved slot a write may turn into a drawing op)
	Transform = 0x01,     // matrix 2x3 (6 words), composes onto the current transform
	ResetTransform = 0x02, // -
	ResetMask = 0x10,     // -
	Rect = 0x11,          // mode, edge, w, h
	Ellipse = 0x12,       // mode, edge, rx, ry
	Poly = 0x13,          // mode, edge, coordinates (2 words per point, 3 points or more)
	Outline = 0x14,       // mode, width - the last shape's boundary, widened
	Points = 0x15,        // mode, cells (one word per cell, row high byte, column low)
	Noise = 0x16,         // mode, kind, seed, threshold
	HalfPlane = 0x17,     // mode, edge - the straight split
	Parabola = 0x18,      // mode, edge, k - y = k * x^2, apex at the transform origin
	DualParabola = 0x19,  // mode, edge, k, separation - the lens between two mirrored parabolas
	Curve = 0x1A,         // mode, edge, (x, y, kind) per point - an open quadratic chain
	Fill = 0x20,          // rgba8888
	BlendLinear = 0x21,   // colour A, colour B, extent
	BlendRadial = 0x22,   // colour A, colour B, extent
};

// How a masking instruction combines its shape with the coverage already in the mask.
enum class RenderMaskOp : uint8_t
{
	Replace = 0,
	Add = 1,
	Cut = 2,
	Xor = 3,
	Intersect = 4,
	Invert = 5,
};

// Coverage is one byte per pixel and "included everywhere" is the full value.
#define RenderCoverageIncluded 255

// The operand-word count an opcode states, or RenderArityUnknown when the opcode is not one of
// the doc's. Three opcodes are variable: Poly's count carries its point count, Points' its cell
// count and Curve's its point count, so a length that is not a whole number of elements disagrees
// with the opcode like any other.
#define RenderArityUnknown 0xFFFE
#define RenderArityVariable 0xFFFF
static inline uint16_t RenderOperandWords(uint8_t Opcode)
{
	switch (Opcode)
	{
	case (uint8_t)RenderOpcode::Nop:
	case (uint8_t)RenderOpcode::ResetTransform:
	case (uint8_t)RenderOpcode::ResetMask:
		return 0;
	case (uint8_t)RenderOpcode::Transform:
		return 6;
	case (uint8_t)RenderOpcode::Rect:
	case (uint8_t)RenderOpcode::Ellipse:
		return 4;
	case (uint8_t)RenderOpcode::Poly:
	case (uint8_t)RenderOpcode::Points:
	case (uint8_t)RenderOpcode::Curve:
		return RenderArityVariable;
	case (uint8_t)RenderOpcode::Outline:
	case (uint8_t)RenderOpcode::HalfPlane:
		return 2;
	case (uint8_t)RenderOpcode::Parabola:
		return 3;
	case (uint8_t)RenderOpcode::DualParabola:
		return 4;
	case (uint8_t)RenderOpcode::Noise:
		return 4;
	case (uint8_t)RenderOpcode::Fill:
		return 1;
	case (uint8_t)RenderOpcode::BlendLinear:
	case (uint8_t)RenderOpcode::BlendRadial:
		return 3;
	default:
		return RenderArityUnknown;
	}
}

// Whether a Poly's operand-word count is a whole number of points, three or more.
static inline bool RenderPolyWordsValid(uint16_t Words)
{
	// mode + edge first, then (x, y) per point: 2 + 2 * points.
	if (Words < 2 + 2 * 3)
		return false;
	return ((Words - 2) % 2) == 0;
}

// Whether a variable opcode's declared count is a whole number of its elements. Points is one word
// of mode followed by one word per cell and states no minimum: a Points naming no cell covers
// nothing, which is exactly what its count says, so the count is read and never reinterpreted.
// Curve is mode, edge and then (x, y, kind) per point, so its count is 2 + 3 * points; a chain of
// a single point has no segment and covers nothing, and that too is what its count says.
static inline bool RenderVariableWordsValid(uint8_t Opcode, uint16_t Words)
{
	if (Opcode == (uint8_t)RenderOpcode::Poly)
		return RenderPolyWordsValid(Words);
	if (Opcode == (uint8_t)RenderOpcode::Points)
		return Words >= 1;
	if (Opcode == (uint8_t)RenderOpcode::Curve)
		return Words >= 5 && ((Words - 2) % 3) == 0;
	return false;
}

// A Curve's points: how many the operand count carries. A chain's points are `kind = 1` for a
// control point and anything else for a point the chain passes through, and a control point states
// the segment that follows it - so a chain whose last point is a control point is a chain with a
// segment that has no end, which the decoder refuses.
static inline uint16_t RenderCurvePoints(uint16_t Words)
{
	return (uint16_t)((Words - 2) / 3);
}

// Why a buffer was refused. Each is named in the doc's "Initialisation" paragraph; HandleZero is
// the doc's rule that handle 0 is "never a valid instruction", and EdgeTooWide/BufferTooLong are
// the named ceilings of "Limits".
enum class RenderRefusal : uint8_t
{
	None = 0,
	LengthMismatch,  // the declared length disagrees with the bytes present
	BufferTooLong,   // more than RenderMaxBytes
	UnknownOpcode,   // an opcode this phase does not implement
	OperandCount,    // the operand-word count disagrees with the opcode
	Overrun,         // the instruction would run past the declared length
	DuplicateHandle, // two instructions share a handle
	HandleZero,      // an instruction carries handle 0
	EdgeTooWide,     // a mask edge wider than RenderMaxEdge
	TableFull,       // the caller's table storage holds fewer instructions than the buffer
};

// What a refusal carries, so its message can name the offending thing rather than say "bad".
struct RenderRefusalInfo
{
	RenderRefusal Reason = RenderRefusal::None;
	uint32_t Offset = 0;        // byte offset of the instruction (or the buffer, for a length)
	uint32_t Bytes = 0;         // bytes the instruction needs / bytes the length declared
	uint32_t Given = 0;         // bytes actually present
	uint16_t Handle = 0;        // the handle involved, when there is one
	uint8_t Opcode = 0;         // the opcode involved, when there is one
	uint16_t ExpectedWords = 0; // the operand count the opcode states
	uint16_t GotWords = 0;      // the operand count the header declares
	int32_t Edge = 0;           // the edge width refused, in Q16.16
};

// --- a message builder without libc ---------------------------------------------------------
//
// The refusal text is what a client reads and what the harness prints, so it is built by hand:
// snprintf would pull stdio into a header the device may later include, and these strings are
// short and fixed in shape.

struct RenderText
{
	char *Out = nullptr;
	uint32_t Cap = 0;
	uint32_t Len = 0;

	void Put(char C)
	{
		if (Out != nullptr && Len + 1 < Cap)
			Out[Len] = C;
		++Len;
	}
	void PutText(const char *Text)
	{
		while (*Text != '\0')
			Put(*Text++);
	}
	void PutUInt(uint32_t Value)
	{
		char Digits[10];
		uint8_t Count = 0;
		do
		{
			Digits[Count++] = (char)('0' + (Value % 10));
			Value /= 10;
		} while (Value != 0);
		while (Count != 0)
			Put(Digits[--Count]);
	}
	void PutHex(uint32_t Value, uint8_t Digits)
	{
		static const char Hex[] = "0123456789ABCDEF";
		PutText("0x");
		for (int8_t I = (int8_t)Digits - 1; I >= 0; --I)
			Put(Hex[(Value >> (4 * I)) & 0xF]);
	}
	// Q16.16 as a whole number when it is one, otherwise with three decimals (an edge width is
	// stated in cells and 1.5 is a real value to refuse).
	void PutFixed(int32_t Value)
	{
		if (Value < 0)
		{
			Put('-');
			Value = -Value;
		}
		PutUInt((uint32_t)(Value >> 16));
		uint32_t Frac = (uint32_t)(Value & 0xFFFF);
		if (Frac != 0)
		{
			Put('.');
			for (uint8_t I = 0; I < 3; ++I)
			{
				Frac *= 10;
				Put((char)('0' + (Frac >> 16)));
				Frac &= 0xFFFF;
			}
		}
	}
	void Finish()
	{
		if (Out != nullptr && Cap != 0)
			Out[Len < Cap ? Len : Cap - 1] = '\0';
	}
};

// Writes the refusal as one line, named the way the doc names it, with the offending offset,
// handle, opcode or count in it. Returns the number of characters the whole message wanted.
static inline uint32_t RenderRefusalText(const RenderRefusalInfo &Info, char *Out, uint32_t Cap)
{
	RenderText Text;
	Text.Out = Out;
	Text.Cap = Cap;
	Text.PutText("refused: ");
	switch (Info.Reason)
	{
	case RenderRefusal::LengthMismatch:
		Text.PutText("the length disagrees with the bytes present (length ");
		Text.PutUInt(Info.Bytes);
		Text.PutText(", ");
		Text.PutUInt(Info.Given);
		Text.PutText(" bytes given)");
		break;
	case RenderRefusal::BufferTooLong:
		Text.PutText("the buffer exceeds RenderMaxBytes (");
		Text.PutUInt(Info.Given);
		Text.PutText(" > ");
		Text.PutUInt(RenderMaxBytes);
		Text.PutText(" bytes)");
		break;
	case RenderRefusal::UnknownOpcode:
		Text.PutText("an opcode is unknown (");
		Text.PutHex(Info.Opcode, 2);
		Text.PutText(") at offset ");
		Text.PutUInt(Info.Offset);
		break;
	case RenderRefusal::OperandCount:
		Text.PutText("an operand count disagrees with its opcode (");
		Text.PutHex(Info.Opcode, 2);
		if (Info.Opcode == (uint8_t)RenderOpcode::Poly)
		{
			Text.PutText(" wants 2 + 2 * points words, ");
		}
		else if (Info.Opcode == (uint8_t)RenderOpcode::Points)
		{
			Text.PutText(" wants 1 + one word per cell, ");
		}
		else if (Info.Opcode == (uint8_t)RenderOpcode::Curve)
		{
			Text.PutText(" wants 2 + 3 * points words and a last point that is not a control, ");
		}
		else
		{
			Text.PutText(" wants ");
			Text.PutUInt(Info.ExpectedWords);
			Text.PutText(" words, ");
		}
		Text.PutUInt(Info.GotWords);
		Text.PutText(" declared) at offset ");
		Text.PutUInt(Info.Offset);
		break;
	case RenderRefusal::Overrun:
		Text.PutText("an instruction would run past the declared length (offset ");
		Text.PutUInt(Info.Offset);
		Text.PutText(", ");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes past ");
		Text.PutUInt(Info.Given);
		Text.PutText(")");
		break;
	case RenderRefusal::DuplicateHandle:
		Text.PutText("two instructions share a handle (");
		Text.PutUInt(Info.Handle);
		Text.PutText(") at offset ");
		Text.PutUInt(Info.Offset);
		break;
	case RenderRefusal::HandleZero:
		Text.PutText("handle 0 is not an instruction (at offset ");
		Text.PutUInt(Info.Offset);
		Text.PutText(")");
		break;
	case RenderRefusal::EdgeTooWide:
		Text.PutText("a mask edge exceeds RenderMaxEdge (");
		Text.PutFixed(Info.Edge);
		Text.PutText(" > ");
		Text.PutUInt(RenderMaxEdge);
		Text.PutText(") at offset ");
		Text.PutUInt(Info.Offset);
		break;
	case RenderRefusal::TableFull:
		Text.PutText("the handle table holds fewer instructions than the buffer (");
		Text.PutUInt(Info.Given);
		Text.PutText(" entries) at offset ");
		Text.PutUInt(Info.Offset);
		break;
	case RenderRefusal::None:
		Text.PutText("nothing");
		break;
	}
	Text.Finish();
	return Text.Len;
}

// One live instruction's identity and where it starts. Two bytes each keep the table flat: a
// thousand instructions cost 4 KB however scattered their handles are.
struct RenderHandleEntry
{
	uint16_t Handle = 0;
	uint16_t Offset = 0;
};

// The table's storage belongs to the caller (nothing on the render path allocates). Capacity is
// what the caller gave; the decode refuses rather than overruns when a buffer needs more.
struct RenderTable
{
	RenderHandleEntry *Entries = nullptr;
	uint16_t Capacity = 0;
	uint16_t Count = 0;
};

// A 32-bit operand word, little endian as the format states.
static inline uint32_t RenderWord(const uint8_t *Buffer, uint16_t Offset)
{
	return (uint32_t)Buffer[Offset] | ((uint32_t)Buffer[Offset + 1] << 8) |
		   ((uint32_t)Buffer[Offset + 2] << 16) | ((uint32_t)Buffer[Offset + 3] << 24);
}

static inline uint16_t RenderHalf(const uint8_t *Buffer, uint16_t Offset)
{
	return (uint16_t)((uint16_t)Buffer[Offset] | ((uint16_t)Buffer[Offset + 1] << 8));
}
