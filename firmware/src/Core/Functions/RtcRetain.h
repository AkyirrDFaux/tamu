#pragma once

// Where the core's retained RTC record lives, and why it is not at the bottom of RTC memory
// (card t_a7157fbc).
//
// THE DEFECT THIS FIXES. Every reset on this unit goes ROM -> factory image (the updater) -> app,
// because the upload leaves `otadata` blank and the ROM then defaults to the factory partition. The
// updater LOADS its own zero-initialised RTC data on every boot: `.rtc.force_slow` is
// `s_sleep_sub_mode_ref_cnt` from ESP-IDF's sleep modes, 0x24 B of zeros at 0x50000000. The app's
// retained record used to live in `.rtc_noinit`, which the IDF linker script (sections.ld) places
// at the START of RTC memory - 0x50000000 - so the updater's load wiped the boot record and the
// RS-485 self-restart count on every single reset. Measured 2026-12-02 (card t_0ad9537d):
//
//   factory  .pio/build/Tamu_bootloader/firmware.elf  .rtc.force_slow  0x50000000..0x50000024
//   app      .pio/build/Tamu_v2.0A/firmware.elf       .rtc_noinit      0x50000000..0x5000002C
//   console  `RESET: boot 1: sw; prev ? at -, up 0 ms` on every reset, and `restart=` never
//            accumulates - there is nothing left to adopt on the next boot.
//
// WHY NOT MOVE THE WIPE. The other half - making the updater stop loading that section - is a
// factory-partition flash, which is a separate card (t_08104512) and not authorised here. The app
// can fix its side alone: keep its record OUT of every window either image loads.
//
// THE MECHANISM. `.rtc_noinit` is the right section (NOLOAD: the startup code neither loads nor
// zeroes it, so its contents survive a reset) - it only has to be moved off the bottom of the RTC
// region. [env:Tamu_v2_0A] passes `-Wl,--section-start=.rtc_noinit=0x50001000`, which pins that
// output section 4 KiB into the 8 KiB RTC region: above the bottom window both images load (the
// updater's `.rtc.force_slow` 0x50000000..0x50000024, and the app's own, which follows .rtc_noinit)
// and below the reserved tail (0x50001FE8..0x50002000: rtc_timer + bootloader retain words). The
// record - ResetTraceRtc (32 B) plus the three RS-485 latch words (12 B) - is 44 B, so the app's own
// `.rtc.force_slow` moves up to 0x5000102C and nothing writes 0x50001000..0x5000102C but the code
// below.
//
// The pin is an ld option on an EXISTING output section rather than a linker fragment on purpose:
// an extra `-Wl,-T,<fragment>` makes ld process the framework's memory.ld after sections.ld, and
// every RTC region name then comes back "not declared" (measured).
//
// THE GUARD. firmware/test/native/rtc_window_guard.py reads BOTH built ELFs and refuses any
// intersection between the app's `.rtc_noinit` and a loaded RTC section of either image, and pins
// the address and the record's size, so a later rebuild of the app or of the factory cannot
// re-introduce the overlap without failing `bash firmware/test/native/run.sh`.
//
// WHAT MUST STAY TRUE. Only a power cycle (or a new image's first boot) clears the record - that is
// what makes `Boots` a count since the power was applied and `restart=` mean what it says. A reset
// of either kind (software, panic, watchdog, the updater hop) must leave it alone.
//
// Host-testable: the words are passed in by reference, so Core/Functions/RxLatch.h and
// Core/Functions/ResetTrace.h keep their arithmetic testable without an ESP-IDF header - this
// header only owns the placement.

#include <cstdint>

// The one address, named so the link flag, this header and the guard cannot drift apart.
#define TAMU_RTC_RETAIN_AT 0x50001000u
// The window above it that must stay empty: a record growing past this is measured, not assumed.
#define TAMU_RTC_RETAIN_MAX 0x100u
// The section the pin applies to (ld --section-start in [env:Tamu_v2_0A]).
#define TAMU_RTC_RETAIN_SECTION ".rtc_noinit"

#ifdef ESP_PLATFORM
// `used` keeps a record that only an out-of-line path writes from being dropped as unreferenced;
// `aligned(4)` keeps every word word-aligned, which the 32-bit stores into RTC memory rely on.
// The section is named here, not taken from esp_attr.h's RTC_NOINIT_ATTR: this pin is on
// `.rtc_noinit` specifically, so a change in that macro must not move the record silently.
#define TAMU_RTC_RETAIN_ATTR __attribute__((section(TAMU_RTC_RETAIN_SECTION), used, aligned(4)))
#else
// The host builds run the arithmetic only; there is no RTC memory to place anything in.
#define TAMU_RTC_RETAIN_ATTR
#endif
