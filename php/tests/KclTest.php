<?php

declare(strict_types=1);

namespace KclLib\Tests;

use Com\Kcl\Api\ExecProgramResult;
use KclLib\DocumentLayout;
use KclLib\Kcl;
use KclLib\KclException;
use KclLib\KclLib;
use KclLib\KclOptions;
use KclLib\KclResult;
use KclLib\KclResultList;
use KclLib\ServiceClient;
use KclLib\ValidateOptions;
use LogicException;
use OutOfBoundsException;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

/**
 * The high-level API against the vendored prebuilt libkcl, plus the pairing of
 * YAML documents and JSON lines on its own.
 */
final class KclTest extends TestCase
{
    private const PERSON_AND_PET = <<<'KCL'
        schema Person:
            name: str

        schema Pet:
            kind: str
        KCL;

    // ------------------------------------------------------------------
    // run, runFiles
    // ------------------------------------------------------------------

    public function testRunEvaluatesInMemoryCode(): void
    {
        $results = Kcl::run('app = {replicas = 2}');

        $this->assertCount(1, $results);
        $this->assertSame(['app' => ['replicas' => 2]], $results->first()->value);
        $this->assertSame("app:\n  replicas: 2", $results->first()->yamlDocument);
        $this->assertSame('{"app": {"replicas": 2}}', $results->first()->jsonDocument);
    }

    public function testRunEvaluatesSeveralSourcesAsOneProgram(): void
    {
        $this->assertSame(['a' => 1, 'b' => 2], Kcl::run(['a = 1', 'b = a + 1'])->first()->value);
    }

    public function testRunEvaluatesCodeInPlaceOfAFilesContent(): void
    {
        $options = new KclOptions(files: self::data('validate/app.k'));

        $this->assertSame(
            ['limit' => 5],
            Kcl::run("import .helper\nlimit = helper.max_replicas", $options)->first()->value,
        );
        $this->assertFailsWith('app.k:1:5', static fn () => Kcl::run('a = missing', $options));
    }

    public function testRunFilesEvaluatesFiles(): void
    {
        $file = self::data('settings/main.k');

        $this->assertSame(1, Kcl::runFiles($file)->first()->getInt('app.replicas'));
        $this->assertSame(1, Kcl::runFiles([$file])->first()->getInt('app.replicas'));
        $this->assertSame(1, Kcl::runFiles([], new KclOptions(files: $file))->first()->getInt('app.replicas'));
    }

    public function testCompileErrorsRaise(): void
    {
        $this->expectException(KclException::class);
        $this->expectExceptionMessage("name 'missing' is not defined");
        Kcl::run('a = missing');
    }

    public function testEvaluationErrorsRaise(): void
    {
        // Reported in `err_message`, not with the "ERROR:" prefix.
        $this->expectException(KclException::class);
        $this->expectExceptionMessage('boom');
        Kcl::run('assert False, "boom"');
    }

    public function testRunWithoutInputRaises(): void
    {
        $this->expectException(KclException::class);
        $this->expectExceptionMessage('No input KCL files');
        Kcl::runFiles([]);
    }

    // ------------------------------------------------------------------
    // KclOptions
    // ------------------------------------------------------------------

    public function testOptionsReachTheRun(): void
    {
        $results = Kcl::run(
            "b = {x = 1, y = None}\na = option(\"env\")\n_c = 3",
            new KclOptions(
                args: ['env' => 'prod'],
                overrides: ['b.x=2'],
                disableNone: true,
                sortKeys: true,
                showHidden: true,
            ),
        );

        $this->assertSame('{"_c": 3, "a": "prod", "b": {"x": 2}}', $results->rawJsonResult);
    }

    public function testSelectorsPickAValue(): void
    {
        $results = Kcl::run('a = {b = [1, 2]}', new KclOptions(selectors: ['a.b']));

        $this->assertSame([1, 2], $results->first()->toList());
    }

