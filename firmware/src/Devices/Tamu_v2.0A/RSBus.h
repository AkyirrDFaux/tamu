#include "driver/uart.h"
#include "driver/uhci.h"      // UHCI + AHB GDMA receive/transmit (SOC_UHCI_SUPPORTED = 1 on the C3)
#include "soc/uart_struct.h" // UART1 register struct (wire-empty poll, see RS485TxWaitWireEmpty)
#include "esp_attr.h"        // RTC_NOINIT_ATTR: the self-restart count (card t_bcd2d41d)
#include "esp_system.h"      // esp_restart, the last self-recovery left when the driver latches
#include <string.h>
#include "Core/Functions/Bus.h"
#include "Core/Functions/RtcRetain.h" // TAMU_RTC_RETAIN_ATTR: where the retained words live
#include "Core/Functions/ResetTrace.h" // the boot's reset record: mark this path's own esp_restart
#include "Core/Functions/RxLatch.h" // the self-restart count's count/adopt rule (card t_0ad9537d)
#include "Core/Functions/RxClaim.h" // the one-shot receive claim's discipline (card t_390f3d07)
#include "Core/Functions/Bootloader.h" // Bootloader::ClassifyEchoByte: echo vs early reply vs collision

#define TXD_PIN (GPIO_NUM_21) // RS-485 transceiver TX (to DI)
#define RXD_PIN (GPIO_NUM_20) // RS-485 transceiver RX (from RO)
#define RS485_EN_PIN (GPIO_NUM_9)

// ---------------------------------------------------------------------------------------------
// Why the receive path is DMA (exp/rsbus-1mbaud-ring, extended for 2 MBaud)
//
// The WS2812 bit-bang (LED.h) holds portENTER_CRITICAL for 2.5-2.9 ms on every main-loop
// iteration - and, when the loop takes two windows in a row, up to the 8.0 ms worst case the
// probe measures. The RS-485 UART gets no interrupt service for that long. The hardware FIFO is
// 128 B of silicon (SOC_UART_FIFO_LEN) and cannot be enlarged: that is 2.78 ms of wire time at
// 460800 (13 B of slack against one 2.65 ms window) but 640 us at 1 MBaud and 320 us at 2 MBaud,
// where a fully-framed reply (129 B) is 1.29 ms / 0.645 ms. No interrupt-priority or
// FIFO-threshold change can fix that; the bytes have to leave the FIFO without the CPU.
//
// The ESP32-C3 has no UART-DMA API in the UART driver (no SOC_UART_SUPPORTS_DMA, no DMA flag on
// uart_driver_install), but it does have the UHCI peripheral driving an AHB GDMA channel in both
// directions (SOC_UHCI_SUPPORTED 1, SOC_UHCI_NUM 1UL). So:
//   * RX: uhci_receive() hands the peripheral a buffer; the DMA fills it whether or not
//     interrupts are enabled. The transaction ends on the UART idle EOF (10 bit times of line
//     silence), the ISR copies the burst into the software ring below and a high-priority task
//     re-arms the next transaction.
//   * TX: uhci_transmit() feeds the UART transmit FIFO from RAM, so the whole frame leaves in one
//     transaction with no CPU in the way and no gap between chunks, and the DE (RS485_EN) release
//     waits on the UART's own wire-empty state rather than on a FIFO-busy poll that DMA would
//     report empty too early.
// The UART driver is deliberately NOT installed: it would compete with UHCI for the RX stream.
// Everything below reads and writes through the ring/UHCI instead of uart_read_bytes and
// uart_write_bytes.
//
// SIZING (card t_25a57417). Two numbers decide these constants, and both are quoted from a rig
// measurement rather than estimated:
//   * the worst main-loop pass the probe has seen, 8.000 ms (System 3.0:3 MaxLoop, two LED
//     windows back to back) is 1600 B of wire at 2 MBaud. One DMA transaction must be able to
//     hold that, because the ISR that would re-arm between frames cannot run while the mask is
//     held: RSBUS_RX_TRANS is 2048 B = 10.24 ms at 2 MBaud (5.12 ms at 1 MBaud, 47 ms at 460800).
//   * the ring behind it must hold two whole transactions, so a burst that completes one while the
//     reader is behind is not dropped at the boundary: RSBUS_RX_RING is 4096 B.
// What the transaction buffer CANNOT cover is a second frame that starts after an idle-EOF while
// the mask is still held - that one is captured only by the 128 B FIFO. The overflow counter
// (RSBusRxOverruns, reported on the BUSGATE totals line) is what tells the two apart on the rig.
// ---------------------------------------------------------------------------------------------

// The software ring the ISR appends to. Must be a power of two (the indices wrap by a mask) and
// live in internal RAM.
#define RSBUS_RX_RING 4096
// One DMA transaction: larger than the 1600 B an 8 ms mask window contains at 2 MBaud, so a burst
// arrives in one piece and the ring is fed with one copy per burst.
#define RSBUS_RX_TRANS 2048
// Internal DMA memory for the RX pool: the driver's recommendation is at least twice the largest
// transaction, which is what double buffers a transaction that is still being copied.
#define RSBUS_RX_DMA_POOL 4096
// A whole longest frame is 129 B (0xAA + 12 header + 116 payload); the raw bootloader frame is
// shorter. 256 B leaves room and is what the TX transaction is allowed to be.
#define RSBUS_TX_TRANS 256
#define RSBUS_RX_TASK_STACK 2048
#define RSBUS_RX_TASK_PRIO 6 // above the application task (5), so a re-arm preempts it

static uint8_t RxDma[RSBUS_RX_TRANS] __attribute__((aligned(4)));
static uint8_t RxRing[RSBUS_RX_RING];
// Free-running indices: the ISR is the only writer of RxHead, the reader the only writer of
// RxTail, so no critical section is needed on this single-core part.
static volatile uint32_t RxHead = 0;
static volatile uint32_t RxTail = 0;
static volatile uint32_t RxOverflows = 0; // bytes dropped because the ring was full
// Times the DMA receive transaction could not be armed where it mattered (before a driver is keyed,
// for the answer behind the echo, or when the re-arm task ran). At 2 MBaud a 129-byte echo is 645 us
// of wire against a 128 B (640 us) FIFO, so an unarmed transaction loses the echo's tail and the
// send reports a collision the wire never had. BUSGATE totals line prints it as rxarmfail=.
uint32_t RS485RxArmFails = 0;
static volatile bool RxNeedArm = false;   // set by the ISR, cleared by the re-arm task

// ---------------------------------------------------------------------------------------------
// The receive transaction's claim, its stall, and the guard under it
//
// The UHCI receive is a ONE-SHOT hardware transaction: it ends on the line's idle EOF, the ISR
// copies the burst, counts its completion (which is what disarms the claim) and asks RS485RxTask
// to arm the next one. Whether the receiver is alive is therefore decided by that one claim and
// one task - not by the UART being enabled.
//
// THE MECHANISM (card t_390f3d07, the cause D3 was a symptom of): the claim used to be a bare
// boolean written AFTER uhci_receive() returned. The driver can end the transaction INSIDE that
// call - a burst already on the wire whose idle EOF is serviced before the call returns - and the
// ISR then clears the claim and asks for the next arm; the late store over-wrote that clear. From
// then on the claim stood over a driver with nothing open: this file's RS485RxArm() short-
// circuited on it (`if (Armed) return true`), so no arm was ever attempted (rxarmfail stayed 0),
// no byte reached the ring, and every send failed its echo. A Transmit path that calls
// RS485RxArm() only made it worse by believing the receiver was armed.
//
// Measured on the rig (t_bcd2d41d): the watchdog below caught the state twice in ten minutes
// (`rxtrans stuck=2`), and each recovery released the controller with ESP_OK - which the driver
// only does while its receive state machine is in ENABLE, i.e. with NO transaction open. So the
// driver was idle and the CLAIM was the thing that was wrong. `rxtrans partial=0` for the whole
// run rules out the driver's abnormal non-EOF ending, the other way a transaction can end.
//
// THE FIX: the claim is Core/Functions/RxClaim.h, where the host test can drive it. A completion
// count the ISR keeps is taken BEFORE the driver is asked and the claim is written provisionally
// and verified against it after the call, so a completion that landed inside the call clears the
// claim instead of being over-written. RS485RxArm() then reports that it holds nothing (it does
// not loop: a caller that is refused an arm is honest and counted, and the ISR has already asked
// the task), and it re-requests the arm because the task may have consumed that request while the
// call was in flight. The claim can no longer be true over an idle driver.
//
// THE GUARD stays: the driver has a second ending this layer cannot repair. An event with
// `totally_received == false` is either a descriptor that filled (the transaction continues into
// the next descriptor - nothing to do) or a receive error that leaves rx_fsm in RUN with the
// channel stopped; the driver does not tell the two apart, and in the second case uhci_receive()
// and uhci_del_controller() both refuse for good. None was measured here (partial=0 in every
// acceptance run), but it cannot be ruled out from this file, so the watchdog covers it: a claim
// that is armed AND whose UART RX FIFO holds bytes no transaction is taking for 20 ms is a receive
// nothing is serving (a live transaction drains the FIFO in microseconds; an idle line leaves it
// empty, so silence can never be mistaken for this state). Recovery rebuilds through the same
// construction the setup uses and counts both outcomes - `rxtrans stuck=` for the rebuild, and for
// the driver case, which refuses to release the controller, a counted self-restart kept in RTC
// memory (`rxtrans restart=`). A recovery nobody can count is not a fix.
//
// The watchdog can still be compiled OUT and the recovery forced, both for the bench: with
// RS485_NO_RX_WATCHDOG a stale claim is a receive no code path recovers from, and with
// RS485_INJECT_RX_STALL the recovery action runs once at a known poll.
#ifndef RS485_NO_RX_WATCHDOG
#define RS485_NO_RX_WATCHDOG 0
#endif
#ifndef RS485_INJECT_RX_STALL
#define RS485_INJECT_RX_STALL 0 // polls between boot and the injected stall (0 = never)
#endif
#define RS485_RX_STUCK_US 20000        // a live transaction drains the FIFO in us, not ms
uint32_t RS485RxStuckRecovers = 0;     // the latch was found and the receiver rebuilt WITHOUT a restart
uint32_t RS485RxPartialEvents = 0;     // driver events that ended without an EOF
// Times a transaction ended inside the driver call - the interleaving above - and was therefore
// not claimed. Non-zero is the mechanism happening, not a fault: the arm re-requests the task and
// the receiver stays alive. It is the count that says the fix is being exercised on a rig.
uint32_t RS485RxArmRaces = 0;
static int64_t RS485RxStuckSinceUs = 0;

