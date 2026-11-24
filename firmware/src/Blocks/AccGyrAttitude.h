#pragma once

#include <cstdint>

#include "Core/Types/Number.h"

// Vector/Matrix (and the sqrt() the estimator needs) are compiled out on SCALAR_ONLY targets, and
// the Acc & Gyr block itself is core-only, so this header is core-only too.
#ifndef SCALAR_ONLY

// ===========================================================================
// Acc & Gyr attitude estimator: Kalman filter on a unit quaternion, fixed point only.
//
// WHAT IT REPORTS
//   A unit quaternion q = (w, x, y, z), Hamilton product, rotation convention
//   "body -> world": for a body-frame vector v, q * v * q^-1 is that vector in the world frame.
//   The world frame has Z up. This is block field 7 "Orientation".
//   q and -q are the same attitude; the filter carries one continuously and never re-derives it
//   from an absolute reference, so the sign is stable while the device runs.
//
// THE SEVEN STATES
//   The card's seven states are q (4) + gyro bias b (3). The filter carries them in the standard
//   error-state (multiplicative) form: q is the nominal state, kept exactly unit, and the Kalman
//   state is the 6-vector error (dtheta, db) - a body-frame attitude error and a bias error.
//   The covariance is 6x6 on that tangent space, which is what an EKF on a constrained quaternion
//   is doing anyway: an additive 7-state covariance has to re-normalise q every step, and every
//   re-normalisation silently changes the meaning of its own covariance rows. The estimate is
//   still a Kalman filter with a propagated covariance and a computed gain - the gain is not a
//   hand-picked blend of gyro and accelerometer.
//
//   predict:  q  <- q * Exp(w - b)          (body-frame rotation over one sample)
//             P  <- F P F^T + Q,  F = [[I - [w-b]dt, -I*dt], [0, I]]
//   update:   the accelerometer's gravity direction (see below), three scalar updates
//
// MEASUREMENT
//   At rest an LSM6DS3 reads the gravity REACTION, so the normalized accelerometer sample u is the
//   world +Z axis expressed in the body frame, i.e. u = R^T * e_z. The predicted value is the same
//   row of R(q): g_b = (2(xz+wy), 2(yz-wx), 1-2(x^2+y^2)). With a small body-frame attitude error
//   dtheta (true = estimate * Exp(dtheta)), the innovation is
//       u - g_b = [g_b x] dtheta,     so H = [[g_b x], 0].
//   Every row of [g_b x] is orthogonal to g_b, so the unobservable direction (rotation about the
//   gravity axis, i.e. yaw) is annihilated automatically - the filter never claims to know it.
//   The 3-row measurement is processed as three scalar updates. With a diagonal R (which this is,
//   one variance on each axis) sequential scalar updates are algebraically identical to the 3x3
//   vector update, and they avoid forming and inverting a 3x3 matrix (see S^-1 below).
//
// YAW IS RELATIVE. Accelerometer + gyroscope cannot observe absolute heading: with no magnetometer
//   there is nothing to tell the filter which way north is, and a bias about the world vertical is
//   unobservable too. Yaw is therefore the integral of the measured rate about the vertical, whose
//   error grows with the (unobservable) vertical bias and with the gyro's own scale/noise error.
//   The estimate never claims an absolute heading and the block exposes no heading field.
//
// INPUTS
//   The RAW, per-range-scaled samples - i.e. what fields 5 and 6 read BEFORE their EMA. The filter
//   owns its own dynamics (the Kalman gain is its weighting); feeding it an already-EMA'd value
//   would put a second, user-configured lag inside the measurement and make the covariance a lie.
//   Consequence for the user: raising the Acceleration/Angular Filter fields smooths the reported
//   Acceleration and Angular Velocity, and does NOT change the orientation - the estimate has its
//   own, fixed amount of smoothing. A heavier EMA on the accel does not make the attitude quieter.
//
// FIXED POINT: Q16.16 THROUGHOUT (raw = value * 65536, Core/Types/Number.h's DECIMAL).
//   quantity                        unit                 range here          raw range
//   ------------------------------  -------------------  ------------------  ------------
//   in: gyro (field 6's source)     rad/s                +-34.91 (2000 dps)  +-2.29e6
//   in: accel (field 5's source)    m/s^2                +-156.9 (16 g)      +-1.03e7
//   out: quaternion q               -                    [-1, 1]             +-65536
//   rate increment per sample       rad                  +-0.35 (at 10 ms)   +-2.29e4
//   pending rotation (uncommitted)  rad                  +-0.9 deg           +-1024
//   dt ("Dt")                       s                    +-0.08              +-5243
//   dtheta (attitude error state)   crad (0.01 rad)      +-17.5 (10 deg)     +-1.15e6
//   b (gyro bias state)             crad/s               +-20 (11.5 deg/s)   +-1.31e6
//   P (covariance)                  crad^2 / crad*crad/s / (crad/s)^2  +-3050  +-2.0e8
//   y (innovation)                  crad                 +-78.5 (45 deg)     +-5.15e6
//   S (innovation variance)         crad^2               >= R = 27           1.77e6
//   K (gain)                        dimensionless        +-1                 +-65536
//
//   Why CENTIRADIAN and not radian: the bias state has to be good to well under 0.001 deg/s to hold
//   a 1 degree tilt over ten minutes, and a radian Q16.16 bias has a resolution of 1.5e-5 rad/s
//   (0.00088 deg/s) - half the error budget, spent on quantisation alone. At 0.01 rad per unit the
//   bias resolves 8.8e-6 deg/s. The covariance follows its states' units (a mixed-unit matrix has
//   to, since one scale serves every entry), and the largest entry the filter can produce, the
//   unobserved yaw variance, is 3050 crad^2 - 2.0e8 in raw form, which fits the 32-bit state with
//   room for a 3-term sum before anything overflows.
//
//   SCALING IS DONE IN FOUR PLACES, and nowhere else:
//     1. rad -> crad: the innovation (u - g_b) is multiplied by 100 when it is formed;
//     2. crad -> rad: the attitude correction is divided by 100 before it rotates q;
//     3. crad/s -> rad/s: the bias is divided by 100 before it is subtracted from the gyro;
//     4. the Q16.16 fixed point itself: every multiply is (a*b)>>16 and every divide (a<<16)/b on
//        a 64-bit intermediate (AgAttMul / AgAttDiv). Nothing here is float.
//
// RATE INTEGRATION CARRIES ITS REMAINDER. dt comes from the block's configured ODR (field 0) - its
//   period table, which is also what paces the main loop's reads - and the increment is formed as
//   (rate * PeriodMs) / 1000 with the division's remainder carried per axis (Rem[]). The running
//   sum of the increments is therefore exactly the sum of the rates: no accumulated scale error
//   from a dt rounded into 16.16, and a rate change at runtime is picked up by the next sample.
//   The rotation itself accumulates in Pending[] and is composed into the quaternion only once it
//   is worth committing (see AgAttCommit) - below that, one LSB of delta quaternion is more than
//   the increment, and the quaternion would step off the unit sphere.
//
// S^-1 IS NEVER FORMED. S is a scalar per scalar update: S = h P h^T + R, one number, and the gain
//   is K = P h^T / S - six divisions by that one number, no matrix inverse, no determinant. S is
//   floored at R (which is > 0), so the division can never be by zero or by a value small enough to
//   explode the gain; |K| is additionally clamped at 1.0 - a scalar update can null the innovation it
//   was computed from and no more, so a larger entry is a broken covariance, not a bigger correction.
//
// THE UNOBSERVABLE DIRECTIONS ARE REMOVED FROM P AND FROM BOTH CORRECTIONS. Without a magnetometer
//   every row of H = [g_b x] is orthogonal to g_b, so the measurement cannot say anything about a
//   rotation about the gravity axis, nor about a gyro bias along it (its whole effect is that same
//   rotation). The filter therefore (a) confines the covariance to the observable subspace after the
//   predict - P <- Pi P Pi with Pi = I - g_b g_b^T on each block, so the yaw/vertical-bias variance
//   can never leak into the rows the measurement does observe - and (b) projects that direction out of
//   both corrections it produces (the attitude correction and the bias correction). Both halves are
//   needed: leaving (a) out was E92, where the unobservable variance rotated into the observable axes
//   over 18 min, the gain passed 1 and the clamped update pushed the estimate away from the
//   accelerometer (98 deg of tilt error on a device that never moved). Leaving (b) out walks the bias
//   and the yaw along g_b on the strength of that covariance (measured 4.8 degrees of yaw on a rig
//   whose bias was on x and y only, where nothing should move the yaw at all).
//
// WHAT IT DOES NOT KNOW (stated, not fixed):
//   - absolute yaw (see above);
//   - anything while |a| is far from 1 g: with the accelerometer reading 16 g the sample is not a
//     gravity reference, so the update is skipped (Gated counts it) and the filter free-runs on the
//     gyro - the tilt then drifts at the bias rate until a 1 g sample returns;
//   - linear acceleration is indistinguishable from a tilt, so sustained acceleration tilts the
//     estimate. That is the sensor set's limitation, not the filter's;
//   - gyro saturation: a rate beyond the configured full scale reads as the full scale, and the
//     filter integrates what it is told.
// ===========================================================================

