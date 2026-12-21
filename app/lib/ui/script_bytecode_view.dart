/// The raw bytecode view of a script image (Docs/App/Service views/Script.md: the editor shows
/// the script's instructions; this is the byte level under them).
///
/// It renders what `core/script_disassembler.dart` decoded and decides nothing about the
/// encoding itself: one row per instruction with its index, byte offset, hex bytes, mnemonic,
/// parameter and the instruction table's note, a filter by category, and the count and size of
/// the image. An instruction a fault names is marked.
///
/// **Two layouts, one API.** The six columns need `wideMinWidth` of horizontal room; a portrait
/// screen does not have it, so the same rows are drawn one block per instruction (index/offset/
/// bytes, then mnemonic and parameter, then the note). The rule is structural - a row is used
/// when the row's own minimum width fits the width it is given, a block otherwise - and
/// `360x640` / `800x360` are the measurements that check it, not the decision.
library;

import 'package:material_ui/material_ui.dart';

import '../core/script_disassembler.dart';
import 'theme.dart';
import 'viewer_kit.dart';

/// How [ScriptBytecodeView] arranges its rows.
enum ScriptBytecodeLayout {
  /// One row per instruction, the six columns side by side.
  wide,

  /// One block per instruction: the index/offset/bytes line, the mnemonic and parameter, then
  /// the note under them.
  stacked,
}

/// The decoded instruction list of one image, as a table.
///
/// [image] is the file's bytes exactly as the device holds them (the caller reads the
/// `SCR_XXX` file; this widget never invents one). [faultInstruction] is the instruction index a
/// CID 3 fault names, when one is known, and [faultLabel] its decoded name.
///
/// The widget shrink-wraps and leaves the scrolling to its parent, so it belongs inside a page's
/// scroll view (the script editor's card list); [TamuPagedList] reveals [pageSize] rows at a
/// time, which is how a 2,000-instruction body stays cheap.
class ScriptBytecodeView extends StatefulWidget {
  const ScriptBytecodeView({
    super.key,
    required this.image,
    this.faultInstruction,
    this.faultLabel,
    this.layout,
    this.fieldLabels = const {},
  });

  /// The script file's bytes.
  final List<int> image;

  /// `@Block.Field` labels for the field operations, keyed by the parameter word each carries -
  /// the constant offset whose data word is the field's `BlockInfo`. Built from metadata the body
  /// hash has verified, so a table with no verified description simply passes nothing and prints
  /// the bare parameter. The table stays raw: the label is appended, never substituted.
  final Map<int, String> fieldLabels;

  /// The instruction index a fault names, or null when none is known.
  final int? faultInstruction;

  /// The fault's decoded name (e.g. `SCRIPT_ERR_BOUNDS`), shown with [faultInstruction].
  final String? faultLabel;

  /// Force one layout; null picks it from the width the view is given.
  final ScriptBytecodeLayout? layout;

  /// Rows revealed per step (a body can hold thousands of instructions).
  static const int pageSize = 50;

  /// The narrowest width a six-column row is drawn at.
  ///
  /// The fixed columns are 40 (index) + 64 (offset) + 88 (bytes) + 104 (mnemonic) + 132
  /// (parameter), five [Spacing.lg] gaps are 60, and a note column needs about 140 to wrap
  /// readably: 40 + 64 + 88 + 104 + 132 + 60 + 140 = 628, rounded to 640. It is the row's own
  /// requirement, not a device guess: an 800x360 landscape window clears it and a 360x640
  /// portrait one does not.
  static const double wideMinWidth = 640;

  /// The layout a view [width] logical pixels wide uses.
  static ScriptBytecodeLayout layoutFor(double width) => width >= wideMinWidth
      ? ScriptBytecodeLayout.wide
      : ScriptBytecodeLayout.stacked;

  @override
  State<ScriptBytecodeView> createState() => _ScriptBytecodeViewState();
}

class _ScriptBytecodeViewState extends State<ScriptBytecodeView> {
  ScriptDisassembly? _disassembly;
  ScriptImageRefused? _refused;

  /// The category the table is filtered to; null shows every row.
  ScriptInstructionCategory? _category;

  @override
  void initState() {
    super.initState();
    _decode();
  }

