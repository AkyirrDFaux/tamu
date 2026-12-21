/// The readable script view (Docs/App/Service Views/Script.md: the editor "Shows everything in a
/// organised human-readable format").
///
/// It shows what `core/script_readable.dart` reconstructed - one line per source-level statement,
/// with the stack depth before it and, when the app holds the source, its source line - and it
/// states which mode produced those lines. The raw instruction table is one toggle away, and is
/// the whole view when the image's metadata cannot be trusted.
///
/// **Two layouts, one API.** The wide layout draws the gutter (span, depth, source line) beside
/// the text; a portrait screen does not have the room, so the stacked layout draws the gutter
/// line above it. The rule is structural - a row is used when its own minimum width fits the
/// width it is given - and `360x640` / `800x360` are the measurements that check it, not the
/// decision.
///
/// **The editor follows both ways.** [activeInstruction] is the editor's cursor, so the line it
/// is inside is marked `here` as the cursor moves; a tapped line reports itself through
/// [onLineTap] so the editor can move its cursor back onto it. Only a source-mapped view is
/// tappable: `named` and `rawOnly` carry no source line, so there is nothing to land on.
library;

import 'package:material_ui/material_ui.dart';

import '../core/script_disassembler.dart';
import '../core/script_readable.dart';
import 'script_bytecode_view.dart';
import 'theme.dart';
import 'viewer_kit.dart';

/// How [ScriptReadableView] arranges its lines.
enum ScriptReadableLayout {
  /// The gutter beside the text: span, depth and source line on the same line as the statement.
  wide,

  /// The gutter above the text: one line of span, depth and source, then the statement.
  stacked,
}

/// The readable view of one script image, with the mode it is in and the raw table behind it.
///
/// [image] is the file's bytes exactly as the device holds them. [compiled] is the app's record
/// of the compile that produced them, when it holds one; without a matching body hash the view
/// degrades to the raw table and says why.
///
/// The widget shrink-wraps and leaves the scrolling to its parent, so it belongs inside a page's
/// scroll view (the script editor's card list).
class ScriptReadableView extends StatefulWidget {
  const ScriptReadableView({
    super.key,
    required this.image,
    this.compiled,
    this.readable,
    this.faultInstruction,
    this.faultLabel,
    this.activeInstruction,
    this.onLineTap,
    this.layout,
  });

  /// The script file's bytes.
  final List<int> image;

  /// The app's record of the compile, or null when it holds none.
  final ScriptCompiledSource? compiled;

  /// A view the caller already decoded, instead of one this widget builds.
  ///
  /// The editor's read-only body view has no verified metadata to name a body with, and asks
  /// `ScriptReadable.build` for [ScriptReadableMode.structural] (`allowStructure`) - a policy this
  /// widget cannot choose on its own without changing every other caller. When given, this is the
  /// view that is drawn and [compiled] is not used.
  final ScriptReadable? readable;

  /// The instruction index a fault names, or null when none is known.
  final int? faultInstruction;

  /// The fault's decoded name, shown with [faultInstruction].
  final String? faultLabel;

  /// The instruction the editor is on, so the reader can follow it here.
  final int? activeInstruction;

  /// Called with the line a reader tapped, so the editor can move its cursor onto it.
  ///
  /// Reached only from a [ScriptReadableMode.sourceMapped] view: without a source line there is
  /// nothing to land on, so the `named` and `rawOnly` lines stay inert even when this is set.
  /// Null (the default) leaves every line untappable.
  final ValueChanged<ScriptReadableLine>? onLineTap;

  /// Force one layout; null picks it from the width the view is given.
  final ScriptReadableLayout? layout;

  /// Lines revealed per step.
  static const int pageSize = 50;

  /// The narrowest width the wide layout is drawn at.
  ///
  /// The gutter is 28 (depth) + 64 (span) + 52 (source line) + three [Spacing.sm] gaps (36), and
  /// a statement needs about 340 to wrap readably: 28 + 64 + 52 + 36 + 340 = 520, rounded to
  /// 540. It is the row's own requirement, not a device guess: an 800x360 landscape window clears
  /// it and a 360x640 portrait one does not.
  static const double wideMinWidth = 540;

