/// Script editor (Docs/App/Service views/Script.md).
///
/// Works on the stored `SCR_XXX` file, so both loaded and available scripts can be edited.
/// Covers: controls/state (live), inputs (type/style/limits/default), outputs
/// (type/name + live values), variables (add/remove, type, live values), constants
/// (value + name), and instructions (per-line/per-symbol editing with context
/// recommendations and a validity check). The appbar uploads the edited file and, for a
/// loaded script, applies it live by reloading.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../core/backup.dart';
import '../core/backup_script.dart';
import '../core/device_db.dart' show DeviceDatabase;
import '../core/diagnostics.dart';
import '../core/register_client.dart';
import '../core/script_client.dart';
import '../core/script_completion.dart';
import '../core/script_correction.dart';
import '../core/script_decompiler.dart' show decompilerTypeMaps;
import '../core/script_description.dart' show scriptBodyHash;
import '../core/script_diagnostics.dart';
import '../core/script_document.dart';
import '../core/script_draft.dart';
import '../core/script_errors.dart';
import '../core/script_fault.dart';
import '../core/script_file.dart';
import '../core/script_functions.dart';
import '../core/script_highlight.dart';
import '../core/script_instructions.dart';
import '../core/script_readable.dart';
import '../core/script_scope.dart';
import '../core/script_source_store.dart';
import '../core/script_symbolic.dart';
import '../core/script_write.dart';
import '../core/script_write_conflicts.dart';
import '../core/storage_client.dart';
import '../core/types.dart';
import '../core/notice.dart';
import 'dialogs.dart';
import 'formatters.dart';
import 'script_completion_view.dart';
import 'script_instruction_picker.dart';
import 'script_readable_view.dart';
import 'script_recovered_source_view.dart';
import 'script_symbol_picker.dart';
import 'script_symbolic_view.dart';
import 'script_text_editor.dart';
import 'script_value_dialog.dart';
import 'script_widgets.dart';
import 'theme.dart';
import 'viewer_kit.dart';
import 'wait.dart';
import 'widgets.dart';

part 'script_editor_view.dart';
part 'script_editor_line.dart';

class ScriptEditorPage extends StatefulWidget {
  final int deviceId;
  final int fileId;
  final String name;
  final bool loaded;

  /// The register slot this script is loaded into (only when [loaded]); the file id and the
  /// slot are independent.
  final int? slot;

  /// The app's source store. The page uses the app's one store; a test hands its own so a
  /// reopened record can be driven without writing into `~/.config/tamuapp`.
  final ScriptSourceStore? sourceStore;

  const ScriptEditorPage({
    super.key,
    required this.deviceId,
    required this.fileId,
    required this.name,
    required this.loaded,
    this.slot,
    this.sourceStore,
  });

  @override
  State<ScriptEditorPage> createState() => _ScriptEditorPageState();
}

