#pragma once

// The four render buffers, their editing operations and their file
// (Docs/Services/Render.md, "Initialisation", "Editing and Script Access" and "Service").
//
// A buffer is a flat byte stream in handle order, exactly the bytes RenderDecode.h refuses or
// accepts. Nothing here keeps a table: the table is derived, so every operation that needs one
// decodes the buffer it is about to change - which is also what keeps "the buffer cannot disagree
// with itself" true at every step.
//
// The editing rules the doc states, and how they are kept here:
//
//   - **a write is one operation applied as a whole.** Fragments accumulate in Scratch; the live
//     buffer is not touched until the last one arrives, then the assembled result is decoded and
//     copied in only if it is a valid stack. So no reader (and no renderer) ever sees half of a
//     write, and a refused write leaves the buffer byte for byte as it was.
//   - **push inserts behind a named handle**, behind handle 0 to go first, and answers the handle
//     it allocated. Handles are allocated in RenderHandleStep gaps by taking the midpoint between
//     the neighbours, so 0 in front of a first handle of 16 gives 8; a gap with no room in it is
//     what the renumber is for, and it re-walks the buffer in step order.
//   - **pull removes the instruction** and the bytes close up: nothing is tombstoned, so the
//     table cannot grow past the buffer.
//   - **create empties and allocates, delete frees** and the display draws nothing, because the
//     block's index then names no buffer.
//   - **the file is `length u16 | buffer`** with nothing else in it - no table, no count, no hash,
//     because decoding the buffer produces all three. `Save` writes it, `Load` reads it and
//     replaces the stack, and a load the decoder refuses leaves the live buffer alone.
//
// Every refusal is named: an index that does not exist, a create with no buffer free, a range
// past the buffer, a word offset past an instruction's operands, a handle that does not exist, a
// push that would exceed the buffer - and the decoder's own five, which are carried through
// RenderRefusalInfo rather than restated, so a client sees one taxonomy and not two.

#include <cstdint>
#include <cstring>

#include "Core/Functions/Storage.h"
#include "Core/Services/RenderEdit.h"
#include "Render/RenderDecode.h"

// The file's own header: a u16 length in front of the bytes it counts.
#define RenderFileHeaderBytes 2

// A buffer's table is at most RenderMaxBytes / 4 entries (a buffer of nothing but 4-byte Nops).
#define RenderStoreTableCapacity (RenderMaxBytes / 4)

// Why the store refused. The decoder's own refusals are carried in RenderStoreRefusalInfo::Decode
// and reported through it, so the five are stated once in the firmware.
enum class RenderStoreRefusal : uint8_t
{
	None = 0,
	IndexUnknown,       // no buffer is allocated at that index
	NoBufferFree,       // RenderMaxBuffers exist: the fifth Create is refused
	PastBuffer,         // the range runs past the buffer (or past RenderMaxBytes)
	OffsetPastOperands, // a word offset that leaves the instruction it starts in
	GapWrite,           // a write that starts past the end of the buffer
	NotWordAligned,     // an offset or length that is not a whole number of operand words
	HandleUnknown,      // no instruction carries that handle
	PushTooLarge,       // the instruction would take the buffer past RenderMaxBytes
	InstructionTooLong, // the instruction needs more bytes than one packet's payload leaves it
	InstructionShape,   // a pushed instruction that is not a whole number of words
	WriteOpen,          // a write is already open on another buffer
	WriteMismatch,      // a fragment disagrees with the write it belongs to
	WriteOutOfOrder,    // a fragment that is not the next one of its write
	FragmentTooLong,    // a fragment past the write's own length
	ReadTooLong,        // a read longer than one packet's payload
	FileMissing,        // the .RD_XX file is not there
	FileShort,          // the .RD_XX file is shorter than its own header
	FileFailed,         // create/write/read of .RD_XX failed
	HandleExhausted,    // the handle space ran out (a renumber could not make a gap)
	RequestShort,       // the request is shorter than the operation's own header
	RequestLong,        // the request is longer than the packet's payload
	Decode,             // the decoder refused the buffer; Decode says which rule and where
};

// What a refusal carries, so its message can name the offending thing rather than say "bad".
struct RenderStoreRefusalInfo
{
	RenderStoreRefusal Reason = RenderStoreRefusal::None;
	uint8_t Index = 0;        // the buffer addressed
	uint32_t Offset = 0;      // the byte offset involved
	uint32_t Bytes = 0;       // bytes wanted / bytes the range needs
	uint16_t Handle = 0;      // the handle involved, when there is one
	uint16_t Arg = 0;         // the second number: free bytes, the buffer's length, a count...
	RenderRefusalInfo Decode; // the decoder's own refusal, when Reason is Decode
};

