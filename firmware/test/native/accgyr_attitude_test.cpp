// Host-side test for the Acc & Gyr attitude estimator (src/Blocks/AccGyrAttitude.h) - the
// error-state Kalman filter behind block field 7 "Orientation".
//
// The estimator is fixed point (Q16.16, hexarad-free integers) and header-only, so it runs here
// unchanged. Everything this file asserts is a NUMBER the card asks for, measured against a
// double-precision truth model that is generated independently of the filter:
//
//   - rest with a 0.5 deg/s gyro bias for ten simulated minutes: tilt error and converged bias;
//   - a 45 degree step about each axis at 100 deg/s: settling time and overshoot;
//   - a sustained 100 deg/s rotation about a horizontal axis for 60 s: tilt error;
//   - agreement with the accelerometer's own tilt at rest;
//   - the full-scale case (16 g, 2000 dps): every state, covariance and gain inside its bound;
//   - the yaw drift over the ten-minute rest, in deg/min (yaw is unobservable - the number is the
//     honest size of what the estimate cannot know, not a defect to be tuned away).
//
// The sample period is the block's ODR period (field 0 -> the same table the main loop paces its
// IMU reads with): 10 ms is Odr104. The truth is integrated over the same 10 ms, so the two sides
// agree about time and the numbers below are the filter's, not a dt mismatch.

#include <cstdint>
#include <cstdio>
#include <cmath>
#include <cstdlib>

// TAMU_INT32_IS_INT comes from run.sh's flags: on the host int32_t is int, so Number's extra
// `int` constructor (Core/Types/Number.h) must be compiled out.
#include "Blocks/AccGyrAttitude.h"

#include "check.h"

static const double PI = 3.14159265358979323846;
static const double D2R = PI / 180.0;
static const double R2D = 180.0 / PI;
static const double GRAV = 9.80665;
static const uint16_t PeriodMs = 10;          // Odr104: the main loop's IMU cadence
static const double Dt = PeriodMs / 1000.0;   // the sample interval the truth is integrated over

// ---------------------------------------------------------------------------------------------
// Independent double-precision quaternion model (truth + read-out comparison).
// ---------------------------------------------------------------------------------------------
struct Qd
{
    double w, x, y, z;
};

static Qd QMul(Qd A, Qd B)
{
    return {A.w * B.w - A.x * B.x - A.y * B.y - A.z * B.z,
            A.w * B.x + A.x * B.w + A.y * B.z - A.z * B.y,
            A.w * B.y - A.x * B.z + A.y * B.w + A.z * B.x,
            A.w * B.z + A.x * B.y - A.y * B.x + A.z * B.w};
}

static Qd QNorm(Qd A)
{
    const double N = std::sqrt(A.w * A.w + A.x * A.x + A.y * A.y + A.z * A.z);
    return {A.w / N, A.x / N, A.y / N, A.z / N};
}

// Rotation vector -> quaternion (the exact exponential map, in double).
static Qd QExp(double Wx, double Wy, double Wz, double DtSeconds)
{
    const double Theta = std::sqrt(Wx * Wx + Wy * Wy + Wz * Wz) * DtSeconds;
    if (Theta < 1e-12)
        return {1, Wx * DtSeconds / 2, Wy * DtSeconds / 2, Wz * DtSeconds / 2};
    const double S = std::sin(Theta / 2) / Theta * DtSeconds;
    return {std::cos(Theta / 2), Wx * S, Wy * S, Wz * S};
}

static Qd QFromAxis(int Axis, double AngleDeg)
{
    const double H = AngleDeg * D2R / 2;
    Qd R = {std::cos(H), 0, 0, 0};
    if (Axis == 0) R.x = std::sin(H);
    if (Axis == 1) R.y = std::sin(H);
    if (Axis == 2) R.z = std::sin(H);
    return R;
}

// World +Z (up) expressed in the body frame: the third row of R(q). This is what a resting
// accelerometer measures, and what the estimator's measurement model predicts.
static void BodyUp(Qd Q, double Out[3])
{
    Out[0] = 2 * (Q.x * Q.z - Q.w * Q.y);
    Out[1] = 2 * (Q.y * Q.z + Q.w * Q.x);
    Out[2] = 1 - 2 * (Q.x * Q.x + Q.y * Q.y);
}

