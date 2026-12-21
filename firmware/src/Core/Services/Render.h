#pragma once

// The render service (Docs/Services/Render.md, "Service"): the nine operations of the doc's
// table over the RSBus/app envelope every other service uses, plus the editing pair that changes
// the list rather than executing in it.
//
// **The command block.** Service type 0x06 (Core/Functions/Packet.h ServiceType::Render), so the
// commands run 0x0600-0x0608 in the doc's own order. Docs/Command ID Table.md is the doc that
// assigns blocks; its renderer row is still to be written (see the handoff), and 0x06 is the next
// free block after Device 0x00, Register 0x01, Log 0x02, Storage 0x03, Subscriptions 0x04 and
// Script 0x05 - the one the doc's sentence "its command range is assigned in Command ID Table"
// presumes. Nothing else claims it: the script opcodes 0x8300-0x8303 live in the script file's own
// opcode space, not in the command space.
//
// **A request is as long as the packet's payload and no shorter.** The ceiling is the packet's own
// MAX_PAYLOAD_SIZE (Core/Functions/Packet.h: 116 bytes); the service states no budget of its own.
// What a form's variable part gets is that constant less the form's own header - a read's, a
// write's and a push's headers are counted below. Little endian throughout.
//
//   CID 0 List    request  -                                    reply [index u8][length u16][count u16]...
//   CID 1 Read    request  [index u8][offset u16][length u16]    reply [content] (length bytes)
//   CID 2 Write   request  [index u8][offset u16][length u16]
//                          [fragment u8][content ...]            reply success flag
//   CID 3 Push    request  [index u8][behind u16][instruction]   reply [handle u16]
//   CID 4 Pull    request  [index u8][handle u16]                reply success flag
//   CID 5 Create  request  [index u8]                            reply success flag
//   CID 6 Delete  request  [index u8]                            reply success flag
//   CID 7 Save    request  [index u8]                            reply success flag
//   CID 8 Load    request  [index u8]                            reply success flag
//
// A write's header is 6 bytes, so one packet carries MAX_PAYLOAD_SIZE - 6 = 110 bytes of content;
// a range longer than that is carried by fragments 0, 1, 2 ... of the SAME [offset, length], each
// with its own content, and the write is applied when the last byte of `length` has arrived. A
// fragment that repeats the one before it is a retransmission and is applied nothing, which is why
// the fragment index is in every packet (the storage service's write stream states the same thing
// in the same shape).
//
// **A refusal is FLAG_FAIL with the reason, named on the wire** as [reason u8][arg u16][handle u16]
// - 5 bytes, `reason` being a RenderStoreRefusal value, so a client can tell "no buffer is free"
// from "the instruction is not there" without a string. The same taxonomy is what
// RenderStoreRefusalText() prints, so the log line and the wire agree. A request the layout cannot
// read at all is refused the same way (RequestShort/RequestLong) rather than dropped: a silent
// handler is indistinguishable from a dead device.
//
// **Push carries one packet's worth of instruction, and that is the packet's limit, not a budget**:
// 3 bytes of addressing (index u8 + behind u16) leave MAX_PAYLOAD_SIZE - 3 = 113 bytes for the
// instruction, whose own header is the first 4 of them. The widest Poly is 12 points - 2 + 2 * 12
// operand words, 108 bytes with its header, a 111-byte request - because 13 points is 116 bytes
// and needs a 119-byte request. A wider instruction is refused by name (InstructionTooLong) and
// the refusal says how many bytes it needs and how many one packet carries; it is never clamped
// and never carried by a second, invented envelope.

#include "Core/Functions/Packet.h"
#include "Core/Functions/Log.h"
#include "Core/Functions/MemoryBackup.h" // SendResponse
#include "Render/RenderStore.h"

// The operations, in the doc's table order, which is also their CID.
enum class RenderCid : uint8_t
{
	List = 0,
	Read = 1,
	Write = 2,
	Push = 3,
	Pull = 4,
	Create = 5,
	Delete = 6,
	Save = 7,
	Load = 8,
};

