The data types used across the protocol, with their enum value and encoding. A type needing more than a line is described in the chapters below the table.

| Name           | Enum  | Description                                                              |
| -------------- | ----- | ------------------------------------------------------------------------ |
| `None`         | 0x00  | No value there. A placeholder or spacer in metadata, or a deleted entry. |
| `Undefined`    | 0x01  | Not known yet; displayed in hex when there is anything to show.          |
| `SN`           | 0x02  | A serial number, a 14 byte UUID.                                         |
| `ID`           | 0x03  | A device ID, 16 bits: 6 of net and 10 of device. Described below.        |
| `Bool`         | 0x04  | true or false.                                                           |
| `Index`        | 0x05  | A 32bit signed integer.                                                  |
| `Number`       | 0x06  | A signed 16.16 fixed point value.                                        |
| `Vector`       | 0x01nn | A 1D array of `Number`, templated as `Vector<N>`: `0x0100 \| n`, n = the element count, 1..255. The field is n x 4 bytes, with no prefix. |
| `Matrix`       | 0x02rc | A 2D array of `Number`, templated as `Matrix<N,M>`: `0x0200 \| (r-1) << 4 \| (c-1)`, rows and cols 1..16, and `0x02FF` is 16 x 16. The field is r x c x 4 bytes, with no prefix: a 2x3 field is 24 B, not 28. A **field** holds at most 63 cells (252 B) because `Size` is one byte, so a shape above that is a legal type no field can carry (`BadShape`). |
| `Colour`       | 0x09  | Four `uint8` values, RGBA.                                               |
| `Text`         | 0x0A  | A variable-size character array.                                         |
| `Filename`     | 0x0B  | 8 characters.                                                            |
| `Enum`         | 0x0C  | A generic enum, used in dictionaries.                                    |
| `Uint32`       | 0x0E  | An unsigned 32bit integer.                                               |
| `DevType`      | 0x0F  | A device type, as listed in [[Devices]].                                 |
| `BlockInfo`    | 0x10  | A 32-bit register pointer: 10-bit type, 6-bit instance, 8-bit field and 8-bit key.                                           |
| `Char`         | 0x11  | One character, an element of a `Name`.                                   |
| `Name`         | 0x12  | 16 characters. The reusable type for any 16-character name.              |
| `UnknownKeyed` | 0x1000 | The generic dictionary marker.                                           |
| `Geometry`     | 0x1001 | A dictionary describing a geometric shape.                               |
| `Texture`      | 0x1002 | A dictionary describing a texture.                                       |

`ValueInfo.Type` is the full 16-bit value: nothing else lives in the field, and the whole word is the type. `ValueInfo.Size` is the value's byte length and must agree with a shaped type - a vector of n is 4n bytes and a matrix of r x c is 4rc - and a `Size` that disagrees with the shape is refused, not trusted. A matrix field holds at most 63 cells (252 B): `Size` is one byte, so the type can state a shape up to 16 x 16, but a shape over 63 cells can never satisfy it and is refused as a bad shape.

`Vector` and `Matrix` were `0x07` and `0x08`, and those codes are retired: a row that still carries one is a scalar of a type the list no longer defines, never a container. A stored table is rewritten with the new code, not reinterpreted, so a setup upload re-saves every `.DT_XX` and the setup archive's copy.
### ID
A device ID is 16 bits, of which 6 bits are the net and 10 bits are the device.

- Net
	- 0 is net local
	- 0x3F is a broadcast into all nets
	- 62 (64-2) valid nets
- Device
	- 0 is unassigned
	- 0x3FF is a broadcast
	- 0x3FE is a branch broadcast, not routed away (router tree not implemented)
	- 1021 (1024-3) maximum valid devices
	- 1 is always the core

An address is written as `NetID.Device`:

- 3F.0: all unassigned devices
- 3F.1: all cores
- 3F.3FF: everything
- 0.0: local unassigned devices
- 0.1: local core
- 0.8: local device 8
- 0.3FF: local broadcast
- 0.3FE: branch broadcast (not implemented)
- 3.2: device 2 in net 3
### Dictionaries
The keyed types, `UnknownKeyed`, `Geometry` and `Texture`, describe structured data as a dictionary of keys. Texture values name textures and effects. The generic dictionary is always key 0 with no value, a length of 0 and an invalid offset, which makes it a marker. The keys of the geometry and the texture dictionaries are listed in [[Modules and Blocks/LED Display]].
