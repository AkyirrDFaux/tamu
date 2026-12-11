/// The platform predicates as a plain Dart program sees them.
///
/// Selected by [platform_caps.dart] when `dart:ui` is absent - a `dart run`
/// tool has no Flutter embedder, so the target platform is read from
/// `dart:io`'s `Platform` directly. Flutter builds and tests use
/// `platform_caps_flutter.dart` instead, which honours
/// `debugDefaultTargetPlatformOverride`.
library;

import 'dart:io' show Platform;

/// True on Android (the only mobile target the docs list).
bool get isAndroid => Platform.isAndroid;

/// True on phone/tablet targets.
bool get isMobile => Platform.isAndroid || Platform.isIOS;

/// USB serial links are a Linux desktop feature per the docs (Windows is
/// "Do not implement yet"; macOS is not a listed target).
bool get supportsUsb => Platform.isLinux || Platform.isWindows;