// Writes the refusal as one line, named the way the doc names it, with the offending index,
// offset, handle or count in it. Returns the number of characters the whole message wanted.
static inline uint32_t RenderStoreRefusalText(const RenderStoreRefusalInfo &Info, char *Out,
											  uint32_t Cap)
{
	RenderText Text;
	Text.Out = Out;
	Text.Cap = Cap;
	if (Info.Reason == RenderStoreRefusal::Decode)
	{
		// The decoder names its own refusal; the store does not restate any of the five.
		return RenderRefusalText(Info.Decode, Out, Cap);
	}
	Text.PutText("refused: ");
	switch (Info.Reason)
	{
	case RenderStoreRefusal::IndexUnknown:
		Text.PutText("index ");
		Text.PutUInt(Info.Index);
		Text.PutText(" does not exist (no buffer is allocated there)");
		break;
	case RenderStoreRefusal::NoBufferFree:
		Text.PutText("no buffer is free (");
		Text.PutUInt(RenderMaxBuffers);
		Text.PutText(" buffers exist and index ");
		Text.PutUInt(Info.Index);
		Text.PutText(" is not one of them)");
		break;
	case RenderStoreRefusal::PastBuffer:
		Text.PutText("the range runs past the buffer (offset ");
		Text.PutUInt(Info.Offset);
		Text.PutText(" + ");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes, the buffer is ");
		Text.PutUInt(Info.Arg);
		Text.PutText(" bytes)");
		break;
	case RenderStoreRefusal::OffsetPastOperands:
		Text.PutText("a word offset past an instruction's operands (offset ");
		Text.PutUInt(Info.Offset);
		Text.PutText(" + ");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes, instruction ");
		Text.PutUInt(Info.Handle);
		Text.PutText(" has ");
		Text.PutUInt(Info.Arg);
		Text.PutText(" operand words)");
		break;
	case RenderStoreRefusal::GapWrite:
		Text.PutText("a write starts past the end of the buffer (offset ");
		Text.PutUInt(Info.Offset);
		Text.PutText(", the buffer is ");
		Text.PutUInt(Info.Arg);
		Text.PutText(" bytes)");
		break;
	case RenderStoreRefusal::NotWordAligned:
		Text.PutText("an offset or length is not a whole number of words (offset ");
		Text.PutUInt(Info.Offset);
		Text.PutText(", ");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes)");
		break;
	case RenderStoreRefusal::HandleUnknown:
		Text.PutText("handle ");
		Text.PutUInt(Info.Handle);
		Text.PutText(" does not exist in buffer ");
		Text.PutUInt(Info.Index);
		break;
	case RenderStoreRefusal::PushTooLarge:
		Text.PutText("the push would exceed the buffer (");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes to add, ");
		Text.PutUInt(Info.Arg);
		Text.PutText(" free)");
		break;
	case RenderStoreRefusal::InstructionTooLong:
		Text.PutText("the instruction does not fit one packet (");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes, one packet carries ");
		Text.PutUInt(Info.Arg);
		Text.PutText(")");
		break;
	case RenderStoreRefusal::InstructionShape:
		Text.PutText("the instruction is not a whole number of words (");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes)");
		break;
	case RenderStoreRefusal::WriteOpen:
		Text.PutText("a write is already open on buffer ");
		Text.PutUInt(Info.Index);
		Text.PutText(" (this one names ");
		Text.PutUInt(Info.Arg);
		Text.PutText(")");
		break;
	case RenderStoreRefusal::WriteMismatch:
		Text.PutText("the fragment disagrees with the open write (offset ");
		Text.PutUInt(Info.Offset);
		Text.PutText(" + ");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes, buffer ");
		Text.PutUInt(Info.Index);
		Text.PutText(")");
		break;
	case RenderStoreRefusal::WriteOutOfOrder:
		Text.PutText("fragment ");
		Text.PutUInt(Info.Arg >> 8);
		Text.PutText(" arrived out of order (want ");
		Text.PutUInt(Info.Arg & 0xFF);
		Text.PutText(")");
		break;
	case RenderStoreRefusal::FragmentTooLong:
		Text.PutText("the fragment is longer than the write has left (");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes over)");
		break;
	case RenderStoreRefusal::ReadTooLong:
		Text.PutText("the read is longer than one packet (");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes, one packet carries ");
		Text.PutUInt(Info.Arg);
		Text.PutText(")");
		break;
	case RenderStoreRefusal::FileMissing:
		Text.PutText("the file .RD_");
		Text.PutUInt(Info.Index);
		Text.PutText(" is not there");
		break;
	case RenderStoreRefusal::FileShort:
		Text.PutText("the file .RD_");
		Text.PutUInt(Info.Index);
		Text.PutText(" is shorter than its own header (");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes)");
		break;
	case RenderStoreRefusal::FileFailed:
		Text.PutText("the file .RD_");
		Text.PutUInt(Info.Index);
		Text.PutText(" could not be written or read (");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes)");
		break;
	case RenderStoreRefusal::HandleExhausted:
		Text.PutText("the handle space is exhausted (");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" instructions cannot be renumbered)");
		break;
	case RenderStoreRefusal::RequestShort:
		Text.PutText("the request is shorter than the operation's header (");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes, it wants ");
		Text.PutUInt(Info.Arg);
		Text.PutText(")");
		break;
	case RenderStoreRefusal::RequestLong:
		Text.PutText("the request is longer than one packet (");
		Text.PutUInt(Info.Bytes);
		Text.PutText(" bytes, one packet carries ");
		Text.PutUInt(Info.Arg);
		Text.PutText(")");
		break;
	case RenderStoreRefusal::Decode:
		// Unreachable: the decoder's refusal was answered before this switch. Stated so the
		// switch stays exhaustive (-Wswitch) when a refusal is added.
		Text.PutText("the decoder refused the buffer");
		break;
	case RenderStoreRefusal::None:
		Text.PutText("nothing");
		break;
	}
	Text.Finish();
	return Text.Len;
}

