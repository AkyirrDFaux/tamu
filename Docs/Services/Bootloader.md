Allows the app to replace the main binary. The bootloader section, the app section and storage are aligned to the erase page size, and each size is a whole multiple of it.

Entered by holding a button during boot; it lights the white LED permanently, otherwise the app is launched. It is as rudimentary and flash-saving as possible, and ignores the standard packets. USB devices take the packets directly, cores add a passthrough to RSBus, and the other devices take them over [RSBus](../RSBus%20and%20Packets.md).

Writes are acknowledged: a write is answered with the offset of the last successfully written chunk, so the app can pipeline and resynchronise after a rejection. A chunk that could not be written is answered with **its page address, bit 0 set**.

Erasing is separate from writing: an erase request blanks a page, then writes program it. A write never erases and does not require a prior erase - an unblanked page simply receives wrong data, which verification catches.

Verification is the app's job, in two measures: a CRC request over the image's own length, and a read-back of the same range.
### Bootloader Packets
Used on both RSBus and USB. A bootloader that does not report a page size in its identify response does not conform to this document and is refused by the app rather than guessed at.

The command is a 4-bit field in the control byte: bit 0 is `0` for a request and `1` for its response, bits 1-3 select the operation. The rest of the control byte is the even parity bit (bit 4) and three padding bits (bits 5-7), always `0`.

| Command           | Value    |
| ----------------- | -------- |
| Identify request  | `0b0000` |
| Identify response | `0b0001` |
| Read request      | `0b0010` |
| Read response     | `0b0011` |
| Erase request     | `0b0100` |
| Erase response    | `0b0101` |
| Write request     | `0b0110` |
| Write response    | `0b0111` |
| CRC request       | `0b1000` |
| CRC response      | `0b1001` |
| Jump request      | `0b1010` |
| Jump response     | `0b1011` |

`0b1100`-`0b1111` are unassigned.

Identify request:

| Field        | Size   | Note |
| ------------ | ------ | ---- |
| Start Marker | uint8  | 0xCA |
| Padding      | 3bit   | 0    |
| Parity       | 1bit   | Even, covers command and offset |
| Command      | 4bit   | 0b0000 |
| Offset       | uint32 | 0 |
| End Marker   | uint8  | 0xBC |

Identify response:

| Field        | Size     | Note |
| ------------ | -------- | ---- |
| Start Marker | uint8    | 0xCA |
| Padding      | 3bit     | 0    |
| Parity       | 1bit     | Even, covers command, app size, page size and name |
| Command      | 4bit     | 0b0001 |
| App size     | uint32   | Uploadable app region in bytes: the app space alone on a partitioned device, and including storage where there is no partition table. |
| Page size    | uint32   | Erase page size in bytes. Erase offsets are multiples of it, and the app size is a multiple of it. |
| Name         | char[28] | Device name, null-padded |
| End Marker   | uint8    | 0xBC |

Read request:

| Field        | Size   | Note |
| ------------ | ------ | ---- |
| Start Marker | uint8  | 0xCA |
| Padding      | 3bit   | 0    |
| Parity       | 1bit   | Even, covers command and offset |
| Command      | 4bit   | 0b0010 |
| Offset       | uint32 | Relative to the start of the main binary space |
| End Marker   | uint8  | 0xBC |

Read response:

| Field        | Size      | Note |
| ------------ | --------- | ---- |
| Start Marker | uint8     | 0xCA |
| Padding      | 3bit      | 0    |
| Parity       | 1bit      | Even, covers command, offset and payload |
| Command      | 4bit      | 0b0011 |
| Offset       | uint32    | Relative to the start of the main binary space |
| Payload      | uint8[32] | Data read |
| End Marker   | uint8     | 0xBC |

Erase request:

| Field        | Size   | Note |
| ------------ | ------ | ---- |
| Start Marker | uint8  | 0xCA |
| Padding      | 3bit   | 0    |
| Parity       | 1bit   | Even, covers command and offset |
| Command      | 4bit   | 0b0100 |
| Offset       | uint32 | Address of the page to blank; must be a multiple of the page size. Any other offset is refused, never rounded. |
| End Marker   | uint8  | 0xBC |

Erase response:

| Field        | Size   | Note |
| ------------ | ------ | ---- |
| Start Marker | uint8  | 0xCA |
| Padding      | 3bit   | 0    |
| Parity       | 1bit   | Even, covers command and offset |
| Command      | 4bit   | 0b0101 |
| Offset       | uint32 | The blanked page, or that page with bit 0 set when the erase failed |
| End Marker   | uint8  | 0xBC |

Write request:

| Field        | Size      | Note |
| ------------ | --------- | ---- |
| Start Marker | uint8     | 0xCA |
| Padding      | 3bit      | 0    |
| Parity       | 1bit      | Even, covers command, offset and payload |
| Command      | 4bit      | 0b0110 |
| Offset       | uint32    | Relative to the start of the main binary space |
| Payload      | uint8[32] | Data to be written |
| End Marker   | uint8     | 0xBC |

Write response:

