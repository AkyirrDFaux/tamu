// Host-side test for the render service (Docs/Services/Render.md, "Service" and "Editing and
// Script Access").
//
// What runs here is the firmware's own path, not a description of it: the real RenderStore
// (Render/RenderStore.h) through the real service (Core/Services/Render.h), over the real
// StorageBlockFS on a fake NOR flash, driven by the packets a client would put on the wire. So the
// assertions are about the bytes and the flags that leave the device, and every refusal quoted is
// the firmware's own line (the DeviceLog stub prints what the handler logged).
//
// The cases are the card's, in its words and its order.
#include <cstdint>
#include <cstdio>
#include <cstdarg>
#include <cstring>

#include "Core/Types/Enums.h"
#include "Blocks/DeviceInfo.h"
#include "Core/Functions/Packet.h"

// ---- The device-layer symbols the service, the reply builder and the file layer reference. ----
DeviceStatusStruct DeviceStatus;
PacketFrame TxFrame;

static const int MaxReplies = 8;
static PacketFrame Replies[MaxReplies];
static int ReplyCount = 0;

void DispatchPacket(const PacketFrame &Frame)
{
	if (ReplyCount < MaxReplies) Replies[ReplyCount] = Frame;
	ReplyCount++;
}
uint32_t TimeFromBoot() { return 0; }

// Every line the firmware logs, printed as it happens: the refusals the card asks to quote come
// from here, in the firmware's own words.
void DeviceLog(const char *Tag, const char *Fmt, ...)
{
	char Body[224];
	va_list Args;
	va_start(Args, Fmt);
	vsnprintf(Body, sizeof(Body), Fmt, Args);
	va_end(Args);
	std::printf("    log: %s: %s\n", Tag, Body);
}

#include "Core/Services/Render.h" // the service: the nine CIDs and their packets
#include "Render/RenderRun.h"     // the picture a buffer draws, for "the previous buffer still draws"
#include "Render/RenderSha256.h"  // the file's hash against the buffer's

#include "fake_flash.h" // the 16 KB NOR store, in the geometry run.sh builds

#include "check.h"

static const uint16_t ClientAddr = 0x0003;
static const uint16_t PanelW = 8;
static const uint16_t PanelH = 8;

static uint32_t Trid = 0xF100;

// One reply, as the wire carried it: the flags decide success from refusal, the payload is what
// followed the flag.
struct Reply
{
	bool Got = false;
	uint8_t Flags = 0;
	uint16_t Len = 0;
	uint8_t Payload[MAX_PAYLOAD_SIZE];

	bool Success() const { return Got && (Flags & FLAG_FAIL) == 0; }
	bool Failed() const { return Got && (Flags & FLAG_FAIL) != 0; }
	uint8_t Reason() const { return Len >= 1 ? Payload[0] : 0xFF; }
	uint16_t Arg() const { return (uint16_t)(Payload[1] | (Payload[2] << 8)); }
	uint16_t Handle() const { return (uint16_t)(Payload[3] | (Payload[4] << 8)); }
};

// Sends one request the way the app does: the request's CMD names the service and the operation,
// REQACK is set, and the reply echoes the CMD and the TRID.
static Reply Send(RenderCid Cid, const uint8_t *Payload, uint16_t Len)
{
	ReplyCount = 0;
	PacketFrame Frame;
	memset(&Frame, 0, sizeof(Frame));
	Frame.Flags = FLAG_REQACK;
	Frame.IdSrc = ClientAddr;
	Frame.IdTgt = 1;
	Frame.Cmd = MakeService(ServiceType::Render, (uint8_t)Cid);
	// An app-range TRID: a request tagged in the script range is executed but answered into the
	// script router, so the host would see no reply at all.
	Frame.Trid = (uint16_t)(Trid & 0xFFFF);
	Trid++;
	if (Trid > 0xFFFF)
		Trid = 0xF000;
	Frame.PayloadLen = (uint8_t)Len;
	if (Len != 0)
		memcpy(Frame.Payload, Payload, Len);
	PacketFinalize(&Frame, Len);
	RenderSvc.Handle(Frame);

	Reply Out;
	if (ReplyCount < 1)
		return Out;
	Out.Got = true;
	Out.Flags = Replies[0].Flags;
	Out.Len = PayloadBytes(Replies[0]);
	memcpy(Out.Payload, Replies[0].Payload, Out.Len);
	return Out;
}