static double AngleBetween(Qd A, Qd B)
{
    double D = std::fabs(A.w * B.w + A.x * B.x + A.y * B.y + A.z * B.z);
    if (D > 1) D = 1;
    return 2 * std::acos(D) * R2D;
}

// Tilt difference: the angle between the two gravity directions. This is the part of the attitude
// the accelerometer can actually observe, and therefore the part every tilt bound is measured on.
static double TiltBetween(Qd A, Qd B)
{
    double UA[3], UB[3];
    BodyUp(A, UA);
    BodyUp(B, UB);
    double D = UA[0] * UB[0] + UA[1] * UB[1] + UA[2] * UB[2];
    if (D > 1) D = 1;
    if (D < -1) D = -1;
    return std::acos(D) * R2D;
}

// Heading about the world vertical (Euler Z-Y-X yaw). Only meaningful while the device is level,
// which every case that reads it here is.
static double YawDeg(Qd Q)
{
    return std::atan2(2 * (Q.w * Q.z + Q.x * Q.y), 1 - 2 * (Q.y * Q.y + Q.z * Q.z)) * R2D;
}

static double Wrap180(double A)
{
    while (A > 180) A -= 360;
    while (A <= -180) A += 360;
    return A;
}

static Qd FromFixed(const int32_t Q[4])
{
    return QNorm({Q[0] / 65536.0, Q[1] / 65536.0, Q[2] / 65536.0, Q[3] / 65536.0});
}

static int32_t Raw(double Value) { return (int32_t)std::lround(Value * 65536.0); }

// Deterministic sensor noise (Box-Muller over a fixed LCG), so every run of this test sees the same
// samples and a failure is reproducible.
struct Sim
{
    uint32_t State = 0x52415454u; // "RATT"
    double Noise(double Sigma)
    {
        State = State * 1664525u + 1013904223u;
        double U1 = ((State >> 8) & 0xFFFF) / 65536.0;
        State = State * 1664525u + 1013904223u;
        double U2 = ((State >> 8) & 0xFFFF) / 65536.0;
        if (U1 < 1e-9)
            U1 = 1e-9;
        return Sigma * std::sqrt(-2 * std::log(U1)) * std::cos(2 * PI * U2);
    }
};

// ---------------------------------------------------------------------------------------------
// A driven run. BodyRate(t) is the TRUE body rate (rad/s); the sensor reports it plus Bias plus
// noise. AccelMag(t) scales a gravity-reaction direction that is always the true one.
// ---------------------------------------------------------------------------------------------
struct RunResult
{
    double MaxTiltDeg = 0;
    double MaxAttDeg = 0;
    double EndTiltDeg = 0;
    double EndYawDeg = 0;    // unwrapped yaw travelled during the run
    double YawAfter60Deg = 0;
    int32_t GainMax = 0;
    uint16_t Clamped = 0;
    uint16_t Gated = 0;
    int32_t CovMax = 0;
    int32_t BiasMax = 0;
    long Asym = 0;         // samples whose covariance came out non-symmetric
    long NegativeDiag = 0; // samples with a negative covariance diagonal
    double QuatNormErr = 0;
    int32_t BiasEnd[3] = {0, 0, 0};
};

struct Options
{
    double Seconds = 1.0;
    double Bias[3] = {0, 0, 0};      // gyro bias, rad/s
    double AccelMag = GRAV;          // length of the accelerometer vector, m/s^2
    double GyroNoise = 0.002;        // rad/s, per sample
    double AccelNoise = 0.05;        // m/s^2, per sample
    double MeasureFrom = 0.0;        // start measuring at this time (s)
    bool TrackYaw = false;           // maintain the unwrapped heading
};

