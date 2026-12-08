The devices the firmware targets, with their pins, services, modules and storage geometry. Device-specific implementations are guarded with `BOARD_DeviceName`.

Use define `TYPE_CORE` for a Core or `TYPE_NODE` for a Node. (The multi-bus `TYPE_ROUTER` is described in [Router](Services/Router.md) and is not implemented yet.)

The bootloader drives the white LED as its boot indicator (see [Bootloader](Services/Bootloader.md)); the Tamu v2.0A and Valu v2.0 pre-date that specification and drive their red LED instead (the Tamu v2.0A has no white LED).
### Device Types
| Device             | Type |
| ------------------ | ---- |
| Unknown            | 0x00 |
| Tamu v2.0A         | 0x01 |
| Valu v2.0          | 0x02 |
| Dual Analog Sensor | 0x03 |
### Tamu v2.0A (ESP32-C3), Core and Node
| Feature            | Pins                 | Note |
| ------------------ | -------------------- | ---- |
| RSBus 3V3          | TX 21, RX 20, TXEN 9 |      |
| LED-Button         | 2                    | Contains a pull-up; button active low, LED active low |
| Gyr & Acc          | SDA 4, SCL 5         | LSM6DS3TR-C (0x6A), with 4k7 pull-ups |
| Fan PWM Output     | 6, 10                |      |
| LED Display Output | 0, 3                 |      |
| White LED          | Missing hardware     | Exception: the bootloader drives the red LED-Button (pin 2, active low) as its boot signal instead |
| Unused exposed     | 1, 7, 8              |      |
Services:

- Mandatory and Core
- USB Bootloader and passthrough, see [Bootloader](Services/Bootloader.md)
- Dynamic memory, under [Register](Services/Register.md)
- [Script](Services/Script.md)
- [Subscriptions](Services/Subscriptions.md), request and provide

Modules:

- LED Display, 2 instances
- Fan Output, 2 instances
- Acc & Gyr
- LED-Button

Page size: 4096 bytes
Table size: 4 pages
Storage: 948 kB
Bootloader: 384 kB
Clock re-sync interval: 150 s (+/-10% jitter)
### DAS v0.1 (CH32V003), Node
| Feature          | Pins                     | Note |
| ---------------- | ------------------------ | ---- |
| RSBus 3V3        | TX PD5, RX PD6, TXEN PD4 |      |
| LEDs             | Red PA1, White PD0       | Active high; the white LED is the bootloader indicator |
| Button           | PC0                      | Requires a pull-up; active low |
| Range selector 1 | PA2 - PC7 - PD3          | 330 Ohm, 10k Ohm and 330k Ohm, P-channel switches (high is off) |
| Range selector 2 | PC1 - PC2 - PC3          | 330 Ohm, 10k Ohm and 330k Ohm, P-channel switches (high is off) |
| Measuring 1      | PD2 (A3)                 |      |
| Measuring 2      | PC4 (A2)                 |      |

Services:

- Mandatory
- RSBus Bootloader, see [Bootloader](Services/Bootloader.md)
- [Subscriptions](Services/Subscriptions.md), provide only

Modules:

- Resistive measurement, 2 instances
- Button
- LED

Page size: 64 bytes (fast mode)
Table size: 2 pages
Storage: 512 B
Bootloader: 2 kB
Clock re-sync interval: 60 s (+0-15 s jitter)
### Valu v2.0 (CH32V203G8R6), Legacy Standalone Node with USB
| Feature           | Pins                                         | Note |
| ----------------- | -------------------------------------------- | ---- |
| LED-Button        | PA2                                          | Red, active high; exception: the bootloader drives this red LED as its boot signal |
| Buttons           | PB15, PB14, PB13                             | Requires a pull-down; active high |
| Fan PWM output    | PA8                                          |      |
| Measuring         | PA6 (ADC6), PA1 (ADC1), PA0 (ADC0)           | Reference resistor not defined |
| LED strip outputs | PA14, PB8                                    |      |
| OLED Display      | MOSI PA7, CLK PA5, CS PA4, DRST PA3, DDC PB0 |      |
| I2C bus           | SCL PB6, SDA PB7                             |      |
| UART              | RX PA10, TX PA9                              |      |

Services:

- Mandatory
- USB Bootloader, see [Bootloader](Services/Bootloader.md)
- App interface over USB, see [App Interface](Services/App%20Interface.md)
- Dynamic memory, under [Register](Services/Register.md)
- [Script](Services/Script.md)

Modules:

- LED Display, 2 instances
- Fan Output, 1 instance
- LED-Button
- Button, 3 instances
- OLED Display (TODO)
- Resistive measurement, 3 instances

Page size: 256 bytes (fast mode)
Table size: 2 pages
Storage: 8 kB
Bootloader: 12 kB