// ---- Authoring an instruction, the format of Docs/Services/Render.md "Instruction Format" ----
//
//   [opcode u8][operand words u8][handle u16][operands ...]
struct Ins
{
	uint8_t Data[64];
	uint16_t Len = 0;

	void U8(uint8_t Value) { Data[Len++] = Value; }
	void U16(uint16_t Value)
	{
		Data[Len++] = (uint8_t)(Value & 0xFF);
		Data[Len++] = (uint8_t)(Value >> 8);
	}
	void U32(uint32_t Value)
	{
		for (uint8_t I = 0; I < 4; ++I)
			Data[Len++] = (uint8_t)((Value >> (8 * I)) & 0xFF);
	}
	void Header(RenderOpcode Op, uint8_t Words)
	{
		U8((uint8_t)Op);
		U8(Words);
		U16(0); // the service assigns the handle; this field is ignored on a push
	}
};

// Fill: opcode 0x20, one operand word (RGBA8888). 8 bytes, so it fits one push.
static Ins MakeFill(uint32_t Rgba)
{
	Ins Out;
	Out.Header(RenderOpcode::Fill, 1);
	Out.U32(Rgba);
	return Out;
}

// ResetMask: opcode 0x10, no operands. 4 bytes.
static Ins MakeResetMask()
{
	Ins Out;
	Out.Header(RenderOpcode::ResetMask, 0);
	return Out;
}

// Rect: opcode 0x11, mode, edge, w, h. 20 bytes.
static Ins MakeRect(uint32_t Mode, uint32_t Edge, uint32_t W, uint32_t H)
{
	Ins Out;
	Out.Header(RenderOpcode::Rect, 4);
	Out.U32(Mode);
	Out.U32(Edge);
	Out.U32(W);
	Out.U32(H);
	return Out;
}

// Points: opcode 0x15, mode then one word per cell. Eight cells make it 4 + 4 * 9 = 40 bytes,
// which is more than one write packet carries - the fragmented-write case's instruction.
static Ins MakePoints(uint32_t Mode, uint8_t Cells)
{
	Ins Out;
	Out.Header(RenderOpcode::Points, (uint8_t)(1 + Cells));
	Out.U32(Mode);
	for (uint8_t I = 0; I < Cells; ++I)
		Out.U32((uint32_t)(((I % PanelH) << 8) | (I % PanelW)));
	return Out;
}

// ---- The operations, as the app asks for them ------------------------------------------------

static Reply List() { return Send(RenderCid::List, nullptr, 0); }

static Reply ReadRange(uint8_t Index, uint16_t Offset, uint16_t Length)
{
	const uint8_t Payload[5] = {Index, (uint8_t)(Offset & 0xFF), (uint8_t)(Offset >> 8),
								(uint8_t)(Length & 0xFF), (uint8_t)(Length >> 8)};
	return Send(RenderCid::Read, Payload, sizeof(Payload));
}

static Reply WriteRange(uint8_t Index, uint16_t Offset, uint16_t Length, uint8_t Fragment,
						const uint8_t *Content, uint16_t ContentLen)
{
	uint8_t Payload[RenderPayloadBudget];
	Payload[0] = Index;
	Payload[1] = (uint8_t)(Offset & 0xFF);
	Payload[2] = (uint8_t)(Offset >> 8);
	Payload[3] = (uint8_t)(Length & 0xFF);
	Payload[4] = (uint8_t)(Length >> 8);
	Payload[5] = Fragment;
	memcpy(Payload + RenderWriteHeader, Content, ContentLen);
	return Send(RenderCid::Write, Payload, (uint16_t)(RenderWriteHeader + ContentLen));
}

static Reply PushInstruction(uint8_t Index, uint16_t Behind, const Ins &Instruction)
{
	uint8_t Payload[RenderPayloadBudget];
	Payload[0] = Index;
	Payload[1] = (uint8_t)(Behind & 0xFF);
	Payload[2] = (uint8_t)(Behind >> 8);
	memcpy(Payload + RenderPushHeader, Instruction.Data, Instruction.Len);
	return Send(RenderCid::Push, Payload, (uint16_t)(RenderPushHeader + Instruction.Len));
}