// How many times this core had to restart itself to get its receiver back (D3). RTC memory is not
// cleared by esp_restart(), so the count survives the recovery and is printed by every later
// BUSGATE dump - a recovery you cannot count is a recovery nobody will notice. Only a power cycle
// (or a new image) clears it, which is what makes `restart=` in a dump mean what it says.
//
// The words are in `.rtc_noinit` (TAMU_RTC_RETAIN_ATTR, Core/Functions/RtcRetain.h), pinned at
// 0x50001000 by -Wl,--section-start in [env:Tamu_v2_0A] - moved off the START of RTC memory, where
// the factory image loads its own zeros on every reset (card t_a7157fbc). So their value on the
// first boot of an image is whatever the memory held - and the two operations on them are
// Core/Functions/RxLatch.h's (card t_0ad9537d): the count is believed only when CountMagic says this
// code wrote it, which is what stops the adopt path below reading a word nothing ever initialised.
TAMU_RTC_RETAIN_ATTR static uint32_t RS485RxLatchMagic;
TAMU_RTC_RETAIN_ATTR static uint32_t RS485RxLatchCount;
TAMU_RTC_RETAIN_ATTR static uint32_t RS485RxLatchCountMagic;
uint32_t RS485RxRestarts = 0;

// ---------------------------------------------------------------------------------------------
// Bench diagnostic: what each DMA transaction actually carried (card t_bcee813b)
//
// The receive path can lose an answer in two ways that look identical on every counter above:
// the bytes never arrived (the reply was never transmitted, or the transceiver/line ate it), or
// they arrived and the assembler never made a frame of them (a missing sync byte, a truncated
// burst, a burst that never closed). `rxdestroyed`/`rxarmfail` are both 0 in the failing run, and
// the gate record's `rx=` is an aggregate over a 600 ms window that also carries the node's
// subscription pushes - so neither says which. This trace records EVERY burst the DMA delivered:
// its size, the bytes at its head, and how long after the last transmitted byte's DE release it
// closed. A ping's exchange is then readable as two bursts, 13 + 13, or as one, 13.
//
// Build with -DRS485_RX_TRACE=1 (bench only; 0 in every shipped image, where the compiler drops
// the whole thing). RS485RxTraceDump() is called by the BUSGATE drain once the link is quiet.
#ifndef RS485_RX_TRACE
#define RS485_RX_TRACE 0
#endif
#if RS485_RX_TRACE && defined(TYPE_CORE)
#define RS485_TRACE_BURSTS 32
struct Rs485TraceBurst
{
    uint16_t Size;   // bytes the transaction carried
    uint16_t Us;     // us from the last send's DE release to this burst closing (saturated)
    uint8_t HeadLen; // bytes recorded in Head (at most 12)
    uint8_t Err;     // the UART's raw error bits for this transaction (bit3 = frame error)
    uint8_t Head[12];
};
Rs485TraceBurst RS485RxBurstTrace[RS485_TRACE_BURSTS];
uint8_t RS485RxBurstNext = 0;
uint32_t RS485RxBurstTotal = 0;
int64_t RS485LastDeLowUs = 0;   // set where DE is released, in both send paths
uint16_t RS485LastTxLen = 0;    // bytes of the frame that last left the wire
// What the ASSEMBLER was handed, in order (the byte source's output, after the echo check has
// taken its own bytes). The difference between this and the burst trace above localises the loss:
// a frame whose sync byte is in the bursts but not here was eaten inside the core, and a frame
// whose sync byte is missing from BOTH never reached the receiver intact.
#define RS485_TRACE_ASM 128
uint8_t RS485AsmTrace[RS485_TRACE_ASM];
uint8_t RS485AsmTraceNext = 0;
uint32_t RS485AsmTraceTotal = 0;
// Every UART raw-interrupt bit seen since boot, OR-ed: `frm_err` (a frame the receiver refused as
// malformed), `glitch_det` (a glitch inside a start bit - the transceiver's own enable transition),
// `rxfifo_ovf` (the 128 B FIFO overflowed). This separates "a byte was mangled on the wire and the
// receiver dropped it" from "the byte never reached the UART at all".
uint32_t RS485RxIntRaw = 0;
uint32_t RS485RxFrmErrs = 0;      // count of frame-error events (one dropped byte each)
uint32_t RS485ArmGapMaxUs = 0;    // longest gap from a DE release to the receiver being armed
uint32_t RS485ArmGapLastUs = 0;   // the same for the most recent arm
// The FIRST burst after a DE release (the echo) and the SECOND (the reply): size and dt. That is
// the pair that says whether the reply was captured by the same transaction as the echo or by a
// fresh one, and how long after the arm the reply's first byte arrived.
uint16_t RS485FirstSize = 0, RS485FirstDt = 0, RS485SecondSize = 0, RS485SecondDt = 0;
uint8_t RS485BurstsSinceDe = 0;
// The window during which the receive path has NO DMA transaction armed, measured directly:
// stamped when a transaction closes (the ISR) and when the next arm succeeds. A byte that arrives
// inside this window is the one thing the 128 B FIFO cannot save if the UHCI pops it.
int64_t RS485RxCloseUs = 0;
uint32_t RS485UnarmedMaxUs = 0, RS485UnarmedLastUs = 0;
uint32_t RS485PrefifoMax = 0, RS485PrefifoSeen = 0; // FIFO bytes found at an arm (bench only)
#endif
// The receive's one-shot claim (Core/Functions/RxClaim.h). A transaction is armed iff this says
// so AND the driver still holds one; the ISR is what ends it, by counting the completion. The
// window between a completion and the next successful arm is the only time the UART FIFO (128 B)
// is the sole buffer, so the hand-off is kept as short as the API allows.
static RxReceiveClaim RxClaim;

static uhci_controller_handle_t BusUhci = nullptr;
static TaskHandle_t RxArmTask = nullptr;