// BodyRate/AccelDir are function objects: Rate(double t, double Out[3]).
template <typename RateFn>
static RunResult Drive(AccGyrAttitude &E, Qd &Truth, RateFn BodyRate, const Options &O, Sim &S)
{
    RunResult R;
    const int N = (int)std::lround(O.Seconds / Dt);
    const int MeasureFrom = (int)std::lround(O.MeasureFrom / Dt);
    double PrevYaw = YawDeg(Truth);
    double YawTravelled = 0;
    double YawAt60 = 0;

    AccGyrAttitudeReset(E);

    for (int K = 0; K < N; K++)
    {
        const double T = K * Dt;
        double BodyR[3];
        BodyRate(T, BodyR);

        double Up[3];
        BodyUp(Truth, Up);
        int32_t Gyro[3], Accel[3];
        for (int i = 0; i < 3; i++)
        {
            Gyro[i] = Raw(BodyR[i] + O.Bias[i] + S.Noise(O.GyroNoise));
            Accel[i] = Raw(Up[i] * O.AccelMag + S.Noise(O.AccelNoise));
        }

        AccGyrAttitudeStep(E, Gyro, Accel, PeriodMs);

        Truth = QNorm(QMul(Truth, QExp(BodyR[0], BodyR[1], BodyR[2], Dt)));

        int32_t Reported[4];
        AgAttQuaternion(E, Reported);
        const Qd Est = FromFixed(Reported);

        if (K >= MeasureFrom)
        {
            const double Tilt = TiltBetween(Est, Truth);
            if (Tilt > R.MaxTiltDeg)
                R.MaxTiltDeg = Tilt;
            const double Att = AngleBetween(Est, Truth);
            if (Att > R.MaxAttDeg)
                R.MaxAttDeg = Att;
            R.EndTiltDeg = Tilt;
        }
        if (O.TrackYaw)
        {
            const double Yaw = YawDeg(Est);
            YawTravelled += Wrap180(Yaw - PrevYaw);
            PrevYaw = Yaw;
            if (K + 1 == (int)std::lround(6.0 / Dt))
                YawAt60 = YawTravelled;
        }

        for (int i = 0; i < 6; i++)
            for (int j = 0; j < 6; j++)
                if (std::abs(E.Cov[i][j]) > R.CovMax)
                    R.CovMax = std::abs(E.Cov[i][j]);
        // The covariance has to stay a covariance: symmetric (it is averaged at the end of every
        // step) and with a non-negative diagonal. An aliasing or sign error in the propagation
        // shows up here long before it shows up in a degree.
        for (int i = 0; i < 6; i++)
        {
            if (E.Cov[i][i] < 0)
                R.NegativeDiag++;
            for (int j = i + 1; j < 6; j++)
                if (E.Cov[i][j] < E.Cov[j][i] - 2 || E.Cov[i][j] > E.Cov[j][i] + 2)
                    R.Asym++;
        }
        for (int i = 0; i < 3; i++)
            if (std::abs(E.Bias[i]) > R.BiasMax)
                R.BiasMax = std::abs(E.Bias[i]);

        const double Norm = std::sqrt((double)Reported[0] * Reported[0] + (double)Reported[1] * Reported[1] +
                                      (double)Reported[2] * Reported[2] + (double)Reported[3] * Reported[3]);
        const double NormErr = std::fabs(Norm / 65536.0 - 1.0);
        if (NormErr > R.QuatNormErr)
            R.QuatNormErr = NormErr;
    }

    R.GainMax = E.LastGainMax;
    R.Clamped = E.Clamped;
    R.Gated = E.Gated;
    R.EndYawDeg = YawTravelled;
    R.YawAfter60Deg = YawAt60;
    for (int i = 0; i < 3; i++)
        R.BiasEnd[i] = E.Bias[i];
    return R;
}

static void NoRate(double, double Out[3]) { Out[0] = Out[1] = Out[2] = 0; }

static double BiasDegPerSec(double CradPerSec) { return CradPerSec * 0.01 * R2D; }

