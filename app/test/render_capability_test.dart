import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/render_client.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/ui/register_page.dart';
import 'package:tamuapp/ui/theme.dart';

import 'support/block_reads.dart';
import 'support/single_block_client.dart';

/// An LED Display block served by a fake client: Brightness, Offset, Render Buffer Index (-1),
/// Layout File Name, Refresh Rate - the firmware's five fields, in its order.
class _DisplayRegisterClient extends SingleBlockRegisterClient {
  _DisplayRegisterClient({required super.deviceId});

  @override
  int get blockType => BlockType.vysiDisplay.value;

  @override
  String get blockName => 'LEDDisplay';

  @override
  int get fieldCount => 5;

  @override
  Future<BlockRead?> readBlockField(
    int blockType,
    int instance,
    int field,
    int key,
  ) async {
    const persistent = ValueFlags.persistent;
    return switch (field) {
      0 => fieldBytes(
        DataType.number.value,
        numberToBytes(100),
        flags: persistent,
      ),
      1 => fieldBytes(
        matrixTypeCode(2, 3),
        List<int>.filled(28, 0),
        flags: persistent,
      ),
      // The signed index: -1 is "draws nothing", which is why the type is not Uint32.
      2 => fieldBytes(
        DataType.integer.value,
        uint32ToBytes(0xFFFFFFFF),
        flags: persistent,
      ),
      3 => fieldBytes(
        DataType.filename.value,
        paddedText('LAY_1', 8),
        flags: persistent,
      ),
      4 => fieldBytes(DataType.number.value, numberToBytes(60), flags: 0),
      _ => null,
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpRegister(
    WidgetTester tester, {
    required bool hasRenderService,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: RegisterPage(
          deviceId: 1,
          hasRenderService: hasRenderService,
          isConnected: () => true,
          clientFactory: (_) => _DisplayRegisterClient(deviceId: 1),
        ),
      ),
    );
    await tester.pump(); // the initial topology load
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets(
    'a device without the render service says so once, and the register '
    'screen still works',
    (tester) async {
      await pumpRegister(tester, hasRenderService: false);
      expect(tester.takeException(), isNull);

      // Once, with the consequence - not per display block and not silently blank.
      expect(find.text(renderServiceAbsenceText), findsOneWidget);

      // And the tree itself is the register's as usual: the display block is there, and its
      // field 2 still reads as the index it is.
      expect(find.text('LEDDisplay'), findsOneWidget);
      await tester.tap(find.text('LEDDisplay'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      expect(find.text('Render Buffer Index'), findsOneWidget);
      expect(
        find.descendant(
          of: find.ancestor(
            of: find.text('Render Buffer Index'),
            matching: find.byType(ListTile),
          ),
          matching: find.text('-1'),
        ),
        findsOneWidget,
      );
      // The other fields are unaffected by the capability.
      expect(find.text('Layout File Name'), findsOneWidget);
      expect(find.text('Brightness'), findsOneWidget);
    },
  );

  testWidgets('a device that states the render service says nothing about it', (
    tester,
  ) async {
    await pumpRegister(tester, hasRenderService: true);
    expect(tester.takeException(), isNull);
    expect(find.text(renderServiceAbsenceText), findsNothing);
    expect(find.text('LEDDisplay'), findsOneWidget);
  });
}