// The request budget is the packet's payload, MAX_PAYLOAD_SIZE (116 bytes): the service adds no
// ceiling of its own. Each form's own header is what it takes before the variable part, so a
// write's content is 116 - 6 = 110 bytes and a push's instruction is 116 - 3 = 113 bytes.
#define RenderRequestMax MAX_PAYLOAD_SIZE
#define RenderWriteHeader 6
#define RenderWriteContentMax (RenderRequestMax - RenderWriteHeader)
// Push's addressing: [index u8][behind u16], then the instruction (its header and operands).
#define RenderPushHeader 3
#define RenderPushContentMax (RenderRequestMax - RenderPushHeader)
// A reply is one packet too: a Read answers the packet's payload at most, so a longer read is the
// fragment mechanism's business and is refused by name until the service has one (see the handoff).
#define RenderReadReplyMax MAX_PAYLOAD_SIZE
// Read, Write and Pull request headers, and the shortest request each CID can carry.
#define RenderReadRequest 5
#define RenderPullRequest 3
#define RenderInstructionMin 4
// A refusal's wire form: reason, then the two numbers the message names.
#define RenderRefusalPayload 5

class RenderService
{
public:
	RenderStore Store;

	// CID dispatch. True when the frame was consumed (it always is: an unknown CID is refused by
	// name rather than passed on).
	bool Handle(const PacketFrame &Frame);

	// Boot: every `.RD_XX` on the device is read into the buffer of its index, so the stack each
	// display draws is a static thing already in place when the boot's last step starts the
	// scripts (owner rule, 2026-12-11: "the static things have to load always first, scripts go
	// last"). Returns how many buffers were restored. A file the store refuses is logged in its
	// own words and leaves NO buffer live at that index - a refused stack is never executed, and
	// the display draws nothing rather than a stack nobody asked for.
	uint8_t BootLoad();

private:
	// Answers FLAG_FAIL with the refusal's wire form, and logs the same refusal as text once.
	void Fail(const PacketFrame &Frame, uint8_t Cid, const RenderStoreRefusalInfo &Refusal);
};

// One instance per binary, in Core/Services/.
RenderService RenderSvc;

// The little endian readers the request layouts need. Not memcpy: a payload's u16 sits at an odd
// offset in the Write and Pull layouts, and a cast there would be an unaligned load on the part.
static inline uint16_t RenderRequestHalf(const uint8_t *Payload, uint16_t At)
{
	return (uint16_t)((uint16_t)Payload[At] | ((uint16_t)Payload[At + 1] << 8));
}

static inline void RenderReplyHalf(uint8_t *Out, uint16_t Value)
{
	Out[0] = (uint8_t)(Value & 0xFF);
	Out[1] = (uint8_t)(Value >> 8);
}

inline void RenderService::Fail(const PacketFrame &Frame, uint8_t Cid,
								const RenderStoreRefusalInfo &Refusal)
{
	uint8_t Payload[RenderRefusalPayload];
	Payload[0] = (uint8_t)Refusal.Reason;
	RenderReplyHalf(Payload + 1, Refusal.Arg);
	RenderReplyHalf(Payload + 3, Refusal.Handle);
	SendResponse(Frame, Payload, RenderRefusalPayload, FLAG_FAIL);
	char Text[160];
	RenderStoreRefusalText(Refusal, Text, sizeof(Text));
	DeviceLog("RENDER", "cid=%u %s", (unsigned)Cid, Text);
}

