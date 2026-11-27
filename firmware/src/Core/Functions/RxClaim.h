#pragma once

// The one-shot receive CLAIM's discipline, in one place the host can drive
// (firmware/test/native/rx_claim_test.cpp). The device half - the UHCI driver, the ISR and
// RS485RxTask - lives in Core/Devices/Tamu_v2.0A/RSBus.h, which owns one of these.
//
// Why it is a struct and not a boolean (card t_390f3d07, the mechanism behind D3 / t_bcd2d41d):
// the claim used to be a bare `static volatile bool RxArmed` written AFTER uhci_receive()
// returned:
//
//     if (uhci_receive(...) == ESP_OK)
//     {
//         RxArmed = true;      // RSBus.h, pre-fix: written after the driver was asked
//         return true;
//     }
//
// The driver can end the transaction INSIDE that call: a burst already on the wire whose idle EOF
// is serviced before the call returns. OnUhciRx then clears the claim and asks RxArmTask for the
// next transaction - and the late store above over-writes that clear. From then on the claim
// stands over a driver with nothing open: RS485RxArm()'s `if (Armed) return true` answers "armed"
// for ever, no arm is ever attempted (rxarmfail stays 0), no byte reaches the ring, and the
// receiver is dead until a reset. The 20 ms watchdog of RSBus.h found it on the rig
// (`rxtrans stuck=2` in ten minutes) but could not remove the cause, because the cause is here.
//
// A completion count the ISR keeps is what makes the end of a transaction visible to the arm
// path. The claim is written provisionally and then verified against it: a completion that landed
// inside the driver call clears the claim and is reported as EndedInsideCall, so the caller can
// never believe it holds a receiver that has already ended.

#include <cstdint>

struct RxReceiveClaim
{
    enum class Outcome : uint8_t
    {
        Held,           // the driver accepted the transaction and no completion has ended it
        EndedInsideCall // it ended inside the driver call: nothing is armed, and the ISR asked for
                        // the next transaction already
    };

    // True iff a transaction this layer armed through Claim() is still open. Written by the arm
    // path (provisionally, then corrected) and cleared by the ISR's Completed() and by Release().
    volatile bool Armed = false;
    // Incremented by the ISR once per transaction that ended with an EOF. Only this count says
    // whether a transaction armed at a given generation has already ended.
    volatile uint32_t Completions = 0;

    inline bool IsArmed() const { return Armed; }

    // ISR side (OnUhciRx, `totally_received`): the transaction ended and the burst was copied.
    // Counting it is what disarms the claim - there is nothing else to clear.
    inline void Completed()
    {
        Completions = Completions + 1;
        Armed = false;
    }

    // Task side, taken immediately BEFORE the driver is asked, so the claim below can say which
    // transaction it is a claim for.
    inline uint32_t Generation() const { return Completions; }

    // Task side, once uhci_receive() has returned ESP_OK (the transaction exists).
    inline Outcome Claim(uint32_t Generation)
    {
        // The claim is written BEFORE it is verified, and both accesses are volatile, so the order
        // written here is the order the core sees. That covers the whole window without a critical
        // section, whichever side of the store the ISR lands on:
        //   - it ended the transaction before the store: its clear is over-written by this store,
        //     and the comparison below catches it (Completions has moved) and clears it again;
        //   - it ends the transaction between the store and the comparison: the comparison catches
        //     it;
        //   - it ends it after the comparison: its clear lands after this store, so it stands.
        // A completion can therefore never be out-voted by this claim.
        Armed = true;
        if (Completions != Generation)
        {
            Armed = false;
            return Outcome::EndedInsideCall;
        }
        return Outcome::Held;
    }

    // The controller is being torn down (RS485RxRecover). A claim must not survive a release: the
    // driver has no transaction afterwards, so a claim that did would short-circuit the next arm.
    inline void Release() { Armed = false; }
};
