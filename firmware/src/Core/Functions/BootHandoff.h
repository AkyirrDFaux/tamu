#pragma once

// "The app asked for the bootloader" across one reset (card t_72842f84, Issues.md E93).
//
// The core's bootloader is the FACTORY IMAGE: a separate app that runs first on every reset and
// decides between serving an update and booting `ota_0` (Bootloader/BootDecision.h). The Device
// service's CID 4 ("enter bootloader") switches the boot partition to that factory app and
// resets, so the factory has to be told WHY it is running - and it may not read a persistent flag
// (owner rule, in force: "The bootloader should not read any persistent flags at all.").
//
// WHERE THE SIGNAL LIVES. Not in flash: that is the flag the rule forbids, and the leftover value
// was exactly what parked a healthy device in update mode for ever. Not in an `RTC_NOINIT_ATTR`
// variable either: the factory and the main app are two separately linked images, so the same
// static sits at a different address in each and the two could not agree on where to look. The
// contract has to be a FIXED address in the RTC domain that neither image's linker layout touches.
// `RTC_CNTL_STORE0_REG` is that address on the ESP32-C3: the ROM's own RTC map calls it "Reserved"
// (STORE1 = slow-clock calibration, STORE2/3 = boot time, STORE6 = the IDF reset-reason hint), the
// ROM image contains no reference to the address, and the 2nd-stage bootloader's sources write no
// STORE register at all.
//
// LIFECYCLE, and the one weakness, named (owner decision "option A - the volatile handoff",
// 2026-11-27):
//   1. the app writes the magic, switches the boot partition to `factory`, and resets;
//   2. the factory READS AND CLEARS it before deciding, so the request belongs to exactly one boot
//      and a later reset cannot replay it;
//   3. the value lives only in the RTC domain, so it dies with the power - a brownout between the
//      write and the factory's read reads as a cold boot and the enter is simply not honoured.
//      That is the accepted trade: a request nobody completed is better than a stored flag that can
//      park a healthy device in update mode for ever (the attempt counter that had to be removed).
//
// The word itself is host-testable (Requested), so the "one boot only" rule is pinned as a run of
// resets by firmware/test/native/updater_boot_test.cpp instead of only by reading this header;
// firmware/test/native/core_bootloader_guard.sh pins the wiring that cannot be linked on the host
// (the factory reads before it decides, the app writes only after the partition is selected).

#include <cstdint>

namespace BootHandoff
{
    // "BHOL". Neither 0 nor 0xFFFFFFFF: RTC memory is not initialised by the startup code, so a
    // freshly powered chip may hold either and neither may read as a request.
    constexpr uint32_t MAGIC = 0x42484F4Cu;

    // Does this RTC word mean "the app asked for the bootloader"?
    inline bool Requested(uint32_t Word) { return Word == MAGIC; }
}

// ---- the device side -------------------------------------------------------------------------
#ifdef ESP_PLATFORM
#include "soc/rtc_cntl_reg.h"
#include "soc/soc.h"

namespace BootHandoff
{
    // The app's half: publish the request. One register write - no flash, no NVS, nothing that can
    // survive the power. Called from DeviceEnterBootloaderJump, after the boot partition has been
    // switched to the factory image, so a failed switch cannot leave a request behind.
    inline void Request() { WRITE_PERI_REG(RTC_CNTL_STORE0_REG, MAGIC); }

    // The factory's half: read and CONSUME in one call. Clearing here - rather than after the
    // decision - is what makes "the boot after this one boots the app" true even if someone resets
    // from update mode a second later.
    inline bool Take()
    {
        if (!Requested(READ_PERI_REG(RTC_CNTL_STORE0_REG)))
            return false;
        WRITE_PERI_REG(RTC_CNTL_STORE0_REG, 0u);
        return true;
    }
}
#endif
