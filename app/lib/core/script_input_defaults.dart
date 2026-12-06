/// A script's declared inputs, as the image carries them.
///
/// A declared input is a register field, not a private channel: the text writes
/// `name := @Block.Field = value`, and both halves are one thing - the alias names the field, and
/// the value is the default the field starts at. The default travels in the image's own
/// input-default block, which this format carries in the description payload
/// (`ScriptDescriptionKind.declaredDefault`), because the v3 header has no part for it and the
/// device never reads it (`Script.md` "Header" leaves every reserved byte at 0).
///
/// This file is the one reader of that block, and the one writer of it into a Register: a caller
/// that loads a script seeds each named row with the declaration's default, so the app sees the
/// same value the script would have started from. Nothing here guesses: a description block whose
/// hash is not the body's hash yields no defaults at all, because a default that does not belong
/// to this body is a value the script never declared.
library;

import 'script_description.dart';

/// One declared input: the register field the declaration names, and the cells it starts at.
class ScriptDeclaredInput {
  const ScriptDeclaredInput({required this.field, required this.words});

  /// The field's 32-bit `BlockInfo` word (`Script.md` "Binding Record"): block type, instance,
  /// field index and key - the register's own address for the row, never a name.
  final int field;

  /// The default's cells, little-endian 32-bit words, exactly as the body would hold them.
  final List<int> words;

  /// The one sentence a view prints for this input.
  String get text =>
      'input @block${(field >> 22) & 0x3FF}.f${(field >> 8) & 0xFF}'
      '${(field & 0xFF) == 0 ? '' : '[${field & 0xFF}]'} = ${words.length} cell(s) '
      '[${words.join(', ')}]';
}

/// What an image's input-default block holds, or why it holds nothing.
class ScriptInputDefaults {
  const ScriptInputDefaults({this.inputs = const [], this.problem});

  /// The declared inputs, in the order the payload carries them.
  final List<ScriptDeclaredInput> inputs;

  /// Why there are none, or null when the image's block was read.
  final String? problem;

  /// Whether the block was read: no problem and a description block that belongs to this body.
  bool get ok => problem == null;

  /// One line per input, for a log or a test failure.
  String get report => inputs.isEmpty
      ? (problem ?? 'the image declares no inputs')
      : inputs.map((input) => input.text).join('\n');
}

/// Reads [image]'s declared inputs.
///
/// An image whose description block does not hash to its own body declares nothing: the names, the
/// counts and the defaults in that block describe another body, and seeding a register from them
/// would write a value no text in this file ever stated.
ScriptInputDefaults scriptDeclaredInputs(List<int> image) {
  final description = ScriptDescription.read(image);
  if (description == null) {
    return const ScriptInputDefaults(problem: 'the image carries no description block');
  }
  if (!description.isVerified) {
    return ScriptInputDefaults(problem: description.refusal);
  }
  return ScriptInputDefaults(
    inputs: [
      for (final entry in description.entries)
        if (entry.kind == ScriptDescriptionKind.declaredDefault &&
            entry.words.isNotEmpty)
          ScriptDeclaredInput(field: entry.index, words: entry.words),
    ],
  );
}

/// Writes every declared default through [write], and returns the fields it wrote.
///
/// [write] is the caller's own write path - the register client on a device, a map in a test - and
/// it answers whether the write was taken. A default that was not taken is reported, never
/// claimed: the caller gets back only the fields that were written, so a refusal cannot look like
/// a seeded row.
List<int> seedDeclaredInputs(
  ScriptInputDefaults defaults,
  bool Function(ScriptDeclaredInput input) write,
) => [
  for (final input in defaults.inputs)
    if (write(input)) input.field,
];