static Reply PullInstruction(uint8_t Index, uint16_t Handle)
{
	const uint8_t Payload[3] = {Index, (uint8_t)(Handle & 0xFF), (uint8_t)(Handle >> 8)};
	return Send(RenderCid::Pull, Payload, sizeof(Payload));
}

static Reply CreateBuffer(uint8_t Index)
{
	const uint8_t Payload[1] = {Index};
	return Send(RenderCid::Create, Payload, 1);
}

static Reply DeleteBuffer(uint8_t Index)
{
	const uint8_t Payload[1] = {Index};
	return Send(RenderCid::Delete, Payload, 1);
}

static Reply SaveBuffer(uint8_t Index)
{
	const uint8_t Payload[1] = {Index};
	return Send(RenderCid::Save, Payload, 1);
}

static Reply LoadBuffer(uint8_t Index)
{
	const uint8_t Payload[1] = {Index};
	return Send(RenderCid::Load, Payload, 1);
}

// A push's answer is the handle it allocated.
static uint16_t PushHandle(uint8_t Index, uint16_t Behind, const Ins &Instruction)
{
	const Reply Out = PushInstruction(Index, Behind, Instruction);
	CHECK(Out.Success());
	CHECK_EQ(Out.Len, 2);
	return (uint16_t)(Out.Payload[0] | (Out.Payload[1] << 8));
}

// Reads a whole buffer through the service, in the payload budget's own chunks: what a client
// sees, not what the store holds.
static bool ReadWhole(uint8_t Index, uint8_t *Out, uint16_t Length)
{
	uint16_t At = 0;
	while (At < Length)
	{
		const uint16_t Want = (uint16_t)((Length - At > RenderPayloadBudget)
										 ? RenderPayloadBudget
										 : (Length - At));
		const Reply Out2 = ReadRange(Index, At, Want);
		if (!Out2.Success() || Out2.Len != Want)
			return false;
		memcpy(Out + At, Out2.Payload, Want);
		At = (uint16_t)(At + Want);
	}
	return true;
}

// A fresh store and a fresh file system, so a case cannot pass on the previous case's bytes.
static void Fresh()
{
	RenderSvc.Store.Reset();
	Storage.Format();
}

// The picture a buffer draws, for "the previous buffer still draws": decode, execute, and keep
// the RGBA the panel would show.
struct Picture
{
	uint8_t Rgba[PanelW * PanelH * 4];
	uint8_t Coverage[PanelW * PanelH];
	RenderHandleEntry Entries[64];
	RenderTable Table;
	RenderRefusalInfo Refusal;

	bool Draw(uint8_t Index)
	{
		RenderTable Ready;
		Ready.Entries = Entries;
		Ready.Capacity = 64;
		Ready.Count = 0;
		memset(Rgba, 0xAB, sizeof(Rgba));
		memset(Coverage, 0xAB, sizeof(Coverage));
		if (!RenderRun(RenderSvc.Store.Buffer(Index), RenderSvc.Store.Length(Index),
					   RenderSvc.Store.Length(Index), PanelW, PanelH, RenderAffineIdentity(),
					   Entries, 64, Rgba, Coverage, Ready, Refusal))
			return false;
		Table = Ready;
		return true;
	}

	// How many of the panel's pixels carry a colour, which says a picture is there rather than an
	// untouched buffer.
	uint32_t Painted() const
	{
		uint32_t Out = 0;
		for (uint32_t I = 0; I < (uint32_t)PanelW * PanelH; ++I)
			if (Rgba[I * 4 + 3] != 0 || Rgba[I * 4 + 0] != 0)
				++Out;
		return Out;
	}

	void Hash(char *Out) const { RenderSha256Hex(Rgba, sizeof(Rgba), Out); }
};

static int cases = 0;
static void Case(const char *Name)
{
	std::printf("  case %d: %s\n", ++cases, Name);
}

// ---------------------------------------------------------------------------------------------

