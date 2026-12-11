/// The programs under `app/tool/` run on the plain Dart VM, which has no `dart:ui`
/// (`tool/README.md`, "A tool must not reach `dart:ui`"). This test walks the import graph of
/// every Dart file under `tool/` and fails, naming the chain that carries it there, when one
/// reaches `package:flutter` or `dart:ui`.
///
/// It is the guard for the break of 2026-12-08: `lib/core/storage_client.dart` imported
/// `lib/core/device_db.dart` for one number (a device's capability bits), and `DeviceDatabase`
/// is a `ChangeNotifier`, so every tool died before `main`:
///
///     Error: Dart library 'dart:ui' is not available on this platform.
///     upload_setup.dart => ... => core/storage_client.dart => core/device_db.dart
///       => package:flutter/foundation.dart => dart:ui
///
/// Only a directive's FIRST uri is followed. For a conditional import that is the branch a VM
/// without `dart:ui` takes (`platform_caps.dart` states the `dart:io` side first), so the
/// Flutter side of such a file is not a break and is not reported.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The two libaries a `dart run` tool cannot load. `package:flutter_libserialport` is a
/// different package and is allowed; it re-exports `package:libserialport`, no Flutter.
bool _isForbidden(String uri) =>
    uri == 'dart:ui' ||
    uri.startsWith('dart:ui/') ||
    uri.startsWith('package:flutter/');

/// `import 'x.dart';`, `export "y.dart";`, `part 'z.dart';` - the directive's own uri.
final RegExp _directive = RegExp(
  r'''^\s*(?:import|export|part)\s+['"]([^'"]+)['"]''',
  multiLine: true,
);

void main() {
  test('every program under tool/ runs under plain dart: no package:flutter, no dart:ui', () {
    final roots = _packageRoots();
    final entries = _toolFiles();
    expect(entries, isNotEmpty, reason: 'no Dart file found under ${Directory.current.path}/tool');

    final problems = <String>[];
    for (final entry in entries) {
      final chain = _chainToForbidden(entry, roots);
      if (chain == null) continue;
      problems.add(
        '${_label(entry, roots)} reaches ${chain.last}, which pulls in `dart:ui`:\n'
        '${chain.map((hop) => '    $hop').join('\n')}\n',
      );
    }

    expect(
      problems,
      isEmpty,
      reason:
          'A program under `app/tool/` must start under a plain Dart VM, and the VM has no '
          '`dart:ui`: its import graph stays free of `package:flutter` and `dart:ui` '
          '(tool/README.md). Move the Flutter-bound part behind a Flutter-free interface - do '
          'not conditional-import the platform away, and do not make the tool pass a stub.\n\n'
          '${problems.join('\n')}',
    );
  });
}

/// Every Dart file under `tool/`, recursively. `tool/fixtures/` is exempt: it holds data for
/// the app's own tests (`theme_before_2026_10_17.dart` is a colour table that is deliberately
/// written against `package:flutter/material.dart` so `flutter analyze` type-checks it), and no
/// program imports it.
List<File> _toolFiles() {
  final fixtures = Directory('tool/fixtures').absolute.uri.toString();
  final files = Directory('tool')
      .listSync(recursive: true)
      .whereType<File>()
      .where((file) => file.path.endsWith('.dart'))
      .where((file) => !file.absolute.uri.toString().startsWith(fixtures))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return files;
}

/// The shortest chain of imports from [entry] to a forbidden library, ending in that library's
/// uri, or null when the graph stays Flutter-free.
List<String>? _chainToForbidden(File entry, Map<String, Uri> roots) {
  final queue = <(File, List<String>)>[(entry, [_label(entry, roots)])];
  final seen = <String>{};
  while (queue.isNotEmpty) {
    final (file, chain) = queue.removeAt(0);
    if (!seen.add(file.absolute.path)) continue;
    for (final match in _directive.allMatches(file.readAsStringSync())) {
      final uri = match.group(1)!;
      if (_isForbidden(uri)) return [...chain, uri];
      final target = _resolve(uri, file, roots);
      // A package that is not in the package config is the SDK's own (or absent): nothing to
      // walk, and `dart:ui` itself is the only SDK library this test refuses.
      if (target == null) continue;
      queue.add((target, [...chain, _label(target, roots)]));
    }
  }
  return null;
}

/// The file a directive uri names, or null when it is not a Dart file on disk.
File? _resolve(String uri, File importer, Map<String, Uri> roots) {
  if (uri.startsWith('dart:')) return null;
  if (uri.startsWith('package:')) {
    final rest = uri.substring('package:'.length);
    final slash = rest.indexOf('/');
    if (slash <= 0) return null;
    final root = roots[rest.substring(0, slash)];
    if (root == null) return null;
    return File.fromUri(root.resolve('lib/${rest.substring(slash + 1)}'));
  }
  return File.fromUri(importer.absolute.uri.resolve(uri));
}

/// How a hop is named in a failure: `tool/x.dart`, `lib/core/y.dart`, `package:name/z.dart`.
String _label(File file, Map<String, Uri> roots) {
  final path = file.absolute.path;
  final cwd = Directory.current.absolute.path;
  if (path.startsWith('$cwd/')) return path.substring(cwd.length + 1);
  for (final MapEntry(key: name, value: root) in roots.entries) {
    final base = root.resolve('lib').toFilePath();
    final prefix = base.endsWith('/') ? base : '$base/';
    if (path.startsWith(prefix)) {
      return 'package:$name/${path.substring(base.length + 1)}';
    }
  }
  return file.uri.toString();
}

/// The package name -> root directory map the Dart VM resolves `package:` uris with.
Map<String, Uri> _packageRoots() {
  final config = File('.dart_tool/package_config.json');
  if (!config.existsSync()) {
    fail('${config.path} is missing: run `flutter pub get` before this test');
  }
  final json = jsonDecode(config.readAsStringSync()) as Map<String, dynamic>;
  final base = config.absolute.parent.uri;
  return {
    for (final package in (json['packages'] as List).cast<Map<String, dynamic>>())
      package['name'] as String: _asDirectory(base.resolve(package['rootUri'] as String)),
  };
}

/// A package root as a DIRECTORY uri: `Uri.resolve` treats a base without a trailing slash as a
/// document, so `…/archive-4.7.1` would turn `lib/x.dart` into `…/lib/x.dart`.
Uri _asDirectory(Uri uri) =>
    uri.path.endsWith('/') ? uri : uri.replace(path: '${uri.path}/');