    /** @return iterable<string, array{array<int|string, mixed>, mixed}> */
    public static function argProvider(): iterable
    {
        yield 'string' => [['v' => 'prod'], 'prod'];
        yield 'string decoded like on the command line' => [['v' => '3'], 3];
        yield 'quoted string' => [['v' => '"3"'], '3'];
        yield 'int' => [['v' => 3], 3];
        yield 'float' => [['v' => 2.0], 2.0];
        yield 'bool' => [['v' => false], false];
        yield 'null' => [['v' => null], null];
        yield 'list' => [['v' => ['a', 'é/b']], ['a', 'é/b']];
        yield 'map' => [['v' => ['k' => 1]], ['k' => 1]];
        yield 'spec' => [['v=prod'], 'prod'];
        yield 'spec with a = in the value' => [['v=a=b'], 'a=b'];
        yield 'specs without a name or a = are skipped' => [['=x', 'v', 'v=1'], 1];
        yield 'the last one wins' => [['v=1', 'v' => 2], 2];
    }

    /** @param array<int|string, mixed> $args */
    #[DataProvider('argProvider')]
    public function testArgs(array $args, mixed $expected): void
    {
        $this->assertSame($expected, Kcl::run('v = option("v")', new KclOptions(args: $args))->first()->get('v'));
    }

    public function testArgsThatCannotBePassedRaise(): void
    {
        $this->assertFailsWith(
            "expected a 'name=value' string or a 'name' => value entry, got array",
            static fn () => Kcl::run('a = 1', new KclOptions(args: [['name' => 'env', 'value' => 'prod']])),
        );
        $this->assertFailsWith(
            'failed to encode the value of "v"',
            static fn () => Kcl::run('a = 1', new KclOptions(args: ['v' => NAN])),
        );
    }

    public function testExternalPkgs(): void
    {
        $code = "import schemas\na = schemas.max_replicas";
        $path = self::data('validate');

        foreach ([['schemas' => $path], ["schemas={$path}"]] as $packages) {
            $this->assertSame(5, Kcl::run($code, new KclOptions(externalPkgs: $packages))->first()->get('a'));
        }
    }

    public function testEveryOptionIsMappedOntoTheRequest(): void
    {
        $args = (new KclOptions(
            workDir: 'dir',
            files: 'a.k',
            args: ['x' => 1, '=no name', 'no value'],
            overrides: ['a=1'],
            selectors: ['a'],
            externalPkgs: ['pkg' => 'path'],
            disableNone: true,
            sortKeys: true,
            showHidden: true,
            includeSchemaTypePath: true,
            strictRangeCheck: true,
            compileOnly: true,
            fastEval: true,
            printOverrideAst: true,
            verbose: 2,
            debug: true,
            errorFormat: 'short',
            format: 'yaml',
            sourcemapOutput: 'a.map',
        ))->toExecProgramArgs(new ServiceClient(), ['a = 1'], ['b.k']);

        $this->assertEquals([
            'workDir' => 'dir',
            'kFilenameList' => ['a.k', 'b.k'],
            'kCodeList' => ['a = 1'],
            'args' => [['name' => 'x', 'value' => '1']],
            'overrides' => ['a=1'],
            'printOverrideAst' => true,
            'strictRangeCheck' => true,
            'disableNone' => true,
            'verbose' => 2,
            'debug' => 1,
            'sortKeys' => true,
            'externalPkgs' => [['pkgName' => 'pkg', 'pkgPath' => 'path']],
            'includeSchemaTypePath' => true,
            'compileOnly' => true,
            'showHidden' => true,
            'pathSelector' => ['a'],
            'fastEval' => true,
            'errorFormat' => 'short',
            'format' => 'yaml',
            'sourcemapOutput' => 'a.map',
        ], json_decode($args->serializeToJsonString(), true));
    }

    public function testCompileOnlyReturnsNoDocuments(): void
    {
        $results = Kcl::run('a = 1', new KclOptions(compileOnly: true));

        $this->assertCount(0, $results);
        $this->assertNull($results->first());
        $this->assertNull($results->last());
    }

