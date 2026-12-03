// DAS bootloader (Docs/Services/Bootloader.md).
//
// Only the `DAS_bootloader` env defines BOOTLOADER_BUILD, so the app/core envs compile this
// file to nothing (it pulls in ch32v00x.h, which they do not have).
//
// Standalone, linked at 0x0 (2 KB budget); the main app is linked at 0x800. Entered by
// holding the button (PC0, active low) at reset, in which case the white LED (PD0) comes on;
// otherwise the app is launched immediately. It deliberately ignores the standard packet
// format and speaks the raw bootloader frame on the RS485 bus (no 0xAA sync, so the running
// nodes - which wait for 0xAA - ignore it).
//
// Protocol v2 (Core/Functions/Bootloader.h): a 4-bit command field - bits 1-3 the operation, bit 0
// the direction. An identify request returns the app size, the name and the flash page size (64,
// the erase unit); every write (0b0110) is answered by a write response carrying the offset of the
// last chunk that landed; an ERASE request (0b0100) blanks the 64-byte page its offset names; a
// digest request (0b1000) answers with the CRC32 of the requested range of the app region; and a
// jump request (0b1010) is answered with its own ack (0b1011) and then leaves for the app.
//
// Flash rules: writes are 32-byte aligned (per the doc) and NEVER erase - the erase is its own
// command, so a delta upload can blank exactly the pages it is about to rewrite, and a write the
// node never answers can no longer leave a page blank (E85: the erase used to be a side effect of
// the page-start chunk). A page-start chunk is still checked before it programs: its page's first
// word must read 0xFFFFFFFF, otherwise it is REFUSED with the PAGE named in the reply - that is
// what catches a tool writing into a page it never erased (Bootloader::WriteChunk). The full
// prevention of E85's half-written page is the tool's: erase, then both chunks of the page.
//
// Erases stop at 0x3E00: the storage region at the top of the app region belongs to the app (its
// file table is 512 B of state), so the one command that can be aimed at a whole page per request
// refuses it rather than wiping it. Writes stop there as well (`APP_CODE_SIZE` is the bound the
// write handler passes): a chunk past the code space is refused with its page named, so a write
// cannot reach the storage either. Flash programming only clears bits, so a MID-PAGE chunk in the
// tail used to be programmed and acked as written - and a PAGE-START one there only looked refused
// by accident, because the storage's first word happens not to be blank.
//
// It is written with direct register access (no SPL GPIO/USART/RCC/FLASH) to fit the 2 KB
// region alongside the framework startup/SystemInit. The clock is already 48 MHz: the
// framework's `_start` calls SystemInit before main.
//
// This file is built ONLY into the `DAS_bootloader` env (the app env filters it out).

#ifdef BOOTLOADER_BUILD

#include <cstring>

#include "ch32v00x.h"
#include "Core/Functions/Bootloader.h"
#include "Core/Devices/BootloaderCommon.h"  // GpioCfg/GpioOutPP + the identify frame builder

// The app is linked here; the storage region starts at 0x3E00 (512 B flush against the end
// of the chip flash) and is never written. Must match `board_upload.offset_address` in
// platformio.ini (both the DAS_v0_1 app and the DAS_bootloader image share the `[das]` base).
// The upload tool reads that option (scripts/das_app_upload.py); this constant is the
// bootloader's matching copy.
#define APP_BASE 0x800u
// The uploadable area is the whole app region, storage included: [0x800, 0x4000). The storage
// occupies the last 512 B of it at 0x3E00, and the app's binary stops short of that
// (scripts/das_app_upload.py strips the .fixed_data reservation), so a normal update never
// writes the storage - but a full-width image is still accepted.
#define APP_LIMIT 0x4000u
// The uploadable window the app image occupies. Bounds are checked against the OFFSET, not the
// computed address: `APP_BASE + Offset + PAYLOAD_SIZE` wraps near 2^32 and would let a huge
// offset past APP_LIMIT (the same wrap-safe subtraction the Core bootloader uses).
#define APP_SIZE (APP_LIMIT - APP_BASE)
// An erase is refused past this point: the storage region at 0x3E00 is inside the app region,
// but it belongs to the app (its file table is 512 B of state), so the erase command - one page
// per request, 64 B each, but still the only destructive command - stops at the code space's end.
#define APP_CODE_LIMIT 0x3E00u
#define APP_CODE_SIZE (APP_CODE_LIMIT - APP_BASE)