  /// The layout a view [width] logical pixels wide uses.
  static ScriptReadableLayout layoutFor(double width) => width >= wideMinWidth
      ? ScriptReadableLayout.wide
      : ScriptReadableLayout.stacked;

  @override
  State<ScriptReadableView> createState() => _ScriptReadableViewState();
}

class _ScriptReadableViewState extends State<ScriptReadableView> {
  ScriptReadable? _readable;
  ScriptImageRefused? _refused;

  /// True when the reader asked for the raw table under a readable view.
  bool _showRaw = false;

  @override
  void initState() {
    super.initState();
    _decode();
  }

  @override
  void didUpdateWidget(ScriptReadableView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.image, widget.image) ||
        !identical(oldWidget.compiled, widget.compiled) ||
        !identical(oldWidget.readable, widget.readable)) {
      _showRaw = false;
      _decode();
    }
  }

  void _decode() {
    final given = widget.readable;
    if (given != null) {
      _readable = given;
      _refused = null;
      return;
    }
    try {
      final disassembly = ScriptDisassembler.disassemble(widget.image);
      _readable = ScriptReadable.build(
        image: widget.image,
        disassembly: disassembly,
        compiled: widget.compiled,
      );
      _refused = null;
    } on ScriptImageRefused catch (refusal) {
      _readable = null;
      _refused = refusal;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_refused != null) {
      // There is no v3 body to read: the raw view already says why, with the file's bytes.
      return _raw();
    }
    final readable = _readable;
    if (readable == null) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        final layout =
            widget.layout ?? ScriptReadableView.layoutFor(constraints.maxWidth);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _modeHeader(context, readable),
            if (readable.isReadable) ...[
              const SizedBox(height: Spacing.sm),
              _toggle(context),
            ],
            const SizedBox(height: Spacing.xs),
            if (!readable.isReadable || _showRaw)
              _raw()
            else
              _lines(context, readable, layout),
          ],
        );
      },
    );
  }

  /// The mode the view is in, stated as a chip and a sentence: a reader has to know whether the
  /// names and structure came from verified metadata or from nowhere.
  Widget _modeHeader(BuildContext context, ScriptReadable readable) {
    final theme = Theme.of(context);
    final readableMode = readable.mode;
    final tone = switch (readableMode) {
      ScriptReadableMode.sourceMapped => ChipTone.accent,
      ScriptReadableMode.named => ChipTone.subtle,
      ScriptReadableMode.structural => ChipTone.warning,
      ScriptReadableMode.rawOnly => ChipTone.warning,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TamuChipRow(
          chips: [
            TamuChip('Readable · ${readableMode.label}', tone: tone),
            if (readable.isReadable) TamuChip('${readable.lines.length} lines'),
            if (readableMode == ScriptReadableMode.sourceMapped)
              TamuChip('${readable.compiled?.source.length ?? 0} source lines'),
            if (!readable.isReadable)
              TamuChip('${readable.disassembly.instructions.length} instructions'),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(top: Spacing.xs),
          child: Text(
            readable.reason ?? readableMode.description,
            style: theme.textTheme.bodySmall?.copyWith(
              color: readable.isReadable ? kTextMuted : kWarning,
            ),
          ),
        ),
      ],
    );
  }

  /// The readable/raw switch, so the owner's "raw bytecode as well as a human readable version"
  /// is both at once rather than one instead of the other.
  Widget _toggle(BuildContext context) {
    final theme = Theme.of(context);
    Widget chip(String label, bool raw, String key) => ChoiceChip(
      key: ValueKey(key),
      label: Text(label),
      selected: _showRaw == raw,
      onSelected: (_) => setState(() => _showRaw = raw),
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
        chip('Readable', false, 'readable-toggle-readable'),
        chip('Raw table', true, 'readable-toggle-raw'),
      ],
    );
  }

  /// The raw instruction table, shown as the whole view when nothing is reconstructed.
  Widget _raw() => ScriptBytecodeView(
    image: widget.image,
    faultInstruction: widget.faultInstruction,
    faultLabel: widget.faultLabel,
    fieldLabels: _readable?.fieldLabelsByOffset ?? const {},
  );

  Widget _lines(
    BuildContext context,
    ScriptReadable readable,
    ScriptReadableLayout layout,
  ) {
    final lines = readable.lines;
    if (lines.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: Spacing.md),
        child: Text(
          'The reconstruction produced no lines.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      );
    }
    return TamuPagedList<ScriptReadableLine>(
      key: ValueKey('readable-${layout.name}'),
      embedded: true,
      pageSize: ScriptReadableView.pageSize,
      initialCount: ScriptReadableView.pageSize,
      items: lines,
      itemBuilder: (context, line, _) =>
          _row(context, readable, line, layout, _followable(readable)),
    );
  }

  /// True when a tapped line can move the editor's cursor: only a source-mapped view has a
  /// source line to land on, and only when the caller attached a cursor to follow.
  bool _followable(ScriptReadable readable) =>
      widget.onLineTap != null &&
      readable.mode == ScriptReadableMode.sourceMapped;

  /// One reconstructed line: its gutter and statement, wrapped in a tap target when the view is
  /// source-mapped and the caller takes the tap - otherwise the lines are read-only.
  Widget _row(
    BuildContext context,
    ScriptReadable readable,
    ScriptReadableLine line,
    ScriptReadableLayout layout,
    bool followable,
  ) {
    final row = Container(
      key: ValueKey('readable-line-${line.firstInstruction}'),
      padding: Insets.row,
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: kLine)),
      ),
      child: layout == ScriptReadableLayout.wide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _gutter(line),
                const SizedBox(width: Spacing.sm),
                Expanded(child: _statement(context, readable, line)),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _gutter(line),
                const SizedBox(height: Spacing.xs),
                _statement(context, readable, line),
              ],
            ),
    );
    if (!followable) return row;
    return InkWell(
      key: ValueKey('readable-follow-${line.firstInstruction}'),
      onTap: () => widget.onLineTap!(line),
      child: row,
    );
  }

  /// The gutter: the stack depth before the line, its instruction span and its source line - the
  /// depth first, so a reader sees what the instruction consumes before what it says.
  Widget _gutter(ScriptReadableLine line) {
    final active = widget.activeInstruction != null &&
        widget.activeInstruction! >= line.firstInstruction &&
        widget.activeInstruction! <= line.lastInstruction;
    final fault = widget.faultInstruction != null &&
        widget.faultInstruction! >= line.firstInstruction &&
        widget.faultInstruction! <= line.lastInstruction;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(width: 28, child: MonoText(line.depthLabel, muted: true)),
        SizedBox(width: 64, child: MonoText(line.span, muted: true)),
        SizedBox(
          width: 52,
          child: MonoText(
            line.sourceLine == null ? '' : 'L${line.sourceLine}',
            muted: true,
          ),
        ),
        if (fault) const TamuChip('fault', tone: ChipTone.error),
        if (active && !fault) const TamuChip('here', tone: ChipTone.accent),
      ],
    );
  }

  /// One reconstructed line: indented by its block, in the mono role, wrapping so a long
  /// expression is readable rather than clipped.
  Widget _statement(
    BuildContext context,
    ScriptReadable readable,
    ScriptReadableLine line,
  ) {
    final theme = Theme.of(context);
    final source = readable.sourceTextOf(line.sourceLine);
    final text = Text(
      line.text,
      softWrap: true,
      style: theme.textTheme.bodySmall?.copyWith(
        fontFamily: 'monospace',
        color: kTextPrimary,
      ),
    );
    return Padding(
      padding: EdgeInsets.only(left: line.indent * Spacing.md),
      child: source == null
          ? text
          : Tooltip(
              message: source,
              child: text,
            ),
    );
  }
}
