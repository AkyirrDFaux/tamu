// Host-side test for the one-shot receive CLAIM's discipline (Core/Functions/RxClaim.h).
//
// Card t_390f3d07 (split out of t_dc0bd752), the mechanism behind D3 / t_bcd2d41d. The claim is
// the one thing that decides whether the receiver is alive: RS485RxArm() trusts it (`if (Armed)
// return true`), so a claim that is true over a driver with no open transaction owns the receiver
// for good - no arm is attempted, no byte reaches the ring, every send fails its echo, and only a
// reset clears it. The rig showed the state (`rxtrans stuck=2` in ten minutes) with the driver
// idle when the watchdog released it and no non-EOF event at all (`partial=0`), which is the
// signature of the claim being written after a completion had already ended the transaction.
//
// This test scripts that interleaving on the real header:
//
//   driver idle -> arm -> the driver ends the transaction INSIDE the arm call -> no further
//   completion ever arrives
//
// and asserts the claim is NOT left armed and that the next arm really reaches the driver. On the
// pre-fix claim (written unconditionally after the driver was asked) those assertions fail; with
// the generation the header keeps now, they pass. The RED run is .pio/probe/rxclaim_red.sh.
//
// The model below is RSBus.h's three pieces, reduced to what the claim can see, and the source
// guards in run.sh hold the device to the same three calls (Completed in the ISR, Generation
// before uhci_receive, Claim after it, Release in the recovery) so the model cannot drift:
//
//   BusSim::IsrEof      OnUhciRx's EOF half - counts the completion and asks for the next arm;
//   BusSim::Arm         RS485RxArm  - the short-circuit, the generation, the claim, and the race
//                       branch that re-requests an arm (the task may have consumed the ISR's);
//   BusSim::TaskPass    RS485RxTask - one notified pass: clear the request, arm once.
//
// The driver is a fake whose DriverReceive() can run a completion inside the call, because that
// is exactly the window a real UHCI closes on a burst that was already on the wire when the arm
// was issued: uhci_receive() returns ESP_OK for a transaction that has already ended.

#include <cstdint>
#include <cstdio>

#include "Core/Functions/RxClaim.h"

#include "check.h"

struct BusSim
{
    RxReceiveClaim Claim;
    int ArmCalls = 0;           // times the driver was asked for a transaction
    int OpenTransactions = 0;   // transactions the fake driver has open (0 or 1)
    int Received = 0;           // bytes the ring was handed by the ISR
    int Races = 0;              // RSBus.h's RS485RxArmRaces
    bool Accept = true;         // false: the driver refuses (its previous transaction is closing)
    bool CompleteInsideCall = false; // the transaction ends inside uhci_receive()
    int InsideCallBytes = 0;    // bytes that burst carried
    bool NeedArm = false;       // RxNeedArm: the ISR sets it, the task clears it

    // --- OnUhciRx, the `totally_received` half (ISR context) --------------------------------
    void IsrEof(int Bytes)
    {
        OpenTransactions = 0;
        Claim.Completed();
        Received += Bytes;
        NeedArm = true;
    }

    // --- the driver, uhci_receive() ----------------------------------------------------------
    bool DriverReceive()
    {
        ArmCalls++;
        if (!Accept || OpenTransactions != 0)
            return false; // the driver refuses: its previous transaction is still open
        OpenTransactions = 1;
        if (CompleteInsideCall)
        {
            CompleteInsideCall = false;
            IsrEof(InsideCallBytes); // the transaction ends before the call returns
        }
        return true;
    }

    // --- RS485RxArm() -------------------------------------------------------------------------
    bool Arm()
    {
        if (Claim.IsArmed())
            return true; // the short-circuit that made a stale claim permanent
        const uint32_t Gen = Claim.Generation();
        if (DriverReceive())
        {
            if (Claim.Claim(Gen) == RxReceiveClaim::Outcome::EndedInsideCall)
            {
                Races++;
                // RSBus.h re-requests here: the re-arm task may already have consumed the ISR's
                // request while the provisional claim was up, and a claim nobody re-arms is the
                // stall this card is about.
                NeedArm = true;
                return false;
            }
            return true;
        }
        return false;
    }

    // --- RS485RxTask(), one notified pass -----------------------------------------------------
    void TaskPass()
    {
        if (!NeedArm)
            return;
        NeedArm = false;
        (void)Arm();
    }

    // The stalled state itself: a claim over a driver with nothing open.
    bool ClaimStandsOverNothing() const { return Claim.IsArmed() && OpenTransactions == 0; }