// The flash controller programs/erases through the 0x08000000 alias; the CPU reads/executes
// through 0x00000000 (see Devices/DAS_v0.1/Storage.h).
#define FLASH_CTRL_BASE 0x08000000u

#define CYCLES_PER_US 48u // 48 MHz core clock (SystemInit)
// The bus rate is Core/Functions/BusRate.h's ONE symbol, shared with both apps: the bootloader moves
// with the whole bus (owner ruling 2026-11-21), because a bootloader pinned at another rate is a
// recovery path a core at the new rate cannot use. Only that header is included - Bus.h would drag
// its assembler templates and counters in behind it and this image has 4 B of flash spare.
#include "Core/Functions/BusRate.h"
#define BL_BYTE_TIME_US RS485_BYTE_TIME_US // 22 at 460800, 5 at 2 MBaud
static_assert(BL_BYTE_TIME_US == RS485_BYTE_TIME_US, "the bootloader reads the bus byte time");

// Bench-only carrier for the digest: a READ at this offset answers with the CRC32 of the whole
// app region in the first four payload bytes. Only compiled with -DBL_DIGEST_READ_HOOK (the
// DAS_bootloader env does not define it), because the core's bootloader passthrough has no CID
// for the digest command itself.
#define BL_DIGEST_HOOK_OFFSET 0xFFFFFFF0u

// Reply guard: how long the half-duplex line must be quiet before the bootloader answers.
// The running nodes only need the standard CSMA window (8 byte times) because their reply
// follows a full service-handler pass; the bootloader answers immediately, so the window is
// widened to cover the core's TX-enable release. Counted from the tick counter (bus-state
// based), not a fixed delay. The wait is capped so a continuously noisy/stuck bus cannot
// block the reply forever.
#define BL_SILENCE_BYTES 32u
#define BL_SILENCE_MAX_US 10000u
// A floor under that window, in microseconds, that does NOT scale with the rate: what it has to
// clear is physical - the core's release of its TX enable after its last bit (its wire-empty poll
// is a 10 us spin plus an app-link tick, then the transceiver's own disable, so tens of
// microseconds) and this node's ISR entry. 50 us covers both; at 2 MBaud the protocol's own 32 byte
// times are 160 us, already 3x the floor, and at 4 MBaud they would be 80 us and still clear it.
// Without the floor a faster rate would let the bootloader answer while the core was still driving
// the line - the exact collision the 32-byte window exists to avoid.
#define BL_SILENCE_FLOOR_US 50u
#define BL_SILENCE_US                                                                  \
    ((BL_SILENCE_BYTES * BL_BYTE_TIME_US) > BL_SILENCE_FLOOR_US                         \
         ? (BL_SILENCE_BYTES * BL_BYTE_TIME_US)                                        \
         : BL_SILENCE_FLOOR_US)

// ---------------------------------------------------------------------------
// GPIO (direct register: CFGLR is 4 bits per pin; all DAS pins are < 8)
// ---------------------------------------------------------------------------

static void GpioAfPP(GPIO_TypeDef *Port, uint32_t Pin) { GpioCfg(Port, Pin, 0xBu); }   // AF push-pull 50 MHz
static void GpioInPU(GPIO_TypeDef *Port, uint32_t Pin)
{
    Port->BSHR = (1u << Pin); // pull-up
    GpioCfg(Port, Pin, 0x8u); // input, pull-up/down
}

// ---------------------------------------------------------------------------
// Flash (direct registers)
// ---------------------------------------------------------------------------
//
// The SPL flash helpers are not used: the driver's cost is per call site, not per function, so
// the two sequences with a call site each (the 64-byte page erase, the word program) are plain
// inline functions, and the unlock/lock pairs - two call sites each - are written once and marked
// `noinline`, which keeps a single copy of each and drops the SPL flash driver entirely. Register
// bit values mirror ch32v00x_flash.c.

#define FLASH_KEY1 0x45670123u
#define FLASH_KEY2 0xCDEF89ABu

#define FCR_PG 0x00000001u      // program enable
#define FCR_STRT 0x00000040u    // start
#define FCR_LOCK 0x00000080u    // lock
#define FCR_PAGE_PG 0x00010000u // page program (64 B, one pulse)
#define FCR_PAGE_ER 0x00020000u // page erase
#define FCR_BUF_LOAD 0x00040000u // page-program buffer load
#define FCR_BUF_RST 0x00080000u  // page-program buffer reset
#define FSR_BSY 0x00000001u     // busy

