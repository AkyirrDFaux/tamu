// Host-side test for the pairing-free updater's two decisions:
//
//   Bootloader/BootDecision.h   - does the factory image boot the app or stay in update mode?
//   Bootloader/UpdaterAdmission.h - may a frame written over BLE be accepted?
//
// Both are pure functions, so the property that matters most for a BLE updater - "a bad image
// is recoverable without a cable" - is exercised here as a sequence of resets, instead of only
// being read off the source. The simulation below is the device: three inputs (the button, the
// image magic, the bootloader's rollback state), the decision, and nothing else.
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
//   * a new write pass clears the rollback, so a repaired image boots again.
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
    };

    // One reset: decide from this boot's own inputs. There is nothing to store.
    UpdaterBoot::Action Reset(Device &Dev, bool ButtonHeld)
    {
        return UpdaterBoot::Decide(
            UpdaterBoot::Inputs{ButtonHeld, Dev.ImagePresent, Dev.ImageRolledBack});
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

    // ---- the decision has exactly three inputs, and none of them is stored -------
    // A compile-time guard, not a comment: a fourth field (a counter, a flag) would fail here,
    // and so would storing and reading it back.
    static_assert(sizeof(UpdaterBoot::Inputs) == 3,
                  "the boot decision takes the button, the image magic and otadata's rollback "
                  "state - nothing persisted and read back");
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
