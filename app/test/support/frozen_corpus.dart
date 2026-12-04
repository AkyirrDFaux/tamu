/// The frozen script corpus: the firmware lane's golden images, copied into this package.
///
/// `firmware/test/corpus/` is AUTHORITATIVE and belongs to the firmware lane - it gains a case
/// whenever the interpreter grows one, so reading it from here would make the app's suite red for
/// another lane's work. This package reads the copy under `test/fixtures/corpus/` instead, which
/// changes only on a deliberate re-sync (the procedure is at the top of
/// `test/script_disassembler_test.dart` and in `test/fixtures/corpus/SOURCE.md`).
///
/// A case file carries the firmware lane's schema (`test/fixtures/corpus/README.md`): its `image`
/// key is the whole `SCR_XXX` file as 16-bit words in file order, word `i` at bytes `2i` (low) and
/// `2i + 1` (high). A raw `.bin` is read as well, as an image with no metadata beside it.
library;

import 'dart:convert';
import 'dart:io';

/// Where the frozen copy sits, relative to the package root (`flutter test` runs there).
const String frozenCorpusDirectory = 'test/fixtures/corpus';

/// One frozen case: its whole image, and the metadata a decoder check can compare against.
class FrozenScriptCase {
  const FrozenScriptCase({
    required this.name,
    required this.source,
    required this.image,
    this.stackDepth,
  });

  /// The case's name: its own `name` key, or the file's stem for a raw image.
  final String name;

  /// The fixture file this case came from, so a failure names the file rather than the case.
  final String source;

  /// The whole script file, bytes in file order.
  final List<int> image;

  /// The `StackDepth` the case declares, or null for a case that declares none.
  final int? stackDepth;
}

/// Every case under [directory] (default [frozenCorpusDirectory]), in file-name order.
///
/// An absent or empty directory reads as an empty list: an empty fixture is a broken contract for
/// the caller to report, so this loader does not decide to skip anything.
List<FrozenScriptCase> loadFrozenCorpus([Directory? directory]) {
  final dir = directory ?? Directory(frozenCorpusDirectory);
  if (!dir.existsSync()) return const [];
  final files = <File>[];
  for (final entity in dir.listSync()) {
    if (entity is File && isFrozenCaseFile(entity.path)) files.add(entity);
  }
  files.sort((a, b) => a.path.compareTo(b.path));
  return [for (final file in files) readFrozenCase(file)];
}

/// True when [path] holds a case: a `.json` case file, or a raw `.bin` image.
bool isFrozenCaseFile(String path) {
  final lower = path.toLowerCase();
  return lower.endsWith('.json') || lower.endsWith('.bin');
}

/// The case [file] holds.
///
/// Throws [FormatException] naming the file when it is neither a corpus case nor a raw image: a
/// file that is not a case is a broken fixture, not a case to pass over.
FrozenScriptCase readFrozenCase(File file) {
  if (file.path.toLowerCase().endsWith('.bin')) {
    return FrozenScriptCase(
      name: _stem(file.path),
      source: file.path,
      image: file.readAsBytesSync(),
    );
  }
  final decoded = jsonDecode(file.readAsStringSync());
  if (decoded is! Map) {
    throw FormatException(
      '${file.path} holds no JSON object, so it is no corpus case',
    );
  }
  final words = decoded['image'];
  if (words is! List) {
    throw FormatException(
      "${file.path} has no 'image' word list, so it is no corpus case",
    );
  }
  return FrozenScriptCase(
    name: decoded['name'] as String? ?? _stem(file.path),
    source: file.path,
    image: [
      for (final word in words) ..._littleEndianWord(_word(word, file.path)),
    ],
    stackDepth: (decoded['stack_depth'] as num?)?.toInt(),
  );
}

/// One 16-bit word of an `image` list, written as a hex string (`"0xC400"`) or as a number.
int _word(Object? value, String source) {
  if (value is int) return value & 0xFFFF;
  if (value is String) {
    final text = value.toLowerCase();
    final hex = text.startsWith('0x') ? value.substring(2) : value;
    final parsed = int.tryParse(hex, radix: 16);
    if (parsed != null) return parsed & 0xFFFF;
  }
  throw FormatException(
    '$source holds a word that is not a 16-bit hex value: $value',
  );
}

/// [word] as the two file bytes, low first: every 16-bit field in a script file is little endian.
List<int> _littleEndianWord(int word) => [word & 0xFF, (word >> 8) & 0xFF];

String _stem(String path) {
  final leaf = path.split(Platform.pathSeparator).last;
  final dot = leaf.lastIndexOf('.');
  return dot <= 0 ? leaf : leaf.substring(0, dot);
}