// UHCI receive done callback (ISR). Copies the burst the DMA already captured into the ring,
// then asks the re-arm task to arm the next transaction - uhci_receive() cannot be called
// from here (the driver only returns its RX state machine to ENABLE after this returns).
static bool OnUhciRx(uhci_controller_handle_t, const uhci_rx_event_data_t *Event, void *)
{
#if RS485_RX_TRACE && defined(TYPE_CORE)
    uint32_t RawErr = 0;
    if (Event->flags.totally_received)
    {
        RawErr = UART1.int_raw.val & 0x0003FFFEu; /* everything but rx-full and tx-empty */
        RS485RxIntRaw |= RawErr;
        if (RawErr & (1u << 3)) /* frm_err: the receiver refused one byte of this burst */
            RS485RxFrmErrs = RS485RxFrmErrs + 1;
        if (RawErr != 0)
            UART1.int_clr.val = RawErr;
        RS485RxCloseUs = esp_timer_get_time();
    }
#endif
    if (Event->recv_size > 0) {
        uint32_t Head = RxHead;
        uint32_t Space = RSBUS_RX_RING - (Head - RxTail);
        uint32_t Copy = Event->recv_size;
        if (Copy > Space) {
            RxOverflows = RxOverflows + (Copy - Space); // reported by RSBusRxOverruns()
            Copy = Space;
        }
        for (uint32_t I = 0; I < Copy; I++)
            RxRing[(Head + I) & (RSBUS_RX_RING - 1)] = Event->data[I];
        RxHead = Head + Copy;
#if RS485_RX_TRACE && defined(TYPE_CORE)
        {
            // Only bursts that follow a transmitted frame are interesting: a burst whose `dt`
            // saturates is a stationary push arriving seconds after the last send (the node
            // publishes every ~2 s) and it would push the exchange out of the ring.
            const int64_t Dt = RS485LastDeLowUs == 0 ? -1 : esp_timer_get_time() - RS485LastDeLowUs;
            if (Dt >= 0 && Dt < 100000)
            {
                if (RS485BurstsSinceDe == 0)
                {
                    RS485FirstSize = (uint16_t)(Event->recv_size > 65535u ? 65535u : Event->recv_size);
                    RS485FirstDt = (uint16_t)(Dt > 65535 ? 65535 : Dt);
                }
                else if (RS485BurstsSinceDe == 1)
                {
                    RS485SecondSize = (uint16_t)(Event->recv_size > 65535u ? 65535u : Event->recv_size);
                    RS485SecondDt = (uint16_t)(Dt > 65535 ? 65535 : Dt);
                }
                RS485BurstsSinceDe++;

                Rs485TraceBurst &B = RS485RxBurstTrace[RS485RxBurstNext];
                RS485RxBurstNext = (uint8_t)((RS485RxBurstNext + 1) % RS485_TRACE_BURSTS);
                RS485RxBurstTotal = RS485RxBurstTotal + 1;
                B.Size = (uint16_t)(Event->recv_size > 65535u ? 65535u : Event->recv_size);
                B.Us = (uint16_t)(Dt > 65535 ? 65535 : Dt);
                B.Err = (uint8_t)(RawErr & 0xFFu);
                B.HeadLen = (uint8_t)(Copy > sizeof(B.Head) ? sizeof(B.Head) : Copy);
                for (uint8_t K = 0; K < B.HeadLen; K++)
                    B.Head[K] = Event->data[K];
            }
        }
#endif
    }
    if (Event->flags.totally_received) {
        // The transaction ended and the burst is copied: count the completion (which is what
        // disarms the claim - RxClaim.h) and ask for the next transaction. An arm call that this
        // lands inside can no longer claim a receiver that has already ended.
        RxClaim.Completed();
        RxNeedArm = true;
        BaseType_t Woke = pdFALSE;
        if (RxArmTask != nullptr)
            vTaskNotifyGiveFromISR(RxArmTask, &Woke);
        return Woke == pdTRUE;
    }
    // An event without an EOF is one of two things the driver does not tell apart: a descriptor
    // that filled before the line went idle (its transaction continues into the next descriptor -
    // nothing to do here) or the receive error that stops the driver's receive state machine for
    // good. It is counted, and RS485RxWatchdog() identifies the second case at the hardware
    // (a FIFO no transaction takes) instead of guessing from the event.
    RS485RxPartialEvents = RS485RxPartialEvents + 1;
    return false;
}

// Arms the next DMA transaction. A failure here is retried by the task on the next notification;
// a receiver the hardware has abandoned is the watchdog's case (RS485RxWatchdog below), not this
// one's. The UHCI driver refuses a
// receive while its previous transaction is still closing, so a failure is retried briefly (a
// few tens of microseconds) instead of being dropped - the FIFO only backs us for 128 B.
// Takes every byte the UART's own RX FIFO holds right now into the software ring.
//
// Why this is needed (card t_bcee813b): a byte that is in the FIFO when the DMA transaction is
// armed is NOT delivered to the ring by that transaction - measured at 460800, where a node's
// reply arrived 380 us after the arm and lost its leading sync byte without the UART reporting
// any framing or parity error. One lost leading byte is enough to make a whole frame
// unassemblable (0xAA is the only sync), which is what the "reply never came" expiries were.
// Draining first makes the arm start from an empty FIFO, so no received byte can be skipped.
static void RS485DrainRxFifo()
{
    uint32_t Count = UART1.status.rxfifo_cnt;
    if (Count == 0)
        return;
    if (Count > 128)
        Count = 128;
    uint32_t Head = RxHead;
    for (uint32_t I = 0; I < Count; I++)
    {
#if RS485_RX_TRACE && defined(TYPE_CORE)
        if (I == 0)
        {
            RS485PrefifoSeen = RS485PrefifoSeen + 1;
            if (Count > RS485PrefifoMax)
                RS485PrefifoMax = Count;
        }
#endif
        const uint8_t Byte = (uint8_t)UART1.ahb_fifo.val;
        RxRing[(Head + I) & (RSBUS_RX_RING - 1)] = Byte;
    }
    RxHead = Head + Count;
}

static bool RS485RxArm()
{
    if (RxClaim.IsArmed())
        return true;
    uint32_t Start = (uint32_t)esp_timer_get_time();
    for (;;)
    {
        // A byte already in the FIFO belongs to the ring, not to the transaction being started.
        RS485DrainRxFifo();
        // The generation is taken BEFORE the driver is asked: the claim written below says "this
        // transaction is armed for generation Gen", and if the driver ends it inside
        // uhci_receive() the ISR has moved that count on, so the claim below does not match and
        // reports a receiver it does not hold (RxClaim.h).
        const uint32_t Gen = RxClaim.Generation();
        if (uhci_receive(BusUhci, RxDma, sizeof(RxDma)) == ESP_OK)
        {
            if (RxClaim.Claim(Gen) == RxReceiveClaim::Outcome::EndedInsideCall)
            {
                // The transaction ended before this call could claim it - the exact interleaving
                // that used to leave the claim standing over an idle driver. Nothing is held, so
                // say so: the caller must not believe it has a receiver. The ISR has already
                // asked for the next transaction, but RxArmTask (a higher priority than every
                // caller of this function) may have run inside the call and consumed that
                // request, so it is made again here - a request nobody re-arms is the stall.
                RS485RxArmRaces = RS485RxArmRaces + 1;
                RxNeedArm = true;
                if (RxArmTask != nullptr)
                    xTaskNotifyGive(RxArmTask);
                return false;
            }
#if RS485_RX_TRACE && defined(TYPE_CORE)
            if (RS485LastDeLowUs != 0)
            {
                const int64_t Gap = esp_timer_get_time() - RS485LastDeLowUs;
                if (Gap >= 0 && Gap < 20000)
                {
                    RS485ArmGapLastUs = (uint32_t)Gap;
                    if (RS485ArmGapLastUs > RS485ArmGapMaxUs)
                        RS485ArmGapMaxUs = RS485ArmGapLastUs;
                }
            }
            // How long the receiver had no transaction at all before this arm.
            const int64_t Unarmed = RS485RxCloseUs == 0 ? -1 : esp_timer_get_time() - RS485RxCloseUs;
            if (Unarmed >= 0 && Unarmed < 100000)
            {
                RS485UnarmedLastUs = (uint32_t)Unarmed;
                if (RS485UnarmedLastUs > RS485UnarmedMaxUs)
                    RS485UnarmedMaxUs = RS485UnarmedLastUs;
            }
#endif
            return true;
        }
        if ((uint32_t)esp_timer_get_time() - Start >= 2000u) // 2 ms: the closing ISR must land
            return false;
        esp_rom_delay_us(10);
    }
}

// Arms the next DMA transaction. Kept off the ISR because the UHCI driver refuses a receive
// while its previous transaction is still closing; the FIFO backs us for 128 B (640 us at
// 1 MBaud, 320 us at 2 MBaud) so the hand-off has to be quick - hence a dedicated task at a
// higher priority than the application loop rather than a poll from it.
static void RS485RxTask(void *)
{
    for (;;)
    {
        ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
        if (!RxNeedArm)
            continue;
        RxNeedArm = false;
        if (!RS485RxArm())
            RS485RxArmFails = RS485RxArmFails + 1;
    }
}

