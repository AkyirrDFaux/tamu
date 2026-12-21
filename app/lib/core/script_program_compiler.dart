part of 'script_compiler.dart';

/// A text compile's outcome: the front end's diagnostics, the warnings as a list, and the
/// compiled image when the text is a whole program.
///
/// `Docs/Services/Script Language.md:186` makes a warning something the caller SHOWS and still
/// writes the file, so [warnings] is a list on this result rather than a log line: the page that
/// compiles a script renders one notice per entry, and a test asserts the list.
class ScriptTextCompile {
  const ScriptTextCompile({required this.diagnostics, this.compiled});

  /// Every diagnostic the lexical pass, the parser and the checks raised, in that order.
  final List<ScriptDiagnostic> diagnostics;

  /// The compiled body, or null when an error refused the text.
  final ScriptCompiled? compiled;

  /// The refusals: nothing was written.
  List<ScriptDiagnostic> get errors => [
    for (final d in diagnostics)
      if (d.severity == ScriptDiagnosticSeverity.error) d,
  ];

  /// The warnings: the file is written and the caller shows these.
  List<ScriptDiagnostic> get warnings => [
    for (final d in diagnostics)
      if (d.severity == ScriptDiagnosticSeverity.warning) d,
  ];

  /// Whether the text compiled to an image.
  bool get ok => compiled != null;
}

/// Parses [text] as `Docs/Services/Script Language.md` states it and compiles it to a `SCR` image.
///
/// A lexical, grammatical or checked error leaves [ScriptTextCompile.compiled] null and every
/// error in [ScriptTextCompile.diagnostics]. A warning (`Script Language.md:186`: an undecidable
/// loop's trip count) never suppresses the image and travels in [ScriptTextCompile.warnings].
///
/// [fields] resolves each `Block.Field` a binding names to the device field it mirrors: the
/// `BlockInfo` word plus the field's own `DataType` and byte length, which the record's
/// `ValueInfo` states (`Script.md:317`). A binding whose field is absent from [fields] is refused
/// with [ScriptCompileFault.unresolvedBinding], never bound to a guessed word.
///
/// [blockKeys] is the device's block metadata, for the struct-binding check the front end runs
/// (`Script Language.md:102`).
///
/// [properties] is the header's Properties word (`Script.md:261-268`): load on boot, run on load,
/// function library and the load-on-boot slot.
///
/// Throws [ScriptCompileRefused] or [ScriptEmitRefused] when the text parses clean but cannot be
/// laid out: over the cell budget, over the stack, a call to a name the program does not declare,
/// or a name that is not declared at all.
ScriptTextCompile compileScriptText(
  String text, {
  Map<String, ScriptFieldBinding> fields = const {},
  List<ScriptBlockKeys> blockKeys = const [],
  int properties = 0,
  bool optimize = true,
}) {
  final parse = parseScriptText(text, blockKeys: blockKeys);
  final program = parse.program;
  if (program == null) {
    return ScriptTextCompile(diagnostics: parse.diagnostics);
  }
  final compiled = compileScriptProgram(
    program,
    fields: fields,
    properties: properties,
    optimize: optimize,
  );
  return ScriptTextCompile(diagnostics: parse.diagnostics, compiled: compiled);
}

/// Compiles an already-parsed [program], or throws [ScriptCompileRefused].
///
/// A caller that holds a tree gets the same lowering [compileScriptText] runs. Its loop warnings
/// are [scriptProgramWarnings].
ScriptCompiled compileScriptProgram(
  ScriptProgram program, {
  Map<String, ScriptFieldBinding> fields = const {},
  int properties = 0,
  bool optimize = true,
}) {
  final frontEnd = _ProgramFrontEnd(
    program: program,
    fields: fields,
    properties: properties,
  )..plan();
  return _Compiler(
    draft: ScriptDraft(),
    bindings: const [],
    functions: frontEnd.functions,
    fieldTypes: const {},
    fieldCells: const {},
    program: frontEnd,
    optimize: optimize,
  ).run();
}

/// Every loop warning the analysis wrote on [program], as a list (`Script Language.md:186`).
///
/// `parseScriptText` already carries the same warnings in its diagnostics; this is for a caller
/// that holds a tree the analysis has run on and wants the warnings alone.
List<ScriptDiagnostic> scriptProgramWarnings(ScriptProgram program) {
  final out = <ScriptDiagnostic>[];
  void walk(List<ScriptStatement> body) {
    for (final statement in body) {
      switch (statement) {
        case ScriptWhile loop:
          if (loop.termination == ScriptLoopTermination.undecidable) {
            out.add(_tripWarning(loop.line, loop.column, 'the `while` on line ${loop.line}'));
          }
          walk(loop.body);
        case ScriptForIndex loop:
          if (loop.termination == ScriptLoopTermination.undecidable) {
            out.add(_tripWarning(loop.line, loop.column, 'the `for` on line ${loop.line}'));
          }
          walk(loop.body);
        case ScriptForSelector loop:
          if (loop.termination == ScriptLoopTermination.undecidable) {
            out.add(
              _tripWarning(
                loop.line,
                loop.column,
                'the selector loop on line ${loop.line}',
              ),
            );
          }
          walk(loop.body);
        case ScriptIf branch:
          for (final arm in branch.branches) {
            walk(arm.body);
          }
          if (branch.elseBody != null) walk(branch.elseBody!);
        // An arm's body is statements (`Script Language.md:166-168`), so a loop written inside
        // one runs like a loop in a block and warns like one. The selector is an expression and
        // holds no loop, so it has nothing to walk here.
        case ScriptSwitch selection:
          for (final arm in selection.cases) {
            walk(arm.body);
          }
        default:
          break;
      }
    }
  }

  walk(program.statements);
  for (final function in program.functions) {
    walk(function.body);
  }
  return out;
}

ScriptDiagnostic _tripWarning(int line, int column, String loop) =>
    ScriptDiagnostic(
      name: ScriptDiagnostics.tripCount,
      severity: ScriptDiagnosticSeverity.warning,
      line: line,
      column: column,
      message:
          '$loop cannot have its trip count proven, so it is a warning and the file is still '
          'written (Script Language.md:186)',
    );

/// Packs a colour written as `0xAARRGGBB` into the one cell the language gives a `colour`
/// (`Script Language.md:79`: "R in the lowest byte, then G, B, A").
///
/// The written form puts alpha first because that is how a colour is written everywhere else in
/// the app (the value editor's RGBA hex field, the renderer's colour fields); the cell puts red
/// first because that is what the renderer reads. One function does the reorder, so the literal
/// path, the constant path and the decompiler cannot disagree about the byte order.
int scriptColourWord(int argb) =>
    ((argb >> 16) & 0xFF) |
    (((argb >> 8) & 0xFF) << 8) |
    ((argb & 0xFF) << 16) |
    (((argb >> 24) & 0xFF) << 24);

/// One declared value's cells as the lowering places them, or a named constant's data words.
///
/// [base] is an absolute cell index for every body (a function's frame base is added when the
/// slot is built for that body) and a data-word offset for a [isConstant] entry.
class _ProgramSlot {
  const _ProgramSlot(
    this.base,
    this.cells,
    this.type,
    this.name, {
    this.struct,
    this.isConstant = false,
    this.readOnly = false,
    this.alias,
  });

  final int base;
  final int cells;
  final ScriptType type;
  final String name;
  final ScriptStructDecl? struct;
  final bool isConstant;
  final bool readOnly;

  /// The field an alias slot stands for, so every access can read the field at the line it runs
  /// and write it back where the line stores (`Script Language.md:92`). Null for every other
  /// declaration.
  final _AliasCells? alias;

  _ProgramSlot element(int index, ScriptType elementType) => _ProgramSlot(
    base + index,
    1,
    elementType,
    '$name[$index]',
    isConstant: isConstant,
    readOnly: readOnly,
    alias: alias,
  );
}

/// One alias's field: the link that addresses it and the cells it spans.
///
/// An alias occupies **no script cells** (settled 2026-12-05): the name is an
/// address, so a read of it is a live `ReadField` and a store a live
/// `WriteField`, and `CellCount` counts only the body's own locals.
class _AliasCells {
  const _AliasCells({
    required this.field,
    required this.link,
    required this.cells,
  });

  /// The device field the alias names: its `BlockInfo`, length and metadata.
  final ScriptFieldBinding field;

  /// The link index covering the field's whole value, which `ReadField` and
  /// `WriteField` carry in the high byte of their parameter word.
  final int link;

  /// The field's length in cells.
  final int cells;
}

/// The cells one body has spoken for, and the offset of each declaration in it.
///
/// One plan per body: the main body's offsets are absolute cell indices, a function's are
/// relative to the frame base the layout picks. A declaration is keyed by its own node, so two
/// declarations that share a name in different blocks keep separate cells.
class _FramePlan {
  int used = 0;
  final Map<Object, int> offsets = {};

  int allocate(Object key, int cells) {
    final at = used;
    offsets[key] = at;
    used += cells;
    return at;
  }

  int offsetOf(Object key, int line) {
    final at = offsets[key];
    if (at == null) {
      throw StateError('the front end did not plan $key (line $line)');
    }
    return at;
  }
}

/// A block's names. A block declares its own variables (`Script Language.md:72`), so each block
/// opened while emitting gets a child scope and a shadowed name keeps its own cells.
class _Scope {
  _Scope(this.parent);

  final _Scope? parent;
  final Map<String, _ProgramSlot> _names = {};

  void declare(String name, _ProgramSlot slot) => _names[name] = slot;

  _ProgramSlot? lookup(String name) => _names[name] ?? parent?.lookup(name);
}

/// Where a statement is emitted: the body's function index (null for main) and its names.
class _Ctx {
  const _Ctx(this.frame, this.scope);

  final int? frame;
  final _Scope scope;
}

/// The integer key a block's `(type, instance)` pair is indexed by: the high 16 bits of a
/// `BlockInfo`, with the field and key bytes cleared.
int blockKey(int type, int instance) => (type << 6) | instance;

/// One block the metadata states: its address, the names the setup gives it, and every row the
/// table holds, by field and then by key.
///
/// The compile's `fields` map is flat - one spelling per field and per key - so the resolver
/// rebuilds the block/field/key structure from each binding's own `BlockInfo` and takes the names
/// from the map's `Block.Field` spellings. Nothing is invented: a field the setup names nowhere has
/// no name, which is why a number is its only address.
class _BlockView {
  _BlockView(this.type, this.instance);

  final int type;
  final int instance;

  /// The names the setup states for this block (normally one).
  final Set<String> names = <String>{};

  /// Every field index the block holds, with the names the setup gave it (empty when unnamed).
  final Map<int, Set<String>> fieldNames = <int, Set<String>>{};

  /// Folded field name -> the field indexes it names (more than one is an ambiguity).
  final Map<String, Set<int>> fieldIndexesByName = <String, Set<int>>{};

  /// field -> key -> the binding at that address.
  final Map<int, Map<int, ScriptFieldBinding>> rows =
      <int, Map<int, ScriptFieldBinding>>{};

  /// A dynamic block's rows are a table: every field/key is its own row, so a key always exists.
  bool get dynamic => isDynamicType(type) || isScriptType(type);

  /// The block's own name, when the setup states one.
  String get name => names.isEmpty ? '' : (names.toList()..sort()).first;

  /// The type word the register address prints for the block (`PWM`, `LED Display`).
  String get typeName => blockTypeLabel(type);

  /// The block as a refusal names it: its own name, else `Type[instance]` (the dynamic range by
  /// its global index, because one bank word would not name it).
  String get describe {
    if (name.isNotEmpty) return '"$name"';
    final index = dynamic ? globalIndexFor(type, instance) : instance;
    return '${blockTypeLabel(type)}[$index]';
  }

  /// The lowest key the field holds: an unkeyed reference to a multi-key field reads that one -
  /// the field is one record and its keys are that record's cells.
  int lowestKey(int field) {
    final keys = rows[field]!.keys.toList()..sort();
    return keys.first;
  }

  /// The field's stored name, when the setup gives one.
  String fieldName(int field) {
    final names = fieldNames[field];
    return names == null || names.isEmpty ? '' : (names.toList()..sort()).first;
  }

  /// `"Pupil" (f5), "Iris" (f6)` - or `f5, f6` for a block that names none.
  String fieldListText() {
    final fields = rows.keys.toList()..sort();
    return fields
        .map((field) {
          final name = fieldName(field);
          return name.isEmpty ? 'f$field' : '"$name" (f$field)';
        })
        .join(', ');
  }
}

/// The language front end a text compile lowers: the tree, the resolved device fields and the
/// header properties, plus the plan the compiler's cell allocation and emission read.
///
/// The plan runs once, before the compiler is built, because the layout that places the frames
/// needs each function's frame size and the emission needs the bases the layout produced.
class _ProgramFrontEnd {
  _ProgramFrontEnd({
    required this.program,
    required this.fields,
    required this.properties,
  });

  final ScriptProgram program;
  final Map<String, ScriptFieldBinding> fields;
  final int properties;

  /// Every block the metadata states, by the `(type, instance)` pair its `BlockInfo` carries.
  ///
  /// Built once from the flat `fields` map: each binding's own `BlockInfo` states the address, and
  /// the map's `Block.Field` spellings state the names. A block or field with no name spelling has
  /// no name - the resolver never invents one, which is why a number is the only address for it.
  late final Map<int, _BlockView> blocks = () {
    final out = <int, _BlockView>{};
    for (final entry in fields.entries) {
      final target = entry.value.target;
      final type = blockInfoType(target);
      final instance = blockInfoInstance(target);
      final field = blockInfoField(target);
      final key = blockInfoKey(target);
      final block = out.putIfAbsent(
        blockKey(type, instance),
        () => _BlockView(type, instance),
      );
      block.rows.putIfAbsent(field, () => <int, ScriptFieldBinding>{})[key] =
          entry.value;
      final spelling = entry.key;
      if (spelling.startsWith('@')) continue;
      final base = spelling.endsWith(']')
          ? spelling.substring(0, spelling.lastIndexOf('['))
          : spelling;
      final dot = base.indexOf('.');
      if (dot <= 0) continue;
      final blockName = base.substring(0, dot);
      final fieldName = base.substring(dot + 1);
      // The block's name stands even when the field's does not: the metadata can name a block
      // and leave a row unnamed, and only a stated name is a name. A name that begins with a
      // numeral cannot be written at all, so it is skipped (the store refuses it where names are
      // made).
      if (scriptAddressNameWritable(blockName)) block.names.add(blockName);
      // A name is a name because the metadata STATES it - a dynamic block's row name comes from
      // the block's `.DN_` file, which is the only place a dynamic name lives now (firmware card
      // t_4d44fe39). The walk passes '' for a row its file does not name, so a label like
      // `Field 7` never reaches this map, and a stored name that happens to read `Field 0` is
      // still the stored name the file states - not a label to filter out.
      if (scriptAddressNameWritable(fieldName)) {
        block.fieldNames.putIfAbsent(field, () => <String>{}).add(fieldName);
        block.fieldIndexesByName
            .putIfAbsent(foldScriptName(fieldName), () => <int>{})
            .add(field);
      }
    }
    return out;
  }();

  /// The blocks a written block NAME can mean. Two entries is an ambiguity the reference is
  /// refused for, never resolved to a pick.
  late final Map<String, List<_BlockView>> blocksByName = () {
    final out = <String, List<_BlockView>>{};
    for (final block in blocks.values) {
      for (final name in block.names) {
        out.putIfAbsent(foldScriptName(name), () => <_BlockView>[]).add(block);
      }
    }
    for (final list in out.values) {
      list.sort((a, b) => blockKey(a.type, a.instance) - blockKey(b.type, b.instance));
    }
    return out;
  }();

  /// The static blocks a written `Type[instance]` can name: the block type's own name, the same
  /// word the register address prints (`blockTypeLabel`), folded the one way.
  ///
  /// A dynamic block is deliberately absent: it is a table of its own and the text names it by
  /// the name its setup gives it, never by `Dynamic[n]` - one bank word would not say which of
  /// the four dynamic banks the instance belongs to.
  late final Map<String, List<_BlockView>> blocksByTypeName = () {
    final out = <String, List<_BlockView>>{};
    for (final block in blocks.values) {
      if (block.dynamic) continue;
      out
          .putIfAbsent(foldScriptName(block.typeName), () => <_BlockView>[])
          .add(block);
    }
    for (final list in out.values) {
      list.sort((a, b) => a.instance - b.instance);
    }
    return out;
  }();

  final Map<String, ScriptStructDecl> structs = {};
  final Map<String, int> functionIndex = {};
  final List<ScriptFunctionDecl?> bodies = [];
  final List<ScriptCompileFunction> functions = [];
  final List<_FramePlan> plans = [];
  final Map<int, List<int>> edges = {};

  /// The link descriptions the image carries, in table order: the index an
  /// access operand's high byte names. A link is an address, not a copy map -
  /// the field, its byte offset and its byte length, nothing else.
  final List<ScriptSourceBinding> bindings = [];

  /// The link index each `BlockInfo`/offset/length triple already has, so two
  /// uses of one field share its link instead of duplicating a description.
  final Map<String, int> _linkOf = {};

  /// One `alias` description record per field the script names: the name the text gave the field
  /// (`:=`) or empty when the text only ever stores into it inline, the field's `BlockInfo`, its
  /// length in cells and both names as stored. A field the script reads and writes is one
  /// declaration and so one record, because direction no longer decides what the metadata says.
  /// The record is what lets a view print `@Block.Field` for a field access and a text be rebuilt
  /// from the image alone.
  ///
  /// It is the APP'S VIEW of a field the script touches and of what the load validated - NOT a
  /// copy map: the link table states the address, the body reserves no cell for an alias, and
  /// the device treats this payload as opaque.
  final List<ScriptDescriptionEntry> aliases = [];

  /// The `BlockInfo` word of every field an alias record already names, so a field stored inline
  /// as well as aliased keeps the one record that carries its name.
  final Set<int> aliasInfos = {};

  /// The declared inputs' defaults, one entry per alias that writes `= value`: the image's
  /// input-default block, which the device never reads and the app seeds its Register from
  /// (`script_input_defaults.dart`).
  final List<ScriptDescriptionEntry> declaredDefaults = [];

  /// The compile-time view of each alias's field, derived from the metadata: an alias states no
  /// type (`Script Language.md:92`).
  final Map<ScriptAliasDecl, ScriptType> aliasTypes = {};

  /// Each alias's field: the link that addresses it and the cells it spans.
  final Map<ScriptAliasDecl, _AliasCells> aliasCells = {};

  /// The link index each inline store's field occupies.
  final Map<ScriptFieldStore, int> storeLinks = {};
  final Map<ScriptFieldStore, int> storeCells = {};
  final Map<ScriptFieldStore, DataType> storeTypes = {};

  final Map<String, _ProgramSlot> constants = {};

  /// The data words the named constants occupy, in declaration order.
  final List<int> data = [];

  /// The alias names the body stores into, collected once before the body is laid out, so a store
  /// into a read-only field is refused by name (`Script Language.md:104`).
  final Set<String> writtenAliases = {};

  /// Names whose value is a literal the compile can read: a `const` whose value is a literal, or a
  /// top-level variable declared with a literal initializer that no body stores into.
  ///
  /// `Script Language.md:186` proves "a `for` whose bound is a literal", and `:200`'s own example
  /// binds its limit to `index n = 4`; the analysis (`script_analysis.dart`) reads "a literal" as
  /// "known at compile time" the same way, so the lowering folds the same names. It only decides
  /// whether the loop is unrolled; the warning verdict belongs to the analysis.
  final Map<String, ScriptLiteral> literalValues = {};

  late final _FramePlan mainPlan;
  late _Scope mainScope;

