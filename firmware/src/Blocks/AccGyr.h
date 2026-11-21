#pragma once

enum AccGyrError : uint16_t {
    ErrNone            = 0x0000,
    ErrBusGeneric      = 0x0001, // Failed to transmit/receive
    ErrDeviceNotFound  = 0x0002, // ACK failure (pullups/power)
    ErrInitFailed      = 0x0003  // Reset/Config sequence failed
};

// Acc&Gyr (Docs/Modules and blocks/Measurement.md): accelerometer + gyroscope combo.
// The ODR / full-scale fields are enums storing the INDEX into the device's supported
// option tables (below); the write triggers reconfigure the sensor and snap the stored
// value to the index actually applied.
//
// Field 7 is the attitude estimate (Blocks/AccGyrAttitude.h): ONE unit quaternion (w, x, y, z),
// Hamilton product, read as a rotation of a body-frame vector into the world frame, with world Z
// up. There is deliberately no Euler field beside it - Euler angles are derivable from this, and
// one quantity with one stated convention cannot disagree with a second copy of itself. Yaw is
// RELATIVE: an accelerometer and a gyroscope cannot observe absolute heading, so this is not a
// compass heading and never claims to be one.
//
// | Name                | F.K:SP | Flags | Size    | Note      |
// |---------------------|--------|-------|---------|-----------|
// | Sampling Rate       | 0      | TR,P  | Enum    | Hz        |
// | Range Acceleration  | 1      | TR,P  | Enum    | m/s^2     |
// | Range Angular       | 2      | TR,P  | Enum    | rad/s     |
// | Acceleration Filter | 3      | P     | Number  | EMA (0-1) |
// | Angular Filter      | 4      | P     | Number  | EMA (0-1) |
// | Acceleration        | 5      | RO    | Vector3 | m/s^2     |
// | Angular Velocity    | 6      | RO    | Vector3 | rad/s     |
// | Orientation         | 7      | RO    | Vector4 | quaternion (w,x,y,z), body -> world, Z up |

// Supported output data rates (Hz) - LSM6DS3 CTRL1_XL/CTRL2_G ODR codes 0b0001..0b1000.
enum AccGyrOdr : uint8_t {
    Odr12_5 = 0, Odr26, Odr52, Odr104, Odr208, Odr416, Odr833, Odr1660,
};

// The period (ms) at which the main loop actually reads a sample for each ODR index: the loop
// sleeps 2 ms, so the two highest rates can only be reached at 2 ms and the achieved rate tops out
// at ~500 Hz. The attitude estimator integrates over THIS period (not over the sensor's nominal
// 1/ODR), because this is how often a new sample reaches it - and the block's Sampling Rate field
// is what selects the entry, so a runtime rate change is picked up by the next sample.
static const uint16_t AccGyrOdrPeriodMs[8] = {80, 38, 19, 10, 5, 2, 2, 2};

// Accel full-scale options (g) mapped to the LSM6DS3TR CTRL1_XL FS_XL codes
// {00, 10, 11, 01} (datasheet Table 51).
enum AccGyrRangeAcc : uint8_t {
    Acc2g = 0, Acc4g, Acc8g, Acc16g,
};

// Gyro full-scale options (deg/s) mapped to the LSM6DS3TR CTRL2_G FS_G codes plus the
// FS_125 bit (datasheet Table 54): {00+FS_125, 00, 01, 10, 11}. No +-4000 dps range
// exists on this part.
enum AccGyrRangeAng : uint8_t {
    Ang125 = 0, Ang250, Ang500, Ang1000, Ang2000,
};

// The block's two halves (Docs/Services/Register.md): persistent settings + volatile values.
struct AccGyrPersistent {
    uint8_t SamplingRate = Odr104; // offset 0
    uint8_t RangeAcc = Acc16g;     // offset 1 (boot default matches the factory config)
    uint8_t RangeAng = Ang2000;    // offset 2
    Number AccFilter = N(1);       // offset 4, EMA coefficient 0-1 (1 = no filtering)
    Number AngFilter = N(1);       // offset 8
};
struct AccGyrVolatile {
    Vector<3> Acceleration;        // offset 0
    Vector<3> AngularVelocity;     // offset 12
    Vector<4> Orientation;         // offset 24: w, x, y, z - body -> world, world Z up
};

// Lock the layout: the schema offsets must match the natural C struct alignment.
static_assert(offsetof(AccGyrPersistent, SamplingRate) == 0, "AccGyr layout");
static_assert(offsetof(AccGyrPersistent, AccFilter) == 4, "AccGyr layout");
static_assert(offsetof(AccGyrVolatile, Acceleration) == 0, "AccGyr layout");
static_assert(offsetof(AccGyrVolatile, AngularVelocity) == 12, "AccGyr layout");
static_assert(offsetof(AccGyrVolatile, Orientation) == 24, "AccGyr layout");

bool OnAccGyrFrequencyChange(const StaticBlockDescriptor& Block, uint16_t Index, const void* Data, uint16_t DataLen);
bool OnAccGyrAccRangeChange(const StaticBlockDescriptor& Block, uint16_t Index, const void* Data, uint16_t DataLen);
bool OnAccGyrAngRangeChange(const StaticBlockDescriptor& Block, uint16_t Index, const void* Data, uint16_t DataLen);

const BlockEntry AccGyr_Entries[] = {
    { MakeFieldKey(0, 0), 0, {(uint16_t)DataType::Enum, sizeof(uint8_t), ValueTrigger | ValuePersistent} },
    { MakeFieldKey(1, 0), 1, {(uint16_t)DataType::Enum, sizeof(uint8_t), ValueTrigger | ValuePersistent} },
    { MakeFieldKey(2, 0), 2, {(uint16_t)DataType::Enum, sizeof(uint8_t), ValueTrigger | ValuePersistent} },
    { MakeFieldKey(3, 0), 4, {(uint16_t)DataType::Number, sizeof(Number), ValuePersistent} },
    { MakeFieldKey(4, 0), 8, {(uint16_t)DataType::Number, sizeof(Number), ValuePersistent} },
    { MakeFieldKey(5, 0), 0, {(uint16_t)DataType::Vector, sizeof(Vector<3>), ValueReadOnly} },
    { MakeFieldKey(6, 0), 12, {(uint16_t)DataType::Vector, sizeof(Vector<3>), ValueReadOnly} },
    { MakeFieldKey(7, 0), 24, {(uint16_t)DataType::Vector, sizeof(Vector<4>), ValueReadOnly} },
};

const BlockTrigger AccGyr_Triggers[] = {
    { MakeFieldKey(0, 0), OnAccGyrFrequencyChange },
    { MakeFieldKey(1, 0), OnAccGyrAccRangeChange },
    { MakeFieldKey(2, 0), OnAccGyrAngRangeChange },
};

const BlockSchema AccGyrSchema = {
    .Entries = AccGyr_Entries,
    .EntryCount = sizeof(AccGyr_Entries) / sizeof(BlockEntry),
    .Triggers = AccGyr_Triggers,
    .TriggerCount = sizeof(AccGyr_Triggers) / sizeof(BlockTrigger),
    .Type = BlockType::AccGyr,
};
