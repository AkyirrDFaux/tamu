#pragma once

#include "Core/Functions/Packet.h"
#include "Core/Types/Number.h" // RawRand() for CSMA backoff

// Shared RS-485 bus receive assembler (Core/Functions/Bus.h).
//
// Both the Tamu and the DAS previously kept byte-identical copies of this state
// machine in their own RSBus.h. It only differs in HOW a byte is pulled from the
// UART, so the machine lives here and each device supplies a tiny byte-source
// callback. The assembly state is static per template instantiation, so every
// device gets its own independent machine.

// Bus rate. 460800 is the rate both devices shipped with; 1000000 is the
// `exp/rsbus-1mbaud-ring` experiment. Both rates divide cleanly from the parts'
// clocks (core: 80 MHz + 0/16 -> 1 MBaud exactly; DAS: USARTDIV 3.0 -> 1 MBaud
// exactly), whereas 460800 carries +0.028 % (core) / +0.160 % (DAS) error.
// The same tree builds either rate - the constant is a -D, so no source edit:
//   pio run -e Tamu_v2_0A -e DAS_v0_1                                    (1 MBaud)
//   PLATFORMIO_BUILD_FLAGS=-DRSBUS_BAUD=460800 pio run -e Tamu_v2_0A ...  (baseline)
// Every rate-dependent constant below is derived from it.
#ifndef RSBUS_BAUD
#define RSBUS_BAUD 1000000
#endif

// CSMA/CD timings and the shared retry/silence constants (Docs/RSBus and Packets.md:
// silence = 8 + priority/8 + random bytes). A wire byte is 10 bit times: 21.7us at
// 460800 (rounded to the 22 the shipped constant used) and 10us at 1 MBaud.
#define RS485_RETRIES 3
#define RS485_BYTE_TIME_US     (RSBUS_BAUD >= 1000000 ? 10 : 22)
#define RS485_SILENCE_BYTES    8
#define RS485_SILENCE_TIMEOUT_MS 100

// Waits for the line to be silent for 8 bytes + Priority/8 + random 0-3 bytes, bounded by
// RS485_SILENCE_TIMEOUT_MS so a continuously-busy or shorted bus cannot wedge the caller.
// Shared by both devices - they only differ in how a byte is drained, how time is read and
// how the loop yields (DAS busy-waits, Tamu sleeps 1 ms):
//   drain()  - drains any pending bus bytes; returns true when the bus was active.
//   now_us() - a microsecond clock (may wrap; only short spans are compared).
//   yield()  - a short cooperative pause for the tight retry loop.
template <typename DrainFn, typename NowUs, typename YieldFn>
static void RS485WaitForSilence(uint8_t Priority, DrainFn Drain, NowUs NowUsCb, YieldFn YieldCb)
{
    uint32_t SilenceUs = (RS485_SILENCE_BYTES + (Priority / 8) + (RawRand() % 4)) * RS485_BYTE_TIME_US;
    uint32_t IdleSince = NowUsCb();
    uint32_t WaitStart = IdleSince;

    for (;;)
    {
        if (Drain())
            IdleSince = NowUsCb(); // bus activity: restart the silence window
        if ((NowUsCb() - IdleSince) >= SilenceUs)
            return;
        if ((NowUsCb() - WaitStart) >= (uint32_t)RS485_SILENCE_TIMEOUT_MS * 1000u)
            return; // Give up: transmit into the best window we had
        YieldCb();
    }
}

// CRC + length validation for a fully-assembled frame (RX side).
// CRC covers everything from flags through the end of the payload (the payload_len field is
// the byte count, so the covered length is 11 + PayloadBytes()).
inline int RxValidateFrame(PacketFrame *Data)
{
    if (Crc8(&Data->Flags, (uint16_t)(11 + PayloadBytes(*Data))) != Data->Crc8)
        return 0; // corrupted: keep scanning for the next 0xAA
    return (int)(1 + 12 + PayloadBytes(*Data));
}

// @param Data Pointer to the struct where the packet will be stored. Assembly writes
//             directly into it, so the caller must pass the same buffer every call
//             (ProcessBus uses a single static frame).
// @param read_byte Callback returning one bus byte; must return false when no byte
//                  is currently available (device-specific UART pull).
// @return Total bytes read if successful (including start byte), 0 while incomplete.
//
// The assembly state persists across calls: a frame split across two ProcessBus()
// polls continues where it left off instead of being consumed and discarded. Bytes
// are only "spent" once; garbage before a 0xAA sync byte is skipped. If a sender
// aborts mid-frame, the stale stage consumes following bytes until length/CRC checks
// fail and the machine falls back to RX_SYNC.
template <typename ReadByte>
int ReceivePacketFrame(PacketFrame *Data, ReadByte ReadByteCb)
{
    if (!Data) return 0;

    enum RxStage : uint8_t { RX_SYNC, RX_HEADER, RX_PAYLOAD };
    static uint8_t Stage = RX_SYNC;
    static uint16_t Got = 0; // bytes of the current stage stored so far

    for (;;)
    {
        uint8_t Byte = 0;
        if (!ReadByteCb(Byte))
            break; // no more bytes available right now

        switch (Stage)
        {
        case RX_SYNC:
            if (Byte == 0xAA)
            {
                Stage = RX_HEADER;
                Got = 0;
            }
            // else: inter-frame garbage, skip
            break;

        case RX_HEADER:
            ((uint8_t *)Data)[Got++] = Byte;
            if (Got < 12)
                break;

            // Header complete: payload_len is the payload byte count.
            // A corrupt length could claim up to 255 bytes, beyond the payload buffer,
            // so reject such frames instead of overflowing.
            if (PayloadBytes(*Data) > MAX_PAYLOAD_SIZE)
            {
                Stage = RX_SYNC;
                Got = 0;
                break;
            }

            Stage = RX_PAYLOAD;
            Got = 0;
            if (Data->PayloadLen == 0)
            {
                // Zero-payload frames finish here.
                Stage = RX_SYNC;
                int Total = RxValidateFrame(Data);
                if (Total > 0) return Total;
            }
            break;

        case RX_PAYLOAD:
            Data->Payload[Got++] = Byte;
            if (Got >= PayloadBytes(*Data))
            {
                Stage = RX_SYNC;
                Got = 0;
                int Total = RxValidateFrame(Data);
                if (Total > 0) return Total;
            }
            break;
        }
    }
    return 0; // incomplete: more bytes may arrive later
}