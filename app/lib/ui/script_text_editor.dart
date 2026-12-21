/// The script editor's text pane: the document as text, painted from the parser's own tokens and
/// underlined at every diagnostic's span.
///
/// Nothing here decides what the language is - `script_highlight.dart` classifies the lexer's
/// tokens and places them, and this file only turns those spans into a [TextSpan] and holds the
/// controller the field types into. Two consequences the card asks for:
///
///  * **the document is never rewritten.** The controller's text is exactly what was typed; a
///    highlight is a style over a range, so an indent stays one tab, a name keeps its case and an
///    alignment keeps its spaces. [scriptHighlightedTextSpan] returns a span tree and nothing else.
///  * **colours live in one place.** [ScriptSyntaxPalette] is the only mapping from a kind to an
///    ink, and every ink is a token from `theme.dart`, so a restyle is a palette change.
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/script_diagnostics.dart';
import '../core/script_highlight.dart';
import 'theme.dart';

/// The ink each [ScriptHighlightKind] is painted with, from the theme's own tokens.
///
/// The comment ink is the one token added for this pane ([kSynComment]); every other kind reuses a
/// token the contrast audit already measured on a card, so a text editor cannot quietly introduce
/// a colour the rest of the app is not drawn with:
///
/// | kind | token | measured on a card |
/// | ---- | ----- | ------------------ |
/// | keyword | [kOrange] | 4.85:1 |
/// | type name | [kSymConstant] | 4.79:1 |
/// | name | [kTextPrimary] | 11.44:1 |
/// | alias (block field) | [kSymInput] | 8.11:1 |
/// | integer, decimal | [kSymPredefine] | 5.68:1 |
/// | hex | [kSymVariable] | 5.16:1 |
/// | operator | [kTextSecondary] | 6.57:1 |
/// | punctuation | [kTextMuted] | 4.61:1 |
/// | comment | [kSynComment] | 6.00:1 |
/// | tab | [kTextDisabled] | decoration, not read |
class ScriptSyntaxPalette {
  const ScriptSyntaxPalette({
    required this.keyword,
    required this.typeName,
    required this.name,
    required this.alias,
    required this.number,
    required this.hex,
    required this.operator,
    required this.punctuation,
    required this.comment,
    required this.tab,
    required this.base,
    required this.error,
    required this.warning,
  });

  /// The palette the app is drawn with.
  static const ScriptSyntaxPalette dark = ScriptSyntaxPalette(
    keyword: kOrange,
    typeName: kSymConstant,
    name: kTextPrimary,
    alias: kSymInput,
    number: kSymPredefine,
    hex: kSymVariable,
    operator: kTextSecondary,
    punctuation: kTextMuted,
    comment: kSynComment,
    tab: kTextDisabled,
    base: kTextPrimary,
    error: kError,
    warning: kWarning,
  );

  final Color keyword;
  final Color typeName;
  final Color name;
  final Color alias;
  final Color number;
  final Color hex;
  final Color operator;
  final Color punctuation;
  final Color comment;
  final Color tab;

  /// The ink for a character no span covers (a space between tokens, a line the lexer refused).
  final Color base;

  /// A diagnostic's underline: an error refuses the file, a warning does not.
  final Color error;
  final Color warning;

  /// The ink for [kind]. `integer` and `decimal` are one ink: both are numbers, and the kinds stay
  /// apart for the tests and the reader of the span list, not for the eye.
  Color of(ScriptHighlightKind kind) => switch (kind) {
    ScriptHighlightKind.keyword => keyword,
    ScriptHighlightKind.typeName => typeName,
    ScriptHighlightKind.name => name,
    ScriptHighlightKind.alias => alias,
    ScriptHighlightKind.integer ||
    ScriptHighlightKind.decimal => number,
    ScriptHighlightKind.hex => hex,
    ScriptHighlightKind.operator => operator,
    ScriptHighlightKind.punctuation || ScriptHighlightKind.tab => punctuation,
    ScriptHighlightKind.comment => comment,
  };
}