  void plan() {
    for (final declaration in program.declarations) {
      if (declaration is ScriptStructDecl) structs[declaration.name] = declaration;
    }
    _fillLiteralValues();
    _scanStoredAliases();
    for (final declaration in program.functions) {
      functionIndex[declaration.name] = bodies.length;
      final plan = _FramePlan();
      var inCount = 0;
      for (final parameter in declaration.parameters) {
        final cells = cellsOfType(parameter.type, parameter.line);
        plan.allocate(parameter, cells);
        inCount += cells;
      }
      planBlock(declaration.body, plan);
      var outCount = 0;
      for (final result in declaration.results) {
        outCount += cellsOfType(result.type, result.line);
      }
      plans.add(plan);
      bodies.add(declaration);
      functions.add(
        ScriptCompileFunction(
          name: declaration.name,
          body: const [],
          locals: plan.used,
          inCount: inCount,
          outCount: outCount,
        ),
      );
    }

    edges[-1] = <int>[];
    for (var i = 0; i < functions.length; i++) {
      edges[i] = <int>[];
    }
    for (final declaration in program.declarations) {
      // A top-level declaration's initializer is a call site too (`Sample t = id(s)`).
      if (declaration is ScriptVarDecl && declaration.initializer != null) {
        _scanCalls(declaration.initializer!, edges[-1]!);
      }
    }
    _collectCalls(program.statements, edges[-1]!);
    for (var i = 0; i < bodies.length; i++) {
      _collectCalls(bodies[i]!.body, edges[i]!);
    }

    mainPlan = _FramePlan();
    for (final declaration in program.declarations) {
      switch (declaration) {
        case ScriptAliasDecl alias:
          _planAlias(alias);
        case ScriptConstDecl constant:
          _planConstant(constant);
        case ScriptVarDecl variable:
          mainPlan.allocate(variable, cellsOfType(variable.type, variable.line));
        default:
          break;
      }
    }
    planBlock(program.statements, mainPlan);
    if (mainPlan.used > scriptCellBudget) {
      throw ScriptCompileRefused(
        ScriptCompileFault.overCellBudget,
        mainPlan.used,
        'the main body declares ${mainPlan.used} cells; SCR_CELL_BUDGET is $scriptCellBudget',
      );
    }

    mainScope = _Scope(null);
    for (final declaration in program.declarations) {
      switch (declaration) {
        case ScriptAliasDecl alias:
          mainScope.declare(alias.name, _declaredSlot(alias));
        case ScriptVarDecl variable:
          mainScope.declare(variable.name, _declaredSlot(variable));
        case ScriptConstDecl constant:
          mainScope.declare(constant.name, constants[constant.name]!);
        default:
          break;
      }
    }
  }

  /// Collects every alias name the body stores into.
  ///
  /// An alias states no direction (`Script Language.md:92`), so the only thing the compile needs
  /// before laying the body out is whether a name is written at all: a store into a read-only
  /// field has to be refused by name rather than written to fail at load
  /// (`Script Language.md:104`). A store into a member or an element of the name (`s[0] = 1`) is a
  /// store into the field.
  void _scanStoredAliases() {
    void target(ScriptTarget t) {
      if (t is ScriptLvalue) writtenAliases.add(t.name.name);
    }

    void body(List<ScriptStatement> statements) {
      for (final statement in statements) {
        switch (statement) {
          case ScriptAssign assign:
            target(assign.target);
          case ScriptResultAssign assign:
            for (final t in assign.targets) {
              target(t);
            }
          case ScriptForIndex loop:
            target(loop.stepTarget);
            body(loop.body);
          case ScriptIf branch:
            for (final arm in branch.branches) {
              body(arm.body);
            }
            final elseBody = branch.elseBody;
            if (elseBody != null) body(elseBody);
          case ScriptWhile loop:
            body(loop.body);
          case ScriptForSelector loop:
            body(loop.body);
          // An arm's body is a statement list (`Script Language.md:166-168`), so a store written
          // inside one is a store: the field it names is written whichever arm runs. Nothing else
          // in a `switch` can hold one - the selector is an expression and an arm's value is a
          // literal (`:43`).
          case ScriptSwitch selection:
            for (final arm in selection.cases) {
              body(arm.body);
            }
          default:
            break;
        }
      }
    }

    body(program.statements);
    for (final function in program.functions) {
      body(function.body);
    }
  }

  /// The names whose value the lowering can read at compile time, for a loop bound.
  void _fillLiteralValues() {
    final stored = <String>{};
    void scan(List<ScriptStatement> body) {
      for (final statement in body) {
        switch (statement) {
          case ScriptAssign assign:
            if (assign.target.name.member == null) {
              stored.add(assign.target.name.name);
            }
          case ScriptResultAssign assign:
            for (final target in assign.targets) {
              if (target is ScriptLvalue && target.name.member == null) {
                stored.add(target.name.name);
              }
            }
          case ScriptIf branch:
            for (final arm in branch.branches) {
              scan(arm.body);
            }
            if (branch.elseBody != null) scan(branch.elseBody!);
          case ScriptWhile loop:
            scan(loop.body);
          case ScriptForIndex loop:
            if (loop.stepTarget.name.member == null) {
              stored.add(loop.stepTarget.name.name);
            }
            scan(loop.body);
          case ScriptForSelector loop:
            scan(loop.body);
          // An arm's body is statements, so a store written inside one is a store: the name's
          // declared literal is no longer the value the body leaves in it.
          case ScriptSwitch selection:
            for (final arm in selection.cases) {
              scan(arm.body);
            }
          default:
            break;
        }
      }
    }

    scan(program.statements);
    for (final declaration in program.functions) {
      scan(declaration.body);
    }
    for (final declaration in program.declarations) {
      switch (declaration) {
        case ScriptConstDecl constant:
          if (_scalarLiteral(constant.value) != null &&
              !stored.contains(constant.name)) {
            literalValues[constant.name] = _scalarLiteral(constant.value)!;
          }
        case ScriptVarDecl variable:
          final literal = variable.initializer == null
              ? null
              : _scalarLiteral(variable.initializer!);
          if (literal != null && !stored.contains(variable.name)) {
            literalValues[variable.name] = literal;
          }
        default:
          break;
      }
    }
  }

  ScriptLiteral? _scalarLiteral(ScriptExpression expression) {
    if (expression is ScriptLiteral) return expression;
    if (expression is ScriptUnary && expression.op == ScriptUnaryOp.negate) {
      final inner = expression.operand;
      if (inner is ScriptLiteral && inner.number != null) {
        return ScriptLiteral(
          inner.line,
          inner.column,
          kind: inner.kind,
          source: '-${inner.source}',
          number: -inner.number!,
        );
      }
    }
    return null;
  }

  _ProgramSlot _declaredSlot(ScriptDeclaration declaration) {
    final (name, type, readOnly) = switch (declaration) {
      ScriptAliasDecl alias => (
        alias.name,
        aliasTypes[alias]!,
        false,
      ),
      ScriptVarDecl variable => (variable.name, variable.type, false),
      _ => throw StateError('not a value declaration'),
    };
    // An alias reserves no cell: its base is -1 on purpose, so any path that
    // still tries to Push or Store it fails loudly instead of reading a cell the
    // field never filled.
    final base = declaration is ScriptAliasDecl
        ? -1
        : mainPlan.offsetOf(declaration, declaration.line);
    return _ProgramSlot(
      base,
      cellsOfType(type, declaration.line),
      type,
      name,
      struct: type.kind == ScriptTypeKind.named ? structs[type.name] : null,
      readOnly: readOnly,
      alias: declaration is ScriptAliasDecl ? aliasCells[declaration] : null,
    );
  }

  int cellsOfType(ScriptType type, int line) {
    switch (type.kind) {
      case ScriptTypeKind.number:
      case ScriptTypeKind.indexCell:
      case ScriptTypeKind.bool:
      case ScriptTypeKind.colour:
      case ScriptTypeKind.uint32:
        return 1;
      case ScriptTypeKind.unknown:
        // One cell, whose own type is not stated: it is a raw word, so it has no size beyond the
        // cell and cannot appear where a shape is required (`Script Language.md` "Types", card
        // t_e3198576).
        return 1;
      case ScriptTypeKind.vector:
        return type.vectorLength ?? 0;
      case ScriptTypeKind.matrix:
        final rows = type.matrixRows ?? 0;
        final columns = type.matrixColumns ?? 0;
        if (rows < 1 || columns < 1) {
          malformed(line, '${type.text} holds no cells');
        }
        return rows * columns;
      case ScriptTypeKind.named:
        final struct = structs[type.name];
        if (struct == null) {
          malformed(line, 'the type "${type.name}" is not declared');
        }
        return struct.fields.length;
    }
  }

  Never malformed(int line, String problem) => throw ScriptCompileRefused(
    ScriptCompileFault.malformedSource,
    line,
    'line $line: $problem',
  );

  void planBlock(List<ScriptStatement> body, _FramePlan plan) {
    for (final statement in body) {
      switch (statement) {
        case ScriptVarDecl variable:
          plan.allocate(variable, cellsOfType(variable.type, variable.line));
        case ScriptFieldStore store:
          _planFieldStore(store);
        case ScriptIf branch:
          for (final arm in branch.branches) {
            planBlock(arm.body, plan);
          }
          if (branch.elseBody != null) planBlock(branch.elseBody!, plan);
        case ScriptWhile loop:
          planBlock(loop.body, plan);
        case ScriptForIndex loop:
          plan.allocate(_counterKey(loop), 1);
          planBlock(loop.body, plan);
        case ScriptForSelector loop:
          plan.allocate(_elementKey(loop), cellsOfType(loop.elementType, loop.line));
          plan.allocate(_indexKey(loop), 1);
          planBlock(loop.body, plan);
        case ScriptSwitch selection:
          // The selector is evaluated once and stored, so a call in it runs once even though
          // every case compares it (`Script Language.md:168`: one comparison per case).
          plan.allocate(selection, 1);
          for (final arm in selection.cases) {
            planBlock(arm.body, plan);
          }
        default:
          break;
      }
    }
  }

  /// Plans one `name := @Block.Field`: the name's cells, the alias record that names the field and
  /// the binding records the body's own use of the name needs.
  ///
  /// The field is resolved against the metadata the compile was given and never guessed
  /// (`Script Language.md:104`): a field the device does not have is
  /// [ScriptCompileFault.unresolvedBinding] and the declaration. The type comes from that metadata
  /// too, because an alias states none (`Script Language.md:92`).
  void _planAlias(ScriptAliasDecl alias) {
    final field = _resolveField(
      alias.field,
      alias.line,
      'the field the alias "${alias.name}" names',
    );
    final type = _aliasTypeView(field, alias);
    final cells = cellsOfType(type, alias.line);
    if (cells > scriptDescriptionAliasMaxCells) {
      // The alias record states the field's cell count as a `uint16`. A bigger field has no
      // record that can name it, so the compile says so instead of writing a wrapped count.
      throw ScriptCompileRefused(
        ScriptCompileFault.bindingTooLarge,
        alias.line,
        'the alias "${alias.name}" names ${alias.field.atText}, ${field.size} B, and an alias '
        'record states its cell count as a uint16: it cannot state more than '
        '$scriptDescriptionAliasMaxCells cells, so the compile refuses rather than write a '
        'truncated length',
      );
    }
    aliasTypes[alias] = type;
    final access = _AliasCells(field: field, link: linkFor(field), cells: cells);
    aliasCells[alias] = access;
    final declared = alias.defaultValue;
    if (declared != null) {
      // The declaration and the field are one thing, so the default belongs to the FIELD: its
      // cells are written exactly as a constant of the field's own type would be, and they travel
      // in the image's input-default block.
      declaredDefaults.add(
        ScriptDescriptionEntry.declaredDefault(
          blockInfo: field.target,
          words: _constantWords(type, declared, alias.line),
        ),
      );
    }
    if (writtenAliases.contains(alias.name) && field.readOnly) {
      throw ScriptCompileRefused(
        ScriptCompileFault.readOnlyBinding,
        alias.line,
        'the alias "${alias.name}" is stored into, and ${alias.field.atText} is read-only: the '
        'write cannot succeed (Script Language.md:104)',
      );
    }
    _recordAlias(
      field: field,
      name: alias.name,
      cells: cells,
      fieldName: _recordFieldName(alias.field, field),
      blockName: _recordBlockName(alias.field, field),
    );
  }

  /// The field name an alias record states for [ref]'s field: the written name, or the one the
  /// setup states for that field, or empty when it has none.
  ///
  /// A walk's `Field 7` label is not a name, so a numerically addressed field records the name the
  /// metadata gives it. A caller that reproduces an image (the decompiler) states the record's own
  /// name on the binding; that is its metadata, not a label this compile made.
  String _recordFieldName(ScriptFieldRef ref, ScriptFieldBinding field) {
    final written = ref.field;
    if (written != null) return foldScriptName(written);
    final block = blocks[blockKey(
      blockInfoType(field.target),
      blockInfoInstance(field.target),
    )];
    final stored = block?.fieldName(blockInfoField(field.target)) ?? '';
    return stored.isNotEmpty ? stored : field.name;
  }

  /// The block name an alias record states: the written name, or the one the setup states for the
  /// block, or empty when it states none.
  ///
  /// A record that carries the setup's own name reads back as `@Block.Field`, which is the address
  /// a person can edit; a block the setup names nowhere records the empty name and a view prints
  /// the structural `block<type>.<instance>`.
  String _recordBlockName(ScriptFieldRef ref, ScriptFieldBinding field) {
    final written = ref.block;
    if (written != null) return foldScriptName(written);
    final block = blocks[blockKey(
      blockInfoType(field.target),
      blockInfoInstance(field.target),
    )];
    return block?.name ?? '';
  }

  /// The link index for [field]'s byte range [offset, offset + length): created
  /// on first use and shared by every later use of the same range, so the link
  /// table states each address once and the access operands index it.
  int linkFor(ScriptFieldBinding field, {int offset = 0, int? length}) {
    final bytes = length ?? field.size;
    final key = '${field.target}:$offset:$bytes';
    final existing = _linkOf[key];
    if (existing != null) return existing;
    final index = bindings.length;
    bindings.add(
      ScriptSourceBinding(
        target: field.target,
        offset: offset,
        length: bytes,
      ),
    );
    _linkOf[key] = index;
    return index;
  }

  /// Adds an alias record for [field], unless one already names it.
  ///
  /// A field the text aliases AND stores into inline is one field, so it carries the one record
  /// that has a name; the inline store alone leaves the name empty (`Script Language.md:96`).
  void _recordAlias({
    required ScriptFieldBinding field,
    required String name,
    required int cells,
    required String fieldName,
    required String blockName,
  }) {
    if (!aliasInfos.add(field.target)) return;
    aliases.add(
      ScriptDescriptionEntry.alias(
        blockInfo: field.target,
        count: cells,
        name: name,
        fieldName: fieldName,
        blockName: blockName,
      ),
    );
  }

  /// The compile-time view of an alias's field, from the field's own metadata.
  ///
  /// `Script Language.md:92`: an alias carries no type, because it is the field. A field of one
  /// cell is that cell's type; a field of several is that many `number` cells, addressed by
  /// subscript. A field a script cannot hold as cells - `Text`, a name, a dictionary marker - is
  /// refused rather than viewed as something it is not.
  ScriptType _aliasTypeView(ScriptFieldBinding field, ScriptAliasDecl alias) {
    final dataType = DataType.fromValue(field.type);
    final supported =
        dataType == DataType.number ||
        dataType == DataType.integer ||
        // A `Uint32` row (`PWM` field 1 `Duty`, a 0-100 % duty cycle) is its own type: one cell
        // holding the field's raw 32-bit word, exactly as the Register reports it (card
        // t_537d3062, G3).
        dataType == DataType.uint32 ||
        dataType == DataType.bool_ ||
        dataType == DataType.colour ||
        dataType == DataType.vector ||
        dataType == DataType.matrix ||
        // An `Enum` row is a 1-byte index in a cell by the same rule as a `bool`: one cell whose
        // low byte is the value (`ScrCellSpan`). A cross-script link needs it - a script's `Emote`
        // input is declared `Enum` - and the device's own `SetEntry` accepts the write.
        dataType == DataType.enum_;
    if (!supported) {
      throw ScriptCompileRefused(
        ScriptCompileFault.bindingType,
        alias.line,
        'the alias "${alias.name}" names ${alias.field.atText}, a ${dataType.word} field: a '
        'script holds number, index, bool and colour cells, so this one has no view to compile '
        'against (Script Language.md:24-25)',
      );
    }
    final cells = _cellsOfField(
      field,
      alias.line,
      'the alias "${alias.name}" names ${alias.field.writtenAt}',
    );
    if (cells > 1) return ScriptType.vector(cells);
    return switch (dataType) {
      DataType.number => const ScriptType.number(),
      DataType.integer => const ScriptType.index(),
      // 1:1 with the register: the field's four bytes ARE the cell, so there is no `index` view
      // and no conversion (card t_537d3062, G3).
      DataType.uint32 => const ScriptType.uint32(),
      DataType.bool_ => const ScriptType.bool(),
      DataType.colour => const ScriptType.colour(),
      DataType.enum_ => const ScriptType.index(),
      _ => ScriptType.vector(cells),
    };
  }

  /// The cells a field holds, from its byte size.
  ///
  /// `ScriptFile.h`'s `ScrCellSpan` is `(size + 3) / 4`: a cell is four bytes and a container has no
  /// padding, so a one-byte `bool` row is ONE cell whose low byte is the value and a 2x3 matrix
  /// field (24 B, no prefix) is six. The link keeps the field's own byte length, so the copy the
  /// interpreter makes is
  /// `min(cells * 4, size)` bytes by construction (`ScrCellsFromBytes`/`ScrBytesFromCells` take the
  /// link's length), which is what lets a link to a one-byte keyed row (`@Left_Eye.Field_11.0`, a
  /// `bool`) name a real address instead of being refused as unaligned. A field with no bytes
  /// holds nothing to read or write and is refused.
  int _cellsOfField(ScriptFieldBinding field, int line, String what) {
    if (field.size < 1) {
      throw ScriptCompileRefused(
        ScriptCompileFault.bindingType,
        line,
        '$what, whose size is ${field.size} B: a field a script holds has at least one cell '
        '(Script.md:317)',
      );
    }
    return (field.size + 3) ~/ 4;
  }

  /// Plans one inline store: the data word its field's `BlockInfo` occupies and the record with no
  /// name.
  ///
  /// The store carries no cell and no binding record: it writes the field where the line stands
  /// (`Script Language.md:96`), so the body holds the one access and the alias record says what
  /// field that access named.
  void _planFieldStore(ScriptFieldStore store) {
    final field = _resolveField(
      store.field,
      store.line,
      'the field this store names',
    );
    final dataType = DataType.fromValue(field.type);
    final cells = _cellsOfField(
      field,
      store.line,
      'the store names ${store.field.writtenAt}',
    );
    final supported =
        dataType == DataType.number ||
        dataType == DataType.integer ||
        // A `Uint32` row is a 32-bit integer cell, so a store to it is exact (card t_537d3062,
        // G3); its fractional literal is refused by `_literal`'s whole-index rule, never rounded.
        dataType == DataType.uint32 ||
        dataType == DataType.bool_ ||
        dataType == DataType.colour ||
        dataType == DataType.vector ||
        dataType == DataType.matrix ||
        // One cell whose low byte is the value, exactly as a `bool` (see `_cellsOfField`).
        dataType == DataType.enum_;
    if (!supported) {
      throw ScriptCompileRefused(
        ScriptCompileFault.bindingType,
        store.line,
        'the store names ${store.field.atText}, a ${dataType.word} field: a script holds number, '
        'index, bool and colour cells, so this one cannot be written from a script '
        '(Script Language.md:24-25)',
      );
    }
    if (field.readOnly) {
      throw ScriptCompileRefused(
        ScriptCompileFault.readOnlyBinding,
        store.line,
        'this store writes ${store.field.atText}, which is read-only: the write cannot succeed '
        '(Script Language.md:104)',
      );
    }
    storeLinks[store] = linkFor(field);
    storeCells[store] = cells;
    storeTypes[store] = cells > 1 ? DataType.number : dataType;
    _recordAlias(
      field: field,
      name: '',
      cells: cells,
      fieldName: _recordFieldName(store.field, field),
      blockName: _recordBlockName(store.field, field),
    );
  }