// ---------------------------------------------------------------------------------------------
// 1. Rest with a known 0.5 deg/s gyro bias, ten simulated minutes.
//    The observable part (tilt) has to stay inside a degree; the yaw cannot, and the yaw rate the
//    estimate reports is the bias itself - 30 deg/min.
// ---------------------------------------------------------------------------------------------
static void TestRestWithBias()
{
    Options O;
    O.Seconds = 600.0;
    O.Bias[0] = O.Bias[1] = O.Bias[2] = 0.5 * D2R;
    O.TrackYaw = true;

    AccGyrAttitude E;
    Qd Truth = {1, 0, 0, 0};
    Sim S;
    const RunResult R = Drive(E, Truth, NoRate, O, S);

    const double TrueBiasCrad = 0.5 * D2R * 100; // 0.5 deg/s in crad/s
    const double BiasX = BiasDegPerSec(R.BiasEnd[0] / 65536.0);
    const double BiasY = BiasDegPerSec(R.BiasEnd[1] / 65536.0);
    const double BiasZ = BiasDegPerSec(R.BiasEnd[2] / 65536.0);
    const double DriftPerMin = (R.EndYawDeg - R.YawAfter60Deg) / (600.0 - 6.0) * 60.0;

    std::printf("1) rest 600 s, 0.5 deg/s bias on all three axes:\n");
    std::printf("   max tilt error        %.3f deg   (bound 1.0)\n", R.MaxTiltDeg);
    std::printf("   converged bias        %.3f %.3f %.3f deg/s   (true %.3f on x,y; z unobservable)\n",
                BiasX, BiasY, BiasZ, TrueBiasCrad * 0.01 * R2D);
    std::printf("   yaw drift             %.2f deg/min   (the vertical bias itself; yaw is unobservable)\n",
                DriftPerMin);
    std::printf("   covariance max %d, gain max %d, clamps %u, gated %u\n", R.CovMax, R.GainMax,
                R.Clamped, R.Gated);

    CHECK(R.MaxTiltDeg <= 1.0);
    CHECK(std::fabs(BiasX - 0.5) <= 0.1); // the two axes the accelerometer can observe
    CHECK(std::fabs(BiasY - 0.5) <= 0.1);
    CHECK(std::fabs(BiasZ) <= 0.1);       // and the one it cannot: the update is projected off it
    CHECK(std::fabs(DriftPerMin - 30.0) <= 3.0);
    CHECK(R.QuatNormErr < 1e-3);
    CHECK(R.Asym == 0);
    CHECK(R.NegativeDiag == 0);
}

// ---------------------------------------------------------------------------------------------
// 2. Rest with the bias on the two OBSERVABLE axes only, which leaves yaw alone and lets the whole
//    attitude quaternion be compared with the truth for the full ten minutes.
// ---------------------------------------------------------------------------------------------
static void TestRestObservableBias()
{
    Options O;
    O.Seconds = 600.0;
    O.Bias[0] = O.Bias[1] = 0.5 * D2R;

    AccGyrAttitude E;
    Qd Truth = {1, 0, 0, 0};
    Sim S;
    const RunResult R = Drive(E, Truth, NoRate, O, S);

    std::printf("2) rest 600 s, 0.5 deg/s bias on x and y only:\n");
    std::printf("   max tilt error        %.3f deg\n", R.MaxTiltDeg);
    std::printf("   max ATTITUDE error    %.3f deg   (whole quaternion, yaw included; bound 1.0)\n", R.MaxAttDeg);
    std::printf("   converged bias        %.3f %.3f deg/s\n", BiasDegPerSec(R.BiasEnd[0] / 65536.0),
                BiasDegPerSec(R.BiasEnd[1] / 65536.0));

    CHECK(R.MaxTiltDeg <= 1.0);
    CHECK(R.MaxAttDeg <= 1.0);
    CHECK(std::fabs(BiasDegPerSec(R.BiasEnd[0] / 65536.0) - 0.5) <= 0.1);
    CHECK(std::fabs(BiasDegPerSec(R.BiasEnd[1] / 65536.0) - 0.5) <= 0.1);
    CHECK(R.Asym == 0);
    CHECK(R.NegativeDiag == 0);
}

