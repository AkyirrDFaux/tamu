import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/ui/register_page.dart';
import 'package:tamuapp/ui/theme.dart';

import 'support/block_reads.dart';
import 'support/single_block_client.dart';

/// The Register page's Acc & Gyr rows for the attitude field (firmware `Blocks/AccGyr.h` field
/// 7): the block now reports EIGHT fields, the eighth is named `Orientation`, the row keeps the
/// quaternion as its value, and the derived Euler angles ride beside it on the same row - with
/// yaw labelled relative in the string itself, and a dash (never 0/0/0) before the first sample.
///
/// Served by a fake client so the page renders off-device; the metas mirror the firmware's
/// `AccGyr_Entries` table (enum + trigger/persistent for fields 0-2, Number/persistent for 3-4,
/// Vector + ReadOnly for 5-7).
class _AccGyrRegisterClient extends SingleBlockRegisterClient {
  _AccGyrRegisterClient({required super.deviceId, required this.orientation});

  /// The quaternion (w, x, y, z) field 7 reports - all zeros for "no sample yet".
  final List<double> orientation;

  @override
  int get blockType => BlockType.accGyr.value;

  @override
  String get blockName => 'AccGyr';

  @override
  int get fieldCount => 8;

  /// [values] as the 16.16 Numbers the wire carries.
  static List<int> vector(List<double> values) => [
    for (final v in values) ...numberToBytes(v),
  ];

  @override
  Future<BlockRead?> readBlockField(
    int blockType,
    int instance,
    int field,
    int key,
  ) async {
    const writable = ValueFlags.persistent | ValueFlags.trigger;
    const persistent = ValueFlags.persistent;
    const readOnly = ValueFlags.readOnly;
    return switch (field) {
      0 => fieldBytes(DataType.enum_.value, const [3], flags: writable),
      1 => fieldBytes(DataType.enum_.value, const [3], flags: writable),
      2 => fieldBytes(DataType.enum_.value, const [4], flags: writable),
      3 => fieldBytes(
        DataType.number.value,
        numberToBytes(1),
        flags: persistent,
      ),
      4 => fieldBytes(
        DataType.number.value,
        numberToBytes(1),
        flags: persistent,
      ),
      5 => fieldBytes(
        DataType.vector.value,
        vector(const [0, 0, -9.81]),
        flags: readOnly,
      ),
      6 => fieldBytes(
        DataType.vector.value,
        vector(const [0.01, -0.02, 0.03]),
        flags: readOnly,
      ),
      7 => fieldBytes(
        DataType.vector.value,
        vector(orientation),
        flags: readOnly,
      ),
      _ => null,
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> mount(WidgetTester tester, List<double> orientation) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: RegisterPage(
          deviceId: 1,
          isConnected: () => true,
          clientFactory: (_) =>
              _AccGyrRegisterClient(deviceId: 1, orientation: orientation),
        ),
      ),
    );
    await tester.pump(); // the initial topology load
    await tester.tap(find.text('AccGyr')); // expand the block
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
  }

  /// The subtitle line of the row labelled [label] - where the angles are printed.
  String subtitleOf(WidgetTester tester, String label) {
    final tile = find
        .ancestor(of: find.text(label), matching: find.byType(ListTile))
        .first;
    final widget = tester.widget<ListTile>(tile);
    return (widget.subtitle! as Text).data!;
  }

  testWidgets('the eighth field is named Orientation and keeps its quaternion', (
    tester,
  ) async {
    // Roll 90 deg about x: (cos 45, sin 45, 0, 0), as 16.16 Numbers.
    await mount(tester, const [0.70710678, 0.70710678, 0, 0]);

    // Named from the registry, not the "Field 7" fallback.
    expect(find.text('Orientation'), findsOneWidget);
    expect(find.textContaining('Field 7'), findsNothing);

    // The row is still the quaternion the device reported.
    expect(find.text('[0.707, 0.707, 0, 0]'), findsOneWidget);

    // The angles sit beside it, yaw labelled relative.
    expect(
      find.textContaining(
        'Roll 90.0 deg - Pitch 0.0 deg - Yaw (relative) 0.0 deg',
      ),
      findsOneWidget,
    );
    expect(subtitleOf(tester, 'Orientation'), startsWith('Vector · Roll 90.0'));

    await tester.pumpWidget(const SizedBox()); // dispose the auto-refresh timer
  });

  testWidgets('a zero quaternion shows a dash, not 0/0/0', (tester) async {
    await mount(tester, const [0, 0, 0, 0]);

    // The device's raw value is untouched (it is what it answered) ...
    expect(find.text('[0, 0, 0, 0]'), findsOneWidget);
    // ... but no attitude is claimed: no angle is printed, only the dash.
    expect(find.textContaining('Roll'), findsNothing);
    expect(find.textContaining('Yaw'), findsNothing);
    expect(subtitleOf(tester, 'Orientation'), 'Vector · -');

    await tester.pumpWidget(const SizedBox()); // dispose the auto-refresh timer
  });
}
