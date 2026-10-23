#include "driver/uart.h"
#include "driver/uhci.h"      // UHCI + AHB GDMA receive/transmit (SOC_UHCI_SUPPORTED = 1 on the C3)
#include "soc/uart_struct.h" // UART1 register struct (wire-empty poll, see RS485TxDone)
#include <string.h>
#include "Core/Functions/Bus.h"

#define TXD_PIN (GPIO_NUM_21) // RS-485 transceiver TX (to DI)
#define RXD_PIN (GPIO_NUM_20) // RS-485 transceiver RX (from RO)
#define RS485_EN_PIN (GPIO_NUM_9)

// ---------------------------------------------------------------------------------------
// Why the receive path is DMA (exp/rsbus-1mbaud-ring)
//
// The WS2812 bit-bang (LED.h) holds portENTER_CRITICAL for 2.5-2.9 ms on every main-loop
// iteration, so the RS-485 UART gets no interrupt service for that long. The hardware FIFO
// is 128 B, i.e. 2.8 ms of wire time at 460800 (13 B of slack) but only 1.28 ms at 1 MBaud,
// where a fully-framed reply is 129 B = 1.29 ms - a whole frame fits inside one window and
// overruns the FIFO. No interrupt-priority or FIFO-threshold change can fix that; the bytes
// have to leave the FIFO without the CPU.
//
// The ESP32-C3 has no UART-DMA API in the UART driver (no SOC_UART_SUPPORTS_DMA, no DMA
// flag on uart_driver_install), but it does have the UHCI peripheral driving an AHB GDMA
// channel in both directions (SOC_UHCI_SUPPORTED 1, SOC_UHCI_NUM 1UL). So:
//   * RX: uhci_receive() hands the peripheral a buffer; the DMA fills it whether or not
//     interrupts are enabled. The transaction ends on the UART idle EOF (10 bit times of
//     line silence), the ISR copies the burst into the software ring below and a
//     high-priority task re-arms the next transaction.
//   * TX: uhci_transmit() feeds the UART transmit FIFO from RAM, so the DE (RS485_EN) release
//     no longer depends on a FIFO-busy poll that DMA would report empty too early.
// The UART driver is deliberately NOT installed: it would compete with UHCI for the RX
// stream. Everything below reads and writes through the ring/UHCI instead of uart_read_bytes
// and uart_write_bytes.
// ---------------------------------------------------------------------------------------

// The software ring the ISR appends to. 4 KB = 4.1 ms of wire time at 1 MBaud, covering the
// 2.9 ms LED window plus the ISR's own latency; it must live in internal RAM.
#define RSBUS_RX_RING 4096
// One DMA transaction. Larger than a full frame (129 B) so a burst arrives in one piece and
// the ring is fed with one copy per frame; the pool below gives the driver 2 nodes of 512 B.
#define RSBUS_RX_TRANS 1024
#define RSBUS_TX_TRANS 1024
#define RSBUS_RX_TASK_STACK 2048
#define RSBUS_RX_TASK_PRIO 6 // above the application task (5), so a re-arm preempts it

static uint8_t RxDma[RSBUS_RX_TRANS] __attribute__((aligned(4)));
static uint8_t RxRing[RSBUS_RX_RING];
// Free-running indices: the ISR is the only writer of RxHead, the reader the only writer of
// RxTail, so no critical section is needed on this single-core part.
static volatile uint32_t RxHead = 0;
static volatile uint32_t RxTail = 0;
static volatile uint32_t RxOverflows = 0; // bytes dropped because the ring was full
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
// while its previous transaction is still closing; the FIFO backs us for 128 B (1.28 ms at
// 1 MBaud) so the hand-off has to be quick - hence a dedicated task at a higher priority
// than the application loop rather than a poll from it.
static void RS485RxTask(void *)
{
    for (;;)
    {
        ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
        if (!RxNeedArm)
            continue;
        RxNeedArm = false;
        RS485RxArm();
    }
}