  /// The device field [ref] names, or the named refusal when the metadata holds none.
  ///
  /// Every route ends at one `BlockInfo`: a block's own name and a static `Type[instance]` are
  /// compared by `foldScriptName` (every `_` is the space the stored name holds, nothing collapsed
  /// - `Register.md`, names of blocks and fields); the numbers are read as the levels of the word
  /// (`type.instance.field.key`). The routes can be mixed per component, so the block and the
  /// field resolve independently and each refusal names the component that failed AND what the
  /// metadata does hold.
  ///
  /// A KEYED reference names one key of that record. The field is resolved first, exactly as
  /// above, and the key is then a second lookup in the field's own rows. The key's `BlockInfo`
  /// carries the key byte, so the access that follows is an ordinary link: one address, one
  /// length, one type.
  ScriptFieldBinding _resolveField(ScriptFieldRef ref, int line, String what) {
    final candidates = _resolveBlocks(ref, line, what);
    _BlockView? block;
    int? field;
    for (final candidate in candidates) {
      final resolved = _fieldIndexIn(candidate, ref, line, what);
      if (resolved != null) {
        block = candidate;
        field = resolved;
        break;
      }
    }
    if (block == null || field == null) {
      final viewed = candidates.first;
      final named = ref.field;
      final why = viewed.names.isEmpty
          ? 'the setup states no name for it, so only its number addresses it'
          : 'a field the register does not hold is not an address, so the reference is refused '
                'rather than guessed';
      throw ScriptCompileRefused(
        ScriptCompileFault.unresolvedBinding,
        line,
        // A keyed reference is named with its key: the field AND the key are what a reader has
        // to change, and a report that says only the field leaves the key to guesswork (card
        // t_537d3062, item 3).
        '$what, ${ref.writtenAt}, names '
        '${named == null ? 'field ${ref.fieldIndex}' : 'the field "$named"'} of '
        '${viewed.describe}, and that block holds ${viewed.fieldListText()} '
        '(Script Language.md:104): $why',
      );
    }
    final rows = block.rows[field]!;
    if (!ref.keyed) return rows[block.lowestKey(field)]!;
    // A key written as a SUBSCRIPT on a field that holds one value is refused as that first: the
    // field is what cannot hold a key, and the spelling is a second thing to repair. A static field
    // that holds one row has ONE value, so a `[...]` on it names nothing and is refused; a numeric
    // key COMPONENT is the address' own last level (`type.instance.field.key`), so it must be that
    // row's key or the key is missing.
    if (!block.dynamic && rows.length == 1 && ref.key != null) {
      throw ScriptCompileRefused(
        ScriptCompileFault.keyOnSingleValue,
        line,
        '$what, ${ref.writtenAt}, names a key of ${ref.atText}, which holds one value: a key of a '
        'field that has no keys is not an address, so the reference is refused rather than read '
        'as the field itself',
      );
    }
    // A DICTIONARY name is resolved first, so a name on a field that is not a dictionary is
    // refused by that kind rather than as "this field holds one value": the two are repaired
    // differently.
    final key = _keyIndexOf(ref, line, what, block, field);
    final binding = rows[key];
    if (binding != null) return binding;
    final keys = rows.keys.toList()..sort();
    throw ScriptCompileRefused(
      ScriptCompileFault.missingKey,
      line,
      '$what, ${ref.writtenAt}, names key $key of ${ref.atText}, and the field has '
      '${keys.length} key(s) (${keys.join(', ')}): a key the register does not hold is not an '
      'address, so the reference is refused',
    );
  }

  /// Every block the reference's BLOCK component can name, in the order a refusal lists them.
  ///
  /// Three spellings, one answer: the block's own NAME, a static `Type[instance]`, and the numbers
  /// `type.instance`. The numeric route states the instance - a block number with no instance in
  /// the text is the older two-number `@type.field`, which the parser refuses (card t_10773674).
  List<_BlockView> _resolveBlocks(ScriptFieldRef ref, int line, String what) {
    final name = ref.block;
    if (name != null) {
      // The render space's head is `r` followed by the buffer index (`@r0.8.2`,
      // `Script Language.md:27`), so a block of that name would make one spelling name two
      // addresses. The compile refuses such a block by name instead of letting the parse decide
      // which space a text meant.
      final render = scriptRenderIndex(name);
      if (render != null) {
        throw ScriptCompileRefused(
          ScriptCompileFault.renderBlockName,
          line,
          '$what, ${ref.writtenAt}, names the block "$name", and a block may not be named `r` '
          'followed by the buffer index: that head is the render space\'s, where `@r$render.8.2` '
          'is one operand word of a render instruction (Script Language.md "Aliases"), so the '
          'name would name two addresses',
        );
      }
      final matches = blocksByName[foldScriptName(name)] ?? const <_BlockView>[];
      if (matches.length > 1) {
        throw ScriptCompileRefused(
          ScriptCompileFault.ambiguousName,
          line,
          '$what, ${ref.writtenAt}, names ${matches.length} blocks, '
          '${matches.map((b) => b.describe).join(', ')}, which become one written name when '
          'every underscore stands for a space (Register.md, names of blocks and fields): the '
          'reference is refused rather than resolved to a pick',
        );
      }
      if (matches.isEmpty) {
        throw ScriptCompileRefused(
          ScriptCompileFault.unresolvedBinding,
          line,
          '$what, ${ref.writtenAt}, names the block "$name", and the device metadata '
          'the compile was given has no block of that name: it states ${_blockListText()} '
          '(Script Language.md:104)',
        );
      }
      return matches;
    }
    final typeName = ref.typeName;
    if (typeName != null) {
      final matches =
          blocksByTypeName[foldScriptName(typeName)] ?? const <_BlockView>[];
      if (matches.isEmpty) {
        throw ScriptCompileRefused(
          ScriptCompileFault.unresolvedBinding,
          line,
          '$what, ${ref.writtenAt}, names the block type "$typeName", and the '
          'device metadata states no static block of that type: it states ${_typeListText()} '
          '(Script Language.md:104)',
        );
      }
      final instance = ref.instance;
      final exact = matches
          .where((block) => block.instance == instance)
          .toList(growable: false);
      if (exact.isEmpty) {
        final instances = (matches.map((b) => b.instance).toList()..sort()).join(', ');
        throw ScriptCompileRefused(
          ScriptCompileFault.unresolvedBinding,
          line,
          '$what, ${ref.writtenAt}, names instance $instance of the block type '
          '"$typeName", and that type has instance(s) $instances (Script Language.md:104)',
        );
      }
      return exact;
    }
    final type = ref.blockType!;
    final instance = ref.instance!;
    final block = blocks[blockKey(type, instance)];
    if (block == null) {
      final ofType =
          blocks.values.where((b) => b.type == type).toList()
            ..sort((a, b) => a.instance - b.instance);
      final text = ofType.isEmpty
          ? 'the metadata states no block of type $type, only ${_typeListText()}'
          : 'type $type has instance(s) '
                '${ofType.map((b) => b.instance).join(', ')}';
      throw ScriptCompileRefused(
        ScriptCompileFault.unresolvedBinding,
        line,
        '$what, ${ref.writtenAt}, names block type $type instance $instance, and '
        '$text (Script Language.md:104)',
      );
    }
    return [block];
  }

  /// The field index [ref] names inside [block], or null when the block does not hold it.
  ///
  /// A written name is compared after the one fold; two stored names of that block that fold alike
  /// are an ambiguity, refused naming both. A number is the field byte of the `BlockInfo`.
  int? _fieldIndexIn(
    _BlockView block,
    ScriptFieldRef ref,
    int line,
    String what,
  ) {
    final name = ref.field;
    if (name != null) {
      final folded = foldScriptName(name);
      final indexes = block.fieldIndexesByName[folded] ?? const <int>{};
      if (indexes.length > 1) {
        final names = <String>[
          for (final index in (indexes.toList()..sort())) ...block.fieldNames[index]!,
        ];
        final prefix = block.name.isNotEmpty
            ? block.name
            : '${block.typeName}[${block.instance}]';
        throw ScriptCompileRefused(
          ScriptCompileFault.ambiguousName,
          line,
          '$what, ${ref.atText}, names two stored fields, "$prefix.${names[0]}" and '
          '"$prefix.${names[1]}", which become one written name when every underscore stands for '
          'a space (Register.md, names of blocks and fields): the reference is refused rather '
          'than resolved to a pick',
        );
      }
      if (indexes.isEmpty) return null;
      return indexes.single;
    }
    final index = ref.fieldIndex!;
    return block.rows.containsKey(index) ? index : null;
  }

  /// The key index [ref] names for [field] of [block]: a dictionary entry's name through the
  /// field's dict type, or a dotted number.
  ///
  /// A key written as a SUBSCRIPT (`@Block.Field[COLOUR_1]`) is refused here, naming the component
  /// form the language does write and the entry the subscript meant: a key is a component of the
  /// address, and a bracket names only a static block's instance (`Script Language.md:27`,
  /// owner 2026-12-06; card t_10773674).
  int _keyIndexOf(
    ScriptFieldRef ref,
    int line,
    String what,
    _BlockView block,
    int field,
  ) {
    final subscript = ref.key;
    if (subscript != null) {
      final component = _keyComponent(subscript, block, field);
      throw ScriptCompileRefused(
        ScriptCompileFault.keyAsSubscript,
        line,
        '$what, ${ref.writtenAt}, writes its key as a subscript, and a key is a component of the '
        'address, not a subscript: '
        '${component == null ? 'write the entry\'s own name or its number after the field, as `@Block.Field.Colour_1` or `@Block.Field.4`' : 'write `${ref.atText}.$component`'}'
        ' (owner, 2026-12-06)',
      );
    }
    final named = ref.dictName;
    if (named != null) {
      return _dictKeyIndexOfName(
        ref,
        line,
        what,
        makeBlockInfo(block.type, block.instance, field, 0),
      );
    }
    return ref.keyIndex!;
  }

  /// The component form of a key the text wrote as a subscript: the dictionary's own written name
  /// when the subscript is one word the field's dictionary declares, the word itself when it is
  /// not (a name the dictionary does not have is the compile's next refusal, not this one), and the
  /// number when the subscript folds to one.
  ///
  /// The dictionary's name is the one a text writes, with `_` for its spaces (`Colour 1` ->
  /// `Colour_1`), and it is matched without case because the old spelling shouted (`COLOUR_1`):
  /// the refusal quotes the entry's own name, not the shouting.
  ///
  /// Null when the subscript is an expression the compile cannot fold: then there is no component
  /// to name and the refusal says how the key is written instead of guessing an address.
  String? _keyComponent(
    ScriptExpression subscript,
    _BlockView block,
    int field,
  ) {
    final word = subscript is ScriptNameRef && subscript.member == null
        ? subscript.name
        : null;
    if (word != null) {
      final dictType = _dictTypeOf(
        makeBlockInfo(block.type, block.instance, field, 0),
      );
      for (final name in renderDictKeyNames(dictType ?? 0) ?? const <String>[]) {
        final component = writeScriptName(name);
        if (component.toLowerCase() == word.toLowerCase()) return component;
      }
      // A word that names no entry of the field's dictionary is not a component the text could
      // write: offering it would print a second refusal.
      return null;
    }
    final number = _foldKey(subscript);
    // A key is an index in 0..255 (`Register.md`, BlockInfo), so a negative one names no component
    // the text could write: the refusal says how a key is written instead.
    return number == null || number < 0 ? null : '$number';
  }

  /// How a refusal lists the blocks the metadata holds: `"Left Eye" (Dynamic[1]), PWM[0]`.
  String _blockListText() {
    final blocks = this.blocks.values.toList()
      ..sort((a, b) => blockKey(a.type, a.instance) - blockKey(b.type, b.instance));
    if (blocks.isEmpty) return 'no blocks at all';
    return blocks.map((block) => block.describe).join(', ');
  }

  /// How a refusal lists the static blocks the metadata holds: `PWM[0] ("Fan1"), PWM[1] ("Fan2")`.
  String _typeListText() {
    final blocks = this.blocks.values.where((b) => !b.dynamic).toList()
      ..sort((a, b) => blockKey(a.type, a.instance) - blockKey(b.type, b.instance));
    if (blocks.isEmpty) return 'no static blocks';
    return blocks
        .map(
          (block) => block.name.isEmpty
              ? '${block.typeName}[${block.instance}]'
              : '${block.typeName}[${block.instance}] ("${block.name}")',
        )
        .join(', ');
  }

  /// The key index a dictionary entry's NAME stands for in the field [fieldAddress] of the table.
  ///
  /// The dictionary's own type is the field's, and the app reads it the way every dictionary view
  /// does: the key-0 marker row's `ValueInfo.type` (`Core/Render`'s `Geometry`/`Texture`; the
  /// register's own editor classifies a field by that row too). A field with no such marker is not
  /// a dictionary, and a name on it is refused by [ScriptCompileFault.nameOnNonDictionary] rather
  /// than folded into "missing key": there are no entry names to resolve at all.
  ///
  /// The name is compared with the dictionary's DECLARED names after the one fold (`Colour_1` is
  /// `Colour 1`), never after an index arithmetic: a dictionary key can move between setups, and
  /// the name is the part of the address that does not.
  int _dictKeyIndexOfName(
    ScriptFieldRef ref,
    int line,
    String what,
    int fieldAddress,
  ) {
    final dictType = _dictTypeOf(fieldAddress);
    if (dictType == null) {
      throw ScriptCompileRefused(
        ScriptCompileFault.nameOnNonDictionary,
        line,
        '$what, ${ref.writtenAt}, names an entry of ${ref.atText}, which is not a dictionary: a '
        'field names its entries only when its keys are named, and this one holds its key(s) with '
        'no dict type, so the name is refused rather than read as an index',
      );
    }
    final name = ref.dictName!;
    final key = renderDictKeyIndexOf(dictType, name);
    if (key == null) {
      throw ScriptCompileRefused(
        ScriptCompileFault.missingKeyName,
        line,
        '$what, ${ref.writtenAt}, names the entry "$name" of ${ref.atText}, and that field has '
        'named keys: "${foldScriptName(name)}" is not one of its dictionary names, so the '
        'reference is refused rather than indexed to a guessed key',
      );
    }
    // A dictionary marker is a row with no value: it names the field's dictionary, it is not an
    // entry a script can read or write.
    if (key == 0) {
      throw ScriptCompileRefused(
        ScriptCompileFault.bindingType,
        line,
        '$what, ${ref.writtenAt}, names the dictionary marker of ${ref.atText}, whose row has no '
        'value: it states the field dict type and holds nothing to write (Register.md, '
        'dictionary fields)',
      );
    }
    return key;
  }

  /// The dict type of the field at [fieldAddress] (a `BlockInfo` with the key byte cleared), or null
  /// when the field's rows state none.
  ///
  /// Every keyed row of the field is in the table as `Name[key]` with that key's own `BlockInfo`, and
  /// a dictionary field's key 0 is the marker whose type IS the dictionary's (`Geometry` 0x1001,
  /// `Texture` 0x1002). Key 0 decides when it is present, because that is the app's own rule for
  /// classifying a dynamic field; a read that answered keys but not the marker falls back to the
  /// dict type among them.
  int? _dictTypeOf(int fieldAddress) {
    int? fallback;
    int zeroed = 0;
    for (final binding in fields.values) {
      if ((binding.target & ~0xFF) != fieldAddress) continue;
      if (!isRenderDictType(binding.type)) continue;
      if ((binding.target & 0xFF) == 0) zeroed = binding.type;
      fallback ??= binding.type;
    }
    return zeroed != 0 ? zeroed : fallback;
  }

  /// [expression] as a whole number, or null when it is not one the compile can read.
  ///
  /// A literal, a `const`, and a top-level name declared with a literal initializer that no body
  /// stores into are all values the compile can read (`literalValues`); `+`, `-` and `*` over
  /// those are folded here with `int` arithmetic. It answers one question now: which key did a
  /// SUBSCRIPT name, so the refusal can name that key's component (`@Block.Field.4`) instead of
  /// leaving the reader to work it out (card t_10773674).
  int? _foldKey(ScriptExpression expression) {
    if (expression is ScriptLiteral) {
      final number = expression.number;
      if (number == null) return null;
      if (number is int) return number;
      if (number == number.roundToDouble()) return number.toInt();
      return null;
    }
    if (expression is ScriptNameRef && expression.member == null) {
      final literal = literalValues[expression.name];
      if (literal == null) return null;
      final number = literal.number;
      if (number is int) return number;
      if (number != null && number == number.roundToDouble()) return number.toInt();
      return null;
    }
    if (expression is ScriptUnary && expression.op == ScriptUnaryOp.negate) {
      final inner = _foldKey(expression.operand);
      return inner == null ? null : -inner;
    }
    if (expression is ScriptBinary) {
      final left = _foldKey(expression.left);
      final right = _foldKey(expression.right);
      if (left == null || right == null) return null;
      return switch (expression.op) {
        ScriptBinaryOp.add => left + right,
        ScriptBinaryOp.subtract => left - right,
        ScriptBinaryOp.multiply => left * right,
        _ => null,
      };
    }
    return null;
  }

  void _planConstant(ScriptConstDecl constant) {
    final cells = cellsOfType(constant.type, constant.line);
    if (cells < 1) {
      malformed(constant.line, 'the constant "${constant.name}" holds no cells');
    }
    constants[constant.name] = _ProgramSlot(
      data.length,
      cells,
      constant.type,
      constant.name,
      struct: constant.type.kind == ScriptTypeKind.named
          ? structs[constant.type.name]
          : null,
      isConstant: true,
      readOnly: true,
    );
    data.addAll(_constantWords(constant.type, constant.value, constant.line));
  }

  /// A constant's data words. `constant-value = "-"? literal | bracketed`
  /// (`Script Language.md:16`) admits no struct literal, and the parser's `_constantValue` is the
  /// only producer of a constant's value, so a bracketed literal is the only compound reaching
  /// here - `{x: 1, y: 2}` is refused as `SCRIPT_PARSE_UNEXPECTED_TOKEN` before the compile.
  List<int> _constantWords(ScriptType type, ScriptExpression value, int line) {
    final cells = cellsOfType(type, line);
    if (cells == 1) return [_wordOf(type, value, line)];
    if (value is! ScriptBracket) {
      malformed(
        line,
        'a ${type.text} constant takes a bracketed literal of $cells element(s)',
      );
    }
    if (type.kind == ScriptTypeKind.matrix) {
      return _matrixWords(type, value, line);
    }
    if (value.elements.length != cells) {
      malformed(
        line,
        'the literal writes ${value.elements.length} element(s) and ${type.text} holds $cells',
      );
    }
    final fields = type.kind == ScriptTypeKind.named
        ? structs[type.name]?.fields ?? const <ScriptStructField>[]
        : const <ScriptStructField>[];
    return [
      for (var i = 0; i < cells; i++)
        _wordOf(
          i < fields.length ? fields[i].type : const ScriptType.number(),
          value.elements[i],
          line,
        ),
    ];
  }

  /// A `matrix<r, c>` literal's rows, row-major (`Script Language.md:90,136`).
  List<int> _matrixWords(ScriptType type, ScriptBracket value, int line) {
    final rows = type.matrixRows ?? 0;
    final columns = type.matrixColumns ?? 0;
    if (value.elements.length != rows) {
      malformed(
        line,
        'the literal writes ${value.elements.length} row(s) and ${type.text} holds $rows '
        '(Script Language.md:90,136)',
      );
    }
    final words = <int>[];
    for (final row in value.elements) {
      if (row is! ScriptBracket) {
        malformed(
          row.line,
          'a ${type.text} literal is bracketed rows, [[1, 2], [3, 4]] (Script Language.md:136)',
        );
      }
      if (row.elements.length != columns) {
        malformed(
          row.line,
          'this row writes ${row.elements.length} element(s) and ${type.text} holds $columns '
          'column(s) (Script Language.md:90,136)',
        );
      }
      for (final element in row.elements) {
        words.add(_wordOf(const ScriptType.number(), element, row.line));
      }
    }
    return words;
  }

  int _wordOf(ScriptType type, ScriptExpression value, int line) {
    final number = _literalNumber(value, line);
    return switch (type.kind) {
      ScriptTypeKind.number => (number * 65536).round(),
      ScriptTypeKind.indexCell => number.toInt(),
      ScriptTypeKind.bool => number == 0 ? 0 : 1,
      ScriptTypeKind.colour => _colourWordOf(value, number, line),
      ScriptTypeKind.uint32 => _uint32Word(
        number,
        value is ScriptLiteral ? value.source : '$number',
        line,
      ),
      ScriptTypeKind.unknown => _unknownWord(
        number,
        value is ScriptLiteral ? value.source : '$number',
        line,
      ),
      _ => malformed(line, 'a ${type.text} constant is not one cell'),
    };
  }

  /// A colour's cell from the literal the text wrote: a HEX literal is `0xAARRGGBB` and is
  /// reordered by [scriptColourWord], a decimal is the cell's own word (the spelling a body
  /// written before the colour literal carries).
  int _colourWordOf(ScriptExpression value, num number, int line) =>
      value is ScriptLiteral && value.kind == ScriptLiteralKind.hex
      ? scriptColourWord(number.toInt())
      : number.toInt();

  num _literalNumber(ScriptExpression value, int line) {
    if (value is ScriptLiteral) {
      if (value.boolean != null) return value.boolean! ? 1 : 0;
      if (value.number != null) return value.number!;
    }
    if (value is ScriptUnary && value.op == ScriptUnaryOp.negate) {
      return -_literalNumber(value.operand, line);
    }
    malformed(line, 'a constant value is a literal, and this is not');
  }

  void _collectCalls(List<ScriptStatement> body, List<int> into) {
    for (final statement in body) {
      switch (statement) {
        case ScriptVarDecl variable:
          if (variable.initializer != null) {
            _scanCalls(variable.initializer!, into);
          }
        case ScriptAssign assign:
          _scanCalls(assign.value, into);
        case ScriptFieldStore store:
          _scanCalls(store.value, into);
        case ScriptRenderWordStore store:
          _scanCalls(store.value, into);
        case ScriptResultAssign assign:
          _scanCalls(assign.call, into);
        case ScriptCallStmt call:
          _scanCalls(call.call, into);
        case ScriptIf branch:
          for (final arm in branch.branches) {
            _scanCalls(arm.condition, into);
            _collectCalls(arm.body, into);
          }
          if (branch.elseBody != null) _collectCalls(branch.elseBody!, into);
        case ScriptWhile loop:
          _scanCalls(loop.condition, into);
          _collectCalls(loop.body, into);
        case ScriptForIndex loop:
          _scanCalls(loop.start, into);
          _scanCalls(loop.condition, into);
          _scanCalls(loop.stepValue, into);
          _collectCalls(loop.body, into);
        case ScriptForSelector loop:
          _scanCalls(loop.source, into);
          _collectCalls(loop.body, into);
        // `switch (sel):` evaluates its selector once and lowers every arm in written order
        // (`Script Language.md:153-168`), and an arm's body is statements, so the selector and
        // each `case`/`default` body can name a function. An arm's value is a literal (`:43,166`),
        // never an expression, so there is no third site to scan.
        case ScriptSwitch selection:
          _scanCalls(selection.selector, into);
          for (final arm in selection.cases) {
            _collectCalls(arm.body, into);
          }
        case ScriptReturn returns:
          for (final value in returns.values) {
            _scanCalls(value, into);
          }
        default:
          break;
      }
    }
  }

  void _scanCalls(ScriptExpression expression, List<int> into) {
    switch (expression) {
      case ScriptCall call:
        final index = functionIndex[call.callee.name];
        if (index != null &&
            call.callee.member == null &&
            !into.contains(index)) {
          into.add(index);
        }
        for (final argument in call.arguments) {
          _scanCalls(argument, into);
        }
      case ScriptBracket bracket:
        for (final element in bracket.elements) {
          _scanCalls(element, into);
        }
      // A struct literal's field value is an `expression` (`Script Language.md:66`), and
      // `_structLiteralAssign`/`_structLiteralArgument` lower it through `_value`, so a call there
      // emits the `Call` a statement expression does. It has to be an edge here too, or the callee
      // is laid out nowhere and `_resolve` reads `_laidOut` out of range instead of compiling.
      case ScriptStructLiteral literal:
        for (final field in literal.fields) {
          _scanCalls(field.value, into);
        }
      case ScriptUnary unary:
        _scanCalls(unary.operand, into);
      case ScriptBinary binary:
        _scanCalls(binary.left, into);
        _scanCalls(binary.right, into);
      case ScriptIndex index:
        _scanCalls(index.target, into);
      default:
        break;
    }
  }
}