    // A burst arriving on the line. Only a transaction the driver holds can capture it; with
    // nothing armed the bytes sit in the UART's 128 B FIFO and never reach the ring.
    void LineBurst(int Bytes)
    {
        if (OpenTransactions != 0)
            IsrEof(Bytes);
    }
};

// THE REPRO. The interleaving the card names: idle driver, arm, the transaction ends inside the
// arm call, and no further completion ever arrives. Before the fix the claim is left standing
// over an idle driver and the answer that follows is lost; after it, the arm reports that nothing
// is held, the task re-arms, and the answer is received.
static void TestCompletionInsideTheArmCallLeavesNoStaleClaim()
{
    BusSim Sim;
    Sim.CompleteInsideCall = true;
    Sim.InsideCallBytes = 1; // a one-byte burst that had just closed

    CHECK(!Sim.Arm());                       // nothing is held: the transaction ended inside the call
    CHECK(!Sim.Claim.IsArmed());             // the ISR's clear was not over-written
    CHECK(!Sim.ClaimStandsOverNothing());    // the stalled state itself
    CHECK_EQ(Sim.OpenTransactions, 0);
    CHECK_EQ(Sim.Races, 1);                  // the interleaving is counted, not silent
    CHECK_EQ(Sim.Received, 1);               // the burst that ended the transaction was copied

    // The ISR asked for the next transaction; one task pass must reach the driver again.
    Sim.TaskPass();
    CHECK_EQ(Sim.ArmCalls, 2);
    CHECK(Sim.Claim.IsArmed());
    CHECK_EQ(Sim.OpenTransactions, 1);

    // And the receiver is alive: the answer to the frame this arm was for is captured.
    Sim.LineBurst(13);
    CHECK_EQ(Sim.Received, 14);
    CHECK(!Sim.Claim.IsArmed());
}

// The pre-fix shape, named so the consequence is measured and not only the flag: a stale claim
// short-circuits the next arm, so the driver is never asked again and the answer is lost. This is
// what RED shows; with the fix the same script loses nothing.
static void TestStaleClaimWouldLoseTheAnswer()
{
    // Script the stall by claiming without a transaction (what the over-written clear left), then
    // let the task arm: the short-circuit answers "armed" and the driver is never asked.
    BusSim Stalled;
    Stalled.Claim.Armed = true; // the stale claim, as the pre-fix store left it
    Stalled.TaskPass();
    CHECK_EQ(Stalled.ArmCalls, 0);           // the short-circuit: no arm was attempted
    CHECK(Stalled.ClaimStandsOverNothing()); // and the claim stands over nothing
    Stalled.LineBurst(13);
    CHECK_EQ(Stalled.Received, 0);           // the answer never reaches the ring

    // The same script after the interleaving is handled: the task arms and the bytes arrive.
    BusSim Sim;
    Sim.CompleteInsideCall = true;
    (void)Sim.Arm();
    Sim.TaskPass();
    Sim.LineBurst(13);
    CHECK_EQ(Sim.Received, 13);
}

// The ordinary path must not change: arm, the line goes idle, the transaction ends, the claim is
// cleared and the next arm is asked. Ordinary traffic must not count as a race.
static void TestOrdinaryArmAndCompletion()
{
    BusSim Sim;
    CHECK(Sim.Arm());
    CHECK(Sim.Claim.IsArmed());
    CHECK_EQ(Sim.OpenTransactions, 1);
    CHECK_EQ(Sim.ArmCalls, 1);

    Sim.IsrEof(13); // the answer's burst closes the transaction
    CHECK(!Sim.Claim.IsArmed());
    CHECK(Sim.NeedArm);
    CHECK_EQ(Sim.Received, 13);

    Sim.TaskPass();
    CHECK_EQ(Sim.ArmCalls, 2);
    CHECK(Sim.Claim.IsArmed());
    CHECK_EQ(Sim.Races, 0); // a completion after the claim returned is not a race
}

// A completion that lands after Claim() returned Held still ends the claim: the provisional store
// is not sticky.
static void TestLateCompletionEndsTheClaim()
{
    BusSim Sim;
    CHECK(Sim.Arm());
    CHECK(Sim.Claim.IsArmed());
    Sim.IsrEof(0);
    CHECK(!Sim.Claim.IsArmed());
    CHECK(!Sim.ClaimStandsOverNothing());
}

