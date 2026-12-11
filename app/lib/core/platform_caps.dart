/// Platform capability predicates.
///
/// Target matrix (Docs/App/General info.md): Android = BLE, Linux = BLE + USB,
/// Windows = BLE + USB. These read Flutter's [defaultTargetPlatform] instead of
/// `dart:io`'s `Platform`, so widget/unit tests can switch platforms through
/// `debugDefaultTargetPlatformOverride`.
library;

import 'package:flutter/foundation.dart';

/// True on Android (the only mobile target the docs list).
bool get isAndroid =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// True on phone/tablet targets.
bool get isMobile =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);

/// USB serial links are a desktop feature: the docs list USB for Linux and for
/// Windows (macOS is not a listed target).
bool get supportsUsb {
  if (kIsWeb) return false;
  return defaultTargetPlatform == TargetPlatform.linux ||
      defaultTargetPlatform == TargetPlatform.windows;
}