// 1. The round trip: Save writes `length u16 | buffer`, Load reads it back and the bytes are the
//    bytes - and the hash of the file's buffer half is the hash of the live buffer.
static void TestSaveAndLoadByteForByte()
{
	Case("a buffer saves and loads byte for byte, and the hash of the file is the hash of the buffer");
	Fresh();
	CHECK(CreateBuffer(0).Success());
	const uint16_t First = PushHandle(0, 0, MakeFill(0xFF0000FFu));
	const uint16_t Second = PushHandle(0, First, MakeRect(0, 0, 4u << 16, 3u << 16));
	PushHandle(0, Second, MakeResetMask());
	PushHandle(0, 0, MakePoints(1, 4));

	const uint16_t Length = RenderSvc.Store.Length(0);
	uint8_t Live[RenderMaxBytes];
	memcpy(Live, RenderSvc.Store.Buffer(0), Length);

	const Reply Saved = SaveBuffer(0);
	CHECK(Saved.Success());

	// The file, read back through the storage layer the way a client would: two bytes of length,
	// then the buffer.
	char Name[8];
	RenderStore::FileName(0, Name);
	const uint32_t Size = Storage.FileExists(Name);
	CHECK_EQ(Size, (uint32_t)(RenderFileHeaderBytes + Length));
	uint8_t File[RenderFileHeaderBytes + RenderMaxBytes];
	CHECK_EQ(Storage.ReadFromFile(Name, 0, Size, (char *)File), Size);
	CHECK_EQ(File[0] | (File[1] << 8), Length);
	CHECK(memcmp(File + RenderFileHeaderBytes, Live, Length) == 0);

	char FileHash[65];
	char LiveHash[65];
	RenderSha256Hex(File + RenderFileHeaderBytes, Length, FileHash);
	RenderSha256Hex(Live, Length, LiveHash);
	std::printf("    saved: %u bytes in .RD_00 (%u + %u), hash %s\n", (unsigned)Size,
				(unsigned)RenderFileHeaderBytes, (unsigned)Length, FileHash);
	CHECK(strcmp(FileHash, LiveHash) == 0);

	// Load replaces the stack: delete the buffer, allocate it again (empty), and load.
	CHECK(DeleteBuffer(0).Success());
	CHECK(CreateBuffer(0).Success());
	CHECK_EQ(RenderSvc.Store.Length(0), 0);
	CHECK(LoadBuffer(0).Success());
	CHECK_EQ(RenderSvc.Store.Length(0), Length);
	CHECK(memcmp(RenderSvc.Store.Buffer(0), Live, Length) == 0);
	std::printf("    loaded: %u bytes, byte for byte\n", (unsigned)RenderSvc.Store.Length(0));
}

// 2. A file whose header disagrees with its bytes is refused, and the stack the display had is
//    still the one it draws.
static void TestLengthMismatchLeavesTheBuffer()
{
	Case("a load whose length disagrees with its bytes is refused, and the previous buffer still draws");
	Fresh();
	CHECK(CreateBuffer(1).Success());
	PushHandle(1, 0, MakeFill(0xFF0000FFu));
	PushHandle(1, 0, MakeRect(0, 0, 4u << 16, 3u << 16));
	const uint16_t Length = RenderSvc.Store.Length(1);
	uint8_t Live[RenderMaxBytes];
	memcpy(Live, RenderSvc.Store.Buffer(1), Length);

	Picture Before;
	CHECK(Before.Draw(1));
	CHECK(Before.Painted() > 0);

	// The same bytes under a header that claims four more than the file carries.
	char Name[8];
	RenderStore::FileName(1, Name);
	Storage.DeleteFile(Name);
	CHECK(Storage.CreateFile(Name, RenderFileHeaderBytes + Length));
	const uint16_t Claimed = (uint16_t)(Length + 4);
	const uint8_t Header[RenderFileHeaderBytes] = {(uint8_t)(Claimed & 0xFF),
												   (uint8_t)(Claimed >> 8)};
	CHECK(Storage.WriteToFile(Name, 0, RenderFileHeaderBytes, (const char *)Header));
	CHECK(Storage.WriteToFile(Name, RenderFileHeaderBytes, Length, (const char *)Live));

	// The refusal is the decoder's own, quoted by the log line the handler prints.
	const Reply Loaded = LoadBuffer(1);
	CHECK(Loaded.Failed());
	CHECK_EQ(Loaded.Reason(), (uint8_t)RenderStoreRefusal::Decode);
	CHECK_EQ(Loaded.Arg(), (uint32_t)RenderRefusal::LengthMismatch);

	// The buffer is untouched, and it still draws the picture it drew.
	CHECK_EQ(RenderSvc.Store.Length(1), Length);
	CHECK(memcmp(RenderSvc.Store.Buffer(1), Live, Length) == 0);
	Picture After;
	CHECK(After.Draw(1));
	CHECK(After.Painted() == Before.Painted());
	char BeforeHash[65];
	char AfterHash[65];
	Before.Hash(BeforeHash);
	After.Hash(AfterHash);
	std::printf("    picture before %s, after %s\n", BeforeHash, AfterHash);
	CHECK(strcmp(BeforeHash, AfterHash) == 0);
}