    public function testClientWithAPluginAgent(): void
    {
        // Its own library instance: an instance keeps one agent, and
        // ServiceClientTest binds one to the default instance.
        $client = new ServiceClient(
            KclLib::open(getenv('KCL_PHP_LIB') ?: dirname(__DIR__, 2)),
            static fn (string $method): string => (string) json_encode($method),
        );
        $results = Kcl::run("import kcl_plugin.db\nv = db.lookup()", new KclOptions(client: $client));

        $this->assertSame('kcl_plugin.db.lookup', $results->first()->getString('v'));
    }

    // ------------------------------------------------------------------
    // Settings files
    // ------------------------------------------------------------------

    public function testSettingsFileIsTheBaseOfTheRun(): void
    {
        $results = Kcl::runFiles([], self::settings());

        $this->assertSame('{"app": {"env": "prod", "team": "core", "replicas": 3}}', $results->rawJsonResult);
    }

    public function testExplicitOptionsWinOverTheSettingsFile(): void
    {
        $results = Kcl::runFiles([], self::settings(
            args: ['env' => 'staging'],
            overrides: ['app.note="set"'],
            disableNone: false,
        ));
        $this->assertSame(
            ['env' => 'staging', 'team' => 'core', 'replicas' => 3, 'note' => 'set'],
            $results->first()->get('app'),
        );

        $results = Kcl::runFiles([], self::settings(disableNone: false));
        $this->assertTrue($results->first()->has('app.note'));
    }

    public function testEverySettingsFlagIsMappedOntoTheRequest(): void
    {
        $options = new KclOptions(settings: [self::data('settings/flags.yaml')]);
        $args = $options->toExecProgramArgs(new ServiceClient(), [], ['main.k']);

        $this->assertEquals([
            'kFilenameList' => ['main.k'],
            'format' => 'json',
            'pathSelector' => ['app'],
            'strictRangeCheck' => true,
            'disableNone' => true,
            'verbose' => 2,
            'debug' => 1,
            'sortKeys' => true,
            'showHidden' => true,
            'includeSchemaTypePath' => true,
            'fastEval' => true,
        ], json_decode($args->serializeToJsonString(), true));
    }

    public function testMissingSettingsFileRaises(): void
    {
        $this->assertFailsWith(
            "Failed to load 'nope.yaml'",
            static fn () => Kcl::runFiles([], new KclOptions(settings: 'nope.yaml')),
        );
    }

    // ------------------------------------------------------------------
    // Log and source map
    // ------------------------------------------------------------------

    public function testLoggerReceivesThePrintOutput(): void
    {
        $log = [];
        $options = new KclOptions(logger: static function (string $text) use (&$log): void {
            $log[] = $text;
        });

        $this->assertSame("hi\n", Kcl::run('print("hi")', $options)->logMessage);
        $this->assertSame(["hi\n"], $log);

        // A failed run keeps the output written before the failure.
        $this->assertFailsWith('boom', static fn () => Kcl::run("print(\"before\")\nassert False, \"boom\"", $options));
        $this->assertSame(["hi\n", "before\n"], $log);

        Kcl::run('a = 1', $options);
        $this->assertCount(2, $log, 'not called without log output');
    }

    public function testSourcemap(): void
    {
        $file = self::data('settings/main.k');
        $map = json_decode(Kcl::runFiles($file, new KclOptions(sourcemapOutput: 'main.k.map'))->sourcemap, true);

        $this->assertSame(3, $map['version']);
        $this->assertSame('main.k.map', $map['file']);
        $this->assertNotEmpty($map['mappings']);
        $this->assertFileDoesNotExist('main.k.map');

        $this->assertSame('', Kcl::runFiles($file)->sourcemap);
    }

    // ------------------------------------------------------------------
    // Documents
    // ------------------------------------------------------------------