// Creates the UHCI controller and its receive callbacks. Used by the setup and by the watchdog's
// recovery, so the two can never drift apart (a second, slightly different construction is how a
// recovered receiver ends up with a different EOF threshold than a booted one).
static bool RS485RxControllerStart()
{
    uhci_controller_config_t UhciConfig = {};
    UhciConfig.uart_port = UART_NUM_1;
    UhciConfig.tx_trans_queue_depth = 4;
    UhciConfig.max_transmit_size = RSBUS_TX_TRANS;
    UhciConfig.max_receive_internal_mem = RSBUS_RX_DMA_POOL;
    UhciConfig.dma_burst_size = 0;
    // One burst per EXCHANGE: the transaction ends on the UART's idle EOF (the threshold is
    // written below), so no transaction boundary can fall between this core's frame and the answer
    // to it (card t_bcee813b).
    UhciConfig.rx_eof_flags.idle_eof = 1;
    if (uhci_new_controller(&UhciConfig, &BusUhci) != ESP_OK)
    {
        BusUhci = nullptr;
        return false;
    }

    // How much line silence ends a receive transaction, in BIT TIMES (BusRate.h
    // RS485_RX_IDLE_BITS).
    UART1.idle_conf.rx_idle_thrhd = RS485_RX_IDLE_BITS;

    uhci_event_callbacks_t Callbacks = {};
    Callbacks.on_rx_trans_event = OnUhciRx;
    if (uhci_register_event_callbacks(BusUhci, &Callbacks, nullptr) != ESP_OK)
    {
        (void)uhci_del_controller(BusUhci);
        BusUhci = nullptr;
        return false;
    }
    return true;
}

// Clears a receive transaction the hardware has abandoned (see the watchdog block above): the
// controller is torn down and rebuilt, the bytes the UART still holds are moved into the ring
// first (they are older than anything a new transaction can capture), and the next transaction is
// armed. Every recovery is counted, so a receiver that keeps needing this is a number on the
// BUSGATE line, never a silent repair.
static void RS485RxRecover()
{
    RS485RxStuckSinceUs = 0;
    RxClaim.Release(); // a claim must not survive the controller it was made over
    RxNeedArm = false;
    // The controller can only be released while the driver's own receive state machine is back in
    // ENABLE. In the latched state it is not, and del_controller says so:
    //   "RX transaction is not finished, delete controller failed"  (uhci.c, ESP_ERR_INVALID_STATE)
    // so a rebuild from here succeeds only for a transaction that merely wedged for a moment.
    bool Released = (BusUhci == nullptr);
    if (BusUhci != nullptr)
        Released = (uhci_del_controller(BusUhci) == ESP_OK);
    if (Released)
    {
        BusUhci = nullptr;
        RS485DrainRxFifo();
        if (RS485RxControllerStart() && RS485RxArm())
        {
            RS485RxStuckRecovers = RS485RxStuckRecovers + 1;
            return;
        }
    }
    // The driver will not give the controller back, and nothing else in this layer can move its
    // receive state machine: the honest self-recovery left is a restart. It is counted in RTC
    // memory first, so every one of them is visible after the fact (card t_bcd2d41d: a stall must
    // no longer need a power cycle, and a restart nobody can count is not a fix).
    RS485RxRestarts = RxLatchOnRestart(RS485RxLatchMagic, RS485RxLatchCount, RS485RxLatchCountMagic);
    // The boot record's breadcrumb (Core/Functions/ResetTrace.h): the next boot reads
    // `reason=sw` with this site, which is how a recovery restart is told apart from every other
    // way the core can come back (card t_f77e3134). The RTC counter above stays as it is - it is
    // the BUSGATE dump's own account, and it is read by the dump, not by the boot.
    ResetTraceMark(RESET_TRACE_SITE_RX_RESTART, TimeFromBoot());
    esp_restart();
}

#if RS485_INJECT_RX_STALL && defined(TYPE_CORE)
// Bench switch (card t_bcd2d41d): after RS485_INJECT_RX_STALL receive polls, run the watchdog's
// recovery ONCE, without the latch. It exists to prove the recovery ACTION on the hardware - that
// tearing the UHCI down and starting it again inside a running main loop leaves a receiving bus -
// which is the half a source reading cannot establish. It does not fake the latch: the detector's
// own predicate is quoted in the comment above RS485RxWatchdog().
static uint32_t RS485InjectPolls = 0;
static bool RS485Injected = false;
#endif

// Looks for the latch at the hardware and clears it. Called from the receive poll (the same call
// that reads the ring), so it costs one register read when the receiver is healthy.
//
// The test is deliberately a hardware fact rather than a timeout on the line: `RxClaim.IsArmed()`
// is true when this file has a transaction the driver accepted and the ISR has not ended, and
// `UART1.status.rxfifo_cnt` is the peripheral's own count of the bytes it is holding. A live
// transaction drains that FIFO in microseconds; a dead one leaves the bytes there. An idle line is
// not this state - the FIFO is empty and the transaction simply waits - so silence can never be
// mistaken for the latch. This is the guard under the claim, not the claim's replacement: the
// interleaving that used to leave the claim standing (RxClaim.h) can no longer produce this state,
// and what is left for the guard is the driver's abnormal non-EOF ending, which shows up in
// `rxtrans partial=`.
static void RS485RxWatchdog()
{
#if RS485_NO_RX_WATCHDOG
    return; // bench control: the latch is left in place
#else
    if (!RxClaim.IsArmed() || UART1.status.rxfifo_cnt == 0)
    {
        RS485RxStuckSinceUs = 0;
        return;
    }
    const int64_t Now = esp_timer_get_time();
    if (RS485RxStuckSinceUs == 0)
    {
        RS485RxStuckSinceUs = Now;
        return;
    }
    if (Now - RS485RxStuckSinceUs >= RS485_RX_STUCK_US)
        RS485RxRecover();
#endif
}

// Bytes captured but not yet consumed.
static inline uint32_t RS485RxAvailable()
{
    return RxHead - RxTail;
}

// Pops one byte; false when the ring is empty (the byte-source contract of Bus.h).
static inline bool RS485RxReadByte(uint8_t &Byte)
{
    if (RxTail == RxHead)
        return false;
    Byte = RxRing[RxTail & (RSBUS_RX_RING - 1)];
    RxTail = RxTail + 1;
    return true;
}

// Reads up to Len bytes, waiting until TimeoutMs elapses (the old uart_read_bytes()).
//
// The wait is a tight poll, not a 1 ms sleep: this is the echo read inside a transmit, where one
// sleep per chunk would hold the DE line - and therefore the node's reply - for milliseconds
// after the frame's last bit. It does NOT tick the app link, exactly like the blocking
// uart_read_bytes() it replaces, which is why Bus.h budgets the echo windows as the send's only
// unserved stretch (RS485_ECHO_TIMEOUT_MS, measured by test/native/tx_stint_test.cpp).
static int RS485RxRead(uint8_t *Buf, size_t Len, uint32_t TimeoutMs)
{
    size_t Got = 0;
    const uint32_t Start = (uint32_t)esp_timer_get_time();
    while (Got < Len)
    {
        while (Got < Len && RS485RxReadByte(Buf[Got]))
            Got++;
        if (Got == Len)
            break;
        if ((uint32_t)esp_timer_get_time() - Start >= TimeoutMs * 1000u)
            break;
        esp_rom_delay_us(20);
    }
    return (int)Got;
}

// Bytes dropped because the RX ring was full (diagnostics; 0 in a healthy run). Reported on the
// BUSGATE totals line as rxringover=: the number that says a frame was lost INSIDE the core
// rather than on the wire.
uint32_t RSBusRxOverruns()
{
    return RxOverflows;
}

// Keeps the app link alive while a send blocks the main task: the silence wait, the echo windows,
// the tx-done wait and the retry backoff can together hold it for hundreds of ms, and the app is
// mid-transaction. This is the link-only half of AppInterface.Pump() - it moves queued reply bytes
// and ticks the radios, and deliberately dispatches NOTHING: a dispatch can start another bus
// transmit, and the send that is running owns the wire.
//
// Rate-limited to ~5 ms, which is about one main-loop pass, so a stall costs the link no more
// passes than normal running does (100 ticks in a 100 ms silence window would be 10x that).
static void RS485AppLinkTick()
{
#ifdef USE_APP_INTERFACE
    static int64_t LastUs = 0;
    const int64_t Now = esp_timer_get_time();
    if (LastUs != 0 && (Now - LastUs) < 5000)
        return;
    LastUs = Now;
    AppInterface.PumpLink();
#endif
}

// The driver's tx ring as this layer can see it: transactions submitted and not yet flushed back
// out. The driver's own count (`uhci_transmit`'s `num_trans_inflight`) is private to uhci.c, so this
// is the mirror: 1 in a healthy send, 2 while a descriptor an abandoned wait left is still there.
static uint32_t RS485TxRingDepth = 0;
static_assert(RS485_TICK_HZ == CONFIG_FREERTOS_HZ,
              "Bus.h rounds the tx-done slice to a whole tick with RS485_TICK_HZ: pin it to the RTOS");