// The buffers themselves. One instance per binary (`RenderSvc.Store`, Core/Services/Render.h).
class RenderStore
{
public:
	// The four buffers, each up to RenderMaxBytes: 32 KB at full use, the ceiling the doc's
	// Limits table states. Static storage zero-initialises them, so there is no constructor to run
	// at boot and no default member initialiser to make the class non-trivially constructible.
	uint8_t Bytes[RenderMaxBuffers][RenderMaxBytes];
	uint16_t Lengths[RenderMaxBuffers];
	bool Used[RenderMaxBuffers];

	// The workspace: one staged write (or one file read) and the table a decode produces. Both
	// belong to the store rather than to a caller: the service runs on one task, and nothing on
	// the render path allocates.
	uint8_t Scratch[RenderMaxBytes];
	RenderHandleEntry Entries[RenderStoreTableCapacity];
	RenderTable Table;

	// The write being staged. `LastFragment` is 0xFF before the first fragment, so the expected
	// next index is `LastFragment + 1` as a byte - 0 for the first one.
	bool WriteActive;
	uint8_t WriteIndex;
	uint16_t WriteOffset;
	uint16_t WriteLength;
	uint16_t WriteDone;
	uint8_t WriteLastFragment;

	// Forgets every buffer and any open write. Production never needs it (the store starts empty
	// in .bss); it exists so a host test can drive a clean store per case.
	void Reset()
	{
		memset(Bytes, 0, sizeof(Bytes));
		memset(Lengths, 0, sizeof(Lengths));
		memset(Used, 0, sizeof(Used));
		memset(Scratch, 0, sizeof(Scratch));
		Table.Entries = Entries;
		Table.Capacity = RenderStoreTableCapacity;
		Table.Count = 0;
		WriteActive = false;
		WriteIndex = 0;
		WriteOffset = 0;
		WriteLength = 0;
		WriteDone = 0;
		WriteLastFragment = 0xFF;
	}

	bool Exists(uint8_t Index) const { return Index < RenderMaxBuffers && Used[Index]; }
	uint16_t Length(uint8_t Index) const { return Index < RenderMaxBuffers ? Lengths[Index] : 0; }
	uint8_t *Buffer(uint8_t Index) { return Index < RenderMaxBuffers ? Bytes[Index] : nullptr; }

	// Create: empties the stack and allocates the buffer. A create on an index that already holds
	// a buffer resets it, which is what "empties the stack and allocates" says. A create that
	// names no slot of the four is the "no buffer is free" refusal: four buffers are the ceiling
	// and a fifth cannot exist.
	bool Create(uint8_t Index, RenderStoreRefusalInfo &Refusal)
	{
		Refusal = RenderStoreRefusalInfo();
		if (Index >= RenderMaxBuffers)
		{
			Refusal.Reason = RenderStoreRefusal::NoBufferFree;
			Refusal.Index = Index;
			return false;
		}
		CancelWrite(Index);
		Used[Index] = true;
		Lengths[Index] = 0;
		return true;
	}

	// Delete: frees the buffer. Its bytes are not cleared - `Used` is what says whether a buffer
	// is there, and a Create empties the stack it allocates.
	bool Delete(uint8_t Index, RenderStoreRefusalInfo &Refusal)
	{
		Refusal = RenderStoreRefusalInfo();
		if (!Exists(Index))
			return RefuseIndex(Refusal, Index);
		CancelWrite(Index);
		Used[Index] = false;
		Lengths[Index] = 0;
		return true;
	}

	// Read: a range of the buffer, by byte. `Got` is how many bytes were copied.
	bool Read(uint8_t Index, uint16_t Offset, uint16_t Length, uint8_t *Out, uint16_t *Got,
			  RenderStoreRefusalInfo &Refusal)
	{
		Refusal = RenderStoreRefusalInfo();
		*Got = 0;
		if (!Exists(Index))
			return RefuseIndex(Refusal, Index);
		if ((uint32_t)Offset + Length > Lengths[Index])
		{
			Refusal.Reason = RenderStoreRefusal::PastBuffer;
			Refusal.Index = Index;
			Refusal.Offset = Offset;
			Refusal.Bytes = Length;
			Refusal.Arg = Lengths[Index];
			return false;
		}
		memcpy(Out, Bytes[Index] + Offset, Length);
		*Got = Length;
		return true;
	}

