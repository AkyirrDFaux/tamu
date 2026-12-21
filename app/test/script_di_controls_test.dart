/// The bound script's view of a `.DI` control.
///
/// The owner's rule (2026-12-06): a control on a field a script binds is "displayed directly in its
/// view too - one value, one control, whichever view you are in". This test compiles a script whose
/// input binds dynamic block 0 field 4 key 0, feeds the section a device holding that block and a
/// `.DI` record over it, and quotes the control the view draws and the register write it makes.
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/di_file.dart';
import 'package:tamuapp/core/register_client.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_file.dart' show ScriptUiType;
import 'package:tamuapp/core/script_instructions.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/ui/script_di_controls.dart';
import 'package:tamuapp/ui/theme.dart';

import 'support/di_device.dart';

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');

/// The `BlockInfo` word of dynamic block 0, field 4, key 0: type 0x3F0 << 22 | inst 0 << 16 | f4.
const int _toggleTarget = (0x3F0 << 22) | (4 << 8);

/// A one-instruction script whose input binds [_toggleTarget] - a real v3 body, so the section
/// reads its own Binding Record rather than a hand-fed address.
List<int> _boundScript() {
  final draft = ScriptDraft(
    inputs: [
      ScriptDraftValue(
        name: 'lamp',
        type: DataType.bool_,
        size: 1,
        binding: const ScriptFieldBinding(
          target: _toggleTarget,
          name: 'Subscriptions.lamp',
          type: 0x04, // ValueInfo.type of Bool
          size: 1,
        ),
      ),
    ],
    lines: [ScriptLine(instruction: ScriptSymbol.instruction(catFlow, 6))],
  );
  return compileScript(draft).image;
}

/// The `.DI` file: a toggle over block 0 field 4 key 0, and one over a field the script does not
/// bind (field 1) which must not be drawn in this view.
List<int> _diFile() => [
  ...DiFile.encodeRecord(
    blockWord: diBlockWord(dynamicTypeForIndex(0), 0),
    field: 4,
    key: 0,
    uiType: ScriptUiType.toggle,
    valueInfo: const ValueInfo(type: 0x04, size: 1), // Bool
  ),
  ...DiFile.encodeRecord(
    blockWord: diBlockWord(dynamicTypeForIndex(0), 0),
    field: 1,
    key: 0,
    uiType: ScriptUiType.toggle,
    valueInfo: const ValueInfo(type: 0x04, size: 1),
  ),
];

DiTestDevice _device({List<int>? di}) => DiTestDevice(
  di: di,
  blocks: [
    DiFixtureBlock(
      index: 0,
      name: 'Subscriptions',
      rows: {
        diValueKey(0, 4, 0): const DiFixtureRow(
          meta: ValueInfo(type: 0x04, size: 1),
          value: [0],
        ),
        diValueKey(0, 1, 0): const DiFixtureRow(
          meta: ValueInfo(type: 0x04, size: 1),
          value: [0],
        ),
      },
    ),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  RequestChannel? previous;
  setUp(() => previous = requestChannel);
  tearDown(() => installRequestChannel(previous));

  Future<void> pump(
    WidgetTester tester,
    DiTestDevice device, {
    List<int>? image,
  }) async {
    tester.view.physicalSize = const Size(480, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    installRequestChannel(device);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: ListView(
            children: [
              ScriptDiControls(
                deviceId: 1,
                image: image ?? _boundScript(),
                revision: 0,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: 'the view threw');
  }

  testWidgets('the bound script view draws the same .DI control, and writes it '
      'through the register', (tester) async {
    final device = _device(di: _diFile());
    await pump(tester, device);

    // The control the setup's Controls page draws is the one drawn here, identified by the same
    // address and the same kind/type/size line.
    const row = 'Subscriptions.f4.k0 - Toggle - Bool, 1 byte';
    expect(find.text('Subscriptions.f4.k0'), findsOneWidget);
    expect(find.text(row), findsOneWidget);
    print('bound-script view: $row');

    // The covered field only: field 1 has a `.DI` record too, but this script does not bind it.
    expect(find.text('Subscriptions.f1.k0'), findsNothing);

    await tester.tap(find.byType(SwitchListTile));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(device.writes.length, 1, reason: 'one direct register write');
    final write = device.writes.single;
    expect((write.block, write.field, write.key), (0, 4, 0));
    expect(write.value, [1]);
    print(
      'write  CID 3 -> block ${write.block} field ${write.field} '
      'key ${write.key}: ${_hex(write.payload)}',
    );

    // A fresh read of the same address is the read-back the view shows.
    final client = RegisterClient(deviceId: 1);
    final block = await client.readDynamicBlockMeta(0);
    final readBack = await client.readDynamicField(block!, 4, 0);
    print(
      'read-back -> ${readBack!.meta.dataType.word} '
      '${diByteCount(readBack.meta.size)} = ${_hex(readBack.value)}',
    );
    expect(readBack.value, [1]);
    final tile = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
    expect(tile.value, isTrue);
  });

  testWidgets('no .DI file: the view draws nothing and says nothing', (
    tester,
  ) async {
    final device = _device();
    await pump(tester, device);

    expect(find.byType(SwitchListTile), findsNothing);
    expect(find.textContaining('could not be read'), findsNothing);
    expect(find.textContaining('Controls'), findsNothing);
  });

  testWidgets('a script that binds nothing covered draws no control', (
    tester,
  ) async {
    final device = _device(di: _diFile());
    await pump(tester, device, image: compileScript(ScriptDraft()).image);

    expect(find.byType(SwitchListTile), findsNothing);
    expect(find.textContaining('could not be read'), findsNothing);
  });
}