// The boot load (see the declaration): `Load` is the editing form - it reads the file OVER the
// stack - so a file is first created into an empty buffer and then read into it. A file the store
// refuses takes the buffer it created with it again, so the index stays free and the device never
// claims a stack it does not hold; the log line is the store's own refusal text. Only an index
// whose file is there is created at all: with no `.RD_XX` the buffer stays unused, which is the
// doc's "a display with no file starts empty and draws nothing".
inline uint8_t RenderService::BootLoad()
{
	uint8_t Restored = 0;
	for (uint8_t Index = 0; Index < RenderMaxBuffers; ++Index)
	{
		char Name[8];
		RenderStore::FileName(Index, Name);
		if (Storage.FileExists(Name) == 0xFFFFFFFF)
			continue;
		RenderStoreRefusalInfo Refusal;
		if (!Store.Create(Index, Refusal) || !Store.Load(Index, Refusal))
		{
			RenderStoreRefusalInfo Dropped;
			Store.Delete(Index, Dropped);
			char Text[160];
			RenderStoreRefusalText(Refusal, Text, sizeof(Text));
			DeviceLog("RENDER", "boot load refused: %s", Text);
			continue;
		}
		Restored = (uint8_t)(Restored + 1);
		DeviceLog("RENDER", "boot load buffer %u: %u B", (unsigned)Index,
				  (unsigned)Store.Length(Index));
	}
	return Restored;
}

