#include "driver/uart.h"
#include "driver/uhci.h"      // UHCI + AHB GDMA receive/transmit (SOC_UHCI_SUPPORTED = 1 on the C3)
#include "soc/uart_struct.h" // UART1 register struct (wire-empty poll, see RS485TxWaitWireEmpty)
#include <string.h>
#include "Core/Functions/Bus.h"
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
// True while a DMA transaction is armed. Cleared by the ISR when the transaction ends, set by
// whoever successfully arms the next one. The window between the two is the only time the
// UART FIFO (128 B) is the sole buffer, so it is kept as short as the API allows.
static volatile bool RxArmed = false;

static uhci_controller_handle_t BusUhci = nullptr;
static TaskHandle_t RxArmTask = nullptr;

// UHCI receive done callback (ISR). Copies the burst the DMA already captured into the ring,
// then asks the re-arm task to arm the next transaction - uhci_receive() cannot be called
// from here (the driver only returns its RX state machine to ENABLE after this returns).
static bool OnUhciRx(uhci_controller_handle_t, const uhci_rx_event_data_t *Event, void *)
{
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
    }
    if (Event->flags.totally_received) {
        RxArmed = false; // the peripheral is between transactions until the next arm succeeds
        RxNeedArm = true;
        BaseType_t Woke = pdFALSE;
        if (RxArmTask != nullptr)
            vTaskNotifyGiveFromISR(RxArmTask, &Woke);
        return Woke == pdTRUE;
    }
    return false;
}

// Arms the next DMA transaction and returns true once one is armed. The UHCI driver refuses a
// receive while its previous transaction is still closing, so a failure is retried briefly (a
// few tens of microseconds) instead of being dropped - the FIFO only backs us for 128 B.
static bool RS485RxArm()
{
    if (RxArmed)
        return true;
    uint32_t Start = (uint32_t)esp_timer_get_time();
    for (;;)
    {
        if (uhci_receive(BusUhci, RxDma, sizeof(RxDma)) == ESP_OK)
        {
            RxArmed = true;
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

// Waits until the LAST BIT is out of the wire. uhci_wait_all_tx_transaction_done() only means the
// DMA has handed every byte to the UART transmit FIFO - dropping RS485_EN there truncates the
// frame tail - so the wire-empty state is read straight out of the UART afterwards. Bounded by
// `TimeoutMs` (card t_5eb19a27): a FIFO that never drains used to spin here forever, holding the
// line and the main task with it. The spin ticks the app link, like every other blocking stretch
// of a send.
static bool RS485TxWaitWireEmpty(uint32_t TimeoutMs)
{
    const int64_t Deadline = esp_timer_get_time() + (int64_t)TimeoutMs * 1000;
    // First the DMA's own completion, in RS485_TX_DONE_SLICE_MS polls so the app link is ticked
    // between them: a busy poll here would be the send's longest unserved stretch.
    for (;;)
    {
        if (uhci_wait_all_tx_transaction_done(BusUhci, RS485_TX_DONE_SLICE_MS) == ESP_OK)
            break;
        RS485AppLinkTick();
        if (esp_timer_get_time() >= Deadline)
            return false;
    }
    for (;;)
    {
        if (UART1.status.txfifo_cnt == 0 && UART1.fsm_status.st_utx_out == 0)
            return true;
        if (esp_timer_get_time() >= Deadline)
            return false;
        RS485AppLinkTick();
        esp_rom_delay_us(10);
    }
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
    return uhci_transmit(BusUhci, const_cast<uint8_t *>(Data), Len) == ESP_OK;
}

// ---------------------------------------------------------------------------------------------
// Transmit stint (cards t_4c9c5fa8 / t_45490cbe)
//
// The bound and the waits it is made of live in Core/Functions/Bus.h, which is where the arithmetic
// can be measured on the host (test/native/tx_stint_test.cpp): ONE deadline for the whole send
// (RS485_TX_STINT_MS), echo/tx-done windows sized from the line (RS485_ECHO_TIMEOUT_MS,
// RS485_TX_DONE_TIMEOUT_MS), and a link tick inside every wait (RS485AppLinkTick below).
//
// Worst case on the device: RS485_TX_STINT_MS + the last attempt's non-wait work = 373 ms. The
// longest stretch the app link goes unserved inside that is one attempt's two echo windows plus the
// first tx-done poll (22 ms, back to back: ticking between the echoes would put a gap inside the
// frame).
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
    uhci_controller_config_t UhciConfig = {};
    UhciConfig.uart_port = UART_NUM_1;
    UhciConfig.tx_trans_queue_depth = 4;
    UhciConfig.max_transmit_size = RSBUS_TX_TRANS;
    UhciConfig.max_receive_internal_mem = RSBUS_RX_DMA_POOL;
    UhciConfig.dma_burst_size = 0;
    // End the transaction on line silence (10 bit times): one burst per frame, so the ring is
    // fed once per frame instead of once per 2 KB of traffic.
    UhciConfig.rx_eof_flags.idle_eof = 1;
    ESP_ERROR_CHECK(uhci_new_controller(&UhciConfig, &BusUhci));

    uhci_event_callbacks_t Callbacks = {};
    Callbacks.on_rx_trans_event = OnUhciRx;
    ESP_ERROR_CHECK(uhci_register_event_callbacks(BusUhci, &Callbacks, nullptr));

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

        // 4. One DMA transaction for the whole burst, then the echo while it is still going out.
        bool Collided = false;
        size_t Verified = 0;
        bool Submitted = RS485TxSubmit(TxBuffer, TxLen);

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

        // Release TX-enable as soon as the last bit is out.
        const bool Drained = RS485TxWaitWireEmpty(RS485_TX_DONE_TIMEOUT_MS);
        gpio_set_level(RS485_EN_PIN, 0);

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
                     !Submitted ? "not queued" : (Collided ? "collision" : "echo incomplete"),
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

        // Release TX-enable as soon as the last bit is out - the bootloader replies fast enough to
        // collide with the line while we would still be driving it.
        const bool Drained = RS485TxWaitWireEmpty(RS485_TX_DONE_TIMEOUT_MS);
        gpio_set_level(RS485_EN_PIN, 0);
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
    return ReceivePacketFrame(Data, [](uint8_t &Byte) -> bool {
        for (;;) {
            if (!RxKeep.Pop(Byte) && !RS485RxReadByte(Byte))
                return false;
            AppBusRxBytes++; // BUSGATE per-transaction received-byte delta
            if (BootloaderRxSink && BootloaderRxSink(Byte))
                continue; // consumed by the bootloader passthrough
            return true;
        }
    });
}