Object _counterKey(ScriptForIndex loop) => (loop, 'counter');
Object _elementKey(ScriptForSelector loop) => (loop, 'element');
Object _indexKey(ScriptForSelector loop) => (loop, 'index');

/// The representation a written [ScriptType] takes in the instruction stream.
///
/// `ScriptTypeKind.unknown` maps to [DataType.none]: no device type, no conversion, one raw cell.
/// The emitter reads `none` as "this cell's type is not stated" - `_coerce` applies nothing to it,
/// an arithmetic result stays `none` when no typed operand fixes it, and a value of it entering a
/// typed place is refused by kind instead of converted (card t_e3198576).
DataType _programDataType(ScriptType type) => DataType.fromValue(
  scriptValueTypeCode(type) ?? DataType.vector.value,
);

/// The top of a `uint32` cell: one raw 32-bit unsigned word (card t_537d3062, G3).
const int scriptUint32Max = 0xFFFFFFFF;

/// The word a `uint32` literal names, or a [ScriptCompileFault.uint32Range] refusal naming the
/// value it cannot hold.
///
/// A `uint32` cell is a whole 32-bit unsigned value: a negative literal and a fractional one have
/// no `uint32` value, and one past 4294967295 would wrap. All three are refused, so a write never
/// rounds or wraps silently (card t_537d3062, G3).
int _uint32Word(num number, String written, int line) {
  if (number < 0) {
    throw ScriptCompileRefused(
      ScriptCompileFault.uint32Range,
      line,
      'the literal $written is below zero, and a `uint32` cell holds 0 to 4294967295: a negative '
      'value has no `uint32` representation and would wrap (Script Language.md "Types")',
    );
  }
  if (number != number.truncateToDouble()) {
    throw ScriptCompileRefused(
      ScriptCompileFault.uint32Range,
      line,
      'the literal $written is not a whole number, and a `uint32` cell holds a whole 32-bit '
      'unsigned value: it would have to round (Script Language.md "Types")',
    );
  }
  if (number > scriptUint32Max) {
    throw ScriptCompileRefused(
      ScriptCompileFault.uint32Range,
      line,
      'the literal $written is above 4294967295, the top of a `uint32` cell: writing it would '
      'wrap (Script Language.md "Types")',
    );
  }
  return number.toInt();
}

/// The cell word a literal names in an `unknown` site (card t_e3198576).
///
/// `unknown` states that the cell's own type is NOT known, so no conversion is applied to a value
/// that enters it: the literal is the cell's raw 32-bit word - no Q16.16 scaling, no colour reorder
/// and no 0/1 fold. A fraction has no raw cell, and a value outside the cell's 32 bits would wrap;
/// both are refused rather than rounded or wrapped, so a declaration never states one word and store
/// another.
int _unknownWord(num number, String written, int line) {
  if (number != number.truncateToDouble()) {
    throw ScriptCompileRefused(
      ScriptCompileFault.unknownLiteral,
      line,
      'the literal $written is not a whole number, and an `unknown` cell holds the raw 32-bit '
      'word: a fraction has no raw cell, and rounding it would be the conversion the type says is '
      'not known (card t_e3198576)',
    );
  }
  if (number < -0x80000000 || number > scriptUint32Max) {
    throw ScriptCompileRefused(
      ScriptCompileFault.unknownLiteral,
      line,
      'the literal $written is outside the 32 bits of a cell (-2147483648 to 4294967295), and an '
      '`unknown` cell IS those 32 bits: writing it would wrap (card t_e3198576)',
    );
  }
  return number.toInt() & 0xFFFFFFFF;
}

/// The opcode each arithmetic or comparison operator of the language names.
///
/// `&&` and `||` are absent on purpose: they compile to branches, never to an `And`/`Or` word
/// (`Script Language.md:120`).
const Map<ScriptBinaryOp, String> _astMnemonic = {
  ScriptBinaryOp.add: 'Add',
  ScriptBinaryOp.subtract: 'Subtract',
  ScriptBinaryOp.multiply: 'Multiply',
  ScriptBinaryOp.divide: 'Divide',
  ScriptBinaryOp.modulo: 'Modulo',
  ScriptBinaryOp.equal: 'Equal',
  ScriptBinaryOp.notEqual: 'NotEqual',
  ScriptBinaryOp.less: 'Less',
  ScriptBinaryOp.lessEqual: 'LessOrEqual',
  ScriptBinaryOp.greater: 'Greater',
  ScriptBinaryOp.greaterEqual: 'GreaterOrEqual',
};

/// The compiler's allocation for a text compile: the constants' data words, then the main
/// body's planned cells. The frames are placed by [_Compiler._layoutFunctions] afterwards.
int _allocateProgramCells(_Compiler compiler, _ProgramFrontEnd front) {
  compiler._data.addAll(front.data);
  compiler._nextCell = front.mainPlan.used;
  return compiler._nextCell;
}

/// Emits the main body of a text compile's program.
void _emitProgramMain(_Compiler compiler, _ProgramFrontEnd front) =>
    _ProgramEmitter(compiler, front).emitMain();

/// Emits one text function's body, after the layout placed its frame.
void _emitProgramFunction(_Compiler compiler, int function) =>
    _ProgramEmitter(compiler, compiler.program!).emitFunction(function);

/// The lowering's emission half: the compiler's own cell space, data section, labels, stack proof
/// and emitter, driven from the language tree instead of the editor's lines.
///
/// It shares `_emit`, `_label`, `_pushLiteral`, `_coerce`, `_code` and `_frameBase` with the line
/// model, so a compile has one instruction stream, one proof and one emitter however the source
/// was written.
class _ProgramEmitter {
  _ProgramEmitter(this.compiler, this.front);

  final _Compiler compiler;
  final _ProgramFrontEnd front;

  /// The exit labels of the loops open at the current statement, innermost last: `break` jumps to
  /// the innermost one (`Script Language.md:152`).
  final List<_Label> _breaks = [];

  /// The results the body being emitted states, for `return`'s conversions.
  List<ScriptParam> _results = const [];

  // -- primitives -----------------------------------------------------------------------------

  _Label _label() => compiler._label();

  void _emit(
    String mnemonic, {
    _Label? label,
    int literalParameter = 0,
    _ParameterKind? literalKind,
    int fieldCells = 0,
    bool endOfBody = false,
  }) => compiler._emit(
    mnemonic,
    label: label,
    literalParameter: literalParameter,
    literalKind: literalKind,
    fieldCells: fieldCells,
    endOfBody: endOfBody,
  );

  void _pushLiteral(int value) => compiler._pushLiteral(value);

  void _coerce(DataType from, DataType? to, int line) {
    if (to != null && from != to) compiler._coerce(from, to, line);
  }

  Never _refuse(int line, String problem) => throw ScriptCompileRefused(
    ScriptCompileFault.malformedSource,
    line,
    'line $line: $problem',
  );

  /// The parameter word of an access: the link index in bits 15-8 and the cell
  /// count in bits 7-0 (`ScrAccessOperand`, `ScriptFile.h:381`).
  int _access(int link, int cells) => ((link & 0xFF) << 8) | (cells & 0xFF);

  /// The link covering one cell of [alias]'s field: 4 bytes at the element's
  /// offset, because an element access is a link of its own (settled
  /// 2026-12-05).
  ///
  /// The last cell of a field whose length is not a multiple of four carries only the bytes the
  /// field has: a one-byte `bool` row or a script input declared `Bool` is ONE cell, and a link of
  /// four bytes at offset 0 would reach past its value, which the device refuses at load
  /// (`ScriptLoader.h`: `Offset + Length > Meta.Size`). The interpreter copies the link's length,
  /// so a short link moves the low byte and nothing else (`ScrBytesFromCells`).
  int _elementLink(_AliasCells alias, int element) {
    final remaining = alias.field.size - element * 4;
    final length = remaining >= 4 ? 4 : (remaining < 1 ? 1 : remaining);
    return front.linkFor(alias.field, offset: element * 4, length: length);
  }

  /// Pushes cell [element] of [slot]'s value: a `Push` for a body cell, a live
  /// `ReadField` for an alias, which has no cell to push.
  void _load(_ProgramSlot slot, int element) {
    final alias = slot.alias;
    if (alias != null) {
      _emit(
        'ReadField',
        literalParameter: _access(_elementLink(alias, element), 1),
        fieldCells: 1,
      );
      return;
    }
    _emit(
      slot.isConstant ? 'PushConst' : 'Push',
      literalParameter: slot.base + element,
    );
  }

  /// Pops one value into cell [element] of [slot]'s value: a `Store` for a body
  /// cell, a live one-cell `WriteField` for an alias.
  void _store(_ProgramSlot slot, int element) {
    final alias = slot.alias;
    if (alias != null) {
      _emit(
        'WriteField',
        literalParameter: _access(_elementLink(alias, element), 1),
        fieldCells: 1,
      );
      return;
    }
    _emit('Store', literalParameter: slot.base + element);
  }

  /// Pushes every cell of [slot]'s value, first cell deepest: one `ReadField`
  /// for an alias (a multi-cell field moves in one instruction, never a loop of
  /// one-cell accesses), one `Push` per cell for a body cell.
  void _loadContainer(_ProgramSlot slot) {
    final alias = slot.alias;
    if (alias != null) {
      _emit(
        'ReadField',
        literalParameter: _access(alias.link, alias.cells),
        fieldCells: alias.cells,
      );
      return;
    }
    for (var cell = 0; cell < slot.cells; cell++) {
      _emit(
        slot.isConstant ? 'PushConst' : 'Push',
        literalParameter: slot.base + cell,
      );
    }
  }

  /// Pops every cell of [slot]'s value, first cell deepest: one `WriteField`
  /// for an alias, one `Store` per cell for a body cell.
  void _storeContainer(_ProgramSlot slot) {
    final alias = slot.alias;
    if (alias != null) {
      _emit(
        'WriteField',
        literalParameter: _access(alias.link, alias.cells),
        fieldCells: alias.cells,
      );
      return;
    }
    for (var cell = slot.cells - 1; cell >= 0; cell--) {
      _emit('Store', literalParameter: slot.base + cell);
    }
  }

  /// The exit label of the loop a `break` closes, or a refusal outside a loop.
  void _break(int line) {
    if (_breaks.isEmpty) _refuse(line, '`break` has no loop around it');
    _emit('Jump', label: _breaks.last);
  }

  int _cellsOf(ScriptType type, int line) => front.cellsOfType(type, line);

  ScriptType _elementTypeOf(_ProgramSlot slot, int index) {
    final struct = slot.struct ??
        (slot.type.kind == ScriptTypeKind.named
            ? front.structs[slot.type.name]
            : null);
    if (struct != null && index < struct.fields.length) {
      return struct.fields[index].type;
    }
    return const ScriptType.number();
  }

  /// The cell offset a written subscript names (`Script Language.md:184,134`).
  ///
  /// A `matrix<r, c>` takes its row first and its column second and lays its cells out row-major,
  /// so `m[1, 0]` is cell `1 * c + 0`; a vector (or a struct's fields, positionally) takes one
  /// index. A second index on anything but a matrix, a single index on a matrix, and an index at
  /// or above the shape are each a named refusal with the line, never a silent wrap.
  int _subscriptOffset(
    _ProgramSlot slot,
    int? first,
    int? second,
    int line,
  ) {
    final type = slot.type;
    if (second != null) {
      if (type.kind != ScriptTypeKind.matrix) {
        _refuse(
          line,
          'a second subscript names a matrix column, and "${slot.name}" is ${type.text} '
          '(Script Language.md:134)',
        );
      }
      final rows = type.matrixRows ?? 0;
      final columns = type.matrixColumns ?? 0;
      if (first! < 0 || first >= rows || second < 0 || second >= columns) {
        _refuse(
          line,
          'the element [$first, $second] is outside "${slot.name}", a ${type.text}: an index at '
          'or above r or c is an error, and nothing is written (Script Language.md:184,134)',
        );
      }
      return first * columns + second;
    }
    if (type.kind == ScriptTypeKind.matrix) {
      _refuse(
        line,
        '"${slot.name}" is ${type.text}, and its element takes a row and a column: `m[1, 0]` '
        '(Script Language.md:134)',
      );
    }
    final at = first!;
    if (at < 0 || at >= slot.cells) {
      _refuse(
        line,
        'the subscript $at is outside "${slot.name}", which holds ${slot.cells} element(s) '
        '(Script Language.md:184)',
      );
    }
    return at;
  }

  // -- bodies ---------------------------------------------------------------------------------

  void emitMain() {
    final ctx = _Ctx(null, front.mainScope);
    for (final declaration in front.program.declarations) {
      if (declaration is ScriptVarDecl && declaration.initializer != null) {
        final slot = front.mainScope.lookup(declaration.name);
        if (slot == null) {
          throw StateError('the main scope lost "${declaration.name}"');
        }
        _assign(slot, declaration.initializer!, ctx);
      }
    }
    _block(front.program.statements, ctx);
  }

  void emitFunction(int function) {
    final declaration = front.bodies[function]!;
    final plan = front.plans[function];
    final base = compiler._frameBase[function]!;
    final scope = _Scope(null);
    for (final parameter in declaration.parameters) {
      scope.declare(
        parameter.name,
        _ProgramSlot(
          base + plan.offsetOf(parameter, parameter.line),
          _cellsOf(parameter.type, parameter.line),
          parameter.type,
          parameter.name,
          struct: parameter.type.kind == ScriptTypeKind.named
              ? front.structs[parameter.type.name]
              : null,
        ),
      );
    }
    final inCount = front.functions[function].inCount;
    if (inCount > 0) {
      // `PullN` reads the index as the deepest word it pops (`Script.md:174`), and the call site
      // put the frame base there with the argument words above it - so the base is the index and
      // the parameters' cells are contiguous from it. One `PullN` lands them, and the callee
      // pushes nothing of its own: a push here would sit ABOVE the arguments and become the value
      // the interpreter copies while the first argument became the index.
      _emit('PullN', literalParameter: inCount);
    }
    _results = declaration.results;
    final start = compiler._code.length;
    _block(declaration.body, _Ctx(function, scope));
    _results = const [];
    // Every body ends with `Return` (`Script.md:220`). An authored `return` or `end` already ends
    // it, and a second, unreachable Return would only enlarge the body.
    if (compiler._code.length == start) {
      _emit('Return', endOfBody: true);
    } else {
      final last = compiler._code.last.mnemonic;
      if (last != 'Return' && last != 'Halt') {
        _emit('Return', endOfBody: true);
      }
    }
  }

