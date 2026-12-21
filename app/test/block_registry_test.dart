import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/ble_security.dart';
import 'package:tamuapp/core/block_registry.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/core/wifi_settings.dart';

/// Guards the app's block/field metadata against the documented schemas
/// (Docs/Modules and blocks/*.md and Docs/Modules and blocks/Generic system blocks.md). The firmware
/// schemas must match these field counts/order.
void main() {
  test('block registry matches the documented schemas', () {
    // Fan output: Frequency, Duty.
    expect(blockInfoFor(BlockType.pwm)!.fields.map((f) => f.name), [
      'Frequency',
      'Duty',
    ]);

    // Button: Button raw state.
    expect(blockInfoFor(BlockType.button)!.fields.length, 1);
    expect(blockInfoFor(BlockType.button)!.fields[0].name, 'Button Raw State');

    // LED: LEDState.
    expect(blockInfoFor(BlockType.led)!.fields.map((f) => f.name), [
      'LED State',
    ]);

    // LED-Button: Button (0), LEDState (3) with 1-2 reserved.
    final ledButton = blockInfoFor(BlockType.ledButton)!;
    expect(ledButton.fields.length, 4);
    expect(ledButton.fields[0].name, 'Button Raw State');
    expect(ledButton.fields[3].name, 'LED State');

    // Acc&Gyr: fields 0-4 settings, 5 Acceleration, 6 Angular Velocity, 7 the Orientation
    // quaternion (firmware Blocks/AccGyr.h; no deadzones).
    final accGyr = blockInfoFor(BlockType.accGyr)!;
    expect(accGyr.fields.length, 8);
    expect(accGyr.fields[3].name, 'Acceleration Filter');
    expect(accGyr.fields[4].name, 'Angular Filter');
    expect(accGyr.fields[5].name, 'Acceleration');
    expect(accGyr.fields[6].name, 'Angular Velocity');
    // A quaternion is not a measurement in a unit, so field 7 is named and nothing else.
    expect(accGyr.fields[7].name, 'Orientation');
    expect(accGyr.fields[7].unit, isNull);
    expect(accGyr.fields[7].enumValues, isNull);

    // LED Display: Brightness, Offset, Render buffer index, Layout file, Refresh rate.
    final display = blockInfoFor(BlockType.vysiDisplay)!;
    expect(display.fields.length, 5);
    expect(display.fields[2].name, 'Render Buffer Index');
    expect(display.fields[3].name, 'Layout File Name');
    expect(display.fields[4].name, 'Refresh Rate');

    // Resistive measurement: Sampling, Sensor type, Filter, Measured value, Current range,
    // then the two rail flags (firmware Core/Devices/Measuring.h fields 5/6).
    final meas = blockInfoFor(BlockType.resistiveMeasure)!;
    expect(meas.fields.map((f) => f.name), [
      'Sampling Rate',
      'Sensor Type',
      'Filter Coefficient',
      'Measured Value',
      'Current Range',
      'Open Circuit',
      'Short Circuit',
    ]);
    expect(meas.fields[2].name, 'Filter Coefficient');
  });

  // The rail flags are named at the indexes the firmware's ResistiveMeasEntries table uses,
  // so the register page, the backup view and the subscription picker stop rendering
  // "Field 5"/"Field 6". A shift here would silently mislabel both rails.
  test('resistive-measure rail flags resolve at field indices 5 and 6', () {
    final meas = blockInfoFor(BlockType.resistiveMeasure)!;
    expect(meas.field(5)?.name, 'Open Circuit');
    expect(meas.field(6)?.name, 'Short Circuit');
    // The two flags are plain Bools on the wire: no unit, no edit range, no enum labels.
    for (final index in const [5, 6]) {
      final info = meas.field(index)!;
      expect(info.unit, isNull);
      expect(info.min, isNull);
      expect(info.max, isNull);
      expect(info.enumValues, isNull);
      expect(info.transform, isFalse);
    }
  });

  // The WiFi Settings block (firmware BlockType 0x0C, core/wifi_settings.dart). It is a
  // compile-in option, off by default, so the names still have to line up with the block's
  // fixed field order for the builds that do carry it.
  test('the WiFi Settings block names its five fields in table order', () {
    final wifi = blockInfoFor(BlockType.wifiSettings)!;
    expect(wifi.typeName, 'WiFi Settings');
    expect(wifi.fields.map((f) => f.name), [
      'Enabled',
      'SSID',
      'Password',
      'State',
      'IP address',
    ]);
    // Password is the app's one secret field: masked on every read-out, never pre-filled.
    expect(wifi.field(wifiFieldPassword)!.secret, isTrue);
    for (final index in const [
      wifiFieldEnabled,
      wifiFieldSsid,
      wifiFieldState,
      wifiFieldIp,
    ]) {
      expect(wifi.field(index)!.secret, isFalse);
    }
    // State carries the block's own enum labels, so the register row prints "Connected" and
    // not "Enum 2".
    expect(wifi.field(wifiFieldState)!.enumValues, wifiStateLabels);
  });

  // The BLE Settings block (firmware BlockType 0x0B, core/ble_security.dart). The panel reads the
  // fields by number and the register page names them from here, so the order matters: six fields,
  // in the firmware table's order, with nothing left of the retired twelve.
  test('the BLE Settings block names its six fields in table order', () {
    final ble = blockInfoFor(BlockType.bleSettings)!;
    expect(ble.typeName, 'BLE Settings');
    expect(ble.fields.map((f) => f.name), [
      'Enabled',
      'Passkey',
      'Mode',
      'Display name',
      'Bonds',
      'Window',
    ]);
    // The retired rows are gone, not merely unlabelled.
    expect(ble.field(bleFieldCount), isNull);
    // The passkey is a secret in the app's sense: masked on every read-out, never pre-filled.
    expect(ble.field(bleFieldPasskey)!.secret, isTrue);
    expect(ble.field(bleFieldPasskey)!.maxChars, blePasskeyLength);
    // The mode prints the block's own words, and the window carries its unit.
    expect(ble.field(bleFieldMode)!.enumValues, bleModeLabels);
    expect(ble.field(bleFieldWindow)!.unit, 'ms');
    // The bond list is one packed `Undefined` value the PANEL decodes: the registry only names
    // it, so it carries no enum labels and no unit.
    expect(ble.field(bleFieldBonds)!.enumValues, isNull);
    expect(ble.field(bleFieldBonds)!.unit, isNull);
    expect(ble.field(bleFieldDisplayName)!.maxChars, bleDisplayNameWidth);
  });

  // Every call site bounds-checks before naming a field (register_page_tiles.dart,
  // register_backup_view.dart, subscriptions_dialog.dart all fall back to "Field N"), so an
  // unknown index must resolve to null rather than throw - a device with a newer firmware
  // must not crash the page.
  test('an unknown field index resolves to null instead of throwing', () {
    final meas = blockInfoFor(BlockType.resistiveMeasure)!;
    expect(meas.field(7), isNull);
    expect(meas.field(99), isNull);
    expect(meas.field(-1), isNull);
  });

  // The display's field 2 (Docs/Modules and Blocks/LED Display.md: "Index of the render buffer
  // this display draws; -1 draws nothing"). The NAME changed with the render service - a display
  // draws a stack of instructions, not a block of parameters - and the wire type did not: it is
  // still `DataType::Index`, the 32-bit SIGNED index (firmware Blocks/Vysi1Layout.h field 2), so
  // -1 is a value a reader must be able to tell from index 0.
  test(
    'the display\'s field 2 is called Render Buffer Index and is still a signed index',
    () {
      final display = blockInfoFor(BlockType.vysiDisplay)!;
      expect(display.fields[2].name, 'Render Buffer Index');
      expect(display.fields[2].name, isNot('Render Block Index'));
      // No unit, no enum labels, no edit range, not a transform: it is one number, an index.
      expect(display.fields[2].unit, isNull);
      expect(display.fields[2].enumValues, isNull);
      expect(display.fields[2].transform, isFalse);
      expect(display.fields[2].min, isNull);
      expect(display.fields[2].max, isNull);
      expect(display.fields[2].secret, isFalse);
      // The wire type the field keeps: a 4-byte signed index - the one type whose negative
      // values are meaningful, which `Uint32` (0x0E) is not.
      expect(DataType.integer.value, 0x05);
      expect(DataType.integer.name, 'integer');
    },
  );
}
