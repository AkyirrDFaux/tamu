import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/orientation.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/ui/formatters.dart';

/// The quaternion (w, x, y, z) of the ZYX intrinsic rotation R = Rz(yaw) * Ry(pitch) * Rx(roll),
/// built from the angles by construction - so a conversion that returns them back is checked
/// against known inputs and not against another copy of its own arithmetic.
({double w, double x, double y, double z}) zyx(
  double rollDeg,
  double pitchDeg,
  double yawDeg,
) {
  final hr = rollDeg * math.pi / 360;
  final hp = pitchDeg * math.pi / 360;
  final hy = yawDeg * math.pi / 360;
  final cr = math.cos(hr), sr = math.sin(hr);
  final cp = math.cos(hp), sp = math.sin(hp);
  final cy = math.cos(hy), sy = math.sin(hy);
  return (
    w: cr * cp * cy + sr * sp * sy,
    x: sr * cp * cy - cr * sp * sy,
    y: cr * sp * cy + sr * cp * sy,
    z: cr * cp * sy - sr * sp * cy,
  );
}

/// The attitude the conversion reads back from a ZYX rotation.
EulerAngles? anglesOf(double rollDeg, double pitchDeg, double yawDeg) {
  final q = zyx(rollDeg, pitchDeg, yawDeg);
  return eulerFromQuaternion(q.w, q.x, q.y, q.z);
}

/// [values] as the little-endian 16.16 Numbers the wire carries.
List<int> numbers(List<double> values) => [
  for (final v in values) ...numberToBytes(v),
];

void main() {
  void expectAngles(
    EulerAngles? angles,
    double roll,
    double pitch,
    double yaw,
  ) {
    expect(angles, isNotNull, reason: 'the quaternion names an attitude');
    final a = angles!;
    expect(a.roll, closeTo(roll, 0.05));
    expect(a.pitch, closeTo(pitch, 0.05));
    expect(a.yaw, closeTo(yaw, 0.05));
  }

  test('identity quaternion reads 0 / 0 / 0', () {
    expectAngles(eulerFromQuaternion(1, 0, 0, 0), 0, 0, 0);
  });

  test('90 deg roll about x reads roll 90, pitch 0, yaw 0', () {
    expectAngles(anglesOf(90, 0, 0), 90, 0, 0);
  });

  test('45 deg yaw about z reads yaw 45, others 0', () {
    expectAngles(anglesOf(0, 0, 45), 0, 0, 45);
  });

  test('a combined rotation returns its ZYX angles', () {
    expectAngles(anglesOf(30, -20, 110), 30, -20, 110);
  });

  test('a quaternion a hair off unit length normalises to the same angles', () {
    // The device stores each component as a 16.16 Number, so a unit quaternion arrives with
    // |q| off in the fifth decimal (2.6e-5 measured on the rig).
    final q = zyx(30, -20, 110);
    const k = 1.000026;
    expectAngles(
      eulerFromQuaternion(q.w * k, q.x * k, q.y * k, q.z * k),
      30,
      -20,
      110,
    );
  });

  test('field 7 bytes decode as w, x, y, z Numbers', () {
    final q = zyx(30, -20, 110);
    expectAngles(
      eulerFromOrientationBytes(numbers([q.w, q.x, q.y, q.z])),
      30,
      -20,
      110,
    );
  });

  test('pitch at 89.9 and -89.9 is finite, exact and degenerate', () {
    for (final pitch in [89.9, -89.9]) {
      final angles = anglesOf(0, pitch, 0)!;
      expect(angles.pitch.isFinite, isTrue);
      expect(angles.roll.isFinite, isTrue);
      expect(angles.yaw.isFinite, isTrue);
      expect(angles.pitch, closeTo(pitch, 0.05));
      expect(angles.gimbalLocked, isTrue, reason: '|pitch| > 89');
      expect(
        formatEulerAngles(angles),
        'Pitch ${pitch.toStringAsFixed(1)} deg - '
        'roll/yaw not separable at gimbal lock',
      );
    }
  });

  test('pitch at exactly 90 has no NaN and is flagged degenerate', () {
    final angles = anglesOf(0, 90, 0)!;
    expect(angles.pitch, closeTo(90, 0.001));
    expect(angles.pitch.isNaN, isFalse);
    expect(angles.roll.isNaN, isFalse);
    expect(angles.yaw.isNaN, isFalse);
    expect(angles.gimbalLocked, isTrue);
  });

  test('the readout does not jump across the gimbal-lock threshold', () {
    // The yaw/roll split itself does jump past 89 deg (a pure pitch quaternion reads yaw 0 at
    // 89.9 and yaw 180 at 90): the point of the degenerate line is that neither is printed.
    expect(
      formatEulerAngles(anglesOf(0, 89.9, 0)),
      startsWith('Pitch 89.9 deg'),
    );
    expect(formatEulerAngles(anglesOf(0, 90, 0)), startsWith('Pitch 90.0 deg'));
    expect(formatEulerAngles(anglesOf(0, 89.9, 0)), isNot(contains('Yaw')));
    expect(formatEulerAngles(anglesOf(0, 90, 0)), isNot(contains('Yaw')));
  });

  test('a pitch argument that overshoots is clamped, never NaN', () {
    // A pole quaternion: 2(wy - zx) lands on - or, from rounding, one ulp past - 1.0, which is
    // exactly what the clamp is for. A non-unit scale is normalised away first.
    for (final scale in [0.9999, 1.0, 1.0001]) {
      final angles = eulerFromQuaternion(scale, 0, scale, 0)!;
      expect(angles.pitch.isNaN, isFalse);
      expect(angles.pitch, closeTo(90, 0.001));
      expect(angles.pitch, inInclusiveRange(-90.0, 90.0));
    }
  });

  test('a zero quaternion is no sample, not 0 / 0 / 0', () {
    expect(eulerFromQuaternion(0, 0, 0, 0), isNull);
    expect(eulerFromOrientationBytes(List<int>.filled(16, 0)), isNull);
    expect(formatEulerAngles(null), '-');
  });

  test('a short field 7 read is no sample either', () {
    expect(eulerFromOrientationBytes(const <int>[]), isNull);
    expect(eulerFromOrientationBytes(List<int>.filled(12, 7)), isNull);
  });

  test('the row line names every angle and marks yaw relative', () {
    expect(
      formatEulerAngles(anglesOf(12.3, -4.5, 88)),
      'Roll 12.3 deg - Pitch -4.5 deg - Yaw (relative) 88.0 deg',
    );
  });

  test('an angle that rounds to zero carries no minus sign', () {
    expect(
      formatEulerAngles(anglesOf(-0.002, 0, 0)),
      'Roll 0.0 deg - Pitch 0.0 deg - Yaw (relative) 0.0 deg',
    );
  });
}
