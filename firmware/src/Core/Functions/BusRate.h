#pragma once

// ---------------------------------------------------------------------------------------------
// The bus rate, and the wire constants derived from it - ONE symbol for the WHOLE bus: the core's
// UART, the DAS app's USART and the DAS bootloader's USART all read it.
//
//   460800   what both devices shipped with, and what Docs/RSBus and Packets.md fixes the bus at
//            ("460.8 kBaud"). Its DAS divisor is not exact: +0.160 % on the wire.
//   2000000  the exp/rsbus-2mbaud experiment: exact on both parts (48 MHz / 2 MHz = 24,
//            80 MHz / 2 MHz = 40), and the reason STUDY-2mbaud.md exists.
//
// One tree builds every rate; the baseline is a -D and needs no source edit:
//   pio run -e Tamu_v2_0A -e DAS_v0_1                                              (2 MBaud)
//   PLATFORMIO_BUILD_FLAGS=-DRSBUS_BAUD=460800 pio run -e Tamu_v2_0A -e DAS_v0_1   (baseline)
//
// THE BOOTLOADER MOVES WITH IT (owner ruling 2026-11-21). Pinning a node's bootloader at 460800
// would have meant a 2 MBaud core that cannot hear a node it must reflash. The price is that the
// core now speaks ONE rate: a core image can only reach nodes whose app AND bootloader were built
// for the same RSBUS_BAUD. The rollout is therefore all-nodes-at-once, and the recovery path is
// "re-flash the core to the rate the node speaks" (the core is always USB-reflashable). Restated
// and tested in STUDY-2mbaud.md, "Recovery path".
//
// This header is deliberately dependency-free and host-clean: the DAS BOOTLOADER includes it, and
// that image has 4 B of flash spare, so it must not pull Bus.h's assembler templates, keep ring or
// counters in behind it.
// ---------------------------------------------------------------------------------------------
#ifndef RSBUS_BAUD
#define RSBUS_BAUD 2000000
#endif

// A wire byte is 10 bit times (8N1), so one byte is 10e6/BAUD us: 21.7 at 460800 (which the shipped
// constant rounded to 22), 10 at 1 MBaud, 5 at 2 MBaud.
#define RS485_BYTE_TIME_US ((10000000u + (RSBUS_BAUD) / 2u) / (RSBUS_BAUD))

// One whole frame on the line: sync byte (1) + header (12) + the longest payload (116) = 129 bytes,
// rounded UP to whole microseconds so the shipped rate keeps the 2800 us the constant always had:
// 2800 at 460800, 1290 at 1 MBaud, 645 at 2 MBaud.
#define RS485_FRAME_US (((129u * 10000000u) + (RSBUS_BAUD) - 1u) / (RSBUS_BAUD))
// The same frame in whole milliseconds, rounded up: the retry backoff is expressed in ms because
// BOTH targets sleep in milliseconds (the core's scheduler sleeps a tick, the node's `Sleep()` is a
// SysTick ms wait), so a sub-millisecond figure could never be honoured by either.
#define RS485_FRAME_MS ((RS485_FRAME_US + 999) / 1000)

// A FLOOR under the CSMA silence window, in microseconds, and it deliberately does NOT scale with
// the rate. Three physical facts set it and none of them gets faster when the wire does:
//   * the transceiver's own driver-enable delay: SP3485EN t_PZH/t_PZL is ~1 us at worst case, so a
//     station that keys DE and starts sending immediately is early by that much;
//   * cable propagation: ~5 ns/m, i.e. 15 ns on a 3 m harness - negligible, but it is why the
//     figure is a floor rather than zero;
//   * a receiving node's ISR entry: a handful of clocks on the DAS (48 MHz) but up to a few us once
//     the RX-FIFO-to-ISR path and the UART's synchroniser are counted.
// 10 us covers all three with margin. At 2 MBaud the protocol's own 8-12 byte times are 40-60 us,
// already 4-6x the floor; at 5 MBaud they would be 16-24 us and the floor would start to bind.
#define RS485_SILENCE_FLOOR_US 10

// How much line SILENCE ends a UHCI receive transaction (`UART1.idle_conf.rx_idle_thrhd`, in bit
// times; the hardware's own frame-end signal for the DMA). It is NOT a frame constant: the
// transaction must outlast the gap between this core's frame and the target's answer, because a
// byte that arrives while the receiver has no transaction armed does not reach the ring at all
// (measured - see Devices/Tamu_v2.0A/RSBus.h SetupRS485 and STUDY-2mbaud.md §12).
//
// The gap is wall-clock (a CSMA silence window plus the target's build time), and it is the same
// number of MICROSECONDS at every rate - so in BIT TIMES it grows as the rate falls: 415 bits at
// 460800 is 900 us, while at 2 MBaud the same 900 us would be 1800 bits. The register field holds
// 10 bits, so the target is stated in microseconds and CLAMPED to the field: 415 bits (900 us) at
// 460800, which is ~2x the measured 420-470 us answer latency, and the field's maximum 1023 bits
// (511 us) at 2 MBaud.
// The price is that an answer is handed to the assembler one threshold after its last byte (it is
// still inside the same burst): measured +0.9 ms at 460800.
#define RS485_RX_IDLE_TARGET_US 900u
#define RS485_RX_IDLE_BITS_RAW (((RS485_RX_IDLE_TARGET_US * RSBUS_BAUD) + 999999u) / 1000000u)
#define RS485_RX_IDLE_BITS (RS485_RX_IDLE_BITS_RAW > 1023u ? 1023u : RS485_RX_IDLE_BITS_RAW)
static_assert(RS485_RX_IDLE_BITS > 0, "the receive transaction must stay open for at least one bit");
static_assert(RSBUS_BAUD != 460800 || RS485_RX_IDLE_BITS == 415,
              "900 us at 460800 baud is 415 bit times");

// The rate-derived constants, pinned per rate so a typo in RSBUS_BAUD cannot reach the bench. Each
// right-hand side is the arithmetic re-done by hand in STUDY-2mbaud.md's constant table.
static_assert(RSBUS_BAUD == 460800 || RSBUS_BAUD == 1000000 || RSBUS_BAUD == 2000000,
              "RSBUS_BAUD must be one of the three rates this tree's constants are pinned for");
static_assert(RS485_BYTE_TIME_US == (RSBUS_BAUD == 460800 ? 22 : RSBUS_BAUD == 1000000 ? 10 : 5),
              "one 8N1 byte: 10 bit times at the bus rate");
static_assert(RS485_FRAME_US == (RSBUS_BAUD == 460800 ? 2800 : RSBUS_BAUD == 1000000 ? 1290 : 645),
              "one longest frame: 129 bytes x 10 bit times at the bus rate");
