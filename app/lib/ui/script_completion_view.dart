/// The pane under the script field: what may be written at the caret, and what the line would
/// rather say.
///
/// Two lists, one surface, and the difference the card draws is visible in it:
///
///  * a completion is a chip - tapping it **inserts** an item over the partial word
///    ([insertCompletion]);
///  * a correction is a row with its reason in plain words, and a button only when there is a
///    rewrite to make ([applyCorrection]). A correction with no replacement is a refusal with a
///    bound, and the row says so instead of offering a button.
///
/// [insertCompletion] and [applyCorrection] are pure functions of a [TextEditingValue], so the
/// rule "the insertion replaces the partial word only" is a test, not a promise: the value they
/// return differs from the one they were given over the completion's own range and nowhere else,
/// and the caret lands after the inserted text.
library;

import 'package:material_ui/material_ui.dart';

import '../core/script_completion.dart';
import '../core/script_correction.dart';
import 'theme.dart';

/// What accepting [item] writes into [value].
///
/// The range comes from [completion] (the partial word, or an empty range at the caret), so the
/// rest of the line is untouched: the returned text is the old text with exactly that range
/// replaced.
TextEditingValue insertCompletion(
  TextEditingValue value,
  ScriptCompletionResult completion,
  ScriptCompletionItem item,
) {
  final text = value.text;
  final start = completion.start.clamp(0, text.length);
  final end = completion.end.clamp(start, text.length);
  final written = text.replaceRange(start, end, item.label);
  return TextEditingValue(
    text: written,
    selection: TextSelection.collapsed(offset: start + item.label.length),
  );
}

/// What applying [correction] writes into [value]: its one token replaced, or the value unchanged
/// when the correction has nothing to rewrite.
TextEditingValue applyCorrection(
  TextEditingValue value,
  ScriptCorrection correction,
) {
  final replacement = correction.replacement;
  if (replacement == null) return value;
  final text = value.text;
  final start = correction.start.clamp(0, text.length);
  final end = correction.end.clamp(start, text.length);
  final written = text.replaceRange(start, end, replacement);
  return TextEditingValue(
    text: written,
    selection: TextSelection.collapsed(offset: start + replacement.length),
  );
}

/// One row of the pane: a chip per completion item, and one line per correction with its reason.
///
/// A [Wrap] carries the chips and the correction rows, so the pane folds into as many lines as the
/// width it is given needs - a phone held upright and the same device on its side lay it out
/// differently without a second widget.
class ScriptCompletionView extends StatelessWidget {
  const ScriptCompletionView({
    super.key,
    required this.completion,
    this.corrections = const [],
    this.onAccept,
    this.onApply,
  });

  /// What may be written at the caret, or null when the caret has no place worth a list.
  final ScriptCompletionResult? completion;

  /// The corrections for the caret's line, in source order.
  final List<ScriptCorrection> corrections;

  final ValueChanged<ScriptCompletionItem>? onAccept;
  final ValueChanged<ScriptCorrection>? onApply;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final result = completion;
    final items = result?.items ?? const <ScriptCompletionItem>[];
    if (items.isEmpty && corrections.isEmpty) {
      if (result?.note == null) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.only(top: Spacing.sm),
        child: Text(
          _noteText(result!.note!),
          style: theme.textTheme.bodySmall?.copyWith(color: kTextSecondary),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: Spacing.sm),
          child: Text(
            _siteText(result?.site),
            style: theme.textTheme.bodySmall?.copyWith(
              color: kTextSecondary,
              fontFamily: 'monospace',
            ),
          ),
        ),
        if (items.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: Spacing.xs),
            child: Wrap(
              spacing: Spacing.sm,
              runSpacing: Spacing.xs,
              children: [
                for (final item in items)
                  ActionChip(
                    label: Text(item.label),
                    tooltip: item.detail.isEmpty ? null : item.detail,
                    onPressed: onAccept == null ? null : () => onAccept!(item),
                  ),
              ],
            ),
          ),
        for (final correction in corrections)
          Padding(
            padding: const EdgeInsets.only(top: Spacing.sm),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  correction.applies ? Icons.build_outlined : Icons.block,
                  size: IconSize.sm,
                  color: correction.applies ? kWarning : kError,
                ),
                const SizedBox(width: Spacing.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${correction.name} (line ${correction.line})',
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          color: kTextSecondary,
                        ),
                      ),
                      Text(
                        correction.reason,
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                if (correction.applies && onApply != null)
                  TextButton(
                    onPressed: () => onApply!(correction),
                    child: Text('Use `${correction.replacement}`'),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  /// The pane's name for the site, in the reader's words.
  static String _siteText(ScriptCompletionSite? site) => switch (site) {
    ScriptCompletionSite.type => 'a declaration\'s type',
    ScriptCompletionSite.value => 'an expression',
    ScriptCompletionSite.condition => 'a condition, which is a bool',
    ScriptCompletionSite.member => 'a member of the value before the dot',
    ScriptCompletionSite.operator => 'a binary operator',
    ScriptCompletionSite.subscript => 'an index of this value',
    ScriptCompletionSite.registerBlock => 'a block of the setup',
    ScriptCompletionSite.registerField => 'a field of the block before the dot',
    ScriptCompletionSite.renderWord =>
      'a render instruction\'s operand word (three numbers)',
    ScriptCompletionSite.aliasField => 'the field a `:=` links',
    ScriptCompletionSite.library || null => 'a library path',
    ScriptCompletionSite.comment || ScriptCompletionSite.literal =>
      'nothing: the caret is in a comment or a literal',
    ScriptCompletionSite.none => 'nothing here',
  };

  /// A note's sentence, so the pane never shows a code where a reader is looking.
  static String _noteText(String note) => switch (note) {
    ScriptCompletionNotes.inComment =>
      'No completion inside a comment: the rest of a `//` line is text for a reader.',
    ScriptCompletionNotes.inLiteral =>
      'No completion inside a number: a literal is written, not suggested.',
    ScriptCompletionNotes.noLibrary =>
      'A constant file and a function library are outside the language for now, so there is no '
          'library path to offer.',
    ScriptCompletionNotes.noSetup =>
      'The setup carries no block list, so no block or field can be offered without inventing '
          'one the device does not have.',
    ScriptCompletionNotes.renderWord =>
      'A render word is `@r<index>.<handle>.<word>` - three numbers naming a render instruction\'s '
          'operand word. `@r<number>` is that address\'s head, never a block name, so no block is '
          'offered here.',
    ScriptCompletionNotes.unknownSubject =>
      'The value before the dot has no type the setup states, so no member is legal to suggest.',
    ScriptCompletionNotes.noMember =>
      'This value has no member: the member list is size, sum, dot, rows, cols, floor, ceil and '
          'round, and none of them acts on it.',
    _ => note,
  };
}