// The TX drain's account (card t_f14c6aa5). Until this card the only trace of it was ESP_LOG lines
// from uhci.c, which could not say WHICH of these had happened - and at 100 Hz the first two were
// the same event, because `pdMS_TO_TICKS(2)` is zero ticks (Bus.h RS485TxDoneWaitMs):
//   RS485TxFlushTimeouts  flush polls that answered ESP_ERR_TIMEOUT - the driver's own
//                         `wait_all_tx_transaction_done` giving up on its completion queue. Since the
//                         slice is a whole tick this means the DESCRIPTOR did not come back inside a
//                         tick, not "the frame was still on the wire";
//   RS485TxFlushDepthMax  the highest tx ring depth sampled at such a poll (1 = the frame being sent,
//                         2+ = a descriptor an earlier abandoned wait still holds);
//   RS485TxStalls         the CALLER gave up: neither the flush poll nor the UART's wire-empty state
//                         settled inside RS485_TX_DONE_TIMEOUT_MS. A send that never finished - the
//                         raw path also counts it in RS485RawTxStalls (Device.h's own line).
// Printed on the BUSGATE totals dump (Core/Functions/AppInterface.h, `bus txdrain ...`).
uint32_t RS485TxFlushTimeouts = 0;
uint32_t RS485TxFlushDepthMax = 0;
uint32_t RS485TxStalls = 0;

// Waits until the LAST BIT is out of the wire. uhci_wait_all_tx_transaction_done() only means the
// DMA has handed every byte to the UART transmit FIFO - dropping RS485_EN there truncates the
// frame tail - so the wire-empty state is read straight out of the UART afterwards. Bounded by
// `TimeoutMs` (card t_5eb19a27): a FIFO that never drains used to spin here forever, holding the
// line and the main task with it. The spin ticks the app link, like every other blocking stretch
// of a send. The two phases, their counters and the ring-depth sample are Core/Functions/Bus.h
// (RS485TxDrainWait), where the host test drives them.
static bool RS485TxWaitWireEmpty(uint32_t TimeoutMs)
{
    const Rs485TxDrain Drain = RS485TxDrainWait(
        TimeoutMs,
        []() -> bool {
            // RS485_TX_DONE_WAIT_MS, never the raw slice: pdMS_TO_TICKS(2) is 0 ticks at 100 Hz, and
            // the driver then logs a "flush timeout" for a poll it was given no time for.
            return uhci_wait_all_tx_transaction_done(BusUhci, RS485_TX_DONE_WAIT_MS) == ESP_OK;
        },
        []() -> bool { return UART1.status.txfifo_cnt == 0 && UART1.fsm_status.st_utx_out == 0; },
        []() -> uint32_t { return RS485TxRingDepth; },
        []() -> uint32_t { return (uint32_t)esp_timer_get_time(); },
        []() { RS485AppLinkTick(); },
        []() {
            RS485AppLinkTick();
            esp_rom_delay_us(10);
        });

    RS485TxFlushTimeouts = RS485TxFlushTimeouts + Drain.Timeouts;
    if (Drain.DepthMax > RS485TxFlushDepthMax)
        RS485TxFlushDepthMax = Drain.DepthMax;
    if (Drain.Drained)
    {
        if (RS485TxRingDepth > 0)
            RS485TxRingDepth -= 1; // one descriptor came back
    }
    else
    {
        RS485TxStalls = RS485TxStalls + 1; // the send never finished: the caller gave up
    }
    return Drain.Drained;
}

// Drops the bus to a node's BOOTLOADER rate, or restores the app's.
//
// NOT USED on this branch, and kept out deliberately: the owner's ruling of 2026-11-21 is that the
// DAS bootloader moves with RSBUS_BAUD like everything else, so there is no second rate to drop to.
// The function below therefore only ever confirms the rate already in force. It stays because the
// alternative - a core that must be re-flashed to reach an un-migrated node - is a state this code
// has to be able to *name* if the rate ever has to be split again.
static constexpr bool RS485SingleRate = true;
static_assert(RS485SingleRate, "one rate for the whole bus: app, core and bootloader (Bus.h)");

// Queues one transmit transaction and returns once the DMA has taken it (it does NOT wait for the
// wire: the caller verifies the echo while the frame is still going out, and releases DE with
// RS485TxWaitWireEmpty). The buffer must stay valid until the send finished.
static bool RS485TxSubmit(const uint8_t *Data, size_t Len)
{
    if (uhci_transmit(BusUhci, const_cast<uint8_t *>(Data), Len) != ESP_OK)
        return false;
    RS485TxRingDepth += 1; // queued in the driver's tx ring; RS485TxWaitWireEmpty takes it back out
    return true;
}

// ---------------------------------------------------------------------------------------------
// Transmit stint (cards t_4c9c5fa8 / t_45490cbe)
//
// The bound and the waits it is made of live in Core/Functions/Bus.h, which is where the arithmetic
// can be measured on the host (test/native/tx_stint_test.cpp): ONE deadline for the whole send
// (RS485_TX_STINT_MS), echo/tx-done windows sized from the line (RS485_ECHO_TIMEOUT_MS,
// RS485_TX_DONE_TIMEOUT_MS), and a link tick inside every wait (RS485AppLinkTick below).
//
// Worst case on the device: RS485_TX_STINT_MS + the last attempt's non-wait work = 384 ms at
// 460800. The longest stretch the app link goes unserved inside that is one attempt's two echo
// windows plus the first tx-done poll (30 ms at 460800, 16 ms at 2 MBaud, back to back: ticking
// between the echoes would put a gap inside the frame).
// The measured maximum is on the device as RS485TxStintWorstMs (BUSGATE totals line, txstint=).
// ---------------------------------------------------------------------------------------------

// Configures UART1 as the RS-485 transceiver (TX/RX pins, baud rate, UHCI + DMA, enable pin).
void SetupRS485()
{
    uart_config_t UartConfig = {
        .baud_rate = RSBUS_BAUD,
        .data_bits = UART_DATA_8_BITS,
        .parity = UART_PARITY_DISABLE,
        .stop_bits = UART_STOP_BITS_1,
        .flow_ctrl = UART_HW_FLOWCTRL_DISABLE,
        .rx_flow_ctrl_thresh = 0,
        .source_clk = UART_SCLK_DEFAULT, // Explicitly set the clock source
        .flags = {},
    };

    // Check for errors in configuration
    ESP_ERROR_CHECK(uart_param_config(UART_NUM_1, &UartConfig));
    ESP_ERROR_CHECK(uart_set_pin(UART_NUM_1, TXD_PIN, RXD_PIN, UART_PIN_NO_CHANGE, UART_PIN_NO_CHANGE));

    // No uart_driver_install(): UHCI owns the RX stream (see the block comment above).
    // Adopt the restart count a previous life left in RTC memory (RS485RxLatchCount above). The
    // count is believed only when RxLatch's marker says its own code wrote it: `Magic` alone is not
    // validity, because the boot path sets it every boot (card t_0ad9537d - that is how a boot came
    // to print `restart=2507158452` from a word it had never written).
    RS485RxRestarts = RxLatchAdopt(RS485RxLatchMagic, RS485RxLatchCount, RS485RxLatchCountMagic);
    RS485RxLatchMagic = RXLATCH_MAGIC;

    // The controller, its callbacks and the EOF threshold: one construction, shared with the
    // watchdog's recovery (RS485RxControllerStart below). The threshold itself is derived in
    // BusRate.h (RS485_RX_IDLE_BITS): long enough to span the gap between our last bit and a
    // node's answer, so the answer is received by the transaction that was already running
    // (card t_bcee813b).
    ESP_ERROR_CHECK(RS485RxControllerStart() ? ESP_OK : ESP_FAIL);

    xTaskCreate(RS485RxTask, "rs485_rx", RSBUS_RX_TASK_STACK, nullptr, RSBUS_RX_TASK_PRIO, &RxArmTask);
    if (!RS485RxArm())
        ESP_LOGE("RS485", "UHCI receive could not be armed at setup");

    gpio_reset_pin(RS485_EN_PIN); // Ensure the pin is reset before setting direction
    gpio_set_direction(RS485_EN_PIN, GPIO_MODE_OUTPUT);
    gpio_set_level(RS485_EN_PIN, 0);
}

// ---------------------------------------------------------------------------------------------
// Received bytes that arrive while a transmit is waiting for the line (card t_4c9c5fa8)
//
// The silence wait has to read the UART - that is how it knows whether bytes are still coming -
// and the old version threw every byte it read into a 32-byte scratch array. That is how a node's
// reply died: the core decided to send while the answer was still on the wire, drained the answer
// while waiting for silence, and then reported the node as silent. Nothing counted it.
//
// The bytes go into a keep ring that ReceivePacket()'s byte source drains FIRST (its bytes are
// older than anything the DMA still holds, so frame order is preserved). Sizing is
// RS485_RX_KEEP_REQUIRED in Bus.h: the worst case across one transmit is TWO whole frames, because
// this send is a broadcast and two nodes in bootloader mode can both answer it (card t_5eb19a27,
// E82). 260 = 2 x 129 + 2 spacer bytes, so a second answer's head is never the byte that is lost.
#define RS485_RX_KEEP_BYTES 260
// A whole longest frame is 12 header + 116 payload + the 0xAA sync byte = 129, so TWO of them are
// the requirement above (258). The assert pins the arithmetic, not the number.
static_assert(RS485_RX_KEEP_BYTES >= RS485_RX_KEEP_REQUIRED,
              "the keep ring must hold the two whole frames one broadcast can provoke");