  void _block(List<ScriptStatement> body, _Ctx ctx) {
    for (final statement in body) {
      _statement(statement, ctx);
    }
  }

  void _statement(ScriptStatement statement, _Ctx ctx) {
    switch (statement) {
      case ScriptVarDecl variable:
        final slot = _local(variable, ctx);
        ctx.scope.declare(variable.name, slot);
        if (variable.initializer != null) {
          _assign(slot, variable.initializer!, ctx);
        }
      case ScriptAssign assign:
        _assign(_target(assign.target, ctx), assign.value, ctx);
      case ScriptFieldStore store:
        _fieldStore(store, ctx);
      case ScriptRenderWordStore store:
        _renderWordStore(store, ctx);
      case ScriptResultAssign assign:
        _resultAssign(assign, ctx);
      case ScriptCallStmt call:
        _callStatement(call.call, ctx);
      case ScriptIf branch:
        _if(branch, ctx);
      case ScriptWhile loop:
        _while(loop, ctx);
      case ScriptForIndex loop:
        _forIndex(loop, ctx);
      case ScriptForSelector loop:
        _selector(loop, ctx);
      case ScriptBreak():
        _break(statement.line);
      case ScriptSwitch selection:
        _switch(selection, ctx);
      case ScriptReturn returns:
        _return(returns, ctx);
      case ScriptYield():
        _emit('Yield');
      case ScriptEnd():
        _emit('Halt');
    }
  }

  /// `@Block.Field = value` (`Script Language.md:96`): one `WriteField` where the line stands.
  ///
  /// The store names no local: the access itself carries the link - the field's
  /// `BlockInfo`, the byte offset and the byte length - and its count moves the
  /// whole range in one instruction, which is why a field of several cells takes
  /// a bracketed literal of exactly that many elements and a write cannot
  /// interleave with another (`Script Language.md:104`).
  void _fieldStore(ScriptFieldStore store, _Ctx ctx) {
    final link = front.storeLinks[store];
    final cells = front.storeCells[store];
    final type = front.storeTypes[store];
    if (link == null || cells == null || type == null) {
      throw StateError('the plan did not resolve the store on line ${store.line}');
    }
    final value = store.value;
    if (cells == 1) {
      _checkUnknownValue(
        value,
        ctx,
        what: store.field.atText,
        typeName: _representationName(type),
        placeIsUnknown: false,
      );
      _value(value, ctx, want: type);
    } else {
      if (value is! ScriptBracket) {
        _refuse(
          value.line,
          'a store to ${store.field.atText}, $cells cells, takes a bracketed literal of $cells '
          'element(s)',
        );
      }
      if (value.elements.length != cells) {
        _refuse(
          value.line,
          'the literal writes ${value.elements.length} element(s) and ${store.field.atText} '
          'holds $cells',
        );
      }
      for (final element in value.elements) {
        _value(element, ctx, want: DataType.number);
      }
    }
    _emit(
      'WriteField',
      literalParameter: _access(link, cells),
      fieldCells: cells,
    );
  }

  /// `@r0.8.2 = sway` (`Script Language.md:96`): one `RenderWrite` where the line stands.
  ///
  /// `RenderWrite` pops the buffer index, the handle, the operand word and the value, index
  /// deepest (`Script.md:168`), so the three address words are pushed first and in that order and
  /// the value goes on top. The address is the text's own three numbers, not a folded constant:
  /// the renderer holds the buffer, and an index, a handle or an offset it does not hold is its
  /// own `LINK` refusal at run time - the compile has no buffer to check them against.
  ///
  /// The value is one cell written as it stands: the word means what the instruction's opcode
  /// makes it mean, so no type conversion happens on the way in (`unknown` is the type that says
  /// exactly that).
  void _renderWordStore(ScriptRenderWordStore store, _Ctx ctx) {
    _pushRenderAddress(store.word);
    _value(store.value, ctx);
    _emit('RenderWrite');
    // The row's one push is the status (`Script.md:168`) and the line ignores it, so the word is
    // dropped where the statement stands rather than left on the stack.
    _emit('Drop');
  }

  /// Pushes a render word's three address words, index deepest: what `RenderRead` and
  /// `RenderWrite` pop (`Script.md:167-168`).
  void _pushRenderAddress(ScriptRenderWord word) {
    _pushLiteral(word.index);
    _pushLiteral(word.handle);
    _pushLiteral(word.word);
  }

  _ProgramSlot _local(ScriptVarDecl variable, _Ctx ctx) {
    final plan = ctx.frame == null ? front.mainPlan : front.plans[ctx.frame!];
    final offset = plan.offsetOf(variable, variable.line);
    final base = ctx.frame == null
        ? offset
        : compiler._frameBase[ctx.frame!]! + offset;
    return _ProgramSlot(
      base,
      _cellsOf(variable.type, variable.line),
      variable.type,
      variable.name,
      struct: variable.type.kind == ScriptTypeKind.named
          ? front.structs[variable.type.name]
          : null,
    );
  }

  _ProgramSlot _loopVariable(
    Object key,
    ScriptType type,
    String name,
    int line,
    _Ctx ctx,
  ) {
    final plan = ctx.frame == null ? front.mainPlan : front.plans[ctx.frame!];
    final offset = plan.offsetOf(key, line);
    final base = ctx.frame == null
        ? offset
        : compiler._frameBase[ctx.frame!]! + offset;
    return _ProgramSlot(
      base,
      _cellsOf(type, line),
      type,
      name,
      struct: type.kind == ScriptTypeKind.named ? front.structs[type.name] : null,
    );
  }

  // -- control flow ---------------------------------------------------------------------------

  void _if(ScriptIf statement, _Ctx ctx) {
    final end = _label();
    for (var i = 0; i < statement.branches.length; i++) {
      final arm = statement.branches[i];
      _condition(arm.condition, ctx);
      final next = _label();
      _emit('If', label: next);
      _block(arm.body, _Ctx(ctx.frame, _Scope(ctx.scope)));
      if (i + 1 < statement.branches.length || statement.elseBody != null) {
        _emit('Jump', label: end);
      }
      next.at = compiler._code.length;
    }
    if (statement.elseBody != null) {
      _block(statement.elseBody!, _Ctx(ctx.frame, _Scope(ctx.scope)));
    }
    end.at = compiler._code.length;
  }

  /// `switch (sel):` (`Script Language.md:153-168`).
  ///
  /// The compile lowers it to "one comparison per case and a branch, in the order the cases are
  /// written, with the `default` body last and skipped when a case matched" (`:168`). The selector
  /// is stored in one cell first, so it is evaluated once however many cases compare it.
  void _switch(ScriptSwitch statement, _Ctx ctx) {
    final plan = ctx.frame == null ? front.mainPlan : front.plans[ctx.frame!];
    final offset = plan.offsetOf(statement, statement.line);
    final base = ctx.frame == null
        ? offset
        : compiler._frameBase[ctx.frame!]! + offset;
    final representation = _representationOf(statement.selector, ctx);
    _value(statement.selector, ctx, want: representation);
    _emit('Store', literalParameter: base);

    final end = _label();
    ScriptCase? fallback;
    for (final arm in statement.cases) {
      final value = arm.value;
      if (value == null) {
        fallback = arm;
        continue;
      }
      final next = _label();
      _emit('Push', literalParameter: base);
      _value(value, ctx, want: representation);
      _emit('Equal');
      _emit('If', label: next);
      _block(arm.body, _Ctx(ctx.frame, _Scope(ctx.scope)));
      _emit('Jump', label: end);
      next.at = compiler._code.length;
    }
    if (fallback != null) {
      _block(fallback.body, _Ctx(ctx.frame, _Scope(ctx.scope)));
    }
    end.at = compiler._code.length;
  }

  void _while(ScriptWhile statement, _Ctx ctx) {
    final condition = statement.condition;
    if (condition is ScriptLiteral && condition.boolean == false) {
      return; // `while (false)` never runs: proven (`Script Language.md:186`)
    }
    final header = _label()..at = compiler._code.length;
    final exit = _label();
    if (condition is ScriptLiteral && condition.boolean == true) {
      _pushLiteral(1);
    } else {
      _condition(condition, ctx);
    }
    _emit('While', label: exit);
    _breaks.add(exit);
    _block(statement.body, _Ctx(ctx.frame, _Scope(ctx.scope)));
    _breaks.removeLast();
    // One `Yield` at the loop's back edge, then the jump to the condition code
    // (`Script.md:219`, `:191`): the condition runs again and pushes a condition of its own.
    _emit('Yield');
    _emit('Jump', label: header);
    exit.at = compiler._code.length;
  }

  void _forIndex(ScriptForIndex statement, _Ctx ctx) {
    final counter = _loopVariable(
      _counterKey(statement),
      const ScriptType.index(),
      statement.counter,
      statement.counterLine,
      ctx,
    );
    final scope = _Scope(ctx.scope)..declare(statement.counter, counter);
    final body = _Ctx(ctx.frame, scope);
    final count = _tripCount(statement, body);
    if (count != null) {
      // The bound is a literal: the trip count is known, so the loop runs to completion in one
      // pass (`Script Language.md:186`) and no back edge exists to yield at (`Script.md:219`).
      final end = _label();
      _breaks.add(end);
      for (var step = 0; step < count; step++) {
        _pushLiteral(_tripStart(statement) + step * _tripStep(statement)!);
        _store(counter, 0);
        _block(statement.body, body);
      }
      _breaks.removeLast();
      end.at = compiler._code.length;
      return;
    }
    _assign(counter, statement.start, body);
    final header = _label()..at = compiler._code.length;
    final exit = _label();
    _condition(statement.condition, body);
    _emit('While', label: exit);
    _breaks.add(exit);
    _block(statement.body, body);
    _breaks.removeLast();
    final step = _lvalue(statement.stepTarget, body);
    _assign(step, statement.stepValue, body);
    _emit('Yield');
    _emit('Jump', label: header);
    exit.at = compiler._code.length;
  }

  void _selector(ScriptForSelector statement, _Ctx ctx) {
    final source = _containerSlot(statement.source, ctx);
    final element = _loopVariable(
      _elementKey(statement),
      statement.elementType,
      statement.element,
      statement.line,
      ctx,
    );
    final index = _loopVariable(
      _indexKey(statement),
      const ScriptType.index(),
      statement.index,
      statement.line,
      ctx,
    );
    final scope = _Scope(ctx.scope)
      ..declare(statement.element, element)
      ..declare(statement.index, index);
    final body = _Ctx(ctx.frame, scope);
    final end = _label();
    _breaks.add(end);
    // A subscript is written text, not a computed value (`Script Language.md:184`), so the
    // selector is unrolled: each pass reads one element at a constant cell and binds its
    // position as the same constant. That is also why its trip count is proven (`:186`).
    for (var at = 0; at < source.cells; at++) {
      _load(source, at);
      _coerce(
        _programDataType(_elementTypeOf(source, at)),
        _programDataType(statement.elementType),
        statement.line,
      );
      _store(element, 0);
      _pushLiteral(at);
      _store(index, 0);
      _block(statement.body, body);
    }
    _breaks.removeLast();
    end.at = compiler._code.length;
  }

  void _return(ScriptReturn statement, _Ctx ctx) {
    if (ctx.frame == null) {
      _refuse(statement.line, '`return` outside a function body');
    }
    if (statement.values.length != _results.length) {
      _refuse(
        statement.line,
        'this function states ${_results.length} result(s) and the `return` carries '
        '${statement.values.length}',
      );
    }
    for (var i = 0; i < statement.values.length; i++) {
      final type = _results[i].type;
      if (_cellsOf(type, statement.line) > 1) {
        final source = _containerSlot(statement.values[i], ctx);
        _loadContainer(source);
      } else {
        _value(statement.values[i], ctx, want: _programDataType(type));
      }
    }
    _emit('Return', endOfBody: true);
  }

  // -- the counted loop's trip count ----------------------------------------------------------

  int? _tripCount(ScriptForIndex statement, _Ctx ctx) {
    // The analysis owns the verdict: a loop it warned about keeps its real loop and its Yield.
    if (statement.termination == ScriptLoopTermination.undecidable) return null;
    final condition = statement.condition;
    if (condition is! ScriptBinary || !condition.isComparison) return null;
    final start = _intOf(statement.start);
    final step = _tripStep(statement);
    if (start == null || step == null || step == 0) return null;
    if (_writesName(statement.body, statement.counter)) return null;
    final leftIsCounter = _isCounter(condition.left, statement.counter);
    final rightIsCounter = _isCounter(condition.right, statement.counter);
    if (leftIsCounter == rightIsCounter) return null;
    final bound = _intOf(leftIsCounter ? condition.right : condition.left);
    if (bound == null) return null;
    final op = leftIsCounter ? condition.op : _mirror(condition.op);
    final int count;
    switch (op) {
      case ScriptBinaryOp.less when step > 0:
        count = _ceilDiv(bound - start, step);
      case ScriptBinaryOp.lessEqual when step > 0:
        count = _floorDiv(bound - start, step) + 1;
      case ScriptBinaryOp.greater when step < 0:
        count = _ceilDiv(start - bound, -step);
      case ScriptBinaryOp.greaterEqual when step < 0:
        count = _floorDiv(start - bound, -step) + 1;
      default:
        return null;
    }
    if (count < 0) return 0;
    // An unroll is code, not a loop: a bound that would explode the body keeps its loop.
    if (count > 256) return null;
    return count;
  }

  int? _intLiteral(ScriptExpression expression) {
    final number = _literalNumberOf(expression);
    if (number == null) return null;
    if (number != number.truncateToDouble()) return null;
    return number.toInt();
  }

  /// The integer [expression] denotes: a literal, or a name whose value the compile can read.
  int? _intOf(ScriptExpression expression) {
    if (expression is ScriptNameRef &&
        expression.member == null &&
        front.literalValues.containsKey(expression.name)) {
      return _intLiteral(front.literalValues[expression.name]!);
    }
    return _intLiteral(expression);
  }

  num? _literalNumberOf(ScriptExpression expression) {
    if (expression is ScriptLiteral) {
      if (expression.boolean != null) return expression.boolean! ? 1 : 0;
      return expression.number;
    }
    if (expression is ScriptUnary && expression.op == ScriptUnaryOp.negate) {
      final inner = _literalNumberOf(expression.operand);
      return inner == null ? null : -inner;
    }
    return null;
  }

  /// The counter's step: `i = i + k` or `i = i - k`, with `k` a literal.
  int? _tripStep(ScriptForIndex statement) {
    final target = statement.stepTarget;
    if (target.name.member != null ||
        target.name.name != statement.counter ||
        target.index != null) {
      return null;
    }
    final value = statement.stepValue;
    if (value is! ScriptBinary) return null;
    final ScriptExpression left;
    final int sign;
    switch (value.op) {
      case ScriptBinaryOp.add:
        left = value.left;
        sign = 1;
      case ScriptBinaryOp.subtract:
        left = value.left;
        sign = -1;
      default:
        return null;
    }
    if (!_isCounter(left, statement.counter)) return null;
    final amount = _intOf(value.right);
    if (amount == null) return null;
    return sign * amount;
  }

  int _tripStart(ScriptForIndex statement) => _intOf(statement.start)!;

  bool _isCounter(ScriptExpression expression, String name) =>
      expression is ScriptNameRef &&
      expression.member == null &&
      expression.name == name;

  ScriptBinaryOp _mirror(ScriptBinaryOp op) => switch (op) {
    ScriptBinaryOp.less => ScriptBinaryOp.greater,
    ScriptBinaryOp.lessEqual => ScriptBinaryOp.greaterEqual,
    ScriptBinaryOp.greater => ScriptBinaryOp.less,
    ScriptBinaryOp.greaterEqual => ScriptBinaryOp.lessEqual,
    _ => op,
  };

  int _ceilDiv(int a, int b) => -((-a) ~/ b);
  int _floorDiv(int a, int b) => a ~/ b;

  bool _writesName(List<ScriptStatement> body, String name) {
    bool target(ScriptLvalue lvalue) =>
        lvalue.name.member == null && lvalue.name.name == name;
    for (final statement in body) {
      switch (statement) {
        case ScriptAssign assign:
          if (target(assign.target)) return true;
        case ScriptResultAssign assign:
          for (final at in assign.targets) {
            if (at is ScriptLvalue && target(at)) return true;
          }
        case ScriptIf branch:
          for (final arm in branch.branches) {
            if (_writesName(arm.body, name)) return true;
          }
          if (branch.elseBody != null && _writesName(branch.elseBody!, name)) {
            return true;
          }
        case ScriptWhile loop:
          if (_writesName(loop.body, name)) return true;
        case ScriptForIndex loop:
          if (target(loop.stepTarget)) return true;
          if (_writesName(loop.body, name)) return true;
        case ScriptForSelector loop:
          if (_writesName(loop.body, name)) return true;
        // A `switch` arm's body is statements (`Script Language.md:166-168`), so a store written
        // inside one is a store this loop's own passes can run: the trip count is not proven. The
        // selector is an expression and holds no store.
        case ScriptSwitch selection:
          for (final arm in selection.cases) {
            if (_writesName(arm.body, name)) return true;
          }
        default:
          break;
      }
    }
    return false;
  }

  // -- conditions -----------------------------------------------------------------------------

  /// A condition compiles to branches and leaves exactly one 0-or-1 cell on the stack for the
  /// `If`/`While` that consumes it: no cell holds the intermediate result (`Script Language.md:120`).
  void _condition(ScriptExpression expression, _Ctx ctx) {
    if (expression is ScriptBinary) {
      switch (expression.op) {
        case ScriptBinaryOp.and:
          _and(expression.left, expression.right, ctx);
          return;
        case ScriptBinaryOp.or:
          _or(expression.left, expression.right, ctx);
          return;
        default:
          if (expression.isComparison) {
            _comparison(expression, ctx);
            return;
          }
      }
      _refuse(expression.line, '`${expression.opText}` is not a condition');
    }
    if (expression is ScriptUnary && expression.op == ScriptUnaryOp.not) {
      _condition(expression.operand, ctx);
      _emit('Not');
      return;
    }
    if (_representationOf(expression, ctx) == DataType.uint32) {
      throw ScriptCompileRefused(
        ScriptCompileFault.uint32Mix,
        expression.line,
        'a `uint32` is not a condition: it holds a raw 32-bit unsigned value, not a 0/1 `bool`, '
        'and `ToBool` would silently reinterpret it. Write `value != 0` (card t_537d3062, G3)',
      );
    }
    _value(expression, ctx, want: DataType.bool_);
  }

  /// `a && b`: `b` runs only when `a` is non-zero
  /// (`Script Language.md:120`: "`a && b` does not run `b` when `a` is false").
  void _and(ScriptExpression left, ScriptExpression right, _Ctx ctx) {
    _condition(left, ctx);
    final skip = _label();
    final end = _label();
    _emit('If', label: skip);
    _condition(right, ctx);
    _emit('Jump', label: end);
    skip.at = compiler._code.length;
    _pushLiteral(0);
    end.at = compiler._code.length;
  }

  /// `a || b`: `b` runs only when `a` is zero.
  void _or(ScriptExpression left, ScriptExpression right, _Ctx ctx) {
    _condition(left, ctx);
    final rightLabel = _label();
    final end = _label();
    _emit('If', label: rightLabel);
    _pushLiteral(1);
    _emit('Jump', label: end);
    rightLabel.at = compiler._code.length;
    _condition(right, ctx);
    end.at = compiler._code.length;
  }

