/// The text a stored body was recovered as - or the refusal that stopped the recovery.
///
/// A script this phone holds no source for is shown from its own bytes. Two different things can
/// be shown, and this widget draws exactly one of them and says which it is:
///
///  * **Recovered source** - `core/script_decompiler.dart`'s reverse interpreter read the
///    instruction stream back as the language. The text is offered only when recompiling it
///    reproduces the body byte for byte, so it is the program, not a guess.
///  * **Structural fallback** - the language cannot state this body, and the refusal says why.
///    `ScriptReadable` in [ScriptReadableMode.structural] is then the fallback: the instructions'
///    own shape with placeholder names (`c0`, `block6.f0`), drawn BELOW the refusal so it can
///    never be mistaken for a source document.
///
/// Neither is editable. The text is a read-only block, and the editor still needs a real source
/// record for that (`ScriptSourceStore`).
///
/// **Two layouts, one API.** A recovered document is drawn in the width it is given; a statement
/// wraps rather than clipping. The structural fallback keeps `ScriptReadableView`'s own rule (a
/// gutter beside the text when its row fits, above it when it does not). `360x640` and `800x360`
/// are the measurements that check both, not the decision.
library;

import 'package:material_ui/material_ui.dart';

import '../core/script_decompiler.dart' show ScriptDecompile;
import '../core/script_readable.dart';
import '../core/script_source_store.dart';
import 'script_readable_view.dart';
import 'theme.dart';
import 'viewer_kit.dart';

/// The reverse interpreter's text for [body], or its refusal and the structural fallback.
class ScriptRecoveredSourceView extends StatelessWidget {
  const ScriptRecoveredSourceView({
    super.key,
    required this.body,
    this.faultInstruction,
    this.faultLabel,
  });

  /// The body as the device served it, with its decompile verdict.
  final StoredScriptBody body;

  /// The instruction index a fault names, carried through to the fallback's raw table.
  final int? faultInstruction;

  /// The fault's decoded name, shown with [faultInstruction].
  final String? faultLabel;

  @override
  Widget build(BuildContext context) {
    final decompile = body.decompiled;
    return decompile.offered
        ? _recovered(context, decompile)
        : _fallback(context, decompile);
  }

  /// The body read back as the language: the text, and the door that reproduced it.
  Widget _recovered(BuildContext context, ScriptDecompile decompile) {
    final theme = Theme.of(context);
    final text = decompile.text!;
    final lines = '\n'.allMatches(text).length + 1;
    return Column(
      key: const ValueKey('body-recovered-source'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TamuChipRow(
          chips: [
            const TamuChip('Recovered source', tone: ChipTone.accent),
            TamuChip('$lines lines'),
            TamuChip('${decompile.bodyLength} B'),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: Spacing.xs),
          child: Text(
            'This body was recovered from its own instructions by the reverse interpreter, not '
            'reconstructed as a shape: recompiling this text reproduces the stored body byte for '
            'byte (${decompile.reproducedBy!.label}, sha256 ${decompile.bodySha256}). It is the '
            'program the device runs, and it is still read-only - editing needs a source record '
            'this phone does not hold.',
            style: theme.textTheme.bodySmall,
          ),
        ),
        const SizedBox(height: Spacing.sm),
        Container(
          key: const ValueKey('body-recovered-text'),
          width: double.infinity,
          padding: Insets.cardBody,
          decoration: BoxDecoration(
            color: kSubtleTint,
            borderRadius: Radii.card,
            border: Border.all(color: kLine),
          ),
          child: SelectableText(
            text,
            style: theme.textTheme.bodySmall?.copyWith(
              fontFamily: 'monospace',
              color: kTextPrimary,
            ),
          ),
        ),
      ],
    );
  }

  /// The decompiler refused: the refusal is stated where the text would be, and the structural
  /// rows follow as the named fallback.
  Widget _fallback(BuildContext context, ScriptDecompile decompile) {
    final theme = Theme.of(context);
    final refusal = decompile.refusal!;
    return Column(
      key: const ValueKey('body-structural-fallback'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TamuChipRow(
          chips: [
            const TamuChip('Structural fallback', tone: ChipTone.warning),
            TamuChip('${body.readable.lines.length} rows'),
            TamuChip('${decompile.bodyLength} B'),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: Spacing.xs),
          child: Text(
            'The reverse interpreter did not offer a text for this body. The rows below are the '
            'structural fallback - the instructions\' own shape with placeholder names - and they '
            'are not a source document: a script with no text stays read-only.',
            style: theme.textTheme.bodySmall,
          ),
        ),
        Container(
          key: const ValueKey('body-recovery-refusal'),
          margin: const EdgeInsets.only(top: Spacing.sm),
          padding: Insets.cardBody,
          decoration: BoxDecoration(
            color: kSubtleTint,
            borderRadius: Radii.card,
            border: Border.all(color: kWarning),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MonoText(refusal.name, tone: kWarning),
              const SizedBox(height: Spacing.xs),
              Text(
                refusal.message,
                style: theme.textTheme.bodySmall?.copyWith(color: kTextPrimary),
              ),
            ],
          ),
        ),
        const SizedBox(height: Spacing.sm),
        ScriptReadableView(
          key: const ValueKey('body-only-readable'),
          image: body.image,
          readable: body.readable,
          faultInstruction: faultInstruction,
          faultLabel: faultLabel,
        ),
      ],
    );
  }
}
