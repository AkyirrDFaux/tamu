#pragma once

// The type vocabulary shared by the register, packet and block layers. Self-contained: the enums
// and the App Active bit masks below are spelled in <cstdint> types, so this header owns the
// include rather than relying on whichever header happened to come first.
#include <cstdint>

enum class DeviceType : uint16_t {
    Unknown         = 0x00,
    Tamu_v2_0A      = 0x01,
    Valu_v2_0       = 0x02, // CH32V203G8R6 (Docs/Devices.md)
    DualAnalogSensor = 0x03,
};

namespace Capabilities {
    constexpr uint32_t Core           = 1u << 0;
    // 1u << 2 was the CLI capability; the bit stays reserved so no other bit moves.
    constexpr uint32_t DynamicMemory  = 1u << 3;
    constexpr uint32_t Scripts        = 1u << 4;
    // 1u << 5 was the StorageFiles capability; obsolete (every device has storage files).
    constexpr uint32_t AppInterface   = 1u << 6;
    constexpr uint32_t SubscriptionRequest = 1u << 7;
    constexpr uint32_t Node           = 1u << 8;
    constexpr uint32_t SubscriptionProvide = 1u << 9;
    // The storage range form (Docs/Services/Storage.md, the paragraph under "File Ranges and
    // Streams"): CID 5 takes [Name][Offset][Length] and answers without a name echo, and CID 6
    // opens a stream with FLAG_START before its fragments. A bit of its own, appended after the
    // last one so no existing bit moves: a requester that does not find it reads the file from
    // offset 0 with the whole-file request it already knows rather than assume either shape.
    // Only a device whose read can stream a range carries it - the bus-only node does not.
    constexpr uint32_t StorageRange   = 1u << 10;
    // The render service (Docs/Services/Render.md): the display's instruction stack - its buffers,
    // their editing and the `.RD_XX` file - reached through the service's own command block
    // (0x0600-0x0608). Appended after the last bit so no existing bit moves; the app names the
    // same number (`app/lib/core/types.dart`, `Capability.render = 1u << 11`) and refuses to ask
    // a device that does not state it. A device without the renderer compiled in (no USE_RENDER,
    // i.e. the bus-only node) does not carry it.
    constexpr uint32_t Render         = 1u << 11;
}

enum class TriggerType : uint8_t {
    None               = 0, // canceled/to be deleted
    Periodic           = 1,
    OnChangePeriodic   = 2,
    OnChangeConfirm    = 3,
    EdgeRising         = 4,
    EdgeFalling        = 5,
    EdgeAny            = 6,
    DeltaPeriodic      = 7
};

// System block field 8 "App Active" (Docs/Services/System Block and Device Commands.md) is a BIT
// FIELD, not an enum index: one bit per app interface, and several may be set at once (the app on
// USB while a phone is on BLE). It used to be an `enum class AppActive { None, USB, BLE }`, which
// could only ever name ONE active interface - a device with both links up had to pick a winner
// and report something that was not true.
//
// The wire type stays one byte (DataType::Enum, size 1) so a reader written against the old enum
// still decodes it: it sees a small integer, `1` for USB, `2` for BLE and `3` for both. Nothing
// about the field number or its width changed; only what the byte means. The app labels the bits
// (app/lib/core/app_active.dart), so that numbering lives in one place on each side.
namespace AppActiveBits {
constexpr uint8_t USB  = 1u << 0; // the app is attached over USB
constexpr uint8_t BLE  = 1u << 1; // a phone is connected over BLE
// Reserve: the WiFi app link (the UDP transport in Docs/Services/App Interface.md) is not
// implemented, so bit 2 is never set today. It is named here so the app can label the bit the
// moment the firmware starts reporting it.
constexpr uint8_t WiFi = 1u << 2;

// The field's byte for the two links that exist: set at most these two bits, never WiFi.
constexpr uint8_t Of(bool Usb, bool Ble) { return (uint8_t)((Usb ? USB : 0u) | (Ble ? BLE : 0u)); }
} // namespace AppActiveBits

