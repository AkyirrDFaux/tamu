/// The script editor's symbolic view: the document's statements as rows, over the text they are
/// a projection of.
///
/// Every row comes from `ScriptSymbolicDocument` - the parsed tree of the text in the pane below -
/// and every control turns a choice into the smallest text edit that expresses it
/// (`core/script_symbolic.dart`). Nothing here holds a script of its own: [onApplied] hands the
/// edit to the page, which writes it into the pane's controller, and the next build projects the
/// re-parsed text again. Consequences the card asks for:
///
///  * **no "apply" button.** A control that can be said applies at once; two views, one document.
///  * **refuse what cannot be said.** A row that is the only one in its block keeps its delete
///    button disabled with the reason in the tooltip, and the insert dialog shows the parser's own
///    sentence and keeps Confirm off until the line is a statement. Nothing is edited silently.
///  * **the text is never reformatted here.** A row shows the printer's line for its node; the edit
///    it produces is a range replacement in the document, so indentation, alignment and comments
///    outside that range are untouched.
library;

import 'package:material_ui/material_ui.dart';

import '../core/script_symbolic.dart';
import 'dialogs.dart';
import 'theme.dart';

/// The rows of the document, with one control per editable part.
///
/// The list scrolls inside [maxHeight] so the page keeps its own scroll and the view fits a
/// screen held either way up; [scrollController] is the page's, so the position survives a rebuild
/// after an edit and a switch between the views.
class ScriptSymbolicView extends StatelessWidget {
  const ScriptSymbolicView({
    super.key,
    required this.document,
    required this.onApplied,
    this.fieldChoices = const [],
    this.onSelectRow,
    this.scrollController,
    this.maxHeight = 300,
    this.enabled = true,
  });

  /// The document's symbolic projection: the rows, their atoms, and the parse they came from.
  final ScriptSymbolicDocument document;

  /// Called with the edit a control produced, once it is known to parse.
  final ValueChanged<ScriptTextEdit> onApplied;

  /// The field names a reader may choose besides the ones the document already writes, as the
  /// language spells them after the `@` (`Display.Frame`, `12.2`).
  final List<String> fieldChoices;

  /// Called when a row is tapped: the page puts the caret on the row's first line.
  final ValueChanged<ScriptSymbolicRow>? onSelectRow;

  /// The scroll position, owned by the page so it survives a rebuild and a view switch.
  final ScrollController? scrollController;

  /// The tallest the row list may grow before it scrolls.
  final double maxHeight;