inline bool RenderService::Handle(const PacketFrame &Frame)
{
	if (Frame.Flags & FLAG_TYPE)
		return true; // a response is not a request; this service opens no transactions
	const uint8_t Cid = GetServiceCID(Frame.Cmd);
	const uint16_t Len = PayloadBytes(Frame);
	const uint8_t *P = Frame.Payload;
	RenderStoreRefusalInfo Refusal;

	switch ((RenderCid)Cid)
	{
	case RenderCid::List:
	{
		// Which buffers exist: index, its length in bytes and its instruction count, ascending.
		uint8_t Out[RenderMaxBuffers * 5];
		uint16_t At = 0;
		for (uint8_t Index = 0; Index < RenderMaxBuffers; ++Index)
		{
			if (!Store.Exists(Index))
				continue;
			uint16_t Instructions = 0;
			if (!Store.Count(Index, &Instructions, Refusal))
			{
				Fail(Frame, Cid, Refusal);
				return true;
			}
			Out[At++] = Index;
			RenderReplyHalf(Out + At, Store.Length(Index));
			At = (uint16_t)(At + 2);
			RenderReplyHalf(Out + At, Instructions);
			At = (uint16_t)(At + 2);
		}
		SendResponse(Frame, Out, At);
		return true;
	}

	case RenderCid::Read:
	{
		if (Len < RenderReadRequest)
		{
			Refusal.Reason = RenderStoreRefusal::RequestShort;
			Refusal.Bytes = Len;
			Refusal.Arg = RenderReadRequest;
			Fail(Frame, Cid, Refusal);
			return true;
		}
		const uint8_t Index = P[0];
		const uint16_t Offset = RenderRequestHalf(P, 1);
		const uint16_t Length = RenderRequestHalf(P, 3);
		// The request is 5 bytes whatever it asks for; the answer is what has to fit one packet.
		// A longer read needs the fragment mechanism, which this service does not use yet, so it
		// is refused by name with the packet's payload as the reason's second number.
		if (Length > RenderReadReplyMax)
		{
			Refusal.Reason = RenderStoreRefusal::ReadTooLong;
			Refusal.Index = Index;
			Refusal.Bytes = Length;
			Refusal.Arg = RenderReadReplyMax;
			Fail(Frame, Cid, Refusal);
			return true;
		}
		uint8_t Out[RenderReadReplyMax];
		uint16_t Got = 0;
		if (!Store.Read(Index, Offset, Length, Out, &Got, Refusal))
		{
			Fail(Frame, Cid, Refusal);
			return true;
		}
		SendResponse(Frame, Out, Got);
		return true;
	}

	case RenderCid::Write:
	{
		if (Len < RenderWriteHeader)
		{
			Refusal.Reason = RenderStoreRefusal::RequestShort;
			Refusal.Bytes = Len;
			Refusal.Arg = RenderWriteHeader;
			Fail(Frame, Cid, Refusal);
			return true;
		}
		if (Len > RenderRequestMax)
		{
			Refusal.Reason = RenderStoreRefusal::RequestLong;
			Refusal.Bytes = Len;
			Refusal.Arg = RenderRequestMax;
			Fail(Frame, Cid, Refusal);
			return true;
		}
		const uint8_t Index = P[0];
		const uint16_t Offset = RenderRequestHalf(P, 1);
		const uint16_t Length = RenderRequestHalf(P, 3);
		const uint8_t Fragment = P[5];
		if (!Store.Write(Index, Offset, Length, Fragment, P + RenderWriteHeader,
						 (uint16_t)(Len - RenderWriteHeader), Refusal))
		{
			Fail(Frame, Cid, Refusal);
			return true;
		}
		SendResponse(Frame, nullptr, 0);
		return true;
	}

	case RenderCid::Push:
	{
		// index, the handle to go behind, then the instruction itself.
		const uint16_t Need = (uint16_t)(RenderPushHeader + RenderInstructionMin);
		if (Len < Need)
		{
			Refusal.Reason = RenderStoreRefusal::RequestShort;
			Refusal.Bytes = Len;
			Refusal.Arg = Need;
			Fail(Frame, Cid, Refusal);
			return true;
		}
		// The instruction is everything after the addressing, and it has to fit one packet. Say
		// how many bytes it needs and how many one packet's payload leaves for it; a request that
		// claims more bytes than the packet carries is refused from the length alone.
		const uint16_t InsLen = (uint16_t)(Len - RenderPushHeader);
		if (InsLen > RenderPushContentMax)
		{
			Refusal.Reason = RenderStoreRefusal::InstructionTooLong;
			Refusal.Index = P[0];
			Refusal.Bytes = InsLen;
			Refusal.Arg = RenderPushContentMax;
			Fail(Frame, Cid, Refusal);
			return true;
		}
		uint16_t NewHandle = 0;
		if (!Store.Push(P[0], RenderRequestHalf(P, 1), P + RenderPushHeader,
						(uint16_t)(Len - RenderPushHeader), &NewHandle, Refusal))
		{
			Fail(Frame, Cid, Refusal);
			return true;
		}
		uint8_t Out[2];
		RenderReplyHalf(Out, NewHandle);
		SendResponse(Frame, Out, 2);
		return true;
	}

	case RenderCid::Pull:
	{
		if (Len < RenderPullRequest)
		{
			Refusal.Reason = RenderStoreRefusal::RequestShort;
			Refusal.Bytes = Len;
			Refusal.Arg = RenderPullRequest;
			Fail(Frame, Cid, Refusal);
			return true;
		}
		if (!Store.Pull(P[0], RenderRequestHalf(P, 1), Refusal))
		{
			Fail(Frame, Cid, Refusal);
			return true;
		}
		SendResponse(Frame, nullptr, 0);
		return true;
	}

	case RenderCid::Create:
	case RenderCid::Delete:
	case RenderCid::Save:
	case RenderCid::Load:
	{
		// Every one of the four names a single buffer and nothing else.
		if (Len < 1)
		{
			Refusal.Reason = RenderStoreRefusal::RequestShort;
			Refusal.Bytes = Len;
			Refusal.Arg = 1;
			Fail(Frame, Cid, Refusal);
			return true;
		}
		const uint8_t Index = P[0];
		bool Ok = false;
		if (Cid == (uint8_t)RenderCid::Create)
			Ok = Store.Create(Index, Refusal);
		else if (Cid == (uint8_t)RenderCid::Delete)
			Ok = Store.Delete(Index, Refusal);
		else if (Cid == (uint8_t)RenderCid::Save)
			Ok = Store.Save(Index, Refusal);
		else
			Ok = Store.Load(Index, Refusal);
		if (!Ok)
		{
			Fail(Frame, Cid, Refusal);
			return true;
		}
		SendResponse(Frame, nullptr, 0);
		return true;
	}
	}

	// A CID this service does not have is refused like any other bad request, not ignored.
	Refusal.Reason = RenderStoreRefusal::RequestShort;
	Refusal.Bytes = Len;
	Refusal.Arg = 0;
	Fail(Frame, Cid, Refusal);
	return true;
}
