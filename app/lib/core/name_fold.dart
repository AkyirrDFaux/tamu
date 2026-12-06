/// The one fold between a script's written name and the stored name it matches.
///
/// `Docs/Services/Register.md` states the rule where names are made, and
/// `Docs/Services/Script Language.md` states it for `Block.Field`: a stored block or field name may
/// hold a space, a script writes `_` in its place because an identifier cannot, and the comparison
/// replaces every `_` in the written name with a space and compares literally - nothing is
/// collapsed, so `a__b` is `a  b` and matches only a stored `a  b`.
///
/// The fold runs on the script side alone: a name read from the device is always shown as stored.
/// [foldScriptName] is the only comparison and [writeScriptName] the only place a space becomes
/// `_`, so the parser, the picker's list and the pre-write check cannot disagree. Two stored names
/// in one block that fold to one written name are an ambiguity ([ScriptNameClash]), refused where
/// the name is made rather than resolved to a guess.
library;

/// [written] with every `_` read as the space it stands for.
///
/// Literal and non-collapsing: `a__b` becomes `a  b`, which is not `a b`.
String foldScriptName(String written) => written.replaceAll('_', ' ');

/// [stored] as a script writes it: every space becomes `_`.
///
/// Its fold is the stored name's own key, so a name offered and a reference written reach the same
/// field: `foldScriptName(writeScriptName('Lux value')) == 'Lux value'`.
String writeScriptName(String stored) => stored.replaceAll(' ', '_');

/// Whether [name] can be written as a name component of a register address.
///
/// A component that starts with a numeral is an INDEX and anything else is a NAME (owner,
/// 2026-12-06): that is what makes the two routes of `@Block.Field` unambiguous, so a name may not
/// begin with a digit. The rule covers the block, the field and the key alike.
bool scriptAddressNameWritable(String name) =>
    name.isNotEmpty && !_startsWithDigit(name);

/// Whether [name] is a label the app made for an unnamed field or key of a walk: `Field 7`,
/// `Key 3`.
///
/// Such a label is not a name - "a field has a name or it has a number, never a name that is a
/// number in disguise" (owner, 2026-12-06) - so the script address language never resolves it:
/// `@LeftEye.Field_7` does not exist, and `@LeftEye.7` is how that field is written.
bool scriptNameIsSynthetic(String name) => _syntheticName.hasMatch(name);

final RegExp _syntheticName = RegExp(r'^(Field|Key) [0-9]+$');

/// A stored name that begins with a numeral, refused where names are loaded.
///
/// The script language cannot spell it - a component starting with a digit is an index - so the
/// setup has to rename it; resolving it as a number instead would be a silent reinterpretation.
class ScriptNameStartsWithDigit implements Exception {
  const ScriptNameStartsWithDigit(this.name, {this.where = 'the setup'});

  /// The offending stored name, as stored.
  final String name;

  /// What states the name, for the sentence.
  final String where;

  String get text =>
      'the stored name "$name" in $where begins with a numeral: a component of a register '
      'address that starts with a digit is an index, so the name cannot be written and must be '
      'renamed';

  @override
  String toString() => 'ScriptNameStartsWithDigit: $text';
}

bool _startsWithDigit(String name) {
  final code = name.codeUnitAt(0);
  return code >= 0x30 && code <= 0x39;
}

/// Two stored names a script cannot tell apart: one written name would stand for both.
///
/// Raised where the table is built (`scriptNameTable`), which is where the fix is easy: the names
/// are stated, and one of them is renamed on the device.
class ScriptNameClash implements Exception {
  const ScriptNameClash({
    required this.written,
    required this.first,
    required this.second,
  });

  /// The written name both stored names fold to.
  final String written;

  /// The first stored name, as stored.
  final String first;

  /// The second stored name, as stored.
  final String second;

  String get text =>
      'the stored names "$first" and "$second" both read as "$written" when every underscore '
      'stands for a space (Register.md, names of blocks and fields), so one written name would '
      'stand for two fields: "$second" is refused';

  @override
  String toString() => 'ScriptNameClash: $text';
}

/// One stored name and what the script side resolves it to.
///
/// [block] and [field] are the names exactly as the Register stores them, spaces included; they
/// are never rewritten here, only written out for a script.
class ScriptNameEntry<T> {
  const ScriptNameEntry({
    required this.block,
    required this.field,
    required this.value,
  });

  /// The block's stored name.
  final String block;

  /// The field's stored name.
  final String field;

  /// What a written name resolves to: a `ScriptFieldBinding` for the compile, a `FieldSelection`
  /// for the picker.
  final T value;

  /// Both stored names as one: `Block.Field`, spaces included.
  String get stored => '$block.$field';
}

/// The `Block.Field` table the script side resolves against.
///
/// One entry per stored field, keyed by the name a script writes ([writeScriptName]); the parser's
/// resolution, the picker's list and the pre-write check all take their key from here, so they
/// cannot disagree. A block holding two names that fold alike is refused HERE, naming both stored
/// names: a map keyed by the written name cannot hold them both, and a script could not say which
/// one it meant.
Map<String, T> scriptNameTable<T>(Iterable<ScriptNameEntry<T>> entries) {
  final out = <String, T>{};
  final source = <String, String>{};
  for (final entry in entries) {
    // A name never begins with a numeral: a component of an address that does is an index, so the
    // stored name has to be renamed before a script can write it (owner, 2026-12-06).
    for (final name in [entry.block, entry.field]) {
      if (name.isNotEmpty && !scriptAddressNameWritable(name)) {
        throw ScriptNameStartsWithDigit(name);
      }
    }
    final key = writeScriptName(entry.stored);
    final first = source[key];
    if (first != null) {
      throw ScriptNameClash(written: key, first: first, second: entry.stored);
    }
    source[key] = entry.stored;
    out[key] = entry.value;
  }
  return out;
}