class _ScriptEditorPageState extends State<ScriptEditorPage>
    with AutoRefreshMixin<ScriptEditorPage> {
  late final ScriptClient _client = ScriptClient(deviceId: widget.deviceId);
  late final StorageClient _storage = StorageClient(deviceId: widget.deviceId);

  ScriptDraft? _draft;

  /// The stored body this phone holds no SOURCE for, decoded for reading only.
  ///
  /// Set when the file is a v3 body and the app's source store has no record of writing it - a
  /// script uploaded from a PC, which used to be refused outright. The page then draws
  /// [_bodyOnlyBody] instead of the editor: showing it is what the owner asked for, and an
  /// editable buffer invented from a compiled body would upload a different script on save.
  StoredScriptBody? _body;

  /// The stored file's bytes as the device served them (or as the last upload wrote them), which
  /// is what the Bytecode card disassembles. Null for a script that has never been written: there
  /// are no bytes to decode, and the card says so instead of inventing a body.
  List<int>? _image;

  bool _loading = true;
  String? _loadError;

  /// The load as the shell shows it: which script is being read / decoded, and the fragment count
  /// while its file streams in.
  WaitProgress? _wait;
  bool _busy = false;
  bool _dirty = false;
  bool _refreshFailed = false;
  List<String>? _errors;
  int _state = ScriptState.stopped;
  int _instructionCounter = 0;
  int _callDepth = 0;
  int _errorCode = 0;
  int _errorInstruction = 0;

  final _statusText = <ScriptValueCategory, List<String>>{};

  // ---------------------------------------------------------------------------
  // The document's text
  // ---------------------------------------------------------------------------

  /// The document as TEXT, when the user has typed into the pane.
  ///
  /// Null means "the draft prints the document" - the state the page opens in, and the state a
  /// draft-card edit puts it back in. A non-null value is the document the user wrote, and it is
  /// what Upload compiles: `Script Language.md:1` makes the text the whole program, so the pane
  /// and the cards can never be compiled against two different documents in one keystroke.
  String? _documentText;

  /// Whether the document came from the app's own record of this script and nothing else.
  ///
  /// A record carries the TEXT and the facts outside it - never a draft - so the editor opens on
  /// the text and the draft-shaped cards (declarations, function name, instruction lines) describe
  /// a model this script does not have. They are not drawn then: an empty card beside a full
  /// document is a second, wrong answer to "what does this script say".
  bool _textSourced = false;

  /// The pane's controller: the text and its painted spans.
  final ScriptHighlightingController _textController =
      ScriptHighlightingController();

  /// The diagnostics the last compile of the text produced, placed on the text: what the field
  /// underlines and the card lists, so a row and its underline are one range.
  List<ScriptDiagnosticSpan> _textSpans = const [];

  /// The last compile's refusal, in `NAME (line N): sentence` form: a text that does not compile
  /// keeps the device's file, and the pane says which name refused it and where.
  String? _textRefusal;

  /// The text compile runs when typing pauses, not on every keystroke.
  Timer? _documentDebounce;

  /// The setup's possible conflicts this document is part of: another script writes a field this
  /// text writes too (Akyirr, 2026-12-06 - a warning, never a prevention). Read from the sources
  /// the app holds for this device, and named with the other script's slot, name and line.
  List<ScriptWriteConflict> _writeConflicts = const [];

  /// How many scripts the map read, so "no conflict" can say what it checked.
  int _writeScanned = 0;

  /// The setup the completion reads: the loaded device's block list, and each field's type where
  /// the device states it. Empty until the read lands, and empty for a device that answers none -
  /// the register sites then say "no setup" instead of inventing a block.
  ScriptSetup _setup = const ScriptSetup();

  /// The completion at the caret and the corrections for its line: what the pane under the field
  /// offers. Recomputed when the caret moves or the text changes.
  ScriptCompletionResult? _completion;
  List<ScriptCorrection> _corrections = const [];

  /// What [_completion] and [_corrections] were computed from, so a rebuild that changed neither
  /// the text nor the caret does not scan the document again.
  String? _completionText;
  int? _completionCaret;
  String? _correctionsText;
  List<ScriptCorrection> _correctionsFor = const [];

  // ---------------------------------------------------------------------------
  // The symbolic view of the same document
  // ---------------------------------------------------------------------------

  /// Whether the symbolic rows are shown above the text. The row list is kept in the tree when
  /// it is hidden ([Offstage] in `_textCard`), so a switch back finds its scroll where it was.
  bool _showSymbolic = true;

  /// The symbolic row list's scroll position; the page owns it so a rebuild after an edit (and a
  /// view switch) does not send the reader back to the first row.
  final ScrollController _symbolicScroll = ScrollController();

  /// The projection of the document the pane holds, cached by its text: every build re-uses it
  /// and an edit replaces it, so the symbolic view is always the tree of what stands in the pane.
  String? _symbolicSource;
  ScriptSymbolicDocument? _symbolicDocument;

  /// One history for both views (`Script Language.md:1`: one text). It holds DOCUMENTS, so a
  /// symbolic edit is one step and undo/redo replays exactly what stood before.
  final ScriptDocumentHistory _documentHistory = ScriptDocumentHistory();

  /// The document the symbolic view projects: the text the pane holds, either typed or printed.
  ScriptSymbolicDocument _symbolicViewOf(String text) {
    if (_symbolicSource == text && _symbolicDocument != null) {
      return _symbolicDocument!;
    }
    final document = ScriptSymbolicDocument.parse(text);
    _symbolicSource = text;
    _symbolicDocument = document;
    return document;
  }

  /// The field names the symbolic view offers beside the document's own: every field the page
  /// resolved for this script, written the way the language writes it (`Display.Frame`, `12.2`).
  ///
  /// A keyed row's numeric spelling (`@1012.1[2]`) is not offered: a banked block's `@T.F` form
  /// cannot name which instance it means, so only the block's NAME can address a key without
  /// ambiguity (`Left_Eye.Field_10[4]`), and the text writes that (card t_579e5b5e).
  List<String> get _scriptFieldChoices => [
    for (final key in _fields.keys)
      if (key.startsWith('@') && !key.contains('[')) key.substring(1),
  ];

  /// Which program the instructions card is editing: null = the main program, otherwise an
  /// index into [ScriptDraft.functions]. A local/macro function's body is edited like the main
  /// program; the app lays it out at assembly.
  int? _activeFunction;

  /// The line list the instruction editor is working on (main program or a function body).
  List<ScriptLine> get _activeLines {
    final draft = _draft!;
    final i = _activeFunction;
    if (i == null || i < 0 || i >= draft.functions.length) return draft.lines;
    return draft.functions[i].body;
  }

  /// All editable line lists (main + every body), for cross-references such as dropping a
  /// removed value's symbols.
  Iterable<List<ScriptLine>> get _allLineLists sync* {
    final draft = _draft;
    if (draft == null) return;
    yield draft.lines;
    for (final f in draft.functions) {
      if (f.hasBody) yield f.body;
    }
  }

  String get _fileName => scriptFileName(widget.fileId);

  /// Where this script's own source is kept between runs: the app's store
  /// (`script_source_store.dart`), keyed by the device's identity and this file's name.
  late final ScriptSourceStore _sourceStore =
      widget.sourceStore ?? ScriptSourceStore.instance;

  /// The key the store files this device's scripts under: its serial once the app has read one,
  /// otherwise the address the app knows it by.
  String get _deviceKey => scriptSourceDeviceKey(
    deviceId: widget.deviceId,
    serial: DeviceDatabase.instance.byId(widget.deviceId)?.serialNumber,
  );

  /// The register slot the script is loaded into. The file id and the slot are independent;
  /// the caller passes the slot for a loaded script, and it falls back to the file id.
  int get _slot => widget.slot ?? widget.fileId;

  /// State update used by the part-file extensions (setState is @protected).
  ///
  /// It mirrors the draft's printed text into the pane afterwards, so a card edit and the text the
  /// page would compile stay one document while the user has not typed into the pane.
  void _rebuild(VoidCallback fn) {
    setState(fn);
    _syncDocument();
  }

  @override
  void initState() {
    super.initState();
    _load();
    // The pane follows the caret, so a keystroke and a click both refresh what is legal there.
    _textController.addListener(_onCaretMoved);
    _loadSetup();
  }

  @override
  void dispose() {
    _textController.removeListener(_onCaretMoved);
    _documentDebounce?.cancel();
    _symbolicScroll.dispose();
    _textController.dispose();
    super.dispose();
  }

  @override
  Future<void> onAutoRefresh() => _refresh();

  @override
  void onAutoRefreshStarted() => _refresh();

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadError = null;
      _body = null;
      _wait = WaitProgress('Reading the file table');
      // A script is opened: its history starts at the document this load lands on, so undo can
      // never step into another script's text.
      _documentHistory.reset(null);
    });
    try {
      // The shared whole-table reader keeps the three cases apart: a table that could not be read
      // is a load error (never "the script is gone"), an absent table or an unmatched name means
      // "new script", and a listed file that will not read is a load error - never a blank draft
      // that would overwrite it.
      final table = await _storage.readFileTableResult(
        onProgress: (received, total) =>
            _waitStep('Reading the file table', received, total),
      );
      if (!table.ok && !table.absent) {
        throw FormatException(table.detail ?? 'Could not read the file table');
      }
      final present = table.recordsOrEmpty.any(
        (f) =>
            normalizeFileName(f.name).toUpperCase() == _fileName.toUpperCase(),
      );
      // The app's own record of this script's source, if it ever wrote the file. A stored file
      // whose bytes no longer match the recorded body hash is refused by name below, never
      // opened as a stale draft.
      await _sourceStore.load();
      ScriptDraft? draft;
      ScriptSourceRecord? source;
      StoredScriptBody? bodyOnly;
      List<int>? image;
      if (!present) {
        // The file is not on the device: whatever source the app kept for this name describes a
        // file that no longer exists, so it is dropped rather than kept for a later create.
        await _sourceStore.remove(_deviceKey, _fileName);
        draft = ScriptDraft(functionName: widget.name);
      } else {
        final read = await _storage.readFileWhole(
          _fileName,
          onProgress: (received, total) =>
              _waitStep('Reading $_fileName', received, total),
        );
        if (!read.ok) {
          throw FormatException(read.detail ?? 'Could not read $_fileName');
        }
        if (mounted) {
          setState(() => _wait = WaitProgress('Decoding $_fileName'));
        }
        image = read.bytes;
        final bytes = read.bytes!;
        // A script this app wrote - or one whose text a setup archive gave it - is reopened from
        // the source it saved. A body this phone holds no source for (uploaded from a PC) is
        // SHOWN from its image, read-only, instead of being refused for lacking what it never
        // carried.
        //
        // The record is asked for by the BODY's hash, not by the device key: the identity the key
        // is built from is the serial, which the Register's System block answers a second or so
        // AFTER the session comes up - so the first script opened after connecting used to miss
        // its own record (it is filed under the serial) and open as a compiled body with no
        // source, while the second open, once the serial had arrived, found the document. The
        // hash is the fact the record and these bytes share. See [ScriptSourceStore.lookupBody].
        final record = _sourceStore.lookupBody(
          _fileName,
          image: bytes,
          deviceKey: _deviceKey,
        );
        if (record != null) {
          // The app kept a source for this name: it is the document, unless the bytes on the
          // device are no longer the ones it compiled to (a stale source refuses by kind, never
          // opens as a buffer that a save would recompile over them).
          source = reopenStoredSource(
            image: bytes,
            fileName: _fileName,
            record: record,
          );
        } else {
          // A body this phone wrote nothing for: the previous generation's parser owns it (and
          // its refusal), unless the body itself cannot be decoded - then it is read-only.
          try {
            draft = ScriptDraft.fromStoredImage(bytes, fileName: _fileName);
          } on FormatException {
            // The one fact the bytes do not carry - a field's own type and a dictionary's
            // shape - comes from the live register, which is the same map the text compile
            // resolves a document against when this device compiles one (`_deviceFields`, the
            // one walk). No map means the text addresses rows by number, never a guessed type.
            if (mounted) {
              setState(() => _wait = WaitProgress("Reading the device's fields"));
            }
            final maps = decompilerTypeMaps(await _deviceFields());
            bodyOnly = readOnlyScriptBody(
              bytes,
              fileName: _fileName,
              fieldTypes: maps.fieldTypes,
              dictTypes: maps.dictTypes,
            );
            if (bodyOnly == null) rethrow;
          }
        }
        if (source != null) {
          // The record is the document plus the facts outside it. The draft carries only what the
          // text has no place for, which is what its cards and the compile's Properties word read.
          draft = ScriptDraft(
            functionName: source.functionName.isEmpty
                ? widget.name
                : source.functionName,
            properties: source.propertiesWord,
          );
        }
      }
      if (!mounted) return;
      final openedText = source?.text;
      setState(() {
        _draft = draft;
        _body = bodyOnly;
        _image = image;
        _textSourced = source != null;
        _loading = false;
        _wait = null;
        if (openedText != null) {
          _documentText = openedText;
          _textController.text = openedText;
        }
      });
      if (openedText != null) _documentHistory.reset(openedText);
      if (draft != null) {
        // The text compile resolves a field against the device's metadata (`Script Language.md:104`),
        // so it is read once per open: a field the device does not answer for stays out of the map
        // and the compile names it, instead of the write guessing a type or a size.
        await _scriptFields(draft);
        // The pane opens on the record's own text; otherwise on the document the draft prints,
        // with its diagnostics already placed.
        final opened = openedText ?? _document(draft).text;
        if (opened != null) _compileDocumentText(opened);
      }
      await _refresh();
    } catch (e) {
      // A device read can fail/time out (busy bus) or the file can be malformed: show a
      // retry instead of an endless spinner.
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '$e';
        _wait = null;
      });
    }
  }

  /// Updates the load's own line while its file streams in (fragments received of expected).
  void _waitStep(String label, int received, int total) {
    if (!mounted) return;
    setState(
      () => _wait = WaitProgress(
        label,
        completed: received,
        total: total,
        note: 'fragment $received of $total',
      ),
    );
  }

  Future<void> _refresh() async {
    final draft = _draft;
    if (widget.loaded) {
      try {
        final st = await _client.readState(_slot);
        final internal = await _client.readInternalState(_slot);
        final values = <ScriptValueCategory, List<String>>{};

        // I/O live values come from the Register (the only script content it exposes).
        for (final cat in const [
          ScriptValueCategory.input,
          ScriptValueCategory.output,
        ]) {
          final keys = await _client.enumerateKeys(_slot, cat.field);
          final list = <String>[];
          for (final key in keys) {
            final e = await _client.readEntry(_slot, cat.field, key);
            list.add(e == null ? '-' : formatValue(e.meta.dataType, e.value, typeCode: e.meta.type));
          }
          values[cat] = list;
        }

        // Variables live in the script RAM (CID 5); constants are file data.
        if (draft != null) {
          final ram = internal?.variables ?? const <int>[];
          final varList = <String>[];
          var off = 0;
          for (final v in draft.variables) {
            final size = v.size;
            final end = off + size;
            varList.add(
              end <= ram.length
                  ? formatValue(v.type, ram.sublist(off, end))
                  : '-',
            );
            off += (size + 3) & ~3;
          }
          values[ScriptValueCategory.variable] = varList;
          values[ScriptValueCategory.constant] = [
            for (final c in draft.constants) formatValue(c.type, c.value),
          ];
        }

        if (!mounted) return;
        setState(() {
          // A loaded slot that does not answer is a refresh failure (the dot stays red).
          _refreshFailed = st == null;
          _state = st?.state ?? ScriptState.stopped;
          // The instruction counter is the report record's line (CID 3); CID 5 carries the stack.
          _instructionCounter = st?.line ?? 0;
          _callDepth = st?.depth ?? 0;
          // The error is instruction-specific: keep the raw code and decode the instruction.
          _errorCode = st?.error ?? 0;
          _errorInstruction = st?.instruction ?? 0;
          _statusText
            ..clear()
            ..addAll(values);
        });
      } catch (_) {
        if (!mounted) return;
        setState(() => _refreshFailed = true);
      }
    } else {
      if (!mounted) return;
      setState(() {
        _refreshFailed = false;
        _statusText.clear();
      });
    }
  }

  void _touch() {
    setState(() => _dirty = true);
    _syncDocument();
  }

  // ---------------------------------------------------------------------------
  // The document's text
  // ---------------------------------------------------------------------------

  /// The document's text, and the refusal when the draft cannot be written as one.
  ///
  /// The pane's own text once it has been edited; otherwise what the draft prints
  /// (`script_document.dart`) - the same function Upload hands the compile, so the pane can never
  /// show a document the write path would not compile.
  ({String? text, String? refusal}) _document(ScriptDraft draft) {
    final edited = _documentText;
    if (edited != null) return (text: edited, refusal: null);
    try {
      return (text: printScriptDraft(draft), refusal: null);
    } on ScriptDocumentRefusal catch (e) {
      // An unbound input is the usual case: the language states an input as a `:=` alias, so a
      // draft with a bound-less one has no text at all. The card shows the named refusal rather
      // than inventing a document.
      return (text: null, refusal: e.text);
    }
  }

  /// Mirrors the draft's printed text into the pane while the user has not typed into it.
  ///
  /// Called after every draft edit, so the pane always opens on the document the cards describe.
  /// Once the user types, the pane is the document and this does nothing: replacing typed text
  /// would be exactly the reformat the card forbids.
  void _syncDocument() {
    if (_documentText != null) return;
    final draft = _draft;
    if (draft == null) return;
    final document = _document(draft);
    final text = document.text;
    if (text == null) return;
    if (_textController.text != text) {
      _textController.text = text;
      // A card edit changed the document the pane holds, so it is a step of the same history.
      _documentHistory.record(text);
    }
  }

  /// A keystroke in the pane: the text is the document now, and a compile follows when typing
  /// stops.
  void _onDocumentChanged(String text) {
    setState(() {
      _documentText = text;
      _dirty = true;
    });
    _documentDebounce?.cancel();
    _documentDebounce = Timer(const Duration(milliseconds: 300), () {
      if (!mounted) return;
      // One burst of typing is one step of the history and one compile, not one per keystroke.
      _documentHistory.record(text);
      _compileDocumentText(text);
      setState(() {});
    });
  }

  // ---------------------------------------------------------------------------
  // Completion and correction at the caret
  // ---------------------------------------------------------------------------

  /// Reads the setup the completion offers: the device's block list and the fields' declared
  /// types (`scriptSetupFromDevice`). A device that does not answer leaves the setup empty, and
  /// the pane says so; nothing here guesses a block.
  Future<void> _loadSetup() async {
    try {
      final client = RegisterClient(deviceId: widget.deviceId);
      final read = await client.readBlocks();
      if (read == null) return;
      final layout = await client.readStaticFieldLayout();
      if (!mounted) return;
      setState(() {
        _setup = scriptSetupFromDevice(
          blocks: [
            for (final block in read.blocks)
              (type: block.type, name: block.name),
          ],
          layout: layout,
        );
        _completionText = null;
      });
      _refreshCompletion();
    } catch (error) {
      // A setup read that fails is not a page failure: the field still edits, and the pane offers
      // the text's own names with no register sites.
      AppDiagnostics.log('app', 'script editor: the block list could not be read: $error');
    }
  }

  /// The caret moved (or the controller was notified for another reason): refresh the offers.
  void _onCaretMoved() {
    if (!mounted) return;
    _refreshCompletion();
  }

  /// Recomputes the completion at the caret and the corrections of its line.
  ///
  /// Both are pure functions of the text and the setup ([scriptCompletionAt],
  /// [scriptCorrections]), cached by their inputs, so a rebuild caused by something else costs
  /// nothing and a keystroke costs one scan.
  void _refreshCompletion() {
    final text = _textController.text;
    final selection = _textController.selection;
    if (!selection.isValid || !selection.isCollapsed || text.isEmpty) {
      if (_completion != null && mounted) setState(() => _completion = null);
      return;
    }
    final caret = selection.baseOffset.clamp(0, text.length);
    if (_completionText != text || _completionCaret != caret) {
      final completion = scriptCompletionAt(text, caret, setup: _setup);
      _completionText = text;
      _completionCaret = caret;
      if (mounted) setState(() => _completion = completion);
    }
    if (_correctionsText != text) {
      _correctionsText = text;
      _correctionsFor = scriptCorrections(text, setup: _setup);
    }
    final line = '\n'.allMatches(text.substring(0, caret)).length + 1;
    final forLine = [
      for (final correction in _correctionsFor)
        if (correction.line == line) correction,
    ];
    if (!_sameCorrections(forLine, _corrections) && mounted) {
      setState(() => _corrections = forLine);
    }
  }

  static bool _sameCorrections(
    List<ScriptCorrection> a,
    List<ScriptCorrection> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].start != b[i].start ||
          a[i].end != b[i].end ||
          a[i].name != b[i].name) {
        return false;
      }
    }
    return true;
  }

  /// Accepting a completion: the partial word is replaced and the document is the result.
  void _acceptCompletion(ScriptCompletionItem item) {
    final completion = _completion;
    if (completion == null) return;
    _replaceDocument(
      insertCompletion(_textController.value, completion, item),
    );
  }

  /// Applying a correction is always the reader's act: the offer's reason was on screen, and this
  /// is the button under it. A correction with no replacement changes nothing.
  void _applyCorrection(ScriptCorrection correction) {
    _replaceDocument(applyCorrection(_textController.value, correction));
  }

  /// Writes [value] as the document: one history step, one compile, and the caret where the
  /// insertion left it - the same shape as a symbolic edit (`_applySymbolicEdit`).
  void _replaceDocument(TextEditingValue value) {
    if (value.text == _textController.text) return;
    _textController.value = value;
    setState(() {
      _documentText = value.text;
      _dirty = true;
    });
    // The offers described the old text; the listener's cache is keyed by the text, so clearing
    // it forces the next refresh to read the new document.
    _completionText = null;
    _correctionsText = null;
    _documentHistory.record(value.text);
    _compileDocumentText(value.text);
    _refreshCompletion();
  }

  /// Applies a symbolic edit to the SAME document the pane holds.
  ///
  /// The edit is a range replacement ([ScriptTextEdit]), so everything outside it is untouched;
  /// the pane's caret moves by the edit's own delta ([scriptShiftOffset]) rather than jumping, and
  /// the text is recorded once, so undo takes back the whole symbolic change in one step. Both
  /// views then read the new text: the symbolic rows are re-parsed from it, and the compile that
  /// places diagnostics runs on it.
  void _applySymbolicEdit(ScriptTextEdit edit) {
    final before = _textController.text;
    final text = edit.apply(before);
    final selection = _textController.selection;
    final after = !selection.isValid
        ? TextSelection.collapsed(
            offset: edit.start + edit.replacement.length,
          )
        : TextSelection(
            baseOffset: scriptShiftOffset(selection.baseOffset, edit),
            extentOffset: scriptShiftOffset(selection.extentOffset, edit),
          );
    _textController.value = TextEditingValue(
      text: text,
      selection: after,
      composing: TextRange.empty,
    );
    setState(() {
      _documentText = text;
      _dirty = true;
    });
    _documentHistory.record(text);
    _compileDocumentText(text);
  }

  /// Undo/redo over the one history both views share.
  void _undoDocument() {
    final previous = _documentHistory.undo();
    if (previous == null) {
      showNotice('Nothing to undo');
      return;
    }
    _restoreDocument(previous);
    showNotice('Undone');
  }

  void _redoDocument() {
    final next = _documentHistory.redo();
    if (next == null) {
      showNotice('Nothing to redo');
      return;
    }
    _restoreDocument(next);
    showNotice('Redone');
  }

  /// Shows [text] as the document without recording a new step: the history already holds it.
  void _restoreDocument(String text) {
    final selection = _textController.selection;
    final caret = selection.isValid
        ? math.min(selection.baseOffset, text.length)
        : text.length;
    _textController.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: caret),
      composing: TextRange.empty,
    );
    setState(() {
      _documentText = text;
      _dirty = true;
    });
    _compileDocumentText(text);
  }

  /// Puts the caret on a symbolic row's first line, so a row and its text are one place.
  void _selectSymbolicRow(ScriptSymbolicRow row) {
    final offset =
        _symbolicViewOf(_textController.text).offsetOf(row.lineStart, 1) ?? 0;
    _textController.selection = TextSelection.collapsed(offset: offset);
  }

  /// Compiles the document's text for the pane's diagnostics.
  ///
  /// The compile is the same one Upload runs (`compileScriptDocument`), so a diagnostic the pane
  /// shows is the diagnostic that would refuse the write, with the compiler's own name and line.
  void _compileDocumentText(String text) {
    final draft = _draft;
    if (!mounted || draft == null) return;
    final compile = compileScriptDocument(
      text,
      fields: _fields,
      properties: draft.properties,
    );
    final spans = scriptHighlightSpans(text);
    final placed = scriptDiagnosticSpans(
      text,
      compile.diagnostics,
      spans: spans,
    );
    setState(() {
      _textSpans = placed;
      _textRefusal = compile.ok ? null : compile.refusalText;
    });
    _textController.setDiagnostics(placed, highlight: spans);
    // The writer map is a fact about the SETUP, not about this text alone, so it is read beside
    // the compile and never part of it: the compile and the upload do not consult it, and a
    // conflict cannot refuse the save (Akyirr, 2026-12-06). It runs after the setState above, so
    // the pane's own diagnostics never wait for a file read.
    unawaited(_scanWriteConflicts(text));
  }

  /// Reads the setup's writer map and keeps the conflicts THIS script is part of.
  ///
  /// The other scripts are the sources the app holds for this device (`ScriptSourceStore.
  /// recordsFor`) - the same store the editor opens its own document from - so the map needs no
  /// device read. A script the app holds no text for is in the map as unmapped and is reported,
  /// never treated as a script with no writes.
  Future<void> _scanWriteConflicts(String text) async {
    try {
      await _sourceStore.load();
      final records = _sourceStore.recordsFor(_deviceKey);
      final mine = _fileName.toUpperCase();
      // The slot this document runs in: the caller's for a loaded script, otherwise the one its
      // own record states (a body's Properties word carries its slot), and the file id last.
      final own = records[mine];
      final slot = widget.slot ?? (own == null || own.slot < 0 ? widget.fileId : own.slot);
      final map = buildScriptWriterMap([
        // The document as it stands in the pane, so a typed store is compared before it is saved.
        ScriptWriterSource(slot: slot, name: widget.name, text: text),
        for (final entry in records.entries)
          if (entry.key != mine)
            ScriptWriterSource(
              slot: entry.value.slot >= 0
                  ? entry.value.slot
                  : (scriptFileId(entry.key) ?? -1),
              name: entry.value.functionName.isEmpty
                  ? entry.key
                  : entry.value.functionName,
              text: entry.value.text,
            ),
      ]);
      if (!mounted) return;
      setState(() {
        _writeConflicts = map.conflictsOf(slot);
        _writeScanned = map.writers.where((w) => w.mapped).length;
      });
    } catch (_) {
      // A scan that cannot read the store leaves the last answer alone: this is advice, and an
      // advice card that cannot be built says nothing rather than claiming the script is alone.
    }
  }

  /// Selects a diagnostic's span in the pane, so the row a reader taps and the underline are the
  /// same range.
  void _selectDiagnostic(ScriptDiagnosticSpan placed) {
    _textController.selection = TextSelection(
      baseOffset: placed.offset,
      extentOffset: placed.end,
    );
  }

  // ---------------------------------------------------------------------------
  // Persistence / validity
  // ---------------------------------------------------------------------------

  Future<void> _save() async {
    final draft = _draft;
    if (draft == null) return;
    if (!await _ensureValid(draft)) return;
    final document = _document(draft);
    final text = document.text;
    if (text == null) {
      await _refuseCompile(document.refusal ?? 'the document has no text');
      return;
    }
    setState(() => _busy = true);
    // The document's TEXT is compiled (`script_write.dart` -> `compileScriptDocument`): a document
    // that does not prove out refuses by name before the storage write runs, so the device keeps
    // the file it already holds. There is no second path and no draft-compile fallback, and the
    // text is the pane's own text when the user typed one (`_document`).
    final ScriptTextWrite result;
    try {
      result = await writeScriptText(
        text,
        fields: await _scriptFields(draft),
        properties: draft.properties,
        write: (image) => _storage.writeFile(_fileName, image),
      );
    } on ScriptDocumentRefusal catch (e) {
      await _refuseCompile(e.text);
      return;
    }
    if (!mounted) return;
    if (!result.ok) {
      await _refuseCompile(result.refusalText);
      return;
    }
    setState(() {
      _busy = false;
      if (result.written) {
        _dirty = false;
        // The Bytecode card shows the file the device now holds.
        _image = result.image;
      }
    });
    if (result.written) {
      // The source this save compiled IS its text (`script_source_store.dart`), so even a document
      // the user typed is kept: reopening compiles the same text to the same bytes. A draft the
      // language cannot state as a text keeps no record, which `_rememberSource` logs.
      await _rememberSource(text, draft, result.image!);
    }
    showNotice(result.written ? 'Uploaded $_fileName' : 'Upload failed');
    if (result.written && widget.loaded && mounted) {
      final reload = await confirmDialog(
        context,
        title: 'Apply live',
        body: 'Reload the script to apply the changes on the device?',
        confirmLabel: 'Reload',
      );
      if (reload) await _reloadLive();
    }
  }

  /// The Register field metadata the text compile resolves a `@Block.Field` against, keyed by the
  /// written reference (`@12.2`, `Script Language.md:96`).
  ///
  /// The compile resolves a field against the DEVICE's metadata, never a guess (`:104`), so the
  /// editor reads it: the script's own declarations carry it already, and every other field the
  /// body names is looked up in the device's static layout, one targeted read each when the
  /// layout does not cover it (a field of a non-zero instance).
  Map<String, ScriptFieldBinding> _fields = const {};

  /// The field metadata already read, by `BlockInfo` word, so a re-save does not read the same
  /// field again.
  final Map<int, ScriptFieldBinding> _fieldsByInfo = {};

  static String _fieldKey(int info) => '@${(info >> 22) & 0x3FF}.${(info >> 8) & 0xFF}';

  /// The field map the text compile needs for [draft]: its own bindings plus the metadata of every
  /// `BlockInfo` constant its body names.
  Future<Map<String, ScriptFieldBinding>> _scriptFields(ScriptDraft draft) async {
    final out = <String, ScriptFieldBinding>{};
    // A script opened from its own RECORD has text and no declarations, so there are no bindings
    // to read off a draft: its links are resolved against the device's own metadata, exactly as a
    // restore compiles an archived document.
    if (_textSourced) out.addAll(await _deviceFields());
    void add(ScriptFieldBinding binding) {
      out[_fieldKey(binding.target)] = binding;
      _fieldsByInfo[binding.target] = binding;
    }

    for (final v in [...draft.inputs, ...draft.outputs]) {
      final binding = v.binding;
      if (binding != null) add(binding);
    }
    final wanted = <int>{
      for (final c in draft.constants)
        if (c.type == DataType.blockInfo) uint32FromBytes(c.value),
    };
    final missing = [
      for (final info in wanted)
        if (!out.containsKey(_fieldKey(info))) info,
    ];
    if (missing.isNotEmpty) {
      try {
        final client = RegisterClient(deviceId: widget.deviceId);
        final layout = await client.readStaticFieldLayout();
        for (final info in missing) {
          final known = _fieldsByInfo[info];
          if (known != null) {
            add(known);
            continue;
          }
          final type = (info >> 22) & 0x3FF;
          final field = (info >> 8) & 0xFF;
          final entry = layout[type]?.where((e) => e.field == field).firstOrNull;
          if (entry != null) {
            add(
              ScriptFieldBinding(
                target: info,
                name: 'block$type.$field',
                type: entry.type,
                size: entry.size,
              ),
            );
            continue;
          }
          // The layout covers instance 0; a field of another instance is one targeted read.
          final read = await client.readBlockField(
            type,
            (info >> 16) & 0x3F,
            field,
            info & 0xFF,
          );
          if (read != null) {
            add(
              ScriptFieldBinding(
                target: info,
                name: 'block$type.$field',
                type: read.meta.type,
                size: read.meta.size,
              ),
            );
          }
        }
      } catch (e) {
        // A field the device did not answer for stays out of the map, and the compile refuses it
        // by name with the line it stands on - never a guessed type or size.
        AppDiagnostics.log(
          'app',
          'Could not read the field metadata $_fileName names: $e',
        );
      }
    }
    _fields = out;
    return out;
  }

  /// The device's own field metadata, keyed by both written `Block.Field` and `@T.F`, or empty
  /// when the device does not answer its block list.
  ///
  /// Read through the one walk that decides which fields a device has and how they are named
  /// (`walkDeviceBlocks`, the same one a capture uses), and cached for this open so every Check
  /// and Save resolves the same document against the same metadata. A device that does not answer
  /// leaves the map empty and the compile names the field it could not resolve - nothing guesses a
  /// `BlockInfo`.
  ///
  /// The walk IS the map (card t_537d3062): a script declares no fields of its own, so a text
  /// addresses only fields the register already holds - a dynamic block's rows or any static
  /// block's. There is no second read for a loaded slot's rows any more (firmware card
  /// t_0f9e4c89 removed them from the register); a text that names one is refused by name.
  Future<Map<String, ScriptFieldBinding>> _deviceFields() async {
    final cached = _deviceFieldMap;
    if (cached != null) return cached;
    try {
      final reg = RegisterClient(deviceId: widget.deviceId);
      final walk = await walkDeviceBlocks(reg);
      final map = walk == null
          ? <String, ScriptFieldBinding>{}
          : scriptFieldsForWalk(walk);
      _deviceFieldMap = map;
      for (final binding in map.values) {
        _fieldsByInfo[binding.target] = binding;
      }
      return map;
    } catch (e) {
      AppDiagnostics.log(
        'app',
        'Could not read the field metadata $_fileName needs: $e',
      );
      _deviceFieldMap = const {};
      return const {};
    }
  }

  Map<String, ScriptFieldBinding>? _deviceFieldMap;

  /// Keeps the source this save compiled, keyed by the device's identity and the file name, so
  /// the file can be reopened for editing instead of refused as a compiled body.
  ///
  /// [text] is exactly what the compile read, and the record is the archive's own script entry:
  /// the document plus the facts outside it (the Properties words with the slot they name, and the
  /// links as written). A draft the language cannot state as a text (a declared function table, a
  /// `wait`, a raw call) keeps no record - logged, never a second shape - and its script falls back
  /// to the read-only body view on the next open.
  ///
  /// Called only after the storage write accepted the image: the hash recorded is the one of the
  /// bytes the device now holds, so a later reopen can tell whether it still describes them. A
  /// store that cannot be written does not fail the upload - the file is on the device - but it is
  /// logged rather than dropped silently.
  Future<void> _rememberSource(
    String text,
    ScriptDraft draft,
    List<int> image,
  ) async {
    final record = ScriptSourceRecord.fromText(
      text,
      bodyHash: scriptBodyHash(image),
      // The slot the compile wrote into the header, which is what the record has to reproduce.
      slot: ScriptSourceRecord.slotOfProperties(draft.properties),
      functionName: draft.functionName,
      properties: draft.properties,
      links: scriptLinksOf(draft),
    );
    if (record == null) {
      AppDiagnostics.log(
        'app',
        'the source of $_fileName is not a document (its text is empty), so no source was '
            'kept: reopening it will show the read-only body.',
      );
      return;
    }
    try {
      await _sourceStore.put(_deviceKey, _fileName, record);
    } catch (e) {
      AppDiagnostics.log(
        'app',
        'Could not keep the source of $_fileName: $e. Reopening it will show the '
            'read-only body.',
      );
    }
  }

  /// Reports a compile refusal by name and leaves the stored file untouched: nothing was sent.
  Future<void> _refuseCompile(String text) async {
    if (!mounted) return;
    setState(() {
      _busy = false;
      _errors = [text];
    });
    await showTamuDialog<void>(
      context,
      title: 'Cannot upload',
      body: Text(text),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('OK'),
        ),
      ],
    );
  }

  /// The assemble-time validation (Docs/Services/Script.md "Validation": block-end matching and
  /// type/size correctness, plus the assembly-time function checks - a cyclic call graph or
  /// nesting past the call-depth cap, Docs "Functions and Macros"). One list for both callers: the
  /// Check action that reports it and the upload path that refuses on it.
  ///
  /// The compile step's own refusal (`ScriptDocumentRefusal` from the printer, or the compile's
  /// named fault) is a problem too: a body that cannot be proven would be a file the loader
  /// rejects, so Check names it and the upload refuses on it instead of writing.
  List<String> _validate(ScriptDraft draft) {
    // A document the user typed is checked by compiling THAT text: the line model's validation
    // reads the draft's instructions, which are no longer this document, and two opinions about
    // two different documents is exactly what the pane exists to avoid.
    if (_documentText != null) return _compileTextProblems(draft);
    return [
      ...validateScriptLines(draft.lines, draft.validationContext),
      ...validateScriptFunctions(
        mainLines: draft.lines,
        functions: draft.functions,
      ),
      ..._compileProblems(draft),
    ];
  }

  /// The compile refusal as one named line, or empty when the draft compiles. The image is
  /// discarded here: the write path compiles the same text again to send it.
  ///
  /// It goes through the same door the upload does - `printScriptDraft` then
  /// `compileScriptDocument` - so Check and Upload can never disagree about a script.
  List<String> _compileProblems(ScriptDraft draft) {
    final document = _document(draft);
    final text = document.text;
    if (text == null) return [document.refusal ?? 'the document has no text'];
    return _compileProblemsOf(text, draft);
  }

  /// [text]'s own compile, as named lines: the same function the pane's diagnostics come from.
  List<String> _compileProblemsOf(String text, ScriptDraft draft) {
    final compile = compileScriptDocument(
      text,
      fields: _fields,
      properties: draft.properties,
    );
    if (compile.ok) return const [];
    return [
      compile.refusalText,
      for (final error in compile.errors) error.text,
    ].where((line) => line.isNotEmpty).toList();
  }

  /// The problems of the pane's own text, which is the whole of the validation when it was typed.
  List<String> _compileTextProblems(ScriptDraft draft) =>
      _compileProblemsOf(_textController.text, draft);

  /// Runs [_validate]. Returns true when clean; otherwise records the problems, surfaces them,
  /// and returns false so the script is not assembled/uploaded.
  Future<bool> _ensureValid(ScriptDraft draft) async {
    final errors = _validate(draft);
    setState(() => _errors = errors);
    if (errors.isEmpty) return true;
    if (!mounted) return false;
    await showTamuDialog<void>(
      context,
      title: 'Cannot upload',
      body: Text(
        '${errors.length} problem(s):\n\n'
        '${errors.map((e) => '• $e').join('\n')}',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('OK'),
        ),
      ],
    );
    return false;
  }

  /// Reloads the stored script into its slot. With [applyDraft] the current editor draft
  /// is written first, so "Update (reload live)" applies the unsaved edits instead of
  /// discarding them by re-reading the old file (Docs/App/Service views/Script.md:32).
  Future<void> _reloadLive({bool applyDraft = false}) async {
    if (applyDraft) {
      final draft = _draft;
      if (draft == null) return;
      if (!await _ensureValid(draft)) return;
      final document = _document(draft);
      final text = document.text;
      if (text == null) {
        await _refuseCompile(document.refusal ?? 'the document has no text');
        return;
      }
      final ScriptTextWrite result;
      try {
        result = await writeScriptText(
          text,
          fields: await _scriptFields(draft),
          properties: draft.properties,
          write: (image) => _storage.writeFile(_fileName, image),
        );
      } on ScriptDocumentRefusal catch (e) {
        await _refuseCompile(e.text);
        return;
      }
      if (!mounted) return;
      if (!result.ok) {
        await _refuseCompile(result.refusalText);
        return;
      }
      if (!result.written) {
        showNotice('Upload failed');
        return;
      }
      setState(() {
        _dirty = false;
        _image = result.image;
      });
      // Same rule as `_save`: the record is the text the write compiled.
      await _rememberSource(text, draft, result.image!);
    }
    await _client.unload(_slot);
    final ok = await _client.load(widget.fileId, _slot);
    if (!mounted) return;
    showNotice(ok ? 'Reloaded' : 'Reload failed');
    await _refresh();
  }

  Future<void> _unloadScript() async {
    final ok = await _client.unload(_slot);
    if (!mounted) return;
    showNotice(ok ? 'Unloaded' : 'Unload failed');
    if (ok && mounted) {
      setState(() => _dirty = false);
      Navigator.of(context).pop();
    }
  }

  void _check() {
    final draft = _draft;
    if (draft == null) return;
    final errors = _validate(draft);
    setState(() => _errors = errors);
    showNotice(
      errors.isEmpty ? 'Script is valid' : '${errors.length} problem(s) found',
    );
  }

  Future<void> _control(int action, {bool reset = false}) async {
    if (reset) await _client.moveToInstruction(_slot, 0);
    final ok = await _client.setAction(_slot, action);
    if (!mounted) return;
    showNotice(ok ? ScriptAction.label(action) : 'Command failed');
    await _refresh();
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  /// Why a body with no source here cannot be edited, in the one sentence the banner, the
  /// disabled control and the app bar's tooltips all show.
  String get _readOnlyReason =>
      'No source for $_fileName on this phone: this is the compiled body, shown read-only. '
      'Editing needs the source it was compiled from.';

  @override
  Widget build(BuildContext context) {
    final draft = _draft;
    final body = _body;
    final readOnlyReason = body == null ? null : _readOnlyReason;
    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final leave = await confirmDialog(
          context,
          title: 'Discard changes',
          body: 'This script has unsaved edits. Leave without uploading?',
          confirmLabel: 'Discard',
        );
        if (leave && mounted) {
          setState(() => _dirty = false);
          if (context.mounted) Navigator.of(context).pop();
        }
      },
      child: TamuPage(
        title: draft == null
            ? widget.name
            : 'Edit ${draft.functionName.isNotEmpty ? draft.functionName : widget.name}',
        actions: [
          IconButton(
            tooltip: 'Undo (both views)',
            icon: const Icon(Icons.undo),
            onPressed: draft == null || !_documentHistory.canUndo
                ? null
                : _undoDocument,
          ),
          IconButton(
            tooltip: 'Redo (both views)',
            icon: const Icon(Icons.redo),
            onPressed: draft == null || !_documentHistory.canRedo
                ? null
                : _redoDocument,
          ),
          IconButton(
            // A body with no source here has nothing to check or write: the reason is the
            // tooltip, so the control is disabled with the story rather than silently inert.
            tooltip: readOnlyReason ?? 'Check validity',
            icon: const Icon(Icons.rule),
            onPressed: draft == null ? null : _check,
          ),
          IconButton(
            tooltip: readOnlyReason ?? 'Upload (write the file)',
            icon: const Icon(Icons.upload_file),
            onPressed: draft == null || _busy ? null : _save,
          ),
          if (widget.loaded)
            IconButton(
              // Applying the draft needs a draft: a body with no source here has none.
              tooltip: readOnlyReason ?? 'Update (reload live)',
              icon: const Icon(Icons.sync),
              onPressed: draft == null || _busy
                  ? null
                  : () => _reloadLive(applyDraft: true),
            ),
          if (widget.loaded)
            IconButton(
              tooltip: 'Unload',
              icon: const Icon(Icons.eject),
              onPressed: _busy ? null : _unloadScript,
            ),
          PageActions.autoRefresh(
            control: this,
            onRefresh: _refresh,
            error: _loadError != null || _refreshFailed,
          ),
        ],
        // Loading covers both the initial read and the moment between the file
        // arriving and the draft being built; a failed read gets the retry state.
        // The failure copy and its Retry action belong to the error kind only:
        // the shell draws whatever it is handed for every kind, so the loading
        // frame would otherwise sit under "Could not load ..." with a Retry.
        state: _loadError != null
            ? StateKind.error
            : (_loading || (draft == null && body == null)
                  ? StateKind.loading
                  : null),
        stateProgress: _loadError != null
            ? null
            : (_wait ?? const WaitProgress('Preparing the editor')),
        stateMessage: _loadError == null ? null : 'Could not load $_fileName',
        stateDetails: _loadError,
        stateAction: _loadError == null
            ? null
            : FilledButton.icon(
                onPressed: _load,
                icon: const Icon(Icons.refresh),
                label: const Text('Retry'),
              ),
        floatingActionButton: _dirty
            ? FloatingActionButton.extended(
                onPressed: _busy ? null : _save,
                icon: const Icon(Icons.upload),
                label: const Text('Upload'),
              )
            : null,
        child: draft != null
            ? _editorBody(draft)
            : (body == null ? null : _bodyOnlyBody(body)),
      ),
    );
  }

  /// The editor's scrolling body: the section cards. Only reached once the draft
  /// is loaded (the page shows the loading/error state until then).
  Widget _editorBody(ScriptDraft draft) {
    return ListView(
      padding: const EdgeInsets.only(bottom: Spacing.xxl),
      children: [
        if (widget.loaded) _controlsCard(),
        if (!widget.loaded) _storedNotice(),
        if (_textSourced) _textSourceNotice(),
        _textCard(draft),
        // Two scripts writing one field is advice, not a refusal: the card names the other script
        // and its line and nothing on this page is disabled by it (Akyirr, 2026-12-06).
        if (_writeConflicts.isNotEmpty)
          _editorCard([
            ScriptConflictList(
              conflicts: _writeConflicts,
              scanned: _writeScanned,
            ),
          ]),
        _functionCard(draft),
        // The declaration and instruction cards describe a DRAFT. A script opened from its record
        // has a document instead, so those cards would be empty and would offer edits the save
        // does not read: the text is its source, and its document is what is compiled.
        if (!_textSourced) ...[
          _valueSection(draft, ScriptValueCategory.input),
          _valueSection(draft, ScriptValueCategory.output),
          _valueSection(draft, ScriptValueCategory.variable),
          _valueSection(draft, ScriptValueCategory.constant),
          _functionsCard(draft),
          _instructionsCard(draft),
        ],
        _bytecodeCard(),
        _validityCard(),
      ],
    );
  }

  /// Nesting depth of each instruction line (inside If/While blocks) for indentation.
  static List<int> _blockDepths(List<ScriptLine> lines) {
    final depths = <int>[];
    var depth = 0;
    for (final line in lines) {
      final d = line.def;
      final isEnd = d != null && d.category == catFlow && d.op == 2;
      if (isEnd && depth > 0) depth--;
      depths.add(depth);
      final isOpen =
          d != null && d.category == catFlow && (d.op == 0 || d.op == 1);
      if (isOpen) depth++;
    }
    return depths;
  }

  /// One line rendered as a readable Destination-Instruction-Operand row. Tapping a symbol
  /// changes it, tapping the instruction re-picks it, and the drag handle reorders lines.

  static String _tagged(String tag, String name, bool full) =>
      full ? '$tag $name' : name;

  /// Predefine label; [full] keeps the `Kind:` prefix (the line chip drops it).
  String _predefineLabel(int subtype, int value, {bool full = true}) {
    switch (subtype) {
      case preState:
        return _tagged('State', ScriptState.label(value), full);
      case preType:
        return _tagged('Type', dataTypeLabel(DataType.fromValue(value)), full);
      case preBool:
        return _tagged('Bool', value != 0 ? 'true' : 'false', full);
      case preChar:
        {
          final ch = value >= 32 && value < 127
              ? String.fromCharCode(value)
              : '\\x${value.toRadixString(16)}';
          return full ? "Char: '$ch'" : ch;
        }
      case preMathOp:
        {
          final op = scriptPredefineMathOps.firstWhere(
            (e) => e.$1 == value,
            orElse: () => (value, '?'),
          );
          return full
              ? '${_mathOpSymbol(value)} ${op.$2}'
              : _mathOpSymbol(value);
        }
      case preNumber:
        return full
            ? 'Number: ${((value >= 32768 ? value - 65536 : value) / 256).toStringAsFixed(3)}'
            : _numberLiteral(value);
      case preIndex:
      default:
        return _tagged('Index', '$value', full);
    }
  }

  /// Decimal rendering of a Q8.8 number literal.
  static String _numberLiteral(int value) {
    final q = value >= 32768 ? value - 65536 : value;
    final d = q / 256.0;
    return d == d.roundToDouble() ? '${d.toInt()}' : '$d';
  }

  /// Short symbol for a `Math op` predefine (used in expression labels).
  static String _mathOpSymbol(int op) => switch (op) {
    0 => '+',
    1 => '−',
    2 => '×',
    3 => '÷',
    4 => '%',
    5 => '^',
    6 => 'AND',
    7 => 'OR',
    8 => 'XOR',
    9 => 'NOT',
    12 => '==',
    13 => '!=',
    14 => '<',
    15 => '<=',
    16 => '>',
    17 => '>=',
    18 => '(',
    19 => ')',
    20 => 'dot',
    21 => 'cross',
    22 => 'size',
    23 => 'transpose',
    _ => '?',
  };

  String _named(List<ScriptDraftValue> list, int index) => index < list.length
      ? (list[index].name.isNotEmpty ? list[index].name : '#$index')
      : '?$index';

  Future<ScriptSymbol?> _pickSymbol(
    ScriptDraft draft, {
    required bool destination,
    ScriptInstructionDef? def,
    int? operandIndex,
  }) {
    return showTamuPicker<ScriptSymbol>(
      context,
      ScriptSymbolPicker(
        draft: draft,
        destination: destination,
        def: def,
        operandIndex: operandIndex,
        deviceId: widget.deviceId,
        nameOf: _symbolLabel,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Validity
  // ---------------------------------------------------------------------------

  Widget _validityCard() {
    final errors = _errors;
    if (errors == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return _editorCard([
      Text(
        errors.isEmpty ? 'Valid' : '${errors.length} problem(s)',
        style: theme.textTheme.titleSmall?.copyWith(
          color: errors.isEmpty ? kSuccess : kError,
        ),
      ),
      for (final e in errors)
        Padding(
          padding: const EdgeInsets.only(top: Spacing.xs),
          child: Text('• $e', style: theme.textTheme.bodySmall),
        ),
    ]);
  }
}