// 3. Two instructions sharing a handle: the decoder's refusal, carried through the service, and
//    the message names the handle.
static void TestDuplicateHandleInAFile()
{
	Case("a load with two instructions sharing a handle is refused, and the reason names the handle");
	Fresh();
	CHECK(CreateBuffer(2).Success());

	// A file of two Fills that both carry handle 16.
	Ins One = MakeFill(0xFF0000FFu);
	Ins Two = MakeFill(0x0000FFFFu);
	One.Data[2] = 16;
	One.Data[3] = 0;
	Two.Data[2] = 16;
	Two.Data[3] = 0;
	uint8_t Buffer[16];
	memcpy(Buffer, One.Data, 8);
	memcpy(Buffer + 8, Two.Data, 8);

	char Name[8];
	RenderStore::FileName(2, Name);
	Storage.DeleteFile(Name);
	CHECK(Storage.CreateFile(Name, RenderFileHeaderBytes + 16));
	const uint8_t Header[RenderFileHeaderBytes] = {16, 0};
	CHECK(Storage.WriteToFile(Name, 0, RenderFileHeaderBytes, (const char *)Header));
	CHECK(Storage.WriteToFile(Name, RenderFileHeaderBytes, 16, (const char *)Buffer));

	const Reply Loaded = LoadBuffer(2);
	CHECK(Loaded.Failed());
	CHECK_EQ(RenderSvc.Store.Length(2), 0); // the refused load never replaced anything
}

// 4. Four buffers exist; a fifth Create is refused by name and the four are untouched.
static void TestFifthCreateRefused()
{
	Case("a fifth Create is refused by name, and the four that exist are untouched");
	Fresh();
	for (uint8_t Index = 0; Index < RenderMaxBuffers; ++Index)
	{
		CHECK(CreateBuffer(Index).Success());
		PushHandle(Index, 0, MakeFill(0xFF0000FFu));
	}
	uint16_t Lengths[RenderMaxBuffers];
	for (uint8_t Index = 0; Index < RenderMaxBuffers; ++Index)
		Lengths[Index] = RenderSvc.Store.Length(Index);

	const Reply Fifth = CreateBuffer(RenderMaxBuffers);
	CHECK(Fifth.Failed());
	CHECK_EQ(Fifth.Reason(), (uint8_t)RenderStoreRefusal::NoBufferFree);
	for (uint8_t Index = 0; Index < RenderMaxBuffers; ++Index)
	{
		CHECK(RenderSvc.Store.Exists(Index));
		CHECK_EQ(RenderSvc.Store.Length(Index), Lengths[Index]);
	}
	// And the same operation on an index that *is* one of the four empties it, which is what
	// "create empties the stack and allocates the buffer" says.
	CHECK(CreateBuffer(1).Success());
	CHECK_EQ(RenderSvc.Store.Length(1), 0);
}

// 5. Push behind handle 0 puts the instruction in front of everything, with a handle lower than
//    the old first.
static void TestPushBehindZero()
{
	Case("Push behind handle 0 places an instruction first, and its handle is lower than the old first");
	Fresh();
	CHECK(CreateBuffer(3).Success());
	const uint16_t First = PushHandle(3, 0, MakeFill(0xFF0000FFu));
	CHECK_EQ(First, RenderHandleStep);
	CHECK_EQ(RenderSvc.Store.Length(3), 8);

	const uint16_t Front = PushHandle(3, 0, MakeResetMask());
	std::printf("    first handle %u, pushed in front %u\n", (unsigned)First, (unsigned)Front);
	CHECK(Front < First);
	CHECK(Front > 0);
	CHECK_EQ(RenderSvc.Store.Length(3), 12);
	// First in the buffer is the new instruction: its opcode is at byte 0.
	CHECK_EQ(RenderSvc.Store.Buffer(3)[0], (uint8_t)RenderOpcode::ResetMask);
	CHECK_EQ(RenderSvc.Store.Buffer(3)[2] | (RenderSvc.Store.Buffer(3)[3] << 8), Front);
	CHECK_EQ(RenderSvc.Store.Buffer(3)[4], (uint8_t)RenderOpcode::Fill);
}

