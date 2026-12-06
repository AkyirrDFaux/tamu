/// Keyed dictionary support for the LED display render block
/// (Docs/Modules and blocks/LED display.md).
///
/// A render block is a dynamic block whose fields are keyed dictionaries:
/// Geometry fields (type 0x1001) build the alpha mask, Texture fields (0x1002) fill it.
/// Each field's value is a sequence of keyed entries:
///   Field&Key(16) + ValueInfo (type, size, flags) + value (padded to a multiple of 4).
library;

import 'dart:typed_data';

import 'block_registry.dart' show FieldInfo;
import 'name_fold.dart';
import 'types.dart';

/// The dictionary markers' codes, `0x1000 | n` (owner, 2026-12-06). They moved from 0x100-0x102
/// because the shape-in-the-type encoding gives `0x01xx`/`0x02xx` to the containers and the whole
/// 16-bit code is now the value's type - a 10-bit mask would have folded 0x1001 into 0x001.
const int geometryDictType = 0x1001;
const int textureDictType = 0x1002;

bool isRenderDictType(int type) =>
    type == geometryDictType || type == textureDictType;

/// The current code for a dictionary marker read from an OLDER image (`0x101`/`0x102`), or null
/// when [type] is not one.
///
/// The firmware card's decision is "rewrite once, no alias": the device has no legacy dictionary
/// code path, so the APP turns an old marker into the new code when it reads it, and the next save
/// writes the new form (`migrateLegacyValue` in `types.dart` does the same for a whole row).
int? migratedRenderDictType(int type) => switch (type) {
  0x101 => geometryDictType,
  0x102 => textureDictType,
  _ => null,
};

class KeyedEntry {
  final int key;
  final ValueInfo meta;
  final List<int> value;

  KeyedEntry({required this.key, required this.meta, required this.value});
}

/// Parses a keyed-dictionary field value into its entries; null when malformed.
/// Entry: `Field&Key(16) + ValueInfo(32) + value` (4-byte aligned) - the doc's table entry
/// shape (the MemoryOffset is implicit here).
List<KeyedEntry>? parseKeyedDict(List<int> fieldValue) {
  if (fieldValue.isEmpty) return <KeyedEntry>[];
  final entries = <KeyedEntry>[];
  var offset = 0;
  while (offset + 6 <= fieldValue.length) {
    final key = fieldValue[offset + 1]; // Field&Key = (field << 8) | key
    final meta = ValueInfo.fromBytes(fieldValue, offset + 2, key);
    if (offset + 6 + meta.size > fieldValue.length) return null; // truncated
    entries.add(
      KeyedEntry(
        key: key,
        meta: meta,
        value: fieldValue.sublist(offset + 6, offset + 6 + meta.size),
      ),
    );
    final aligned = align4(6 + meta.size);
    offset += aligned;
  }
  return entries;
}

/// Serializes keyed entries back into a field value (4-byte entry alignment,
/// matching the firmware's keyed-entry walker).
List<int> buildKeyedDict(List<KeyedEntry> entries) {
  final out = BytesBuilder();
  for (final e in entries) {
    out.add([
      0,
      e.key & 0xFF,
    ]); // Field&Key (the field is the dict field, implicit here)
    out.add(e.meta.toBytes());
    out.add(e.value);
    final aligned = align4(6 + e.value.length);
    final pad = aligned - 6 - e.value.length;
    if (pad > 0) out.add(List<int>.filled(pad, 0));
  }
  return out.toBytes();
}

const List<String> _geometryKeys = [
  'Dictionary', // 0 (reserved marker)
  'Shape', // 1
  'Operation', // 2
  'Position', // 3 (Matrix 2x3)
  'Size', // 4 (Vector2 / Number)
  'Fade', // 5 (Number, px)
  'Alpha', // 6 (Number, 0..1)
  'Rounding', // 7 (Number, px)
  'Angles', // 8
  'Point Number', // 9
  'Point Coordinates', // 10
  'Noise Seed', // 11
];

const List<String> _textureKeys = [
  'Dictionary', // 0 (reserved marker)
  'Type', // 1
  'Position', // 2 (Matrix 2x3)
  'Size', // 3
  'Colour 1', // 4 (RGBA)
  'Colour 2', // 5 (RGBA)
  'Colour 3', // 6 (RGBA)
  'Amount', // 7 (Number)
];

String renderDictKeyName(int type, int key) {
  final names = (migratedRenderDictType(type) ?? type) == geometryDictType
      ? _geometryKeys
      : _textureKeys;
  return key >= 0 && key < names.length ? names[key] : 'Key $key';
}