// Tuning, all Q16.16 raw, all per SAMPLE (not per second).
// Process noise: the attitude random walk, 0.02 crad^2 per sample. With R below that is a time
// constant of ~0.4 s at 10 ms - fast enough to settle a step, slow enough not to chase noise.
static constexpr int32_t AgAttQTheta = 1311;      // 0.02 crad^2
// The bias is a random walk too, but a very slow one: 1.5e-5 (crad/s)^2 is the smallest value
// 16.16 can hold, and one per sample would be 0.5 crad/s of drift per sqrt(10 min) - two orders
// of magnitude more than a MEMS gyro's bias stability. It is therefore applied once every
// AgAttQBiasPeriod samples: 1.2e-7 per sample, 0.09 crad/s over ten minutes.
static constexpr int32_t AgAttQBias = 1;          // 1.5e-5 (crad/s)^2, applied once per period
static constexpr uint16_t AgAttQBiasPeriod = 128; // 2^7, so the test is a mask
// Measurement noise: 3 degrees, 1 sigma. The accelerometer's own noise is far smaller; this is
// sized for vibration, which is what actually corrupts a tilt reading.
static constexpr int32_t AgAttRAccel = 1770000;   // 27 crad^2
// Initial uncertainty: 10 degrees of tilt, 2 crad/s of bias (the part is ~0.5 deg/s out of the box).
static constexpr int32_t AgAttPTheta0 = 20000000; // 305 crad^2
static constexpr int32_t AgAttPBias0 = 262144;    // 4 (crad/s)^2
// Clamps. P: 3050 crad^2, chosen so a 3-term row sum (3x2.0e8 raw) still fits an int32.
// Bias: 20 crad/s. Innovation: 45 degrees.
// Gain: 1.0. The gain ALONG the measurement direction is h P h^T / S = P_obs / (P_obs + R), which is
// in [0,1] by construction, so a scalar update can null the innovation it was computed from and no
// more. An individual entry can exceed 1 while the prior is still isotropic (|h| < 1 for a tilted
// gravity direction, measured -1.063 on the first update after init, where P is the 305 crad^2 P0), so
// the cap truncates that one transient sample; what it must never allow is the old 2.0, which at the
// E92 transition reflected the estimate across the measurement and pushed it away from the
// accelerometer. After the first update the measured maximum over an hour is 0.55, falling to 0.02.
static constexpr int32_t AgAttPMax = 200000000;
static constexpr int32_t AgAttBiasMax = 1310720;
static constexpr int32_t AgAttInnovMax = 5150000;
static constexpr int32_t AgAttGainMax = 65536;
// The rotation integrated per sample is accumulated in Pending[] and composed into the quaternion
// only once it is worth at least 1024 raw = 0.9 degrees. Reason, measured on the integrator alone
// with a throwaway host probe: the composition q <- q*Exp(r) needs cos(|r|/2), and for a 0.5 deg/s
// sample |r| is 5 raw, so cos = 1 - 3e-9 rounds to exactly 1 - the term that keeps the quaternion on
// the unit sphere is lost, the vector part accumulates like an ANGLE instead of like a sine, and the
// estimate drifts by |r|^3/6 per step: measured 4.7 % of a 1 rad rotation at 0.5 deg/s, 0.05 % at
// 100 deg/s. At 0.9 degrees per commit the same rotation integrates to 0.03 %, and a 100 deg/s
// sample (1100 raw at 10 ms) commits every sample anyway.
static constexpr int32_t AgAttCommit = 1024;

