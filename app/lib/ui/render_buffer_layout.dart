/// Where a buffer's compound preview sits beside its stack: **two layouts, one API**.
///
/// The structural rule is the window's own shape, never a single pixel width:
///
///  * **Wide (landscape, width >= height)** - [RenderPreviewPlacement.besideStack]: the stack takes
///    the larger share of the width and the preview is a side panel beside it, so both the
///    instructions and the picture are visible at once.
///  * **Tall (portrait, height > width)** - [RenderPreviewPlacement.aboveStack]: the preview sits
///    in the upper portion of the page and is toggleable, so collapsing it hands its height back
///    to the stack.
///
/// [RenderBufferLayout] is the one widget behind both variants; a page builds its stack pane and
/// its preview pane and hands them over, and never reads the window's size itself.
library;

import 'package:material_ui/material_ui.dart';

import 'theme.dart';
import 'widgets.dart';

/// Where the compound preview is placed for a window's shape.
enum RenderPreviewPlacement {
  /// Wide screens: the preview is a side panel beside the stack.
  besideStack,

  /// Tall screens: the preview is in the upper portion, collapsible so the stack keeps the space.
  aboveStack;

  /// The placement a window of [size] uses: landscape puts the preview beside the stack, portrait
  /// puts it above and behind a toggle. The comparison is the window's own shape, so a surface is
  /// classified by how it is oriented rather than by one width number.
  static RenderPreviewPlacement forWindow(Size size) =>
      size.width >= size.height ? besideStack : aboveStack;
}

/// The buffer page's body: the stack pane and the preview pane, placed by
/// [RenderPreviewPlacement].
///
/// The stack pane is built by the caller as a widget that fills its share (usually a scrollable
/// list); the preview pane is the compound preview's content, also filling its share. In
/// [RenderPreviewPlacement.besideStack] the two sit side by side with the stack taking more of the
/// width; in [RenderPreviewPlacement.aboveStack] they are stacked in a column, the preview first
/// and collapsible behind [RenderBufferLayout.toggleKey].
class RenderBufferLayout extends StatefulWidget {
  const RenderBufferLayout({
    super.key,
    required this.stack,
    required this.preview,
    this.previewTitle = 'Displays',
    this.initiallyExpanded = true,
  });

  /// The stack pane: the instruction entries.
  final Widget stack;

  /// The preview pane: the compound preview and its legend.
  final Widget preview;

  /// The label over the preview pane.
  final String previewTitle;

  /// Whether the tall layout's preview starts expanded; it is always shown beside the stack on a
  /// wide screen.
  final bool initiallyExpanded;

  /// The toggle that collapses and expands the preview in the tall layout.
  static const ValueKey<String> toggleKey = ValueKey('render-preview-toggle');

  /// The key of the stack pane in either layout.
  static const ValueKey<String> stackPaneKey = ValueKey('render-stack-pane');

  /// The key of the preview pane in either layout.
  static const ValueKey<String> previewPaneKey = ValueKey('render-preview-pane');

  /// The key of the wide layout's root.
  static const ValueKey<String> besideKey = ValueKey('render-layout-beside');

  /// The key of the tall layout's root.
  static const ValueKey<String> aboveKey = ValueKey('render-layout-above');

  @override
  State<RenderBufferLayout> createState() => _RenderBufferLayoutState();
}

class _RenderBufferLayoutState extends State<RenderBufferLayout> {
  late bool _expanded = widget.initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final placement = RenderPreviewPlacement.forWindow(
          Size(constraints.maxWidth, constraints.maxHeight),
        );
        return placement == RenderPreviewPlacement.besideStack
            ? _beside(context)
            : _above(context, constraints);
      },
    );
  }

  /// Wide: the stack takes three parts of the width, the preview two, both full height.
  Widget _beside(BuildContext context) {
    return Row(
      key: RenderBufferLayout.besideKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          flex: 3,
          child: KeyedSubtree(key: RenderBufferLayout.stackPaneKey, child: widget.stack),
        ),
        const SizedBox(width: Spacing.sm),
        Expanded(
          flex: 2,
          child: KeyedSubtree(
            key: RenderBufferLayout.previewPaneKey,
            child: SingleChildScrollView(
              padding: Insets.page,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SectionLabel(widget.previewTitle),
                  const SizedBox(height: Spacing.xs),
                  widget.preview,
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Tall: the preview is the upper portion and toggles; the stack keeps the rest.
  Widget _above(BuildContext context, BoxConstraints constraints) {
    final theme = Theme.of(context);
    final heightLimit = constraints.maxHeight.isFinite
        ? constraints.maxHeight * 0.45
        : 240.0;
    return Column(
      key: RenderBufferLayout.aboveKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Spacing.lg,
            Spacing.sm,
            Spacing.sm,
            0,
          ),
          child: Row(
            children: [
              Expanded(child: SectionLabel(widget.previewTitle)),
              Text(
                _expanded ? 'Hide' : 'Show',
                style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
              ),
              IconButton(
                key: RenderBufferLayout.toggleKey,
                tooltip: _expanded ? 'Hide the preview' : 'Show the preview',
                icon: Icon(
                  _expanded ? Icons.expand_less : Icons.expand_more,
                ),
                onPressed: () => setState(() => _expanded = !_expanded),
              ),
            ],
          ),
        ),
        if (_expanded)
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: heightLimit),
            child: SingleChildScrollView(
              key: RenderBufferLayout.previewPaneKey,
              padding: const EdgeInsets.symmetric(
                horizontal: Spacing.lg,
                vertical: Spacing.xs,
              ),
              child: widget.preview,
            ),
          ),
        Expanded(
          child: KeyedSubtree(key: RenderBufferLayout.stackPaneKey, child: widget.stack),
        ),
      ],
    );
  }
}