  /// Whether the controls are usable; the page turns them off while a write is in flight.
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (!document.ok) {
      // Rule: a control that cannot be said is disabled WITH its reason. A text that does not
      // parse has no tree to project, so the whole view is off and says why.
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Icon(Icons.account_tree_outlined, size: IconSize.sm, color: kWarning),
            const SizedBox(width: Spacing.sm),
            Expanded(
              child: Text(
                'The symbolic view is off: the text does not parse, so there is no tree to '
                'edit. ${document.refusal}',
                style: theme.textTheme.bodySmall?.copyWith(color: kWarning),
              ),
            ),
          ],
        ),
      );
    }
    if (document.rows.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
        child: Text(
          'The document holds no declaration or statement yet, so there is no row to edit.',
          style: theme.textTheme.bodySmall,
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'The rows are the parsed statements. Each control rewrites the text below; every other '
          'byte of the document stays as it is.',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: Spacing.sm),
        Container(
          constraints: BoxConstraints(
            maxHeight: maxHeight,
            // The row list keeps its own scroll: a wide screen does not stretch a line the
            // reader has to scan across.
            minHeight: 72,
          ),
          decoration: BoxDecoration(
            color: kSurface,
            borderRadius: BorderRadius.circular(Radii.md),
            border: Border.all(color: kLine),
          ),
          child: Scrollbar(
            child: ListView.builder(
              controller: scrollController,
              shrinkWrap: true,
              primary: scrollController == null,
              padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
              itemCount: document.rows.length,
              itemBuilder: (context, index) => _row(context, document.rows[index]),
            ),
          ),
        ),
      ],
    );
  }

  Widget _row(BuildContext context, ScriptSymbolicRow row) {
    final theme = Theme.of(context);
    final atoms = document.atomsIn(row);
    final first = row.indexInBlock == 0;
    final last = row.indexInBlock >= row.blockSize - 1;
    final alone = row.parent != null && row.blockSize == 1;
    return InkWell(
      onTap: onSelectRow == null ? null : () => onSelectRow!(row),
      child: Padding(
        padding: EdgeInsets.only(
          left: Spacing.md + row.depth * Spacing.lg,
          right: Spacing.sm,
          top: Spacing.xs,
          bottom: Spacing.xs,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _kindChip(context, row),
                const SizedBox(width: Spacing.sm),
                Expanded(
                  child: Text(
                    row.label,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                      color: kTextPrimary,
                    ),
                  ),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 30,
                    height: 30,
                  ),
                  padding: EdgeInsets.zero,
                  tooltip: 'Insert a statement after this row',
                  icon: const Icon(Icons.add, size: IconSize.sm, color: kOrange),
                  onPressed: enabled ? () => _insert(context, row) : null,
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 30,
                    height: 30,
                  ),
                  padding: EdgeInsets.zero,
                  tooltip: first
                      ? 'The first row of its block has no row above it to trade places with'
                      : 'Move this row up, one place',
                  icon: const Icon(Icons.arrow_upward, size: IconSize.sm),
                  onPressed: enabled && !first ? () => _move(context, row, -1) : null,
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 30,
                    height: 30,
                  ),
                  padding: EdgeInsets.zero,
                  tooltip: last
                      ? 'The last row of its block has no row below it to trade places with'
                      : 'Move this row down, one place',
                  icon: const Icon(Icons.arrow_downward, size: IconSize.sm),
                  onPressed: enabled && !last ? () => _move(context, row, 1) : null,
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 30,
                    height: 30,
                  ),
                  padding: EdgeInsets.zero,
                  tooltip: alone
                      ? 'Deleting this row would leave its block with no statement, which the '
                            'language refuses: every block holds at least one'
                      : 'Delete this row and the lines it owns',
                  icon: Icon(
                    Icons.delete_outline,
                    size: IconSize.sm,
                    color: alone ? kTextDisabled : kError,
                  ),
                  onPressed: enabled && !alone ? () => _delete(context, row) : null,
                ),
              ],
            ),
            if (atoms.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 2, top: 2),
                child: Wrap(
                  spacing: Spacing.xs,
                  runSpacing: Spacing.xs,
                  children: [
                    for (final atom in atoms)
                      atom.kind == ScriptSymbolicAtomKind.literal
                          ? _chip(
                              context,
                              icon: Icons.numbers,
                              text: atom.text,
                              tooltip: 'Edit this literal',
                              onTap: enabled ? () => _literal(context, atom) : null,
                            )
                          : _chip(
                              context,
                              icon: Icons.link,
                              text: atom.text,
                              tooltip: 'Choose the field this name links',
                              onTap: enabled ? () => _field(context, atom) : null,
                            ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _kindChip(BuildContext context, ScriptSymbolicRow row) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: Spacing.xs, vertical: 1),
      decoration: BoxDecoration(
        color: kSurfaceAlt,
        borderRadius: Radii.tag,
        border: Border.all(color: kLine),
      ),
      child: Text(
        row.kind.label,
        style: Theme.of(
          context,
        ).textTheme.labelSmall?.copyWith(color: kOrange, fontSize: 10),
      ),
    );
  }

  Widget _chip(
    BuildContext context, {
    required IconData icon,
    required String text,
    required String tooltip,
    required VoidCallback? onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: Radii.tag,
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.xs,
            vertical: 1,
          ),
          decoration: BoxDecoration(
            borderRadius: Radii.tag,
            border: Border.all(
              color: onTap == null ? kTextDisabled : kSymInput,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 11,
                color: onTap == null ? kTextDisabled : kSymInput,
              ),
              const SizedBox(width: 2),
              Text(
                text,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                  color: onTap == null ? kTextDisabled : kSymInput,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // -------------------------------------------------------------------------------------------
  // The controls
  // -------------------------------------------------------------------------------------------

  Future<void> _literal(BuildContext context, ScriptSymbolicAtom atom) async {
    final controller = TextEditingController(text: atom.text);
    final written = await showTamuDialog<String>(
      context,
      title: 'Literal ${atom.text}',
      body: TextField(
        controller: controller,
        autofocus: true,
        style: const TextStyle(fontFamily: 'monospace'),
        decoration: InputDecoration(
          labelText: 'The literal as the language writes it',
          helperText: atom.literalKind == null
              ? null
              : 'A ${atom.literalKind!.name} literal: only its own characters change.',
        ),
        onSubmitted: (value) => Navigator.pop(context, value),
      ),
      actions: tamuDialogActions(
        onCancel: () => Navigator.pop(context),
        onConfirm: () => Navigator.pop(context, controller.text),
      ),
    );
    if (written == null || !context.mounted) return;
    _settle(
      context,
      symbolicSetLiteral(document, atom, written),
      'The literal cannot be written',
    );
  }

  Future<void> _field(BuildContext context, ScriptSymbolicAtom atom) async {
    final current = atom.text.startsWith('@') ? atom.text.substring(1) : atom.text;
    final controller = TextEditingController(text: current);
    // The choices the document already writes, plus the device's own field names when the page
    // knows them. The reader can still type a name the list does not hold.
    final choices = <String>{
      for (final other in document.atoms)
        if (other.field != null && other.text.startsWith('@')) other.text.substring(1),
      ...fieldChoices,
    }..removeWhere((choice) => choice == current);
    final written = await showTamuDialog<String>(
      context,
      title: 'Field ${atom.text}',
      maxWidth: 440,
      body: StatefulBuilder(
        builder: (context, setLocal) => SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: controller,
                autofocus: true,
                style: const TextStyle(fontFamily: 'monospace'),
                decoration: const InputDecoration(
                  labelText: 'Block.Field or 12.2',
                  helperText: 'The name after the @; the @ stays where it is.',
                ),
              ),
              if (choices.isNotEmpty) ...[
                const SizedBox(height: Spacing.md),
                Text(
                  'Fields this document and the device name',
                  style: Theme.of(context).textTheme.labelSmall,
                ),
                const SizedBox(height: Spacing.xs),
                Wrap(
                  spacing: Spacing.xs,
                  runSpacing: Spacing.xs,
                  children: [
                    for (final choice in choices)
                      ActionChip(
                        label: Text(choice, style: const TextStyle(fontFamily: 'monospace')),
                        onPressed: () {
                          controller.text = choice;
                          setLocal(() {});
                        },
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      actions: tamuDialogActions(
        onCancel: () => Navigator.pop(context),
        onConfirm: () => Navigator.pop(context, controller.text),
      ),
    );
    if (written == null || !context.mounted) return;
    _settle(
      context,
      symbolicSetField(document, atom, written),
      'The field cannot be written',
    );
  }

  Future<void> _insert(BuildContext context, ScriptSymbolicRow row) async {
    final controller = TextEditingController();
    // One StatefulBuilder wraps the whole dialog (body and actions), so the Confirm button and
    // the reason under the field are recomputed from the same edit on every keystroke. The
    // refusal is shown while the reader types and Confirm stays off until the line is a statement
    // of this block: the reason is never a surprise after a silent write.
    final written = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) {
          final result = symbolicInsertAfter(document, row, controller.text);
          final empty = controller.text.trim().isEmpty;
          final reason = empty
              ? 'A statement line, without indentation: the document\'s own indent is added.'
              : result.refusal ??
                    'One line at the row\'s own indent, after its whole block.';
          return TamuDialog(
            title: 'Insert a statement',
            maxWidth: 460,
            body: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: controller,
                    autofocus: true,
                    maxLines: null,
                    style: const TextStyle(fontFamily: 'monospace'),
                    decoration: const InputDecoration(
                      labelText: 'After this row',
                      hintText: 'level = level + 1',
                    ),
                    onChanged: (_) => setLocal(() {}),
                  ),
                  const SizedBox(height: Spacing.sm),
                  Text(
                    reason,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: empty || result.ok ? kTextMuted : kError,
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: result.ok
                    ? () => Navigator.pop(context, controller.text)
                    : null,
                child: const Text('Insert'),
              ),
            ],
          );
        },
      ),
    );
    if (written == null || !context.mounted) return;
    _settle(
      context,
      symbolicInsertAfter(document, row, written),
      'The statement cannot be inserted',
    );
  }

  void _delete(BuildContext context, ScriptSymbolicRow row) {
    _settle(
      context,
      symbolicDeleteRow(document, row),
      'The row cannot be deleted',
    );
  }

  void _move(BuildContext context, ScriptSymbolicRow row, int delta) {
    _settle(
      context,
      symbolicMoveRow(document, row, delta),
      'The row cannot move',
    );
  }

  /// Applies the edit, or shows the refusal in the control's own words.
  void _settle(
    BuildContext context,
    ScriptSymbolicResult result,
    String title,
  ) {
    final edit = result.edit;
    if (edit != null) {
      onApplied(edit);
      return;
    }
    showTamuDialog<void>(
      context,
      title: title,
      body: Text(result.refusal ?? 'The edit was refused.'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('OK'),
        ),
      ],
    );
  }
}