	// Write: one operand word or a range, carried by one or more fragments. The first fragment
	// states the range and starts the staging copy; the last one applies it. A repeated fragment
	// is accepted and applied nothing (a retransmission), which is why the fragment index is in
	// every packet.
	bool Write(uint8_t Index, uint16_t Offset, uint16_t Length, uint8_t Fragment,
			   const uint8_t *Content, uint16_t ContentLen, RenderStoreRefusalInfo &Refusal)
	{
		Refusal = RenderStoreRefusalInfo();
		if (!Exists(Index))
			return RefuseIndex(Refusal, Index);

		if (!WriteActive)
		{
			if (!BeginWrite(Index, Offset, Length, Refusal))
				return false;
		}
		else if (WriteIndex != Index)
		{
			Refusal.Reason = RenderStoreRefusal::WriteOpen;
			Refusal.Index = WriteIndex;
			Refusal.Arg = Index;
			return false;
		}
		else if (WriteOffset != Offset || WriteLength != Length)
		{
			Refusal.Reason = RenderStoreRefusal::WriteMismatch;
			Refusal.Index = Index;
			Refusal.Offset = Offset;
			Refusal.Bytes = Length;
			return false;
		}
		else if (Fragment == WriteLastFragment && WriteDone != 0)
		{
			return true; // a retransmission: the fragment is already in the staging copy
		}
		else if (Fragment != (uint8_t)(WriteLastFragment + 1))
		{
			Refusal.Reason = RenderStoreRefusal::WriteOutOfOrder;
			Refusal.Index = Index;
			Refusal.Arg = (uint16_t)((Fragment << 8) | (uint8_t)(WriteLastFragment + 1));
			return false;
		}

		if (ContentLen > (uint16_t)(WriteLength - WriteDone))
		{
			Refusal.Reason = RenderStoreRefusal::FragmentTooLong;
			Refusal.Index = Index;
			Refusal.Bytes = (uint32_t)(ContentLen - (WriteLength - WriteDone));
			return false;
		}
		memcpy(Scratch + WriteOffset + WriteDone, Content, ContentLen);
		WriteDone = (uint16_t)(WriteDone + ContentLen);
		WriteLastFragment = Fragment;
		if (WriteDone < WriteLength)
			return true; // staged, not applied: the buffer is still the one the renderer drew

		// The whole write is here. The buffer it makes has to be a valid stack; only then is it
		// copied in, so a write the decoder refuses leaves the buffer as it was.
		const uint32_t Wanted = (uint32_t)Offset + Length;
		const uint16_t NewLength = (uint16_t)(Wanted > Lengths[Index] ? Wanted : Lengths[Index]);
		WriteActive = false;
		if (!DecodeBytes(Scratch, NewLength, Refusal))
			return RefuseDecode(Refusal, Index);
		memcpy(Bytes[Index], Scratch, NewLength);
		Lengths[Index] = NewLength;
		return true;
	}

	// Push: inserts an instruction behind a named handle (behind 0 to go first) and answers the
	// handle it allocated. The handle in the instruction's own header is ignored: the store
	// assigns it, which is what keeps the buffer in handle order.
	bool Push(uint8_t Index, uint16_t Behind, const uint8_t *Instruction, uint16_t InsLen,
			  uint16_t *NewHandle, RenderStoreRefusalInfo &Refusal)
	{
		Refusal = RenderStoreRefusalInfo();
		*NewHandle = 0;
		if (!Exists(Index))
			return RefuseIndex(Refusal, Index);
		if (InsLen < 4 || (InsLen & 3) != 0)
		{
			Refusal.Reason = RenderStoreRefusal::InstructionShape;
			Refusal.Index = Index;
			Refusal.Bytes = InsLen;
			return false;
		}
		if ((uint32_t)Lengths[Index] + InsLen > RenderMaxBytes)
		{
			Refusal.Reason = RenderStoreRefusal::PushTooLarge;
			Refusal.Index = Index;
			Refusal.Bytes = InsLen;
			Refusal.Arg = (uint16_t)(RenderMaxBytes - Lengths[Index]);
			return false;
		}
		if (!DecodeLive(Index, Refusal))
			return false;

		// Where it goes: after the table entry that carries `Behind`, or in front of everything
		// for handle 0. `At` is the entry the insertion point follows (-1 = the front).
		int16_t At = -1;
		if (Behind != 0)
		{
			At = FindHandle(Behind);
			if (At < 0)
			{
				Refusal.Reason = RenderStoreRefusal::HandleUnknown;
				Refusal.Index = Index;
				Refusal.Handle = Behind;
				return false;
			}
		}

		uint16_t Handle = 0;
		if (!AllocateHandle(Index, At, &Handle, Refusal))
			return false;

		const uint16_t Pos =
			(At < 0) ? 0
					 : (uint16_t)((uint16_t)(At + 1) < Table.Count ? Table.Entries[At + 1].Offset
																   : Lengths[Index]);
		CancelWrite(Index);
		memmove(Bytes[Index] + Pos + InsLen, Bytes[Index] + Pos, (size_t)(Lengths[Index] - Pos));
		memcpy(Bytes[Index] + Pos, Instruction, InsLen);
		Bytes[Index][Pos + 2] = (uint8_t)(Handle & 0xFF);
		Bytes[Index][Pos + 3] = (uint8_t)(Handle >> 8);
		Lengths[Index] = (uint16_t)(Lengths[Index] + InsLen);

		if (!DecodeLive(Index, Refusal))
		{
			// The instruction the client sent is not a valid one (an unknown opcode, a count that
			// disagrees with it, an operand a limit refuses): put the buffer back.
			memmove(Bytes[Index] + Pos, Bytes[Index] + Pos + InsLen,
					(size_t)(Lengths[Index] - Pos - InsLen));
			Lengths[Index] = (uint16_t)(Lengths[Index] - InsLen);
			return RefuseDecode(Refusal, Index);
		}
		*NewHandle = Handle;
		return true;
	}