// Unlocks both the standard and the fast program/erase controller.
//
// UNLOCKED ONCE, when bootloader mode is entered - not per operation. The controller only acts
// when a command bit is set (FCR_PG / FCR_PAGE_ER), and this image never launches the app after
// unlocking (the launch happens at reset, before this call), so a lock/unlock pair around every
// chunk and every page was pure overhead: measured 32 B of the 2 KB region for the second call
// site plus the lock helper, which is what the erase command needed. The chip's flash controller
// comes back locked on any reset, so nothing inherits this state.
static void FlashUnlock()
{
    FLASH->KEYR = FLASH_KEY1;
    FLASH->KEYR = FLASH_KEY2;
    FLASH->MODEKEYR = FLASH_KEY1;
    FLASH->MODEKEYR = FLASH_KEY2;
}

// Erases the 64-byte page containing `addr` (the 0x08000000 alias).
static void FlashErasePageFast(uint32_t Addr)
{
    FLASH->CTLR |= FCR_PAGE_ER;
    FLASH->ADDR = Addr;
    FLASH->CTLR |= FCR_STRT;
    while (FLASH->STATR & FSR_BSY) {}
    FLASH->CTLR &= ~FCR_PAGE_ER;
}

// Programs one whole 64-byte page with the CH32V003's fast page program and reads the page back:
// the data is loaded into the controller's page buffer (PAGE_PG + a word write + BUF_LOAD, per
// ch32v00x_flash.c FLASH_BufLoad) and STRT commits it in ONE pulse (tprog 2.4 ms typ) instead of 32
// half-word programs (~77 ms). The controller is already unlocked for the session (FlashUnlock).
static bool FlashProgramPage(uint32_t Addr, const uint32_t *Data)
{
    volatile uint32_t *Target = (volatile uint32_t *)(FLASH_CTRL_BASE + Addr);
    // The vendor's bulk shape (ch32v00x_flash.c, FLASH_ROM_WRITE): PAGE_PG held across the whole
    // page, the buffer RESET first, one byte-load per 32-bit word, then STRT. Measured on the part:
    // without the buffer reset only the FIRST page after a reset took its data - every later page
    // landed as zeros (the loads went nowhere), which is what the read-back then refused.
    FLASH->CTLR |= FCR_PAGE_PG;
    FLASH->CTLR |= FCR_BUF_RST;
    while (FLASH->STATR & FSR_BSY) {}
    for (uint8_t i = 0; i < Bootloader::PAGE_SIZE / 4; i++)
    {
        Target[i] = Data[i];
        FLASH->CTLR |= FCR_BUF_LOAD;
        while (FLASH->STATR & FSR_BSY) {}
    }
    FLASH->ADDR = (uint32_t)Target;
    FLASH->CTLR |= FCR_STRT;
    while (FLASH->STATR & FSR_BSY) {}
    FLASH->CTLR &= ~FCR_PAGE_PG;

    const volatile uint32_t *ReadBack = (const volatile uint32_t *)Addr;
    for (uint8_t i = 0; i < Bootloader::PAGE_SIZE / 4; i++)
        if (ReadBack[i] != Data[i]) return false;
    return true;
}

static bool FlashErasePage(uint32_t Addr)
{
    FlashErasePageFast(FLASH_CTRL_BASE + Addr);
    // Page-aligned, so a plain word read: a memcpy here would pull the library routine in.
    return *(volatile uint32_t *)Addr == 0xFFFFFFFFu;
}

