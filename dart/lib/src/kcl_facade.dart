// High-level facade for the KCL language core.
//
// This mirrors the ergonomic surface of kcl-go's `pkg/kcl` (and the
// Python / Ruby / Java / Kotlin / .NET / Node.js facades of this repo) on top
// of the typed RPC wrappers in `kcl_lib.dart`. Where `kcl_lib.dart` is a thin
// protobuf-shaped layer — one Dart call per `spec.proto` RPC — the facade is
// the layer a caller actually wants:
//
//   * `run(code, options: ...)` / `runFiles(paths, options: ...)` build the
//     `ExecProgramArgs` payload for you instead of spelling out 22 fields.
//   * The multi-document YAML/JSON stream the runtime emits is split into
//     `KclResult` values, each YAML document paired with its own JSON value.
//
// Design notes (Dart-first, not a kcl-go transliteration):
//   * Options are one immutable [KclOptions] value object with named fields,
//     passed as `options:` — no builder, no positional options.
//   * Failures throw [KclError], the same exception the typed wrappers raise.
//   * `kcl.yaml` settings are resolved through the native
//     `loadSettingsFiles` RPC — no YAML parsing happens in Dart and no YAML
//     dependency is introduced. Settings form the base; explicit option keys
//     win, mirroring kcl-go's `Option.Merge`.
//
// Everything here is built on the public wrappers, so a change to the ABI
// surfaces in one place.

import 'dart:collection';
import 'dart:convert';

import 'kcl_lib.dart';

// ---------------------------------------------------------------------------
// Options
// ---------------------------------------------------------------------------

/// Options accepted by [run] and [runFiles].
///
/// Every field is optional and `null` means "not specified": unspecified
/// fields fall back to whatever a `kcl.yaml` settings file supplied (see
/// [settings]) and then to the runtime's own default. Passing an explicit
/// `false` is meaningful and overrides a `true` coming from a settings file.
class KclOptions {
  /// Path or paths of `kcl.yaml` settings file(s) to load before running.
  ///
  /// Accepts a single path, a `List<String>` of paths, or a
  /// `Map<String, String>` of external package name to package path — the
  /// `-E` flag. Settings are resolved by the native `loadSettingsFiles` RPC.
  final Object? settings;

  /// Working directory the core resolves relative paths against. Defaults to
  /// the settings RPC's own default of `.`.
  final String? workDir;

  /// `option()` values, the `-D name=value` flag, e.g.
  /// `{'env': 'prod', 'replicas': 3}`.
  ///
  /// The runtime decodes each value the way the CLI does: valid JSON becomes
  /// the matching KCL value (`'3'` is an int, `'null'` is `None`) and anything
  /// else stays a string. A [String] is therefore passed through unchanged,
  /// and any other value is JSON-encoded first, so `int`, `double`, `bool`,
  /// `null`, `List` and `Map` values keep their type. Appended after the
  /// `kcl_options` of a settings file; the runtime takes the last value given
  /// for a name, so an explicit value wins over the file.
  ///
  /// An empty name, or a value `jsonEncode` cannot encode, throws [KclError].
  final Map<String, Object?>? args;

  /// `--override` specs, e.g. `['a.b=1', 'c="x"']`. Appended to any overrides
  /// coming from a settings file, in that order.
  final List<String>? overrides;

  /// `--select` path selectors, e.g. `['app.replicas']`.
  final List<String>? selectors;

  /// External packages available to the program, as `-E name=path` pairs.
  final List<ExternalPkg>? externalPkgs;

  final bool? disableNone;
  final bool? sortKeys;
  final bool? showHidden;
  final bool? includeSchemaTypePath;
  final bool? strictRangeCheck;
  final bool? fastEval;

  /// Also writes [overrides] back into the KCL source files they apply to
  /// (`print_override_ast`, kcl-go's `WithPrintOverridesAST`).
  final bool? printOverrideAst;

  /// Verbosity level (`-v`); `verbose >= 1` prints the execution trace.
  final int? verbose;

  /// Non-zero enables debug output (`--debug`).
  final int? debug;

  /// `--error-format`, e.g. `json`.
  final String? errorFormat;

  /// Output format, e.g. `json` or `yaml`. Leaving this null keeps both
  /// renderings, which is what makes [KclResult.get] usable.
  final String? format;