struct AccGyrAttitude
{
    int32_t Quat[4] = {65536, 0, 0, 0}; // w, x, y, z: body -> world, unit (Q16.16 -)
    int32_t Bias[3] = {0, 0, 0};        // gyro bias, crad/s (Q16.16 crad/s)
    int32_t Cov[6][6] = {};             // error covariance, symmetric; units per state
    int32_t Rem[3] = {0, 0, 0};         // rate integration remainder, 1/1000 of a Q16.16 rad LSB
    int32_t Half[3] = {0, 0, 0};        // delta-quaternion remainder, Q16.16 D LSBs
    int32_t Pending[3] = {0, 0, 0};     // rotation integrated but not yet composed into Quat (rad)
    uint16_t Ticks = 0;                 // samples since the last bias process-noise injection
    uint16_t Gated = 0;                 // samples whose accel update was skipped
    uint16_t Clamped = 0;               // state/covariance/gain clamps applied (diagnostic only)
    int32_t LastGainMax = 0;            // largest |K| of the last sample's updates (diagnostic)
    bool Ready = false;                 // the tilt has been taken from a real accel sample
};

// Q16.16 multiply, 64-bit intermediate, rounded to the nearest LSB.
// ROUNDED, not truncated: `(a*b)>>16` floors, so once the quaternion's w is below 1 every product
// with it comes up short by most of an LSB, per sample, for ever. Measured on the quaternion
// integrator alone, truncation lost 35 % of a 0.5 deg/s rotation and 1.7 % of a 100 deg/s one - a
// scale error no accelerometer correction can undo, since it lands in the yaw. Rounding makes that
// error zero-mean: a random walk of half an LSB per sample instead of a bias.
static inline int32_t AgAttMul(int32_t A, int32_t B)
{
    return (int32_t)((((int64_t)A * (int64_t)B) + 32768) >> 16);
}

// Q16.16 divide, (a<<16)/b, rounded half away from zero (a truncating divide would bias every
// rotation towards zero by up to an LSB per sample). 0 for a zero divisor.
static inline int32_t AgAttDiv(int32_t A, int32_t B)
{
    if (B == 0)
        return 0;
    int64_t Num = ((int64_t)A) << 16;
    const int64_t AbsB = B < 0 ? -((int64_t)B) : (int64_t)B;
    if ((Num >= 0) == (B > 0))
        Num += AbsB / 2;
    else
        Num -= AbsB / 2;
    return (int32_t)(Num / (int64_t)B);
}

// Integer square root of a non-negative 64-bit value (digit by digit, `floor(sqrt(V))`).
//
// The sums this header takes roots of do not fit 32 bits: a unit quaternion's four squared raw
// components sum to 4*65536^2 = 1.7e10, and a rotation vector's three sum to the same order. Taking
// the root of `(sum >> 16)` instead - which is what the first version of this file did - throws
// away the low 16 bits of a value whose low bits ARE the answer at small angles: for a 0.5 deg/s
// sample the squared rate falls under one LSB and the root came out zero, so the integrator fell
// back to a linear path and lost 35 % of the rotation. The root is taken on the full sum here.
static inline int32_t AgAttSqrt64(int64_t V)
{
    if (V <= 0)
        return 0;
    uint64_t X = (uint64_t)V;
    uint64_t Res = 0;
    uint64_t Bit = (uint64_t)1 << 62;
    while (Bit > X)
        Bit >>= 2;
    while (Bit != 0)
    {
        if (X >= Res + Bit)
        {
            X -= Res + Bit;
            Res = (Res >> 1) + Bit;
        }
        else
        {
            Res >>= 1;
        }
        Bit >>= 2;
    }
    return (int32_t)Res;
}

// sqrt of a non-negative Q16.16 value, in Q16.16: sqrt(A/65536)*65536 = sqrt(A*65536).
static inline int32_t AgAttSqrt(int32_t A)
{
    if (A <= 0)
        return 0;
    return AgAttSqrt64((int64_t)A << 16);
}

static inline int32_t AgAttAbs(int32_t A) { return A < 0 ? -A : A; }

static inline int32_t AgAttClamp(int32_t Value, int32_t Limit, uint16_t &Clamped)
{
    if (Value > Limit)
    {
        Clamped++;
        return Limit;
    }
    if (Value < -Limit)
    {
        Clamped++;
        return -Limit;
    }
    return Value;
}