/// The painted document: [text] split at [spans] and at [diagnostics], each run coloured by its
/// kind and underlined when a diagnostic covers it.
///
/// Pure: it returns a [TextSpan] and has no access to a controller, so a test can build the tree a
/// keystroke builds without a widget. The boundaries are the two lists' own edges, so a run is
/// never split for a style that is the same on both sides.
TextSpan scriptHighlightedTextSpan({
  required String text,
  required TextStyle base,
  required List<ScriptHighlightSpan> spans,
  List<ScriptDiagnosticSpan> diagnostics = const [],
  ScriptSyntaxPalette palette = ScriptSyntaxPalette.dark,
  TextRange? composing,
}) {
  if (text.isEmpty) return TextSpan(text: text, style: base);
  final boundaries = <int>{0, text.length};
  for (final span in spans) {
    if (span.offset >= 0 && span.end <= text.length) {
      boundaries.add(span.offset);
      boundaries.add(span.end);
    }
  }
  for (final diagnostic in diagnostics) {
    if (diagnostic.offset >= 0 && diagnostic.end <= text.length) {
      boundaries.add(diagnostic.offset);
      boundaries.add(diagnostic.end);
    }
  }
  final composition = composing != null && !composing.isCollapsed
      ? composing
      : null;
  if (composition != null &&
      composition.start >= 0 &&
      composition.end <= text.length) {
    boundaries.add(composition.start);
    boundaries.add(composition.end);
  }
  final ordered = boundaries.toList()..sort();

  final children = <TextSpan>[];
  var spanAt = 0;
  for (var i = 0; i + 1 < ordered.length; i++) {
    final start = ordered[i];
    final end = ordered[i + 1];
    if (end <= start) continue;
    while (spanAt < spans.length && spans[spanAt].end <= start) {
      spanAt++;
    }
    final kind = spanAt < spans.length &&
            spans[spanAt].offset <= start &&
            spans[spanAt].end >= end
        ? spans[spanAt].kind
        : null;
    final diagnostic = _diagnosticAt(diagnostics, start);
    var style = base;
    if (kind != null) style = style.copyWith(color: palette.of(kind));
    if (kind == ScriptHighlightKind.tab) {
      // A tab is one character and the document keeps it (`Script Language.md:4`); what a reader
      // needs is its WIDTH. Widening the glyph's advance is a style, not an edit - the text stays
      // one tab, and the caret and selection are measured from this same span tree - so a nesting
      // level is visible without a single space being substituted for it.
      style = style.copyWith(
        letterSpacing: (base.fontSize ?? 12) * 1.2,
      );
    }
    if (diagnostic != null) {
      style = style.copyWith(
        decoration: TextDecoration.underline,
        decorationStyle: TextDecorationStyle.wavy,
        decorationColor: diagnostic.diagnostic.severity ==
                ScriptDiagnosticSeverity.error
            ? palette.error
            : palette.warning,
        decorationThickness: 2,
      );
    }
    if (composition != null &&
        start >= composition.start &&
        end <= composition.end) {
      style = style.copyWith(
        decoration: TextDecoration.underline,
        decorationColor: palette.error,
      );
    }
    children.add(TextSpan(text: text.substring(start, end), style: style));
  }
  return TextSpan(style: base, children: children);
}

ScriptDiagnosticSpan? _diagnosticAt(
  List<ScriptDiagnosticSpan> diagnostics,
  int at,
) {
  for (final diagnostic in diagnostics) {
    if (diagnostic.offset <= at && at < diagnostic.end) return diagnostic;
  }
  return null;
}

/// The [TextEditingController] the text pane types into: the document, painted.
///
/// [buildTextSpan] is the whole of the painting, so a keystroke costs one lex of the document and
/// one span tree - the measurement in `test/script_highlight_test.dart` is this same work over 500
/// lines. The controller never assigns to [text] itself.
class ScriptHighlightingController extends TextEditingController {
  ScriptHighlightingController({super.text, this.palette = ScriptSyntaxPalette.dark});

  /// The inks this pane paints with. Assigned from the page so one palette serves the app.
  ScriptSyntaxPalette palette;

  /// The diagnostics to underline; [setDiagnostics] is the setter a page uses.
  List<ScriptDiagnosticSpan> diagnostics = const [];

  /// The spans last built, and what they were built from, so a cursor move or a rebuild that
  /// changed neither the text nor the diagnostics does not lex the document again.
  String? _painted;
  List<ScriptDiagnosticSpan>? _paintedWith;
  List<ScriptHighlightSpan>? _spans;

  /// The spans the last painted text was painted with (the same list the diagnostics map to).
  List<ScriptHighlightSpan> get highlightSpans => _spans ?? const [];

  void setDiagnostics(
    List<ScriptDiagnosticSpan> spans, {
    List<ScriptHighlightSpan>? highlight,
  }) {
    diagnostics = spans;
    if (highlight != null) _spans = highlight;
    notifyListeners();
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    if (_painted != text || !identical(_paintedWith, diagnostics)) {
      _spans = scriptHighlightSpans(text);
      _painted = text;
      _paintedWith = diagnostics;
    }
    return scriptHighlightedTextSpan(
      text: text,
      base: style ?? TextStyle(color: palette.base),
      spans: _spans ?? const [],
      diagnostics: diagnostics,
      palette: palette,
      composing: withComposing ? value.composing : null,
    );
  }
}