	// Pull: removes the instruction with that handle; the bytes close up, and the table with them
	// because it is rebuilt from the bytes.
	bool Pull(uint8_t Index, uint16_t Handle, RenderStoreRefusalInfo &Refusal)
	{
		Refusal = RenderStoreRefusalInfo();
		if (!Exists(Index))
			return RefuseIndex(Refusal, Index);
		if (!DecodeLive(Index, Refusal))
			return false;
		const int16_t At = FindHandle(Handle);
		if (At < 0)
		{
			Refusal.Reason = RenderStoreRefusal::HandleUnknown;
			Refusal.Index = Index;
			Refusal.Handle = Handle;
			return false;
		}
		const uint16_t Pos = Table.Entries[At].Offset;
		const uint16_t End = (uint16_t)((uint16_t)(At + 1) < Table.Count
											? Table.Entries[At + 1].Offset
											: Lengths[Index]);
		const uint16_t InsLen = (uint16_t)(End - Pos);
		CancelWrite(Index);
		memmove(Bytes[Index] + Pos, Bytes[Index] + End, (size_t)(Lengths[Index] - End));
		Lengths[Index] = (uint16_t)(Lengths[Index] - InsLen);
		return true;
	}

	// Read one operand word of the instruction that carries `Handle`. The word offset counts
	// 32-bit operands from the first one after the instruction's 4-byte header, so a script never
	// forms a byte address. An offset at or past the instruction's own operand count is refused
	// with OffsetPastOperands, naming the handle and the count.
	bool ReadOperand(uint8_t Index, uint16_t Handle, uint16_t Word, uint32_t *Value,
					 RenderStoreRefusalInfo &Refusal)
	{
		Refusal = RenderStoreRefusalInfo();
		*Value = 0;
		uint16_t Start = 0, Words = 0;
		if (!OperandPlace(Index, Handle, Word, Start, Words, Refusal))
			return false;
		*Value = RenderWord(Bytes[Index], (uint16_t)(Start + 4u + 4u * (uint32_t)Word));
		return true;
	}

	// Write one operand word of the instruction that carries `Handle`, by the same offset. The
	// write is ONE operation: the four bytes are stamped, the buffer is decoded again, and the old
	// word is put back if the stack the write made is not a valid one - so a refused write leaves
	// the buffer byte for byte as it was (the same guarantee the fragmented service write gives by
	// staging). A fragmented write already open on this buffer is dropped, because its staged copy
	// no longer describes the live bytes.
	bool WriteOperand(uint8_t Index, uint16_t Handle, uint16_t Word, uint32_t Value,
					  RenderStoreRefusalInfo &Refusal)
	{
		Refusal = RenderStoreRefusalInfo();
		uint16_t Start = 0, Words = 0;
		if (!OperandPlace(Index, Handle, Word, Start, Words, Refusal))
			return false;
		const uint16_t At = (uint16_t)(Start + 4u + 4u * (uint32_t)Word);
		const uint32_t Old = RenderWord(Bytes[Index], At);
		Bytes[Index][At + 0] = (uint8_t)(Value & 0xFFu);
		Bytes[Index][At + 1] = (uint8_t)((Value >> 8) & 0xFFu);
		Bytes[Index][At + 2] = (uint8_t)((Value >> 16) & 0xFFu);
		Bytes[Index][At + 3] = (uint8_t)((Value >> 24) & 0xFFu);
		if (!DecodeLive(Index, Refusal))
		{
			Bytes[Index][At + 0] = (uint8_t)(Old & 0xFFu);
			Bytes[Index][At + 1] = (uint8_t)((Old >> 8) & 0xFFu);
			Bytes[Index][At + 2] = (uint8_t)((Old >> 16) & 0xFFu);
			Bytes[Index][At + 3] = (uint8_t)((Old >> 24) & 0xFFu);
			return RefuseDecode(Refusal, Index);
		}
		CancelWrite(Index);
		return true;
	}

	// How many instructions a buffer holds - the count List answers beside the length.
	bool Count(uint8_t Index, uint16_t *Instructions, RenderStoreRefusalInfo &Refusal)
	{
		Refusal = RenderStoreRefusalInfo();
		*Instructions = 0;
		if (!Exists(Index))
			return RefuseIndex(Refusal, Index);
		if (!DecodeLive(Index, Refusal))
			return false;
		*Instructions = Table.Count;
		return true;
	}

	// Save: writes `length u16 | buffer` as `.RD_XX`, XX the index in hex. The file is written
	// whole: an existing one is removed first, and a write that fails takes it with it, so a
	// half-written stack is never left for a later load to believe.
	bool Save(uint8_t Index, RenderStoreRefusalInfo &Refusal)
	{
		Refusal = RenderStoreRefusalInfo();
		if (!Exists(Index))
			return RefuseIndex(Refusal, Index);
		char Name[8];
		FileName(Index, Name);
		if (Storage.FileExists(Name) != 0xFFFFFFFF)
			Storage.DeleteFile(Name);
		const uint32_t Size = (uint32_t)RenderFileHeaderBytes + Lengths[Index];
		if (!Storage.CreateFile(Name, Size))
		{
			Refusal.Reason = RenderStoreRefusal::FileFailed;
			Refusal.Index = Index;
			Refusal.Bytes = Size;
			return false;
		}
		const uint8_t Header[RenderFileHeaderBytes] = {(uint8_t)(Lengths[Index] & 0xFF),
													   (uint8_t)(Lengths[Index] >> 8)};
		bool Ok = Storage.WriteToFile(Name, 0, RenderFileHeaderBytes, (const char *)Header);
		if (Ok && Lengths[Index] != 0)
			Ok = Storage.WriteToFile(Name, RenderFileHeaderBytes, Lengths[Index],
									 (const char *)Bytes[Index]);
		if (!Ok)
		{
			Storage.DeleteFile(Name);
			Refusal.Reason = RenderStoreRefusal::FileFailed;
			Refusal.Index = Index;
			Refusal.Bytes = Size;
			return false;
		}
		return true;
	}