// ---------------------------------------------------------------------------
// Clock (replaces the framework's SystemInit)
// ---------------------------------------------------------------------------
//
// The framework's SystemInit is 230 B of the vendor's generic bring-up: HSE start-up and fail
// fall-back, the ADC prescaler, the HSI trim written to the value it already holds at reset, and a
// `SystemCoreClock` variable nothing in this image reads. What this bootloader needs is 48 MHz on
// the PLL with one flash wait state, and PD1 left as a pulled-up input (PD1 is SWIO, so the WCH-Link
// can still reach the part after a reset).
//
// The framework's startup still calls `SystemInit`, so the image links with `-Wl,--wrap=SystemInit`:
// that rewrites the startup's undefined reference to `__wrap_SystemInit` and the vendor's definition
// loses its only reference, which lets `--gc-sections` drop it (measured: 230 B -> 0x5c).
//
// Every register below is at its reset value when this runs (`_start` runs straight out of reset,
// and SystemInit is called only from there - the app's jump to BootloaderEntry does not re-run it),
// which is what lets the sequence be this short: no clearing of HSE/PLL state that reset already
// cleared, and no HSI trim write (reset trims HSI to 0x10, the value the vendor wrote).
extern "C" void __wrap_SystemInit(void)
{
    RCC->APB2PCENR |= RCC_APB2Periph_GPIOD;
    GPIOD->CFGLR = (GPIOD->CFGLR & ~0xF0u) | 0x80u; // PD1 input, pull-up/down
    GPIOD->BSHR = (1u << 1);                       // ...pull-up (SWIO)

    FLASH->ACTLR = FLASH_ACTLR_LATENCY_1; // one wait state at 48 MHz
    RCC->CFGR0 = 0u;                      // SW = HSI, HPRE /1, PLL source HSI x2
    RCC->CTLR |= RCC_PLLON;
    while ((RCC->CTLR & RCC_PLLRDY) == 0) {}
    RCC->CFGR0 |= RCC_SW_PLL; // and now run from it
    while ((RCC->CFGR0 & RCC_SWS) != RCC_SWS_PLL) {}
}

// ---------------------------------------------------------------------------
// USART1 (RS485)
// ---------------------------------------------------------------------------

static void SetupUart()
{
    RCC->APB2PCENR |= RCC_APB2Periph_GPIOD | RCC_APB2Periph_USART1;

    // PD4 (TX enable, out push-pull), PD5 (TX, AF push-pull) and PD6 (RX, input pull-up) in ONE
    // CFGLR read-modify-write: three GpioCfg calls set three nibbles of the same register and each
    // one costs a masked 32-bit store (measured: 3 x 28 B, 86 B for the five GPIO configs in this
    // image). The pull-up is the one bit that is not in CFGLR. GpioCfg packs pin P into bits
    // 4P..4P+3, so the field is built LSB-first: PD4 0x3 | PD5 0xB << 4 | PD6 0x8 << 8 = 0x8B3.
    GPIOD->CFGLR = (GPIOD->CFGLR & ~(0xFFFu << 16)) | (0x8B3u << 16); // PD4 0x3, PD5 0xB, PD6 0x8
    GPIOD->BSHR = (1u << 6);  // RX pull-up
    GPIOD->BCR = (1u << 4);

    // CTLR1/CTLR2/CTLR3 are at their reset values (frame: 8N1, no flow control) - the bootloader
    // only ever runs straight out of reset, so only the baud rate is written. The divider follows
    // the bus rate like the app's does: 48 MHz / (16 x f), rounded - 104 (0x68) at 460800,
    // 48 (0x30) at 1 MBaud, 24 (0x18) at 2 MBaud.
    constexpr uint32_t BlBrr = (48000000u + RSBUS_BAUD / 2u) / RSBUS_BAUD;
    static_assert(BlBrr == (RSBUS_BAUD == 460800 ? 0x68u : RSBUS_BAUD == 1000000 ? 0x30u : 0x18u),
                  "the bootloader's BRR for the selected bus rate");
    USART1->BRR = BlBrr;
    USART1->CTLR1 = USART_Mode_Rx | USART_Mode_Tx | 0x2000u /* UE */;
}