static BusRxKeepRing<RS485_RX_KEEP_BYTES> RxKeep;

// Longest single bus send since boot, ms (BUSGATE totals line prints it as txstint=).
uint32_t RS485TxStintWorstMs = 0;

// Takes every byte the DMA ring holds right now, keeps it for the assembler, and returns true when
// the line had activity (which restarts the silence window). A byte the keep ring cannot hold is
// dropped anyway - leaving it would corrupt the echo check below - and is counted in
// BusRxDestroyed.
static bool RS485KeepBufferedRx()
{
    bool Active = false;
    uint8_t Byte;
    while (RS485RxReadByte(Byte))
    {
        Active = true;
        AppBusRxBytes += 1; // BUSGATE per-transaction received-byte delta
        if (!RxKeep.Push(Byte))
        {
#ifdef TYPE_CORE
            BusRxDestroyed = BusRxDestroyed + 1; // the only way this path loses a byte
#endif
        }
        else
        {
#ifdef TYPE_CORE
            BusRxKept = BusRxKept + 1; // the byte that survived the transmit window
#endif
        }
    }
    return Active;
}

// Shared CSMA/CD silence wait (Core/Functions/Bus.h): it OBSERVES the line through
// RS485KeepBufferedRx, counts silence in esp_timer microseconds and sleeps 1 ms between polls (the
// Tamu has a scheduler, and that sleep ticks the app link). Because a busy line restarts the
// window, a reply that is still arriving makes the transmit WAIT for it - the reply ends, the line
// goes quiet, and only then does the frame go out, with the reply kept for the dispatcher.
static void RS485WaitForSilence(uint8_t Priority, uint32_t CapMs)
{
    RS485WaitForSilence(Priority,
        RS485KeepBufferedRx,
        [](void) -> uint32_t { return (uint32_t)esp_timer_get_time(); },
        [](void) { RS485AppLinkTick(); vTaskDelay(pdMS_TO_TICKS(1)); },
        CapMs);
}

// The retry backoff, in RS485_BACKOFF_SLICE_MS slices so the app link does not stop for it either
// (Bus.h RS485SleepTicking).
static void RS485BackoffSleep(uint32_t Ms)
{
    RS485SleepTicking(
        [](void) -> uint32_t { return (uint32_t)esp_timer_get_time(); },
        [](void) { RS485AppLinkTick(); },
        [](uint32_t SliceMs) { vTaskDelay(pdMS_TO_TICKS(SliceMs)); },
        Ms);
}

// Sends `Data` over the RS-485 bus with CSMA/CD collision avoidance. Per Docs/RSBus and Packets.md the
// sent data is verified WHILE sending: the frame's echo is compared as it returns, chunk by chunk,
// so a collision is diagnosed at the first byte that did not come back intact instead of after the
// whole frame. RS485_RETRIES attempts with random backoff, the whole stint bounded by
// RS485_TX_STINT_MS.
//
// What DMA changes: the frame leaves in ONE transaction (because a per-chunk transaction would put
// a gap of several byte times between chunks - 37 % of a 2 MBaud frame's wire time - as the CPU
// re-arms and reads the echo between them), so a collision detected here can no longer stop the
// queued remainder. The composition with the gate (BusGate.h) and the CSMA silence window is what
// makes that acceptable: a frame only starts on a silent line, and the retry costs one frame.
//
// The bus's ONE transmit primitive - SendAndVerifyPacket below wraps it with the transaction gate.
static bool RS485TransmitVerified(const PacketFrame &Data)
{
    // 1. A working copy, deliberately LOCAL: it frees the caller's frame as soon as we return,
    //    and it lets the CRC be finalised here (the input is const). It must not reuse the shared
    //    TxFrame, whose name it used to shadow.
    PacketFrame Work = Data;

    // 2. Finalize CRC (Calculated over all fields starting at flags)
    uint16_t CrcLen = 11 + PayloadBytes(Work);
    Work.Crc8 = Crc8(&Work.Flags, CrcLen);

    // 3. The wire burst is the 0xAA sync byte + the frame (header + payload, max 128). One
    //    buffer, because the DMA reads it in place for the whole transaction.
    size_t PacketSize = 12 + PayloadBytes(Work);
    static_assert(MAX_PAYLOAD_SIZE <= 116, "RSBus TX buffer assumes a 116-byte Payload");
    uint8_t TxBuffer[1 + 128];
    TxBuffer[0] = 0xAA;
    memcpy(TxBuffer + 1, &Work, PacketSize);
    const size_t TxLen = 1 + PacketSize;

    // The echo is compared against what left the wire, sync byte included, in CHUNK-sized pieces:
    // the size the per-chunk windows were always sized for (Bus.h) and the granularity at which a
    // mismatched byte is attributed.
    constexpr size_t CHUNK = 16;
    uint8_t RxChunk[CHUNK];

    const int64_t StintStart = esp_timer_get_time();
    for (int Attempt = 0; Attempt < RS485_RETRIES; Attempt++) {
        // One deadline for the whole send: a stuck or continuously busy bus costs this task the
        // stint, not three full attempts on top of it.
        const int64_t SpentMs = (esp_timer_get_time() - StintStart) / 1000;
        if (SpentMs >= RS485_TX_STINT_MS)
            break;
        const uint32_t LeftMs = (uint32_t)(RS485_TX_STINT_MS - SpentMs);

        // CSMA/CD: only transmit once the line has been silent. The wait KEEPS what it reads
        // (RxKeep), so a reply still arriving is waited out and handed to the assembler instead
        // of being drained into the bin.
        RS485WaitForSilence(Data.Priority,
                           LeftMs < RS485_SILENCE_TIMEOUT_MS ? LeftMs : RS485_SILENCE_TIMEOUT_MS);

        // Anything still in the DMA ring arrived in the last moments of the window. It is MOVED
        // into the keep ring, never flushed: flushing here is what removed the tail of a reply
        // whose head the wait had already drained, and it was the second half of the bug. Moving
        // it also gives the echo check below an empty ring, which is the only thing a flush was
        // ever needed for.
        (void)RS485KeepBufferedRx();

        // The echo has to be CAPTURED, so the receive transaction is armed BEFORE the driver is
        // keyed - and the arm is CHECKED: at 2 MBaud a 129-byte echo is 645 us of wire against a
        // 128 B (640 us) hardware FIFO, so an attempt that keys DE with no transaction armed loses
        // the echo's tail to the FIFO and reports a collision the wire never had. RS485RxArm()
        // retries while the previous transaction is closing; a refusal is this attempt's failure,
        // not a reason to send into an unarmed receiver.
        if (!RS485RxArm()) {
            RS485RxArmFails = RS485RxArmFails + 1;
            RS485BackoffSleep(RS485BackoffMs(DeviceStatus.ShortAddress, (uint8_t)Attempt, RawRand()));
            continue;
        }

        // Prepare bus for transmission
        gpio_set_level(RS485_EN_PIN, 1);

        // 4. One DMA transaction for the whole burst.
        bool Collided = false;
        size_t Verified = 0;
        const bool Submitted = RS485TxSubmit(TxBuffer, TxLen);

        // Release TX-enable as soon as the LAST BIT is out, before the echo is compared.
        //
        // The order matters (card t_bcee813b). The echo reaches the ring only when the DMA
        // transaction that captured it closes, and that transaction is deliberately held open
        // across the whole exchange (RS485_RX_IDLE_BITS) so that its boundary cannot fall inside
        // the answer. Waiting for the echo first would therefore hold DE for the answer's whole
        // latency and drive the line while the target is transmitting - the one thing a half-
        // duplex bus cannot tolerate. The echo is still compared byte for byte, just after DE is
        // released; a collision still costs this attempt and is retried within the stint, which is
        // what DMA already made true for the frame's remainder.
        const bool Drained = RS485TxWaitWireEmpty(RS485_TX_DONE_TIMEOUT_MS);
        gpio_set_level(RS485_EN_PIN, 0);

        for (size_t Off = 0; Submitted && !Collided && Off < TxLen; Off += CHUNK) {
            const size_t ChunkLen = (TxLen - Off < CHUNK) ? (TxLen - Off) : CHUNK;
            const int Got = RS485RxRead(RxChunk, ChunkLen, RS485_ECHO_TIMEOUT_MS);
            if (Got != (int)ChunkLen || memcmp(TxBuffer + Off, RxChunk, ChunkLen) != 0)
            {
                Collided = true;
                break;
            }
            Verified += ChunkLen;
        }
#if RS485_RX_TRACE && defined(TYPE_CORE)
        RS485LastDeLowUs = esp_timer_get_time();
        RS485LastTxLen = (uint16_t)(TxLen > 65535u ? 65535u : TxLen);
        RS485BurstsSinceDe = 0;
#endif

        // The reply follows the echo: never leave the DMA unarmed for it. A refusal here is a lost
        // ANSWER (not a lost echo) and is counted as one - the node answered on the wire and the
        // core had no transaction to receive it into.
        if (!RS485RxArm())
            RS485RxArmFails = RS485RxArmFails + 1;

        if (Submitted && Drained && !Collided && Verified == TxLen) {
            // NOTE: no ESP_LOG here - the log goes to the USB console, and in USB APP
            // mode that byte stream belongs to the attached app (text would corrupt it).
            const uint32_t StintMs = (uint32_t)((esp_timer_get_time() - StintStart) / 1000);
            if (StintMs > RS485TxStintWorstMs)
                RS485TxStintWorstMs = StintMs;
            return true;
        }

        // Collision or failed echo: back off. The delay is 2..33 ms - at least 0.7 frame - and is
        // the address PHASE XORed with a PRNG/attempt draw, so two nodes that are still in phase
        // separate by at least 1 ms on the first retry (the old `(RawRand() % 16) + 1` was under a
        // frame at the low end, its low 4 bits cycle with period 16, and the first replacement's
        // `(Addr * 5) & 7` group made every pair of addresses 8 apart draw the same delay).
        // Derivation and the kernel analysis: Core/Functions/Bus.h RS485BackoffMs.
        const uint32_t BackoffMs =
            RS485BackoffMs(DeviceStatus.ShortAddress, (uint8_t)Attempt, RawRand());
        if (!AppInterface.Connected) // diagnostics only when no app is attached to the console
        {
            ESP_LOGW("RS485", "Attempt %d failed (%s), backoff %lums", Attempt + 1,
                     !Submitted ? "not queued"
                                : (!Drained ? "tx not drained"
                                            : (Collided ? "collision" : "echo incomplete")),
                     (unsigned long)BackoffMs);
        }
        RS485BackoffSleep(BackoffMs);
    }

    const uint32_t StintMs = (uint32_t)((esp_timer_get_time() - StintStart) / 1000);
    if (StintMs > RS485TxStintWorstMs)
        RS485TxStintWorstMs = StintMs;
    if (!AppInterface.Connected)
    {
        ESP_LOGE("RS485", "Transmission failed after %d attempts", RS485_RETRIES);
    }
#ifdef TYPE_CORE
    // Every transmit that never got through, ours or the app's: the gate ring reports the app's
    // (AppInterface.h), and a core-origin frame's failure has no other trace at all.
    AppBusSendFails = AppBusSendFails + 1;
#endif
    return false;
}

