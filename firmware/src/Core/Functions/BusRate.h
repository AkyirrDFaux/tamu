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

// The rate-derived constants, pinned per rate so a typo in RSBUS_BAUD cannot reach the bench. Each
// right-hand side is the arithmetic re-done by hand in STUDY-2mbaud.md's constant table.
static_assert(RSBUS_BAUD == 460800 || RSBUS_BAUD == 1000000 || RSBUS_BAUD == 2000000,
              "RSBUS_BAUD must be one of the three rates this tree's constants are pinned for");
static_assert(RS485_BYTE_TIME_US == (RSBUS_BAUD == 460800 ? 22 : RSBUS_BAUD == 1000000 ? 10 : 5),
              "one 8N1 byte: 10 bit times at the bus rate");
static_assert(RS485_FRAME_US == (RSBUS_BAUD == 460800 ? 2800 : RSBUS_BAUD == 1000000 ? 1290 : 645),
              "one longest frame: 129 bytes x 10 bit times at the bus rate");