// Reads one raw frame into `Out`; returns its command, or INVALID on timeout/bad frame. `TimeoutUs`
// bounds the whole frame, not each byte, so a stalled frame is abandoned after one window while a
// frame that keeps arriving still completes.
//
// One byte loop over STATR for the whole frame: a per-byte helper call costs 48 B on this target.
static uint8_t ReceiveFrame(uint8_t *Out, uint32_t TimeoutUs)
{
    const uint32_t TimeoutCycles = TimeoutUs * CYCLES_PER_US;
    uint32_t Start = SysTick->CNT;
    size_t Got = 0;
    uint16_t Need = 0;
    for (;;)
    {
        if ((uint32_t)(SysTick->CNT - Start) >= TimeoutCycles) return Bootloader::INVALID;
        if ((USART1->STATR & USART_FLAG_RXNE) == 0) continue;

        uint8_t Byte = (uint8_t)USART1->DATAR;
        if (Got == 0)
        {
            if (Byte != Bootloader::START) continue; // skip anything that is not a frame start
            // Restart the window now the frame has started: the whole-frame budget must cover
            // the body, not the idle search before it. Reusing the search's Start lets a request
            // that arrives late in the window be dropped mid-frame, so the core's own deadline
            // expires - which shows up as intermittent read failures.
            Start = SysTick->CNT;
        }
        Out[Got++] = Byte;
        if (Got == 2)
        {
            // FrameSize() is a table over the 4 command bits whose largest entry is
            // IDENTIFY_RESP_SIZE, i.e. exactly `MAX_FRAME_SIZE`: the size is bounded by
            // construction, so only a command that has no size at all (0) can be rejected here.
            // Keeping the comparison out is 8 B of the 2 KB this image has to live in.
            Need = Bootloader::FrameSize((uint8_t)(Byte & 0x0Fu));
            if (Need == 0) return Bootloader::INVALID;
        }
        else if (Need != 0 && Got == Need)
        {
            break;
        }
    }
    // Decode returns the command (or INVALID), which is what the caller dispatches on.
    return Bootloader::Decode(Out, Need);
}