  /// Requests a Source Map v3 document mapping the generated YAML back to the
  /// KCL source (kcl-go's `WithSourcemapOutput`); read it from
  /// [KclResultList.sourcemap]. The runtime records this path as the map's
  /// `file` entry and does not write a file.
  final String? sourcemapOutput;

  /// Receives the runtime's `log_message`, the output of the program's
  /// `print()` calls (kcl-go's `WithLogger`): `stdout`, a [StringBuffer] or
  /// any other [StringSink].
  ///
  /// It is written before the run's error is raised, so the output printed
  /// before a failing `assert` or `check` still arrives. It is not called
  /// when the run printed nothing.
  final StringSink? logger;

  const KclOptions({
    this.settings,
    this.workDir,
    this.args,
    this.overrides,
    this.selectors,
    this.externalPkgs,
    this.disableNone,
    this.sortKeys,
    this.showHidden,
    this.includeSchemaTypePath,
    this.strictRangeCheck,
    this.fastEval,
    this.printOverrideAst,
    this.verbose,
    this.debug,
    this.errorFormat,
    this.format,
    this.sourcemapOutput,
    this.logger,
  });

  /// The external packages in the convenience `-E name=path` map form.
  ///
  /// Returns `null` when [settings] is not a map, so callers can tell "no
  /// settings map" apart from "an empty settings map".
  Map<String, String>? get settingsPackageMap {
    final s = settings;
    return s is Map<String, String> ? s : null;
  }

  /// The settings file paths, or an empty list when none were given.
  List<String> get settingsFiles {
    final s = settings;
    if (s is String) {
      if (s.isEmpty) {
        throw KclError('options.settings must be a non-empty string');
      }
      return [s];
    }
    if (s is List<String>) {
      if (s.isEmpty || s.any((f) => f.isEmpty)) {
        throw KclError(
            'options.settings must be a non-empty string or a list of strings');
      }
      return s;
    }
    if (s is Map<String, String>) return const [];
    if (s == null) return const [];
    throw KclError(
        'options.settings must be a string, a List<String> or a Map<String, String>');
  }
}

/// Internal option bag, populated from the settings RPC and then overlaid with
/// the explicit [KclOptions]. Repeated fields append; scalars overwrite.
class _Base {
  final List<String> paths = [];
  final List<String> sources = [];
  final List<Argument> args = [];
  final List<String> overrides = [];
  final List<String> selectors = [];
  final List<ExternalPkg> externalPkgs = [];

  String? workDir;
  bool? disableNone;
  bool? sortKeys;
  bool? showHidden;
  bool? includeSchemaTypePath;
  bool? strictRangeCheck;
  bool? fastEval;
  bool? printOverrideAst;
  int? verbose;
  int? debug;
  String? errorFormat;
  String? format;
  String? sourcemapOutput;

  ExecProgramArgs materialize() => ExecProgramArgs(
        kFilenameList: paths,
        kCodeList: sources,
        args: args,
        overrides: overrides,
        printOverrideAst: printOverrideAst,
        externalPkgs: externalPkgs,
        workDir: workDir ?? '',
        strictRangeCheck: strictRangeCheck,
        disableNone: disableNone,
        verbose: verbose ?? 0,
        debug: debug ?? 0,
        sortKeys: sortKeys,
        includeSchemaTypePath: includeSchemaTypePath,
        showHidden: showHidden,
        pathSelector: selectors,
        fastEval: fastEval,
        errorFormat: errorFormat ?? '',
        format: format ?? '',
        // proto3 `optional`: left unset (no source map) unless requested.
        sourcemapOutput: sourcemapOutput,
      );
}

