The architecture the firmware follows: what it needs, the services it is built from, and the rules its code follows.
### Needs
- High and low capacity [Devices](Devices.md), varying in RAM, flash and CPU speed
- Uses [RSBus and Packets](RSBus%20and%20Packets.md)
- Device-specific code for optimisation, covering architecture, GPIO, flash and similar
- A common command interface
- A red error LED and a white communication LED
- Everything aligned to 32 bits, though structs may be smaller inside
### Services
[Command ID Table](Command%20ID%20Table.md) is the index of all command IDs.
#### Mandatory
- [System Block and Device Commands](Services/System%20Block%20and%20Device%20Commands.md), which implicitly covers Static Memory under [Register](Services/Register.md)
- [Log Handler](Services/Log%20Handler.md)
- [Storage](Services/Storage.md)
#### Mandatory for Core
- SN Database, under [System Block and Device Commands](Services/System%20Block%20and%20Device%20Commands.md)
- [App Interface](Services/App%20Interface.md)
#### Mandatory for Routers
- [Router](Services/Router.md)
#### Mandatory for Sensor Nodes
- [Subscriptions](Services/Subscriptions.md), the provider side
#### Optional
- Dynamic memory, under [Register](Services/Register.md)
- [Script](Services/Script.md)
### Data Formats
The value and payload types are defined in [Data Formats](Data%20Formats.md).
### Modules
Sets of predefined memory blocks and the functions that together provide one unified feature to the device. A module is included per device by its capabilities, and almost always has device-specific implementations.