  @override
  void didUpdateWidget(ScriptBytecodeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.image, widget.image)) {
      _category = null;
      _decode();
    }
  }

  /// Decodes the image once per image. A refusal is a fact about the file and is shown as such;
  /// it is never rendered as an empty instruction list.
  void _decode() {
    try {
      _disassembly = ScriptDisassembler.disassemble(widget.image);
      _refused = null;
    } on ScriptImageRefused catch (refusal) {
      _disassembly = null;
      _refused = refusal;
    }
  }

  bool _isFault(int index) => widget.faultInstruction == index;

  /// The parameter as the table prints it: the decoder's own text, with the verified
  /// `@Block.Field` label appended when the row is a field operation the metadata names.
  String _parameterOf(ScriptInstruction r) {
    final label = widget.fieldLabels[r.parameterWord];
    if (label == null) return r.parameterText;
    if (!scriptFieldOpcodes.contains((r.opcodeWord >> 8) & 0xFF)) {
      return r.parameterText;
    }
    return '${r.parameterText} ($label)';
  }

  /// The ink of a mnemonic: the fault the device reported first, then a row this decoder could
  /// not make sense of.
  Color _ink(ScriptInstruction instruction) {
    if (_isFault(instruction.index)) return kError;
    if (instruction.problem != null) return kWarning;
    return kTextPrimary;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final layout =
            widget.layout ?? ScriptBytecodeView.layoutFor(constraints.maxWidth);
        final refused = _refused;
        if (refused != null) return _refusal(context, refused);
        final decoded = _disassembly;
        if (decoded == null) return const SizedBox.shrink();
        final rows = [
          for (final instruction in decoded.instructions)
            if (_category == null || instruction.category == _category)
              instruction,
        ];
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _summary(context, decoded),
            const SizedBox(height: Spacing.sm),
            _filter(context, decoded),
            if (widget.faultInstruction case final index?)
              Padding(
                padding: const EdgeInsets.only(top: Spacing.sm),
                child: TamuChip(
                  'Fault at instruction $index'
                  '${widget.faultLabel == null ? '' : ' · ${widget.faultLabel}'}',
                  tone: ChipTone.error,
                ),
              ),
            const SizedBox(height: Spacing.xs),
            if (rows.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: Spacing.md),
                child: Text(
                  _category == null
                      ? 'The image holds no instructions.'
                      : 'No ${_category!.label} instructions.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              )
            else if (layout == ScriptBytecodeLayout.wide)
              _wideTable(context, rows)
            else
              _stackedRows(context, rows),
          ],
        );
      },
    );
  }

  /// The image's facts: how many instructions, how big, and what the header declares.
  Widget _summary(BuildContext context, ScriptDisassembly decoded) {
    final theme = Theme.of(context);
    final header = decoded.header;
    final problems = decoded.problems.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TamuChipRow(
          chips: [
            TamuChip(
              '${decoded.instructions.length} instructions',
              tone: ChipTone.accent,
            ),
            TamuChip('${decoded.imageSize} B'),
            TamuChip('cells ${header.cellCount}'),
            TamuChip('data ${header.dataCount}'),
            if (header.functionCount > 0)
              TamuChip('functions ${header.functionCount}'),
            if (header.libraryCount > 0)
              TamuChip('libraries ${header.libraryCount}'),
            if (problems > 0)
              TamuChip(
                '$problems row problem${problems == 1 ? '' : 's'}',
                tone: ChipTone.warning,
              ),
          ],
        ),
        if (header.isFunctionLibrary)
          Padding(
            padding: const EdgeInsets.only(top: Spacing.xs),
            child: Text(
              'Function library, not a script: nothing here runs on its own.',
              style: theme.textTheme.bodySmall,
            ),
          ),
      ],
    );
  }

  /// One chip per category the image holds, plus `All`.
  Widget _filter(BuildContext context, ScriptDisassembly decoded) {
    final theme = Theme.of(context);
    final counts = decoded.categoryCounts;
    final categories = [
      for (final category in ScriptInstructionCategory.values)
        if ((counts[category] ?? 0) > 0) category,
    ];
    if (categories.length < 2) return const SizedBox.shrink();
    Widget chip(String label, ScriptInstructionCategory? category) =>
        ChoiceChip(
          label: Text(label),
          selected: _category == category,
          onSelected: (_) => setState(() => _category = category),
          backgroundColor: kSubtleTint,
          selectedColor: kAccentTint,
          side: const BorderSide(color: kLine),
          labelStyle: theme.textTheme.labelSmall,
          visualDensity: VisualDensity.compact,
          showCheckmark: false,
        );
    return Wrap(
      spacing: Spacing.sm,
      runSpacing: Spacing.xs,
      children: [
        chip('All ${decoded.instructions.length}', null),
        for (final category in categories)
          chip('${category.label} ${counts[category]}', category),
      ],
    );
  }

  /// The wide layout: the six columns of one instruction on one row.
  Widget _wideTable(BuildContext context, List<ScriptInstruction> rows) {
    final theme = Theme.of(context);
    return TamuTable<ScriptInstruction>(
      key: const ValueKey('bytecode-wide'),
      embedded: true,
      pageSize: ScriptBytecodeView.pageSize,
      initialRows: ScriptBytecodeView.pageSize,
      columns: [
        TamuColumn<ScriptInstruction>(
          label: '#',
          width: 40,
          text: (r) => '${r.index}',
          mono: true,
          muted: true,
        ),
        TamuColumn<ScriptInstruction>(
          label: 'Offset',
          width: 64,
          text: (r) => _offsetLabel(r.byteOffset),
          mono: true,
          muted: true,
        ),
        TamuColumn<ScriptInstruction>(
          label: 'Bytes',
          width: 88,
          text: (r) => r.rawHex,
          mono: true,
        ),
        TamuColumn<ScriptInstruction>(
          label: 'Mnemonic',
          width: 104,
          cell: (context, r) => MonoText(r.mnemonic, tone: _ink(r)),
        ),
        TamuColumn<ScriptInstruction>(
          label: 'Parameter',
          width: 132,
          cell: (context, r) => MonoText(
            _parameterOf(r),
            muted: true,
            overflow: TextOverflow.clip,
          ),
        ),
        TamuColumn<ScriptInstruction>(
          label: 'Note',
          flex: 3,
          cell: (context, r) => _note(theme, r),
        ),
      ],
      rows: rows,
      chips: widget.faultInstruction == null
          ? null
          : (context, r) => _isFault(r.index)
                ? const TamuChipRow(
                    chips: [TamuChip('fault', tone: ChipTone.error)],
                  )
                : const SizedBox.shrink(),
    );
  }

  /// The stacked layout: one block per instruction, for a screen too narrow for the columns.
  Widget _stackedRows(BuildContext context, List<ScriptInstruction> rows) {
    final theme = Theme.of(context);
    return TamuPagedList<ScriptInstruction>(
      key: const ValueKey('bytecode-stacked'),
      embedded: true,
      pageSize: ScriptBytecodeView.pageSize,
      initialCount: ScriptBytecodeView.pageSize,
      items: rows,
      itemBuilder: (context, r, _) => Container(
        key: ValueKey('bytecode-block-${r.index}'),
        padding: Insets.row,
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: kLine)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                MonoText('#${r.index}', muted: true),
                const SizedBox(width: Spacing.sm),
                MonoText(_offsetLabel(r.byteOffset), muted: true),
                const SizedBox(width: Spacing.sm),
                Expanded(child: MonoText(r.rawHex)),
                if (_isFault(r.index))
                  const TamuChip('fault', tone: ChipTone.error),
              ],
            ),
            const SizedBox(height: Spacing.xs),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                MonoText(r.mnemonic, tone: _ink(r)),
                if (_parameterOf(r).isNotEmpty) ...[
                  const SizedBox(width: Spacing.sm),
                  Expanded(child: MonoText(_parameterOf(r), muted: true)),
                ],
              ],
            ),
            if (_noteText(r).isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: Spacing.hairline),
                child: _note(theme, r),
              ),
          ],
        ),
      ),
    );
  }

  /// The note cell: the instruction table's meaning, and under it the problem this decoder found
  /// (an index past `CellCount`, a retired opcode) when there is one.
  Widget _note(ThemeData theme, ScriptInstruction instruction) {
    final info = instruction.info;
    final problem = instruction.problem;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _noteText(instruction),
          style: theme.textTheme.bodySmall?.copyWith(
            color: problem == null ? kTextMuted : kWarning,
          ),
        ),
        if (info != null)
          Text(
            'stack: ${info.stackEffect}',
            style: theme.textTheme.labelSmall?.copyWith(color: kTextDisabled),
          ),
        if (info == null && problem == null)
          Text(
            'No assigned instruction has this opcode.',
            style: theme.textTheme.bodySmall?.copyWith(color: kWarning),
          ),
        // The instruction the device faulted on carries the table's own fault cause, so the
        // reader sees why this row is marked and not only that it is.
        if (_isFault(instruction.index) && info != null && info.fault != null)
          Text(
            'can fault: ${info.fault}',
            style: theme.textTheme.labelSmall?.copyWith(color: kError),
          ),
      ],
    );
  }

  String _noteText(ScriptInstruction instruction) =>
      instruction.problem ?? instruction.info?.meaning ?? '';

  /// The image this view could not decode, with the reason the header check gave and the file's
  /// own bytes underneath: a refusal is a fact about the file, and the raw bytes are still the
  /// raw view.
  Widget _refusal(BuildContext context, ScriptImageRefused refusal) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Icon(
              Icons.report_outlined,
              size: IconSize.md,
              color: kWarning,
            ),
            const SizedBox(width: Spacing.sm),
            Expanded(
              child: Text(
                'No bytecode to decode',
                style: theme.textTheme.titleSmall,
              ),
            ),
            TamuChip('${widget.image.length} B'),
          ],
        ),
        const SizedBox(height: Spacing.xs),
        for (final problem in refusal.problems)
          Padding(
            padding: const EdgeInsets.only(top: Spacing.hairline),
            child: Text(
              '• $problem',
              style: theme.textTheme.bodySmall?.copyWith(color: kWarning),
            ),
          ),
        const SizedBox(height: Spacing.sm),
        SizedBox(
          height: Spacing.xxl * 10,
          child: HexView(
            data: widget.image,
            pageSize: ScriptBytecodeView.pageSize,
            emptyMessage: '(empty file)',
          ),
        ),
      ],
    );
  }
}

/// A byte offset as the table prints it: `0x002040`, six hex digits.
String _offsetLabel(int offset) =>
    '0x${offset.toRadixString(16).padLeft(6, '0').toUpperCase()}';