	// Load: reads `.RD_XX` and replaces the stack. The file's length has to agree with the bytes
	// present and the buffer they spell has to decode; a refused load leaves the previous buffer
	// live and untouched, because the bytes are read into the scratch copy first.
	bool Load(uint8_t Index, RenderStoreRefusalInfo &Refusal)
	{
		Refusal = RenderStoreRefusalInfo();
		if (!Exists(Index))
			return RefuseIndex(Refusal, Index);
		char Name[8];
		FileName(Index, Name);
		const uint32_t Size = Storage.FileExists(Name);
		if (Size == 0xFFFFFFFF)
		{
			Refusal.Reason = RenderStoreRefusal::FileMissing;
			Refusal.Index = Index;
			return false;
		}
		if (Size < RenderFileHeaderBytes)
		{
			Refusal.Reason = RenderStoreRefusal::FileShort;
			Refusal.Index = Index;
			Refusal.Bytes = Size;
			return false;
		}
		uint8_t Header[RenderFileHeaderBytes];
		if (Storage.ReadFromFile(Name, 0, RenderFileHeaderBytes, (char *)Header) !=
			RenderFileHeaderBytes)
		{
			Refusal.Reason = RenderStoreRefusal::FileFailed;
			Refusal.Index = Index;
			Refusal.Bytes = RenderFileHeaderBytes;
			return false;
		}
		const uint32_t Declared = (uint32_t)Header[0] | ((uint32_t)Header[1] << 8);
		// The length against the bytes present is the decoder's own refusal, so a file and an
		// in-memory buffer are refused by one rule and one set of words.
		if (Size - RenderFileHeaderBytes != Declared)
		{
			Refusal.Decode.Reason = RenderRefusal::LengthMismatch;
			Refusal.Decode.Bytes = Declared;
			Refusal.Decode.Given = Size - RenderFileHeaderBytes;
			return RefuseDecode(Refusal, Index);
		}
		if (Declared > RenderMaxBytes)
		{
			Refusal.Decode.Reason = RenderRefusal::BufferTooLong;
			Refusal.Decode.Given = Declared;
			return RefuseDecode(Refusal, Index);
		}
		if (Declared != 0 && Storage.ReadFromFile(Name, RenderFileHeaderBytes, Declared,
												  (char *)Scratch) != Declared)
		{
			Refusal.Reason = RenderStoreRefusal::FileFailed;
			Refusal.Index = Index;
			Refusal.Bytes = Declared;
			return false;
		}
		if (!DecodeBytes(Scratch, Declared, Refusal))
			return RefuseDecode(Refusal, Index);
		CancelWrite(Index);
		memcpy(Bytes[Index], Scratch, Declared);
		Lengths[Index] = (uint16_t)Declared;
		return true;
	}

	// The file's name, `.RD_XX` with the index in hex, NUL padded to the 8 bytes a FileRecord
	// holds (the padding the Storage service and the app use for every name).
	static void FileName(uint8_t Index, char Out[8])
	{
		static const char Hex[] = "0123456789ABCDEF";
		memset(Out, 0, 8);
		Out[0] = '.';
		Out[1] = 'R';
		Out[2] = 'D';
		Out[3] = '_';
		Out[4] = Hex[(Index >> 4) & 0x0F];
		Out[5] = Hex[Index & 0x0F];
	}

private:
	// Where one operand word lives: the instruction that carries `Handle` starts at `Start` and
	// declares `Words` operands. Shared by ReadOperand and WriteOperand so a read and a write accept
	// exactly the same places, and each refusal names what was wrong: an index with no buffer, a
	// handle no instruction carries, or a word offset past the instruction's operands.
	bool OperandPlace(uint8_t Index, uint16_t Handle, uint16_t Word, uint16_t &Start,
					  uint16_t &Words, RenderStoreRefusalInfo &Refusal)
	{
		Start = 0;
		Words = 0;
		if (!Exists(Index))
			return RefuseIndex(Refusal, Index);
		if (!DecodeLive(Index, Refusal))
			return false;
		const int16_t At = FindHandle(Handle);
		if (At < 0)
		{
			Refusal.Reason = RenderStoreRefusal::HandleUnknown;
			Refusal.Index = Index;
			Refusal.Handle = Handle;
			return false;
		}
		Start = Table.Entries[At].Offset;
		Words = Bytes[Index][Start + 1];
		if (Word >= Words)
		{
			Refusal.Reason = RenderStoreRefusal::OffsetPastOperands;
			Refusal.Index = Index;
			Refusal.Handle = Handle;
			Refusal.Offset = (uint32_t)Start + 4u + 4u * (uint32_t)Word;
			Refusal.Bytes = 4;
			Refusal.Arg = Words;
			return false;
		}
		return true;
	}