/// Overlays the explicitly-set options on the bag. A `null` option means
/// "inherit from the settings file, else the runtime default", so only the
/// non-null ones are assigned.
void _overlayOptions(_Base base, KclOptions opts) {
  if (opts.workDir != null) base.workDir = opts.workDir;
  if (opts.args != null) base.args.addAll(_normalizeArgs(opts.args!));
  if (opts.overrides != null) base.overrides.addAll(opts.overrides!);
  if (opts.selectors != null) base.selectors.addAll(opts.selectors!);
  if (opts.externalPkgs != null) {
    base.externalPkgs.addAll(_normalizeExternalPkgs(opts.externalPkgs));
  }
  if (opts.disableNone != null) base.disableNone = opts.disableNone;
  if (opts.sortKeys != null) base.sortKeys = opts.sortKeys;
  if (opts.showHidden != null) base.showHidden = opts.showHidden;
  if (opts.includeSchemaTypePath != null) {
    base.includeSchemaTypePath = opts.includeSchemaTypePath;
  }
  if (opts.strictRangeCheck != null) {
    base.strictRangeCheck = opts.strictRangeCheck;
  }
  if (opts.fastEval != null) base.fastEval = opts.fastEval;
  if (opts.printOverrideAst != null) {
    base.printOverrideAst = opts.printOverrideAst;
  }
  if (opts.verbose != null) base.verbose = opts.verbose;
  if (opts.debug != null) base.debug = opts.debug;
  if (opts.errorFormat != null) base.errorFormat = opts.errorFormat;
  if (opts.format != null) base.format = opts.format;
  if (opts.sourcemapOutput != null) {
    base.sourcemapOutput = opts.sourcemapOutput;
  }
}

/// Turns [KclOptions.args] into the proto `Argument` list, in map order.
///
/// The runtime decodes every value like the CLI's `-D` flag: valid JSON
/// becomes the matching KCL value, anything else stays a string. Strings are
/// passed through as they are; every other value is JSON-encoded so it
/// arrives with its type.
List<Argument> _normalizeArgs(Map<String, Object?> args) {
  return args.entries.map((e) {
    if (e.key.isEmpty) {
      throw KclError('options.args names must be non-empty strings');
    }
    final value = e.value;
    if (value is String) return Argument(name: e.key, value: value);
    try {
      return Argument(name: e.key, value: jsonEncode(value));
    } on JsonUnsupportedObjectError catch (err) {
      throw KclError(
          'options.args.${e.key} could not be encoded as JSON: $err');
    }
  }).toList();
}

/// Copy a [LoadSettingsFilesResult] onto the base bag.
///
/// Field correspondences:
///   * `kclCliConfigs.files` → `k_filename_list`, resolved natively against
///     the RPC `work_dir` (`${PWD}` is *not* expanded by the native loader)
///   * `kclCliConfigs.output` → `format` (`json` / `yaml`)
///   * `kclCliConfigs.overrides` → `overrides`
///   * `kclCliConfigs.pathSelector` → `path_selector`
///   * `kclCliConfigs.strictRangeCheck` / `disableNone` / `verbose` / `debug`
///     / `sortKeys` / `showHidden` / `includeSchemaTypePath` / `fastEval`
///     → the same-named options
///   * `kclOptions[{key, value}]` → `args`; the values arrive already
///     serialized as KCL literals
///
/// Not mappable through the RPC: `kcl_cli_configs.package_maps`. The proto
/// `CliConfig` message carries no `packageMaps` field, so external packages
/// declared only in a settings file are dropped — the same limitation every
/// other facade that parses settings through the RPC has.
void _applySettings(_Base base, LoadSettingsFilesResult loaded) {
  final cfg = loaded.kclCliConfigs;
  if (cfg.files.isNotEmpty) {
    base.paths.addAll(cfg.files.where((f) => f.isNotEmpty));
  }
  if (cfg.output.isNotEmpty) {
    base.format = cfg.output;
  }
  base.overrides.addAll(cfg.overrides.where((o) => o.isNotEmpty));
  base.selectors.addAll(cfg.pathSelector.where((s) => s.isNotEmpty));
  base.strictRangeCheck = _orTrue(base.strictRangeCheck, cfg.strictRangeCheck);
  base.disableNone = _orTrue(base.disableNone, cfg.disableNone);
  base.showHidden = _orTrue(base.showHidden, cfg.showHidden);
  base.includeSchemaTypePath =
      _orTrue(base.includeSchemaTypePath, cfg.includeSchemaTypePath);
  base.fastEval = _orTrue(base.fastEval, cfg.fastEval);
  base.sortKeys = _orTrue(base.sortKeys, cfg.sortKeys);
  base.verbose = cfg.verbose.toInt();
  if (cfg.debug) {
    base.debug = 1;
  }
  for (final option in loaded.kclOptions) {
    if (option.key.isNotEmpty) {
      base.args.add(Argument(name: option.key, value: option.value));
    }
  }
}

