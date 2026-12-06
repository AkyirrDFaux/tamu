import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/di_file.dart';
import 'package:tamuapp/core/types.dart';

import 'support/di_device.dart';

/// The `.DI` layer measured on a REAL device image.
///
/// `test/fixtures/di/akyirr_tamu_v2.0A.json` is the captured setup of the akyirr rig's core (Tamu
/// v2.0A, device 1), copied from `tamu-setup/akyirr/akyirr_setup.zip`:
///
///     sha256 158e834733cd86027afbc8c9e67c89d383c23ca61637f517d7f5c371d2eb34df
///     131406 bytes, 3 dynamic blocks: 0 "Subscriptions", 1 "Left Eye", 2 "Right Eye"
///
/// Its blocks and their rows ARE the device image the records are checked against. The `.DI` below
/// is authored for that setup, the way a setup tool would: four matching controls over real rows,
/// one stale record (a Number over a row the image holds as an Enum) and one record naming a block
/// the device does not carry.
const String _archive = 'test/fixtures/di/akyirr_tamu_v2.0A.json';

void main() {
  test('the captured setup is the real image this evidence is measured on', () {
    final device = DiTestDevice.fromArchive(_archive);
    final names = [
      for (final b in device.blocks.values) '${b.index} "${b.name}"',
    ];
    print('image blocks: ${names.join(', ')}');
    expect(device.blocks.keys, containsAll([0, 1, 2]));
    expect(device.blocks[1]!.name, 'Left Eye');
    expect(device.blocks[2]!.name, 'Right Eye');
    // The rows the file addresses below exist in the captured image, with the image's own types.
    expect(device.blocks[1]!.rows[diValueKey(1, 1, 4)]!.meta.dataType, DataType.colour);
    expect(device.blocks[1]!.rows[diValueKey(1, 2, 1)]!.meta.dataType, DataType.enum_);
    expect(device.blocks[0]!.rows[diValueKey(0, 0, 0)]!.meta.dataType, DataType.number);
    expect(device.blocks[0]!.rows[diValueKey(0, 4, 0)]!.meta.dataType, DataType.bool_);
  });

  test('the .DI authored for the setup draws its controls and names what it refuses', () {
    final device = DiTestDevice.fromArchive(_archive);
    final di = akyirrControlFile();
    device.di = di;

    final file = DiFile.decode(di);
    expect(file.issues, isEmpty);
    expect(file.records.length, 8);

    final blocks = [
      for (final b in device.blocks.values)
        DiDeviceBlock(
          index: b.index,
          type: dynamicTypeForIndex(b.index),
          name: b.name,
          meta: device.metaOf(b),
        ),
    ];
    final values = <int, DiLiveValue>{
      for (final b in device.blocks.values)
        for (final entry in b.rows.entries)
          entry.key: DiLiveValue(meta: entry.value.meta, value: entry.value.value),
    };
    final plan = planDi(file, blocks: blocks, values: values);

    print('control list (${plan.controls.length}):');
    for (final control in plan.controls) {
      print('  ${diControlSummary(control)}');
    }
    print('refused (${plan.refusals.length}):');
    for (final refusal in plan.refusals) {
      print('  ${refusal.text}');
    }

    expect(
      [for (final c in plan.controls) diControlSummary(c)],
      [
        'Left Eye.f1.k4 - Swatch - Colour, 4 bytes',
        'Left Eye.f2.k1 - Dropdown - Enum, 1 byte',
        'Subscriptions.f0.k0 - Slider - Number, 4 bytes',
        'Subscriptions.f4.k0 - Toggle - Bool, 1 byte',
        'Right Eye.f1.k4 - Swatch - Colour, 4 bytes',
      ],
    );
    expect(plan.refusals.length, 3);
    expect(
      plan.refusals[0].text,
      contains('the file expects Number, 4 bytes; the device has Enum, 1 byte'),
    );
    expect(plan.refusals[1].text, contains('block 9'));
    expect(plan.refusals[1].text, contains('carries no dynamic block'));
    // The record names Button (type 0x09, instance 5): refused from the file itself, so this
    // refusal is reachable through the page and not only through a hand-built plan.
    expect(plan.refusals[2].text, contains('Button (type 0x09, instance 5)'));
    expect(plan.refusals[2].text, contains('is not a dynamic block'));
  });
}
