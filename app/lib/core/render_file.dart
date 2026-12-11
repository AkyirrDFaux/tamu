/// The `.RD_XX` render-buffer file (Docs/Services/Render.md, "Initialisation").
///
/// `length u16 | buffer`, little endian, `XX` the buffer's index in hex - exactly what the
/// device's `Save` writes and its `Load` reads (firmware `Render/RenderStore.h`, `FileName` and
/// `Save`). The table, a count and a hash are NOT in the file: the table is rebuilt by decoding
/// the buffer, the end of the last instruction is the length, and a client that wants a hash
/// computes one in the same pass.
///
/// A file like any other: it carries kind `Binary` in an archive's `files[]`, exactly as `.DN_`
/// and `.DI` do, and nothing about the archive format changes for it.
library;

import 'dart:typed_data';

/// `RenderMaxBuffers` (`Docs/Services/Render.md` "Limits"): four buffers can exist at once, each
/// up to [renderMaxBytes]. A fifth `Create` is refused by name.
const int renderMaxBuffers = 4;

/// `RenderMaxBytes` (`Docs/Services/Render.md` "Limits"): a buffer is at most this many bytes.
/// The byte ceiling is the binding one - a list is refused when it does not fit, whatever it
/// holds - and it is also the largest `.RD_XX` file this format can describe.
const int renderMaxBytes = 8192;

/// `RenderHandleStep` (`Docs/Services/Render.md` "Limits"): handles are allocated in steps, so
/// there are fifteen free numbers between any two live ones and an insert needs no renumber.
const int renderHandleStep = 16;

/// The header's own size: the `length u16` in front of the bytes it counts.
const int renderFileHeaderBytes = 2;

/// The characters the name starts with. The firmware's `FileName` writes `'.RD_'` and two
/// uppercase hex digits, then NUL-pads to the 8-byte wire name.
const String renderFilePrefix = '.RD_';

/// The wire name of buffer [index]: `.RD_00` for index 0, `.RD_0A` for 10.
///
/// Six characters, not the 8-byte wire name: every caller hands it to `StorageClient.padName` (or
/// compares through `normalizeFileName`), which is where the NUL padding lives.
String renderFileName(int index) =>
    '$renderFilePrefix${(index & 0xFF).toRadixString(16).toUpperCase().padLeft(2, '0')}';

/// True when [name] is a render buffer's file - `.RD_` and two hex digits, the padding ignored.
bool isRenderBufferFile(String name) => renderFileIndex(name) != null;

/// The buffer index [name] addresses, or null when it is not a `.RD_XX` name.
///
/// The index IS the file name (`Docs/Services/Render.md` "Service": `Save` writes `.RD_XX`, `XX`
/// the index in hex), so this is the whole mapping - a client never has to be told which display
/// draws which buffer.
int? renderFileIndex(String name) {
  final upper = normalizeRenderFileName(name);
  if (!upper.startsWith(renderFilePrefix) || upper.length != 6) return null;
  final hex = upper.substring(renderFilePrefix.length);
  if (!RegExp(r'^[0-9A-F]{2}$').hasMatch(hex)) return null;
  return int.parse(hex, radix: 16);
}

/// [name] with the 8-byte wire padding removed and upper-cased, so `.RD_00\0\0` and `rd_00` are
/// the same file. Kept local rather than importing `storage_client.dart`: this module is the file
/// format, and the backup model imports it without the storage client.
String normalizeRenderFileName(String name) {
  var end = name.length;
  while (end > 0) {
    final c = name.codeUnitAt(end - 1);
    if (c == 0x20 || c == 0x00) {
      end--;
    } else {
      break;
    }
  }
  return name.substring(0, end).toUpperCase();
}

/// The file's bytes: `length u16 | buffer`.
List<int> encodeRenderFile(List<int> buffer) {
  final length = buffer.length;
  return [
    length & 0xFF,
    (length >> 8) & 0xFF,
    ...buffer,
  ];
}

/// What [decodeRenderFile] found, or why it refused the file - by name, with the numbers the file
/// itself states.
class RenderFileRead {
  /// The buffer's bytes, or null when the file could not be read as one.
  final Uint8List? buffer;

  /// The length the file's own header declares.
  final int declared;

  /// Why the file is not a buffer, or null when it is.
  final String? fault;

  const RenderFileRead({this.buffer, this.declared = 0, this.fault});

  bool get ok => buffer != null;
}

/// Reads `length u16 | buffer`.
///
/// Refused by name, the way the device's own `Load` refuses it (`Docs/Services/Render.md`
/// "Initialisation": "A load is refused by name when the length disagrees with the bytes
/// present"), never decoded short and never padded: a hole in a stack is not a stack.
RenderFileRead decodeRenderFile(List<int> bytes) {
  if (bytes.length < renderFileHeaderBytes) {
    return RenderFileRead(
      declared: 0,
      fault:
          'the file is shorter than its own header (${bytes.length} bytes, it '
          'wants $renderFileHeaderBytes)',
    );
  }
  final declared = bytes[0] | (bytes[1] << 8);
  final present = bytes.length - renderFileHeaderBytes;
  if (declared != present) {
    return RenderFileRead(
      declared: declared,
      fault:
          'the length disagrees with the bytes present ($declared bytes '
          'declared, $present present)',
    );
  }
  if (declared > renderMaxBytes) {
    return RenderFileRead(
      declared: declared,
      fault:
          'the buffer is longer than the render service allows ($declared '
          'bytes, the ceiling is $renderMaxBytes)',
    );
  }
  return RenderFileRead(
    buffer: Uint8List.fromList(bytes.sublist(renderFileHeaderBytes)),
    declared: declared,
  );
}