static void SendRaw(const uint8_t *Data, size_t Len)
{
    // Wait for the line to be quiet (BL_SILENCE_BYTES) before driving the half-duplex line:
    // a request's last byte reaches us before the core drops its TX enable, so replying
    // immediately collides. Like the running nodes we count bus activity by draining RX and
    // time the quiet span with the tick counter, not a fixed delay.
    const uint32_t SilenceCycles = BL_SILENCE_US * CYCLES_PER_US;
    const uint32_t SilenceMaxCycles = BL_SILENCE_MAX_US * CYCLES_PER_US;
    uint32_t WaitStart = SysTick->CNT;
    uint32_t IdleSince = WaitStart;
    for (;;)
    {
        if (USART1->STATR & USART_FLAG_RXNE)
        {
            (void)USART1->DATAR;
            IdleSince = SysTick->CNT;
        }
        else if ((uint32_t)(SysTick->CNT - IdleSince) >= SilenceCycles)
        {
            break;
        }
        // Bound the wait: a bus that never goes quiet must not block the bootloader.
        if ((uint32_t)(SysTick->CNT - WaitStart) >= SilenceMaxCycles)
        {
            break;
        }
    }

    GPIOD->BSHR = (1u << 4); // drive the line
    for (size_t i = 0; i < Len; i++)
    {
        while ((USART1->STATR & USART_FLAG_TXE) == 0) {}
        USART1->DATAR = Data[i];
    }
    while ((USART1->STATR & USART_FLAG_TC) == 0) {}
    GPIOD->BCR = (1u << 4);
    // Drain our own half-duplex echo so it cannot be mistaken for the start of the next
    // frame. The app retries a read if the reply was lost, so no extra delay is needed here.
    while (USART1->STATR & USART_FLAG_RXNE)
        (void)USART1->DATAR;
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

// The write path's marker: the offset of the chunk that arrived last (0xFFFFFFFF = nothing yet).
// It is not "what is in flash" any more - a PAGE-START chunk is held in the staging buffer and its
// ack names it before the page program runs - so it does two jobs: the ack of a refused chunk keeps
// the previous value (the app resynchronises on that), and WriteChunk reads it as `Previous` to
// decide whether a second-half chunk really joins the chunk just staged.
static uint32_t LastWritten = 0xFFFFFFFFu;

// The register-level side of a chunk: erase the page, program one whole page and read it back. The
// erase decision and the page-and-verify rule live in Bootloader::WriteChunk (host-tested), so there
// is one copy of each rule and this adapter only touches the flash controller.
struct DasFlash
{
    // The controller is unlocked once, when bootloader mode is entered (FlashUnlock).
    static void Unlock() {}
    static void Lock() {}
    static bool ErasePage(uint32_t Offset) { return FlashErasePage(APP_BASE + Offset); }
    static bool ProgramPage(uint32_t Offset, const uint32_t *Data)
    {
        return FlashProgramPage(APP_BASE + Offset, Data);
    }
    static uint32_t ReadWord(uint32_t Offset) { return *(volatile uint32_t *)(APP_BASE + Offset); }
};

static void HandleWrite(uint32_t Offset, const uint8_t *Payload)
{
    // Stage, program and verify - see Bootloader::WriteChunk. The response's offset is the whole
    // answer: it names the chunk that was staged/landed and keeps the previous offset when a refusal
    // touched nothing. A page-start chunk's ack means "held"; its page's second chunk is the one
    // whose ack means "the page reads back as sent".
    //
    // A page that could not be written is answered with the PAGE, flagged: the erase covers 64
    // bytes, so the tooling has to re-send the page's first chunk as well, and the page address is
    // what says which one. The flag is bit 0 of the offset - every real offset is 32-byte aligned,
    // so bit 0 is never set in an ack - and it is what keeps a failed PAGE-START chunk from being
    // read as a success (its page address IS its own offset). The core relays this offset in its
    // write reply with FLAG_FAIL because it does not equal the offset it asked for.
    const Bootloader::ChunkResult Result =
        Bootloader::WriteChunk<DasFlash>(Offset, Payload, APP_SIZE, APP_CODE_SIZE, LastWritten);

    uint8_t Resp[Bootloader::READ_REQ_SIZE];
    Bootloader::EncodeWriteResponse(Bootloader::WriteAck(Result, Offset, LastWritten), Resp);
    SendRaw(Resp, sizeof(Resp));
}

// CRC32 of [0, Length) of the app region. The CRC request names the length in the header's own slot
// (owner ruling 2026-12-03: the CRC covers the IMAGE, not the app space, so the upload can skip the
// tail erase), so there is no offset and no padding: the running value is fed through one loop over
// exactly the bytes asked for - a table would cost 1 KB the 2 KB image does not have.
__attribute__((always_inline)) static inline uint32_t AppDigest(uint32_t Length)
{
    const uint8_t *Src = (const uint8_t *)APP_BASE;

    uint32_t Crc = 0xFFFFFFFFu;
    for (uint32_t i = 0; i < Length; i++)
        Crc = Bootloader::Crc32Step(Crc, Src[i]);
    return Crc ^ 0xFFFFFFFFu;
}

static void HandleRead(uint32_t Offset)
{
    // The 32 payload bytes are copied straight from flash into the response frame, so no
    // staging buffer is needed (it also drops the library memcpy/memset from the image).
    static uint8_t Resp[Bootloader::DATA_SIZE];
    const uint8_t *Src = (const uint8_t *)(APP_BASE + Offset);
    // `Offset <= APP_SIZE - PAYLOAD_SIZE` is the wrap-safe bound in one compare: an offset past the
    // region underflows to a huge value, which this rejects (measured: one compare, not the
    // subtract-plus-compare pair; the same trick ErasePage uses on APP_CODE_SIZE).
    bool Valid = Offset <= APP_SIZE - Bootloader::PAYLOAD_SIZE;
    uint8_t *Dst = Resp + Bootloader::HEADER_SIZE; // the payload slot

#ifdef BL_DIGEST_READ_HOOK
    // Bench hook, compiled only when the env asks for it (never in the production image): the
    // core's bootloader passthrough speaks CIDs 0x20/0x21/0x22 and has none for the digest
    // command, so a bench build hands the CRC out through a READ at an offset no real request
    // uses. The computation is AppDigest, the same one the digest command runs - only the carrier
    // frame differs.
    if (Offset == BL_DIGEST_HOOK_OFFSET)
    {
        // The bench carrier has no length of its own, so it keeps the whole-region semantic the
        // command had before the length parameter existed.
        uint32_t Crc = AppDigest(APP_SIZE);
        for (uint8_t i = 0; i < Bootloader::PAYLOAD_SIZE; i++)
            Dst[i] = i < 4 ? (uint8_t)(Crc >> (8u * i)) : 0xFFu;
        Bootloader::EncodeReadFrame(Offset, Resp);
        SendRaw(Resp, sizeof(Resp));
        return;
    }
#endif

    for (uint8_t i = 0; i < Bootloader::PAYLOAD_SIZE; i++)
        Dst[i] = Valid ? Src[i] : 0xFFu;

    Bootloader::EncodeReadFrame(Offset, Resp);
    SendRaw(Resp, sizeof(Resp));
}

constexpr IdentifyFrame Identify =
    MakeIdentify(APP_LIMIT - APP_BASE, Bootloader::PAGE_SIZE, "DAS v0.1");

static void HandleIdentify()
{
    SendRaw(Identify.Bytes, Bootloader::IDENTIFY_RESP_SIZE);
}

static void HandleDigest(uint8_t *Frame)
{
    const uint32_t Length = Bootloader::Offset(Frame);
    // Refuse by name, never clamp: a length of 0 (an empty range) or one past the app space answers
    // that length with bit 0 set, the protocol's failure flag, so the sender can say which length was
    // refused - a clamped length would be a CRC that proves the wrong bytes. Neither case reads a
    // byte of flash. `Bootloader::CrcLengthOk` is the rule, one copy shared with the core.
    const uint32_t Answer = Bootloader::CrcLengthOk(Length, APP_SIZE)
                                ? AppDigest(Length)
                                : Bootloader::CrcRefusalValue(Length);
    // The answer is built IN PLACE in the received frame, like HandleJump's ack: both directions are
    // header-only, so bytes 0 and 6 already hold the frame markers and only the body and the control
    // byte change. It saves the static response buffer and its two marker stores - 8 B of a region
    // that has none (measured).
    memcpy(Frame + 2, &Answer, 4);
    Bootloader::WriteControl(Frame, Bootloader::CMD_DIGEST_RESP, Bootloader::DIGEST_RESP_SIZE);
    SendRaw(Frame, Bootloader::DIGEST_RESP_SIZE);
}

// Blanks the 64-byte page named by the offset - the erase the write path no longer performs.
// The offset must be PAGE-ALIGNED; a misaligned one is refused with the flag and blanks nothing
// (Bootloader::ErasePage). One page per request: the tool owns the loop. The answer is the page,
// flagged when it is not blank, so an ack always means the page can be programmed.
static void HandleErase(uint32_t Offset)
{
    uint8_t Resp[Bootloader::ERASE_RESP_SIZE];
    Bootloader::EncodeEraseResponse(Bootloader::ErasePage<DasFlash>(Offset, APP_CODE_SIZE), Resp);
    SendRaw(Resp, sizeof(Resp));
}

// ---------------------------------------------------------------------------
// Entry
// ---------------------------------------------------------------------------

// The jump to the app never returns, so the compiler must not keep a return path (or its register
// save) for it: the app's reset vector takes the core over completely. `__builtin_unreachable()`
// says so after the call, which is dead code either way - it was a `for (;;)` the compiler emitted
// after a call that cannot come back, and the 2 KB region has no room for dead code (4 B).
static void JumpToApp() __attribute__((noreturn));
static void JumpToApp()
{
    __disable_irq();
    // No USART1 shutdown here: the launch happens at reset, BEFORE SetupUart, so the port is
    // still at its reset value and the app's own startup configures it. (Writing CTLR1 here
    // measured 20 B of the 2 KB region for an instruction pair that cannot run.)
    // The app's own startup sets sp/gp/mtvec; a plain jump to its reset vector is enough.
    ((void (*)(void))APP_BASE)();
    __builtin_unreachable();
}

// Answer the jump (0b1011) and then leave for the app. The ack is built IN PLACE in the frame the
// node just received: both directions are header-only, so bytes 0 and 6 already hold the frame
// markers and only the control byte changes - a compile-time constant (HeaderControlZeroOffset),
// since the offset slot is "Ignored" in both directions (Docs/Services/Bootloader.md) and the
// request the core sends carries zero there. SendRaw returns only after the frame's TC flag, the
// RS485 direction pin back to RX and the echo drain, so the ack is on the wire before JumpToApp()
// re-points the core: a queued hand-off would be cut off by the jump. A node that never answers is
// what the core's 0x03 deadline reports, instead of an expected silence.
//
// Known narrow gap, measured: a NON-conforming sender that puts a nonzero value in the ignored
// offset slot gets an ack whose parity covers a zero offset, so that ack would not decode. The
// core's EncodeJumpRequest always sends zero, so the product path is exact. Recomputing the parity
// instead costs 12 B this region does not have - 2044/2048 with this form, 2056/2048 with it.
static void HandleJump(uint8_t *Frame)
{
    Frame[1] = Bootloader::HeaderControlZeroOffset(Bootloader::CMD_JUMP_RESP);
    SendRaw(Frame, Bootloader::READ_REQ_SIZE);
    JumpToApp(); // does not return
}

// The frame loop: serve until reset. Split out so the published entry below runs the same loop the
// button path does instead of a second copy of it.
static void Serve()
{
    for (;;)
    {
        uint8_t Frame[Bootloader::MAX_FRAME_SIZE];
        uint8_t Cmd = ReceiveFrame(Frame, 2000000u); // 2 s per frame
        if (Cmd == Bootloader::INVALID) continue;

        uint32_t Offset = Bootloader::Offset(Frame);
        if (Cmd == Bootloader::CMD_IDENTIFY_REQ)
            HandleIdentify();
        else if (Cmd == Bootloader::CMD_WRITE)
            HandleWrite(Offset, Bootloader::Payload(Frame));
        else if (Cmd == Bootloader::CMD_READ_REQ)
            HandleRead(Offset);
        else if (Cmd == Bootloader::CMD_ERASE_REQ)
            HandleErase(Offset);
        else if (Cmd == Bootloader::CMD_JUMP_REQ)
            HandleJump(Frame);
#ifndef BL_DIGEST_READ_HOOK
        // The bench build reaches the same AppDigest through the read hook below (its carrier
        // frame), so it leaves this dispatch out to stay inside the 2 KB.
        else if (Cmd == Bootloader::CMD_DIGEST_REQ)
            HandleDigest(Frame);
#endif
    }
}

// ---------------------------------------------------------------------------
// Published entry (contract)
// ---------------------------------------------------------------------------
// The app jumps here to hand the node back to the bootloader without a reset: the address is
// Bootloader::BL_ENTRY_ADDR (0x7FC), where `.bootentry` holds the jump to this function - the
// stub lives in the last word of the region so the entry does not have to fit in the free tail.
// It skips the button test and the settle delay (the app decided), and does what the C startup
// would have done for the bootloader's own RAM statics: the app has been using that RAM. LastWritten
// is the only one read before it is written (every frame buffer is filled whole before its send),
// and a stale value would name a garbage offset in a refused write's ack.
//
// Interrupts go off first: the app leaves USART1's RXNE interrupt enabled and its own ISR would
// steal the bytes this loop polls for. The port needs nothing beyond SetupUart's CTLR1 write - the
// app's CTLR2/CTLR3 are 0 and its BRR is the same 104, so the frames match. SysTick is already
// running the way SendRaw counts on (the app sets CTLR |= 0x05 too).
extern "C" void BootloaderEntry(void)
{
    __disable_irq();
    LastWritten = 0xFFFFFFFFu;
    SetupUart();
    FlashUnlock();
    GPIOD->BSHR = (1u << 0); // white LED on
    Serve();
}

// The 4-byte contract stub: the app calls Bootloader::BL_ENTRY_ADDR and lands here. Pinned by
// --section-start=.bootentry=0x7FC in platformio.ini; scripts/bootloader_entry_check.py fails the
// build if this is not at that address or the image has grown into it. The linked row is 2 B
// (`jal <BootloaderEntry>`), RVC having a short form for a call this close.
extern "C" void BootloaderEntryStub(void);
__attribute__((section(".bootentry"), used, noinline)) void BootloaderEntryStub(void)
{
    BootloaderEntry();
}

int main(void)
{
    SysTick->CTLR |= 0x05; // 48 MHz core clock; the framework startup already ran SystemInit

    RCC->APB2PCENR |= RCC_APB2Periph_GPIOC | RCC_APB2Periph_GPIOD;

    // Button PC0 (pull-up, active low) and white LED PD0 (active high).
    GpioInPU(GPIOC, 0);
    GpioOutPP(GPIOD, 0);
    GPIOD->BCR = (1u << 0);

    // Let the pull-up settle, then sample the button: released (high) launches the app.
    // Counted on SysTick (48 MHz core clock) like SendRaw's silence window, not as a loop of
    // iterations whose cost depends on what the compiler emits for it.
    {
        uint32_t SettleStart = SysTick->CNT;
        while ((uint32_t)(SysTick->CNT - SettleStart) < 20000u * CYCLES_PER_US) {}
    }
#ifndef BOOTLOADER_FORCE
    // BOOTLOADER_FORCE (test hook) skips the button check so the RSBus update path can be
    // exercised without physically holding PC0.
    if (GPIOC->INDR & (1u << 0))
        JumpToApp();
#endif

    // Bootloader mode: white LED on, unlock the flash controller for the whole session, then
    // serve frames until reset. The same entry the app jumps to, so there is one setup path.
    BootloaderEntry();
}

#endif // BOOTLOADER_BUILD