  void _comparison(ScriptBinary expression, _Ctx ctx) {
    final representation = _comparisonRepresentation(expression, ctx);
    _value(expression.left, ctx, want: representation);
    _value(expression.right, ctx, want: representation);
    _emit(_astMnemonic[expression.op] ?? 'Equal');
  }

  DataType _comparisonRepresentation(ScriptBinary expression, _Ctx ctx) {
    final left = _representationOf(expression.left, ctx);
    final right = _representationOf(expression.right, ctx);
    if (left == DataType.uint32 || right == DataType.uint32) {
      final other = left == DataType.uint32 ? right : left;
      if (other != null && other != DataType.uint32) {
        _refuseMix(expression, other);
      }
      _checkUint32Ordering(expression);
      return DataType.uint32;
    }
    if (left == DataType.number || right == DataType.number) {
      return DataType.number;
    }
    if (left == DataType.integer || right == DataType.integer) {
      return DataType.integer;
    }
    return DataType.integer;
  }

  /// The type name a refusal prints for [type], in the language's own spelling.
  static String _representationName(DataType type) => switch (type) {
    DataType.number => 'number',
    DataType.integer => 'index',
    DataType.bool_ => 'bool',
    DataType.colour => 'colour',
    DataType.uint32 => 'uint32',
    DataType.none => 'unknown',
    _ => type.name,
  };

  /// A `uint32` operand mixed with [other] (`number`, `index`, `bool` or `colour`) is refused,
  /// naming the conversion the expression would need (card t_537d3062, G3).
  ///
  /// There is no silent promotion either way: a `uint32` cell is the register's raw 32-bit word,
  /// and `IntToNumber`/`NumberToInt` (Q16.16) or `ToBool` would change the value. The language has
  /// no cast, so the operands must be written as `uint32` values - a `uint32` variable or a
  /// literal in 0..4294967295.
  Never _refuseMix(ScriptBinary expression, DataType other) => throw ScriptCompileRefused(
    ScriptCompileFault.uint32Mix,
    expression.line,
    '`${expression.opText}` mixes `uint32` with `${_representationName(other)}`: a `uint32` cell '
    'holds a raw 32-bit unsigned word and '
    "${other == DataType.integer ? 'an' : 'a'} `${_representationName(other)}` holds its own "
    'representation, and no expression converts between them (the conversion would be '
    '${other == DataType.number || other == DataType.colour ? '`NumberToInt`/`IntToNumber`' : other == DataType.bool_ ? '`ToBool`' : '`IntToNumber`'}). '
    'Write both operands as `uint32` - a `uint32` variable or a literal in 0..4294967295',
  );

  /// An ORDERING between `uint32` values is refused: the VM compares cells as signed 32-bit
  /// (`ScrOpLess`, `Core/Services/ScriptInterp.h:608`), so any value at or above 2147483648 orders
  /// as negative - and a variable's value is not known at compile time, so no literal bound makes
  /// the comparison exact. Equality compares the raw words and is exact over 0..4294967295, so it
  /// is the comparison the type has (card t_537d3062, G3).
  void _checkUint32Ordering(ScriptBinary expression) {
    if (expression.op == ScriptBinaryOp.equal ||
        expression.op == ScriptBinaryOp.notEqual) {
      return;
    }
    throw ScriptCompileRefused(
      ScriptCompileFault.uint32Range,
      expression.line,
      '`${expression.opText}` between `uint32` values is refused: the VM orders cells with a '
      'signed 32-bit comparison, so a value at or above 2147483648 reads as negative - '
      '4294967295 would order below 0. `==` and `!=` compare the raw words and are exact over '
      '0..4294967295 (Script Language.md "Types")',
    );
  }

  // -- values ---------------------------------------------------------------------------------

  void _value(ScriptExpression expression, _Ctx ctx, {DataType? want}) {
    switch (expression) {
      case ScriptLiteral literal:
        _literal(literal, want, expression.line);
      case ScriptNameRef name:
        final slot = _named(name, ctx);
        if (slot.cells != 1) {
          _refuse(
            expression.line,
            'the container "${slot.name}" is not a single value',
          );
        }
        _load(slot, 0);
        _coerce(_programDataType(slot.type), want, expression.line);
      case ScriptIndex index:
        final slot = _containerSlot(index.target, ctx);
        final at = _subscriptOffset(
          slot,
          index.index,
          index.secondIndex,
          expression.line,
        );
        _load(slot, at);
        _coerce(
          _programDataType(_elementTypeOf(slot, at)),
          want,
          expression.line,
        );
      case ScriptUnary unary:
        if (unary.op == ScriptUnaryOp.not) {
          _condition(unary, ctx);
          _coerce(DataType.bool_, want, expression.line);
        } else {
          // Unary `-` on a `uint32` would wrap below zero, which the type has no value for. A
          // negative literal in a `uint32` site refuses the same way (card t_537d3062, G3).
          if (want == DataType.uint32 ||
              _representationOf(unary.operand, ctx) == DataType.uint32) {
            final operand = unary.operand;
            final written = operand is ScriptLiteral
                ? '-${operand.source}'
                : 'the negation of a `uint32`';
            throw ScriptCompileRefused(
              ScriptCompileFault.uint32Range,
              expression.line,
              'the value $written is below zero, and a `uint32` cell holds 0 to 4294967295: a '
              'negative value has no `uint32` representation and would wrap (Script Language.md '
              '"Types")',
            );
          }
          _value(unary.operand, ctx, want: want);
          _emit('Negate');
        }
      case ScriptBinary binary:
        _binaryValue(binary, ctx, want: want);
      case ScriptCall call:
        _callValue(call, ctx, want: want);
      case ScriptRenderWordRead read:
        // `RenderRead` pops the index, the handle and the operand word, index deepest, and pushes
        // the word (`Script.md:167`). The word is one raw cell: `unknown`, because the
        // instruction's opcode - which the text does not name here - is what makes it an angle, a
        // colour or a length, so nothing converts it on the way out.
        _pushRenderAddress(read.word);
        _emit('RenderRead');
      case ScriptBracket():
        _refuse(
          expression.line,
          'a bracketed literal is a whole container value, not one cell',
        );
      case ScriptStructLiteral():
        _refuse(
          expression.line,
          'a struct literal is a whole struct value, not one cell (Script Language.md:130-132)',
        );
    }
  }

  void _literal(ScriptLiteral literal, DataType? want, int line) {
    if (literal.boolean != null) {
      _pushLiteral(literal.boolean! ? 1 : 0);
      return;
    }
    final value = literal.number!;
    switch (want ?? DataType.number) {
      case DataType.none:
        // An `unknown` site states no type, so the literal IS the cell's raw word: no Q16.16
        // scaling, no colour reorder and no 0/1 fold (card t_e3198576).
        _pushLiteral(_unknownWord(value, literal.source, line));
      case DataType.integer:
        if (value != value.truncateToDouble()) {
          _refuse(line, 'the literal ${literal.source} is not a whole index');
        }
        _pushLiteral(value.toInt());
      case DataType.uint32:
        // A `uint32` cell is the field's raw 32-bit word: a negative or fractional literal has no
        // value there, and one past 4294967295 would wrap, so each is a named refusal rather
        // than a conversion (card t_537d3062, G3).
        _pushLiteral(_uint32Word(value, literal.source, line));
      case DataType.bool_:
        _pushLiteral(value == 0 ? 0 : 1);
      case DataType.colour:
        // A colour is written `0xAARRGGBB`, and the cell keeps R in its lowest byte
        // (`Script Language.md:79`), so a HEX literal is reordered by `scriptColourWord`. A
        // DECIMAL in a colour site is the cell's own word, which is what a body written before
        // the colour literal existed carries; the two spellings are distinguished by their form,
        // never by a guess.
        _pushLiteral(
          literal.kind == ScriptLiteralKind.hex
              ? scriptColourWord(value.toInt())
              : value.toInt(),
        );
      default:
        // Every `number` is Q16.16 (`Script Language.md:86`).
        _pushLiteral((value * 65536).round());
    }
  }

  void _binaryValue(ScriptBinary expression, _Ctx ctx, {DataType? want}) {
    if (expression.isComparison) {
      _comparison(expression, ctx);
      _coerce(DataType.bool_, want, expression.line);
      return;
    }
    if (expression.op == ScriptBinaryOp.and ||
        expression.op == ScriptBinaryOp.or) {
      _condition(expression, ctx);
      _coerce(DataType.bool_, want, expression.line);
      return;
    }
    final uint32 = _uint32Arithmetic(expression, ctx);
    final DataType representation;
    switch (expression.op) {
      case ScriptBinaryOp.multiply:
      case ScriptBinaryOp.divide:
        if (uint32 != null) {
          throw ScriptCompileRefused(
            ScriptCompileFault.uint32Mix,
            expression.line,
            '`${expression.opText}` between `uint32` values is refused: `Multiply` and `Divide` '
            'are Q16.16, so they would reinterpret the raw 32-bit word. `+` and `-` are the '
            'arithmetic a `uint32` has, both defined to wrap modulo 2^32 (Script Language.md '
            '"Types")',
          );
        }
        // The fixed-point words read Q16.16 (`Script.md:121-122`).
        representation = DataType.number;
      case ScriptBinaryOp.modulo:
        // `%` is the VM's `Modulo`: the SIGNED 32-bit remainder of the two cells as integers
        // (`Core/Services/ScriptInterp.h:35`, `:401-416`), so two `index` operands keep their
        // representation and anything else is Q16.16 (`Script.md:113`; the remainder of two
        // Q16.16 words is the Q16.16 remainder). It is refused between two `uint32` values: for a
        // dividend at or above 2147483648 the signed remainder is not the unsigned one - a
        // `uint32` holding 3000000001 stored -5 for `% 10` and -6 for `% 7`, silently - so the
        // operator would be wrong for half the type's range (card t_537d3062, G3).
        if (uint32 != null) {
          throw ScriptCompileRefused(
            ScriptCompileFault.uint32Range,
            expression.line,
            '`%` between `uint32` values is refused: `Modulo` is the SIGNED 32-bit remainder of '
            'the two cells, so above 2147483647 it is not the unsigned remainder - a `uint32` '
            'holding 3000000001 stores 0xFFFFFFFB (-5) for `% 10` and -6 for `% 7`, with no fault. '
            '`+` and `-` are the arithmetic a `uint32` has, both defined to wrap modulo 2^32 '
            '(Script Language.md "Types")',
          );
        }
        representation = _arithmeticRepresentation(expression, ctx, want);
      case ScriptBinaryOp.add:
      case ScriptBinaryOp.subtract:
        representation = uint32 ?? _arithmeticRepresentation(expression, ctx, want);
      default:
        _refuse(expression.line, '`${expression.opText}` has no value lowering');
    }
    final args = <ScriptExpression>[];
    if (expression.op == ScriptBinaryOp.modulo) {
      // `Modulo` is two operands (`Script.md:182`), so `a % b % c` is two remainders, not one
      // three-operand fold: the tree's own left grouping is the lowering.
      args
        ..add(expression.left)
        ..add(expression.right);
    } else {
      _flattenLeft(expression, expression.op, args);
    }
    for (final argument in args) {
      _value(argument, ctx, want: representation);
    }
    if (expression.op == ScriptBinaryOp.modulo) {
      // `Modulo` carries no parameter word (`Script.md:113`: the parameter is 0, its operands are
      // the two cells), unlike the n-ary folds whose parameter is the count.
      _emit(_astMnemonic[expression.op]!);
    } else {
      _emit(_astMnemonic[expression.op]!, literalParameter: args.length);
    }
    _coerce(representation, want, expression.line);
  }

  void _flattenLeft(
    ScriptExpression expression,
    ScriptBinaryOp op,
    List<ScriptExpression> into,
  ) {
    if (expression is ScriptBinary && expression.op == op) {
      _flattenLeft(expression.left, op, into);
      into.add(expression.right);
      return;
    }
    into.add(expression);
  }

  /// The representation a `+`, `-`, `%`, `*` or `/` over a `uint32` operand must use, or null when
  /// neither operand is a `uint32`.
  ///
  /// The rules are the type's own (card t_537d3062, G3), and the line between them is what the VM
  /// computes in 32-bit twos complement, which is the unsigned operation itself, and what it reads
  /// as signed:
  ///
  ///  * `+` and `-` are ALLOWED and defined to wrap modulo 2^32 - `ScriptInterp.h:441-442` computes
  ///    `(uint32_t)((int32_t)Acc +/- (int32_t)X)`, which is unsigned add/subtract mod 2^32, so
  ///    4294967295 + 1 stores 0 and 0 - 1 stores 0xFFFFFFFF. Each is pinned by a test.
  ///  * `%` is refused (the VM's `Modulo` is the signed remainder), and `*`/`/` are refused
  ///    (Q16.16); the switch in [_binaryValue] states each.
  ///  * an `number`, `index`, `bool` or `colour` operand is refused with the conversion named.
  DataType? _uint32Arithmetic(ScriptBinary expression, _Ctx ctx) {
    final left = _representationOf(expression.left, ctx);
    final right = _representationOf(expression.right, ctx);
    if (left != DataType.uint32 && right != DataType.uint32) return null;
    final other = left == DataType.uint32 ? right : left;
    if (other != null && other != DataType.uint32) {
      _refuseMix(expression, other);
    }
    return DataType.uint32;
  }

  DataType _arithmeticRepresentation(
    ScriptBinary expression,
    _Ctx ctx,
    DataType? want,
  ) {
    if (want == DataType.number || want == DataType.colour) {
      return DataType.number;
    }
    final left = _representationOf(expression.left, ctx);
    final right = _representationOf(expression.right, ctx);
    if (left == DataType.number || right == DataType.number) {
      return DataType.number;
    }
    if (want == DataType.integer || want == DataType.bool_) {
      return DataType.integer;
    }
    if (left == DataType.integer && right == DataType.integer) {
      return DataType.integer;
    }
    if (left == null && right == DataType.integer) return DataType.integer;
    if (right == null && left == DataType.integer) return DataType.integer;
    if (left == DataType.integer && right == null) return DataType.integer;
    // Neither operand is typed: two literals take the site's type, and two `unknown`s - or an
    // `unknown` beside a literal - stay `unknown`, because nothing here says what the cell holds
    // (card t_e3198576).
    final neitherTyped =
        (left == null || left == DataType.none) &&
        (right == null || right == DataType.none);
    if (want == DataType.none && neitherTyped) return DataType.none;
    return DataType.number;
  }

  /// The representation an expression's value already carries, or null for a literal (which
  /// takes the site's representation).
  DataType? _representationOf(ScriptExpression expression, _Ctx ctx) {
    switch (expression) {
      case ScriptLiteral():
        return null;
      case ScriptNameRef name:
        return _programDataType(_named(name, ctx).type);
      case ScriptIndex index:
        final slot = _containerSlot(index.target, ctx);
        final at = _subscriptOffset(
          slot,
          index.index,
          index.secondIndex,
          index.line,
        );
        return _programDataType(_elementTypeOf(slot, at));
      case ScriptUnary unary:
        return unary.op == ScriptUnaryOp.not
            ? DataType.bool_
            : _representationOf(unary.operand, ctx);
      case ScriptBinary binary:
        if (binary.isComparison ||
            binary.op == ScriptBinaryOp.and ||
            binary.op == ScriptBinaryOp.or) {
          return DataType.bool_;
        }
        if (binary.op == ScriptBinaryOp.multiply ||
            binary.op == ScriptBinaryOp.divide) {
          return DataType.number;
        }
        final left = _representationOf(binary.left, ctx);
        final right = _representationOf(binary.right, ctx);
        if (left == DataType.number || right == DataType.number) {
          return DataType.number;
        }
        // An `unknown` operand (`DataType.none`) fixes nothing, and neither does a literal: a typed
        // operand is what gives the arithmetic its meaning (card t_e3198576).
        final leftTyped = left != null && left != DataType.none;
        final rightTyped = right != null && right != DataType.none;
        if (leftTyped && rightTyped) return DataType.integer;
        if (leftTyped) return left;
        if (rightTyped) return right;
        // Two `unknown` operands stay `unknown`; two literals take the site's type.
        return (left == DataType.none || right == DataType.none)
            ? DataType.none
            : null;
      case ScriptCall call:
        final type = _callType(call, ctx);
        return type == null ? null : _programDataType(type);
      case ScriptRenderWordRead():
        // One raw cell whose own type the text does not state (card t_e3198576's `unknown`).
        return DataType.none;
      case ScriptBracket():
        return DataType.vector;
      case ScriptStructLiteral():
        return DataType.vector;
    }
    return null;
  }

  // -- names and slots ------------------------------------------------------------------------

  _ProgramSlot _named(ScriptNameRef name, _Ctx ctx) {
    final slot = ctx.scope.lookup(name.name);
    if (slot == null) {
      _refuse(name.line, 'the name "${name.name}" is not declared');
    }
    if (name.member == null) return slot;
    final struct = slot.struct;
    if (struct == null) {
      _refuse(
        name.line,
        '"${name.name}" is not a struct, so it has no member "${name.member}"',
      );
    }
    final index = struct.fields.indexWhere((f) => f.name == name.member);
    if (index < 0) {
      _refuse(name.line, '"${struct.name}" has no field "${name.member}"');
    }
    return slot.element(index, struct.fields[index].type);
  }

  _ProgramSlot _containerSlot(ScriptExpression expression, _Ctx ctx) {
    if (expression is ScriptNameRef) {
      final slot = _named(expression, ctx);
      if (slot.cells <= 1) {
        _refuse(
          expression.line,
          '"${slot.name}" holds one cell, not a container',
        );
      }
      return slot;
    }
    if (expression is ScriptIndex) {
      final base = _containerSlot(expression.target, ctx);
      final at = _subscriptOffset(
        base,
        expression.index,
        expression.secondIndex,
        expression.line,
      );
      return base.element(at, _elementTypeOf(base, at));
    }
    _refuse(
      expression.line,
      'only a declared value can be read element by element',
    );
  }

  _ProgramSlot? _maybeContainer(ScriptExpression expression, _Ctx ctx) {
    if (expression is ScriptNameRef) {
      final slot = _named(expression, ctx);
      return slot.cells > 1 ? slot : null;
    }
    if (expression is ScriptIndex) {
      final base = _maybeContainer(expression.target, ctx);
      if (base == null) return null;
      final at = _subscriptOffset(
        base,
        expression.index,
        expression.secondIndex,
        expression.line,
      );
      return base.element(at, _elementTypeOf(base, at));
    }
    return null;
  }

  _ProgramSlot _target(ScriptTarget target, _Ctx ctx) {
    if (target is! ScriptLvalue) {
      _refuse(
        target.line,
        '`-` is only a position in a results-assignment (`Script Language.md:180`)',
      );
    }
    return _lvalue(target, ctx);
  }

  _ProgramSlot _lvalue(ScriptLvalue target, _Ctx ctx) {
    final base = _named(target.name, ctx);
    if (target.index == null) return base;
    if (base.cells <= 1) {
      _refuse(
        target.line,
        '"${base.name}" holds one cell and cannot take a subscript',
      );
    }
    final at = _subscriptOffset(
      base,
      target.index,
      target.secondIndex,
      target.line,
    );
    return base.element(at, _elementTypeOf(base, at));
  }

  // -- assignment -----------------------------------------------------------------------------

  void _assign(_ProgramSlot destination, ScriptExpression value, _Ctx ctx) {
    if (destination.readOnly) {
      _refuse(
        value.line,
        '"${destination.name}" is read-only: an input\'s cells are the body\'s to read, and a '
        'constant has no writable cell (Script Language.md:79,187)',
      );
    }
    if (destination.cells > 1) {
      _containerAssign(destination, value, ctx);
      return;
    }
    _checkUnknownValue(
      value,
      ctx,
      what: '"${destination.name}"',
      typeName: destination.type.text,
      placeIsUnknown: destination.type.kind == ScriptTypeKind.unknown,
    );
    _value(value, ctx, want: _programDataType(destination.type));
    _store(destination, 0);
  }