	static bool RefuseIndex(RenderStoreRefusalInfo &Refusal, uint8_t Index)
	{
		Refusal.Reason = RenderStoreRefusal::IndexUnknown;
		Refusal.Index = Index;
		return false;
	}

	// The decoder refused the buffer. Its own reason travels in Arg, so a client can tell "the
	// length disagrees" from "two instructions share a handle" without a string, and the text
	// builder prints the decoder's own words.
	static bool RefuseDecode(RenderStoreRefusalInfo &Refusal, uint8_t Index)
	{
		Refusal.Reason = RenderStoreRefusal::Decode;
		Refusal.Index = Index;
		Refusal.Arg = (uint16_t)Refusal.Decode.Reason;
		return false;
	}

	void CancelWrite(uint8_t Index)
	{
		if (WriteActive && WriteIndex == Index)
			WriteActive = false;
	}

	// Decodes `Given` bytes of `Buffer` into the store's table. A plain in-memory buffer passes
	// the same number twice: the length IS the bytes present, which is the doc's rule that the end
	// of the last instruction is the end of the buffer.
	bool DecodeBytes(const uint8_t *Buffer, uint32_t Given, RenderStoreRefusalInfo &Refusal)
	{
		Table.Entries = Entries;
		Table.Capacity = RenderStoreTableCapacity;
		Table.Count = 0;
		return RenderDecode(Buffer, Given, Given, Table, Refusal.Decode);
	}

	bool DecodeLive(uint8_t Index, RenderStoreRefusalInfo &Refusal)
	{
		if (DecodeBytes(Bytes[Index], Lengths[Index], Refusal))
			return true;
		return RefuseDecode(Refusal, Index);
	}

	// The table entry index that carries `Handle`, or -1.
	int16_t FindHandle(uint16_t Handle) const
	{
		for (uint16_t i = 0; i < Table.Count; ++i)
			if (Table.Entries[i].Handle == Handle)
				return (int16_t)i;
		return -1;
	}

	// A handle strictly between `Prev` and `Next` (Next 0 = the end of the buffer).
	static bool HandleBetween(uint16_t Prev, uint16_t Next, uint16_t *Out)
	{
		if (Next == 0)
		{
			const uint32_t Candidate = (uint32_t)Prev + RenderHandleStep;
			if (Candidate > RenderMaxHandles)
				return false;
			*Out = (uint16_t)Candidate;
			return true;
		}
		if ((uint16_t)(Next - Prev) < 2)
			return false;
		*Out = (uint16_t)(Prev + (Next - Prev) / 2);
		return true;
	}

	// Walks the buffer in order and reassigns the handles in RenderHandleStep steps. It is the
	// only operation that changes a handle's value (the doc says so), and it is what a push does
	// when the gap between two neighbours has no room left in it.
	bool Renumber(uint8_t Index, RenderStoreRefusalInfo &Refusal)
	{
		if (!DecodeLive(Index, Refusal))
			return false;
		for (uint16_t i = 0; i < Table.Count; ++i)
		{
			const uint32_t Handle = (uint32_t)(i + 1) * RenderHandleStep;
			if (Handle > RenderMaxHandles)
			{
				Refusal.Reason = RenderStoreRefusal::HandleExhausted;
				Refusal.Index = Index;
				Refusal.Bytes = Table.Count;
				return false;
			}
			Bytes[Index][Table.Entries[i].Offset + 2] = (uint8_t)(Handle & 0xFF);
			Bytes[Index][Table.Entries[i].Offset + 3] = (uint8_t)(Handle >> 8);
		}
		return DecodeLive(Index, Refusal);
	}

	// The handle a push gets: the midpoint between its neighbours, or one step past the end. A gap
	// with no room is renumbered first and the same question asked again.
	bool AllocateHandle(uint8_t Index, int16_t At, uint16_t *Handle,
						RenderStoreRefusalInfo &Refusal)
	{
		for (uint8_t Pass = 0; Pass < 2; ++Pass)
		{
			const uint16_t Prev = (At < 0) ? 0 : Table.Entries[At].Handle;
			const uint16_t Next =
				((uint16_t)(At + 1) < Table.Count) ? Table.Entries[(uint16_t)(At + 1)].Handle : 0;
			if (HandleBetween(Prev, Next, Handle))
				return true;
			if (Pass != 0)
				break;
			if (!Renumber(Index, Refusal))
				return false;
		}
		Refusal.Reason = RenderStoreRefusal::HandleExhausted;
		Refusal.Index = Index;
		Refusal.Bytes = Table.Count;
		return false;
	}

