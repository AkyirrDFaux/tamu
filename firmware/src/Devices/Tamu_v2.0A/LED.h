#include "driver/gpio.h"
#include "esp_attr.h"
#include "soc/gpio_struct.h"
#include "soc/gpio_reg.h"
#define NOP4() __asm__ volatile("nop; nop; nop; nop;")
#define NOP8() \
    NOP4();    \
    NOP4();
#define NOP16() \
    NOP4();     \
    NOP4();     \
    NOP4();     \
    NOP4();
#define NOP32() \
    NOP16();    \
    NOP16();
#define NOP36() \
    NOP16();    \
    NOP16();    \
    NOP4();
#define NOP64() \
    NOP16();    \
    NOP16();    \
    NOP16();    \
    NOP16();
#define NOP108() \
    NOP64();     \
    NOP32();     \
    NOP8();      \
    NOP4();
#define NOP144() \
    NOP64();     \
    NOP64();     \
    NOP16();

// Bit-banged WS2812 driver (reference timing from the working datasheet LED.h: a
// continuous bit-bang, no inter-bit gaps, reset latch at the end). Sends up to two
// strips (pins 0, 3) IN PARALLEL: the data lines share one timeline, so both chains
// update in the wire time of a single chain. Per bit-slot both pins start high; pins
// carrying a "0" drop low at T0H (~0.4us) and pins carrying a "1" drop at T1H (~0.8us),
// so each pin sees its own T0/T1 waveform.
class LEDDriver
{
private:
    uint32_t PinMaskA; // primary strip
    uint32_t PinMaskB; // secondary strip (0 when unused)

public:
    // pinB is optional: -1 keeps the driver single-strip (SendParallel with a zero LengthB).
    LEDDriver(int PinA, int PinB = -1)
        : PinMaskA(1ULL << PinA), PinMaskB(PinB >= 0 ? (1ULL << PinB) : 0) {}

    // Configures the WS2812 data pin(s) as outputs (same config as the reference
    // working driver: pull-up off, pull-down on, interrupts disabled).
    void Setup()
    {
        gpio_config_t IoConf = {
            .pin_bit_mask = (uint64_t)PinMaskA | PinMaskB,
            .mode = GPIO_MODE_OUTPUT,
            .pull_up_en = GPIO_PULLUP_DISABLE,
            .pull_down_en = GPIO_PULLDOWN_ENABLE,
            .intr_type = GPIO_INTR_DISABLE,
        };
        gpio_config(&IoConf);
    }

    // Sends `LengthA` pixels to strip A and `LengthB` to strip B in parallel (pins A and B). Each
    // bit-slot drives both data lines from `PixelsA`/`PixelsB`: both go high, then pins carrying a
    // "0" drop at T0H and pins carrying a "1" drop at T1H (see class comment). The frame lasts as
    // long as the LONGER strip; a strip shorter than that is fed black past its own last pixel, so
    // the two panels keep independent sizes (their buffers are sized from their own layouts, and
    // neither may be read past its end). Reorders channels to GRB and finishes with a shared reset
    // latch.
    //
    // TIME: the bit slot is blocking, inside a critical section - 24 bits per pixel at ~1.25 us per
    // bit (NOP36/NOP108/NOP64 at 160 MHz), i.e. ~30 us per pixel, the same for both strips because
    // they share the timeline. A frame costs 30 us * max(LengthA, LengthB): 256 px ~ 7.7 ms,
    // 1024 px ~ 31 ms, 2048 px ~ 61 ms, the 4096 px ceiling (Vysi1Display::MaxLeds) ~ 123 ms. That,
    // not RAM, is what bounds a panel: the main loop's Sleep(2) heartbeat becomes a small fraction
    // of the pass, so bus polls, script passes and the RefreshRate the display reports all stretch
    // by the frame time.
    void IRAM_ATTR SendParallel(ColourClass *PixelsA, uint16_t LengthA, ColourClass *PixelsB, uint16_t LengthB)
    {
        uint32_t Mask = PinMaskA | PinMaskB;
        static portMUX_TYPE Mux = portMUX_INITIALIZER_UNLOCKED;
        // A pixel a shorter strip does not have: black, so its chain latches "off" past its end.
        const ColourClass Blank(0, 0, 0, 0);
        const uint16_t Length = LengthA > LengthB ? LengthA : LengthB;

        portENTER_CRITICAL(&Mux);

        for (uint16_t i = 0; i < Length; i++)
        {
            const ColourClass &Pa = (i < LengthA) ? PixelsA[i] : Blank;
            const ColourClass &Pb = (i < LengthB) ? PixelsB[i] : Blank;
            // Explicitly order GRB for WS2812 compatibility
            uint8_t DataA[3] = {Pa.Green, Pa.Red, Pa.Blue};
            uint8_t DataB[3] = {Pb.Green, Pb.Red, Pb.Blue};

            for (uint8_t Ch = 0; Ch < 3; Ch++)
            {
                uint8_t ByteA = DataA[Ch];
                uint8_t ByteB = DataB[Ch];
                for (int8_t Bitpos = 7; Bitpos >= 0; Bitpos--)
                {
                    bool Ba = (ByteA >> Bitpos) & 1;
                    bool Bb = (ByteB >> Bitpos) & 1;

                    GPIO.out_w1ts.val = Mask; // both data lines high
                    if (Ba != Bb)
                    {
                        // Mixed bits: "0"-pin drops at T0H (~400ns, NOP36), "1"-pin at
                        // T1H (~800ns from the start, NOP144), then both stay low for the
                        // shared tail (T1L ~450ns). Each pin sees its own T0/T1 waveform.
                        uint32_t Drop0 = (Ba ? 0 : PinMaskA) | (Bb ? 0 : PinMaskB);
                        uint32_t Drop1 = (Ba ? PinMaskA : 0) | (Bb ? PinMaskB : 0);
                        NOP36();
                        GPIO.out_w1tc.val = Drop0;
                        NOP108();
                        GPIO.out_w1tc.val = Drop1;
                        NOP64();
                    }
                    else if (Ba)
                    {
                        // both "1": T1H high (NOP144), T1L low (NOP64)
                        NOP144();
                        GPIO.out_w1tc.val = Mask;
                        NOP64();
                    }
                    else
                    {
                        // both "0": T0H high (NOP36), T0L low (NOP144)
                        NOP36();
                        GPIO.out_w1tc.val = Mask;
                        NOP144();
                    }
                }
            }
        }
        portEXIT_CRITICAL(&Mux);
        esp_rom_delay_us(80); // Reset Latch
    }
};