// Bytes captured but not yet consumed.
static inline uint32_t RS485RxAvailable()
{
    return RxHead - RxTail;
}

// Discards everything captured so far (the old uart_flush_input()).
static void RS485RxFlush()
{
    RxTail = RxHead;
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
static int RS485RxRead(uint8_t *Buf, size_t Len, uint32_t TimeoutMs)
{
    size_t Got = 0;
    uint32_t Start = (uint32_t)esp_timer_get_time();
    while (Got < Len)
    {
        while (Got < Len && RS485RxReadByte(Buf[Got]))
            Got++;
        if (Got == Len)
            break;
        if ((uint32_t)esp_timer_get_time() - Start >= TimeoutMs * 1000u)
            break;
        vTaskDelay(pdMS_TO_TICKS(1));
    }
    return (int)Got;
}

// Bytes dropped because the RX ring was full (diagnostics; 0 in a healthy run).
uint32_t RSBusRxOverruns()
{
    return RxOverflows;
}

// Waits until the LAST BIT is out of the wire. uhci_wait_all_tx_transaction_done() only means
// the DMA has handed every byte to the UART transmit FIFO - dropping RS485_EN there truncates
// the frame tail - so the wire-empty state is read straight out of the UART.
//
// The old code polled these same two bits to release DE early (a vTaskDelay-free path was
// needed because the bootloader answers immediately); that is still the reason it polls
// here rather than calling uart_wait_tx_done(), which is gone along with the driver.
static void RS485TxWaitWireEmpty()
{
    uint32_t Start = (uint32_t)esp_timer_get_time();
    while (UART1.status.txfifo_cnt != 0 || UART1.fsm_status.st_utx_out != 0)
    {
        if ((uint32_t)esp_timer_get_time() - Start >= 100000u) // 100 ms guard
            break;
    }
}

// Queues one transmit transaction and waits for the wire. The buffer must stay valid until
// this returns (the DMA reads it in place).
static bool RS485TxWrite(const uint8_t *Data, size_t Len)
{
    if (uhci_transmit(BusUhci, const_cast<uint8_t *>(Data), Len) != ESP_OK)
        return false;
    if (uhci_wait_all_tx_transaction_done(BusUhci, 100) != ESP_OK)
        return false;
    RS485TxWaitWireEmpty();
    return true;
}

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
    UhciConfig.max_receive_internal_mem = 4096; // 2 DMA nodes of 512 B for a 1024 B transaction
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

// Shared CSMA/CD silence wait (Core/Functions/Bus.h): drain the ring, count silence in
// esp_timer microseconds, sleep 1 ms between polls (the Tamu has a scheduler).
static void RS485WaitForSilence(uint8_t Priority)
{
    RS485WaitForSilence(Priority,
        [](void) -> bool {
            if (RS485RxAvailable() == 0) return false;
            // Bus activity: drain and restart the silence window
            RS485RxFlush();
            return true;
        },
        [](void) -> uint32_t { return (uint32_t)esp_timer_get_time(); },
        [](void) { vTaskDelay(pdMS_TO_TICKS(1)); });
}

// Sends `Data` over the RS-485 bus with CSMA/CD collision avoidance. The frame goes out as a
// single DMA transaction and the echo (the transceiver hears its own transmission) is
// compared afterwards: a mismatch means a collision or a corrupted frame, and the attempt is
// retried with a fresh random backoff, RS485_RETRIES times.
bool SendAndVerifyPacket(const PacketFrame &Data)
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

    // The echo is compared against what left the wire, sync byte included.
    uint8_t Echo[1 + 128];

    for (int Attempt = 0; Attempt < RS485_RETRIES; Attempt++) {
        // CSMA/CD: only transmit once the line has been silent. The receive transaction is
        // re-armed first: the echo of our own frame is the only proof it left the wire intact,
        // and it must not land in a 128-byte FIFO while no DMA transaction is armed.
        RS485WaitForSilence(Data.Priority);
        RS485RxArm();

        // Prepare bus for transmission
        gpio_set_level(RS485_EN_PIN, 1);
        RS485RxFlush();

        if (!RS485TxWrite(TxBuffer, TxLen)) {
            gpio_set_level(RS485_EN_PIN, 0);
            vTaskDelay(pdMS_TO_TICKS((RawRand() % 16) + 1));
            continue;
        }

        // Switch back to RX mode, then compare the echo of the whole burst.
        gpio_set_level(RS485_EN_PIN, 0);
        int Got = RS485RxRead(Echo, TxLen, 20);
        RS485RxArm(); // the reply follows the echo: never leave the DMA unarmed for it

        if (Got == (int)TxLen && memcmp(TxBuffer, Echo, TxLen) == 0) {
            // NOTE: no ESP_LOG here - the log goes to the USB console, and in USB APP
            // mode that byte stream belongs to the attached app (text would corrupt it).
            return true;
        }

        // Collision or failed echo: back off with a fresh random delay
        uint32_t BackoffMs = (RawRand() % 16) + 1;
        if (!AppInterface.Connected) // diagnostics only when no app is attached to the console
        {
            ESP_LOGW("RS485", "Attempt %d failed (%s), backoff %lums", Attempt + 1,
                     Got != (int)TxLen ? "echo incomplete" : "collision", (unsigned long)BackoffMs);
        }
        vTaskDelay(pdMS_TO_TICKS(BackoffMs));
    }

    if (!AppInterface.Connected)
    {
        ESP_LOGE("RS485", "Transmission failed after %d attempts", RS485_RETRIES);
    }
    return false;
}

