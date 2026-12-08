RS485 bus with CSMA/CD at one rate for the whole tree. Supply voltage for a device is 3.3 V, or directly from USB PD (9 V to 20 V). The topology is a tree, with no time slots and no master: a device sends when the line is silent.
### Network Structure
The core is the main device in each network, and it assigns addresses. Routers are oriented with their main bus towards the core.

A router's other buses are branches. Another router may sit on a branch, but routers always point towards the core.

No nodes are allowed on buses crossing nets, which prevents discovery issues; only routers may connect through their branch buses.
#### Bus Rate
The rate is one symbol for the whole tree, `RSBUS_BAUD`, fixed at build time: 2 MBaud in the shipped build, with 1 MBaud and 460800 as the other supported values. A core and every node it addresses - app and bootloader alike - are built for the same rate, so the rate belongs to the tree and a device built for another one is not heard on it. Every wire timing derives from it: a byte is 10 bit times (8N1), which is 5 µs at 2 MBaud and 22 µs at 460800, and a frame is 129 bytes including the sync byte.
#### Sender
A transmission may start when the line has been silent for the time equivalent of:

	8 bytes + (packet priority / 8) bytes + a small random delay of 0 to 3 bytes.

The window is counted in wire bytes, so it shortens as the rate rises, but it keeps a floor of 10 µs: the transceiver's driver-enable delay and a receiver's own turnaround do not get faster when the wire does.

The sent data is verified against its own echo, as a feedback loop. The whole frame leaves before the echo is compared, so a collision cannot truncate it: it costs the attempt, and the sender waits for silence with a new random delay before repeating it. On a core the frame leaves in one DMA transaction and the driver is released at its last bit, before the echo is compared, so the line is free the moment the target begins to answer.

A start/sync byte, `0xAA`, is sent before the transmission begins.
#### Receiver
A simple state machine. It starts receiving when `0xAA` arrives, and the sync byte itself is dropped. If the target ID does not match the device, including broadcasts and invalid addresses when unassigned, the packet is discarded and the receiver waits for another start.

Packet validity is checked separately from the main loop, through the `ProcessBus` function.

On a core the bytes arrive by DMA: one transaction per burst, opened before a frame is sent and held across the gap in front of the answer, so an answer is taken by the transaction that was already running when it began. That gap is wall clock - the target's silence window plus its own build time - and a byte that arrives while no transaction is open is not received at all. The transaction ends on line silence longer than a threshold derived from a 900 µs target, `RS485_RX_IDLE_BITS`, clamped to the 10bit field the hardware provides: 900 µs at 460800, 511 µs at 2 MBaud. Its burst is copied into a ring that holds two whole transactions, so the assembler reads at the main loop's pace.
### Packets
| Section | Part           | Size          | Note |
| ------- | -------------- | ------------- | ---- |
| Generic | CRC8           | uint8         | Covers everything after; calculated only when leaving the device, checked only on entering it |
|         | Flags          | 8bit          |      |
|         | Reserved       | 4bit          |      |
|         | Priority       | 4bit          | 0 is the highest, default 8. |
|         | Payload Length | uint8         | In bytes |
| Routing | SRC ID         | uint16        | Source device's address |
|         | TGT ID         | uint16        | Target device's address |
|         | CMD            | uint16        | Command |
|         | TrID           | uint16        | Transaction ID |
| Payload |                | uint8[116] | Flexible size, command specific |

Flags:

	- REQACK, request a response
	- START, the first packet
	- STOP, the last packet
	- TYPE, request or response
	- FRAG, the first 4 payload bytes are fragmentation information: a `uint16` current fragment segment plus a `uint16` total segment count
	- SUCCESS, a response indicating success. It replaces the payload: an optional payload after it
	  carries detail.
	- FAIL, a response indicating an error. An optional payload after it carries the reason.

Priorities, highest first:

	- Errors
	- TimeSync packets
	- High priority subscriptions
	- Other
	- Low priority subscriptions
	- Streams
	- Logs

The maximum length is 128 bytes in total, and all devices handle it in full.
#### Transaction IDs
Reserved ranges:

| Service                                   | Range         | Type                                |
| ----------------------------------------- | ------------- | ----------------------------------- |
| System, Logs                              | 0x0000-0x0FFF | Incrementing, resets on overflow    |
| [Subscriptions](Services/Subscriptions.md) | 0x1000-0x1FFF | Table                               |
| [Scripts](Services/Script.md)              | 0x2000-0xEFFF | Slot based, asynchronous operations |
| App                                       | 0xF000-0xFFFF | Slot based, asynchronous operations |

Each new outgoing request packet carries a transaction ID, and repeats reuse it. Responses arrive on the same TrID as the request.

The individual ranges are managed by the respective service, typically as an incrementing counter or a slot table.

This connects asynchronous requests back to the correct function.
#### Dispatcher
The dispatcher is the device's single routing decision point: it decides whether a packet belongs to this
device or leaves it, and - when it stays - which local service owns it. Nothing else interprets the CMD
to pick a service.

**Inputs**
- The packet: SRC, TGT, CMD, TrID, flags, payload.
- This device's address and Net ID.
- The set of services compiled into this device.

**Decisions**, in order:
1. **Drop** a packet whose TGT is the invalid address.
2. **Stay in or leave?** The dispatcher makes this decision. A packet is "in" when its TGT is this
   device's address (a net-0 TGT resolves to our net), the broadcast address, or - on a core - the
   all-cores address; it then stays in for step 3. Any other TGT leaves the device on the bus. (A
   packet a router relays for a third device is the router's path, not the dispatcher's.)
3. **Owner.** A local packet goes to exactly one service:
   - a **request** goes to the service that owns its CMD;
   - a **reply** goes to the owner of its TrID, falling back to the CMD's service when the TrID is
     shared (the System service reuses one incrementing counter). A reply's CMD echoes the request, so
     the CMD alone cannot identify a replier.
   A local packet with no owner is an error, reported to the Log service.

**Outputs** - a single delivery to one local service, or a hand-off onto the bus, or nothing.

A service owns its own command IDs and allocates its own TrID range; the dispatcher reads only the CMD
and the TrID, never the payload.

An internal packet:

	Service (sender) → Dispatcher → Service (receiver)

An external packet:

	Service (sender) → Dispatcher (sender) → RSBus (sender) → Routers, optionally
	→ RSBus (receiver) → Dispatcher (receiver) → Service (receiver)