	// The first fragment of a write: the range is checked against the buffer as it is now and the
	// staging copy is started from it. Everything a malformed write could corrupt is refused
	// here, before a byte of it is staged.
	bool BeginWrite(uint8_t Index, uint16_t Offset, uint16_t Length,
					RenderStoreRefusalInfo &Refusal)
	{
		if ((Offset & 3) != 0 || (Length & 3) != 0)
		{
			Refusal.Reason = RenderStoreRefusal::NotWordAligned;
			Refusal.Index = Index;
			Refusal.Offset = Offset;
			Refusal.Bytes = Length;
			return false;
		}
		if ((uint32_t)Offset + Length > RenderMaxBytes)
		{
			Refusal.Reason = RenderStoreRefusal::PastBuffer;
			Refusal.Index = Index;
			Refusal.Offset = Offset;
			Refusal.Bytes = Length;
			Refusal.Arg = RenderMaxBytes;
			return false;
		}
		if (Offset > Lengths[Index])
		{
			Refusal.Reason = RenderStoreRefusal::GapWrite;
			Refusal.Index = Index;
			Refusal.Offset = Offset;
			Refusal.Arg = Lengths[Index];
			return false;
		}
		if (!DecodeLive(Index, Refusal))
			return false;

		// A write that starts inside an instruction may change that instruction's operands and no
		// more: an operand word offset that leaves the instruction would rewrite its neighbour's
		// header, which is not a word of any instruction.
		for (uint16_t i = 0; i < Table.Count; ++i)
		{
			const uint16_t Start = Table.Entries[i].Offset;
			if (Offset <= Start)
				break;
			const uint16_t End =
				((uint16_t)(i + 1) < Table.Count) ? Table.Entries[i + 1].Offset : Lengths[Index];
			if (Offset < End && (uint32_t)Offset + Length > End)
			{
				Refusal.Reason = RenderStoreRefusal::OffsetPastOperands;
				Refusal.Index = Index;
				Refusal.Offset = Offset;
				Refusal.Bytes = Length;
				Refusal.Handle = Table.Entries[i].Handle;
				Refusal.Arg = Bytes[Index][Start + 1]; // the operand words it holds
				break;
			}
		}
		if (Refusal.Reason != RenderStoreRefusal::None)
			return false;

		const uint32_t Wanted = (uint32_t)Offset + Length;
		const uint16_t End =
			(uint16_t)(Wanted > Lengths[Index] ? Wanted : Lengths[Index]);
		memcpy(Scratch, Bytes[Index], Lengths[Index]);
		if (End > Lengths[Index])
			memset(Scratch + Lengths[Index], 0, (size_t)(End - Lengths[Index]));
		WriteActive = true;
		WriteIndex = Index;
		WriteOffset = Offset;
		WriteLength = Length;
		WriteDone = 0;
		WriteLastFragment = 0xFF;
		return true;
	}
};

// The four script editing instructions, bound to the store: ScrWorld::Render in
// Core/Services/ScriptInterp.h. Each is the store operation the doc's rows name, by buffer index,
// handle and operand-word offset. `Index`, `Handle` and `Word` arrive as cells, so a value the
// operand's own space cannot hold is refused exactly like one the buffer does not carry - the
// store is never handed a narrowed value that aliases a different instruction.
//
// A refusal's Cause is the instruction table's own name: SCR_RENDER_LINK for an index, handle or
// offset the buffer does not hold (and for a push whose `behind` handle is not there), and
// SCR_RENDER_OPERAND when the pushed instruction does not fit the buffer or does not decode. A
// pull that finds nothing is not a refusal - the row answers 0 and names no fault.
inline bool RenderEdit(RenderStore &Store, uint8_t Op, uint32_t Index, uint32_t Handle,
					   uint32_t Word, uint32_t Value, const uint8_t *Instruction, uint16_t Length,
					   uint32_t *Out, uint8_t &Cause)
{
	Cause = SCR_RENDER_OK;
	*Out = 0;
	if (Index > 0xFFu)
	{
		Cause = SCR_RENDER_LINK; // no buffer can be allocated at a number this wide
		return false;
	}
	const uint8_t Slot = (uint8_t)Index;
	RenderStoreRefusalInfo Refusal;
	switch ((ScrRenderOp)Op)
	{
	case ScrRenderRead:
	case ScrRenderWrite:
		if (Handle > 0xFFFFu || Word > 0xFFFFu)
		{
			Cause = SCR_RENDER_LINK;
			return false;
		}
		if ((ScrRenderOp)Op == ScrRenderRead)
		{
			if (!Store.ReadOperand(Slot, (uint16_t)Handle, (uint16_t)Word, Out, Refusal))
			{
				Cause = SCR_RENDER_LINK;
				return false;
			}
			return true;
		}
		if (!Store.WriteOperand(Slot, (uint16_t)Handle, (uint16_t)Word, Value, Refusal))
		{
			Cause = SCR_RENDER_LINK;
			return false;
		}
		*Out = 1;
		return true;

	case ScrRenderPush:
	{
		if (Handle > 0xFFFFu)
		{
			Cause = SCR_RENDER_LINK;
			return false;
		}
		uint16_t NewHandle = 0;
		if (!Store.Push(Slot, (uint16_t)Handle, Instruction, Length, &NewHandle, Refusal))
		{
			// The `behind` handle is the only shape refusal the fault column calls LINK; a size or
			// decode refusal is the instruction the buffer cannot take, which is OPERAND.
			Cause = (Refusal.Reason == RenderStoreRefusal::HandleUnknown)
						? SCR_RENDER_LINK
						: SCR_RENDER_OPERAND;
			return false;
		}
		*Out = NewHandle;
		return true;
	}

	case ScrRenderPull:
		if (Handle > 0xFFFFu)
			return true; // nothing carries that handle, so nothing was removed: answer 0
		if (!Store.Pull(Slot, (uint16_t)Handle, Refusal))
			return true; // "0 when the handle was not there" - the row names no fault
		*Out = 1;
		return true;
	}
	Cause = SCR_RENDER_LINK;
	return false;
}