  /// Refuses [value] when its type is not known and the place it enters holds a KNOWN type
  /// (card t_e3198576).
  ///
  /// `unknown` states that the cell's own type is not known. It is not a wildcard and not a cast:
  /// the language has no conversion from it, so `number a = p` and `@Block.Number = p` are refused
  /// by kind, naming both types, rather than reading the raw word as a `number`. A place that IS
  /// `unknown` takes any value's word unchanged, which is the other direction and needs no check.
  void _checkUnknownValue(
    ScriptExpression value,
    _Ctx ctx, {
    required String what,
    required String typeName,
    required bool placeIsUnknown,
  }) {
    if (placeIsUnknown) return;
    if (_representationOf(value, ctx) != DataType.none) return;
    _refuseUnknownInto(what, typeName, value.line);
  }

  Never _refuseUnknownInto(String what, String typeName, int line) =>
      throw ScriptCompileRefused(
        ScriptCompileFault.unknownAssign,
        line,
        'the value is `unknown` and $what holds `$typeName`: an `unknown` cell is a raw 32-bit '
        'word whose meaning is not stated, and the language has no conversion from it - write the '
        'value as a `$typeName`, or declare $what as `unknown` (Script Language.md "Types", card '
        't_e3198576)',
      );

  void _containerAssign(
    _ProgramSlot destination,
    ScriptExpression value,
    _Ctx ctx,
  ) {
    final cells = destination.cells;
    if (value is ScriptNameRef || value is ScriptIndex) {
      final source = _containerSlot(value, ctx);
      if (source.cells != cells) {
        _refuse(
          value.line,
          '"${source.name}" holds ${source.cells} cell(s) and "${destination.name}" holds '
          '$cells: a container copies one whole value',
        );
      }
      if (source.alias != null || destination.alias != null) {
        // One side is an address, not a range: the source's cells come from a
        // `ReadField` (or its own cells) and the destination's go back through a
        // `WriteField`, so there is no pair of cell indices for `Copy` to take.
        _loadContainer(source);
        _storeContainer(destination);
        return;
      }
      if (source.isConstant) {
        _pushLiteral(source.base);
        _pushLiteral(destination.base);
        _emit('CopyFromConst', literalParameter: cells);
      } else {
        // `Copy` pops the source INDEX under the destination index (`Script.md:175`), so the
        // source address is a literal, never the cell's value (`Push` at `:171` would push it).
        _pushLiteral(source.base);
        _pushLiteral(destination.base);
        _emit('Copy', literalParameter: cells);
      }
      return;
    }
    if (value is ScriptBracket) {
      if (destination.type.kind == ScriptTypeKind.matrix) {
        _writeLiteralWords(
          destination,
          _matrixLiteralWords(destination, value),
          value.line,
        );
        return;
      }
      if (value.elements.length != cells) {
        _refuse(
          value.line,
          'the literal writes ${value.elements.length} element(s) and '
          '"${destination.name}" holds $cells',
        );
      }
      final words = <int>[];
      for (var at = 0; at < cells; at++) {
        final type = _elementTypeOf(destination, at);
        words.add(_wordFor(type, value.elements[at], value.line));
      }
      _writeLiteralWords(destination, words, value.line);
      return;
    }
    if (value is ScriptStructLiteral) {
      _structLiteralAssign(destination, value, ctx);
      return;
    }
    if (value is ScriptBinary && _isElementwise(value.op)) {
      _elementwiseAssign(destination, value, ctx);
      return;
    }
    if (value is ScriptCall) {
      final out = _call(value, ctx);
      if (out != cells) {
        _refuse(
          value.line,
          'the call leaves $out word(s) and "${destination.name}" holds $cells',
        );
      }
      _storeContainer(destination);
      return;
    }
    _refuse(
      value.line,
      'the right-hand side is not a ${destination.type.text} value',
    );
  }

  /// Pops nothing and writes [words] into [destination] as one container value.
  ///
  /// A field takes the literal's cells straight onto the stack and one `WriteField` moves them -
  /// the field has no cell range to copy into. A body cell run is one data run and one
  /// `CopyFromConst`, so the literal costs one instruction however wide it is.
  void _writeLiteralWords(
    _ProgramSlot destination,
    List<int> words,
    int line,
  ) {
    if (destination.alias != null) {
      for (final word in words) {
        _pushLiteral(word);
      }
      _storeContainer(destination);
      return;
    }
    final offset = compiler._data.length;
    compiler._data.addAll(words);
    _pushLiteral(offset);
    _pushLiteral(destination.base);
    _emit('CopyFromConst', literalParameter: words.length);
  }

  /// A `matrix<r, c>` literal's words, row-major (`Script Language.md:90,136`).
  ///
  /// "the elements are laid out row by row: row 0's cells come first, then row 1's" (`:136`), and
  /// a row count or a column count other than r and c is the same refusal the vector count is
  /// (`:90`).
  List<int> _matrixLiteralWords(
    _ProgramSlot destination,
    ScriptBracket value,
  ) {
    final type = destination.type;
    final rows = type.matrixRows ?? 0;
    final columns = type.matrixColumns ?? 0;
    if (value.elements.length != rows) {
      _refuse(
        value.line,
        'the literal writes ${value.elements.length} row(s) and "${destination.name}" is '
        '${type.text}, which holds $rows (Script Language.md:90,136)',
      );
    }
    final words = <int>[];
    for (final row in value.elements) {
      if (row is! ScriptBracket) {
        _refuse(
          row.line,
          'a ${type.text} literal is bracketed rows, [[1, 2], [3, 4]] (Script Language.md:136)',
        );
      }
      if (row.elements.length != columns) {
        _refuse(
          row.line,
          'this row writes ${row.elements.length} element(s) and ${type.text} holds $columns '
          'column(s) (Script Language.md:90,136)',
        );
      }
      for (final element in row.elements) {
        words.add(_wordFor(const ScriptType.number(), element, row.line));
      }
    }
    return words;
  }

  /// `{x: 0, y: 1}` into a struct's cells, in the struct's declaration order
  /// (`Script Language.md:130-132`).
  ///
  /// "The order carries no meaning, so the same record is written in any order and the literal is
  /// not a positional list" (`:130`), so each entry is resolved by name and a field the struct does
  /// not have, one it leaves out, and one named twice are each refused. Each entry is an
  /// expression, so the cells are stored one at a time in field order; a field takes its cells in
  /// one `WriteField` because the field has no cell range.
  void _structLiteralAssign(
    _ProgramSlot destination,
    ScriptStructLiteral value,
    _Ctx ctx,
  ) {
    final struct = destination.struct ??
        (destination.type.kind == ScriptTypeKind.named
            ? front.structs[destination.type.name]
            : null);
    if (struct == null) {
      _refuse(
        value.line,
        'braces fill a struct literal, and "${destination.name}" is '
        '${destination.type.text} (Script Language.md:130-132)',
      );
    }
    final ordered = _orderedFields(struct, value);
    if (destination.alias != null) {
      for (var at = 0; at < struct.fields.length; at++) {
        _value(
          ordered[at].value,
          ctx,
          want: _programDataType(struct.fields[at].type),
        );
      }
      _storeContainer(destination);
      return;
    }
    for (var at = 0; at < struct.fields.length; at++) {
      _value(
        ordered[at].value,
        ctx,
        want: _programDataType(struct.fields[at].type),
      );
      _store(destination, at);
    }
  }

  /// The literal's entries in the struct's declaration order, one per field
  /// (`Script Language.md:130-132`).
  ///
  /// "The order carries no meaning, so the same record is written in any order and the literal is
  /// not a positional list" (`:130`), so each entry is resolved by name and a field the struct does
  /// not have, one it leaves out, and one named twice are each refused. The declaration path and
  /// the argument path share this resolution, so both read a literal the same way.
  List<ScriptFieldInit> _orderedFields(
    ScriptStructDecl struct,
    ScriptStructLiteral value,
  ) {
    final byName = <String, ScriptFieldInit>{
      for (final field in value.fields) field.name: field,
    };
    if (byName.length != value.fields.length) {
      _refuse(value.line, 'the literal names a struct field twice');
    }
    final ordered = <ScriptFieldInit>[];
    for (final field in struct.fields) {
      final init = byName.remove(field.name);
      if (init == null) {
        _refuse(
          value.line,
          '"${struct.name}" states ${struct.fields.length} field(s) and this literal leaves out '
          '"${field.name}" (Script Language.md:130,132)',
        );
      }
      ordered.add(init);
    }
    if (byName.isNotEmpty) {
      _refuse(
        value.line,
        '"${struct.name}" has no field "${byName.keys.first}" (Script Language.md:132)',
      );
    }
    return ordered;
  }

  int _wordFor(ScriptType type, ScriptExpression value, int line) {
    final number = _literalNumberOf(value);
    if (number == null) {
      _refuse(line, 'a bracketed literal holds literals, and this element is not one');
    }
    return switch (type.kind) {
      ScriptTypeKind.number => (number * 65536).round(),
      ScriptTypeKind.indexCell => number.toInt(),
      ScriptTypeKind.bool => number == 0 ? 0 : 1,
      ScriptTypeKind.colour => number.toInt(),
      ScriptTypeKind.uint32 => _uint32Word(
        number,
        value is ScriptLiteral ? value.source : '$number',
        line,
      ),
      _ => _refuse(line, 'a ${type.text} element is not one cell'),
    };
  }

  bool _isElementwise(ScriptBinaryOp op) => switch (op) {
    ScriptBinaryOp.add ||
    ScriptBinaryOp.subtract ||
    ScriptBinaryOp.multiply ||
    ScriptBinaryOp.divide ||
    ScriptBinaryOp.multiplyElementwise ||
    ScriptBinaryOp.divideElementwise ||
    ScriptBinaryOp.and ||
    ScriptBinaryOp.or => true,
    _ => false,
  };

  void _elementwiseAssign(
    _ProgramSlot destination,
    ScriptBinary expression,
    _Ctx ctx,
  ) {
    final cells = destination.cells;
    final leftSlot = _maybeContainer(expression.left, ctx);
    final rightSlot = _maybeContainer(expression.right, ctx);
    if (leftSlot != null && rightSlot != null) {
      // A transform is a matrix: the product of two `matrix<r, r+1>` is the affine composition,
      // so `*` means the product there and `.*` stays the element-wise pair (`Script.md:118`).
      if (expression.op == ScriptBinaryOp.multiply &&
          _affineShape(leftSlot.type) &&
          _affineShape(rightSlot.type) &&
          leftSlot.type == rightSlot.type &&
          destination.type == leftSlot.type) {
        if (leftSlot.cells != cells || rightSlot.cells != cells) {
          _refuse(
            expression.line,
            'the product takes two operands of one shape and "${destination.name}" is '
            '${destination.type.text}; "${leftSlot.name}" is ${leftSlot.type.text} and '
            '"${rightSlot.name}" is ${rightSlot.type.text}',
          );
        }
        _matrixProduct(destination, leftSlot, rightSlot, expression.line);
        return;
      }
      // `*` and `/` between two compounds are refused, because "the product of two vectors is no
      // vector" (`Script Language.md:126`); `.*`/`./` are the operators that mean element by
      // element.
      if (expression.op == ScriptBinaryOp.multiply ||
          expression.op == ScriptBinaryOp.divide) {
        _refuse(
          expression.line,
          '`${expression.opText}` between "${leftSlot.name}" and "${rightSlot.name}" is refused, '
          'because the product of two compounds is no compound: `.*` and `./` are the '
          'element-by-element pair (Script Language.md:126)',
        );
      }
      if (leftSlot.cells != cells ||
          rightSlot.cells != cells ||
          leftSlot.type != rightSlot.type) {
        _refuse(
          expression.line,
          '`${expression.opText}` acts on two operands of one shape and "${destination.name}" is '
          '${destination.type.text}; "${leftSlot.name}" is ${leftSlot.type.text} and '
          '"${rightSlot.name}" is ${rightSlot.type.text} (Script Language.md:124)',
        );
      }
      if (destination.type.kind == ScriptTypeKind.matrix) {
        _matrixElementwise(destination, expression, leftSlot, rightSlot);
        return;
      }
      _vectorElementwise(destination, expression, leftSlot, rightSlot, cells);
      return;
    }
    if (leftSlot == null && rightSlot == null) {
      _refuse(
        expression.line,
        'an element-wise operation needs a container operand and '
        '"${destination.name}" is a container',
      );
    }
    if (expression.isElementwise) {
      _refuse(
        expression.line,
        '`${expression.opText}` acts on two operands of one shape - two `vector<n>` of one n, or '
        'two `matrix<r, c>` of one r and one c - and the other operand is a scalar '
        '(Script Language.md:124)',
      );
    }
    // One container and one scalar: the scalar applies to every element (`Script Language.md:118`).
    final logic =
        expression.op == ScriptBinaryOp.and || expression.op == ScriptBinaryOp.or;
    final DataType wanted = logic ? DataType.bool_ : DataType.number;
    final mnemonic = logic
        ? (expression.op == ScriptBinaryOp.and ? 'And' : 'Or')
        : _astMnemonic[expression.op]!;
    for (var at = 0; at < cells; at++) {
      _loadOperand(expression.left, leftSlot, at, wanted, ctx, expression.line);
      _loadOperand(expression.right, rightSlot, at, wanted, ctx, expression.line);
      _emit(mnemonic, literalParameter: 2);
      _store(destination, at);
    }
  }

  /// The product of two `matrix<r, r+1>` values: the affine composition, element by element.
  ///
  /// A transform is a matrix with the translation in its last column - `[[a, b, tx], [c, d, ty]]`
  /// - and composing two of them is `A * B` where `B`'s implicit last row is `[0, 0, 1]`:
  ///
  ///     out[i][j]   = a[i][0]*b[0][j] + a[i][1]*b[1][j]                  j < c - 1
  ///     out[i][c-1] = a[i][0]*b[0][c-1] + a[i][1]*b[1][c-1] + a[i][c-1]
  ///
  /// which is exactly the cell arithmetic `Transform` performs on the device
  /// (`ScriptExec.h`, `ExecTransform`: `Cells[2] = M00*Tx + M01*Ty`), with the same Q16.16
  /// `Multiply` and `Add`. The one difference is the fault: `Transform` faults `TYPE` when a cell
  /// leaves the range, while `Add`/`Multiply` wrap, so a product that overflows wraps here.
  void _matrixProduct(
    _ProgramSlot destination,
    _ProgramSlot left,
    _ProgramSlot right,
    int line,
  ) {
    final rows = destination.type.matrixRows ?? 0;
    final columns = destination.type.matrixColumns ?? 0;
    final linear = columns - 1;
    for (var row = 0; row < rows; row++) {
      for (var column = 0; column < columns; column++) {
        final translation = column == columns - 1;
        var terms = 0;
        for (var k = 0; k < linear; k++) {
          _loadElement(left, row * columns + k, DataType.number, line);
          _loadElement(right, k * columns + column, DataType.number, line);
          _emit('Multiply', literalParameter: 2);
          terms++;
        }
        if (translation) {
          _loadElement(left, row * columns + linear, DataType.number, line);
          terms++;
        }
        _emit('Add', literalParameter: terms);
        _store(destination, row * columns + column);
      }
    }
  }

  /// Whether [type] is the affine shape a product is defined on: `matrix<r, r+1>`.
  static bool _affineShape(ScriptType type) {
    if (type.kind != ScriptTypeKind.matrix) return false;
    final rows = type.matrixRows ?? 0;
    return rows > 0 && type.matrixColumns == rows + 1;
  }

  /// One vector instruction over both operands for `+`, `-`, `.*` and `./`; one scalar `And`/`Or`
  /// per element for `&&`/`||`, because "no vector logical operation exists" (`Script.md:189`).
  void _vectorElementwise(
    _ProgramSlot destination,
    ScriptBinary expression,
    _ProgramSlot left,
    _ProgramSlot right,
    int cells,
  ) {
    final vector = _vectorMnemonicOf(expression.op);
    if (vector != null) {
      for (var at = 0; at < cells; at++) {
        _loadElement(left, at, DataType.number, expression.line);
      }
      for (var at = 0; at < cells; at++) {
        _loadElement(right, at, DataType.number, expression.line);
      }
      _emit(vector, literalParameter: cells);
      for (var at = cells - 1; at >= 0; at--) {
        _store(destination, at);
      }
      return;
    }
    final logic = expression.op == ScriptBinaryOp.and ? 'And' : 'Or';
    for (var at = 0; at < cells; at++) {
      _loadElement(left, at, DataType.bool_, expression.line);
      _loadElement(right, at, DataType.bool_, expression.line);
      _emit(logic, literalParameter: 2);
      _store(destination, at);
    }
  }

  /// "A matrix arithmetic operation is one vector instruction per row, emitted by the app"
  /// (`Script.md` "Instruction Set"), so a row-major matrix is [rows] row-sized instructions.
  void _matrixElementwise(
    _ProgramSlot destination,
    ScriptBinary expression,
    _ProgramSlot left,
    _ProgramSlot right,
  ) {
    final rows = destination.type.matrixRows ?? 0;
    final columns = destination.type.matrixColumns ?? 0;
    final vector = _vectorMnemonicOf(expression.op);
    for (var row = 0; row < rows; row++) {
      final base = row * columns;
      if (vector != null) {
        for (var column = 0; column < columns; column++) {
          _loadElement(left, base + column, DataType.number, expression.line);
        }
        for (var column = 0; column < columns; column++) {
          _loadElement(right, base + column, DataType.number, expression.line);
        }
        _emit(vector, literalParameter: columns);
        for (var column = columns - 1; column >= 0; column--) {
          _store(destination, base + column);
        }
        continue;
      }
      final logic = expression.op == ScriptBinaryOp.and ? 'And' : 'Or';
      for (var column = 0; column < columns; column++) {
        _loadElement(left, base + column, DataType.bool_, expression.line);
        _loadElement(right, base + column, DataType.bool_, expression.line);
        _emit(logic, literalParameter: 2);
        _store(destination, base + column);
      }
    }
  }

  void _loadElement(
    _ProgramSlot slot,
    int element,
    DataType want,
    int line,
  ) {
    _load(slot, element);
    _coerce(
      _programDataType(_elementTypeOf(slot, element)),
      want,
      line,
    );
  }

  void _loadOperand(
    ScriptExpression expression,
    _ProgramSlot? slot,
    int element,
    DataType want,
    _Ctx ctx,
    int line,
  ) {
    if (slot == null) {
      _value(expression, ctx, want: want);
      return;
    }
    _loadElement(slot, element, want, line);
  }

  String? _vectorMnemonicOf(ScriptBinaryOp op) => switch (op) {
    ScriptBinaryOp.add => 'AddV',
    ScriptBinaryOp.subtract => 'SubV',
    ScriptBinaryOp.multiplyElementwise => 'MulV',
    ScriptBinaryOp.divideElementwise => 'DivV',
    _ => null,
  };

  // -- calls ----------------------------------------------------------------------------------

  /// The members `Script Language.md:139-144` states, and no others: "a name that is no member is
  /// refused where it stands, because the list above is the whole of them."
  static const Set<String> _members = {
    'size',
    'sum',
    'dot',
    'rows',
    'cols',
    'floor',
    'ceil',
    'round',
  };

