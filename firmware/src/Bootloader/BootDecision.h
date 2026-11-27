#pragma once

// Factory-image boot decision (Docs/Services/Bootloader.md): the "bootloader" is a factory
// app, so it runs on every reset and decides between "serve an update" and "start the main
// app". This header holds that decision and nothing else, so it can be executed on the host
// (firmware/test/native/updater_boot_test.cpp) instead of only being read.
//
// The decision uses ONLY what this boot can see for itself (owner rule, in force:
// "The bootloader should not read any persistent flags at all."):
//   - the button held at reset (physical presence, the update window's whole admission rule),
//   - whether the app asked for the bootloader before this reset (a value in the RTC domain that
//     the caller reads AND clears before calling here - Core/Functions/BootHandoff.h - so it is
//     this boot's observation and not a flag anybody stored),
//   - whether `ota_0` starts with the ESP image magic,
//   - whether the ROM bootloader has already rolled that slot back (otadata ABORTED/INVALID).
// Nothing is stored and read back. An attempt counter lived here before and had to go: a value
// left over from an earlier crashed boot parked a healthy device in update mode on every reset,
// which is exactly the symptom the owner hit twice.
//
// What that costs, stated so nobody re-adds a flag to paper over it: a VALID-looking image that
// crashes early boots again on the next reset, so it can reboot-loop instead of parking in update
// mode. The remaining nets are the button (works on every reset, because the factory image is
// re-armed by the app before it exits) and otadata's rollback state, which is the ROM
// bootloader's own record, not ours (CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE is set for the
// Tamu_v2_0A and Tamu_bootloader profiles).
//
// Deliberately device-free: no NVS, no flash, no GPIO. The caller reads the three inputs.

#include <cstdint>

namespace UpdaterBoot
{
    enum class Action : uint8_t
    {
        UpdateMode, // stay here: serve frames over USB and BLE
        BootApp     // select ota_0 and restart into the main app
    };

    struct Inputs
    {
        bool ButtonHeld;      // B1 (GPIO2, active low) is held at reset
        bool ImagePresent;    // ota_0's first byte is the ESP image magic 0xE9
        bool ImageRolledBack; // the bootloader rolled that slot back (otadata says ABORTED/INVALID)
        // The app asked for the bootloader before this reset (Core/Functions/BootHandoff.h). The
        // caller has already read AND cleared the RTC word, so this describes THIS boot only - a
        // later reset carries no request and boots the app again.
        bool AppRequested;
    };

    // The button is an unconditional override: it is the physical-presence proof the update
    // window is built on, and it has to work even while the app is healthy.
    inline Action Decide(const Inputs &In)
    {
        if (In.ButtonHeld)
            return Action::UpdateMode;
        // The app's own request (Device CID 4), honoured for one boot: the caller consumed the
        // handoff, so update mode cannot outlive the reset that asked for it.
        if (In.AppRequested)
            return Action::UpdateMode;
        // Nothing bootable in ota_0 (a factory-fresh device, or an update that never landed
        // an image at all): booting it would only reboot through here.
        if (!In.ImagePresent)
            return Action::UpdateMode;
        // The second-stage bootloader rolled the slot back because the image never confirmed
        // itself (it crashed before its otadata erase). Booting it again would repeat exactly
        // that. A new write pass clears the state.
        if (In.ImageRolledBack)
            return Action::UpdateMode;
        return Action::BootApp;
    }
}