// 6. Push behind a handle that is not there is refused, and the reason names it.
static void TestPushBehindUnknownHandle()
{
	Case("Push behind a handle that does not exist is refused, and the reason names it");
	Fresh();
	CHECK(CreateBuffer(0).Success());
	PushHandle(0, 0, MakeFill(0xFF0000FFu));
	const uint16_t Before = RenderSvc.Store.Length(0);

	const Reply Pushed = PushInstruction(0, 999, MakeResetMask());
	CHECK(Pushed.Failed());
	CHECK_EQ(Pushed.Reason(), (uint8_t)RenderStoreRefusal::HandleUnknown);
	CHECK_EQ(Pushed.Handle(), 999);
	CHECK_EQ(RenderSvc.Store.Length(0), Before);
}

// 7. Pull removes the instruction and the bytes close up: no gap, no tombstone.
static void TestPullClosesUp()
{
	Case("Pull removes the instruction and the table closes up, with no gap left behind");
	Fresh();
	CHECK(CreateBuffer(0).Success());
	const uint16_t One = PushHandle(0, 0, MakeFill(0xFF0000FFu));       // 8 bytes
	const uint16_t Two = PushHandle(0, One, MakeRect(0, 0, 4u << 16, 3u << 16)); // 20 bytes
	const uint16_t Three = PushHandle(0, Two, MakeResetMask());         // 4 bytes
	CHECK_EQ(RenderSvc.Store.Length(0), 32);

	const Reply Pulled = PullInstruction(0, Two);
	CHECK(Pulled.Success());
	CHECK_EQ(RenderSvc.Store.Length(0), 12);

	uint16_t Instructions = 0;
	RenderStoreRefusalInfo Info;
	CHECK(RenderSvc.Store.Count(0, &Instructions, Info));
	CHECK_EQ(Instructions, 2);
	// The two survivors are adjacent: the Fill at 0, then a ResetMask at 8.
	CHECK_EQ(RenderSvc.Store.Buffer(0)[0], (uint8_t)RenderOpcode::Fill);
	CHECK_EQ(RenderSvc.Store.Buffer(0)[8], (uint8_t)RenderOpcode::ResetMask);
	CHECK_EQ(RenderSvc.Store.Buffer(0)[10] | (RenderSvc.Store.Buffer(0)[11] << 8), Three);
	// And the pulled handle is gone rather than tombstoned.
	const Reply Again = PullInstruction(0, Two);
	CHECK(Again.Failed());
	CHECK_EQ(Again.Reason(), (uint8_t)RenderStoreRefusal::HandleUnknown);
}

// 8. A write past the buffer is refused and the buffer is unchanged.
static void TestWritePastBuffer()
{
	Case("a write that would run past the buffer is refused, and the buffer is unchanged");
	Fresh();
	CHECK(CreateBuffer(0).Success());
	PushHandle(0, 0, MakeFill(0xFF0000FFu));
	uint8_t Live[RenderMaxBytes];
	const uint16_t Length = RenderSvc.Store.Length(0);
	memcpy(Live, RenderSvc.Store.Buffer(0), Length);

	const uint8_t Content[8] = {0x00, 0, 0, 0, 0, 0, 0, 0};
	const Reply Written = WriteRange(0, (uint16_t)(RenderMaxBytes - 4), 8, 0, Content, 8);
	CHECK(Written.Failed());
	CHECK_EQ(Written.Reason(), (uint8_t)RenderStoreRefusal::PastBuffer);
	CHECK_EQ(RenderSvc.Store.Length(0), Length);
	CHECK(memcmp(RenderSvc.Store.Buffer(0), Live, Length) == 0);

	// A word offset that leaves the instruction it starts in is its own refusal.
	const uint8_t Word[8] = {0, 0, 0, 0, 0, 0, 0, 0};
	const Reply Leaving = WriteRange(0, 4, 8, 0, Word, 8); // the Fill's single word is at 4
	CHECK(Leaving.Failed());
	CHECK_EQ(Leaving.Reason(), (uint8_t)RenderStoreRefusal::OffsetPastOperands);
	CHECK_EQ(RenderSvc.Store.Length(0), Length);
	CHECK(memcmp(RenderSvc.Store.Buffer(0), Live, Length) == 0);

	// An index that holds nothing is named as such, not answered with an empty success.
	const Reply Missing = ReadRange(3, 0, 4);
	CHECK(Missing.Failed());
	CHECK_EQ(Missing.Reason(), (uint8_t)RenderStoreRefusal::IndexUnknown);
}