  /// A member call's value, on the instruction set that exists.
  ///
  /// `size`, `rows` and `cols` fold to a literal because a shape is a compile-time constant
  /// (`Script Language.md:139`); `sum` is one n-ary `Add` over the elements (`:140`); `dot` is a
  /// multiply-and-accumulate over the elements (`:141`); and `floor`/`ceil`/`round` are the whole
  /// numbers below, above and nearest, computed exactly from `Modulo`/`Add`/`Subtract`/`Negate`
  /// because Q16.16's fractional word is its own remainder (`:142`).
  void _memberValue(ScriptCall call, _Ctx ctx, {DataType? want}) {
    final callee = call.callee;
    final member = callee.member!;
    if (!_members.contains(member)) {
      _refuse(
        call.line,
        '"$member" is no member: size, sum, dot, rows, cols, floor, ceil and round are the whole '
        'of them (Script Language.md:139-144)',
      );
    }
    final subject = ctx.scope.lookup(callee.name);
    if (subject == null) {
      _refuse(
        call.line,
        '"${callee.name}" is not declared, and a member call takes the value to its left as its '
        'subject (Script Language.md:144)',
      );
    }
    final expected = member == 'dot' ? 1 : 0;
    if (call.arguments.length != expected) {
      _refuse(
        call.line,
        '"${callee.text}" takes $expected argument(s), and this call passes '
        '${call.arguments.length}',
      );
    }
    switch (member) {
      case 'size':
        _requireMemberSubject(subject, ScriptTypeKind.vector, call.line);
        _pushLiteral(subject.type.vectorLength ?? 0);
        _coerce(DataType.integer, want, call.line);
        return;
      case 'rows':
        _requireMemberSubject(subject, ScriptTypeKind.matrix, call.line);
        _pushLiteral(subject.type.matrixRows ?? 0);
        _coerce(DataType.integer, want, call.line);
        return;
      case 'cols':
        _requireMemberSubject(subject, ScriptTypeKind.matrix, call.line);
        _pushLiteral(subject.type.matrixColumns ?? 0);
        _coerce(DataType.integer, want, call.line);
        return;
      case 'sum':
        _requireMemberSubject(subject, ScriptTypeKind.vector, call.line);
        final cells = subject.cells;
        for (var at = 0; at < cells; at++) {
          _loadElement(subject, at, DataType.number, call.line);
        }
        if (cells > 1) _emit('Add', literalParameter: cells);
        _coerce(DataType.number, want, call.line);
        return;
      case 'dot':
        _requireMemberSubject(subject, ScriptTypeKind.vector, call.line);
        final argument = call.arguments.first;
        final other = _containerSlot(argument, ctx);
        if (other.type.kind != ScriptTypeKind.vector ||
            other.cells != subject.cells) {
          _refuse(
            argument.line,
            '"${other.name}" is ${other.type.text} and "dot" takes a vector of the subject\'s own '
            'n, ${subject.type.text} (Script Language.md:141)',
          );
        }
        for (var at = 0; at < subject.cells; at++) {
          _loadElement(subject, at, DataType.number, call.line);
          _loadElement(other, at, DataType.number, call.line);
          _emit('Multiply', literalParameter: 2);
        }
        if (subject.cells > 1) {
          _emit('Add', literalParameter: subject.cells);
        }
        _coerce(DataType.number, want, call.line);
        return;
      case 'floor':
      case 'ceil':
      case 'round':
        _requireMemberSubject(subject, ScriptTypeKind.number, call.line);
        _roundingValue(subject, member, call.line);
        _coerce(DataType.number, want, call.line);
        return;
    }
  }

  void _requireMemberSubject(
    _ProgramSlot subject,
    ScriptTypeKind kind,
    int line,
  ) {
    if (subject.type.kind == kind) return;
    final what = switch (kind) {
      ScriptTypeKind.vector => 'a vector',
      ScriptTypeKind.matrix => 'a matrix',
      _ => 'a number',
    };
    _refuse(
      line,
      'this member acts on $what, and "${subject.name}" is ${subject.type.text} '
      '(Script Language.md:139-144)',
    );
  }

  /// `floor`, `ceil` and `round` of a scalar cell (`Script Language.md:142`).
  ///
  /// A Q16.16 word is a whole number of 1/65536, so its fractional part is `x Modulo 2^16`,
  /// shifted into `[0, 2^16)` and subtracted: `floor(x) = x - frac`. `ceil(x) = -floor(-x)` and
  /// `round(x) = floor(x + 0.5)`; a tie rounds up, which is the one choice the document leaves
  /// open. Every operand is a Q16.16 word, so no conversion is inserted.
  void _roundingValue(_ProgramSlot subject, String member, int line) {
    void pushNumber() => _loadElement(subject, 0, DataType.number, line);
    void pushFloorInput() {
      if (member == 'round') {
        pushNumber();
        _pushLiteral(32768); // 0.5 in Q16.16
        _emit('Add', literalParameter: 2);
        return;
      }
      pushNumber();
      if (member == 'ceil') _emit('Negate');
    }

    // [x, x, 2^16] -> [x, frac] -> [x, frac + 2^16] -> [x, frac in [0, 2^16)] -> [x - frac]
    pushFloorInput();
    pushFloorInput();
    _pushLiteral(65536);
    _emit('Modulo');
    _pushLiteral(65536);
    _emit('Add', literalParameter: 2);
    _pushLiteral(65536);
    _emit('Modulo');
    _emit('Subtract', literalParameter: 2);
    if (member == 'ceil') _emit('Negate');
  }

  void _callStatement(ScriptCall call, _Ctx ctx) {
    final name = call.callee.name;
    if (call.callee.member != null) {
      _memberValue(call, ctx);
      _emit('Drop');
      return;
    }
    if (name == 'delay') {
      if (call.arguments.length != 1) {
        _refuse(call.line, '`delay` takes one span');
      }
      final span = _intLiteral(call.arguments.first);
      if (span == null || span < 0 || span > 0xFFFF) {
        _refuse(
          call.line,
          '`delay` takes a written span of 0 to 65,535 ms (Script Language.md:196)',
        );
      }
      _emit('Delay', literalParameter: span);
      return;
    }
    if (name == 'log') {
      if (call.arguments.length != 1) _refuse(call.line, '`log` takes one code');
      _value(call.arguments.first, ctx, want: DataType.integer);
      _emit('Log');
      return;
    }
    final function = front.functionIndex[name];
    if (function == null) {
      _refuse(
        call.line,
        '"$name" is neither a declared function nor a builtin (Script Language.md:189)',
      );
    }
    final out = _call(call, ctx);
    for (var at = 0; at < out; at++) {
      _emit('Drop');
    }
  }

  void _resultAssign(ScriptResultAssign statement, _Ctx ctx) {
    final call = statement.call;
    final function = front.functionIndex[call.callee.name];
    if (function == null || call.callee.member != null) {
      _refuse(
        statement.line,
        '"${call.callee.text}" is not a declared function, so it states no results',
      );
    }
    final declaration = front.bodies[function]!;
    // The targets are resolved BEFORE the call: a store into an alias reads the field into its
    // cells first, and that access uses the stack, so it has to stand where the stack is empty
    // (Script Language.md:92).
    final destinations = <_ProgramSlot?>[
      for (final target in statement.targets)
        target is ScriptDiscard ? null : _target(target, ctx),
    ];
    final out = _call(call, ctx);
    var words = 0;
    for (var at = 0; at < statement.targets.length; at++) {
      words += _cellsOf(declaration.results[at].type, statement.line);
    }
    if (out != words) {
      _refuse(
        statement.line,
        'the function leaves $out word(s) and these targets take $words',
      );
    }
    for (var at = statement.targets.length - 1; at >= 0; at--) {
      final target = statement.targets[at];
      final type = declaration.results[at].type;
      final cells = _cellsOf(type, statement.line);
      if (target is ScriptDiscard) {
        for (var cell = 0; cell < cells; cell++) {
          _emit('Drop');
        }
        continue;
      }
      final destination = destinations[at]!;
      if (destination.readOnly) {
        _refuse(target.line, '"${destination.name}" is read-only');
      }
      if (cells == 1) {
        // A function whose result is `unknown` leaves a raw word: storing it into a value of known
        // type is the same refusal an assignment earns (card t_e3198576).
        if (_programDataType(type) == DataType.none &&
            _programDataType(destination.type) != DataType.none) {
          _refuseUnknownInto(
            '"${destination.name}"',
            destination.type.text,
            target.line,
          );
        }
        _coerce(
          _programDataType(type),
          _programDataType(destination.type),
          target.line,
        );
        _store(destination, 0);
      } else {
        for (var cell = cells - 1; cell >= 0; cell--) {
          _store(destination, cell);
        }
      }
    }
  }

  /// Pushes the callee's frame base, then the arguments left to right, and emits the `Call`
  /// (`Script.md:50`), returning the words the callee leaves.
  ///
  /// The order is `PullN`'s, not a choice: the callee's prologue pulls its parameters out of
  /// consecutive cells starting at the index, and that index is "the deepest word it pops"
  /// (`Script.md:174`, `ScriptInterp.h` `ScrOpPullN`). The caller has already pushed the argument
  /// words, so the only way the base can be deepest is for the call site to push it FIRST and the
  /// arguments on top of it. Pushing it at the callee (after the arguments) made the first
  /// argument the index and every parameter call faulted `OPERAND`.
  int _call(ScriptCall call, _Ctx ctx) {
    final function = front.functionIndex[call.callee.name];
    if (function == null) {
      _refuse(call.line, '"${call.callee.name}" is not a declared function');
    }
    final declaration = front.bodies[function]!;
    if (call.arguments.length != declaration.parameters.length) {
      _refuse(
        call.line,
        '"${declaration.name}" takes ${declaration.parameters.length} parameter(s) and this '
        'call passes ${call.arguments.length}',
      );
    }
    if (front.functions[function].inCount > 0) {
      _pushLiteral(compiler._frameBase[function]!);
    }
    for (var at = 0; at < declaration.parameters.length; at++) {
      _argument(call.arguments[at], declaration.parameters[at].type, ctx);
    }
    _emit(
      'Call',
      literalParameter: function,
      literalKind: _ParameterKind.function,
    );
    return front.functions[function].outCount;
  }

  void _argument(ScriptExpression argument, ScriptType parameter, _Ctx ctx) {
    if (argument is ScriptStructLiteral) {
      _structLiteralArgument(argument, parameter, ctx);
      return;
    }
    final cells = _cellsOf(parameter, argument.line);
    if (cells > 1) {
      final source = _containerSlot(argument, ctx);
      if (source.cells != cells) {
        _refuse(
          argument.line,
          'the argument holds ${source.cells} cell(s) and the parameter is '
          '${parameter.text} ($cells)',
        );
      }
      for (var at = 0; at < cells; at++) {
        _load(source, at);
      }
      return;
    }
    _checkUnknownValue(
      argument,
      ctx,
      what: 'this call\'s parameter',
      typeName: parameter.text,
      placeIsUnknown: parameter.kind == ScriptTypeKind.unknown,
    );
    _value(argument, ctx, want: _programDataType(parameter));
  }

  /// `{x: 1, y: 2}` as a call's argument: the literal's cells reach the callee in the struct's
  /// declaration order, exactly as a declaration fills them (`Script Language.md:178`: "a struct
  /// argument fills the parameters a field at a time in field order").
  ///
  /// The parameter names the struct, so the literal needs no destination slot of its own: each
  /// field is one value pushed in order, and the `Call` pops them into the callee's frame. A
  /// parameter that is no struct, and a literal that does not name every field of one, are the
  /// same refusals the declaration path raises.
  void _structLiteralArgument(
    ScriptStructLiteral value,
    ScriptType parameter,
    _Ctx ctx,
  ) {
    final struct = parameter.kind == ScriptTypeKind.named
        ? front.structs[parameter.name]
        : null;
    if (struct == null) {
      _refuse(
        value.line,
        'braces fill a struct literal, and this argument\'s parameter is '
        '${parameter.text} (Script Language.md:130-132)',
      );
    }
    final ordered = _orderedFields(struct, value);
    for (var at = 0; at < struct.fields.length; at++) {
      _value(
        ordered[at].value,
        ctx,
        want: _programDataType(struct.fields[at].type),
      );
    }
  }

  void _callValue(ScriptCall call, _Ctx ctx, {DataType? want}) {
    final name = call.callee.name;
    if (call.callee.member != null) {
      _memberValue(call, ctx, want: want);
      return;
    }
    switch (name) {
      case 'time':
        _emit('GetTime');
        _coerce(DataType.integer, want, call.line);
        return;
      case 'min':
      case 'max':
        _minMax(call, ctx, name == 'min' ? 'Minimum' : 'Maximum', want);
        return;
      case 'abs':
        _exactArity(call, 1);
        _value(call.arguments.first, ctx, want: DataType.number);
        _emit('Absolute');
        _coerce(DataType.number, want, call.line);
        return;
      case 'limit':
        _exactArity(call, 3);
        for (final argument in call.arguments) {
          _value(argument, ctx, want: DataType.number);
        }
        _emit('Limit');
        _coerce(DataType.number, want, call.line);
        return;
      case 'select':
        _exactArity(call, 3);
        final result = _callType(call, ctx) ?? const ScriptType.number();
        _value(call.arguments[0], ctx, want: DataType.bool_);
        _value(call.arguments[1], ctx, want: _programDataType(result));
        _value(call.arguments[2], ctx, want: _programDataType(result));
        _emit('Select');
        _coerce(_programDataType(result), want, call.line);
        return;
      case 'pow':
        _exactArity(call, 2);
        for (final argument in call.arguments) {
          _value(argument, ctx, want: DataType.number);
        }
        _emit('Power');
        _coerce(DataType.number, want, call.line);
        return;
      case 'colour':
        _colourCall(call, ctx, want: want);
        return;
      case 'delay':
      case 'log':
        _refuse(call.line, '`$name` is a statement, not a value');
    }
    final function = front.functionIndex[name];
    if (function == null) {
      _refuse(
        call.line,
        '"$name" is neither a declared function nor a builtin (Script Language.md:189)',
      );
    }
    final out = _call(call, ctx);
    if (out != 1) {
      _refuse(
        call.line,
        '"$name" leaves $out word(s) and an expression takes one value',
      );
    }
    final result = front.bodies[function]!.results.isEmpty
        ? const ScriptType.number()
        : front.bodies[function]!.results.first.type;
    _coerce(_programDataType(result), want, call.line);
  }

  /// `colour(r, g, b, a)`: the four bytes of one `colour` cell, in the cell's own order
  /// (`Script Language.md:79`: R lowest, then G, B, A).
  ///
  /// `Compose` built a colour from computed channels in the old model, and the retired instruction
  /// has no successor in this format, so the construction is `BytePut` - "Cell, byte index and
  /// byte, pushes the edited cell" (`Script.md:180`) - four times over a zero cell. A channel is a
  /// whole number, and `BytePut` keeps its low byte, so `colour(1, 2, 3, 4)` and a computed
  /// channel take the same path. Four written channels need no code at all: the word is folded
  /// here, because a colour whose bytes are all known is a constant.
  void _colourCall(ScriptCall call, _Ctx ctx, {DataType? want}) {
    _exactArity(call, 4);
    final written = <int>[];
    for (final argument in call.arguments) {
      final value = _intOfNoContext(argument);
      if (value == null) {
        written.clear();
        break;
      }
      written.add(value & 0xFF);
    }
    if (written.length == 4) {
      // R in the lowest byte, then G, B, A (`Script Language.md:79`): the cell itself, with no
      // reorder - the reorder belongs to the `0xAARRGGBB` spelling, not to four channels.
      _pushLiteral(
        (written[0] |
                (written[1] << 8) |
                (written[2] << 16) |
                (written[3] << 24))
            .toSigned(32),
      );
      _coerce(DataType.colour, want, call.line);
      return;
    }
    _pushLiteral(0);
    for (var channel = 0; channel < 4; channel++) {
      _pushLiteral(channel);
      _value(call.arguments[channel], ctx, want: DataType.integer);
      _emit('BytePut');
    }
    _coerce(DataType.colour, want, call.line);
  }

  /// A whole number written in the text, or null when the expression is not one.
  ///
  /// `_intOf` reads a literal and a unary minus, which is the whole of what a folded channel may
  /// be: a `const` name is a data word rather than a value this fold reads, and folding it here
  /// would mean deciding what its cell holds.
  int? _intOfNoContext(ScriptExpression expression) {
    if (expression is ScriptLiteral && expression.number != null) {
      final value = expression.number!;
      if (value != value.truncateToDouble()) return null;
      return value.toInt();
    }
    if (expression is ScriptUnary && expression.op == ScriptUnaryOp.negate) {
      final inner = _intOfNoContext(expression.operand);
      return inner == null ? null : -inner;
    }
    return null;
  }

  void _exactArity(ScriptCall call, int arity) {
    if (call.arguments.length != arity) {
      _refuse(
        call.line,
        '`${call.callee.name}` takes $arity argument(s), and this call passes '
        '${call.arguments.length}',
      );
    }
  }

  void _minMax(
    ScriptCall call,
    _Ctx ctx,
    String mnemonic,
    DataType? want,
  ) {
    if (call.arguments.length < 2) {
      _refuse(call.line, '`${call.callee.name}` takes two or more arguments');
    }
    for (final argument in call.arguments) {
      _value(argument, ctx, want: DataType.number);
    }
    _emit(mnemonic, literalParameter: call.arguments.length);
    _coerce(DataType.number, want, call.line);
  }

  ScriptType? _callType(ScriptCall call, _Ctx ctx) {
    final member = call.callee.member;
    if (member != null) {
      return switch (member) {
        'size' || 'rows' || 'cols' => const ScriptType.index(),
        'sum' || 'dot' || 'floor' || 'ceil' || 'round' => const ScriptType.number(),
        _ => null,
      };
    }
    final function = front.functionIndex[call.callee.name];
    if (function != null) {
      final results = front.bodies[function]!.results;
      return results.isEmpty ? null : results.first.type;
    }
    switch (call.callee.name) {
      case 'time':
        return const ScriptType.index();
      case 'select':
        return call.arguments.length > 1
            ? _typeOf(call.arguments[1], ctx)
            : null;
      case 'min':
      case 'max':
      case 'abs':
      case 'limit':
      case 'pow':
        return const ScriptType.number();
      case 'colour':
        return const ScriptType.colour();
      default:
        return null;
    }
  }

  ScriptType _typeOf(ScriptExpression expression, _Ctx ctx) {
    switch (expression) {
      case ScriptLiteral literal:
        return literal.boolean != null
            ? const ScriptType.bool()
            : const ScriptType.number();
      case ScriptNameRef name:
        return _named(name, ctx).type;
      case ScriptIndex index:
        final slot = _containerSlot(index.target, ctx);
        final at = _subscriptOffset(
          slot,
          index.index,
          index.secondIndex,
          index.line,
        );
        return _elementTypeOf(slot, at);
      case ScriptUnary unary:
        return unary.op == ScriptUnaryOp.not
            ? const ScriptType.bool()
            : _typeOf(unary.operand, ctx);
      case ScriptBinary binary:
        if (binary.isComparison ||
            binary.op == ScriptBinaryOp.and ||
            binary.op == ScriptBinaryOp.or) {
          return const ScriptType.bool();
        }
        final left = _typeOf(binary.left, ctx);
        final right = _typeOf(binary.right, ctx);
        if (left.kind == ScriptTypeKind.indexCell &&
            right.kind == ScriptTypeKind.indexCell &&
            binary.op != ScriptBinaryOp.multiply &&
            binary.op != ScriptBinaryOp.divide) {
          return const ScriptType.index();
        }
        return const ScriptType.number();
      case ScriptCall call:
        return _callType(call, ctx) ?? const ScriptType.number();
      case ScriptBracket bracket:
        return ScriptType.vector(bracket.elements.length);
      case ScriptStructLiteral():
        // A struct literal takes its type from the declaration it fills; the compile reads the
        // destination's cells, not an inferred one (`Script Language.md:130-132`).
        return const ScriptType.number();
    }
    return const ScriptType.number();
  }
}
