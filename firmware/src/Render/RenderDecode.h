#pragma once

// Decoding: a buffer becomes a handle table, or a refusal that names what is wrong with it
// (Docs/Services/Render.md, "Initialisation").
//
// The table is derived, not stored: this pass walks the byte stream once and produces
// (handle, offset) per live instruction, sorted by handle, so execution is a forward walk and a
// search is a binary one. Nothing is written back into the buffer - there is no count, no hash
// and no table in it, and a buffer with no table is simply a buffer.
//
// The five refusals the doc names are each produced here and each name the offending thing:
// a length that disagrees with the bytes present, an unknown opcode, an operand count that
// disagrees with its opcode, an instruction that would run past the declared length, and two
// instructions that share a handle. Two further refusals come straight from the doc's prose:
// handle 0 is never a valid instruction, and a limit (RenderMaxBytes, RenderMaxEdge) is refused
// by name rather than clamped.

#include <cstdint>

#include "Render/RenderDefs.h"

// Scans the buffer and fills Table. Returns true when the buffer is a valid stack; on false the
// table's Count is left at zero and Refusal says which rule was broken and where. Buffer bytes
// are never touched.
//
// `Declared` is the length the buffer claims (the u16 a .RD file carries); `Given` is how many
// bytes are actually there. A plain in-memory buffer passes the same number twice.
static inline bool RenderDecode(const uint8_t *Buffer, uint32_t Given, uint32_t Declared,
								RenderTable &Table, RenderRefusalInfo &Refusal)
{
	Refusal = RenderRefusalInfo();
	Table.Count = 0;

	if (Declared != Given)
	{
		Refusal.Reason = RenderRefusal::LengthMismatch;
		Refusal.Bytes = Declared;
		Refusal.Given = Given;
		return false;
	}
	if (Given > RenderMaxBytes)
	{
		Refusal.Reason = RenderRefusal::BufferTooLong;
		Refusal.Given = Given;
		return false;
	}

	uint32_t Offset = 0;
	while (Offset < Given)
	{
		if (Given - Offset < 4)
		{
			// A header is 4 bytes; fewer than that left means the last instruction runs past the
			// end, which is the same refusal as a body that overruns.
			Refusal.Reason = RenderRefusal::Overrun;
			Refusal.Offset = (uint32_t)Offset;
			Refusal.Bytes = 4;
			Refusal.Given = Given;
			return false;
		}

		const uint8_t Opcode = Buffer[Offset];
		const uint16_t Words = Buffer[Offset + 1];
		const uint16_t Handle = RenderHalf(Buffer, (uint16_t)(Offset + 2));

		const uint16_t Stated = RenderOperandWords(Opcode);
		if (Stated == RenderArityUnknown)
		{
			Refusal.Reason = RenderRefusal::UnknownOpcode;
			Refusal.Offset = (uint32_t)Offset;
			Refusal.Opcode = Opcode;
			return false;
		}
		const bool CountValid = (Stated == RenderArityVariable)
									? RenderVariableWordsValid(Opcode, Words)
									: (Words == Stated);
		if (!CountValid)
		{
			Refusal.Reason = RenderRefusal::OperandCount;
			Refusal.Offset = (uint32_t)Offset;
			Refusal.Opcode = Opcode;
			Refusal.ExpectedWords = (Stated == RenderArityVariable) ? 0 : Stated;
			Refusal.GotWords = Words;
			return false;
		}

		const uint32_t Length = 4u + 4u * (uint32_t)Words;
		if (Offset + Length > Given)
		{
			Refusal.Reason = RenderRefusal::Overrun;
			Refusal.Offset = (uint32_t)Offset;
			Refusal.Bytes = Length;
			Refusal.Given = Given;
			return false;
		}

		if (Handle == 0)
		{
			// Handle 0 is the beginning, "never a valid instruction": only the marker a client
			// names to place something in front of everything.
			Refusal.Reason = RenderRefusal::HandleZero;
			Refusal.Offset = (uint32_t)Offset;
			Refusal.Handle = Handle;
			return false;
		}

		// The named limits that a decoder can see: a mask edge wider than RenderMaxEdge. mode is
		// operand word 0 and edge word 1 for Rect, Ellipse, Poly, HalfPlane, Parabola,
		// DualParabola and Curve, so the one check covers every instruction that carries an edge.
		// Outline's second word is a width, not an edge - a band wider than the ceiling is a
		// wider band, not a runaway ramp - so it has none.
		if (Opcode == (uint8_t)RenderOpcode::Rect || Opcode == (uint8_t)RenderOpcode::Ellipse ||
			Opcode == (uint8_t)RenderOpcode::Poly || Opcode == (uint8_t)RenderOpcode::HalfPlane ||
			Opcode == (uint8_t)RenderOpcode::Parabola ||
			Opcode == (uint8_t)RenderOpcode::DualParabola ||
			Opcode == (uint8_t)RenderOpcode::Curve)
		{
			const int32_t Edge = (int32_t)RenderWord(Buffer, (uint16_t)(Offset + 8));
			if (Edge > (RenderMaxEdge << 16))
			{
				Refusal.Reason = RenderRefusal::EdgeTooWide;
				Refusal.Offset = (uint32_t)Offset;
				Refusal.Edge = Edge;
				return false;
			}
		}

		// A Curve's last point may not be a control point: `kind = 1` states "the control point of
		// the segment that follows", and the last point has no segment after it. That is the
		// operand count disagreeing with the opcode's own statement rather than a new refusal -
		// the count is a whole number of points, but the chain they spell has no end.
		if (Opcode == (uint8_t)RenderOpcode::Curve)
		{
			const uint16_t Points = RenderCurvePoints(Words);
			// mode and edge are two words, then (x, y, kind) per point: the last point's kind is
			// at its own word 2.
			const uint16_t KindOffset = (uint16_t)(Offset + 4 + 8 + 12 * (Points - 1) + 8);
			if ((RenderWord(Buffer, KindOffset) & 0xFF) == 1)
			{
				Refusal.Reason = RenderRefusal::OperandCount;
				Refusal.Offset = (uint32_t)Offset;
				Refusal.Opcode = Opcode;
				Refusal.GotWords = Words;
				return false;
			}
		}

		// Insert sorted by handle. The buffer is in handle order by contract, but the table is
		// what execution walks, so it is built sorted whatever order the bytes come in - and a
		// handle met twice is the duplicate refusal, whichever of the two the buffer meant first.
		uint16_t At = Table.Count;
		while (At > 0 && Table.Entries[At - 1].Handle > Handle)
		{
			if (At < Table.Capacity)
				Table.Entries[At] = Table.Entries[At - 1];
			--At;
		}
		if (At > 0 && Table.Entries[At - 1].Handle == Handle)
		{
			Refusal.Reason = RenderRefusal::DuplicateHandle;
			Refusal.Offset = (uint32_t)Offset;
			Refusal.Handle = Handle;
			Table.Count = 0;
			return false;
		}
		if (Table.Count >= Table.Capacity)
		{
			Refusal.Reason = RenderRefusal::TableFull;
			Refusal.Offset = (uint32_t)Offset;
			Refusal.Given = Table.Capacity;
			Table.Count = 0;
			return false;
		}
		Table.Entries[At].Handle = Handle;
		Table.Entries[At].Offset = (uint16_t)Offset;
		Table.Count = (uint16_t)(Table.Count + 1);

		Offset += Length;
	}

	return true;
}
