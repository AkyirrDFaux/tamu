/// Euler angles for the Attitude field of the Acc & Gyr block (`Blocks/AccGyr.h` field 7).
///
/// The firmware reports the attitude as ONE unit quaternion (w, x, y, z; Hamilton product;
/// a body-frame vector rotated into the world frame; world Z up). A quaternion is the right
/// wire format and the wrong thing to read, so the derivation lives here: pure arithmetic with
/// no widget, no device and no state, so it can be tested on its own and every surface that
/// wants angles reads the same numbers.
///
/// Convention: **ZYX intrinsic** (aerospace). R = Rz(yaw) * Ry(pitch) * Rx(roll): yaw about the
/// world Z axis, then pitch about the once-rotated Y, then roll about the twice-rotated X. This
/// is the convention the firmware's quaternion is decomposed under; a different order would put
/// the same rotation on different angles.
///
/// **Yaw is relative and must be labelled so.** An accelerometer and a gyroscope cannot observe
/// absolute heading - there is no magnetometer, and the filter's measurement model annihilates
/// the yaw direction - so the yaw here is a heading relative to where the estimator started,
/// never a compass bearing.
library;

import 'dart:math' as math;

import 'types.dart';

/// The |pitch| past which the yaw/roll split is degenerate (gimbal lock sits at 90 degrees).
///
/// At that pitch the rotation no longer determines roll and yaw separately: an infinity of
/// (roll, yaw) pairs gives the same attitude, and the closed-form formulas below return one
/// arbitrary pair of them. Pitch stays exact and readable; the other two do not, so
/// [EulerAngles.gimbalLocked] says so instead of letting a wild yaw flicker on the screen.
const double kGimbalLockPitchDeg = 89;

/// One attitude sample in degrees, with the convention of this library.
class EulerAngles {
  const EulerAngles({
    required this.roll,
    required this.pitch,
    required this.yaw,
  });

  /// Rotation about X, in degrees, in (-180, 180].
  final double roll;

  /// Rotation about Y, in degrees, in [-90, 90]. Exact even at the limits.
  final double pitch;

  /// Rotation about Z, in degrees, in (-180, 180] - **relative** to the estimator's start.
  final double yaw;

  /// True when |pitch| is past [kGimbalLockPitchDeg], i.e. [roll] and [yaw] are an arbitrary
  /// split of one combined rotation and must not be presented as two measurements.
  ///
  /// Derived from [pitch] rather than stored, so the flag cannot disagree with the angle.
  bool get gimbalLocked => pitch.abs() > kGimbalLockPitchDeg;
}

/// The attitude a quaternion (w, x, y, z) describes, or null when it describes none.
///
/// A quaternion of (0, 0, 0, 0) is NOT the identity attitude - it has no direction at all, and a
/// device that has not produced a sample yet can answer exactly that. It returns null so callers
/// render "no sample" (a dash) instead of 0/0/0, which would read as a level device.
///
/// The quaternion is normalised first. Each component travels as a 16.16 Number, so a unit
/// quaternion arrives with |q| off by a few parts in 10^5 (2.6e-5 measured on the rig), and the
/// formulas below assume |q| = 1.
EulerAngles? eulerFromQuaternion(double w, double x, double y, double z) {
  final norm = math.sqrt(w * w + x * x + y * y + z * z);
  if (!norm.isFinite || norm < 1e-6) return null;
  final nw = w / norm;
  final nx = x / norm;
  final ny = y / norm;
  final nz = z / norm;

  // asin only accepts [-1, 1]. At |pitch| = 90 the argument is exactly 1.0, and floating point
  // can step one ulp past it, so the clamp is what keeps a device standing on its end readable
  // instead of NaN.
  final sinPitch = math.max(-1.0, math.min(1.0, 2 * (nw * ny - nz * nx)));

  return EulerAngles(
    roll: _degrees(
      math.atan2(2 * (nw * nx + ny * nz), 1 - 2 * (nx * nx + ny * ny)),
    ),
    pitch: _degrees(math.asin(sinPitch)),
    yaw: _degrees(
      math.atan2(2 * (nw * nz + nx * ny), 1 - 2 * (ny * ny + nz * nz)),
    ),
  );
}

/// The attitude carried by the wire bytes of the Acc & Gyr block's field 7, or null when there
/// is no usable sample.
///
/// Field 7 is a `Vector<4>` of 16.16 Numbers (`Blocks/AccGyr.h`: offset 24, w x y z in that
/// order, read-only), so the bytes are read as four Numbers. Fewer than 16 bytes is not a
/// quaternion and is not a sample either.
EulerAngles? eulerFromOrientationBytes(List<int> bytes) {
  if (bytes.length < 16) return null;
  return eulerFromQuaternion(
    numberFromBytes(bytes, 0),
    numberFromBytes(bytes, 4),
    numberFromBytes(bytes, 8),
    numberFromBytes(bytes, 12),
  );
}

double _degrees(double radians) => radians * 180.0 / math.pi;