// Raw bootloader send (Docs/Services/Bootloader.md): the frame is NOT a PacketFrame and
// carries no 0xAA sync, so normal nodes (which wait for 0xAA) ignore it while a bootloader
// waiting for 0xCA receives it. Same CSMA/echo discipline as SendAndVerifyPacket.
bool RS485SendRaw(const uint8_t *Data, size_t Len)
{
    uint8_t Echo[128];

    for (int Attempt = 0; Attempt < RS485_RETRIES; Attempt++) {
        RS485WaitForSilence(0); // bootloader traffic is the highest priority
        RS485RxArm();
        gpio_set_level(RS485_EN_PIN, 1);
        RS485RxFlush();

        // One DMA transaction, then wait for the wire: RS485TxWrite ends on the UART's own
        // "last bit out" state, which is what the old FIFO poll was standing in for - with DMA
        // the FIFO empties while the DMA still holds bytes, so a FIFO-only release would drop
        // DE early and truncate the frame tail.
        bool Sent = RS485TxWrite(Data, Len);
        gpio_set_level(RS485_EN_PIN, 0);

        int Got = Sent ? RS485RxRead(Echo, Len, 20) : 0;
        RS485RxArm(); // keep the DMA armed for whatever the bootloader sends next
        if (Got == (int)Len && memcmp(Data, Echo, Len) == 0)
            return true;
        vTaskDelay(pdMS_TO_TICKS((RawRand() % 16) + 1));
    }
    return false;
}

// While a Device bootloader passthrough is outstanding the Device service installs a sink here:
// the shared reader offers every byte to it first, so a raw 0xCA reply is stored for the
// passthrough instead of being discarded as non-0xAA noise by the packet assembler. One pass
// over the ring therefore serves both packet types. Null when nothing is expected, so the
// normal path is byte-for-byte unchanged.
bool (*BootloaderRxSink)(uint8_t Byte) = nullptr;

// Receives and validates a full PacketFrame using the shared bus assembler
// (Core/Functions/Bus.h); the byte source pulls from the DMA-fed ring.
int ReceivePacket(PacketFrame *Data)
{
    return ReceivePacketFrame(Data, [](uint8_t &Byte) -> bool {
        for (;;) {
            if (!RS485RxReadByte(Byte))
                return false;
            if (BootloaderRxSink && BootloaderRxSink(Byte))
                continue; // consumed by the bootloader passthrough
            return true;
        }
    });
}
