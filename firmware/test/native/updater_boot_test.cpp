// Host-side test for the pairing-free updater's two decisions:
//
//   Bootloader/BootDecision.h   - does the factory image boot the app or stay in update mode?
//   Bootloader/UpdaterAdmission.h - may a frame written over BLE be accepted?
//
// Both are pure functions, so the property that matters most for a BLE updater - "a bad image
// is recoverable without a cable" - is exercised here as a sequence of resets, instead of only
// being read off the source. The simulation below is the device: four inputs (the button, the
// image magic, the bootloader's rollback state, and the app's own pre-reset request), the
// decision, and nothing else.
//
// There is deliberately NO stored attempt counter: the owner's rule is "The bootloader should not
// read any persistent flags at all.", and a counter left over from an earlier crashed boot parked
// a healthy device in update mode on every reset. So `struct Device` holds no stored value at all,
// and `Reset` only feeds what this boot can see.
//
// What a run through this file proves:
//   * a device with no image never tries to boot one;
//   * a good app boots, on every reset, for ever (nothing is spent, so nothing can run out);
//   * an image the ROM bootloader rolled back is refused, and stays refused across resets;
//   * the button is an override that works regardless of the image;
//   * a new write pass clears the rollback, so a repaired image boots again;
//   * the app's "enter bootloader" request is honoured for exactly the boot that follows it and is
//     then gone (the RTC word is consumed, and does not survive a power loss).
//
// And the property that is knowingly LOST with the counter gone (stated so it is not "fixed" by
// re-adding a flag): a valid-magic image that keeps crashing early is booted again on every reset,
// i.e. it can reboot-loop instead of parking in update mode. What is left is the button (B1, works
// on every reset because the factory image is re-armed before the app runs) and otadata's rollback
// state, which is the ROM bootloader's record and not something we persist and read back.

#include <cstdint>
#include <cstdio>

#include "Bootloader/BootDecision.h"
#include "Bootloader/UpdaterAdmission.h"
#include "Core/Functions/BootHandoff.h"

#include "check.h"

namespace
{
    // The device: what the factory image can see at reset. No stored counters.
    struct Device
    {
        bool ImagePresent;
        // The second-stage bootloader rolled the slot back (otadata says ABORTED). Cleared by a
        // new write pass, which is the only thing that makes the slot bootable again.
        bool ImageRolledBack = false;
        // The RTC word the factory reads at boot (Core/Functions/BootHandoff.h). It is NOT a
        // persisted flag: `Reset` consumes it exactly like the device's BootHandoff::Take does, so
        // a request covers one boot. A cold start leaves whatever the chip happens to hold, which
        // the tests model as 0 and as a never-written 0xFFFFFFFF.
        uint32_t HandoffWord = 0;
    };

    // One reset: decide from this boot's own inputs. There is nothing to store.
    UpdaterBoot::Action Reset(Device &Dev, bool ButtonHeld)
    {
        // Read AND clear, in that order - the device's Take() is one call for both, because a
        // request that outlived its boot would park the healthy app in update mode on every reset.
        const bool AppRequested = BootHandoff::Requested(Dev.HandoffWord);
        Dev.HandoffWord = 0;
        return UpdaterBoot::Decide(UpdaterBoot::Inputs{ButtonHeld, Dev.ImagePresent,
                                                       Dev.ImageRolledBack, AppRequested});
    }

    // A write pass starting at offset 0 - what the updater does before programming a new image.
    // CoreBootloader.cpp erases otadata on the same pass, so the rollback is forgotten and the
    // image about to be written is bootable.
    void UpdateStarts(Device &Dev) { Dev.ImageRolledBack = false; }
}

