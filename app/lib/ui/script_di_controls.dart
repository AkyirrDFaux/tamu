/// The `.DI` controls of a bound script's view.
///
/// The owner's rule (2026-12-06): "if a script is bound to such a field it can be displayed directly
/// in its view too - one value, one control, whichever view you are in. The binding is the alias the
/// script declares; no second description."
///
/// This section is the script's view of that rule. It reads the same `.DI` file the setup's
/// Controls page reads, keeps the controls whose field the script's own body binds (its Binding
/// Records and the alias records in its description block), and draws them with the same
/// [DiControlTile], writing each value straight to its register address. A script that binds no
/// field a `.DI` control covers draws nothing at all.
library;

import 'package:material_ui/material_ui.dart';

import '../core/di_file.dart';
import '../core/notice.dart';
import '../core/register_client.dart';
import '../core/script_description.dart';
import '../core/script_disassembler.dart';
import '../core/storage_client.dart';
import 'di_controls.dart';
import 'script_widgets.dart';
import 'theme.dart';

/// The `BlockInfo` words a script image binds: its Binding Records plus the alias records of its
/// description block.
///
/// Both halves are needed. A Binding Record is the address an access instruction reads or writes
/// (`Script.md` "Binding Record"); an alias record is the name the text gave a field it may only
/// store inline (`Script.md` "Description Block"). Each record carries the same
/// `type << 22 | instance << 16 | field << 8 | key` word a `.DI` record's `BlockIndex` does, so a
/// control and a binding are compared by one integer - never by a name.
Set<int> scriptBoundFields(List<int>? image) {
  if (image == null) return const <int>{};
  if (ScriptDisassembler.tryReadHeader(image) == null) {
    // A previous-generation file carries no Binding Records and no description block: it binds
    // nothing, so it has no `.DI` control to show.
    return const <int>{};
  }
  final out = <int>{};
  try {
    for (final link in ScriptDisassembler.disassemble(image).links) {
      out.add(link.blockInfo);
    }
  } on ScriptImageRefused {
    // A body the disassembler refuses names no field this view could trust; the alias records
    // below are only taken when the description block verifies against the body.
  }
  final description = ScriptDescription.read(image);
  if (description != null && description.isVerified) {
    out.addAll(description.fieldAliases.keys);
  }
  return out;
}

/// The `.DI` controls over a loaded script's bound fields, drawn in the script's own card.
class ScriptDiControls extends StatefulWidget {
  const ScriptDiControls({
    super.key,
    required this.deviceId,
    required this.image,
    this.revision = 0,
    this.onChanged,
    this.clientFactory,
    this.storageFactory,
  });

  final int deviceId;

  /// The script file's own bytes - the body whose bindings this view reports.
  final List<int>? image;

  /// Bump to force a re-read (the page's refresh tick).
  final int revision;

  final VoidCallback? onChanged;

  /// Test seams, like the controls page's: how the section builds its clients.
  final RegisterClient Function(int deviceId)? clientFactory;
  final StorageClient Function(int deviceId)? storageFactory;

  @override
  State<ScriptDiControls> createState() => _ScriptDiControlsState();
}

class _ScriptDiControlsState extends State<ScriptDiControls> {
  late final DiControlsModel _model = DiControlsModel(
    client:
        (widget.clientFactory ??
            (int id) => RegisterClient(
              deviceId: id,
              readAttempts: RegisterClient.snapshotReadAttempts,
            ))(widget.deviceId),
    storage:
        (widget.storageFactory ?? (int id) => StorageClient(deviceId: id))(
          widget.deviceId,
        ),
  );

  bool _loading = true;
  List<DiControl> _controls = const <DiControl>[];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant ScriptDiControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision ||
        oldWidget.image != widget.image) {
      _load();
    }
  }

  Future<void> _load() async {
    final bound = scriptBoundFields(widget.image);
    if (bound.isEmpty) {
      setState(() {
        _loading = false;
        _controls = const <DiControl>[];
      });
      return;
    }
    setState(() => _loading = true);
    await _model.load();
    if (!mounted) return;
    setState(() {
      _loading = false;
      _controls = _covered(bound);
    });
  }

  List<DiControl> _covered(Set<int> bound) => [
    for (final control in _model.plan.controls)
      if (bound.contains(control.blockInfo)) control,
  ];

  Future<bool> _write(DiControl control, List<int> bytes) async {
    final ok = await _model.write(control, bytes);
    if (!mounted) return false;
    setState(() => _controls = _covered(scriptBoundFields(widget.image)));
    if (!ok) {
      showNotice('Write refused');
    } else {
      widget.onChanged?.call();
    }
    return ok;
  }

  @override
  Widget build(BuildContext context) {
    if (_loading || _controls.isEmpty) {
      // The .DI is optional and a script may bind no field it covers: no controls, and nothing is
      // wrong either way. A read failure is still said out loud rather than shown as "no controls".
      final error = _model.error;
      if (error == null || _loading) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.fromLTRB(
          Spacing.xxl,
          Spacing.sm,
          Spacing.xxl,
          Spacing.md,
        ),
        child: Text(
          'The .DI controls could not be read: $error',
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(color: kError),
        ),
      );
    }
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            Spacing.xl,
            Spacing.lg,
            Spacing.xl,
            Spacing.xs,
          ),
          child: ScriptCardHeading(
            'Controls',
            icon: Icons.tune,
            count: '${_controls.length}',
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Spacing.xxl),
          child: Text(
            'The .DI controls for the fields this script binds. Editing one writes the '
            'register value directly - the same control the setup shows.',
            style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
          ),
        ),
        for (final control in _controls)
          DiControlTile(
            control: control,
            onWrite: (bytes) => _write(control, bytes),
          ),
      ],
    );
  }
}