bool? _orTrue(bool? current, bool flag) => flag ? true : current;

List<ExternalPkg> _normalizeExternalPkgs(Object? value) {
  if (value is List<ExternalPkg>) return value;
  if (value is Map<String, String>) {
    return value.entries
        .map((e) => ExternalPkg(pkgName: e.key, pkgPath: e.value))
        .toList();
  }
  throw KclError(
      'options.externalPkgs must be a List<ExternalPkg> or a '
      'Map<String, String> of name to path');
}

// ---------------------------------------------------------------------------
// Results
// ---------------------------------------------------------------------------

String _stripTrailingNewlines(String s) {
  var end = s.length;
  while (end > 0 && s.codeUnitAt(end - 1) == 0x0a) {
    end--;
  }
  return s.substring(0, end);
}

/// Splits a YAML stream into its documents on `---` separator lines.
///
/// A separator line may carry trailing whitespace or a `#` comment; anything
/// else on it throws [KclError]. Mirrors kcl-go's exported `SplitDocuments`.
/// Empty documents (e.g. from a leading separator) are dropped.
List<String> splitDocuments(String text) {
  final docs = <String>[];
  if (text.isEmpty) return docs;

  final current = <String>[];
  for (final rawLine in text.split('\n')) {
    final line =
        rawLine.endsWith('\r') ? rawLine.substring(0, rawLine.length - 1) : rawLine;
    if (line.startsWith('---')) {
      final rest = line.substring(3).trim();
      if (rest.isNotEmpty && !rest.startsWith('#')) {
        throw KclError('invalid document separator: ${line.trim()}');
      }
      docs.add(current.join('\n'));
      current.clear();
    } else {
      current.add(rawLine);
    }
  }
  docs.add(current.join('\n'));

  return docs
      .map(_stripTrailingNewlines)
      .where((doc) => doc.trim().isNotEmpty)
      .toList();
}

/// The runtime emits a JSON *stream* for multi-document results: one compact
/// JSON value per line, so splitting on newlines is safe.
List<Object?> parseJsonStream(String json) {
  final values = <Object?>[];
  for (final line in json.split('\n')) {
    if (line.trim().isEmpty) continue;
    try {
      values.add(jsonDecode(line));
    } on FormatException catch (e) {
      throw KclError('failed to parse KCL JSON result: ${e.message}');
    }
  }
  return values;
}

/// One evaluated configuration document.
///
/// [value] is the document decoded from the runtime's JSON stream: nested
/// `Map<String, Object?>` / `List<Object?>` with Dart scalars inside. It is
/// null when the runtime emitted no JSON for the document: in a YAML-only run,
/// and for the list, scalar and None documents of a multi-document
/// `manifests.yaml_stream`, whose JSON stream only carries the mappings. Read
/// [yamlString] for those.
class KclResult {
  /// The decoded document, or null when the run produced no JSON for it.
  final Object? value;

  final String _yamlDocument;
  final String? _jsonDocument;

  const KclResult(this.value, this._yamlDocument, this._jsonDocument);

  /// The YAML rendering of this document, exactly as the runtime emitted it.
  ///
  /// Empty when the run was JSON-only.
  String get yamlString => _yamlDocument;

  /// The JSON rendering of this document's value.
  ///
  /// When the runtime emitted no JSON for this document, falls back to
  /// re-encoding [value]; when there is no value either (a YAML-only run, or a
  /// list, scalar or None document of a stream) this returns `''`.
  String get jsonString {
    final document = _jsonDocument;
    if (document != null) return document;
    final v = value;
    return v == null ? '' : jsonEncode(v);
  }

  /// Looks up a dotted path in the parsed document.
  ///
  /// Dots navigate nested maps (`'a.b.c'`) and integer segments index into
  /// lists (`'a.0.b'`). Returns null when any segment is missing, when a
  /// segment is not an index of a list, or when the path is null.
  Object? get(String? dottedPath) {
    final v = value;
    if (dottedPath == null) return v;

    Object? current = v;
    for (final segment in dottedPath.split('.')) {
      if (current is List<Object?>) {
        final index = int.tryParse(segment);
        if (index == null || index < 0 || index >= current.length) return null;
        current = current[index];
      } else if (current is Map<Object?, Object?>) {
        if (!current.containsKey(segment)) return null;
        current = current[segment];
      } else {
        return null;
      }
    }
    return current;
  }

