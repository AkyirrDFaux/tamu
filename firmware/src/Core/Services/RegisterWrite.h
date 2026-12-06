#pragma once

// CID 3: write helpers.
//
// Part of Core/Services/Register.h (included from there).

#include "Core/Services/RegisterDefs.h"
#include "Core/Functions/NetId.h"

// ===== CID 3: Write helpers =====

#ifdef USE_DYNAMIC_BLOCKS
inline void RegisterService::HandleDynamicBlockWrite(const PacketFrame &Frame, uint16_t Inst, uint8_t Field, uint8_t Key, const ValueInfo *Desc, const uint8_t *Val, uint16_t Vlen) {
    if (Inst >= DynamicBlockRegistry.BlockCount) { RespondStatus(Frame,false); return; }
    DynamicBlockDescriptor *Block = DynamicBlockRegistry.GetBlock(Inst);
    if (!Block || !Block->Present) { RespondStatus(Frame,false); return; }

    if (Field == INVALID_INDEX) { // block name write; writing type None deletes the block
        if (ValueInfoType(*Desc) == (uint16_t)DataType::None) {
            DynamicBlockRegistry.TombstoneBlock(Inst);
            RespondStatus(Frame, true);
            return;
        }
        // A name is not stored in the register any more: it is the app's, in the block's `.DN_XX`
        // file (Core/Functions/MemoryDynamic.h, "The three files"). Answering success here would
        // claim a name had been kept, so the write is refused and the block is left as it is.
        RespondStatus(Frame, false);
        return;
    }

    // Position-specified entry write; writing type None deletes the entry.
    //
    // A container states its shape in the type and its length in Size; one that disagrees (0x0212
    // with 20 B, a bare 0x0100) is refused BY NAME here, so the operator's log says which, not just
    // that a write failed.
    {
        ValueInfo Given = *Desc;
        Given.Size = (uint8_t)Vlen;
        if (const char *Why = ValueShapeRefusal(Given)) {
            DeviceLog("REGISTER", "write refused: type 0x%04lx %s for %u B",
                      (unsigned long)Desc->Type, Why, (unsigned)Vlen);
            RespondStatus(Frame, false);
            return;
        }
    }
    if (!Block->SetEntry(Field, Key, Val, Vlen, *Desc)) { RespondStatus(Frame,false); return; }
    SendResponse(Frame, Frame.Payload, PayloadBytes(Frame));
}
#endif

inline void RegisterService::HandleStaticBlockWrite(const PacketFrame &Frame, uint16_t Type, uint8_t Inst, uint8_t Field, uint8_t Key, const ValueInfo *Desc, const uint8_t *Val, uint16_t Vlen) {
    const StaticBlockDescriptor *Blk = FindBlock(Type, Inst);
    if(!Blk) { RespondStatus(Frame,false); return; }
    if(!Blk->Set(Field, Key, Val, Vlen, *Desc)) { RespondStatus(Frame,false); return; }
    SendResponse(Frame, Frame.Payload, PayloadBytes(Frame));
#ifdef TYPE_CORE
    // A write can move our own bus identity (System field 7, the net: the trigger arms it,
    // RegisterRead.h OnSystemNetIdWrite). It lands HERE, after the reply above has been built and
    // dispatched: the reply's src and the dispatcher's route back to the app both come from the
    // address the requester addressed, so moving the identity first made the acknowledgement
    // leave from an address the client never used - a write that landed, reported as a timeout
    // (Core/Functions/NetId.h, t_cac38f19).
    ApplyArmedNetId(DeviceStatus.NetId, DeviceStatus.ShortAddress);
#endif
}