    public function testStreamDocumentsKeepTheirOwnJson(): void
    {
        $results = Kcl::run(<<<'KCL'
            import manifests

            manifests.yaml_stream([
                {kind = "Deployment"}, None, {kind = "ConfigMap"}, [{a = 1}, [{b = 2}]], 'x: y', {}, {'p: q' = 1}
            ])
            KCL);

        $this->assertSame([
            ['kind: Deployment', '{"kind": "Deployment"}'],
            ['null', null],
            ['kind: ConfigMap', '{"kind": "ConfigMap"}'],
            ["- a: 1\n- - b: 2", null],
            ["'x: y'", null],
            ['{}', '{}'],
            ["'p: q': 1", '{"p: q": 1}'],
        ], array_map(
            static fn (KclResult $result): array => [$result->yamlDocument, $result->jsonDocument],
            iterator_to_array($results),
        ));
        $this->assertSame('ConfigMap', $results[2]->getString('kind'));
        $this->assertSame(['p: q' => 1], $results->last()->value);
        $this->assertNull($results[3]->value);
    }

    public function testFormatEmitsOnlyThatFormat(): void
    {
        $stream = "import manifests\nmanifests.yaml_stream([{a = 1}, {b = 2}])";

        $json = Kcl::run($stream, new KclOptions(format: 'json'));
        $this->assertSame([['a' => 1], ['b' => 2]], [$json[0]->value, $json[1]->value]);
        $this->assertSame(['', ''], [$json->rawYamlResult, $json[0]->yamlDocument]);

        $yaml = Kcl::run($stream, new KclOptions(format: 'yaml'));
        $this->assertSame(['a: 1', 'b: 2'], [$yaml[0]->yamlDocument, $yaml[1]->yamlDocument]);
        $this->assertSame(['', null], [$yaml->rawJsonResult, $yaml[0]->jsonDocument]);
        $this->assertFailsWith('emitted no JSON', static fn () => $yaml[0]->toMap());
    }

    /** @return iterable<string, array{list<string>, list<string>, list<?int>}> */
    public static function layoutProvider(): iterable
    {
        yield 'no JSON' => [['a: 1'], [], [null]];
        yield 'mappings' => [['a: 1', 'b: 2'], ['{"a": 1}', '{"b": 2}'], [0, 1]];
        yield 'lone list' => [["- a: 1\n- b: 2"], ['[{"a": 1}, {"b": 2}]'], [0]];
        yield 'lone empty list' => [['[]'], ['[]'], [0]];
        yield 'lone scalar' => [['null'], ['null'], [0]];
        yield 'counts that only happen to agree' => [
            ["- a: 1\n  b: 1", 'c: 3'],
            ['{"a": 1, "b": 1}', '{"c": 3}'],
            [null, 1],
        ];
        yield 'mappings in mappings are not counted' => [
            ["- a:\n  - b: 2\n  - c: 3\n- d: 4", 'null', 'e: 5'],
            ['{"a": [{"b": 2}, {"c": 3}]}', '{"d": 4}', '{"e": 5}'],
            [null, null, 2],
        ];
        yield 'nested lists' => [
            ["- - - a: 1\n    - 2\n  - b: 2\n- c: 3", 'd: 4'],
            ['{"a": 1}', '{"b": 2}', '{"c": 3}', '{"d": 4}'],
            [null, 3],
        ];
        yield 'bare dashes' => [
            ["-\n  a: 1\n-\n  - b: 2\n  -\n    c: 3\n-\n- x", 'd: 4'],
            ['{"a": 1}', '{"b": 2}', '{"c": 3}', '{"d": 4}'],
            [null, 3],
        ];
        yield 'block strings in a list' => [["- |-\n  a: 1\n  - b: 2\n- 'c: d'", 'e: 5'], ['{"e": 5}'], [null, 0]];
        yield 'empty collections' => [['[]', '{}', '- {}'], ['{}', '{}'], [null, 0, null]];
        yield 'quoted and complex keys' => [
            ["'it''s': 1", '"a\\": b": 1', "? |-\n  a\n  b\n: 1", 'null', "'x: y'", '"k\\""'],
            ['{"it\'s": 1}', '{"a\\": b": 1}', '{"a\\nb": 1}'],
            [0, 1, 2, null, null, null],
        ];
        yield 'a count that does not add up' => [['a: 1', 'null'], ['{"a": 1}', '{"b": 2}'], [null, null]];
        yield 'a mapping whose JSON is not one' => [['a: 1', 'null'], ['[1]'], [null, null]];
    }