// q <- q * p, Hamilton product. "q" rotates body -> world; right-multiplying applies the second
// rotation in the BODY frame, which is the convention the error state and the increments use.
//
// Each component's four products are summed in 64 bits and rounded ONCE. Rounding each product
// separately (the obvious reading of AgAttMul) would put up to half an LSB of truncation into every
// term of every component of every sample; summing first leaves one rounding.
static inline void AgAttQuatMul(const int32_t A[4], const int32_t B[4], int32_t Out[4])
{
    const int64_t W = (int64_t)A[0] * B[0] - (int64_t)A[1] * B[1] - (int64_t)A[2] * B[2] - (int64_t)A[3] * B[3];
    const int64_t X = (int64_t)A[0] * B[1] + (int64_t)A[1] * B[0] + (int64_t)A[2] * B[3] - (int64_t)A[3] * B[2];
    const int64_t Y = (int64_t)A[0] * B[2] - (int64_t)A[1] * B[3] + (int64_t)A[2] * B[0] + (int64_t)A[3] * B[1];
    const int64_t Z = (int64_t)A[0] * B[3] + (int64_t)A[1] * B[2] - (int64_t)A[2] * B[1] + (int64_t)A[3] * B[0];
    Out[0] = (int32_t)((W + 32768) >> 16);
    Out[1] = (int32_t)((X + 32768) >> 16);
    Out[2] = (int32_t)((Y + 32768) >> 16);
    Out[3] = (int32_t)((Z + 32768) >> 16);
}

// Scales a quaternion back to unit norm. The root is taken on the full 64-bit sum of the squared
// raw components, so the norm itself is exact to an LSB instead of to a truncated |q|^2.
static inline void AgAttQuatNormalize(int32_t Q[4])
{
    int64_t Sum = 0;
    for (int i = 0; i < 4; i++)
        Sum += (int64_t)Q[i] * (int64_t)Q[i];
    const int32_t Norm = AgAttSqrt64(Sum); // |q| in Q16.16
    if (Norm <= 0)
    {
        Q[0] = 65536; Q[1] = 0; Q[2] = 0; Q[3] = 0;
        return;
    }
    for (int i = 0; i < 4; i++)
        Q[i] = AgAttDiv(Q[i], Norm);
}

// |R| in Q16.16 for a rotation vector, exact down to a one-LSB increment.
static inline int32_t AgAttTheta(const int32_t R[3])
{
    const int64_t Sum = (int64_t)R[0] * R[0] + (int64_t)R[1] * R[1] + (int64_t)R[2] * R[2];
    return AgAttSqrt64(Sum);
}

// The exponential map's two factors for t = |R|:
//   F = sin(t/2)/t   (the vector part's scale, 1/2 at small t)
//   C = cos(t/2)     (the scalar part)
// Both from their series below 0.1 rad, where Number's sin()/cos() are the less accurate ones, and
// from sin()/cos() above it, where 0.1 % of a 12.5 Hz sample's rotation is 0.006 degrees.
static inline void AgAttExpFactors(int32_t Theta, int32_t &F, int32_t &C)
{
    if (Theta < 6554) // 0.1 rad per sample
    {
        const int32_t T2 = AgAttMul(Theta, Theta);
        const int32_t T4 = AgAttMul(T2, T2);
        F = 32768 - T2 / 48 + T4 / 3840; // sin(t/2)/t
        C = 65536 - T2 / 8 + T4 / 384;   // cos(t/2)
    }
    else
    {
        const int32_t HalfAngle = Theta / 2;
        F = AgAttDiv(sin(Number::FromRaw(HalfAngle)).Value, Theta);
        C = cos(Number::FromRaw(HalfAngle)).Value;
    }
}

// Exp(R) as a quaternion, without any remainder: used for the covariance's rotation, where a
// fraction of an LSB is meaningless.
static inline void AgAttExpQuat(const int32_t R[3], int32_t D[4])
{
    const int32_t Theta = AgAttTheta(R);
    if (Theta == 0)
    {
        D[0] = 65536; D[1] = 0; D[2] = 0; D[3] = 0;
        return;
    }
    int32_t F, C;
    AgAttExpFactors(Theta, F, C);
    D[0] = C;
    for (int i = 0; i < 3; i++)
        D[1 + i] = AgAttMul(R[i], F);
}

// Rotation matrix of a unit quaternion: R = I + 2w[v x] + 2[v x]^2, which rotates a body-frame
// vector into the world frame - the same convention as Quat itself.
static inline void AgAttQuatToMatrix(const int32_t Q[4], int32_t M[3][3])
{
    const int32_t X = Q[1], Y = Q[2], Z = Q[3], W = Q[0];
    const int32_t XX = AgAttMul(X, X), YY = AgAttMul(Y, Y), ZZ = AgAttMul(Z, Z);
    const int32_t XY = AgAttMul(X, Y), XZ = AgAttMul(X, Z), YZ = AgAttMul(Y, Z);
    const int32_t WX = AgAttMul(W, X), WY = AgAttMul(W, Y), WZ = AgAttMul(W, Z);
    M[0][0] = 65536 - 2 * (YY + ZZ);
    M[0][1] = 2 * (XY - WZ);
    M[0][2] = 2 * (XZ + WY);
    M[1][0] = 2 * (XY + WZ);
    M[1][1] = 65536 - 2 * (XX + ZZ);
    M[1][2] = 2 * (YZ - WX);
    M[2][0] = 2 * (XZ - WY);
    M[2][1] = 2 * (YZ + WX);
    M[2][2] = 65536 - 2 * (XX + YY);
}

