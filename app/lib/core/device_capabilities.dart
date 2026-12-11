/// A device's capability bits, asked of the app's device database without importing it.
///
/// Why this library exists: `DeviceDatabase` (`device_db.dart`) is a `ChangeNotifier`, so it
/// needs `package:flutter` - and a program under `app/tool/` runs on a plain Dart VM, where
/// `package:flutter` cannot load (`tool/README.md`, "A tool must not reach `dart:ui`"). A
/// client (`StorageClient`, `RenderClient`) needs exactly ONE fact from the database, so it
/// asks this interface instead of naming the database, and the database implements it.
///
/// The app installs its singleton as [deviceCapabilitySource] when the database is created. A
/// tool has no database: the source stays null, the answer is 0, and the tool passes
/// `capabilities:` to the client it builds - which is how every tool already got real bits.
/// `test/tool_import_graph_test.dart` keeps this library (and everything else a tool reaches)
/// free of Flutter.
library;

/// Answers "what capabilities does this device report?" for a client that has no database.
abstract class DeviceCapabilitySource {
  /// The device's capability bits (firmware `Enums.h`), or null when the device is not known.
  int? capabilitiesOf(int deviceId);
}

/// What the clients ask. Installed by the app's `DeviceDatabase`, on its first touch; null when
/// nothing has (a tool, or the very start of an app run before the database is needed).
DeviceCapabilitySource? deviceCapabilitySource;

/// The capability bits of [deviceId], or 0 when nothing answers for it.
int deviceCapabilitiesOf(int deviceId) =>
    deviceCapabilitySource?.capabilitiesOf(deviceId) ?? 0;