    /**
     * @param list<string> $yaml
     * @param list<string> $json
     * @param list<?int> $expected
     */
    #[DataProvider('layoutProvider')]
    public function testDocumentLayout(array $yaml, array $json, array $expected): void
    {
        $this->assertSame($expected, DocumentLayout::jsonIndexes($yaml, $json));
    }

    // ------------------------------------------------------------------
    // KclResultList and KclResult
    // ------------------------------------------------------------------

    public function testResultListIsAReadOnlyArray(): void
    {
        $results = Kcl::run("import manifests\nmanifests.yaml_stream([{a = 1}, {a = 2}])");

        $this->assertSame([1, 2], array_map(static fn ($r) => $r->get('a'), iterator_to_array($results)));
        $this->assertSame($results[0], $results->first());
        $this->assertSame($results[1], $results->last());
        $this->assertTrue(isset($results[1]));
        $this->assertNull($results[2] ?? null);

        foreach ([
            [OutOfBoundsException::class, static fn () => $results[2]],
            [LogicException::class, static function () use ($results): void {
                $results[0] = null;
            }],
            [LogicException::class, static function () use ($results): void {
                unset($results[0]);
            }],
        ] as [$exception, $access]) {
            try {
                $access();
                $this->fail("expected {$exception}");
            } catch (LogicException | OutOfBoundsException $e) {
                $this->assertInstanceOf($exception, $e);
            }
        }
    }

    public function testResultListReadsAServiceClientReply(): void
    {
        $results = KclResultList::fromExecProgramResult(
            (new ServiceClient())->execProgram(['k_code_list' => ['a = 1']]),
        );
        $this->assertSame(1, $results->first()->get('a'));

        $invalid = new ExecProgramResult(['json_result' => '{"a": ']);
        $this->assertFailsWith(
            'failed to parse the KCL JSON result',
            static fn () => KclResultList::fromExecProgramResult($invalid),
        );
    }

    public function testLenientLookup(): void
    {
        $result = Kcl::run('a = {b = [{c = 1}], none = None}')->first();

        $this->assertSame(1, $result->get('a.b.0.c'));
        foreach (['x', 'a.x', 'a.b.1', 'a.b.-1', 'a.b.x', 'a.b.0.c.d', ''] as $path) {
            $this->assertNull($result->get($path), $path);
            $this->assertSame('default', $result->get($path, 'default'), $path);
            $this->assertFalse($result->has($path), $path);
        }
        $this->assertTrue($result->has('a.none'));
        $this->assertNull($result->get('a.none', 'default'));
    }

    public function testStrictLookup(): void
    {
        $result = Kcl::run(['i = 1', 'f = 1.5', 's = "x"', 'b = True', 'l = [1]', 'none = None'])->first();

        $this->assertSame(1, $result->getInt('i'));
        $this->assertSame(1.5, $result->getFloat('f'));
        $this->assertSame(1.0, $result->getFloat('i'));
        $this->assertSame('x', $result->getString('s'));
        $this->assertTrue($result->getBool('b'));
        $this->assertSame([1], $result->getArray('l'));

        $this->assertFailsWith('failed to get "x.y": no such path', static fn () => $result->getInt('x.y'));
        $this->assertFailsWith('failed to convert "f" to int: got float', static fn () => $result->getInt('f'));
        $this->assertFailsWith('failed to convert "s" to float: got string', static fn () => $result->getFloat('s'));
        $this->assertFailsWith('failed to convert "i" to string: got int', static fn () => $result->getString('i'));
        $this->assertFailsWith('failed to convert "none" to bool: got null', static fn () => $result->getBool('none'));
        $this->assertFailsWith('failed to convert "b" to array: got bool', static fn () => $result->getArray('b'));
    }