// q <- q * Exp(R), R the body-frame rotation vector of one sample (rad, Q16.16).
//
// The exponential map is (cos(t/2), f(t) * R) with t = |R| and f(t) = sin(t/2)/t. f is a plain
// series in t (1/2 - t^2/48 + t^4/3840 ...), exact to an LSB for every increment under 0.1 rad per
// sample - everything up to 600 deg/s at 104 Hz - and only Number's sin() above that, where its
// 0.1 % error is worth 0.006 degrees of a 12.5 Hz sample.
//
// Each component of the vector part carries its own remainder (Half[]): one LSB of delta
// quaternion is TWO LSB of rotation, so a constant 5-LSB increment truncated into a 2-LSB delta
// integrates 20 % slow and rounding it integrates 20 % fast (both measured). With the remainder the
// running sum is exactly sum(R) * f.
static inline void AgAttQuatPredict(int32_t Q[4], const int32_t R[3], int32_t Half[3])
{
    const int32_t Theta = AgAttTheta(R);
    if (Theta == 0)
        return; // no rotation this sample; the remainders stay where they are

    int32_t F, C;
    AgAttExpFactors(Theta, F, C);

    int32_t D[4];
    D[0] = C;
    for (int i = 0; i < 3; i++)
    {
        const int64_t Want = (int64_t)R[i] * (int64_t)F + (int64_t)Half[i]; // 1/65536 of a D LSB
        D[1 + i] = (int32_t)(Want / 65536);
        Half[i] = (int32_t)(Want - (int64_t)D[1 + i] * 65536);
    }

    int32_t Out[4];
    AgAttQuatMul(Q, D, Out);
    AgAttQuatNormalize(Out);
    for (int i = 0; i < 4; i++)
        Q[i] = Out[i];
}

// Splits a vector into direction + magnitude (Q16.16). The squares are summed in 64 bits and the
// sum is shifted down by 20 before the root: at 16 g the true Q16.16 |a|^2 (4.9e9 raw) does not fit
// an int32, so the root is taken on |a|^2/16 and the magnitude is scaled back by 4.
// Returns false for a zero vector (no direction to take).
static inline bool AgAttUnit(const int32_t In[3], int32_t Out[3], int32_t &MagOut)
{
    const int64_t Sum = (int64_t)In[0] * In[0] + (int64_t)In[1] * In[1] + (int64_t)In[2] * In[2];
    const int32_t Quarter = AgAttSqrt((int32_t)(Sum >> 20)); // |a| / 4
    MagOut = Quarter * 4;
    if (MagOut <= 0)
        return false;
    for (int i = 0; i < 3; i++)
        Out[i] = AgAttDiv(In[i], MagOut);
    return true;
}

// Takes the tilt from one accelerometer sample, with yaw = 0. The shortest-arc rotation that maps
// the measured gravity direction u to world +Z is
//     w = sqrt((1 + u_z)/2),  v = (u x e_z) / (2w) = (u_y, -u_x, 0) / (2w),
// so the estimate's gravity direction in the body frame equals the measurement and nothing is
// claimed about heading. Upside down (u_z -> -1) is the singularity: any 180 degree tilt will do,
// and the one about X is chosen.
static inline void AgAttSetTilt(AccGyrAttitude &E, const int32_t Accel[3])
{
    int32_t U[3] = {0, 0, 65536};
    int32_t Mag = 0;
    if (!AgAttUnit(Accel, U, Mag))
    {
        E.Quat[0] = 65536; E.Quat[1] = 0; E.Quat[2] = 0; E.Quat[3] = 0;
        return;
    }

    const int32_t W = AgAttSqrt((65536 + U[2]) / 2);
    if (W < 64) // within ~0.1 degree of pointing straight down: the shortest arc is undetermined
    {
        E.Quat[0] = 0; E.Quat[1] = 65536; E.Quat[2] = 0; E.Quat[3] = 0;
        return;
    }
    E.Quat[0] = W;
    E.Quat[1] = AgAttDiv(U[1], 2 * W);
    E.Quat[2] = AgAttDiv(-U[0], 2 * W);
    E.Quat[3] = 0;
    AgAttQuatNormalize(E.Quat);
}