  /// The document as a map; throws [KclError] when it is not one.
  Map<Object?, Object?> toMap() {
    final v = value;
    if (v is Map<Object?, Object?>) return v;
    if (v == null) {
      throw KclError('failed to convert result to map: $_noJsonHint');
    }
    throw KclError('failed to convert result to map: got ${_typeNameOf(v)}');
  }

  /// The document as a list; throws [KclError] when it is not one.
  List<Object?> toList() {
    final v = value;
    if (v is List<Object?>) return v;
    if (v == null) {
      throw KclError('failed to convert result to list: $_noJsonHint');
    }
    throw KclError('failed to convert result to list: got ${_typeNameOf(v)}');
  }

  @override
  String toString() => 'KclResult($jsonString)';
}

const _noJsonHint =
    'the runtime emitted no JSON for this document (options.format == "yaml", '
    'or a list, scalar or None document of a manifests.yaml_stream); value '
    'access requires the JSON result — drop `format` from the options or read '
    'yamlString instead';

String _typeNameOf(Object? value) {
  if (value == null) return 'null';
  if (value is List) return 'list';
  if (value is Map) return 'map';
  return value.runtimeType.toString();
}

/// The documents produced by a run.
///
/// Extends [UnmodifiableListView], so `first`, `last`, `map`, `where`, `where`,
/// `length`, indexed access and iteration all work out of the box, and the
/// run's output cannot be mutated through it. [first] and [last] throw
/// [StateError] on an empty result, per the Dart convention.
class KclResultList extends UnmodifiableListView<KclResult> {
  final ExecProgramResult? _raw;

  KclResultList(List<KclResult> results, [this._raw])
      : super(List<KclResult>.unmodifiable(results));

  /// The document at `index`.
  @override
  KclResult operator [](int index) => super[index];

  /// The raw `json_result` string emitted by the runtime (`''` when absent).
  String get rawJsonResult => _raw?.jsonResult ?? '';

  /// The raw `yaml_result` string emitted by the runtime (`''` when absent).
  String get rawYamlResult => _raw?.yamlResult ?? '';

  /// Log output produced by the run (`''` when absent).
  String get logMessage => _raw?.logMessage ?? '';

  /// The Source Map v3 document requested with [KclOptions.sourcemapOutput]
  /// (`''` when none was requested), mirroring kcl-go's
  /// `KCLResultList.GetSourcemap`.
  String get sourcemap => _raw?.sourcemap ?? '';

  @override
  String toString() => 'KclResultList(${super.join(', ')})';
}

/// The shape of a YAML document or sequence item emitted by the runtime.
enum _Shape { mapping, list, scalar }

/// A quoted mapping key at the start of a line: `'key':` or `"key":`.
final _quotedKey =
    RegExp(r'''^(?:'(?:[^']|'')*'|"(?:[^"\\]|\\.)*")[ \t]*:(?:[ \t]|$)''');

/// The `:` that ends an unquoted mapping key: followed by a blank or the end
/// of the line.
final _plainKey = RegExp(r':(?:[ \t]|$)');

/// The shape of the node that starts the runtime-emitted YAML [line].
///
/// `{}` or a `key:` line whose key is plain or quoted is a mapping, and `- `,
/// a bare `-` or `[` starts a list. Anything else is a scalar: block strings
/// start with `|` or `>`, and a scalar never holds an unquoted `: ` or a
/// trailing `:`, because the runtime quotes such strings (`'a: b'`, `'key:'`).
_Shape _shapeOf(String line) {
  if (line.startsWith('{')) return _Shape.mapping;
  if (line == '-' || line.startsWith('- ') || line.startsWith('[')) {
    return _Shape.list;
  }
  if (line.startsWith('|') || line.startsWith('>')) return _Shape.scalar;
  if (line.startsWith("'") || line.startsWith('"')) {
    return _quotedKey.hasMatch(line) ? _Shape.mapping : _Shape.scalar;
  }
  return _plainKey.hasMatch(line) ? _Shape.mapping : _Shape.scalar;
}