// A driver refusal leaves no claim, so the retry can arm.
static void TestDriverRefusalLeavesNoClaim()
{
    BusSim Sim;
    Sim.Accept = false;
    CHECK(!Sim.Arm());
    CHECK(!Sim.Claim.IsArmed());
    CHECK_EQ(Sim.OpenTransactions, 0);
    CHECK_EQ(Sim.Races, 0);

    Sim.Accept = true; // the previous transaction has finished closing
    CHECK(Sim.Arm());
    CHECK(Sim.Claim.IsArmed());
    CHECK_EQ(Sim.ArmCalls, 2);
}

// The card's second requirement: the claim must not survive a controller release. A release is
// RS485RxRecover()'s teardown; a claim that outlived it would short-circuit the re-arm that
// follows the rebuild, which is the same stall by another road.
static void TestReleaseClearsTheClaim()
{
    BusSim Sim;
    CHECK(Sim.Arm());
    CHECK(Sim.Claim.IsArmed());

    Sim.Claim.Release(); // the controller is being torn down
    Sim.OpenTransactions = 0;
    CHECK(!Sim.Claim.IsArmed());
    CHECK(!Sim.ClaimStandsOverNothing());

    // The rebuilt receiver is armed by asking the driver, not by trusting the old claim.
    Sim.NeedArm = false;
    CHECK(Sim.Arm());
    CHECK_EQ(Sim.ArmCalls, 2);
    CHECK(Sim.Claim.IsArmed());
}

// The re-arm request must survive the task consuming the ISR's notification while the arm call is
// still deciding. The task runs at a higher priority than every caller of RS485RxArm (6 against
// the main task's 5), so it preempts exactly here: it sees the claim the ISR cleared, arms a new
// transaction, and only then does the outer call discover that ITS transaction ended. The outer
// call must not believe it holds anything - and the direction it can be wrong in is the safe one:
// it clears the claim (never sets one), so the receiver is alive and a burst is still delivered;
// at worst one arm attempt is refused and counted, which is why the device re-requests an arm.
static void TestRearmRequestSurvivesTheTask()
{
    BusSim Sim;
    Sim.CompleteInsideCall = true;

    const uint32_t Gen = Sim.Claim.Generation();
    Sim.DriverReceive(); // the transaction ends inside the call, the ISR asks for the next one
    Sim.TaskPass();      // the task preempts and arms a real transaction
    CHECK_EQ(Sim.ArmCalls, 2);
    CHECK(Sim.Claim.IsArmed());
    CHECK_EQ(Sim.OpenTransactions, 1);

    // The outer call resumes and finds its own generation has moved: it claims nothing.
    CHECK(Sim.Claim.Claim(Gen) == RxReceiveClaim::Outcome::EndedInsideCall);
    CHECK(!Sim.Claim.IsArmed()); // cleared, not stranded: a claim that is false only costs an arm
    Sim.Races++;
    Sim.NeedArm = true; // RSBus.h's race branch: the request is made again

    Sim.TaskPass(); // it asks the driver, which refuses - a transaction IS open
    CHECK_EQ(Sim.ArmCalls, 3);
    CHECK_EQ(Sim.OpenTransactions, 1);
    CHECK(!Sim.ClaimStandsOverNothing());

    // The receiver was never dead: the open transaction takes the answer when it arrives.
    Sim.LineBurst(13);
    CHECK_EQ(Sim.Received, 13);
    CHECK(Sim.NeedArm); // and the ISR asks for the arm the send path could not make
}

// A claim made over an idle driver with no completion at all is genuinely held: silence is not a
// symptom. (The watchdog's predicate needs a claim AND a FIFO no transaction is taking; a quiet
// line leaves the FIFO empty, which is why an idle bus can never trip it.)
static void TestArmOverAnIdleDriverIsHeld()
{
    BusSim Sim;
    CHECK(Sim.Arm());
    CHECK(Sim.Claim.IsArmed());
    CHECK(!Sim.ClaimStandsOverNothing()); // a transaction IS open
    Sim.TaskPass();                       // nothing asked for
    CHECK_EQ(Sim.ArmCalls, 1);
}

int main()
{
    TestCompletionInsideTheArmCallLeavesNoStaleClaim();
    TestStaleClaimWouldLoseTheAnswer();
    TestOrdinaryArmAndCompletion();
    TestLateCompletionEndsTheClaim();
    TestDriverRefusalLeavesNoClaim();
    TestReleaseClearsTheClaim();
    TestRearmRequestSurvivesTheTask();
    TestArmOverAnIdleDriverIsHeld();

    std::printf("rx_claim: %d checks, %d failure(s)\n", checks, failures);
    return failures ? 1 : 0;
}