| Field        | Size   | Note |
| ------------ | ------ | ---- |
| Start Marker | uint8  | 0xCA |
| Padding      | 3bit   | 0    |
| Parity       | 1bit   | Even, covers command and offset |
| Command      | 4bit   | 0b0111 |
| Offset       | uint32 | Offset of the last successfully written chunk, or the page address with bit 0 set when a chunk in that page failed |
| End Marker   | uint8  | 0xBC |

#### Staged Page Writes
The bootloader may hold a page in RAM and program it when the page's last chunk arrives: 64 B on the DAS, the 256 B program page on a core. A client cannot see this on the wire, and it changes one rule: every chunk of a page it wants written is sent, an all-`0xFF` chunk included, because a page is complete only when all of it has arrived and the DAS never programs a page whose second half was skipped.

A page abandoned before its last chunk is not written past what arrived - the fill is `0xFF`, which programs nothing - so a gap is not corruption, and a page left blank is caught by the app's read-back rather than by the bootloader. Nothing else changes: the write response still returns the offset of the last successfully written chunk.

CRC request. It carries the **length** of the range it asks about, in the header's own slot: the CRC covers `[0, Length)` of the app region, so there is no offset. Both ends read bytes, so the length is not required to be aligned:

| Field        | Size   | Note |
| ------------ | ------ | ---- |
| Start Marker | uint8  | 0xCA |
| Padding      | 3bit   | 0    |
| Parity       | 1bit   | Even, covers command and length |
| Command      | 4bit   | 0b1000 |
| Length       | uint32 | Bytes from the start of the app region to cover: `[0, Length)`. Zero or a length past the app space is refused, never clamped (see below). |
| End Marker   | uint8  | 0xBC |

The app asks for the **image's own length**, not the app space's. The tail past the image is therefore neither covered by the CRC nor blanked before the exchange: nothing on the device reads it, and a shrunk image can leave stale bytes there that no longer match any check. That is deliberate, and it is what removes a whole-space blank from every upload.

Length outside `1 <= Length <= app size` is **refused, never clamped** - a clamped length would be a CRC that proves bytes the caller never asked about. A refusal is answered in the CRC response's value slot with the requested length and **bit 0 set** (the failure flag an erase ack and a write ack use), so the value names which length was refused: `0x00000001` for an empty range, `0x00003801` for a length one byte past the DAS's 14,336-byte app space. A length the part cannot address for another reason (a part that needs an aligned range) is refused the same way. A real CRC that happened to equal the requested length with bit 0 set reads as a refusal; the app aborts on it rather than accepting a value, so that ambiguity fails safe.

CRC response:

| Field        | Size   | Note |
| ------------ | ------ | ---- |
| Start Marker | uint8  | 0xCA |
| Padding      | 3bit   | 0    |
| Parity       | 1bit   | Even, covers command and CRC |
| Command      | 4bit   | 0b1001 |
| CRC          | uint32 | CRC-32 (poly 0xEDB88320, init 0xFFFFFFFF, final XOR), little-endian, over `[0, Length)`, or the refused length with bit 0 set |
| End Marker   | uint8  | 0xBC |

Jump request:

| Field        | Size   | Note |
| ------------ | ------ | ---- |
| Start Marker | uint8  | 0xCA |
| Padding      | 3bit   | 0    |
| Parity       | 1bit   | Even, covers command and offset |
| Command      | 4bit   | 0b1010 |
| Offset       | uint32 | Ignored |
| End Marker   | uint8  | 0xBC |

Jump response:

| Field        | Size   | Note |
| ------------ | ------ | ---- |
| Start Marker | uint8  | 0xCA |
| Padding      | 3bit   | 0    |
| Parity       | 1bit   | Even, covers command and offset |
| Command      | 4bit   | 0b1011 |
| Offset       | uint32 | Ignored |
| End Marker   | uint8  | 0xBC |

A jump request is answered, and the node then jumps immediately: the response is sent before the node leaves the bootloader, so a request that gets no answer is a lost node rather than an expected silence.

Packets are sent whenever USB or RSBus is clear; all actions are blocking.
### Upload procedure
1. Identify, for the app size and page size.
2. Per page: read it, compare with the image, and erase and write only the pages that differ.
3. CRC verify over the image's own length - the length is sent in the CRC request, and the expected value is the host's CRC of the image with no padding.
4. Read the same range back and compare byte for byte.
5. If the read-back found mismatches, correct exactly the pages they fall in (erase and write only those) and repeat 3 and 4. Up to **five** correction rounds; a sixth failure ends the upload naming the offsets that disagree.

The tail between the image's end and the app space's end is not erased and not verified. It is never executed and nothing reads it, so a shorter image may leave an earlier image's bytes past its end; only the CRC's range and the read-back's range define what "the image is there" means.

Steps 3 and 4 are independent: the CRC is one exchange whose value depends on the device's own CRC code being right, the read-back does not. A disagreement between them is a finding, not something to resolve by trusting either one.
### Core Bootloader Passthrough Commands (002x)
Lets the app send bootloader packets to the RSBus for all six operations. Routers treat them as a broadcast and as high-priority traffic on the same physical layer.

The passthrough is asynchronous: the core issues the frame and keeps serving while it awaits the reply.