/// Whether the JSON [value] can be the value of a document of [shape].
bool _fits(_Shape shape, Object? value) => switch (shape) {
      _Shape.mapping => value is Map,
      _Shape.list => value is List,
      _Shape.scalar => value is! Map && value is! List,
    };

/// The non-blank lines of [document], without a trailing `\r`.
List<String> _lines(String document) => [
      for (final line in document.split('\n'))
        if (line.trim().isNotEmpty)
          line.endsWith('\r') ? line.substring(0, line.length - 1) : line,
    ];

int _indentOf(String line) => line.length - line.trimLeft().length;

/// Whether [line] holds a block sequence item (`- ...` or a bare `-`) at
/// column [indent].
bool _isItemAt(String line, int indent) =>
    _indentOf(line) == indent &&
    line.length > indent &&
    line[indent] == '-' &&
    (line.length == indent + 1 || line[indent + 1] == ' ');

/// How many values the runtime puts in the JSON stream for the list
/// [document] of a `manifests.yaml_stream`: one for every item that is a
/// mapping, looking into nested lists but not into the mappings themselves.
int _streamMappingsInList(String document) {
  final lines = _lines(document);
  var count = 0;

  // Walks the block sequence whose first item is at column [indent] of
  // lines[i], and returns the index of the first line after the sequence.
  int walk(int i, int indent) {
    while (true) {
      final rest = lines[i].substring(indent + 1);
      final content = rest.trimLeft();
      if (content.isEmpty) {
        // A bare `-`: the item's node starts on the next, deeper line.
        i++;
        if (i < lines.length && _indentOf(lines[i]) > indent) {
          final itemIndent = _indentOf(lines[i]);
          if (_isItemAt(lines[i], itemIndent)) {
            i = walk(i, itemIndent);
          } else if (_shapeOf(lines[i].trimLeft()) == _Shape.mapping) {
            count++;
          }
        }
      } else if (content == '-' || content.startsWith('- ')) {
        // `- - ...`: a nested sequence whose first item is on this line.
        i = walk(i, indent + 1 + rest.length - content.length);
      } else {
        if (_shapeOf(content) == _Shape.mapping) count++;
        i++;
      }
      // The rest of the item (more keys, nested values, block text) is
      // indented deeper than its `-`.
      while (i < lines.length && _indentOf(lines[i]) > indent) {
        i++;
      }
      if (i >= lines.length || !_isItemAt(lines[i], indent)) return i;
    }
  }

  if (lines.isNotEmpty && _isItemAt(lines.first, 0)) walk(0, 0);
  return count;
}

/// Maps each YAML document to the index of its JSON stream value, or -1 when
/// it has none.
///
/// A plain result, or a stream whose documents are all mappings, has one JSON
/// value per document. A `manifests.yaml_stream` of other values does not:
/// the runtime puts only mappings in its JSON stream, one for every mapping
/// document and one for every mapping inside a list document (nested lists
/// included), and nothing for scalars and None. The documents are then
/// matched against that layout: mappings take their own value, while lists
/// and scalars have none. If the layout does not add up, no document gets a
/// value, rather than another document's.
List<int> _jsonIndexes(List<String> documents, List<Object?> values) {
  final shapes = [
    for (final document in documents) _shapeOf(_lines(document).first),
  ];
  if (documents.length == values.length &&
      Iterable<int>.generate(documents.length)
          .every((i) => _fits(shapes[i], values[i]))) {
    return List<int>.generate(documents.length, (i) => i);
  }
  var next = 0;
  final indexes = <int>[];
  for (var i = 0; i < documents.length; i++) {
    switch (shapes[i]) {
      case _Shape.mapping:
        indexes.add(next++);
      case _Shape.list:
        indexes.add(-1);
        next += _streamMappingsInList(documents[i]);
      case _Shape.scalar:
        indexes.add(-1);
    }
  }
  final matches = next == values.length &&
      indexes.every((j) => j < 0 || values[j] is Map);
  return matches ? indexes : List<int>.filled(documents.length, -1);
}