// Removes the UNOBSERVABLE SUBSPACE from the covariance (observability-constrained EKF).
//
// Two directions of the 6-state error space can never be told from the accelerometer:
//   - a rotation about the gravity axis (yaw): the error vector [G; 0];
//   - a gyro bias along the gravity axis, whose effect is that same rotation: [0; G].
// With no magnetometer there is nothing that could correct either, so their variance must not reach
// the observable axes at all. A per-entry clamp does not achieve that (which is what this file did
// first): the attitude process noise adds to all three diagonals every sample and the predict step
// rotates P_tt around the body, so the unobservable variance is carried into the observable rows.
// Measured on E92: P_theta grew 305 -> 1417 crad^2 over 1000 s on a device that never moved, the gain
// of an entry correlated with the yaw direction rose past 1, and the clamped update then pushed the
// estimate AWAY from the accelerometer until the tilt error was 98 deg.
//
// P <- Pi P Pi with Pi = I - G G^T applied to every 3x3 block, i.e. every row and column along G is
// zeroed after the predict. The observable 2-D subspace then carries the whole covariance and the
// unobservable one carries none, which is what makes the gain behave: the largest entry left is the
// observable variance, and K = P h^T / S stays far below 1.
//
// The scalar updates that follow are orthogonal to G in both the attitude and bias parts
// (h = [G x], 0), so they preserve the confinement exactly: G^T K = 0 and G^T (h P) = 0, hence the
// zeroed rows/columns stay zeroed and no information is invented for the unobservable directions.
static inline void AgAttConfineObservable(AccGyrAttitude &E, const int32_t G[3])
{
    // (I - N N^T) P (I - N N^T) with N = [ [G;0], [0;G] ] is blockdiag(Pi, Pi) P blockdiag(Pi, Pi),
    // so each 3x3 block is projected on its own: Pi A Pi = A - G (A G)^T - (A^T G) G^T
    //                                            + (G^T A G) G G^T.
    for (int RowBlk = 0; RowBlk < 2; RowBlk++)
    {
        for (int ColBlk = 0; ColBlk < 2; ColBlk++)
        {
            int32_t B[3][3];
            for (int i = 0; i < 3; i++)
                for (int j = 0; j < 3; j++)
                    B[i][j] = E.Cov[3 * RowBlk + i][3 * ColBlk + j];

            // A G and A^T G differ on the cross blocks (A is only symmetric inside a block).
            int32_t AG[3], AtG[3];
            for (int i = 0; i < 3; i++)
            {
                AG[i] = AgAttMul(B[i][0], G[0]) + AgAttMul(B[i][1], G[1]) + AgAttMul(B[i][2], G[2]);
                AtG[i] = AgAttMul(B[0][i], G[0]) + AgAttMul(B[1][i], G[1]) + AgAttMul(B[2][i], G[2]);
            }
            const int32_t Gt = AgAttMul(G[0], AG[0]) + AgAttMul(G[1], AG[1]) + AgAttMul(G[2], AG[2]);

            for (int i = 0; i < 3; i++)
            {
                for (int j = 0; j < 3; j++)
                {
                    // Pi A Pi = A - G (G^T A) - (A G) G^T + (G^T A G) G G^T. The last term is a
                    // product of three Q16.16 factors, hence two multiplies.
                    B[i][j] = B[i][j] - AgAttMul(G[i], AtG[j]) - AgAttMul(AG[i], G[j]) +
                              AgAttMul(Gt, AgAttMul(G[i], G[j]));
                }
            }

            for (int i = 0; i < 3; i++)
            {
                for (int j = (RowBlk == ColBlk) ? i : 0; j < 3; j++)
                {
                    E.Cov[3 * RowBlk + i][3 * ColBlk + j] = B[i][j];
                    E.Cov[3 * ColBlk + j][3 * RowBlk + i] = B[i][j]; // mirror: P stays symmetric
                }
            }
        }
    }
}

static inline void AccGyrAttitudeReset(AccGyrAttitude &E)
{
    E = AccGyrAttitude();
}

// The attitude the block reports: the committed quaternion with the pending rotation applied.
// |Pending| <= AgAttCommit (0.9 degrees), so the linear delta is exact to a fraction of an LSB.
static inline void AgAttQuaternion(const AccGyrAttitude &E, int32_t Out[4])
{
    const int32_t D[4] = {65536, E.Pending[0] / 2, E.Pending[1] / 2, E.Pending[2] / 2};
    AgAttQuatMul(E.Quat, D, Out);
    AgAttQuatNormalize(Out);
}

