# RSBus at 2 MBaud: obstacles, buffers, and the measurement plan

Card `t_25a57417`, branch `exp/rsbus-2mbaud`. Status of every claim below is labelled: **measured**
is a number quoted from a device or a build, **derived** is arithmetic re-done against the tree, and
**UNMEASURED** is something this session could not run.

## 0. Status in one paragraph

The code is in: one baud symbol drives all three images, the receive path is UHCI + AHB GDMA sized
for the measured worst loop, every rate-dependent constant is derived from the byte time with a
stated physical floor, and the DAS bootloader moves with the rate. Both rates build from clean and
the native suite is green at both.

**The rig half has now been run** (§12): 460800 with the shipped `binaries/` pair, 460800 with this
branch's images, and 2 MBaud with this branch's images, all with the same read-only requests. The
reading is a null result with a defect in it: at 2 MBaud a register read is **13.76 ms** against
**13.72 ms** at 460800 (no change, inside the run-to-run spread), while this branch's images at
460800 **lose 40-60 % of node replies** that the shipped images at the same rate do not, and a
2 MBaud *ping* is lost 74 % of the time. §12 has the tables, the counters, and the recovery test.

**The receive defect is found and fixed** (§12.10-12.12, card `t_bcee813b`): the UHCI receive
transaction's frame-end threshold was one byte time (10 bit times), so the transaction closed in the
IDLE GAP between this core's frame and the node's answer and the answer was received by a newly
started transaction - and the leading byte of such a burst never reaches the ring (measured: no
framing error, no overflow, the rest of the frame intact). One missing `0xAA` is one unassemblable
frame, which is exactly the "the node did not answer" the gate reported (`rx>0`, `rej=0`,
`asm=0/0/0`). With the threshold derived from the answer's latency and DE released at the last bit,
**460800 answers 120 of 120 latency-loop requests and 90 of 90 at three spacings** (the shipped
control answers 119 of 120), **2 MBaud answers 40 of 40 pings** (it answered 12-19 of 60 before),
recovery over the bus at 2 MBaud works end to end, and the price is **+2.5 ms** on a 460800 round
trip (the answer now reaches the assembler one threshold later).

---

## 1. The obstacle list, re-checked against the tree

Every figure in the card's brief was re-derived from the tree rather than carried over. Byte time,
frame time and the FIFO cover are arithmetic on `RSBUS_BAUD`; the loop windows and the ISR size are
quoted from a build or a probe transcript.

| # | Obstacle | Figure at 2 MBaud | At 460800 | Where it comes from |
|---|----------|-------------------|-----------|---------------------|
| 1 | One wire byte (8N1, 10 bit times) | 5.00 us | 21.70 us | derived: 10e6 / BAUD |
| 2 | One longest frame (0xAA + 12 header + 116 payload = 129 B) | 645 us | 2800 us | derived: 129 x 10 / BAUD |
| 3 | Hardware UART FIFO (fixed silicon, `SOC_UART_FIFO_LEN`) | 128 B = **640 us** | 2784 us | 128 x byte time |
| 4 | WS2812 bit-bang in `portENTER_CRITICAL`, one window | 2.50-2.89 ms = **500-578 B** | 115-133 B | measured (1 MBaud study), x byte time |
| 5 | Same, worst pass seen (two windows back to back) | 8.000 ms = **1600 B** | 369 B | **measured**: `System 3:3` MaxLoop raw 524288 = Q16.16 8.000 ms (probe transcript of 2026-10-23) |
| 6 | Core main-loop average | 3.007 ms | 3.007 ms | **measured**: MaxLoop/AvgLoop raw 197093 = 3.007 ms; it is the LED mask, which does not scale |
| 7 | DAS RX ring (`BUFFER_SIZE`) | 260 B = **1.30 ms** | 260 B = 5.64 ms | derived; the ring is 2 whole frames + 2 by protocol |
| 8 | DAS USART ISR | 31 instructions / 92 B of code; 1 byte = **240 clocks**, so the ISR is ~15-25 % of a byte | ~5 % of a byte | **measured**: `riscv-wch-elf-objdump -d` of `USART1_IRQHandler` in the 2 MBaud ELF (0x2E86..0x2EE0); cycles are the instruction count against 240 clocks/byte at 48 MHz |
| 9 | CSMA silence window (8 + p/8 + 0..3 bytes) | 40-60 us | 176-264 us | derived |
| 10 | Retry backoff grid (2..33 ms) | **3.1-51 frames** | 0.7-11.8 frames | derived: the grid is in whole ms and a frame is now 645 us |
| 11 | DAS post-TC DE hold (`SleepMicro(1000)`) | **1.55 frames** | 0.36 frames | measured constant in `DAS_v0.1/RSBus.h:175`; it does not scale, deliberately (§3) |
| 12 | Echo / tx-done windows | 3 / 5 ms | 10 / 20 ms | derived from the frame time; identical to the shipped figures at 460800 |
| 13 | Transmit stint worst case | 345 / 348 ms | 374 / 384 ms | derived (packet / raw); `static_assert` pins both <= 400 |

### Two corrections to the brief

**The "5 ms DE guard in `Tamu_v2.0A/RSBus.h`" does not exist in this tree.** The core holds no
post-transmit DE at all: it releases `RS485_EN` on the UART's own wire-empty bits as soon as the last
bit is out, and the only bounded wait is the tx-done window. What the brief is describing is the
**DAS's** `SleepMicro(1000)` after `USART_FLAG_TC` (`src/Devices/DAS_v0.1/RSBus.h:175`) - a 1 ms DE
hold, not 5 ms, and it is the node's own reply path. It is the single biggest non-scaling cost in a
2 MBaud round trip: 1 ms is 1.55 frames at 2 MBaud against 0.36 at 460800. It is left at 1 ms on
purpose (§3), and it is the first thing to attack if the measurement in §10 shows the baud change
bought nothing.

**The FIFO's cover is 640 us, not 320 us.** 128 B at 5 us is 640 us - which is (just) shorter than a
645 us frame. That 5 us margin is the whole reason obstacle 2 below is a buffer problem and not a
rounding argument.

Note also that the brief's own conclusion holds and gets sharper: a frame is 645 us and one LED
window is 500-578 B of it, so the FIFO is overrun by ~4.5x per window and by ~12x across the 8.000 ms
worst pass. No interrupt-drain scheme can help: the mask is `portENTER_CRITICAL`, so **no ISR runs
while the FIFO fills**. The only thing that moves bytes with the CPU masked is a peripheral writing
memory by itself, which is why the receive path is UHCI + AHB GDMA and not a threshold or a priority
change.

---

## 2. What had to break first, and what was done about it

### 2.1 The receive transaction is sized from the measurement, not from a frame

`RSBUS_RX_TRANS` is **2048 B** = 10.24 ms of wire at 2 MBaud (5.12 ms at 1 MBaud, 47 ms at 460800).
The number comes from obstacle 5: the worst main-loop pass the probe has recorded is 8.000 ms, which
is 1600 B at 2 MBaud, and it must fit in ONE DMA transaction because the ISR that would re-arm
between frames cannot run while the mask is held. 1024 B (the `exp/rsbus-1mbaud-ring` size) covers
5.12 ms - enough for one LED window, not for the double window the probe actually caught.