// Puts one frame on the bus, under the transaction gate.
//
// The gate is asked HERE because this is the single door every outbound frame goes through: an
// app forward (AppInterface.Pump -> DispatchPacket -> here), a core-origin request (a subscription
// install/renewal, a script's foreign register access, a confirm-required value update - these
// used to call the transmit primitive directly, so nothing gated them), a reply the core owes a
// node, and the deferred frames themselves. With the gate at the door, an answered unicast takes
// the medium's one transaction slot (AppInterface.h AppBusGateOffer / BusGate.h) and everything
// else waits for that answer instead of colliding with it.
//
// A HELD frame reports true: it was accepted, not lost - AppBusDeferredDrain puts it on the wire
// as soon as the answer it was waiting behind lands.
bool SendAndVerifyPacket(const PacketFrame &Data)
{
#ifdef USE_APP_INTERFACE
    if (!AppBusGateOffer(Data))
        return true;
#endif
    if (RS485TransmitVerified(Data))
    {
#ifdef USE_APP_INTERFACE
        // The answer is owed from the moment the frame is out, not from before the CSMA wait.
        AppBusForwardSent();
#endif
        return true;
    }
#ifdef USE_APP_INTERFACE
    // Nothing went out, so the slot this frame opened is not owed an answer: release it now rather
    // than making the queue wait out the window for a frame that never left.
    AppBusForwardFinish();
#endif
    return false;
}

// While a Device bootloader passthrough is outstanding the Device service installs a sink here:
// the shared reader offers every byte to it first, so a raw 0xCA reply is stored for the
// passthrough instead of being discarded as non-0xAA noise by the packet assembler. One pass
// over the ring therefore serves both packet types. Null when nothing is expected, so the
// normal path is byte-for-byte unchanged.
//
// Declared before RS485SendRaw, which uses it: the node starts answering inside the raw send's
// own echo window (see the send below), and that start byte is handed straight to the sink so
// the reply is never lost between the send and the main loop.
bool (*BootloaderRxSink)(uint8_t Byte) = nullptr;

// What a raw send's echo window turned out to hold (card t_d9feed1d). One "collision" used to
// mean three different things, and the interesting one - the node answering inside the window -
// was the one that made read/write impossible. They are counted apart so a rig read-back can
// tell them apart without a rebuild (BLPT totals line, Core/Services/Device.h):
//   RawShortEcho   an echo byte never came inside the window: the line was held or the frame was
//                  cut short (a real failure);
//   RawCollisions  a byte that was neither our echo nor the node's start marker: another station
//                  was driving the line;
//   RawEarlyReplies the node answered before the echo window closed - the expected case for this
//                  protocol (it replies one silence window, ~704 us at 460800, after our last byte).
uint32_t RS485RawShortEcho = 0;
uint32_t RS485RawCollisions = 0;
uint32_t RS485RawEarlyReplies = 0;
// A raw send whose ATTEMPT did not survive its bounds (card t_5eb19a27, E83). These are the
// timeouts, and they are counted apart from "the node stayed silent" (Device.h `timeout=`, a
// request that left the core and got no reply): a send that never got its own frame out is NOT a
// node that failed to answer, and before this the two were the same FAIL to the app.
//   RawStintCuts  an attempt was refused because the send's one deadline (RS485_TX_STINT_MS) was
//                 already spent - a continuously busy or shorted line;
//   RawTxStalls   the last byte never left the UART inside RS485_TX_DONE_TIMEOUT_MS - the FIFO
//                 stopped draining, which used to spin here forever and hold the line.
uint32_t RS485RawStintCuts = 0;
uint32_t RS485RawTxStalls = 0;