enum class DataType : uint16_t {
    None           = 0x00,
    Undefined      = 0x01,
    SN             = 0x02,
    Id             = 0x03,
    Bool           = 0x04,
    Index          = 0x05,
    Number         = 0x06,
    // A CONTAINER'S SHAPE IS IN ITS TYPE CODE (owner, 2026-12-06), so these two are family bases
    // and not what a live field carries: a vector is 0x0100 | n and a matrix is
    // 0x0200 | ((r-1) << 4) | (c-1). ValueTypeCode below is the only place that arithmetic lives.
    // A row that carries the bare VECTOR base is a named refusal (ValueShapeOf, MemoryTypes.h),
    // never a container of unknown size; the bare matrix base is a real 1x1 and is accepted.
    Vector         = 0x0100, // 0x0100 | n        n = element count, 1..255
    Matrix         = 0x0200, // 0x0200 | r-1 << 4 | c-1   rows and cols 1..16 (0x02FF is 16x16)
    Colour         = 0x09,
    Text           = 0x0A,  // variable-size character array
    Filename       = 0x0B,
    Enum           = 0x0C,
    Uint32         = 0x0E,
    DevType        = 0x0F,
    BlockInfo      = 0x10,  // 32-bit register pointer (type|inst|field|key)
    Char           = 0x11,  // one character, an element of a string
    Name           = 0x12,  // 16-character reusable type (any 16-char name)
    // Dictionary/texture extensions (not used by DAS)
    UnknownKeyed   = 0x1000, // generic dictionary marker (Docs/Data Formats.md 0x1000)
    Geometry       = 0x1001,
    Texture        = 0x1002
};

// The ONE place a shaped type code is built or taken apart. A value's shape is in its type, so a
// matrix field is exactly its cells on the wire (no 4-byte prefix: 2x3 is 24 B, not 28) and a
// vector never had one. `Size` stays the byte length and is cross-checked against the shape
// (MemoryTypes.h ValueShapeOf) - a disagreement is refused by name, never trusted.
//
// The families: 0x0100-0x01FF vector, 0x0200-0x02FF matrix, 0x1000-0x10FF dictionaries, and
// 0x0000-0x00FF is the scalar/legacy list above, unchanged. The bare vector base (0x0100) is not a
// shape - it names no element count - so ValueShapeOf refuses it. The bare matrix base (0x0200) is
// a shape like any other matrix code: it reads as 1 row and 1 col, a 1x1 of 4 bytes.
namespace ValueTypeCode {
constexpr uint16_t Vector(uint16_t Elements)
{
    return (uint16_t)((uint16_t)DataType::Vector | (Elements & 0xFF));
}
constexpr uint16_t Matrix(uint16_t Rows, uint16_t Cols)
{
    return (uint16_t)((uint16_t)DataType::Matrix | (((Rows - 1) & 0xF) << 4) | ((Cols - 1) & 0xF));
}
constexpr bool IsVector(uint16_t Type) { return (Type & 0xFF00) == (uint16_t)DataType::Vector; }
constexpr bool IsMatrix(uint16_t Type) { return (Type & 0xFF00) == (uint16_t)DataType::Matrix; }
// 0 is the bare base: not a vector, a refusal.
constexpr uint8_t Elements(uint16_t Type) { return (uint8_t)(Type & 0xFF); }
constexpr uint8_t Rows(uint16_t Type) { return (uint8_t)(((Type >> 4) & 0xF) + 1); }
constexpr uint8_t Cols(uint16_t Type) { return (uint8_t)((Type & 0xF) + 1); }
} // namespace ValueTypeCode

enum class BlockType : uint16_t {
    None           = 0x00,  // tombstone: no block here; stable until save compacts
    Undefined      = 0x01,  // valid block, type not yet specified
    System         = 0x00,  // System block (type 0, inst 0 in Register service)
    LEDButton      = 0x03,
    PWM            = 0x04,
    AccGyr         = 0x05,
    Vysi1Display   = 0x06,
    Deleted        = 0x07,
    ResistiveMeasure = 0x08,
    Button         = 0x09,
    LED            = 0x0A,
    BleSettings    = 0x0B, // BLE link settings + state (Blocks/BleSettings.h)
    WifiSettings   = 0x0C  // WiFi link settings + state (Blocks/WifiSettings.h; compile-in option)
    // The banked Dynamic range (0x3F0-0x3F3) is not an enum member: it is addressed by
    // BlockTypeRange (Core/Services/RegisterDefs.h). The Scripts range (0x3F4-0x3F7) is retired -
    // a script's inputs and outputs are its own memory, so no block type there names anything.
};