// ---------------------------------------------------------------------------------------------
// 3. A 45 degree step about each axis at 100 deg/s: settle to 2 degrees within a second of the step
//    ending, and no more than 5 degrees of overshoot.
// ---------------------------------------------------------------------------------------------
static void TestStepAboutEachAxis()
{
    const char *Names[3] = {"x", "y", "z"};
    const double TurnSeconds = 45.0 / 100.0;

    for (int Axis = 0; Axis < 3; Axis++)
    {
        Qd Truth = {1, 0, 0, 0};
        AccGyrAttitude E;
        Sim S;
        Options O;
        O.Seconds = TurnSeconds + 3.0;
        O.MeasureFrom = TurnSeconds + 1.0; // the settle deadline: 1 s after the step ends
        O.AccelNoise = 0.02;

        const int A = Axis;
        auto Rate = [A, TurnSeconds](double T, double Out[3])
        {
            Out[0] = Out[1] = Out[2] = 0;
            if (T < TurnSeconds)
                Out[A] = 100.0 * D2R;
        };
        const RunResult R = Drive(E, Truth, Rate, O, S);

        // Overshoot: the worst error once the step has ended, over the whole hold.
        Options Hold;
        Hold.Seconds = TurnSeconds + 3.0;
        Hold.MeasureFrom = TurnSeconds;
        Hold.AccelNoise = 0.02;
        AccGyrAttitude E2;
        Qd Truth2 = {1, 0, 0, 0};
        Sim S2;
        const RunResult R2 = Drive(E2, Truth2, Rate, Hold, S2);

        std::printf("3) 45 deg step about %s at 100 deg/s: error 1 s after the step %.3f deg "
                    "(bound 2.0), worst after the step %.3f deg (bound 5.0)\n",
                    Names[Axis], R.EndTiltDeg, R2.MaxAttDeg);

        CHECK(R.EndTiltDeg <= 2.0);
        CHECK(R.MaxAttDeg <= 2.0);
        CHECK(R2.MaxAttDeg <= 5.0);
    }
}

// ---------------------------------------------------------------------------------------------
// 4. A sustained 100 deg/s rotation about a horizontal body axis for 60 s.
// ---------------------------------------------------------------------------------------------
static void TestSustainedRotation()
{
    const char *Names[2] = {"x", "y"};
    for (int Axis = 0; Axis < 2; Axis++)
    {
        Qd Truth = {1, 0, 0, 0};
        AccGyrAttitude E;
        Sim S;
        Options O;
        O.Seconds = 60.0;
        O.AccelNoise = 0.02;

        const int A = Axis;
        auto Rate = [A](double, double Out[3])
        {
            Out[0] = Out[1] = Out[2] = 0;
            Out[A] = 100.0 * D2R;
        };
        const RunResult R = Drive(E, Truth, Rate, O, S);

        std::printf("4) sustained 100 deg/s about the %s axis, 60 s: max tilt error %.3f deg (bound 2.0)\n",
                    Names[Axis], R.MaxTiltDeg);
        CHECK(R.MaxTiltDeg <= 2.0);
        CHECK(R.QuatNormErr < 1e-3);
    }
}

// ---------------------------------------------------------------------------------------------
// 5. Agreement with the accelerometer's own tilt at rest on a tilted rig (20 deg roll, 10 deg
//    pitch): the estimate's idea of "up" against the measured one, after it has settled.
// ---------------------------------------------------------------------------------------------
static void TestAccelAgreement()
{
    // A rig tilted 20 degrees about x and 10 about y; yaw is irrelevant to a tilt.
    Qd Truth = QNorm(QMul(QFromAxis(0, 20.0), QFromAxis(1, 10.0)));
    const Qd Start = Truth;

    AccGyrAttitude E;
    Sim S;
    Options O;
    O.Seconds = 30.0;
    O.MeasureFrom = 29.0;
    O.TrackYaw = true;
    const RunResult R = Drive(E, Truth, NoRate, O, S);

    int32_t Reported[4];
    AgAttQuaternion(E, Reported);
    double EstUp[3], MeasUp[3];
    BodyUp(FromFixed(Reported), EstUp);
    BodyUp(Start, MeasUp);
    const double Cos = EstUp[0] * MeasUp[0] + EstUp[1] * MeasUp[1] + EstUp[2] * MeasUp[2];
    const double Diff = std::acos(Cos > 1 ? 1 : Cos) * R2D;

    std::printf("5) accel agreement at rest on a tilted rig: %.4f deg (bound 0.5), tilt error %.4f deg\n",
                Diff, R.EndTiltDeg);
    CHECK(Diff <= 0.5);
    CHECK(R.EndTiltDeg <= 0.5);
}