// Raw bootloader send (Docs/Services/Bootloader.md): the frame is NOT a PacketFrame and
// carries no 0xAA sync, so normal nodes (which wait for 0xAA) ignore it while a bootloader
// waiting for 0xCA receives it. Same CSMA discipline as SendAndVerifyPacket, the same rule
// about received bytes: they are kept, never flushed - and now the same ONE deadline for the
// whole send (RS485_TX_STINT_MS, card t_5eb19a27/E83): every attempt is drawn from it, its silence
// window is clipped to what is left, and the release-to-RX spin is bounded by
// RS485_TX_DONE_TIMEOUT_MS instead of spinning until the FIFO drains. Worst case 383 ms
// (Bus.h's static_assert), against the ~460 ms of three unbounded attempt chains.
//
// The echo is read ONE BYTE AT A TIME and classified (Bootloader::ClassifyEchoByte), because a
// chunk-wide read cannot tell our echo from the reply that legitimately begins inside the same
// window: a node in bootloader answers one silence window after our last byte, so for read/write
// the reply's leading bytes land in the final chunk's echo read. The old code memcmp'd the whole
// chunk, threw the reply away with it and reported a collision.
bool RS485SendRaw(const uint8_t *Data, size_t Len)
{
    uint8_t RxByte;

    // One deadline for the whole raw send, exactly like the packet path (Bus.h): the passthrough's
    // own 1 s reply deadline is the app's bound, and three full attempt chains (~460 ms) were the
    // one send left on this bus that could outlast the stint without saying why.
    const int64_t StintStart = esp_timer_get_time();

    for (int Attempt = 0; Attempt < RS485_RETRIES; Attempt++) {
        // An attempt that would start after the deadline never runs, and the silence window is
        // clipped to what is left of it, so a busy or shorted line costs the stint, not three
        // attempts on top of it.
        const int64_t SpentMs = (esp_timer_get_time() - StintStart) / 1000;
        if (SpentMs >= RS485_TX_STINT_MS) {
            RS485RawStintCuts = RS485RawStintCuts + 1;
            break;
        }
        const uint32_t LeftMs = (uint32_t)(RS485_TX_STINT_MS - SpentMs);

        RS485WaitForSilence(0,
                           LeftMs < RS485_SILENCE_TIMEOUT_MS ? LeftMs : RS485_SILENCE_TIMEOUT_MS);
        (void)RS485KeepBufferedRx();
        // Checked, for the reason the packet path gives: at 2 MBaud the echo is longer than the
        // FIFO, so an unarmed transaction is a lost echo and a phantom collision.
        if (!RS485RxArm()) {
            RS485RxArmFails = RS485RxArmFails + 1;
            RS485BackoffSleep(RS485BackoffMs(DeviceStatus.ShortAddress, (uint8_t)Attempt, RawRand()));
            continue;
        }
        gpio_set_level(RS485_EN_PIN, 1);

        bool Collided = false;
        bool Answered = false;
        size_t Verified = 0;
        const bool Submitted = RS485TxSubmit(Data, Len);

        // DE is released before the echo is read, for the reason the packet path states: the echo
        // only reaches the ring when the receive transaction closes, and that transaction now
        // spans the whole exchange.
        const bool Drained = RS485TxWaitWireEmpty(RS485_TX_DONE_TIMEOUT_MS);
        gpio_set_level(RS485_EN_PIN, 0);

        // One transaction for the frame; the echo is spent byte by byte so nothing that is not
        // our echo is destroyed by the comparison, and each byte still has ONE window
        // (RS485_ECHO_TIMEOUT_MS) - the send's stint arithmetic (Core/Functions/Bus.h) is unchanged.
        for (size_t Echoed = 0; Submitted && !Collided && !Answered && Echoed < Len; Echoed++) {
            if (RS485RxRead(&RxByte, 1, RS485_ECHO_TIMEOUT_MS) != 1) {
                RS485RawShortEcho = RS485RawShortEcho + 1;
                Collided = true; // echo incomplete: this attempt is dead, retry it
                break;
            }
            const Bootloader::EchoByte What = Bootloader::ClassifyEchoByte(Data[Echoed], RxByte);
            if (What == Bootloader::EchoByte::Echo) {
                Verified++;
                continue;
            }
            if (What == Bootloader::EchoByte::Reply) {
                // The node has the whole frame and is answering. Its start byte is ours to
                // keep: the sink assembles the reply, and the rest of it is read by the
                // shared reader on the next pass (it is in the ring, in order).
                RS485RawEarlyReplies = RS485RawEarlyReplies + 1;
                if (BootloaderRxSink != nullptr)
                    (void)BootloaderRxSink(RxByte);
                Answered = true;
            } else {
                RS485RawCollisions = RS485RawCollisions + 1;
            }
            Collided = true; // neither case continues this attempt's verification
            break;
        }

#if RS485_RX_TRACE && defined(TYPE_CORE)
        RS485LastDeLowUs = esp_timer_get_time();
        RS485LastTxLen = (uint16_t)(Len > 65535u ? 65535u : Len);
        RS485BurstsSinceDe = 0;
#endif
        // The answer that has not started yet must not miss the DMA; a refusal is a reply the core
        // will never see, and it is counted apart from a node that stayed silent.
        if (!RS485RxArm())
            RS485RxArmFails = RS485RxArmFails + 1;
        if (!Submitted || !Drained) {
            // The frame's tail never left: this attempt is dead whatever the node did, and it is a
            // timeout of the SEND, not a node that stayed silent.
            RS485RawTxStalls = RS485RawTxStalls + 1;
            Collided = true;
        }

        // An early reply is a SUCCESS, not a collision: the node answered a frame it accepted
        // (a corrupted one is discarded by its own decoder and never answered). The reply itself
        // is settled by the passthrough's poll, which is what decides ok/fail.
        if (Answered || (!Collided && Verified == Len))
            return true;
        // Same frame-or-longer, address-decorrelated backoff as the packet path (Bus.h).
        RS485BackoffSleep(RS485BackoffMs(DeviceStatus.ShortAddress, (uint8_t)Attempt, RawRand()));
    }
    return false;
}


// Receives and validates a full PacketFrame using the shared bus assembler
// (Core/Functions/Bus.h); the byte source pulls from the DMA-fed ring.
//
// Bytes the transmit path took off the UART while it was waiting for the line come FIRST
// (RxKeep): they were received before anything the DMA still holds, and they are a whole or
// partial frame that used to be discarded (card t_4c9c5fa8).
int ReceivePacket(PacketFrame *Data)
{
#if RS485_INJECT_RX_STALL && defined(TYPE_CORE)
    if (!RS485Injected && ++RS485InjectPolls >= (uint32_t)RS485_INJECT_RX_STALL)
    {
        RS485Injected = true;
        RS485RxRecover(); // bench: the recovery action, at a known moment
    }
#endif
    // The latch check, at the one place that runs whenever the bus is polled (the store save and
    // the boot paths poll through this same call). One register read when the receiver is healthy.
    RS485RxWatchdog();
    return ReceivePacketFrame(Data, [](uint8_t &Byte) -> bool {
        for (;;) {
            if (!RxKeep.Pop(Byte) && !RS485RxReadByte(Byte))
                return false;
            AppBusRxBytes++; // BUSGATE per-transaction received-byte delta
#if RS485_RX_TRACE && defined(TYPE_CORE)
            RS485AsmTrace[RS485AsmTraceNext] = Byte;
            RS485AsmTraceNext = (uint8_t)((RS485AsmTraceNext + 1) % RS485_TRACE_ASM);
            RS485AsmTraceTotal = RS485AsmTraceTotal + 1;
#endif
            if (BootloaderRxSink && BootloaderRxSink(Byte))
                continue; // consumed by the bootloader passthrough
            return true;
        }
    });
}

// Prints the burst trace (see RS485RxBurstTrace above). Called by the BUSGATE drain once the app
// link is quiet; a bench diagnostic, empty in every shipped build (RS485_RX_TRACE 0).
void RS485RxTraceDump()
{
#if RS485_RX_TRACE && defined(TYPE_CORE)
    DeviceLog("RXT", "bursts=%lu lastlen=%u", (unsigned long)RS485RxBurstTotal,
              (unsigned)RS485LastTxLen);
    for (uint8_t N = 0; N < RS485_TRACE_BURSTS; N++)
    {
        const uint8_t I = (uint8_t)((RS485RxBurstNext + N) % RS485_TRACE_BURSTS);
        const Rs485TraceBurst &B = RS485RxBurstTrace[I];
        char Hex[2 * sizeof(B.Head) + 1];
        static const char Digits[] = "0123456789ABCDEF";
        for (uint8_t K = 0; K < B.HeadLen; K++)
        {
            Hex[2 * K] = Digits[B.Head[K] >> 4];
            Hex[2 * K + 1] = Digits[B.Head[K] & 0x0F];
        }
        Hex[2 * B.HeadLen] = 0;
        DeviceLog("RXT", "%u: n=%u dt=%uus e=%02X %s", (unsigned)N, (unsigned)B.Size,
                  (unsigned)B.Us, (unsigned)B.Err, Hex);
    }
    DeviceLog("RXT", "asm=%lu intraw=0x%08lX frmerr=%lu armgap=%lu/%luus",
              (unsigned long)RS485AsmTraceTotal, (unsigned long)RS485RxIntRaw,
              (unsigned long)RS485RxFrmErrs, (unsigned long)RS485ArmGapLastUs,
              (unsigned long)RS485ArmGapMaxUs);
    DeviceLog("RXT", "prefifo seen=%lu max=%lu", (unsigned long)RS485PrefifoSeen,
              (unsigned long)RS485PrefifoMax);
    DeviceLog("RXT", "unarmed last=%luus max=%luus | ovr=%lu emptyring=%u",
              (unsigned long)RS485UnarmedLastUs, (unsigned long)RS485UnarmedMaxUs,
              (unsigned long)RSBusRxOverruns(), (unsigned)RS485RxAvailable());
    {
        char Hex[2 * RS485_TRACE_ASM + 1];
        static const char Digits[] = "0123456789ABCDEF";
        for (uint16_t K = 0; K < RS485_TRACE_ASM; K++)
        {
            const uint8_t V = RS485AsmTrace[(RS485AsmTraceNext + K) % RS485_TRACE_ASM];
            Hex[2 * K] = Digits[V >> 4];
            Hex[2 * K + 1] = Digits[V & 0x0F];
        }
        Hex[2 * RS485_TRACE_ASM] = 0;
        // Two halves: a 192-byte DeviceLog buffer is the console's own limit.
        for (uint16_t Part = 0; Part < 2; Part++)
            DeviceLog("RXT", "A%d %s", (unsigned)Part, &Hex[Part * RS485_TRACE_ASM]);
    }
#endif
}
