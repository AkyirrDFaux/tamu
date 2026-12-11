/// The platform predicates as a Flutter build, test or app sees them.
///
/// Selected by [platform_caps.dart] when `dart:ui` is present. These read
/// Flutter's [defaultTargetPlatform] instead of `dart:io`'s `Platform`, so
/// widget/unit tests can switch platforms through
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
bool get supportsUsb =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.linux ||
     defaultTargetPlatform == TargetPlatform.windows);