// One IMU sample. Gyro in rad/s, Accel in m/s^2 (both the raw, per-range-scaled values - not the
// EMA outputs), PeriodMs the sample period the block's configured ODR asks for.
static inline void AccGyrAttitudeStep(AccGyrAttitude &E, const int32_t Gyro[3], const int32_t Accel[3],
                                      uint16_t PeriodMs)
{
    if (PeriodMs == 0 || PeriodMs > 100)
        PeriodMs = 10; // no usable ODR: the 104 Hz default period
    const int32_t Dt = (int32_t)((65536LL * (int64_t)PeriodMs) / 1000); // s, Q16.16

    if (!E.Ready)
    {
        // First sample: tilt only. The covariance starts at P0 and the gyro is not integrated yet.
        AgAttSetTilt(E, Accel);
        for (int i = 0; i < 6; i++)
            for (int j = 0; j < 6; j++)
                E.Cov[i][j] = 0;
        for (int i = 0; i < 3; i++)
        {
            E.Cov[i][i] = AgAttPTheta0;
            E.Cov[3 + i][3 + i] = AgAttPBias0;
            E.Bias[i] = 0;
            E.Rem[i] = 0;
            E.Half[i] = 0;
            E.Pending[i] = 0;
        }
        E.Ticks = 0;
        E.Gated = 0;
        E.Clamped = 0;
        E.LastGainMax = 0;
        E.Ready = true;
        return;
    }

    // ---- 1. predict: integrate the bias-corrected rate over this sample ---------------------
    // The remainder carry makes the running angle exactly the sum of the rates, so a sustained
    // rotation has no accumulated scale error of its own (only the sensor's).
    int32_t Inc[3];
    for (int i = 0; i < 3; i++)
    {
        const int32_t Rate = Gyro[i] - E.Bias[i] / 100; // crad/s -> rad/s
        const int64_t Num = (int64_t)Rate * (int64_t)PeriodMs + (int64_t)E.Rem[i];
        const int32_t Step = (int32_t)(Num / 1000);
        E.Rem[i] = (int32_t)(Num - (int64_t)Step * 1000);
        Inc[i] = Step;
    }

    // The rotation accumulates in Pending and is composed into the quaternion only once it is
    // worth committing (see AgAttCommit): at a slow rate the per-sample delta is too small for
    // 16.16 to express the composition's cosine, and the quaternion would leave the unit sphere
    // one angle-instead-of-sine step at a time.
    int64_t Pend2 = 0;
    for (int i = 0; i < 3; i++)
    {
        E.Pending[i] += Inc[i];
        Pend2 += (int64_t)E.Pending[i] * E.Pending[i];
    }
    if (Pend2 >= (int64_t)AgAttCommit * AgAttCommit)
    {
        AgAttQuatPredict(E.Quat, E.Pending, E.Half);
        E.Pending[0] = 0; E.Pending[1] = 0; E.Pending[2] = 0;
        E.Half[0] = 0; E.Half[1] = 0; E.Half[2] = 0; // the pending angle itself is exact
    }

    // ---- 2. predict the covariance: P <- F P F^T + Q ------------------------------------------
    // F = [[R, -Dt I], [0, I]] with R the exact rotation of this sample's increment. Two blocks:
    //     P_tt <- R P_tt R^T                      (a rotation: it cannot change |P|)
    //     P_tb <- R P_tb - Dt P_bb                (the bias error turns into an attitude error)
    //     P_bb unchanged, P_bt = P_tb^T
    // P_tt is rotated rather than linearised (P + A P + P A^T) on purpose. The linear form omits
    // the A P A^T term, which is of order (w dt)^2 PER SAMPLE: at 2000 dps with a 10 ms period that
    // is 12 % of P added every sample, and the covariance grew until it hit the clamp (measured:
    // 27711 clamps in a 20 s full-scale run, and a gain that then saturated too).
    int32_t Dq[4], Rot[3][3];
    AgAttExpQuat(Inc, Dq);
    AgAttQuatToMatrix(Dq, Rot); // Exp(Inc): body -> body', so R = Rot^T below
    {
        int32_t T1[3][3];
        for (int i = 0; i < 3; i++)
            for (int j = 0; j < 3; j++)
                T1[i][j] = AgAttMul(Rot[0][i], E.Cov[0][j]) + AgAttMul(Rot[1][i], E.Cov[1][j]) +
                           AgAttMul(Rot[2][i], E.Cov[2][j]);
        for (int i = 0; i < 3; i++)
            for (int j = 0; j < 3; j++)
                // T1 is Rot^T P, so the right factor is Rot (not Rot^T): R P R^T is a congruence and
                // keeps P symmetric. The first version multiplied by Rot[j][k] - i.e. R^T on BOTH
                // sides - which is not a congruence at all: after one 0.35 rad increment (2000 dps at
                // the 10 ms period) it left P_tt = [[1.54e7, +1.28e7, 0], [-1.28e7, 1.54e7, 0], ...],
                // and the housekeeping's averaging then quietly halved the real rotation.
                E.Cov[i][j] = AgAttClamp(AgAttMul(T1[i][0], Rot[0][j]) + AgAttMul(T1[i][1], Rot[1][j]) +
                                             AgAttMul(T1[i][2], Rot[2][j]),
                                         AgAttPMax, E.Clamped);
        // P_tb must be read from the OLD block, so it is computed into a temporary first: writing
        // E.Cov[i][3+j] in place would feed the already-rotated row 0 into row 1's sum.
        int32_t NextTB[3][3];
        for (int i = 0; i < 3; i++)
            for (int j = 0; j < 3; j++)
                NextTB[i][j] = AgAttMul(Rot[0][i], E.Cov[0][3 + j]) + AgAttMul(Rot[1][i], E.Cov[1][3 + j]) +
                               AgAttMul(Rot[2][i], E.Cov[2][3 + j]) - AgAttMul(Dt, E.Cov[3 + i][3 + j]);
        for (int i = 0; i < 3; i++)
        {
            for (int j = 0; j < 3; j++)
            {
                E.Cov[i][3 + j] = AgAttClamp(NextTB[i][j], AgAttPMax, E.Clamped);
                E.Cov[3 + j][i] = E.Cov[i][3 + j];
            }
        }
    }
    const bool BiasNoiseNow = (E.Ticks % AgAttQBiasPeriod) == 0;
    E.Ticks++;
    for (int i = 0; i < 3; i++)
    {
        E.Cov[i][i] = AgAttClamp(E.Cov[i][i] + AgAttQTheta, AgAttPMax, E.Clamped);
        if (BiasNoiseNow)
            E.Cov[3 + i][3 + i] = AgAttClamp(E.Cov[3 + i][3 + i] + AgAttQBias, AgAttPMax, E.Clamped);
    }

    // ---- 3. confine the covariance to the observable subspace ---------------------------------
    // The gravity direction the filter believes, in the body frame: the third row of R(q), with the
    // pending rotation applied on top (g_b' = g_b + g_b x pending). It is needed whether or not this
    // sample is a gravity reference, because it is the axis the accelerometer cannot see.
    int32_t G[3];
    G[0] = 2 * AgAttMul(E.Quat[1], E.Quat[3]) - 2 * AgAttMul(E.Quat[0], E.Quat[2]);
    G[1] = 2 * AgAttMul(E.Quat[2], E.Quat[3]) + 2 * AgAttMul(E.Quat[0], E.Quat[1]);
    G[2] = 65536 - 2 * AgAttMul(E.Quat[1], E.Quat[1]) - 2 * AgAttMul(E.Quat[2], E.Quat[2]);
    {
        const int32_t Gx = G[0], Gy = G[1], Gz = G[2];
        G[0] = Gx + AgAttMul(Gy, E.Pending[2]) - AgAttMul(Gz, E.Pending[1]);
        G[1] = Gy + AgAttMul(Gz, E.Pending[0]) - AgAttMul(Gx, E.Pending[2]);
        G[2] = Gz + AgAttMul(Gx, E.Pending[1]) - AgAttMul(Gy, E.Pending[0]);
    }
    AgAttConfineObservable(E, G);

    // ---- 4. update on the accelerometer's gravity direction -----------------------------------
    int32_t U[3];
    int32_t Mag = 0;
    const bool HaveGravity = AgAttUnit(Accel, U, Mag) &&
                             Mag > (65536 * 9) && Mag < (65536 * 15); // 0.92 g .. 1.53 g: a gravity reference
    if (!HaveGravity)
    {
        E.Gated++; // no tilt information in this sample; the gyro alone carries the attitude
    }
    else
    {
        // H = [g_b x]: row i is -g_b[i] x (.), i.e. a rotation of the cross-product matrix.
        int32_t Hy[3][3] = {{0, -G[2], G[1]}, {G[2], 0, -G[0]}, {-G[1], G[0], 0}};

        int32_t DTheta[3] = {0, 0, 0};
        int32_t DBias[3] = {0, 0, 0};
        int32_t GainMax = 0;

        for (int Row = 0; Row < 3; Row++)
        {
            // The innovation, rad -> crad (scaling site 1), clamped to 45 degrees: a larger one is a
            // broken reference, not a correction to apply in one sample.
            int32_t Innov = AgAttClamp((U[Row] - G[Row]) * 100, AgAttInnovMax, E.Clamped);

            // PHt = P h^T (h is one row of the 3x6 H) and S = h P h^T + R, a scalar.
            int32_t PHt[6];
            for (int r = 0; r < 6; r++)
            {
                PHt[r] = AgAttMul(E.Cov[r][0], Hy[Row][0]) + AgAttMul(E.Cov[r][1], Hy[Row][1]) +
                         AgAttMul(E.Cov[r][2], Hy[Row][2]);
            }
            int32_t S = AgAttMul(Hy[Row][0], PHt[0]) + AgAttMul(Hy[Row][1], PHt[1]) +
                        AgAttMul(Hy[Row][2], PHt[2]) + AgAttRAccel;
            if (S < AgAttRAccel)
                S = AgAttRAccel; // the floor makes the division safe and the update never over-corrects

            // K = PHt / S: six divisions by one scalar. No matrix inverse is ever formed.
            int32_t K[6];
            for (int r = 0; r < 6; r++)
            {
                K[r] = AgAttClamp(AgAttDiv(PHt[r], S), AgAttGainMax, E.Clamped);
                if (AgAttAbs(K[r]) > GainMax)
                    GainMax = AgAttAbs(K[r]);
            }

            for (int r = 0; r < 3; r++)
            {
                DTheta[r] += AgAttMul(K[r], Innov);
                DBias[r] += AgAttMul(K[3 + r], Innov);
            }

            // P -= K (h P)
            int32_t HP[6];
            for (int c = 0; c < 6; c++)
            {
                HP[c] = AgAttMul(Hy[Row][0], E.Cov[0][c]) + AgAttMul(Hy[Row][1], E.Cov[1][c]) +
                        AgAttMul(Hy[Row][2], E.Cov[2][c]);
            }
            for (int r = 0; r < 6; r++)
                for (int c = 0; c < 6; c++)
                    E.Cov[r][c] = AgAttClamp(E.Cov[r][c] - AgAttMul(K[r], HP[c]), AgAttPMax, E.Clamped);
        }
        E.LastGainMax = GainMax;

        // The bias component along the gravity direction is unobservable by construction: it turns
        // the body about the gravity axis, which is exactly the rotation the accelerometer cannot
        // see. The update is therefore projected off that axis - the observability-constrained EKF
        // treatment of an unobservable direction. Without the projections the filter slowly walks
        // both the bias (measured: a z bias of -0.9 crad/s against a true +0.87 on a level rig) and
        // the attitude (4.8 degrees of yaw on a rig whose bias was on x and y only, where nothing
        // should move the yaw at all) along g_b on the strength of its own unobservable covariance.
        const int32_t AlongT = AgAttMul(DTheta[0], G[0]) + AgAttMul(DTheta[1], G[1]) + AgAttMul(DTheta[2], G[2]);
        const int32_t AlongG = AgAttMul(DBias[0], G[0]) + AgAttMul(DBias[1], G[1]) + AgAttMul(DBias[2], G[2]);
        for (int i = 0; i < 3; i++)
        {
            DTheta[i] -= AgAttMul(AlongT, G[i]);
            DBias[i] -= AgAttMul(AlongG, G[i]);
        }

        // Apply the correction: rotate the nominal quaternion by dtheta/2 about the estimated axis
        // (crad -> rad, scaling site 2) and shift the bias (crad/s, scale 3 on the next predict).
        int32_t Correct[3] = {DTheta[0] / 100, DTheta[1] / 100, DTheta[2] / 100};
        int32_t Delta[4] = {65536, Correct[0] / 2, Correct[1] / 2, Correct[2] / 2};
        int32_t Out[4];
        AgAttQuatMul(E.Quat, Delta, Out);
        AgAttQuatNormalize(Out);
        for (int i = 0; i < 4; i++)
            E.Quat[i] = Out[i];

        for (int i = 0; i < 3; i++)
            E.Bias[i] = AgAttClamp(E.Bias[i] + DBias[i], AgAttBiasMax, E.Clamped);
    }

    // ---- 5. housekeeping: keep P exactly symmetric and its diagonal non-negative ----------------
    // The update is written symmetrically, but each sample's truncation can leave the two halves a
    // few LSB apart; averaging them keeps the covariance a covariance.
    for (int i = 0; i < 6; i++)
    {
        for (int j = i + 1; j < 6; j++)
        {
            const int32_t Avg = (E.Cov[i][j] + E.Cov[j][i]) / 2;
            E.Cov[i][j] = Avg;
            E.Cov[j][i] = Avg;
        }
        if (E.Cov[i][i] < 0)
            E.Cov[i][i] = 0;
    }
}

#endif // SCALAR_ONLY