/// The dictionary [type]'s key names, in key order, or null when [type] is not a dictionary.
///
/// This is the TABLE [renderDictKeyName] indexes: a name the dictionary has is one of these, and a
/// name it does not have is not in the list at all - which is what makes a typo visible instead of
/// reading as key 0.
List<String>? renderDictKeyNames(int type) =>
    switch (migratedRenderDictType(type) ?? type) {
      geometryDictType => _geometryKeys,
      textureDictType => _textureKeys,
      _ => null,
    };

/// The key index a script's written [name] states, or null when the dictionary [type] has no such
/// key.
///
/// `name` is the script's own spelling, so it is folded with [foldScriptName] first: every `_`
/// stands for the space the stored name holds (`Colour_1` is `Colour 1`), exactly as `Block.Field`
/// is compared (`Script Language.md:100`). The lookup is on the NAMES the dictionary declares - the
/// index is an implementation detail of the dict, the name is the contract - so a key that moves
/// keeps its name.
int? renderDictKeyIndexOf(int type, String name) {
  final names = renderDictKeyNames(type);
  if (names == null) return null;
  final written = foldScriptName(name);
  for (var k = 0; k < names.length; k++) {
    if (names[k] == written) return k;
  }
  return null;
}

const Map<int, String> renderOperations = {
  0: 'Replace',
  1: 'Add',
  2: 'Cut',
  3: 'Intersect',
  4: 'XOR',
};

const Map<int, String> renderShapes = {
  0: 'None',
  1: 'Fill',
  2: 'HalfFill',
  3: 'Square',
  4: 'Rectangle',
  5: 'Trapezoid',
  6: 'Circle',
  7: 'Ellipse',
  8: 'Double Parabola',
  9: 'Triangle',
  10: 'Polygon',
  11: 'Star',
  12: 'Mesh',
  13: 'Noise',
};

const Map<int, String> renderTextures = {
  0: 'None',
  1: 'Fill',
  2: 'Gradient Linear',
  3: 'Gradient Circular',
  4: 'Invert Colour',
  5: 'Hue Shift',
  6: 'Contrast',
  7: 'Brightness',
  // Reserved after the effects so their values stay put (matches Render.h Textures2D);
  // the stage is not implemented yet.
  8: 'Bitmap',
};

/// Geometry dict keys that are meaningful for a given shape value (the Shape enum
/// at key 1). Irrelevant keys are ignored by the renderer; the editor hides them.
Set<int> geometryKeysForShape(int shape) {
  final base = <int>{1, 2, 3, 6}; // Shape, Operation, Position, Alpha
  switch (shape) {
    case 1: // Fill
      return base;
    case 2: // HalfFill
      return {...base, 5}; // Fade
    case 3: // Square
    case 4: // Rectangle
      return {...base, 4, 5, 7}; // Size, Fade, Rounding
    case 5: // Trapezoid
      return {...base, 4, 5, 7, 8}; // Size, Fade, Rounding, Angles
    case 6: // Circle
    case 7: // Ellipse
    case 8: // DoubleParabola
      return {...base, 4, 5}; // Size, Fade
    case 9: // Triangle (equilateral / isosceles)
      return {...base, 4, 5, 8}; // Size, Fade, Angles
    case 10: // Polygon
      return {...base, 4, 5, 9}; // Size, Fade, PointNumber
    case 11: // Star
      return {...base, 4, 5, 8, 9}; // Size, Fade, Angles, PointNumber
    case 13: // Noise
      return {...base, 4, 11}; // Size (scale), NoiseSeed
    default:
      return base;
  }
}

/// Texture dict keys that are meaningful for a given texture/effect type (key 1).
Set<int> textureKeysForType(int type) {
  final base = <int>{1}; // Type
  switch (type) {
    case 1: // Fill
      return {...base, 4}; // Colour1
    case 2: // GradientLinear
    case 3: // GradientCircular
      return {...base, 2, 3, 4, 5}; // Position, Size, Colour1, Colour2
    case 5: // HueShift
    case 6: // Contrast
    case 7: // Brightness
      return {...base, 7}; // Amount
    default:
      return base; // InvertColour (4) has no extra keys
  }
}

/// Field metadata for a dict key, so the value editor shows labels/ranges. The
/// Position keys (2x3 affine) open the transformation editor.
FieldInfo renderKeyFieldInfo(int type, int key) {
  final resolved = migratedRenderDictType(type) ?? type;
  final name = renderDictKeyName(resolved, key);
  final isPosition =
      (resolved == geometryDictType && key == 3) ||
      (resolved == textureDictType && key == 2);
  Map<int, String>? enums;
  if (resolved == geometryDictType) {
    if (key == 2) enums = renderOperations;
    if (key == 1) enums = renderShapes;
  } else {
    if (key == 1) enums = renderTextures;
  }
  return FieldInfo(name, enumValues: enums, transform: isPosition);
}
