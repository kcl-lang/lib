// Tests for the high-level facade (`lib/src/kcl_facade.dart`).
//
// Run from dart/ with `make test`, or directly:
//     KCL_DART_LIB=../go/lib/<platform>/libkcl.dylib dart test
//
// The pure helpers (`splitDocuments`, `parseJsonStream`, dotted-path `get`)
// are exercised without touching the native core; the entry points need
// `libkcl` like the rest of the suite.

import 'dart:convert';
import 'dart:io';

import 'package:kcl_lib/kcl_lib.dart';
import 'package:test/test.dart';

// Fixtures live in test/test_data/, resolved against the package root: the
// `dart test` runner compiles to a temp kernel file, so `Platform.script` does
// not point back at the test source, but the CWD is always the package root.
final String _testData = '${Directory.current.path}/test/test_data';

void main() {
  group('splitDocuments', () {
    test('returns a single document when there is no separator', () {
      expect(splitDocuments('a: 1\nb: 2\n'), ['a: 1\nb: 2']);
    });

    test('splits on --- and drops empty documents', () {
      expect(
        splitDocuments('---\na: 1\n---\nb: 2\n'),
        ['a: 1', 'b: 2'],
      );
      expect(splitDocuments('---\n---\na: 1\n'), ['a: 1']);
    });

    test('tolerates trailing whitespace and comments on the separator', () {
      expect(splitDocuments('a: 1\n---   \nb: 2\n'), ['a: 1', 'b: 2']);
      expect(splitDocuments('a: 1\n--- # first\nb: 2\n'), ['a: 1', 'b: 2']);
    });

    test('strips trailing newlines from each document', () {
      expect(splitDocuments('a: 1\n\n\n---\nb: 2'), ['a: 1', 'b: 2']);
    });

    test('rejects a separator carrying content', () {
      expect(
        () => splitDocuments('a: 1\n--- oops\nb: 2\n'),
        throwsA(isA<KclError>()),
      );
    });

    test('returns an empty list for empty input', () {
      expect(splitDocuments(''), isEmpty);
      expect(splitDocuments('\n\n'), isEmpty);
    });
  });

  group('parseJsonStream', () {
    test('decodes one value per non-blank line', () {
      expect(
        parseJsonStream('{"a": 1}\n\n{"b": [1, 2]}\n'),
        [
          {'a': 1},
          {
            'b': [1, 2]
          }
        ],
      );
    });

    test('returns an empty list when there is no JSON', () {
      expect(parseJsonStream(''), isEmpty);
    });

    test('raises KclError on malformed JSON', () {
      expect(() => parseJsonStream('{not json}'), throwsA(isA<KclError>()));
    });
  });

  group('KclResult', () {
    final doc = KclResult(
      {
        'alice': {
          'age': 18,
          'tags': ['a', 'b'],
        },
        'n': 3,
      },
      'alice:\n  age: 18',
      '{"alice":{"age":18,"tags":["a","b"]},"n":3}',
    );

    test('exposes the yaml and json renderings', () {
      expect(doc.yamlString, 'alice:\n  age: 18');
      expect(doc.jsonString, '{"alice":{"age":18,"tags":["a","b"]},"n":3}');
    });

    test('navigates nested maps with a dotted path', () {
      expect(doc.get('n'), 3);
      expect(doc.get('alice.age'), 18);
    });

    test('indexes into lists with integer segments', () {
      expect(doc.get('alice.tags.0'), 'a');
      expect(doc.get('alice.tags.1'), 'b');
    });

    test('returns null for a null or unknown path', () {
      expect(doc.get(null), isNotNull, reason: 'null path yields the document');
      expect(doc.get('missing'), isNull);
      expect(doc.get('alice.missing.deeper'), isNull);
      expect(doc.get('alice.tags.9'), isNull);
      expect(doc.get('alice.tags.notAnIndex'), isNull);
      expect(doc.get('n.deeper'), isNull, reason: 'cannot descend into a scalar');
    });

    test('toMap returns the document', () {
      expect(doc.toMap(), {
        'alice': {
          'age': 18,
          'tags': ['a', 'b'],
        },
        'n': 3,
      });
    });

    test('toMap rejects a non-map document', () {
      expect(() => KclResult([1], '', null).toMap(),
          throwsA(isA<KclError>()));
      // A YAML-only run has no decoded value at all.
      expect(
        () => const KclResult(null, 'a: 1', null).toMap(),
        throwsA(isA<KclError>()),
      );
    });

    test('toList returns a list document', () {
      expect(KclResult([1, 2], '', null).toList(), [1, 2]);
      expect(
        () => KclResult({'a': 1}, '', null).toList(),
        throwsA(isA<KclError>()),
      );
    });

    test('jsonString re-encodes when the runtime emitted no JSON line', () {
      expect(const KclResult({'a': 1}, 'a: 1', null).jsonString, '{"a":1}');
      expect(const KclResult(null, 'a: 1', null).jsonString, '');
    });
  });

  group('KclResultList', () {
    test('is an unmodifiable list of KclResult', () {
      final list = KclResultList([const KclResult(1, 'a: 1', '1')]);
      expect(list.length, 1);
      expect(list.first.value, 1);
      expect(list[0].yamlString, 'a: 1');
      expect(() => list[0] = const KclResult(2, '', '2'),
          throwsUnsupportedError);
    });

    test('exposes the raw runtime output', () {
      final list = KclResultList(
        [const KclResult(1, 'a: 1', '1')],
        ExecProgramResult(
            yamlResult: 'a: 1',
            jsonResult: '1',
            logMessage: 'hi',
            sourcemap: '{"version":3}'),
      );
      expect(list.rawYamlResult, 'a: 1');
      expect(list.rawJsonResult, '1');
      expect(list.logMessage, 'hi');
      expect(list.sourcemap, '{"version":3}');
    });

    test('raw output defaults to empty without a source result', () {
      final list = KclResultList([const KclResult(1, 'a: 1', '1')]);
      expect(list.rawYamlResult, '');
      expect(list.rawJsonResult, '');
      expect(list.logMessage, '');
      expect(list.sourcemap, '');
    });

    test('first and last throw StateError when empty', () {
      final list = KclResultList(const []);
      expect(list, isEmpty);
      expect(() => list.first, throwsStateError);
    });
  });

  group('run', () {
    test('evaluates inline code into one document', () {
      final results = run('alice = {age = 18}');
      expect(results.length, 1);
      expect(results.first.yamlString, 'alice:\n  age: 18');
      expect(results.first.get('alice.age'), 18);
      expect(results.first.toMap(), {
        'alice': {'age': 18}
      });
    });

    test('throws KclError on a failing program', () {
      expect(() => run('a = '), throwsA(isA<KclError>()));
    });

    test('throws KclError when there is nothing to run', () {
      // `run('')` still has one (empty) source, so it evaluates; the guard is
      // reached through runFiles with an empty path list.
      expect(() => runFiles(const []), throwsA(isA<KclError>()));
    });

    test('applies overrides', () {
      final results = run('alice = {age = 1}',
          options: const KclOptions(overrides: ['alice.age=18']));
      expect(results.first.get('alice.age'), 18);
    });

    test('applies sortKeys', () {
      final sorted =
          run('b = 1\na = 2', options: const KclOptions(sortKeys: true));
      expect(sorted.first.yamlString, 'a: 2\nb: 1');
    });

    test('format "json" yields the json rendering only', () {
      final results =
          run('alice = {age = 18}', options: const KclOptions(format: 'json'));
      expect(results.first.jsonString, '{"alice": {"age": 18}}');
      expect(results.first.yamlString, isEmpty);
      expect(results.first.get('alice.age'), 18);
    });

    test('format "yaml" makes the value unavailable but keeps yamlString', () {
      final results =
          run('alice = {age = 18}', options: const KclOptions(format: 'yaml'));
      expect(results.first.yamlString, 'alice:\n  age: 18');
      expect(results.first.value, isNull);
      expect(
        () => results.first.toMap(),
        throwsA(isA<KclError>()),
        reason: 'value access needs the JSON result',
      );
    });

    test('splits a stream into documents that each carry their value', () {
      final results =
          run('import manifests\nmanifests.yaml_stream([{a = 1}, {b = 2}])');
      expect(results.map((r) => r.yamlString), ['a: 1', 'b: 2']);
      expect(results.map((r) => r.value), [
        {'a': 1},
        {'b': 2}
      ]);
      expect(results.map((r) => r.jsonString), ['{"a": 1}', '{"b": 2}']);
    });

    test("gives stream documents left out of the JSON no value, not another's",
        () {
      // The runtime's JSON stream only carries the mapping documents of a
      // multi-document stream, so pairing by position moved every value after
      // the first None, list or scalar onto the wrong document.
      final results = run([
        'import manifests',
        'deployment = {kind = "Deployment"}',
        'service = {kind = "Service"}',
        'manifests.yaml_stream([deployment, None, [1, 2], "text", service, {}])',
      ].join('\n'));
      expect(results.map((r) => r.yamlString), [
        'kind: Deployment',
        'null',
        '- 1\n- 2',
        'text',
        'kind: Service',
        '{}',
      ]);
      expect(results.map((r) => r.value), [
        {'kind': 'Deployment'},
        null,
        null,
        null,
        {'kind': 'Service'},
        <String, Object?>{},
      ]);
      expect(results.map((r) => r.jsonString), [
        '{"kind": "Deployment"}',
        '',
        '',
        '',
        '{"kind": "Service"}',
        '{}',
      ]);
      expect(results[4].get('kind'), 'Service');
      expect(results[1].get('kind'), isNull);
      expect(
        () => results[2].toList(),
        throwsA(isA<KclError>().having(
            (e) => e.message, 'message', contains('yaml_stream'))),
      );
    });

    test('keeps the values of mappings with quoted or tricky keys in a stream',
        () {
      final results = run('import manifests\n'
          'manifests.yaml_stream(["a: b", {"a: b" = 1}, "it\'s", '
          '{"it\'s" = 2}, {"null" = 3}, "http://x", {"-x" = 4}])');
      expect(results.map((r) => r.yamlString), [
        "'a: b'",
        "'a: b': 1",
        "it's",
        "it's: 2",
        "'null': 3",
        'http://x',
        "'-x': 4",
      ]);
      expect(results.map((r) => r.value), [
        null,
        {'a: b': 1},
        null,
        {"it's": 2},
        {'null': 3},
        null,
        {'-x': 4},
      ]);
    });

    test('skips the JSON values of the mappings inside list documents', () {
      // The runtime also puts every mapping it finds in a list document,
      // through nested lists, in the JSON stream, but not the list itself.
      final results = run([
        'import manifests',
        'manifests.yaml_stream([',
        '    [{a = 1}], {b = 2}, [1, [{c = 3}, 4], {d = [{e = 5}]}],',
        '    {f = [{g = 6}]}, [], {h = 7},',
        '])',
      ].join('\n'));
      expect(results.map((r) => r.yamlString), [
        '- a: 1',
        'b: 2',
        '- 1\n- - c: 3\n  - 4\n- d:\n  - e: 5',
        'f:\n- g: 6',
        '[]',
        'h: 7',
      ]);
      expect(results.map((r) => r.value), [
        null,
        {'b': 2},
        null,
        {
          'f': [
            {'g': 6}
          ]
        },
        null,
        {'h': 7},
      ]);
    });

    test('returns one result per document when the JSON stream is longer', () {
      final results = run('import manifests\n'
          'manifests.yaml_stream([[{a = 1}, {b = 2}], {c = 3}])');
      expect(results.map((r) => r.yamlString), ['- a: 1\n- b: 2', 'c: 3']);
      expect(results.map((r) => r.value), [
        null,
        {'c': 3}
      ]);
    });

    test('gives a single list document of a stream no mapping as its value',
        () {
      final results =
          run('import manifests\nmanifests.yaml_stream([[1, {a = 1}]])');
      expect(results.length, 1);
      expect(results.first.yamlString, '- 1\n- a: 1');
      expect(results.first.value, isNull);
    });

    test('keeps a list value selected from a plain result', () {
      final results = run('a = [1, {b = 2}]',
          options: const KclOptions(selectors: ['a']));
      expect(results.length, 1);
      expect(results.first.value, [
        1,
        {'b': 2}
      ]);
    });

    test('keeps the scalar value of a single-document stream', () {
      // A lone scalar, None or mapping document is the JSON result itself.
      final results = run('import manifests\nmanifests.yaml_stream(["only"])');
      expect(results.length, 1);
      expect(results.first.value, 'only');
      expect(results.first.yamlString, 'only');
    });

    test('format "json" yields one result per JSON stream value', () {
      final results = run(
        'import manifests\nmanifests.yaml_stream([{a = 1}, None, {b = 2}])',
        options: const KclOptions(format: 'json'),
      );
      expect(results.map((r) => r.value), [
        {'a': 1},
        {'b': 2}
      ]);
      expect(results.map((r) => r.yamlString), ['', '']);
    });
  });

  group('runFiles', () {
    test('evaluates a file from disk', () {
      final results = runFiles(['$_testData/schema.k']);
      expect(results.length, 1);
      expect(results.first.get('app.replicas'), 2);
    });

    test('rejects an empty path list', () {
      expect(() => runFiles(const []), throwsA(isA<KclError>()));
      expect(() => runFiles(['']), throwsA(isA<KclError>()));
    });
  });

  group('KclOptions', () {
    test('exposes the -E settings map form', () {
      const opts = KclOptions(settings: {'helloworld': '/tmp/hello'});
      expect(opts.settingsPackageMap, {'helloworld': '/tmp/hello'});
      expect(opts.settingsFiles, isEmpty);
    });

    test('normalizes settings files', () {
      expect(const KclOptions(settings: 'kcl.yaml').settingsFiles, ['kcl.yaml']);
      expect(
        const KclOptions(settings: ['a.yaml', 'b.yaml']).settingsFiles,
        ['a.yaml', 'b.yaml'],
      );
      expect(const KclOptions().settingsFiles, isEmpty);
    });

    test('rejects malformed settings', () {
      expect(() => const KclOptions(settings: '').settingsFiles,
          throwsA(isA<KclError>()));
      expect(() => const KclOptions(settings: <String>[]).settingsFiles,
          throwsA(isA<KclError>()));
    });
  });

  group('settings files', () {
    test('run() loads options from a kcl.yaml settings file', () {
      // test_data/settings/kcl.yaml sets strict_range_check: true and one
      // --option (`key` = `value`), so the option must reach the run.
      final results = run(
        'result = option("key")',
        options: KclOptions(settings: '$_testData/settings/kcl.yaml'),
      );
      expect(results.first.get('result'), 'value');
    });

    test('explicit options win over the settings file', () {
      final results = run(
        'alice = {age = 18}',
        options: KclOptions(
          settings: '$_testData/settings/kcl.yaml',
          // strictRangeCheck is true in the file; leaving it out here must not
          // break the run, and overriding a scalar must still win.
          sortKeys: false,
        ),
      );
      expect(results.first.get('alice.age'), 18);
    });
  });

  group('args', () {
    test('feed option() values, JSON-encoding the non-strings', () {
      final results = run(
        'env = option("env")\nreplicas = option("replicas")\n'
        'ratio = option("ratio")\nenabled = option("enabled")\n'
        'tags = option("tags")\nlabels = option("labels")\n'
        'nothing = option("nothing")',
        options: const KclOptions(args: {
          'env': 'prod',
          'replicas': 3,
          'ratio': 0.5,
          'enabled': true,
          'tags': ['a', 'b'],
          'labels': {'app': 'web'},
          'nothing': null,
        }),
      );
      expect(results.first.toMap(), {
        'env': 'prod',
        'replicas': 3,
        'ratio': 0.5,
        'enabled': true,
        'tags': ['a', 'b'],
        'labels': {'app': 'web'},
        'nothing': null,
      });
    });

    test('pass a string through for the runtime to decode, like -D', () {
      final results = run(
        'replicas = option("replicas")\nspec = option("spec")',
        options: const KclOptions(args: {'replicas': '3', 'spec': 'a=b'}),
      );
      expect(results.first.get('replicas'), 3);
      expect(results.first.get('spec'), 'a=b');
    });

    test('leave the default of an option they do not name', () {
      final results = run(
        'env = option("env", default="dev")',
        options: const KclOptions(args: {'other': 1}),
      );
      expect(results.first.get('env'), 'dev');
    });

    test('win over the settings file kcl_options for the same name only', () {
      // test_data/settings/kcl.yaml sets the option `key` to `value`.
      final results = run(
        'result = option("key")\nother = option("other")',
        options: KclOptions(
          settings: '$_testData/settings/kcl.yaml',
          args: const {'other': 1},
        ),
      );
      expect(results.first.get('result'), 'value');
      expect(results.first.get('other'), 1);

      final overridden = run(
        'result = option("key")',
        options: KclOptions(
          settings: '$_testData/settings/kcl.yaml',
          args: const {'key': 'explicit'},
        ),
      );
      expect(overridden.first.get('result'), 'explicit');
    });

    test('reject an empty name or a value JSON cannot encode', () {
      expect(() => run('a = 1', options: const KclOptions(args: {'': 1})),
          throwsA(isA<KclError>()));
      expect(
          () => run('a = 1', options: KclOptions(args: {'x': Object()})),
          throwsA(isA<KclError>()));
      expect(
          () => run('a = 1',
              options: const KclOptions(args: {'x': double.nan})),
          throwsA(isA<KclError>()));
    });
  });

  group('logger', () {
    test('receives the print() output', () {
      final log = StringBuffer();
      final results =
          run('print("hello")\na = 1', options: KclOptions(logger: log));
      expect(log.toString(), 'hello\n');
      expect(results.first.get('a'), 1);
    });

    test('receives the output printed before a failure', () {
      final log = StringBuffer();
      expect(
        () => run('print("replicas: 3")\nreplicas = 3\nassert replicas < 2',
            options: KclOptions(logger: log)),
        throwsA(isA<KclError>()),
      );
      expect(log.toString(), 'replicas: 3\n');
    });

    test('is not called when the run prints nothing', () {
      final sink = _RecordingSink();
      run('a = 1', options: KclOptions(logger: sink));
      expect(sink.calls, isEmpty);
    });
  });

  group('printOverrideAst', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('kcl_facade_'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('writes the overrides back into the source file only when set', () {
      final main = File('${tmp.path}/main.k')..writeAsStringSync('a = 1\n');

      final results = runFiles([main.path],
          options: const KclOptions(overrides: ['a=2']));
      expect(results.first.get('a'), 2);
      expect(main.readAsStringSync(), 'a = 1\n');

      runFiles([main.path],
          options:
              const KclOptions(overrides: ['a=2'], printOverrideAst: true));
      expect(main.readAsStringSync(), 'a = 2\n');
    });
  });

  group('sourcemapOutput', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('kcl_facade_'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('returns a source map of the generated YAML', () {
      final path = '${tmp.path}/schema.k.map';
      final results = runFiles(['$_testData/schema.k'],
          options: KclOptions(sourcemapOutput: path));
      final map = jsonDecode(results.sourcemap) as Map<String, Object?>;
      expect(map['version'], 3);
      expect(map['file'], path);
      expect(map['sources'], [endsWith('schema.k')]);
      expect(File(path).existsSync(), isFalse,
          reason: 'the runtime only returns the map');
    });

    test('is empty when not requested', () {
      expect(runFiles(['$_testData/schema.k']).sourcemap, isEmpty);
    });
  });

  group('Kcl', () {
    test('exposes the same entry points as the top-level functions', () {
      expect(Kcl.run('a = 1').first.get('a'), 1);
      expect(Kcl.runFiles(['$_testData/schema.k']).first.get('app.replicas'), 2);
    });
  });
}

/// A [StringSink] that records every call it receives.
class _RecordingSink implements StringSink {
  final List<Object?> calls = [];

  @override
  void write(Object? object) => calls.add(object);

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      calls.add(objects);

  @override
  void writeCharCode(int charCode) => calls.add(charCode);

  @override
  void writeln([Object? object = '']) => calls.add(object);
}