/// The document as a field: monospace, one tab per indentation level, and the highlight painted by
/// [controller].
///
/// The field scrolls inside [maxHeight] rather than growing without bound, so a 500-line script is
/// one scrollable box and the page around it keeps its own scroll. A Tab press inserts one tab
/// (`Script Language.md:4`: one tab is one level) and Shift+Tab removes one at the line's start -
/// the language's own indentation, never a run of spaces and never a re-indent of the line.
class ScriptTextEditor extends StatelessWidget {
  const ScriptTextEditor({
    super.key,
    required this.controller,
    this.onChanged,
    this.maxHeight = 420,
    this.enabled = true,
  });

  final ScriptHighlightingController controller;
  final ValueChanged<String>? onChanged;
  final double maxHeight;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final textStyle = (theme.textTheme.bodySmall ?? const TextStyle()).copyWith(
      fontFamily: 'monospace',
      fontSize: 12,
      height: 1.45,
      color: kTextPrimary,
    );
    return Container(
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: BoxDecoration(
        color: kSurface,
        borderRadius: BorderRadius.circular(Radii.md),
        border: Border.all(color: kLine),
      ),
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.tab): () => _indent(controller),
          const SingleActivator(LogicalKeyboardKey.tab, shift: true): () =>
              _outdent(controller),
        },
        child: TextField(
          controller: controller,
          enabled: enabled,
          onChanged: onChanged,
          maxLines: null,
          style: textStyle,
          cursorColor: kOrange,
          cursorWidth: 2,
          keyboardType: TextInputType.multiline,
          textAlignVertical: TextAlignVertical.top,
          textCapitalization: TextCapitalization.none,
          autocorrect: false,
          enableSuggestions: false,
          smartDashesType: SmartDashesType.disabled,
          smartQuotesType: SmartQuotesType.disabled,
          decoration: const InputDecoration(
            border: InputBorder.none,
            isDense: true,
            contentPadding: EdgeInsets.all(Spacing.lg),
            hintText: 'The script\'s text',
          ),
        ),
      ),
    );
  }

  /// Inserts one tab where the caret is (or over the selection).
  void _indent(TextEditingController controller) {
    final selection = controller.selection;
    if (!selection.isValid) return;
    final text = controller.text;
    final start = selection.start;
    final end = selection.end;
    controller.value = TextEditingValue(
      text: text.replaceRange(start, end, '\t'),
      selection: TextSelection.collapsed(offset: start + 1),
    );
  }

  /// Removes one tab from the start of the caret's line, when it has one.
  void _outdent(TextEditingController controller) {
    final selection = controller.selection;
    if (!selection.isValid) return;
    final text = controller.text;
    final lineStart = text.lastIndexOf('\n', selection.start - 1) + 1;
    if (lineStart >= text.length || text[lineStart] != '\t') return;
    final caret = selection.start;
    controller.value = TextEditingValue(
      text: text.replaceRange(lineStart, lineStart + 1, ''),
      selection: TextSelection.collapsed(
        offset: caret > lineStart ? caret - 1 : caret,
      ),
    );
  }
}

/// The diagnostics under the pane: the compiler's own name, its place, and one sentence.
///
/// Rule the page leans on: a refusal shows the NAME the compiler gave it (`SCRIPT_PARSE_*`,
/// `SCRIPT_COMPILE_*`) at its span, never "invalid script". Tapping a row selects that span in the
/// field, so the row and the underline are the same range.
class ScriptDiagnosticsView extends StatelessWidget {
  const ScriptDiagnosticsView({
    super.key,
    required this.diagnostics,
    this.onTap,
  });

  final List<ScriptDiagnosticSpan> diagnostics;
  final ValueChanged<ScriptDiagnosticSpan>? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (diagnostics.isEmpty) {
      return Row(
        children: [
          const Icon(Icons.check_circle_outline, size: IconSize.sm, color: kSuccess),
          const SizedBox(width: Spacing.sm),
          Text('No problems', style: theme.textTheme.bodySmall),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final placed in diagnostics)
          InkWell(
            onTap: onTap == null ? null : () => onTap!(placed),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    placed.diagnostic.severity == ScriptDiagnosticSeverity.error
                        ? Icons.error_outline
                        : Icons.warning_amber,
                    size: IconSize.sm,
                    color:
                        placed.diagnostic.severity ==
                            ScriptDiagnosticSeverity.error
                        ? kError
                        : kWarning,
                  ),
                  const SizedBox(width: Spacing.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${placed.diagnostic.name} '
                          '(line ${placed.diagnostic.line}, '
                          'column ${placed.diagnostic.column})',
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontFamily: 'monospace',
                            color:
                                placed.diagnostic.severity ==
                                    ScriptDiagnosticSeverity.error
                                ? kError
                                : kWarning,
                          ),
                        ),
                        Text(
                          placed.diagnostic.message,
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