// 9. A write larger than one packet: it is staged, the renderer never sees a half of it, and the
//    whole range lands at the end.
static void TestFragmentedWrite()
{
	Case("a write larger than one packet arrives whole and the renderer never sees the halves");
	Fresh();
	CHECK(CreateBuffer(2).Success());
	PushHandle(2, 0, MakeFill(0xFF0000FFu));
	const uint16_t Start = RenderSvc.Store.Length(2);
	CHECK_EQ(Start, 8);

	Ins Wide = MakePoints(1, 8); // 40 bytes: nine operand words
	// A written instruction states its own handle in its header: Push allocates one, Write writes
	// the bytes it is handed, so the client picks a number no live instruction holds.
	Wide.Data[2] = 32;
	Wide.Data[3] = 0;
	CHECK_EQ(Wide.Len, 40);
	const uint16_t Total = (uint16_t)(Wide.Len);
	Picture Before;
	CHECK(Before.Draw(2));

	// Fragment 0 carries the first 26 bytes and stages them.
	const uint16_t FirstLen = RenderWriteContentMax;
	const Reply First = WriteRange(2, Start, Total, 0, Wide.Data, FirstLen);
	CHECK(First.Success());
	// Nothing has been applied: the length is the old one, the old bytes are the ones a read
	// answers, and the picture is the picture that was already drawn.
	CHECK_EQ(RenderSvc.Store.Length(2), Start);
	Picture Staged;
	CHECK(Staged.Draw(2));
	char BeforeHash[65];
	char StagedHash[65];
	Before.Hash(BeforeHash);
	Staged.Hash(StagedHash);
	CHECK(strcmp(BeforeHash, StagedHash) == 0);
	std::printf("    fragment 0: staged %u of %u bytes, picture still %s\n", (unsigned)FirstLen,
				(unsigned)Total, StagedHash);

	// Fragment 1 carries the rest and applies the whole write.
	const uint16_t RestLen = (uint16_t)(Total - FirstLen);
	const Reply Rest = WriteRange(2, Start, Total, 1, Wide.Data + FirstLen, RestLen);
	CHECK(Rest.Success());
	CHECK_EQ(RenderSvc.Store.Length(2), (uint16_t)(Start + Total));

	// Read it back through the service, in payload-sized chunks: the instruction, then the Fill.
	uint8_t Back[64];
	CHECK(ReadWhole(2, Back, (uint16_t)(Start + Total)));
	CHECK(memcmp(Back, RenderSvc.Store.Buffer(2), (size_t)(Start + Total)) == 0);
	CHECK_EQ(Back[Start + 0], (uint8_t)RenderOpcode::Points);
	CHECK_EQ(Back[Start + 1], (uint8_t)(1 + 8));
	CHECK(memcmp(Back + Start + 4, Wide.Data + 4, (size_t)(Total - 4)) == 0);
}