int main()
{
    // ---- a device with nothing in ota_0 (fresh factory flash) --------------------
    {
        Device Dev{false};
        for (int i = 0; i < 5; i++)
            CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::UpdateMode);
    }

    // ---- a good app: boots on every reset, and never "spends" anything -----------
    {
        Device Dev{true};
        for (int i = 0; i < 100; i++)
            CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::BootApp);
        // Nothing is written between resets, so there is no state that a crash could leave behind
        // and no state a reset count could exhaust: the same input gives the same answer.
    }

    // ---- an image the ROM bootloader rolled back ---------------------------------
    // This is the case a persisted counter used to be needed for: the app died before it could
    // prove itself. otadata says ABORTED, the ROM's own record, so the image is refused - and it
    // stays refused on every reset until a write pass clears the state.
    {
        Device Dev{true, true};
        for (int i = 0; i < 5; i++)
            CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::UpdateMode);
        // ... and the button still works (it is checked before anything else).
        CHECK_EQ(Reset(Dev, true), (int)UpdaterBoot::Action::UpdateMode);
    }

    // The rollback does not latch: a new write pass clears it, so the image that replaced the bad
    // one is booted.
    {
        Device Dev{true, true};
        CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::UpdateMode);
        UpdateStarts(Dev);
        CHECK(!Dev.ImageRolledBack);
        CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::BootApp);
    }

    // ---- the button: an override, whatever the slot says -------------------------
    {
        Device Dev{true};
        CHECK_EQ(Reset(Dev, true), (int)UpdaterBoot::Action::UpdateMode);
        // Released, the next reset boots - a press does not change what happens afterwards.
        CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::BootApp);
    }
    {
        Device Dev{true, true}; // rolled back AND pressed: update mode either way
        CHECK_EQ(Reset(Dev, true), (int)UpdaterBoot::Action::UpdateMode);
    }
    {
        Device Dev{false}; // no image AND pressed
        CHECK_EQ(Reset(Dev, true), (int)UpdaterBoot::Action::UpdateMode);
    }

    // ---- an image that vanishes under us (0xFF magic) is not booted --------------
    {
        Device Dev{false};
        CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::UpdateMode);
        Dev.ImagePresent = true;
        CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::BootApp);
    }

    // ---- the app's own "enter bootloader" request (Device CID 4) ------------------
    // The app publishes the request in the RTC domain, switches the boot partition to this factory
    // image and resets. It is honoured for exactly the boot that follows: the factory consumes the
    // word before deciding, so the next reset boots the app again even if nobody touched the
    // updater in between.
    {
        Device Dev{true};
        Dev.HandoffWord = BootHandoff::MAGIC; // what BootHandoff::Request writes
        CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::UpdateMode);
        // ... consumed: five more resets from update mode all boot the app.
        for (int i = 0; i < 5; i++)
            CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::BootApp);
    }

    // A request is honoured regardless of the image state - it is not a repair.
    {
        Device Dev{false}; // nothing in ota_0
        Dev.HandoffWord = BootHandoff::MAGIC;
        CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::UpdateMode);
    }
    {
        Device Dev{true, true}; // rolled back
        Dev.HandoffWord = BootHandoff::MAGIC;
        CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::UpdateMode);
    }

    // ... and the button is still checked first: held + request is update mode too, and it is the
    // button that keeps it there on the NEXT reset (the request is gone by then).
    {
        Device Dev{true};
        Dev.HandoffWord = BootHandoff::MAGIC;
        CHECK_EQ(Reset(Dev, true), (int)UpdaterBoot::Action::UpdateMode);
        CHECK_EQ(Reset(Dev, true), (int)UpdaterBoot::Action::UpdateMode);
        CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::BootApp);
    }

    // A power loss between the request and the factory's read loses the request: the RTC domain
    // dies with the rail, so the boot after a brownout is a cold boot and boots the app. This is
    // the stated weakness of the volatile handoff, pinned so it is a known limit and not a
    // surprise. Both possible cold-start contents are covered: zeros and 0xFFFFFFFF.
    {
        Device Dev{true};
        Dev.HandoffWord = 0;
        CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::BootApp);
        Dev.HandoffWord = 0xFFFFFFFFu;
        CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::BootApp);
        // A corrupted / other-register value is not a request either, and it is cleared on read.
        Dev.HandoffWord = BootHandoff::MAGIC ^ 1u;
        CHECK_EQ(Reset(Dev, false), (int)UpdaterBoot::Action::BootApp);
        CHECK_EQ(Dev.HandoffWord, 0u);
    }

    // The magic itself: neither value a fresh RTC domain can hold may read as a request.
    CHECK(BootHandoff::Requested(BootHandoff::MAGIC));
    CHECK(!BootHandoff::Requested(0));
    CHECK(!BootHandoff::Requested(0xFFFFFFFFu));
    CHECK(BootHandoff::MAGIC != 0u && BootHandoff::MAGIC != 0xFFFFFFFFu);

    // ---- the decision has exactly four inputs, and none of them is stored --------
    // A compile-time guard, not a comment: a fifth field (a counter, a flag) would fail here. The
    // fourth is the app's request, and it is a value this boot reads and consumes - not something
    // the bootloader stores and reads back (the owner's rule).
    static_assert(sizeof(UpdaterBoot::Inputs) == 4,
                  "the boot decision takes the button, the image magic, otadata's rollback state "
                  "and the app's consumed request - nothing persisted and read back");
    CHECK_EQ((int)UpdaterBoot::Action::UpdateMode, 0);
    CHECK_EQ((int)UpdaterBoot::Action::BootApp, 1);

    // ---- the update window ------------------------------------------------------
    // 0xFFFFFFFF is an unlimited window: open at the moment it opens, still open a day later, and
    // open even for a device whose window was never opened (End == 0).
    CHECK_EQ(UpdaterAdmission::WINDOW_MS, 0xFFFFFFFFu);
    {
        const uint32_t T0 = 5000;
        const uint32_t End = UpdaterAdmission::WindowEnd(T0);
        CHECK(UpdaterAdmission::WindowOpen(T0, End));
        CHECK(UpdaterAdmission::WindowOpen(T0 + 299999, End));
        CHECK(UpdaterAdmission::WindowOpen(T0 + 300000, End));
        CHECK(UpdaterAdmission::WindowOpen(T0 + 86400000u, End)); // a day later
        CHECK(UpdaterAdmission::WindowOpen(T0, 0));               // no window ever opened
    }

    // The deadline arithmetic is still a signed difference, so if the window is ever bounded again
    // the comparison survives the uptime counter wrapping past 2^32 ms (49.7 days).
    {
        const uint32_t T0 = 0xFFFFFF00u; // 256 ms before the counter wraps
        const uint32_t End = UpdaterAdmission::WindowEnd(T0);
        CHECK(UpdaterAdmission::WindowOpen(T0, End));
        CHECK(UpdaterAdmission::WindowOpen(0x00001000u, End));
        CHECK(UpdaterAdmission::WindowOpen(0x00050000u, End));
    }

    // ---- write admission: the window AND a live link ------------------------------
    CHECK(UpdaterAdmission::WriteAllowed(true, true));
    CHECK(!UpdaterAdmission::WriteAllowed(true, false));  // no link: nothing to accept from
    CHECK(!UpdaterAdmission::WriteAllowed(false, true));  // window shut: a live link is refused
    CHECK(!UpdaterAdmission::WriteAllowed(false, false));

    // The unlimited window must not make the link test optional: a frame still needs a link.
    CHECK(!UpdaterAdmission::WriteAllowed(UpdaterAdmission::WindowOpen(0, 0), false));

    std::printf("%s: %d checks, %d failures\n", failures == 0 ? "PASS" : "FAIL", checks, failures);
    return failures == 0 ? 0 : 1;
}
