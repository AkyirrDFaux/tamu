/// Platform capability predicates.
///
/// Target matrix (Docs/App/General info.md): Android = BLE, Linux = BLE + USB,
/// Windows = not yet. The implementation is chosen at compile time: a Flutter
/// build or test reads Flutter's [defaultTargetPlatform] (so widget/unit tests
/// can switch platforms through `debugDefaultTargetPlatformOverride`), while a
/// plain `dart run` program has no `dart:ui` and reads `dart:io`'s `Platform`.
/// That is what keeps the command-line tools (`tool/upload_setup.dart`)
/// runnable as a CLI: `package:flutter/foundation.dart` pulls `dart:ui`, which
/// the Dart VM does not have.
library;

import 'platform_caps_io.dart'
    if (dart.library.ui) 'platform_caps_flutter.dart' as impl;

/// True on Android (the only mobile target the docs list).
bool get isAndroid => impl.isAndroid;

/// True on phone/tablet targets.
bool get isMobile => impl.isMobile;

/// USB serial links are a Linux desktop feature per the docs (Windows is
/// "Do not implement yet"; macOS is not a listed target).
bool get supportsUsb => impl.supportsUsb;