/// Port of kcl-go's `ExecResultToKCLResult`: raise `err_message`, then pair the
/// YAML documents (split on `---`) with the JSON stream values (see
/// [_jsonIndexes]).
KclResultList _wrapResult(ExecProgramResult resp) {
  if (resp.errMessage.isNotEmpty) {
    throw KclError(resp.errMessage);
  }
  final yamlResult = resp.yamlResult;
  final jsonResult = resp.jsonResult;
  if (yamlResult.trim().isEmpty && jsonResult.trim().isEmpty) {
    return KclResultList(const [], resp);
  }

  final documents = splitDocuments(yamlResult);
  final lines = jsonResult
      .split('\n')
      .where((l) => l.trim().isNotEmpty)
      .toList();
  final values = parseJsonStream(jsonResult);

  if (documents.isEmpty) {
    // JSON-only run (`format: 'json'`): one result per JSON value.
    return KclResultList([
      for (var i = 0; i < values.length; i++) KclResult(values[i], '', lines[i]),
    ], resp);
  }
  final indexes = _jsonIndexes(documents, values);
  return KclResultList([
    for (var i = 0; i < documents.length; i++)
      indexes[i] < 0
          ? KclResult(null, documents[i], null)
          : KclResult(values[indexes[i]], documents[i], lines[indexes[i]]),
  ], resp);
}

// ---------------------------------------------------------------------------
// Entry points
// ---------------------------------------------------------------------------

KclResultList _runInternal(List<String> sources, List<String> paths,
    KclOptions? options) {
  final opts = options ?? const KclOptions();
  final base = _Base();

  final settingsPkgs = opts.settingsPackageMap;
  if (settingsPkgs != null) {
    base.externalPkgs.addAll(_normalizeExternalPkgs(settingsPkgs));
  }

  if (opts.settingsFiles.isNotEmpty) {
    final loaded = loadSettingsFiles(LoadSettingsFilesArgs(
      workDir: opts.workDir ?? '',
      files: opts.settingsFiles,
    ));
    _applySettings(base, loaded);
  }

  base.paths.addAll(paths);
  base.sources.addAll(sources);
  _overlayOptions(base, opts);

  if (base.sources.isNotEmpty) {
    // Inline sources take precedence over settings-provided files. Mixing
    // `k_code_list` with `k_filename_list` makes the runtime treat the code
    // as the (replacement) content of those files — never what a caller of
    // [run] wants. Everything else the settings file provided (`kcl_options`,
    // overrides, flags) still applies to the code.
    base.paths.clear();
  }
  if (base.paths.isEmpty && base.sources.isEmpty) {
    throw KclError('kcl.run: no KCL file or code');
  }

  final resp = execProgram(base.materialize());
  // As in kcl-go's `ExecResultToKCLResult`, the log goes out before
  // `err_message` is raised, so a failing run keeps its `print()` output.
  final logger = opts.logger;
  if (logger != null && resp.logMessage.isNotEmpty) {
    logger.write(resp.logMessage);
  }
  return _wrapResult(resp);
}

/// Evaluates in-memory KCL `code` and returns the parsed documents.
///
/// Throws [KclError] on any failure.
///
/// ```dart
/// final results = run('alice = {age = 18}');
/// print(results[0].get('alice.age')); // 18
/// ```
KclResultList run(String code, {KclOptions? options}) =>
    _runInternal([code], const [], options);

/// Evaluates the KCL file(s) at [paths] and returns the parsed documents.
///
/// Throws [KclError] on any failure.
KclResultList runFiles(List<String> paths, {KclOptions? options}) {
  _assertPaths(paths);
  return _runInternal(const [], paths, options);
}

void _assertPaths(List<String> paths) {
  if (paths.isEmpty || paths.any((p) => p.isEmpty)) {
    throw KclError('paths must be a non-empty list of non-empty strings');
  }
}

/// High-level KCL facade.
///
/// The native binding is stateless, so instances carry no configuration; [run]
/// and [runFiles] are exposed as top-level functions and this class exists so
/// that `Kcl.run(...)` reads the same way it does in the other bindings.
class Kcl {
  const Kcl._();

  /// See [run].
  static KclResultList run(String code, {KclOptions? options}) =>
      _runInternal([code], const [], options);

  /// See [runFiles].
  static KclResultList runFiles(List<String> paths, {KclOptions? options}) {
    _assertPaths(paths);
    return _runInternal(const [], paths, options);
  }
}