    public function testToMapAndToListTellEmptyCollectionsApart(): void
    {
        // json_decode() gives the same PHP array for both.
        [$map, $list] = [new KclResult('{}', '{}'), new KclResult('[]', '[]')];

        $this->assertSame([], $map->toMap());
        $this->assertSame([], $list->toList());
        $this->assertFailsWith('failed to convert the document to a list: got map', static fn () => $map->toList());
        $this->assertFailsWith('failed to convert the document to a map: got list', static fn () => $list->toMap());
        $this->assertFailsWith('to a map: got null', static fn () => (new KclResult('null', 'null'))->toMap());
    }

    // ------------------------------------------------------------------
    // validate, validateFile
    // ------------------------------------------------------------------

    public function testValidateReadsYamlAndJsonByDefault(): void
    {
        $this->assertTrue(Kcl::validate(self::PERSON_AND_PET, 'name: Alice'));
        $this->assertTrue(Kcl::validate(self::PERSON_AND_PET, '{"name": "Alice"}'));
        $this->assertFailsWith(
            'expected str, got int(1)',
            static fn () => Kcl::validate(self::PERSON_AND_PET, 'name: 1'),
        );
        $this->assertFailsWith('Failed to Load JSON', static fn () => Kcl::validate(
            self::PERSON_AND_PET,
            'name: Alice',
            new ValidateOptions(format: 'json'),
        ));
    }

    public function testValidateOptions(): void
    {
        $this->assertTrue(Kcl::validate(self::PERSON_AND_PET, 'kind: cat', new ValidateOptions(schema: 'Pet')));
        $this->assertFailsWith("name 'Nope' is not defined", static fn () => Kcl::validate(
            self::PERSON_AND_PET,
            'name: Alice',
            new ValidateOptions(schema: 'Nope'),
        ));

        $code = "import schemas\n\nschema App:\n    n: int\n\n    check:\n        n <= schemas.max_replicas";
        $options = new ValidateOptions(externalPkgs: ['schemas' => self::data('validate')]);
        $this->assertTrue(Kcl::validate($code, 'n: 5', $options));
        $this->assertFailsWith('Check failed', static fn () => Kcl::validate($code, 'n: 6', $options));

        $args = (new ValidateOptions(attributeName: 'data'))->toValidateCodeArgs();
        $this->assertSame('data', $args->getAttributeName());
    }

    public function testValidateFile(): void
    {
        $schema = self::data('validate/app.k');

        $this->assertTrue(Kcl::validateFile(self::data('validate/valid.yaml'), $schema));
        $this->assertTrue(Kcl::validateFile(self::data('validate/valid.json'), $schema));
        // Limits is declared in another file of the kcl.mod package.
        $this->assertTrue(Kcl::validateFile(self::data('validate/pkg/app.yaml'), self::data('validate/pkg/app.k')));
        foreach ([
            ['Check failed', 'invalid.yaml', 'app.k'],
            ['missing.yaml', 'missing.yaml', 'app.k'],
            ['missing.k', 'valid.yaml', 'missing.k'],
        ] as [$message, $data, $code]) {
            $this->assertFailsWith($message, static fn () => Kcl::validateFile(
                self::data("validate/{$data}"),
                self::data("validate/{$code}"),
            ));
        }
    }

    // ------------------------------------------------------------------

    private static function data(string $path): string
    {
        return dirname(__DIR__) . '/test_data/' . $path;
    }

    private static function settings(mixed ...$options): KclOptions
    {
        return new KclOptions(
            ...$options,
            workDir: self::data('settings'),
            settings: self::data('settings/kcl.yaml'),
        );
    }

    private function assertFailsWith(string $message, callable $run): void
    {
        try {
            $run();
        } catch (KclException $e) {
            $this->assertStringContainsString($message, $e->getMessage());

            return;
        }
        $this->fail("expected a KclException with '{$message}'");
    }
}