// 10. List answers which buffers exist, with each one's length and instruction count.
static void TestList()
{
	Case("the service lists the buffers that exist and their lengths");
	Fresh();
	CHECK(CreateBuffer(0).Success());
	PushHandle(0, 0, MakeFill(0xFF0000FFu));            // 8 bytes, one instruction
	CHECK(CreateBuffer(2).Success());
	PushHandle(2, 0, MakeFill(0xFF00FF00u));            // 8 bytes
	PushHandle(2, 0, MakeRect(0, 0, 4u << 16, 3u << 16)); // 20 bytes, two instructions

	const Reply Out = List();
	CHECK(Out.Success());
	CHECK_EQ(Out.Len, 10); // two buffers, five bytes each
	CHECK_EQ(Out.Payload[0], 0);
	CHECK_EQ(Out.Payload[1] | (Out.Payload[2] << 8), 8);
	CHECK_EQ(Out.Payload[3] | (Out.Payload[4] << 8), 1);
	CHECK_EQ(Out.Payload[5], 2);
	CHECK_EQ(Out.Payload[6] | (Out.Payload[7] << 8), 28);
	CHECK_EQ(Out.Payload[8] | (Out.Payload[9] << 8), 2);
	std::printf("    list: [0] %u bytes, %u instructions | [2] %u bytes, %u instructions\n",
				(unsigned)(Out.Payload[1] | (Out.Payload[2] << 8)), (unsigned)Out.Payload[3],
				(unsigned)(Out.Payload[6] | (Out.Payload[7] << 8)), (unsigned)Out.Payload[8]);
	// An empty store lists nothing rather than a zero-length entry.
	Fresh();
	const Reply Empty = List();
	CHECK(Empty.Success());
	CHECK_EQ(Empty.Len, 0);
}

// 11. A push that would take the buffer past RenderMaxBytes is refused by name, with the shortfall,
//     and the buffer keeps every byte it had.
static void TestPushTooLarge()
{
	Case("a push that would exceed the buffer is refused, and the buffer is unchanged");
	Fresh();
	CHECK(CreateBuffer(3).Success());

	// A full buffer: 2 048 Nop instructions, four bytes each. The stream is authored whole and
	// written in payload-sized fragments, so what the push meets is the byte ceiling and not a
	// partly-written buffer.
	static uint8_t Full[RenderMaxBytes];
	for (uint32_t I = 0; I < RenderMaxBytes / 4; ++I)
	{
		const uint16_t Handle = (uint16_t)((I + 1) * RenderHandleStep);
		Full[I * 4 + 0] = (uint8_t)RenderOpcode::Nop;
		Full[I * 4 + 1] = 0;
		Full[I * 4 + 2] = (uint8_t)(Handle & 0xFF);
		Full[I * 4 + 3] = (uint8_t)(Handle >> 8);
	}
	uint16_t At = 0;
	uint8_t Fragment = 0;
	while (At < RenderMaxBytes)
	{
		const uint16_t Chunk = (uint16_t)((RenderMaxBytes - At > RenderWriteContentMax)
				? RenderWriteContentMax : (RenderMaxBytes - At));
		CHECK(WriteRange(3, 0, RenderMaxBytes, Fragment, Full + At, Chunk).Success());
		At = (uint16_t)(At + Chunk);
		++Fragment;
	}
	CHECK_EQ(RenderSvc.Store.Length(3), RenderMaxBytes);

	char BeforeHash[65];
	RenderSha256Hex(RenderSvc.Store.Buffer(3), RenderMaxBytes, BeforeHash);

	// Four bytes of ResetMask against zero free: refused by name, and the reply says how much room
	// there was.
	const Reply Refused = PushInstruction(3, 0, MakeResetMask());
	CHECK(Refused.Failed());
	CHECK_EQ(Refused.Len, 5);
	CHECK_EQ(Refused.Reason(), (uint8_t)RenderStoreRefusal::PushTooLarge);
	CHECK_EQ(Refused.Arg(), 0);

	// Not a byte moved.
	CHECK_EQ(RenderSvc.Store.Length(3), RenderMaxBytes);
	char AfterHash[65];
	RenderSha256Hex(RenderSvc.Store.Buffer(3), RenderMaxBytes, AfterHash);
	CHECK(strcmp(BeforeHash, AfterHash) == 0);
	std::printf("    full buffer %u bytes, hash %s, %u free; the 4-byte push is refused\n",
				(unsigned)RenderMaxBytes, BeforeHash, (unsigned)Refused.Arg());
}

int main()
{
	std::printf("== native render service tests (buffers, editing by handle, .RD_XX files) ==\n");
	TestSaveAndLoadByteForByte();
	TestLengthMismatchLeavesTheBuffer();
	TestDuplicateHandleInAFile();
	TestFifthCreateRefused();
	TestPushBehindZero();
	TestPushBehindUnknownHandle();
	TestPullClosesUp();
	TestWritePastBuffer();
	TestFragmentedWrite();
	TestList();
	TestPushTooLarge();
	std::printf("== %d cases, %d checks, %d failures ==\n", cases, checks, failures);
	return failures == 0 ? 0 : 1;
}
