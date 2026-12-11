/// The LED layout a display draws through (`Docs/Modules and Blocks/LED Display.md` "Layout File").
///
/// The file's own format is already decoded once, by [BackupLayout] - the archive carries it
/// semantically and rebuilds it byte for byte - so this module does NOT decode it a second time: it
/// reads the same decoded shape and turns the failure into a sentence a page can show. The preview
/// needs exactly two facts from the file, its width and its height, because a layout's size IS the
/// buffer's size: "the buffer is one pixel per layout cell".
library;

import 'backup_layout.dart';

/// A layout as the render page reads it: the decoded file, or why it is not one.
class RenderLayoutRead {
  /// The layout's storage file name, as the display's `Layout File Name` field states it.
  final String name;

  final BackupLayout? layout;

  /// Why the file could not be read as a layout, in the decoder's own words, or null.
  final String? fault;

  const RenderLayoutRead({required this.name, this.layout, this.fault});

  bool get ok => layout != null;

  int get width => layout?.width ?? 0;

  int get height => layout?.height ?? 0;

  /// `8x8`, or `-` when the file did not decode.
  String get sizeText => ok ? '${width}x$height' : '-';
}

/// Reads [bytes] as the LED layout [name].
///
/// A blank name is "the display has no layout", which the caller states as its own case: the
/// firmware's `Vysi1LayoutFile::IsBlankName` is the rule, and it is checked here because a blank
/// name asks storage for no file at all.
RenderLayoutRead decodeRenderLayout(String name, List<int>? bytes) {
  final clean = _trimName(name);
  if (clean.isEmpty) {
    return RenderLayoutRead(
      name: clean,
      fault: 'the display names no layout file',
    );
  }
  if (bytes == null) {
    return RenderLayoutRead(name: clean, fault: 'the layout file is not there');
  }
  try {
    return RenderLayoutRead(
      name: clean,
      layout: BackupLayout.fromImage(clean, bytes),
    );
  } on FormatException catch (error) {
    return RenderLayoutRead(name: clean, fault: error.message);
  }
}

/// True when a `Layout File Name` field names no file: all spaces or NULs, the way the firmware
/// reads a blank name (character fields are NUL-padded).
bool isBlankLayoutName(String name) => _trimName(name).isEmpty;

String _trimName(String name) {
  var end = name.length;
  while (end > 0) {
    final code = name.codeUnitAt(end - 1);
    if (code == 0x20 || code == 0) {
      end--;
    } else {
      break;
    }
  }
  return name.substring(0, end);
}