// ---------------------------------------------------------------------------------------------
// 6. The full-scale case: a 16 g accelerometer reading and a 2000 dps gyroscope, both at once.
//    Nothing may saturate or wrap - so every state, every covariance entry and the gain are
//    checked against their documented bounds, and the clamp counter has to stay at zero.
// ---------------------------------------------------------------------------------------------
static void TestFullScale()
{
    // (a) The gyro at full scale and the accelerometer reading 16 g: the update is gated out
    //     (16 g is not a gravity reference), so this run exercises the predict path, the rate
    //     integration and the clamps.
    {
        Qd Truth = {1, 0, 0, 0};
        AccGyrAttitude E;
        Sim S;
        Options O;
        O.Seconds = 20.0;
        O.AccelMag = 16 * GRAV;
        O.AccelNoise = 3.0;
        auto Rate = [](double, double Out[3])
        {
            Out[0] = 2000.0 * D2R;
            Out[1] = 2000.0 * D2R;
            Out[2] = 2000.0 * D2R;
        };
        const RunResult R = Drive(E, Truth, Rate, O, S);

        std::printf("6a) 16 g accel + 2000 dps gyro: |cov| max %d (bound %d), |bias| max %d (bound %d), "
                    "gain max %d (bound %d), clamps %u, gated %u, |q| err %.2e\n",
                    R.CovMax, AgAttPMax, R.BiasMax, AgAttBiasMax, R.GainMax, AgAttGainMax, R.Clamped,
                    R.Gated, R.QuatNormErr);
        CHECK(R.Clamped == 0);
        CHECK(R.CovMax <= AgAttPMax);
        CHECK(R.Asym == 0);
        CHECK(R.NegativeDiag == 0);
        CHECK(R.BiasMax <= AgAttBiasMax);
        CHECK(R.GainMax <= AgAttGainMax);
        CHECK(R.QuatNormErr < 1e-3);
        CHECK(R.Gated > 0); // the 16 g samples really were refused as gravity references
    }

    // (b) The gyro still at full scale, but the rotation is about the vertical, so the 1 g gravity
    //     direction stays valid and the update runs every sample at full gain: the gain, the
    //     covariance and the innovation have to survive a full-scale rate with a live measurement.
    {
        Qd Truth = {1, 0, 0, 0};
        AccGyrAttitude E;
        Sim S;
        Options O;
        O.Seconds = 20.0;
        auto Rate = [](double, double Out[3])
        {
            Out[0] = 0;
            Out[1] = 0;
            Out[2] = 2000.0 * D2R;
        };
        const RunResult R = Drive(E, Truth, Rate, O, S);

        std::printf("6b) 1 g accel + 2000 dps gyro: gain max %d (bound %d), |cov| max %d (bound %d), "
                    "clamps %u, gated %u\n",
                    R.GainMax, AgAttGainMax, R.CovMax, AgAttPMax, R.Clamped, R.Gated);
        CHECK(R.Clamped == 0);
        CHECK(R.GainMax <= AgAttGainMax);
        CHECK(R.CovMax <= AgAttPMax);
        CHECK(R.QuatNormErr < 1e-3);
        CHECK(R.Gated == 0); // a 1 g reading IS a gravity reference: the update ran every sample
        CHECK(R.Asym == 0);
        CHECK(R.NegativeDiag == 0);
    }
}

int main()
{
    std::printf("== Acc & Gyr attitude estimator (field 7, Q16.16 error-state Kalman filter) ==\n");
    std::printf("   sample period %u ms, from the block's ODR period table\n\n", PeriodMs);

    TestRestWithBias();
    std::printf("\n");
    TestRestObservableBias();
    std::printf("\n");
    TestStepAboutEachAxis();
    std::printf("\n");
    TestSustainedRotation();
    std::printf("\n");
    TestAccelAgreement();
    std::printf("\n");
    TestFullScale();

    std::printf("\n== %d checks, %d failures ==\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