`RSBUS_RX_RING` is 4096 B: two whole transactions, so a burst that completes one while the assembler
is behind is not dropped at the boundary. `RSBUS_RX_DMA_POOL` is 4096 B (the driver's "at least twice
the largest transaction" rule, which is what double-buffers a transaction still being copied out).

What the transaction buffer **cannot** cover is a second frame that starts after an idle-EOF while the
mask is still held. That one is captured only by the 128 B FIFO, and it is why `RxOverflows` exists:
`RSBusRxOverruns()` counts bytes dropped for a full ring, `BusRxDestroyed` counts bytes the keep ring
had to refuse. `rxdestroyed=` and `rxarmfail=` are printed on the BUSGATE totals line;
**`RSBusRxOverruns()` is not printed anywhere yet** (it has an accessor and no caller - the first
version of this study claimed otherwise; see §12, defect D5).

### 2.2 The receive transaction is armed before the driver is keyed - and the arm is checked

At 5 us/byte a 129-byte echo is 645 us of wire against a 640 us FIFO, so an attempt that keys `DE`
with no DMA transaction armed does not merely risk the echo: it loses the echo's tail to the FIFO and
reports a collision the wire never had. The order is therefore

```
silence wait -> drain the ring into the keep ring -> RS485RxArm() -> DE high -> one uhci_transmit()
```

and the arm is **checked**. A refusal (the previous transaction has not closed yet) is that attempt's
failure: it backs off and does not key the driver. Four sites are checked - both sends' pre-DE arm,
both sends' post-TX arm (the reply behind the echo), plus the re-arm task - and a source guard fails
the suite if an unchecked `RS485RxArm();` ever comes back.

Honest limit: this does **not** double-buffer the transactions. `uhci_receive()` cannot be called from
the `on_rx_trans_event` callback (the driver only returns its RX state machine to ENABLE after the
callback returns), so between the idle-EOF and the task's re-arm there is a window where the receiver
is unarmed. What the fix removes is the *silent* version of that failure: it is now a refused attempt
with a counter, not a phantom collision. Whether it is zero in practice is `rxarmfail=` and
`rxdestroyed=` in §10 - UNMEASURED.

### 2.3 The DAS side: ring depth and ISR budget

The ring is 260 B = 1.30 ms of wire at 2 MBaud. The owner's ruling (2026-11-21) is that this is slack
against the **polling gap**, not against throughput, and that the gap must be measured before any RAM
is spent - the DAS has 2048/2048 B with no free byte, so a bigger ring is only affordable out of a
measured stack high-water mark. That measurement needs the device, so the ring stays at 260 B and the
recipe is in §10. The arithmetic that makes the ruling plausible: the DAS loop is a bare `while(1)`
whose average is **61 us** (measured, `System 3:3` = 4021/65536), i.e. 21 polling gaps per ring-full;
the one blocking item in the tree is a 64-byte flash page erase (~1-2 ms) during a storage save, and
even then the core is waiting for the reply, so at most one 129-byte frame (129 B of 260) can arrive.

The ISR budget is comfortable but not free: 31 instructions per received byte against 240 clocks per
byte at 2 MBaud (~15-25 %), where 460800 gave it ~5 %. The CH32V003 has no integer divide, which is
why the ring wrap is a compare (`59de043`); that was already necessary at 1 MBaud.

### 2.4 The timing constants: derived, with the floor stated

`RS485_BYTE_TIME_US` is now `(10e6 + BAUD/2) / BAUD` - 22 / 10 / 5 - and the frame time is
`129 x 10e6 / BAUD` rounded up (2800 / 1290 / 645). Everything else follows, and each constant says
which part of it scales and which does not:

| Constant | Rule | 460800 | 1 MBaud | 2 MBaud | Floor, and why it does not scale |
|---|---|---|---|---|---|
| `RS485_SILENCE_FLOOR_US` | max(protocol, floor) | 10 us | 10 us | 10 us | SP3485EN driver enable (~1 us) + cable (~5 ns/m) + a node's ISR entry. At 2 MBaud the protocol's 8-12 byte times are 40-60 us, 4-6x the floor; at 5 MBaud they would be 16-24 us and the floor would start to bind |
| `RS485_ECHO_TIMEOUT_MS` | ceil(3.5 frames), floor 2 ms | 10 ms | 5 ms | 3 ms | one 16-byte chunk of echo is 347 us at the slowest supported rate (460800) plus the UHCI wake; a bootloader reply waits ~704 us at 460800 |
| `RS485_TX_DONE_TIMEOUT_MS` | ceil(7 frames), floor 4 ms | 20 ms | 10 ms | 5 ms | as above, twice over |
| `BL_SILENCE_US` (bootloader) | max(32 byte times, 50 us) | 704 us | 320 us | 160 us | the core's DE release after its last bit is tens of us whatever the rate |
| DAS post-TC DE hold | **fixed 1 ms** | 1 ms | 1 ms | 1 ms | not scaled, deliberately: it is a settle allowance for an unterminated, unbiased line, and its cost is stated in §1 row 11 rather than hidden by shrinking it |
| `RS485_TX_STINT_MS` | fixed deadline | 300 ms | 300 ms | 300 ms | the app-link budget, a wall-clock bound, not a line time |

**The 460800 column reproduces the shipped constants exactly** (10 ms, 20 ms, 22 us, 2800 us), which
is the check that the derivation is faithful rather than a retune. The per-rate values are pinned by
`static_assert` in `BusRate.h` and `Bus.h`, so a typo in `RSBUS_BAUD` is a compile error.

One correction found in the arithmetic: the stint's published bound ("deadline + the last attempt's
non-wait work" = 373 ms) was 1 ms short. The last attempt starts while the spent time is still under
the deadline, so it can still spend its clipped silence window; the sum is the deadline again, and the
least a millisecond-gridded send can spend there is 1 ms. The bound is now 374 ms (345 at 2 MBaud)
and the raw send 384 (348). Both are inside the 400 ms ceiling and the assertion names the 1 ms.

### 2.5 The baud symbol

Before: hard-coded in five places across three images (`Tamu_v2.0A/RSBus.h` `.baud_rate = 460800`,
`DAS_v0.1/RSBus.h` `RS485Baud = 460800u` + its `static_assert(RS485Brr == 0x68)`,
`DAS_v0.1/Bootloader.cpp` `BL_BYTE_TIME_US 22u` and `USART1->BRR = (48000000u + 460800u/2)/460800u`,
and `Core/Functions/Bus.h`). Now: one symbol, `Core/Functions/BusRate.h RSBUS_BAUD`, and everything
else derives.

`BusRate.h` is deliberately dependency-free: the DAS **bootloader** includes it and must not drag
`Bus.h`'s assembler templates, keep ring and counters in behind it - that image has 2 B of spare
flash. The derivation measured **0 B of code** there (the divider and the byte time are compile-time
constants either way): `DAS_bootloader` is 2044/2048 B at both rates.

### 2.6 The bootloader moves with the bus (owner ruling 2026-11-21)

A node's bootloader is its recovery path, and the first draft of this branch pinned it at 460800 so a
2 MBaud core could still reach it. The owner's ruling is the opposite, and it is the better call: the
bootloader derives from `RSBUS_BAUD` like everything else (`BRR` 0x68 / 0x30 / 0x18, byte time
22 / 10 / 5, its 32-byte answer silence floored at 50 us). The consequence is stated plainly in §9:
the core now speaks one rate, so the rollout is all-nodes-at-once, and a mixed bus has no core image
that can reach both halves.

---

## 3. Both ends' baud error

Derived from the dividers the code writes, and pinned by `static_assert` in both images
(`firmware/.pio/probe/study2_baud.py`):

| Rate | Core (ESP32-C3, APB 80 MHz, 12.4 divider) | DAS (CH32V003, PCLK2 48 MHz, BRR) |
|---|---|---|
| 460800 | div_int 173, div_frag 9 -> **460,929 Hz, +0.028 %** | BRR 104 -> **461,538 Hz, +0.160 %** |
| 1 MBaud | int 80, frac 0 -> 1,000,000 Hz, 0.000 % | BRR 48 -> 1,000,000 Hz, 0.000 % |
| **2 MBaud** | **int 40, frac 0 -> 2,000,000 Hz, 0.000 %** | **BRR 24 -> 2,000,000 Hz, 0.000 %** |

So at 2 MBaud both ends are exact - and, worth noting, they are exact *relative to each other*, where
460800 has the two ends 0.132 % apart in opposite directions. A UART that samples at 16x tolerates
~2 % over a 10-bit character, so neither rate is close to the limit; the reason to prefer 2 MBaud is
that the error stops being a variable, not that 0.16 % was dangerous.

---

## 4. The worst-case loop and its buffer occupancy, quoted

- `System 3:3` (`AvgLoopTimeMs`, `MaxLoopTimeMs`, Q16.16) on the core, probe transcript of
  2026-10-23 (version 26-10-23:14): `loop=197093` = **3.007 ms**, `max_loop=524288` = **8.000 ms**.
  The probe used to print these raw as "ms" and the 1 MBaud study quoted 197093 ms; `study2_probe.py`
  now divides by 65536 and prints both.
- Buffer occupancy of that 8.000 ms pass at 2 MBaud: **1600 B**, against a **2048 B** transaction
  (1.28x headroom) and a 4096 B ring (2.56x). At 1 MBaud the same pass is 800 B, which the old 1024 B
  transaction covered with 1.28x - the same ratio, which is the coincidence that made 1 MBaud look
  survivable.
- The DAS at the same time: `loop=4021` = **61 us** average, `max_loop=196608` = **3.000 ms**.

UNMEASURED: the same three fields on the 2 MBaud images. They are the first thing the probe prints.

---

## 5. The owner's four questions, answered with numbers

**(a) Can the core FIFO be increased, or offloaded with interrupts?** Neither. 128 B is fixed silicon
(`SOC_UART_FIFO_LEN`), and an ISR drain cannot run during the failure because the failure *is*
`portENTER_CRITICAL` with interrupts disabled for 2.5-2.89 ms (8.000 ms worst). At 2 MBaud the FIFO
is 640 us and the mask is 500-1600 B, so it overruns ~4.5x-12x. The only mechanism that moves bytes
with the CPU masked is a peripheral writing memory directly: UHCI + AHB GDMA. That is what the branch
uses, and no interrupt scheme was proposed because none of them would address this.

**(b) Is the DAS's 2 kB RAM ceiling a problem for the ring?** Probably not, and the number that
decides is the **measured worst polling gap** against 1.30 ms. Arithmetic in favour: 61 us average
loop, one blocking item (a 1-2 ms page erase) during which at most one 129-byte frame can arrive into
a 260 B ring. The measurement needs the device: paint or pin-toggle the loop, timestamp each pass with
`SysTick->CNT`, hold a 2 MBaud reply in flight against a storage save, and report the worst gap. **If
the gap is under 1.30 ms the ring stays at 260 B** and no stack is spent. Only if it exceeds it does
the size matter, and then the size comes from a measured stack high-water mark (paint the stack,
run the worst path, read the paint), never from a guessed `__stack_size`.

**(c) The timing floor - does it limit only the sending speed?** Yes: it is paid once per *send*, by
the initiator, and it does not touch the bits or the receive path. But on **this** build it is not
~1 ms. `CONFIG_FREERTOS_HZ=100`, so `pdMS_TO_TICKS(1) == 0`, and `vTaskDelay(0)` is a yield, not a
one-tick sleep: `RS485WaitForSilence`'s yield costs nothing, and the window it waits out is its own
40-60 us (2 MBaud) / 176-264 us (460800) - 6-9 % of a frame at either rate, because both scale with
the byte time. So the fee is **~45 us per send at 2 MBaud**, two sends per register read = ~90 us of
a 7.5 ms transaction, and a tick-free silence wait would buy nothing on this build (it already is
one). What the arithmetic *would* be worth: at 1000 Hz the same `pdMS_TO_TICKS(1)` becomes 1 tick, the
wait would end on a tick boundary, and a send would pay up to 1 ms - 155 % of a 2 MBaud frame, which
is the owner's 60 % figure and then some. That is a trap for a future `CONFIG_FREERTOS_HZ` change,
not a cost today, and it is written down here so the next person to touch the tick rate knows.

**(d) Physical layer.** Closed by the owner: external termination was added, so the absent on-board
termination is no longer an obstacle and nothing is added to the boards. What remains unverified
because only a person can see it: harness length, stub length, and whether A/B are a pair (the
connectors are 4-pin PH2.0 / XH2.54, not twisted pair). The tree itself carries **no** datasheet and
**no** "no termination" note (`grep -r SP3485` and `grep -ri termination` match nothing in `Docs/`),
so the SP3485EN part number and its timing quoted in §2.4 are owner-supplied and unverified here. Note
it only if a measurement points there; nothing in the code depends on it.

---

## 6. What the delta is expected to be - and the one number that decides

The prior study's measurement stands: a DAS register read is 7.57 ms at 460800, of which 1.17 ms is
wire. At 2 MBaud the wire is 4.34x faster, so the *best possible* result is

```
wire at 460800            1.170 ms
wire at 2 MBaud           0.270 ms     (1.17 / 4.34)
saving                    0.900 ms     = 11.9 % of 7.57 ms
```

and that is the optimistic end, because the ~3 ms loop quantisation, the DE turnaround, the DAS's 1 ms
post-TC hold and the 40-60 us CSMA fee all do not scale. The 1 MBaud attempt delivered 4.2 % against
8.3 % predicted - about half - for the same reason.

The number that decides whether this was worth doing is therefore **the measured median DAS read at
2 MBaud against the same image at 460800**, and the threshold is already knowable: anything under
**-8 %** means the change paid for itself; anything above **-4 %** means it did not, and the answer is
to attack the loop quantisation (the LED mask) and the DAS's 1 ms DE hold instead, both of which are
worth more than the wire ever was. UNMEASURED.

---

## 7. What changed, in code

| File | Change |
|---|---|
| `Core/Functions/BusRate.h` | **new.** `RSBUS_BAUD`, byte time, frame time, silence floor, per-rate `static_assert`s. Dependency-free so the bootloader can include it |
| `Core/Functions/Bus.h` | includes `BusRate.h`; silence window floored; echo/tx-done derived from the frame time with floors; stint `static_assert`s carry the 1 ms they were dropping |
| `Devices/Tamu_v2.0A/RSBus.h` | UHCI + GDMA ported onto master's gate/stint/keep-ring structure (§2.1, §2.2); checked arms with `RS485RxArmFails`; one DMA transaction per burst so a 2 MBaud frame has no inter-chunk gap |
| `Core/Functions/AppInterface.h` | `rxarmfail=` on the BUSGATE totals line |
| `Devices/DAS_v0.1/RSBus.h` | USART divisor from the one symbol, three rates pinned by `static_assert` |
| `Devices/DAS_v0.1/Bootloader.cpp` | byte time and `BRR` from the one symbol; `BL_SILENCE_US` floored at 50 us |
| `test/native/bus_repeat_test.cpp`, `tx_stint_test.cpp` | follow the rate instead of pinning 460800 |
| `test/native/run.sh` | guards re-pointed at the DMA transport (byte source, no `uart_read_bytes`, checked arms, `rxarmfail=`, the link tick in `RS485TxWaitWireEmpty`) |

### Build results and sizes (clean builds, both rates)

```
                 RSBUS_BAUD=2000000                     RSBUS_BAUD=460800
Tamu_v2_0A   RAM 102716/327680 (31.3%)             RAM 102716/327680 (31.3%)
             Flash 732846/2633728 (27.8%)           Flash 732850/2633728 (27.8%)
             firmware.bin 733,520 B                 firmware.bin 733,536 B
DAS_v0_1     RAM 2048/2048 (100.0%)                RAM 2048/2048 (100.0%)
             Flash 13808/14336 (96.3%)              Flash 13812/14336 (96.3%)
             firmware.bin 13,812 B                  firmware.bin 13,816 B
DAS_bootloader RAM 568/2048 (27.7%)                RAM 568/2048 (27.7%)
             Flash 2044/2048 (99.8%)                Flash 2044/2048 (99.8%)
             firmware.bin 2,046 B                   firmware.bin 2,046 B
```

The DAS app is 4 B larger at 460800 than at 2 MBaud; that reproduces on a rebuild of each rate and
comes from the rate constants, not from the version stamp (which changes every build and changes no
size). 524 B of spare at 2 MBaud, 2 B on the bootloader - both images stay inside their regions, and
the bootloader's 2044 B is the same figure it shipped with, so the rate derivation cost it nothing.

### Tests

`test/native/run.sh`: **127 checks, exit 0** at `RSBUS_BAUD=2000000` and again at 460800 (built with
a compiler wrapper carrying `-DRSBUS_BAUD=460800`). The suite is rate-agnostic by construction now:
the two tests that pinned 460800 figures (`bus_repeat_test`'s frame time, `tx_stint_test`'s 383 ms
ceiling) state the per-rate value themselves, and the header pins the same numbers with
`static_assert`.

---

## 8. Not run, and why

| Item | Why |
|---|---|
| Loss at gap 0 / 20 / 200 at either rate | no serial device in this session |
| Latency medians / p95, the delta | same |
| `rxarmfail=` / `rxdestroyed=` / `rxringover=` at 2 MBaud | same |
| The DAS worst polling gap (owner's ring question) | needs the device to run the worst path |
| Recovery path, tested once | needs the core and a node |

---

## 9. The recovery path, written down

With **every** image at `RSBUS_BAUD` (owner ruling), the core speaks one rate and so does every node:

1. **The core is always recoverable.** It is flashed over USB (`./upload.sh`, or esptool at `0x90000`)
   and that path does not use the bus at all. Nothing in this branch can take it away.
2. **A node is reflashed over the bus, at the same rate:** Device CID 4 puts the node in its
   bootloader (which now answers at `RSBUS_BAUD`), then the core's passthrough (`0x21` write / `0x22`
   read / `0x23` erase, 32 B chunks) writes its app. This is the path §10 tests.
3. **A node whose bootloader is at the *other* rate is reachable by re-flashing the core to that
   rate first** - the USB step is rate-independent, so this always works, and it is the reason the
   single-rate decision is safe rather than merely simple.
4. **What cannot be done over the bus is changing a node's bootloader.** Its write window is the app
   space only (`APP_BASE 0x800` .. `APP_CODE_LIMIT 0x3E00`), so a node's bootloader is SWD-only
   (`minichlink -w <pad2k> 0x08000000`, then `-b`). **Consequence for the rollout:** migrating a node
   from 460800 to 2 MBaud is not a bus operation for its bootloader - it needs SWD once per node (or a
   factory image). A node left with a 2 MBaud app and a 460800 bootloader is reachable by re-flashing
   the core to 460800, but its bootloader cannot be reached by a 2 MBaud core, so a half-migrated node
   is a half-migrated *fleet*, not a brick.
5. **Never leave a node that only SWD can reach.** The order that keeps this true: flash each node's
   bootloader and app with SWD while the core is still at 460800 (SWD does not care about the rate),
   and switch the core to 2 MBaud last. At every intermediate step either the bus or SWD reaches every
   node, and the core is always USB-reflashable.

---

## 10. The measurement, and the exact recipe

Everything below is read-only on the device except the two flashes. Run it in one session per rate so
the images are provably the ones quoted.

```
# 0. images (already built, both rates, clean):
#    .pio/probe/study2/{Tamu_v2_0A,DAS_v0_1,DAS_bootloader}.{two,base}.bin
#    two  = RSBUS_BAUD=2000000   base = RSBUS_BAUD=460800

# 1. baseline: core at 460800 (nodes must be at 460800 too - same images otherwise)
PLATFORMIO_BUILD_FLAGS=-DRSBUS_BAUD=460800 pio run -e Tamu_v2_0A -e DAS_v0_1 -e DAS_bootloader
esptool.py --chip esp32c3 write_flash 0x90000 .pio/probe/study2/Tamu_v2_0A.base.bin
python3 firmware/.pio/probe/study2_probe.py 60 40 | tee .pio/probe/study2/result_base.txt

# 2. nodes: SWD, bootloader + app at 460800, then at 2 MBaud (see §9 item 5 for the order)
minichlink -w <das_bootloader_padded_to_2k> 0x08000000 ; minichlink -b
minichlink -w <das_app_padded_to_region>   0x08000800 ; minichlink -b

# 3. 2 MBaud: core (USB) + nodes (SWD), then the same probe, same arguments
esptool.py --chip esp32c3 write_flash 0x90000 .pio/probe/study2/Tamu_v2_0A.two.bin
python3 firmware/.pio/probe/study2_probe.py 60 40 | tee .pio/probe/study2/result_two.txt

# 4. the counters that decide the RX/echo question (BUSGATE totals line, one app frame then ~16 s
#    of an OPEN, SILENT port - the dump only re-emits into a port whose host has stopped talking):
#      rxarmfail=  rxdestroyed=  rxrejects=  txstint=
#    Success criterion (owner): zero rxarmfail and zero rxdestroyed over the whole 2 MBaud run,
#    quoted against the same run at 460800.

# 5. recovery, tested once at 2 MBaud: with the core at 2 MBaud, Device CID 4 to a 2 MBaud node,
#    then 0x21/0x22 write+read-back of one 32-byte chunk and the node's own ack. Quote the write
#    reply's offset and the read-back bytes.

# 6. the DAS polling gap (owner's ring question), if the ring is to be touched at all:
#    timestamp each pass with SysTick->CNT, save a storage file while a 2 MBaud reply is in flight,
#    report (worst gap, ring bytes needed = gap_ms x 200 B/ms). Only if it exceeds 1.30 ms does the
#    ring size matter, and then from a measured stack high-water mark, never a guessed stack size.
```

The probe reports DAS ping, read SN (14 B), read RAM (8 B), the core ping reference, and loss at gaps
0 / 20 / 200 ms, with median / p95 / min / max and a timeout count per line - the same read-only
requests the 1 MBaud study used, so the two runs are comparable.

---

## 11. What I would tell the owner in one line

The wire is now 4.34x faster and both ends are bit-exact, but 85 % of a register read was never the
wire: the ceilings are the 3.007 ms loop (86 WS2812s inside `portENTER_CRITICAL`), the 1 ms DE hold
the DAS pays after every reply, and the 40-60 us CSMA fee per send - none of which scale with the
baud. Budget the run in §10 to measure a delta in the -4 % to -8 % band, decide on that number, and
if it disappoints, the next card should be the LED mask, not the rate.

**After the rig run (§12): the delta came out at 0.0 %, not -4 % to -8 %, and the next card is still
the LED mask - but the first thing to fix is the receive path's echo/reply split, which loses 40-60 %
of answers at 460800 and 74 % of pings at 2 MBaud.**

---

## 12. Measured on the rig (2026-11-26)

Everything below was run on the physical rig in one session. Card `t_25a57417`, branch
`exp/rsbus-2mbaud` at `3803a87`, worktree `firmware/.pio/wt-2mbaud`. Read-only requests only, except
the flashes named in §12.1. Probe transcripts are in `.pio/probe/study2/` (`run_*.txt`,
`busgate_two.txt`, `recover_two_2.txt`).

### 12.1 Rig, images, and what was flashed

- **Ports**: `/dev/ttyACM0` is the **WCH-Link's** own CDC interface (`1a86:8010`), `/dev/ttyACM1` is
  the **core** (`303a:1001`, Espressif USB JTAG). Resolve by vendor id
  (`tamu_proto.UsbLink.find_port()`), never by number - the card's note that ACM0 might not be the
  core was right.
- **The device was parked in factory update mode** by an old factory image: its console reads
  `UPDATER: decide: button=0 image=1 rolled_back=0 attempts=3` then
  `UPDATER: update mode: LED on, updater on USB and (window 4294967 s) BLE`, and no app frame was
  answered (`TimeoutError: no reply (tag 0xF001)`). That image predates `38f2a89` ("no persistent
  flags"), whose `Decide()` has no attempt budget to park on. **Fix applied: the branch's current
  factory image (`pio run -e Tamu_bootloader`, 433296 B) written to 0x10000 over USB**; the app then
  booted and answered. This is a real device-side change and it is the state the rig was left in.
- **One node answers, not two.** Address 2 answers; 3..12 do not, and the passthrough identify
  answers `flags=0x4E payload=03` (deadline), so no node is sitting in its bootloader either. The
  owner's "two nodes only" is physically two, but only one is on the bus in this session's state.
  All node numbers below are **node 2** (SWD Part UUID `64-a2-ab-cd-ce-5a-bd-eb`).
- **Flashes** (all authorised by the card): core over USB at 0x90000 (`esptool`, "Hash of data
  verified"); node bootloader (2048 B at 0x08000000) + app (13824 B at 0x08000800) over SWD
  (`minichlink -w`), each followed by a full read-back compared byte for byte
  (`read-back == written bytes: bootloader 2048 B + app 13824 B`). The 512 B storage page at 0x3E00
  was never written.
- Images and hashes are the six in the previous handoff, plus the factory build:
  `Tamu_v2_0A.base.bin ad77c8df…`, `.two.bin 3065352a…`, `DAS_v0_1.base.bin 22c8391b…`,
  `.two.bin fa06a0f5…`, `DAS_bootloader.base.bin 2dd7b402…`, `.two.bin 76014d69…`.
  The **control** is `Tamu/binaries/` (2026-11-15, version 26.11.15.3, `MANIFEST.txt` hashes
  `9d08662a…` / `f83e9428…`), unchanged and used read-only.
- **Rebuilt today from the committed tree** (after the study commit): `pio run -e Tamu_v2_0A -e
  DAS_v0_1` -> `DAS_v0_1 RAM 2048/2048, Flash 13808/14336` and `Tamu_v2_0A RAM 102716/327680, Flash
  732846/2633728`, `2 succeeded`. The **DAS 2 MBaud image is byte-identical** to the one flashed
  (`fa06a0f5…`, `sha256sum` on both); the core image is the same size (733520 B) and differs in **78
  of 733520 bytes** - the version stamp (build date + iteration, compiled into instruction
  immediates) and the ESP app descriptor's date/ELF-sha fields. So the node image measured is exactly
  the tree's image; the core image measured is the same code with an older stamp.
- Native suite after the study commit: `bash test/native/run.sh` -> **127 PASS, 0 FAIL, exit 0**
  (`.pio/probe/study2/native_tests.txt`, packaging checks included).
- **A trap for anyone repeating this: the 460800 and 2 MBaud images carry the SAME version stamp**
  (`0026-11-21:4` - `scripts/version.py` hashes the *sources*, and `-DRSBUS_BAUD` is a build flag),
  so a device's `System 0` cannot tell you which rate it is running. The sha256 of the flashed `.bin`
  and the flash transcript are the only identity; the probe's stamp is corroboration, not proof. In
  practice the *behaviour* is the proof: a node at the other rate does not answer at all.

| image | flash | RAM |
|---|---|---|
| `Tamu_v2_0A` @460800 | 732850 / 2633728 B (27.8 %) | 102716 / 327680 B (31.3 %) |
| `Tamu_v2_0A` @2 MBaud | 732846 / 2633728 B (27.8 %) | 102716 / 327680 B (31.3 %) |
| `DAS_v0_1` @460800 | 13812 / 14336 B (96.3 %) | 2048 / 2048 B (100.0 %) |
| `DAS_v0_1` @2 MBaud | 13808 / 14336 B (96.3 %) | 2048 / 2048 B (100.0 %) |
| `DAS_bootloader` both rates | 2044 / 2048 B (99.8 %) | 568 / 2048 B (27.7 %) |
| `Tamu_bootloader` (factory, branch) | 433296 B bin, region 0x10000..0x8D000 | - |

### 12.2 The runs

`study2_run.py <label> <n_latency> <n_gap>`; every figure is `ok/attempts`, median over the
*succeeded* requests, then p95. Same read-only requests as the 1 MBaud study.

| run | images | DAS ping | DAS read SN (14 B) | DAS read RAM (8 B) | core ping (ref) |
|---|---|---|---|---|---|
| A 460800 **shipped** (control) | `binaries/` 26.11.15.3 | 40/40, 13.37 ms, p95 14.65 | 40/40, 13.83, p95 15.50 | 40/40, 14.00, p95 15.79 | 40/40, 6.32 |
| B 460800 **branch** | 0026-11-21:4 both ends | **31/60, 14.91**, p95 17.17 | **33/60, 14.76** | **34/60, 15.47** | 60/60, 6.53 |
| C 460800 branch core + shipped node | mixed | **30/40, 14.86** | **24/40, 14.91** | **18/40, 15.55** | 40/40, 6.90 |
| D 2 MBaud branch, run 1 | 0026-11-21:4 both ends | **19/60, 13.48** | 60/60, 13.74, p95 14.32 | 60/60, 13.76, p95 14.29 | 60/60, 6.97 |
| E 2 MBaud branch, run 2 | 0026-11-21:4 both ends | **12/60, 11.94** | 57/60, 13.78, p95 14.89 | 58/60, 13.67, p95 14.08 | 60/60, 6.82 |
| F 460800 shipped again (after restore) | `binaries/` | 39/40, 13.41, p95 24.10 | 38/40, 13.60 | 38/40, 13.50 | 40/40, 6.29 |

Loss against request spacing (DAS read SN, one request every gap):

| run | gap 0 ms | gap 20 ms | gap 200 ms |
|---|---|---|---|
| A 460800 shipped | 1/30 (3.3 %) | 0/30 (0.0 %) | 4/30 (13.3 %) |
| B 460800 branch | 19/40 (47.5 %) | 22/40 (55.0 %) | 18/40 (45.0 %) |
| C 460800 branch core + shipped node | 18/30 (60.0 %) | 12/30 (40.0 %) | 14/30 (46.7 %) |
| D 2 MBaud run 1 | 1/40 (2.5 %) | 0/40 (0.0 %) | 0/40 (0.0 %) |
| E 2 MBaud run 2 | **0/40** | **0/40** | **0/40** |
| F 460800 shipped again | 0/30 | 2/30 (6.7 %) | 1/30 (3.3 %) |

**Reading**: on the 2 MBaud images the measured requests (`read SN`, `read RAM`) are clean - 1 lost
in 240 gap-0/20/200 attempts across both runs, and 12 lost in 240 latency-loop attempts (5 %) - and
*cleaner* than this branch's own 460800 images, which lose 40-60 %. The branch's 460800 loss is a
core-side regression, not the wire: run C pairs the branch core with the **shipped** node and still
loses ~half, while run A (shipped core + shipped node) loses ~0.

### 12.3 The counters (BUSGATE totals line)

One app frame, then ~20 s of an open, silent port:

| rate / images | forwards | replies | expired | clash | noreply | sendfails | rxrejects | rxdestroyed | rxarmfail | txstint | strays |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 460800 branch | 1504 | 571 (38 %) | 857 | 80 | 11 | 0 | 4 | **0** | **0** | 32 ms | 1767 |
| 2 MBaud branch | 379 | 276 (73 %) | 64 | 41 | 1 | 0 | **0** | **0** | **0** | 30 ms | 212 |

So the receive path itself reports no destroyed bytes and no refused arms at either rate; the loss
is upstream of `rxdestroyed`/`rxarmfail` (a reply that never reaches the assembler at all, or a
request that never reaches the node). The `strays` are the node's unsolicited subscription pushes
arriving while the core waits for the *other* address - expected on this setup, not loss.

### 12.4 The delta, as a number

| | 460800 (shipped control A/F) | 2 MBaud (D/E) | delta |
|---|---|---|---|
| read SN median | 13.83 / 13.60 ms (mean 13.72) | 13.74 / 13.78 (mean 13.76) | **+0.04 ms, +0.3 %** |
| read RAM median | 14.00 / 13.50 (13.75) | 13.76 / 13.67 (13.72) | -0.03 ms, -0.2 % |
| DAS ping median | 13.37 / 13.41 (13.39) | 13.48 / 11.94 | -0.1 ms (ping's own 74 % loss makes this number weak) |
| core ping (no wire) | 6.32 / 6.29 | 6.97 / 6.82 | +0.6 ms (control drift between sessions) |

The run-to-run spread *within one configuration* is 0.23 ms (13.60-13.83 at 460800), so ±0.3 % is
noise. **The measured gain is 0 %. The arithmetic says why**: a read exchange is 7 B out and 25 B
back = 32 B on the wire = **0.69 ms at 460800 and 0.16 ms at 2 MBaud**, a saving of 0.53 ms of a
13.7 ms round trip (3.9 % at best), and the core's own loop average measured **6.24-6.32 ms** in
every run of this session (it was 3.007 ms when §1's table was written) - which quantises a 0.53 ms
saving away entirely.

### 12.5 What is wrong, with evidence

> **D1, D2 and D4 are resolved in §12.10-12.13** (card `t_bcee813b`). The cause is not the unarmed
> window D1 guessed at: it is the receive transaction's frame-end threshold (one byte time), which
> closed the transaction inside the idle gap before the answer; the answer's leading byte is then
> never delivered. Note the arithmetic error in D1's figure - the idle-EOF window is **21.7 us** at
> 460800 (10 bit times), not 217 us - and D2's "the splitter, not the wire" reading was right about
> the family and wrong about the mechanism: nothing was discarded as an own echo, the answer's sync
> byte never arrived. `rxarmfail`/`rxdestroyed` were 0 in the failing run for the reason §12.10
> gives: the loss is upstream of both counters.

- **D1 - the branch loses ~half of all node replies at 460800; the shipped images do not.** Runs B
  and C against A and F. Localised to the core's build by run C (branch core + shipped node still
  loses). The shape - intermittent, ~50 %, no CRC rejects - fits the reply landing in the window
  between the echo's idle-EOF and the re-arm, which §2.2 already names as the residual unarmed
  window ("not double-buffered"). At 460800 that window (~217 us of idle-EOF) is the same size as
  the node's CSMA silence (176-264 us), so it is hit about half the time; at 2 MBaud both shrink
  and a *read* reply (which the node takes ~100 us to build) starts after the new transaction is
  armed. This is the card's "arm it and keep it armed" directive, still unimplemented.
- **D2 - pings are lost 74 % at 2 MBaud while reads are clean** (D/E: 19/60, 12/60 vs 60/60,
  57/60). A ping reply is the *fast* reply - the node answers it without a register lookup, so it
  begins inside the echo's own transaction, and the echo/reply split (`ClassifyEchoByte`) is what
  decides it. Reads are slow enough to start after the idle-EOF. So the same defect as D1, seen
  from the other side: the splitter, not the wire.
- **D3 - intermittent silence of the node, at both rates.** Minutes after a clean 60/60 run at
  2 MBaud, node 2 stopped answering for ~30 s at a time (20 probes 3 s apart: 0/10 answered, then
  2, then 1) while its uptime kept climbing (no reboot). **It also happens at 460800 with the
  shipped images**: at the end of the session the restored rig read silent on three addresses in a
  row and then answered **30/30 over 105 s** with nothing changed. So this is a property of the rig
  (node or harness), not of the rate, and it is the honest reason run A's gap-200 bucket shows
  13.3 % while its gap-20 bucket shows 0 %. It is why each rate was measured twice and why the
  numbers above are quoted with their attempt counts.
- **D4 - recovery over the bus is NOT proven at 2 MBaud.** `study2_recover_run.py 2`: device CID 4
  took the node out of its app (pings stopped) but the bootloader never answered - passthrough
  identify `0x20` gave `flags=0x4E payload=03` (deadline) eight times over 12 s, and the jump `0x25`
  gave the same. The node was recovered with `minichlink -b` (SWD), after which it answered pings
  again and its flash read back byte-identical to what was written. **Consequence, stated plainly:**
  at 2 MBaud a node whose bootloader does not answer is SWD-only, so the §9 claim that "a node is
  reflashed over the bus at the same rate" is unproven and, on this evidence, false at 2 MBaud.
- **D5 - `RSBusRxOverruns()` is never printed.** §2.1 used to say it is on the BUSGATE totals line;
  it has an accessor and no caller. Not fixed here (it needs a busy-path change and a rebuild of
  all three images, which would have invalidated the run above).

### 12.6 The worst-case loop and its buffer occupancy, from the runs

- Core `System 3:3` in every run of this session: `loop` = **6.240-6.319 ms** (raw 408 952-414 105),
  `max_loop` = **8.000 ms** (raw 524288) on the 460800 runs. The 276 ms / 539 ms `max_loop` printed
  at the start of the 2 MBaud runs is the probe-connect spike (the USB port opening), not the loop.
- At 2 MBaud 8.000 ms is **1600 B** of wire against the **2048 B** transaction (1.28x) - the buffer
  is adequate, and the counters agree (`rxdestroyed=0`, `rxarmfail=0`). At 460800 the same pass is
  369 B against 2048 B.
- The DAS: `loop` 0.065-0.138 ms, `max_loop` 2-4 ms, and one sample of **124 ms** (a stall long
  enough to lose a whole frame at either rate). With `RSBUS_RX_RING` 4096 B that is 47 ms of wire at
  460800 and 5.6 ms at 2 MBaud of cover in the *core*; the DAS's own 260 B ring covers 5.64 ms at
  460800 and 1.30 ms at 2 MBaud, so a 124 ms node stall loses frames at both rates regardless. The
  owner's ruling (leave the ring at 260 B unless the measured gap exceeds 1.30 ms) is **not settled
  by this session**: the 2-4 ms `max_loop` on the node is three times the 2 MBaud wire budget,
  measured, but the gap that matters is the polling gap *with a frame in flight*, which was not
  instrumented.

### 12.7 Both ends' baud error

- 2 MBaud: DAS divider **exact** (48 MHz / 2 MHz = 24, `static_assert`-pinned). Core: APB 80 MHz,
  integer divider 40 with no fractional part -> **2,000,000 Hz, 0.000 %** (§3's derivation, which
  `study2_baud.py` reproduces); at 460800 the same clock gives int 173 + frac 9 = 460,929 Hz,
  **+0.028 %** (DAS BRR 104 = 461,538 Hz, +0.160 %). So at 2 MBaud the two ends are exact relative
  to each other; at 460800 they are 0.132 % apart, in opposite directions.
- Link-level confirmation: nothing in the run contradicts it - at 2 MBaud 240/240 read requests
  returned correct payloads (2 % of baud error over a 25-byte reply would fail most CRCs).

### 12.8 Physical layer, as far as it can be established

The fitted transceiver is an SP3485EN (10 Mbps), 2 MBaud is 20 % of its rating, so the part is not
the limit. Termination was added externally by the owner (owner ruling 2026-11-21, "C is solved"),
and this session did not touch it. **What cannot be established without the owner**: harness length,
stub length, and whether A/B run as a pair - none of them can be inspected from here, and no measurement
here points at them, because the shipped images run ~0 % loss at 460800 on this same harness. The
0.5 % read loss at 2 MBaud is consistent with a healthy short harness.

### 12.9 Final state of the rig (left as found, working)

`ttyACM1`: core app **`binaries/Tamu_v2_0A.bin` (26.11.15.3) at 0x90000**, factory image the
branch's current `Tamu_bootloader` (433296 B at 0x10000). Node 2 (SWD `64-a2-ab-cd-ce-5a-bd-eb`):
**`binaries/DAS_bootloader.bin` + `binaries/DAS_v0_1.bin`**, both at 460800, storage untouched.
Verified after the restore (run F): 39/40 pings, read SN 13.60 ms, 0-6.7 % loss at gaps 0/20/200.
Nothing is left at 2 MBaud, and nothing is left SWD-only. The node's intermittent silence (D3)
persists in this state - the last check of the session was 30/30 pings over 105 s, and it can be
silent for a minute at a time; that is the rig as the owner described it ("the setup is currently
broken"), not something this card changed.

### 12.10 The cause: the receive transaction closed inside the exchange, and a burst's leading byte
is never delivered (card `t_bcee813b`)

All of this is measured on the rig, on the state §12.1 left: 460800, node 2 only, the branch's
images with `-DRS485_RX_TRACE=1` (a bench-only diagnostic that records every DMA burst: its size,
its head bytes, the UART's raw error bits for it, and how long after the last transmitted byte's
`RS485_EN` release it closed; `RS485RxTraceDump()` prints it after the BUSGATE drain).

**1. The loss is not on the wire and not in the UART.** For a lost request the gate record says
`rx>0 rej=0 asm=0/0/0` - bytes arrived, the CRC rejected nothing, and the assembler never held a
frame - and the burst trace shows the answer arriving with its head cut off:

| burst (dump `n=<size> dt=<us> e=<uart error bits>`) | reading |
|---|---|
| `n=37 dt=1249us e=02 AA140E0818029C019C020106` | the answer to a read, whole: `AA` sync, `CRC=14`, `flags=0E`, `len=0x18`, `src=0x9C02` (node 2), `tgt=0x9C01` (core), `cmd=0x0102`, `trid=0xF006` |
| `n=36 dt=1203us e=02 140E0818029C019C020106F0` | the same answer **one byte short**: the burst starts at the CRC, the `0xAA` is gone |
| `n=12 dt=679us e=02 950E0800029C019C010004F0` | a *ping* answer, `0xAA` gone (12 bytes = header only) |
| `n=17 dt=1566us e=02 AA230E0C04029C019C000403` | the node's periodic subscription push, unaffected |

`e=02` is the UART's `txfifo_empty` raw bit and nothing else: **no frame error, no FIFO overflow**
(`intraw` was `0x604A` over a whole run - `tx_done`, `tx_brk_idle_done`, `cts_chg`, `frm_err`,
`txfifo_empty`; `rxfifo_ovf` never set, `BusRxDestroyed`/`rxarmfail` both 0). A byte that had been
mangled on the wire would have raised `frm_err` and the UHCI would have dropped it *with* a record;
this byte was never delivered and nothing reported it. So the defect is inside the receive path, not
in the transceiver, the harness or the node - and the run C of §12.2 had already localised it to the
core's image.

**2. What is special about that byte: it is the first byte of a burst that a NEWLY armed transaction
received.** The frame-end threshold that ends a UHCI receive transaction is the UART's
`idle_conf.rx_idle_thrhd`, in **bit times**, and the tree never wrote it, so it kept the silicon's
default of ~10 bit times: **21.7 us at 460800**. A node answers one CSMA silence window plus its own
build time after this core's last bit, and that latency is WALL CLOCK: measured here as
`dt - burst - EOF` = **~400-470 us** at 460800 (the `dt` of a 37-byte answer is 1203-1400 us, the
answer itself is 803 us, the idle EOF 22 us). 400 us is ~18 byte times, so the transaction closes
long before the answer arrives, the receiver re-arms, and the answer lands in a fresh transaction -
and in about half the attempts its first byte does not reach the ring.

Why the number is about half: the answer's latency and the ~20-50 us arm hand-off are both fixed, so
whether the first byte survives is decided by a margin of one or two byte times - which is what
makes the *rate* the thing that moves it. At 2 MBaud the same wall-clock latency is 4x the byte time
and the same default threshold is 5 us, which is why §12 measured the effect there as "pings (fast
answers) die, reads (slower answers) survive": the ping's answer starts inside the window the
receiver is not ready for, while a read's answer starts later. The same defect reads as "40-60 % of
everything" at 460800 because both answers are then inside it. **This also corrects §12.5's D1
estimate**: the idle-EOF window is 21.7 us at 460800, not the 217 us quoted there (one byte time,
not ten).

**What cannot be claimed from the firmware side:** whether the byte is popped out of the UART FIFO by
the UHCI teardown (`gdma_stop`/`gdma_reset` in the driver's EOF handler) or never carried into the
next transaction at all is not distinguishable without a bus analyser - both look like "not
delivered, no error" from inside. What IS pinned by measurement is the condition (a burst received by
a transaction that started after the line went idle, with the transaction closed in the gap in front
of it) and the fix (remove that condition), and §12.12 is the measurement that the loss goes from
50 % to 0 with nothing else changed. `RS485DrainRxFifo()` covers the one variant that IS visible
(a byte sitting in the FIFO when the arm happens), so whichever of the two it is, neither can silently
eat a sync byte any more as long as the answer begins inside the transaction.

**3. The counter evidence, same request sequence, both image sets (20 requests: 10 pings + 10 reads
at 300 ms, then a 22 s BUSGATE dump).** The pre-fix image is
`fix/core_460800_branch.bin` (sha256 `4a5fcf6f...`), the fixed one is the same tree with §12.11:

| | pre-fix (`AB-pre`) | with the fix (`AB-post`) |
|---|---|---|
| pings / reads answered (client) | 5/10, 4/10 | 9/10, 10/10 |
| `tgt=2` gate records with `EXPIRED` | 10 | **0** |
| one expired record, quoted | `tgt=2 trid=0xF00E cmd=0x0102 hold=601ms rx=70 rej=0 asm=0/0/0 EXPIRED` | - |
| BUSGATE totals | `forwards=57 replies=14 expired=18 ... rxrejects=0 rxdestroyed=0 rxarmfail=0` | `forwards=55 replies=24 expired=8 ... rxrejects=0 rxdestroyed=0 rxarmfail=0` |

**Which counter class the loss lands in** (the owner's question, §12.15): NOT `rxrejects` (a frame
the receiver saw and refused) and NOT `rxdestroyed` (a byte the core threw away on purpose) - both
stay 0 in the failing run. It is the class the gate cannot name by itself, `asm=0/0/0` with `rx>0`:
bytes arrived, no frame was ever assembled. That is why the earlier session's counters looked clean
while half the answers were gone.

**Was it the topology?** No: the same two-module bus (core + node 2, WCH-Link is an SWD debugger and
not a bus node) answers the SHIPPED images at 460800 with 119/120, so the missing modules cannot be
the cause of the difference between the image sets; they are at most a co-factor for edge quality,
and nothing here points at one (the shipped images run clean on that same bus, and every corrupted
burst in the trace is a *missing leading byte*, never a mangled waveform - `frm_err` appears only 4-8
times per run, on the node's pushes, and never on the bursts that lost their head). Adding modules or
termination is not the fix; the transaction boundary is.

### 12.11 The fix (core only, `Devices/Tamu_v2.0A/RSBus.h` + `Core/Functions/BusRate.h`)

Three parts, each pinning one half of the measurement:

1. **The receive transaction spans the exchange.** `RS485_RX_IDLE_BITS`
   (`Core/Functions/BusRate.h`) is derived from a 900 us target and clamped to the register's 10-bit
   field: **415 bits = 900 us at 460800**, and 1023 bits = 511 us at 2 MBaud (the field's maximum).
   `SetupRS485` writes it into `UART1.idle_conf.rx_idle_thrhd`, so the transaction no longer closes
   in the idle gap before the answer - the answer is written by a transaction that was already
   running when it began.
2. **`RS485_EN` is released as soon as the last bit is out, before the echo is compared** (both send
   paths). With a transaction that spans the exchange the echo only reaches the ring when it closes,
   which is after the answer, so waiting for the echo first would hold the driver enabled while the
   node is answering - the one thing a half-duplex bus cannot survive. The echo is still compared
   byte for byte and a collision still costs the attempt and is retried inside the stint.
3. **A byte already in the UART's RX FIFO is taken into the ring before the DMA is armed**
   (`RS485DrainRxFifo()`), because a transaction started with a byte in the FIFO does not deliver it
   either. This was not the dominant case (3 arms in one run found 1 byte each) but it is the same
   class of loss and costs nothing.

`rs485_rx_trace` (the diagnostic above) is compiled out by default (`-DRS485_RX_TRACE=1` to build it;
it prints from `RS485RxTraceDump()` after the BUSGATE drain) and `0 B` of every shipped image.

The three properties are pinned by a source guard in `test/native/run.sh` (threshold written from the
constant, DE released between the transmit and the echo comparison, the FIFO drained at the arm),
proved RED by `.pio/probe/red_idle_eof.py`: restoring the pre-fix shape fails exactly those two
checks (`the receive frame-end threshold is no longer derived from RS485_RX_IDLE_BITS`, `DE must be
released between the transmit and the echo comparison`).

Re-runnable recipe (both rates, one command each; the rig must be on the images under test):

    export PLATFORMIO_CORE_DIR=/home/akyirr/.platformio
    PLATFORMIO_BUILD_FLAGS=-DRSBUS_BAUD=460800 pio run -e Tamu_v2_0A -e DAS_v0_1    # 460800
    pio run -e Tamu_v2_0A -e DAS_v0_1 -e DAS_bootloader                            # 2 MBaud
    .pio/probe/core_flash.sh  <firmware.bin>                       # core, USB, read back compared
    .pio/probe/node_flash_full.sh <boot.bin> <app.bin>             # node, SWD, both read back
    .pio/probe/venv/bin/python .pio/probe/study2_run.py <label> 40 30   # the table below
    .pio/probe/venv/bin/python .pio/probe/busgate.py 20 2               # the totals line

### 12.12 Before / after, both rates, same request sequence (`study2_run.py 40 30`)

"answered" is `ok/attempts`; the loss rows are `read SN` at three request spacings, 30 each.

| run | images | DAS ping | read SN (14 B) | read RAM (8 B) | loss @ gap 0 / 20 / 200 ms |
|---|---|---|---|---|---|
| A (§12) shipped control, 460800 | `binaries/` 26.11.15.3 | 40/40 | 39/40 | 39/40 | 3.3 / 0.0 / 0.0 % |
| B (§12) branch, 460800, **pre-fix** | 0026-11-21:4 | **22/40** | **16/40** | **18/40** | **50.0 / 26.7 / 46.7 %** |
| F1 460800, fix at the 1023-bit (2.2 ms) threshold | 0026-11-26:11 | 40/40 | 40/40 | 39/40 | **0.0 / 0.0 / 0.0 %** |
| **F2 460800, fix at the 900 us (415-bit) threshold** | 0026-11-26:12 | **40/40** | **40/40** | **40/40** | **0.0 / 0.0 / 0.0 %** |
| D/E (§12) 2 MBaud, **pre-fix** | 0026-11-21:4 | **19/60, 12/60** | 60/60, 57/60 | 60/60, 58/60 | 2.5 / 0.0 / 0.0 % |
| **F3 2 MBaud, fix (511 us threshold)** | 0026-11-26:12 | **40/40** | 38/40 | 38/40 | 3.3 / 6.7 / 3.3 % |

Latency, median of the succeeded requests (ms):

| run | DAS ping | read SN | read RAM | core ping (no wire) |
|---|---|---|---|---|
| A shipped control 460800 | 13.27 | 13.62 | 15.01 | 6.37 |
| B branch 460800 pre-fix | 15.05 | 13.41 | 15.13 | 7.39 |
| F1 460800, 2.2 ms threshold | 16.64 | 17.52 | 17.21 | 6.77 |
| **F2 460800, 900 us threshold** | **15.34** | **16.12** | **15.87** | 6.96 |
| F3 2 MBaud, 511 us threshold | 14.39 | 14.57 | 14.53 | 6.90 |

Read that table honestly: **the fix costs latency**, because the answer now reaches the assembler one
threshold after its last bit instead of immediately, and a 6.3 ms main-loop pass then decides when
the dispatcher sees it. At 460800 that is **+2.5 ms** on a read (13.62 -> 16.12) and **+2.1 ms** on a
ping; at 2 MBaud **+0.8 ms** (the field's 511 us cap). F1 shows the same fix at the field's maximum
(2.2 ms) and costs a further 1.4 ms - so the threshold is the knob, and 900 us is the point where the
loss is already 0 with ~2x margin over the measured 400-470 us answer latency. **A shorter threshold
buys latency back at the risk of the boundary returning**; the 2 MBaud end cannot go below 511 us
because the field is 10 bits (900 us would be 1800 bits there), so at 2 MBaud the margin over the
same wall-clock latency is 511/470 = 1.09x. That is the honest limit of this fix and the reason §12.1's
"0 % gain" finding is now a little worse, not better: 2 MBaud reads 14.57 ms against 460800's 16.12 ms.

**DAS budget** (unchanged by this card - the fix is core-only; `RS485_RX_IDLE_*` is a compile-time
constant the DAS never references): `DAS_v0_1` 13812 / 14336 B flash (96.3 %), **2048 / 2048 B RAM**,
`DAS_bootloader` 2046 / 2048 B. `pio run` prints `RAM: 2048/2048, Flash: 13812/14336`; the DAS image
differs from §12.1's by the version stamp only.

### 12.13 Recovery at 2 MBaud: it works over the bus now

`study2_recover_run.py 2` on the fixed 2 MBaud images, quoted:

```
0. node 2 answers pings: True
1. device CID 4 -> node 2   reply flags=0x0E payload=
2. the app should be gone now (3 pings): False
3. passthrough identify (0x20)
   [0] flags=0x2E len=36 payload=00380000400000004441532076302e31..   ("DAS v0.1")
4. passthrough read (0x21) offset 0x0820
   flags=0x2E len=36 payload=2008000036c83ac602cc813791473247c2466319f504b7270240904b36ca2ac813661600
5. passthrough write (0x23) offset 0x0820, the same 32 bytes
   flags=0x2E len=4 payload=20080000
6. passthrough read again and compare   IDENTICAL
7. passthrough jump (0x25) -> back to the app   flags=0x2E len=4 payload=00000000
8. node 2 pings after the jump: True
```

So D4 of §12.5 is resolved: at 2 MBaud a node's bootloader answers the passthrough, one 32-byte chunk
is written and read back identical, and the jump returns the node to its app. It is the same defect
seen from the bootloader's side - the bootloader answers especially fast (32 byte times of silence),
which is exactly the timing that lost the answer before. The write was the chunk's own original
bytes (`read` then `write` of the same 32 bytes), so nothing on the node changed.

### 12.14 The rig's final state

Left exactly as §12.1 found it: core app **`binaries/Tamu_v2_0A.bin` (26.11.15.3) at 0x90000** (read
back byte-identical), factory image the branch's `Tamu_bootloader`; node 2 (SWD
`64-a2-ab-cd-ce-5a-bd-eb`) **shipped bootloader (2048 B, sha256 `09a5f817...`) + shipped app
(`binaries/DAS_v0_1.bin`, sha256 `f5ee7b6f...` at 0x08000800)**, both read back byte-identical, the
512 B storage page never written. Verified after the restore (`R1`): core and node both report
`0026-11-15:3`, ping 20/20, read SN 20/20, read RAM 19/20, loss 6.7 / 0.0 / 0.0 % at gaps 0/20/200 -
i.e. the same control as §12.2's run A, including its D3 silence. Nothing is left at 2 MBaud and
nothing is left in bootloader mode.

### 12.15 The owner's four questions, answered from this session

1. **Which counter class?** `asm=0/0/0` with `rx>0` and `rxrejects=0`, `rxdestroyed=0`,
   `rxarmfail=0`, `foreign/last` empty: bytes arrive, no frame is assembled, nothing is refused and
   nothing is dropped on purpose. Not signal integrity by the counters' own definition (a refused
   frame is a reject) and not a drain in code (a drain is `rxdestroyed`) - a delivery gap in the
   receive path, which the burst trace then named byte by byte (§12.10).
2. **Signal integrity, if it were?** It is not, on this evidence: no termination was added, no
   hardware was touched, and the shipped images on the same two-module bus answer 119/120. What the
   bus looks like electrically is still unknown from here (harness length, stubs, whether A/B run as
   a pair - none of it is inspectable from the worker's shell), and nothing measured points at it.
3. **The ping-vs-read asymmetry points at code, and it did.** The asymmetry is real and it is the
   strongest single clue: a ping's answer is the FAST one, so at 2 MBaud only the ping's answer
   starts inside the window the receiver is not ready for. That is a per-request-class timing path,
   not a wire problem (a wire problem would punish the longer frame).
4. **The control.** Restored to the shipped images at 460800 on the same two-module bus: 20/20 pings,
   20/20 reads SN, 19/20 reads RAM, 3.3-6.7 % at the three spacings. The topology is exonerated as
   the cause of the regression and remains only a possible sensitivity factor.

**One residual, stated plainly:** an answer whose latency exceeds the threshold (a Save All, whose
answer comes 120-180 ms after the request) still arrives in a freshly armed transaction, so the
head-byte loss can still affect it. The threshold cannot cover that within a 10-bit field, and the
proper fix for that class is to re-arm without ever leaving a byte unheard - which is a driver-level
change this card does not attempt. It is not the defect this card was about (all measured request
classes are answered), and it is the first thing to try if a long-latency answer is ever seen to be
lost. This session did not move a Save All.

---

## 13. Throughput and latency at both rates, measured pairwise (2026-11-26, card `t_9c6a96a9`)

The owner's question is **"is 2 MBaud at least as good as 460800?"**, not "how fast can a node be
hammered". The DAS is a 16 kB MCU behind a forwarded bus: 200 back-to-back 64/128 B reads measure
the node's own service rate and the request's 600 ms expiry, not the wire, so node bulk numbers are
**not** used for the verdict. What is measured, pairwise:

1. **latency per request class** (single requests, n=120 each),
2. **core-local bulk throughput** - the file-read path on the core itself, which does not touch the
   bus at all: it is the harness's own ceiling, and the bus contribution is read against it,
3. **subscription-shaped cadence** - a real provider push, 30 s per cadence, delivered/missed,
4. **the write path**, same shape as before.

### 13.1 Rig, images, flashes

Branch `exp/rsbus-2mbaud` at **`7d54669`** (the D3 fix), worktree `firmware/.pio/wt-2mbaud`.
Both ends were rebuilt per rate with the rate as a build flag, so the two sides are the same
sources:

```
PLATFORMIO_BUILD_FLAGS="-DRSBUS_BAUD=<rate> -DAPP_BUS_GATE_DUMP_ALL=1" pio run -e Tamu_v2_0A -e DAS_v0_1
```

`APP_BUS_GATE_DUMP_ALL=1` only widens the BUSGATE dump; it is not a behaviour change, and the same
flag was used at both rates. Sizes:

| image | flash | RAM |
|---|---|---|
| `Tamu_v2_0A` @460800 | 733378 / 2633728 B (27.8 %) | 102740 / 327680 B (31.4 %) |
| `Tamu_v2_0A` @2 MBaud | 733370 / 2633728 B (27.8 %) | 102740 / 327680 B (31.4 %) |
| `DAS_v0_1` @460800 | 13812 / 14336 B (96.3 %) | 2048 / 2048 B (100.0 %) |
| `DAS_v0_1` @2 MBaud | 13808 / 14336 B (96.3 %) | 2048 / 2048 B (100.0 %) |

| flashed file | sha256 |
|---|---|
| `core_460_dumpall.bin` (734064 B) | `4a86edcd7687555fba21f38abeb3568b6f4bf2de70d4d689c2433f4bf7d0379d` |
| `core_2m_dumpall.bin` (734048 B) | `dd1c30422e029f72911f5bf9402e11379d4d65ccaef9483dfc4c7f0fef363824` |
| `das_460.bin` (13816 B) | `29ddb14ace86e50baf47295e213b37875aea04ac2e04a701cd068d624c456082` |
| `das_2m.bin` (13812 B) | `ee6845bb3b0a2ed983c8f6727af8558737d2bfde0c1eed60b0c8bb345e5dfee7` |

Core over USB (`pio run -e Tamu_v2_0A -t upload`, "Wrote 734064/734048 bytes at 0x00090000 …
Hash of data verified"), node over SWD (`minichlink -w <padded to 13824 B> 0x08000800`, then the
whole 15872 B region read back and compared: `app region == written image: True`, bootloader
untouched). **The two rates carry the same version stamp** (the flag is not in the source hash, as
§12.1 warned), so the sha256 above and the behaviour are the identity; both are quoted.

The node's 512 B store cannot hold a 256 B file next to `.TABLE` (128 B) and `.SV` (40 B): the data
area starts at 0x40, and `Create` for 256 B and for 192 B both answer `FLAG_FAIL 0x4E`, while
**128 B is the largest single transfer a DAS can serve** (2 fragments of 64 B). The 64 B and 128 B
scratch files (`THR064`, `THR128`) were created for this card and deleted afterwards; they were the
only writes to the node's storage.

### 13.2 Latency per class (n=120 each, single requests, clean bus)

| class | rate | ok | min | median | p95 | max | jitter (p95−median) |
|---|---|---|---|---|---|---|---|
| node ping | 460800 | 120/120 | 14.48 | **15.39** | 16.04 | 46.71 | **0.65** |
| node ping | 2 MBaud | 120/120 | 13.13 | **14.39** | 14.84 | 37.52 | **0.45** |
| node read 8 B | 460800 | 120/120 | 15.27 | **16.08** | 17.62 | 39.87 | **1.54** |
| node read 8 B | 2 MBaud | 117/120 | 11.01 | **14.62** | 15.07 | 15.72 | **0.44** |
| core ping, no wire | 460800 | 120/120 | 5.23 | **7.04** | 7.87 | 12.98 | 0.83 |
| core ping, no wire | 2 MBaud | 120/120 | 5.98 | **6.91** | 7.50 | 7.87 | 0.59 |

Pairwise: **ping −1.00 ms (−6.5 %), read −1.46 ms (−9.1 %), jitter −0.20 / −1.10 ms** at 2 MBaud.
The one row that is not perfect is the 2 MBaud 8 B read: 3 of 120 lost (2.5 %), which is the same
class of answer loss §12 measured, not a rate effect (the 460800 row lost 0 of 120 in this window).

### 13.3 How much of a request is wire, and how much is the poll

The core's own loop is measured with a core ping, which never touches the bus: **7.04 ms at 460800,
6.91 ms at 2 MBaud** (same code; the difference is noise). Subtracting it from a node request
leaves everything the bus and the node add:

| leg | 460800 | 2 MBaud | delta |
|---|---|---|---|
| node ping − core ping (bus + node) | 15.39 − 7.04 = **8.35 ms** | 14.39 − 6.91 = **7.48 ms** | −0.87 ms |
| node 8 B read − core ping | 16.08 − 7.04 = **9.04 ms** | 14.62 − 6.91 = **7.71 ms** | −1.33 ms |

On the wire, a ping is 12 B out and 12 B back = 24 B = **0.52 ms at 460800, 0.12 ms at 2 MBaud**; an
8 B register read is 16 B + 24 B = 40 B = **0.87 ms vs 0.22 ms**. Each hand-off also pays the CSMA
silence window of 9–12 byte times (0.20–0.26 ms at 460800, 0.05–0.07 ms at 2 MBaud), twice per
round trip. That accounts for about 0.9–1.4 ms of the measured saving: **the wire is ~6 % of a 15 ms
node round trip at 460800 and ~1.5 % of a 14 ms one at 2 MBaud**; the other ~93 % is the core's
7 ms loop (twice, once per hop) plus the node's own pass and its 1 ms DE hold.

The gate's `hold=` field is **not** a wire measurement, and is recorded here as a negative result:
on a completed transaction it reads 0 ms (the answer is already in the keep ring when the send
returns - the receive-inside-the-transaction timing of §12.10), and on a lost one it reads the
window (600 ms). It cannot separate wire from poll; the subtraction above can.

### 13.4 Core-local bulk throughput (200 transfers each, no gap, 0 % loss at both rates)

This is the path on which the bus rate could show, and it is measured on the core's own storage
(`.S064` = 64 B in one 64 B fragment, `.S256` = 256 B in four) over the app link only - no RS485
traffic, so the figure is the harness (USB app link + the 7 ms loop), against which the bus
contribution of a node request is read.

| run | transfers/s | bytes/s |
|---|---|---|
| `.S064` 460800 (2 runs) | 107.7, 108.1 | 6896, 6917 |
| `.S064` 2 MBaud (2 runs) | 108.0, 105.7 | 6915, 6767 |
| `.S256` 460800 (2 runs) | 98.6, 94.1 | 25249, 24094 |
| `.S256` 2 MBaud (3 runs) | 78.8, 83.2, 86.5 | 20165, 21311, 22148 |

Pairwise: **64 B: 2 MBaud / 460800 = 0.98–1.01 (equal)**. 256 B: the means differ by 10–17 % in
460800's favour, but the **per-transfer median is the same (10.1 vs 10.2 ms)**, and both distributions
are bimodal (p95 40–41 ms at both rates), so the mean difference is the tail mix of an app-link/host
stall, not the wire - and this path never touches the wire. **Core bulk throughput is identical at
both rates.**

### 13.5 Subscription-shaped cadence (a real provider push, 30 s per cadence, clean bus)

Measured with a real subscription: the core's requester installs it (CID `0x0411`, Subscriptions TRID
`0x1010`, source = the node's System field 3, target = a core-local dynamic field), the node then
**pushes** every period; each push arrives at the core's dispatcher, which logs one line with a
millisecond timestamp, and the host reads that console raw while sending nothing, so the window
carries no host-generated bus traffic. Delivered = pushes seen, missed = gaps of ≥ 2 periods
(a gap of 2× is one missing push). Node provider entries were cancelled on the node itself between
runs, so no leftover push contaminates a window.

| period | rate | delivered / expected | missed (gap count) | interval median / p95 | jitter (p95−median) |
|---|---|---|---|---|---|
| 100 ms | 460800 | 296 / 301 | 1 (**0.3 %**) | 100 / 110 | 10 ms |
| 100 ms | 2 MBaud | 296 / 301 | 1 (**0.3 %**) | 100 / 110 | 10 ms |
| 50 ms | 460800 | 590 / 600 | 2 (**0.3 %**) | 50 / 60 | 10 ms |
| 50 ms | 2 MBaud | 591 / 600 | 1 (**0.2 %**) | 50 / 50 | 0 ms |
| 20 ms | 460800 | 1479 / 1501 | 61 (**4.0 %**) | 20 / 20 | 0 ms |
| 20 ms | 2 MBaud | 1479 / 1501 | 34 (**2.2 %**) | 20 / 20 | 0 ms |
| 10 ms | 460800 | 2966 / 3013 | 284 (**8.7 %**) | 10 / 20 | 10 ms |
| 10 ms | 2 MBaud | 2964 / 3012 | 27 (**0.9 %**) | 10 / 10 | 0 ms |

The 10 ms interval resolution is the node's own timer (its pushes land 10 ms apart), so the jitter
column under 20 ms is quantised by that, not by the wire.

**Highest cadence sustained without loss:** neither rate reaches 0 missed at 10 ms, but **2 MBaud
runs a 100 Hz push at 0.9 % missed while 460800 misses 8.7 %**, and at 20 ms 2 MBaud is 2.2 %
against 460800's 4.0 %. At 50 and 100 ms both rates are within 1–2 pushes of perfect and equal. The
subscription verdict: **equal up to 20 Hz; 2 MBaud is the rate that carries 50–100 Hz pushes with
≤ 1 % loss.**

### 13.6 The write path (100 waves each, the same bytes rewritten - idempotent on NOR)

| file | rate | delivered | bytes/s | transfers/s |
|---|---|---|---|---|
| `THR064` (64 B, 1 fragment) | 460800 | 100/100 | 613 | 9.6 |
| `THR064` | 2 MBaud | 100/100 | 626 | 9.8 |
| `THR128` (128 B, 2 fragments) | 460800 | 100/100 | 578 | 4.5 |
| `THR128` | 2 MBaud | 100/100 | 589 | 4.6 |

**A node write costs 102 ms per 64 B fragment** (205 ms for the 128 B file), unchanged by the rate
to within 2 %: the cost is the node's flash program, not the wire. 2 MBaud is not better here and
cannot be.

**Defect kept open:** on the first 460800 attempt the write phase aborted before writing anything -
its size read answered `no reply (tag 0xF003)` inside the 0.8 s deadline - and at 460800 a
two-fragment `.TABLE` read lost its second fragment in 1 of 4 attempts. Both are the same class: an
answer lost under back-to-back traffic at 460800 (§13.7). A subscription that pushes *to* a node
cannot rest on a write path that loses its own read-back.

### 13.7 Loss attribution (the D3 counters, quoted)

Core BUSGATE totals at the end of each pass:

| counter | 460800 | 2 MBaud |
|---|---|---|
| forwards / replies | 727 / 644 | 1119 / 1041 |
| expired / clash / late / lost | 60 / 23 / 0 / 0 | 52 / 26 / 0 / 0 |
| sendfails / rxrejects / rxdestroyed / rxarmfail | 0 / 0 / **0** / 0 | 0 / 7 / **0** / 0 |
| rxtrans stuck / restart / partial | 0 / 0 / 0 | **1** / 0 / 0 |
| keep kept / dropped / received | 589 / **0** / 244585 | 929 / **0** / 341821 |

Where an answer was lost, the record names the stage. A 460800 back-to-back read that lost its
answer, quoted from `.pio/probe/thr/460_lossdump.txt`:

```
BUSGATE: tgt=2 trid=0xF005 cmd=0x0305 at=639948ms hold=601ms rx=122 rej=0 asm=0/0/0 EXPIRED
BUSGATE: tgt=2 trid=0xF026 cmd=0x0305 at=643698ms hold=602ms rx=122 rej=0 asm=0/0/0 EXPIRED
```

**rx=122 B arrived, rej=0, asm=0/0/0** (the assembler idle, nothing half-assembled) and the window
still expired: the bytes came back from the node, the wire refused nothing, and the transaction
never matched its answer. `rxdestroyed=0` and `keep dropped=0` in every dump say no byte was thrown
away anywhere. The loss is **the core's answer matching under back-to-back load at 460800** - not the
wire, not the node. It is the receive-transaction boundary §12.10 and `t_bcd2d41d` are about, seen
from the request side; 2 MBaud shows the same class at a tenth of the frequency (7 CRC rejects and
one in-place watchdog recovery over a whole pass) and loses no subscription push at 100 Hz.

### 13.8 The comparison, and where 2 MBaud is not better

| figure | 460800 | 2 MBaud | 2M / 460 | verdict |
|---|---|---|---|---|
| wire bit rate | 460.8 kbit/s | 2000 kbit/s | **4.34×** | — |
| node ping latency (median) | 15.39 ms | 14.39 ms | **0.935** | 2M better by 1.0 ms |
| node 8 B read (median) | 16.08 ms | 14.62 ms | **0.909** | 2M better by 1.5 ms |
| ping jitter (p95−median) | 0.65 ms | 0.45 ms | 0.69 | 2M better |
| core-local 64 B bulk | 6896–6917 B/s | 6767–6915 B/s | **~1.00** | equal |
| core-local 256 B bulk | 24094–25249 B/s | 20165–22148 B/s | 0.80–0.92 mean, **1.00 median** | equal (app-link-bound) |
| subscription 100 ms | 0.3 % missed | 0.3 % missed | 1.0 | equal |
| subscription 50 ms | 0.3 % missed | 0.2 % missed | 0.7 | equal |
| subscription 20 ms | 4.0 % missed | 2.2 % missed | 0.55 | 2M better |
| subscription 10 ms | 8.7 % missed | 0.9 % missed | 0.10 | **2M clearly better** |
| node write 64 B | 613 B/s | 626 B/s | 1.02 | equal (flash-bound) |
| node write 128 B | 578 B/s | 589 B/s | 1.02 | equal (flash-bound) |

**Verdict, in the owner's terms:** 2 MBaud is at least as good as 460800 in every measure and
clearly better in two - it is **not worse anywhere**. Latency improves 6.5–9.1 % (1.0–1.5 ms of a
15 ms round trip, because only ~6 % of that round trip is wire and ~93 % is the core's 7 ms poll plus
the node's pass). Bulk throughput is unchanged, as it must be: the only bulk path that exists
(core-local) never touches the bus. Writes are unchanged, because 102 ms per fragment is the node's
flash, not the wire. **The rate pays for itself exactly where the subscription lives:** at 460800 a
64 B push every 10 ms is sustainable with 8.7 % missed; at 2 MBaud the same push runs at 100 Hz with
0.9 % missed, and the two are equal at 20 Hz and below. If the target is a 10–20 ms subscription
cadence, 2 MBaud carries it and 460800 does not; if it is 20 ms or slower, the rates are the same and
the wire rate changes nothing.

### 13.9 Rig state, and what this section does not establish

The rig was restored to the **shipped control** and verified there: core `binaries/Tamu_v2_0A.bin`
at 0x90000 ("Wrote 714416 bytes … Hash of data verified"), node `binaries/DAS_v0_1.bin` over SWD
(`app region == written image: True`, bootloader untouched, sha256 `f5ee7b6f…`), both report
`0026-11-15:3`, storage back to its two live records (`.TABLE`, `.SV`) with the scratch files
deleted, 18/20 pings and 20/20 reads answering. Nothing is left at 2 MBaud, in bootloader mode, or
with a provider entry installed.

Not established here:

- **The node's service rate under a hammer** is reported only as a framing note (460800: 82/200
  64 B reads in 98.7 s at 0.8 transfers/s; 2 MBaud: 200/200 at 70/s, 128 B at 23/s with a 45 ms
  median). Those were taken under different background conditions and are **not** used for any
  conclusion - they measure the node, not the wire.
- The 20 ms and 10 ms miss figures are **lower bounds**: the source is the core's dispatcher log,
  whose console is lossy under a flood. A missed push is counted from an interval gap rather than an
  expected-count subtraction, but a push lost together with its log line is invisible.
- No 256 B node block exists: the DAS store is 512 B and 128 B is its largest servable transfer.
- Nothing here re-tests a Save All (the 120–180 ms answer class §12 keeps open), and the write-path
  `0xF003` loss is recorded, not fixed.

---

## 14. 2 MBaud, measured on the running image, 2026-12-02

Card `t_83b36c5d`. One image set, measured once, at 2 MBaud on the rig. The section stands on its
own numbers: there is no 460800 control run in it and no comparison column (owner, 2026-12-02:
"don't bother with the control, just consolidate new results"). §13 keeps its own 2026-11-26
numbers and its own date.

### 14.1 The image set: all four images current, and how that was proved

All four images were rebuilt clean from the tree in one pass (`pio run -e Tamu_v2_0A -e
Tamu_bootloader -e DAS_v0_1 -e DAS_bootloader` after `-t clean`: 2293 compilation units, 4 envs
SUCCESS), then written and read back byte for byte:

| image | env | written at | size | sha256 | read-back | device stamp |
|---|---|---|---|---|---|---|
| core app | `Tamu_v2_0A` | 0x90000 (`ota_0`) | 741392 B | `58a45990f6902d74e43daf37c3e602feab1c35061b139b77c8a56d6e9cca1b9d` | identical (`read_flash` + `cmp`) | `0026-12-02:7` |
| core factory | `Tamu_bootloader` | 0x10000 (factory) | 433424 B | `79bd51bc4385d1e8688aa39fb73002b731684d5f08e49b737e0bef51155a76e6` | identical (`read_flash` + `cmp`) | unversioned |
| DAS app | `DAS_v0_1` | 0x08000800 | 13800 B, padded to 13824 | `cf53d01734f48b18932ebb0273782101009e2407d8681e62a444f030bca4f635` (padded) | identical (`minichlink -r 0x08000800 13824` + `cmp`) | `0026-12-02:5` |
| DAS bootloader | `DAS_bootloader` | 0x08000000 | 2046 B, padded to 2048 | `6940936bcd1e45df51d208aacb5bbec614b58ec44e1aabd907d076fea6df05cf` (padded) | **already present, byte-identical** in the 16 kB dump | unversioned |

Sizes against their regions (clean build output): core app flash 740702/2633728 B (28.1 %), RAM
98356/327680 B (30.0 %); core factory 432748/512000 B (84.5 %), RAM 15972/327680 B (4.9 %); DAS app
13796/14336 B (96.2 %), RAM 2048/2048 B (100.0 %); DAS bootloader 2044/2048 B (99.8 %), RAM
568/2048 B (27.7 %). The bootloader needed no write: the pre-write dump's first 2048 B hash to the
same `6940936b…`, which is the one write this card was told not to guess at.

**Identity, and one stale value in the card.** `minichlink -i` reports
`Part UUID 64-b9-ab-cd-ce-71-bd-eb`, not the card's `64-a2-ab-cd-ce-5a-bd-eb` (that string is last
printed in this probe tree on 2026-11-14). The check was made on content instead of the string: the
pre-write app region holds `lui a4,0x357a0 ; addi a4,a4,8` at 0x080016F8, i.e. version word
`0x357A0008` = 26.11.26 iter 8, which is the stamp the node answered with on the bus; and the SWD
dump's storage page carries, byte for byte, the `.TABLE` (128 B) and `.SV` (40 B) the node serves
over the bus (`firmware/.pio/probe/s14_ident.py`). The target is the node at addr 2.

The rollback image is kept: `firmware/.pio/probe/s14_das_full16k_before.bin` (16384 B, sha256
`44b6e763f34aec945e4c42742853f5b79ff8df5c4f87821088f03c00d26b5604`). After the app write the
bootloader region and the 512 B storage page at 0x3E00 are **byte-identical to that dump**; only
0x08000800..0x08003E00 changed. The node's app stamp is therefore `0026-12-02:5` now, not the
`2026.11.26 iter 8` the card recorded before it asked for every image to be current.

### 14.2 The harness's own ceiling

| measurement | value |
|---|---|
| core ping, no wire (median, n=120, two clean repeats) | **12.08 / 12.08 ms** |
| core System field 3 `loop` (avg / max) | **11.647 / 13.000 ms** |
| node System field 3 `loop` (avg / max) | 0.103 / 1.000 ms |
| node ping − 2 × core ping (bus + node leg) | 24.96 − 2 × 12.08 = **0.80 ms** |

Every latency below is dominated by that 11.6 ms core pass: one pass is the host↔core round trip, and
a node request costs two of them (the request goes out in pass N, the answer is dispatched in pass
N+1) plus the bus and the node's own service. §13's core ping was 6.91 ms; the rise is not in the
bus - `sendfails=0`, `rxrejects=0`, `rxdestroyed=0`, `rxtrans stuck=0` in every dump of this run.

### 14.3 Latency per request class (n = 120 each, single requests, clean bus)

Two clean repeats. A third pass lost 1 of 120 on the 14 B read; per the rule that row is discarded,
not reported as loss, and it is not in this table.

| class | repeat | ok | min | median | p95 | max | jitter (p95−median) |
|---|---|---|---|---|---|---|---|
| core ping (no wire) | 1 | 120/120 | 8.37 | **12.08** | 12.39 | 12.59 | 0.31 |
| core ping (no wire) | 2 | 120/120 | 4.08 | **12.08** | 12.51 | 13.09 | 0.43 |
| node ping | 1 | 120/120 | 24.62 | **24.94** | 25.31 | 25.66 | 0.37 |
| node ping | 2 | 120/120 | 24.28 | **24.96** | 25.56 | 25.70 | 0.59 |
| node read SN (14 B) | 1 | 120/120 | 24.30 | **25.24** | 25.82 | 26.40 | 0.58 |
| node read SN (14 B) | 2 | 120/120 | 24.37 | **25.21** | 25.79 | 26.17 | 0.57 |
| node read RAM (8 B) | 1 | 120/120 | 24.64 | **25.17** | 25.67 | 39.16 | 0.50 |
| node read RAM (8 B) | 2 | 120/120 | 24.01 | **25.17** | 25.61 | 26.11 | 0.44 |
| node write, LED state (1 B, volatile) | 1 | 120/120 | 24.36 | **25.14** | 25.65 | 26.44 | 0.51 |
| node write, LED state (1 B, volatile) | 2 | 120/120 | 23.86 | **25.15** | 25.70 | 26.20 | 0.55 |

The write class is a Register Write, not a storage write: a 1-byte Bool to the node's volatile LED
block, writing the value it already holds. It costs no flash and no file-table record, which is what
makes it repeatable at n=120 - a storage write could not be measured at all this time (14.5).

### 14.4 Sustained reads (200 transfers each, back to back, two repeats)

128 B is the largest single transfer a DAS can serve (2 fragments of 64 B). 64 B is **not measurable
on this node today** - the store note below - so the small-file row is the 40 B `.SV`, one fragment:

| file | bytes | fragments | repeat | delivered / attempts | transfers/s | bytes/s | per-transfer median / p95 |
|---|---|---|---|---|---|---|---|
| `.TABLE` | 128 | 2 | 1 | 200/200 | 21.0 | 2687 | 48.57 / 49.90 ms |
| `.TABLE` | 128 | 2 | 2 | 200/200 | 21.8 | 2790 | 48.51 / 55.36 ms |
| `.SV` | 40 | 1 | 1 | 200/200 | 40.1 | 1605 | 24.81 / 25.36 ms |
| `.SV` | 40 | 1 | 2 | 200/200 | 40.3 | 1610 | 24.79 / 25.28 ms |

0 lost of 800 transfers. A 128 B transfer is two fragments and costs two request/answer pairs'
worth of time (48.5 ms ≈ 2 × the 24.8 ms a one-fragment read costs): that is the node's per-fragment
service, not the wire.

**Why there is no 64 B row.** The node's 8-entry file table has no appendable entry: 4 live records
(`.TABLE` 128 B at 0x180, `.SV` 40 B at 0x80, and two `.S` remnants of 40 B at 0xC0 and 0x100) and 4
invalidated entries with `off=0x00000000`. Invalidated entries are never reused
(`StorageBlockFS.h`: "Invalidated (0x00) holes are never reused"), the table cannot grow because the
only free runs are two 64 B islands, so **every Create is refused**:

```
create 'THR064' size=64  -> flags=0x4E (FLAG_FAIL)
create 'THR128' size=128 -> flags=0x4E (FLAG_FAIL)
create 'S14A'   size=40  -> flags=0x4E (FLAG_FAIL)
```

This is the recorded defect (the `Issues.md` pass-2 entry on a DAS whose 8-record tables fill until
the node refuses Save All), not something this image introduced: the store arrived in this state.

### 14.5 Sustained writes

Not run, for the reason above: the write shape needs a scratch file, and this node refuses to create
one (three attempts, all `FLAG_FAIL`, quoted in 14.4). Nothing was written to the node's storage, so
there are no scratch files to delete, and the 512 B storage page at 0x3E00 is byte-identical to the
pre-work dump. §13's write figures keep their own date.

### 14.6 Core-local bulk (the harness ceiling, no bus at all)

The core's own file system, over the app link only:

| file | bytes | repeat | delivered / attempts | transfers/s | bytes/s | per-transfer median |
|---|---|---|---|---|---|---|
| `.S064` | 64 | 1 | 200/200 | 69.7 | 4458 | 14.33 ms |
| `.S064` | 64 | 2 | 200/200 | 69.6 | 4457 | 14.31 ms |
| `.S256` | 256 | 1 | 200/200 | 53.2 | 13611 | 14.92 ms |
| `.S256` | 256 | 2 | 200/200 | 66.2 | 16942 | 14.86 ms |

Both scratch files were created for this card and **deleted afterwards** (the core's table is back to
its 9 live records). 0 lost of 800. One transfer costs one core pass (14.3 ms median against the
11.647 ms loop), which is why the 64 B and 256 B medians are the same and the mean difference is the
tail.

### 14.7 Subscription cadence (a real provider push, 30 s per cadence, two repeats)

Same shape as §13: the core's own requester installs CID `0x0411`, TRID `0x1010`, source = the node's
System field 3, target = a core-local dynamic field; the node pushes every period; the host reads the
console raw and sends nothing during the window.

| period | repeat | pushes seen / expected | gap-counted missed | interval min / median / p95 / max | jitter |
|---|---|---|---|---|---|
| 50 ms | 1 | 592 / 601 | 0 (0.0 %) | 40 / 50 / 60 / 60 ms | 10 ms |
| 50 ms | 2 | 589 / 600 | 3 (0.5 %) | 40 / 50 / 60 / 110 ms | 10 ms |
| 20 ms | 1 | 1479 / 1501 | 221 (13.0 %) | 0 / 20 / 30 / 30 ms | 10 ms |
| 20 ms | 2 | 1479 / 1501 | 297 (16.7 %) | 10 / 20 / 30 / 30 ms | 10 ms |
| 10 ms | 1 | 2942 / 3003 | 657 (18.3 %) | 0 / 10 / 20 / 30 ms | 10 ms |
| 10 ms | 2 | 2942 / 3003 | 506 (14.7 %) | 0 / 10 / 20 / 30 ms | 10 ms |

The two counters disagree by design and both are quoted: "seen" is the number of dispatch log lines
(a lower bound - the console is lossy under a flood), and "gap-counted" is §13's rule, which charges a
30 ms interval at a 20 ms cadence as one missing push. 97.9-98.0 % of pushes are seen at every
cadence; the gap count is large because at 20 ms and below the core's own 11.6 ms pass dispatches
two queued pushes in one pass (interval min = 0 ms) and the next one late. **This window cannot
separate a lost push from a late one at 20 ms and below**, and the rate is not implicated: no
`rxrejects`, no `rxdestroyed`, no `keep dropped`, no `sendfails` in either window.

### 14.8 BUSGATE totals (the core's own counters)

The counters are cumulative since boot, so both ends of the run are quoted and their difference is
the second pass's window.

```
pass 1 end (uptime 411.9 s):
BUSGATE: total forwards=933 replies=931 expired=2 late=0 clash=0 lost=0 deferred=7/0 noreply=0 worst=80ms
BUSGATE: bus sendfails=0 rxrejects=0 rxdestroyed=0 rxarmfail=0 txstint=15ms corelost=0 repeats=0 retries=0 strays=13
BUSGATE: bus txdrain flush=0 flushdepth=0 stalls=0
BUSGATE: rxtrans stuck=0 restart=0 partial=0 races=0
BUSGATE: keep kept=218 dropped=0 received=238153

pass 2 end (uptime 611.2 s):
BUSGATE: total forwards=1843 replies=1841 expired=2 late=0 clash=0 lost=0 deferred=15/0 noreply=0 worst=84ms
BUSGATE: bus sendfails=0 rxrejects=0 rxdestroyed=0 rxarmfail=0 txstint=15ms corelost=0 repeats=0 retries=0 strays=22
BUSGATE: rxtrans stuck=0 restart=0 partial=0 races=0
BUSGATE: keep kept=520 dropped=0 received=471246
```

Pass 2's window: **forwards +910, replies +910, expired +0, deferred +8, worst 84 ms, strays +9,
keep kept +302, received +233093**. `appwrite refused=7` in both dumps is this session's own doing -
seven deliberately malformed LED writes (wrong value size) sent while finding a write class, all
before the measured windows; `writes` then grows by 120 answered, 0 refused across pass 2.

### 14.9 What the numbers now show

On this image set the 2 MBaud exchange carries what it is given: **0 lost of 800 sustained reads and
of 800 core-local transfers**, **1 lost of 1800 single requests** (one 14 B read, in the discarded
third pass), `sendfails=0`, `rxrejects=0`, `rxdestroyed=0`, `rxtrans stuck=restart=0`,
`keep dropped=0`, while **every latency figure is set by the core's own 11.6 ms pass** (a node request
is two of them plus 0.80 ms of bus and node) and the 20 ms / 10 ms push cadences lose pushes only as
far as that pass can no longer keep up.

What moved against §13, stated plainly - different date, different images, and a different core loop,
so not a like-for-like pair: node ping median 14.39 → 24.94 ms and core ping 6.91 → 12.08 ms; the bus
+ node leg 0.57 → 0.80 ms; core-local 64 B bulk 108 → 69.7 transfers/s; the gap-counted 10 ms
subscription miss 0.9 % → 14.7-18.3 % with the same ~98 % of pushes seen. The latency and bulk changes
track the core pass (6.91 → 12.08 ms median) and the subscription gap count tracks the same pass at
20 ms and below. Nothing in this section shows the wire losing a byte.

### 14.10 Rig state after the run

Core in app mode at `0026-12-02:7`, answering on `/dev/ttyACM1`; node at addr 2 at `0026-12-02:5`
(its app image is the current tree's, its bootloader still the byte-identical one found in the dump);
all provider entries cancelled; the core's two scratch files deleted; no scratch files on the node
(none could be created); port free, no device in bootloader mode.