A failure is never reported without saying which failure it was, because the app retries some and not others. Every failure answer carries a one-byte reason:

| Reason | Meaning |
| ------ | ------- |
| `0x01` | Refused: another passthrough request is outstanding |
| `0x02` | Refused: the request is malformed - payload too short or an unknown command ID |
| `0x03` | The node did not answer before the 1 s deadline |
| `0x04` | The node answered with a failure frame of its own |

`0x01` and `0x02` are decided by the core without touching the bus; `0x03` means the request went out and nothing came back; `0x04` carries the node's own answer semantics.

#### Reason 0x04 sub-codes (node bootloader failure details)
When the node's bootloader refuses an erase or write request, it answers with the page/sector address (bit 0 set as the failure flag). The condition that caused the refusal maps to a sub-code the app can use for recovery:

| Sub-code | Condition | Operation | Recovery path |
| -------- | --------- | --------- | ------------- |
| `0x01` | Misaligned offset — the offset is not a multiple of the page/sector size | Erase | Recompute the page-aligned offset and retry the erase. |
| `0x02` | Offset at or past the code space limit (storage tail protection) | Write | The write targets the app's private storage region; do not retry. Treat as a fatal layout error. |
| `0x03` | Page-start write into a page that was not erased (E85) — the page's first word reads non-`0xFFFFFFFF` | Write | Issue an erase for that page, then retry the page's first chunk. |
| `0x04` | Flash erase or program operation failed (hardware error, write protection, or no space) | Erase / Write | Treat as a fatal hardware error; surface to the user, do not retry. |

> **Note** The core's passthrough currently reports all node bootloader failures as reason `0x04` with no sub-code. A future protocol revision may surface the sub-code in the passthrough failure payload; documenting them here ensures the app's recovery logic is ready.

Both packet families share one UART, so while a passthrough is outstanding the core separates them: a bootloader frame accumulates in the passthrough's own buffer and everything else continues through the standard packet assembler. Neither is dropped, and a reply is never mistaken for standard traffic.

The command IDs follow the bootloader command order - identify, read, erase, write, CRC, jump to app - so a table row and its packet always carry the same rank.

| Name                   | ID | Request         | Response        | Note |
| ---------------------- | -- | --------------- | --------------- | ---- |
| Request identification | 0  | -               | App size, Page size, Name | |
| Request read           | 1  | Offset          | Offset, Payload | |
| Erase page             | 2  | Offset          | Page            | Offset must be page-aligned |
| Send write packet      | 3  | Offset, Payload | Offset          | Success only if the offset matches the request |
| Request CRC            | 4  | Length          | CRC             | CRC-32 over `[0, Length)` of the app region |
| Jump to app            | 5  | -               | Offset          | The node answers, then leaves the bootloader |
### Returning to the bootloader from the app
A device running an application hands itself back without a reset by calling the bootloader's published entry: the last word of the bootloader's 2 KB region holds a jump into the bootloader's frame loop, which skips the button test and the settle delay. It is triggered by the device service's own command (CID 4), addressed to that one device, and it is acknowledged before the jump so the requester is not left waiting. **CID 4 is mandatory on all devices that have a bootloader** (core and DAS nodes); the bootloader will refuse the request only on a device that genuinely lacks the bootloader entry stub.

### Bootloader entry stub contract (0x7FC)
The app-to-bootloader jump uses a fixed published address that is a build-time contract between the bootloader and the app. The contract is enforced by the linker and a post-link check so it cannot drift.

| Element              | Value / Mechanism                                            |
| -------------------- | ------------------------------------------------------------ |
| Published entry addr | `Bootloader::BL_ENTRY_ADDR = 0x7FC` ([Bootloader.h](../../firmware/src/Core/Functions/Bootloader.h)) — the last word of the DAS's 2 KB bootloader region. |
| Section placement    | `.bootentry` pinned at `0x7FC` by `-Wl,--section-start=.bootentry=0x7FC` in `platformio.ini` (`DAS_bootloader` env). |
| Stub symbol          | `BootloaderEntryStub` — a 4-byte RVC `jal` to `BootloaderEntry`, kept alive by `-Wl,--undefined=BootloaderEntryStub` (prevents `--gc-sections` from dropping it) and `__attribute__((section(".bootentry"), used, noinline))`. |
| Post-link check      | `scripts/bootloader_entry_check.py` runs as a post-build action; it fails the build if the stub is missing, not at `0x7FC`, if `.bootentry` is misplaced or runs past `0x800`, or if any other section overlaps the contract word. |
| App call site        | `DeviceEnterBootloaderJump()` in `Devices/DAS_v0.1/Main.h` (compiled with `DEVICE_HAS_BOOTLOADER_ENTRY`) casts `Bootloader::BL_ENTRY_ADDR` to a function pointer and calls it — no symbols from the bootloader image are referenced. |

The stub lives in the last word so the entry does not consume space from the bootloader's free tail. When the app jumps there, `BootloaderEntry` re-initialises the bootloader's UART, flash controller, and the `LastWritten` sentinel before entering the frame loop — the app's RAM state is not cleaned up because the bootloader's entry resets what it uses.
