<?php

declare(strict_types=1);

namespace KclLib\Tests;

use Com\Kcl\Api\ExecProgramResult;
use KclLib\KclException;
use KclLib\KclLib;
use KclLib\ServiceClient;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;
use RuntimeException;

/**
 * The service client against the vendored prebuilt libkcl: the happy path
 * (Ping, ExecProgram), the in-band error contract (the "ERROR:" prefix
 * becomes a KclException), BuiltinService.ListMethod, and the plugin-agent
 * entry point through a service handle.
 */
final class ServiceClientTest extends TestCase
{
    private static ?ServiceClient $client = null;

    public static function setUpBeforeClass(): void
    {
        self::$client = new ServiceClient();
    }

    private static function client(): ServiceClient
    {
        return self::$client ??= new ServiceClient();
    }

    public function testPingRoundTripsTheValue(): void
    {
        $result = self::client()->ping(['value' => 'hello from php']);
        $this->assertSame('hello from php', $result->getValue());
    }

    public function testPingAcceptsAMessageInstance(): void
    {
        $result = self::client()->ping(new \Com\Kcl\Api\PingArgs(['value' => 'msg']));
        $this->assertSame('msg', $result->getValue());
    }

    public function testExecProgramRunsInMemoryCode(): void
    {
        $result = self::client()->execProgram(['k_code_list' => ['alice = {age = 18}']]);
        $this->assertSame('{"alice": {"age": 18}}', $result->getJsonResult());
        $this->assertSame("alice:\n  age: 18", $result->getYamlResult());
        $this->assertSame('', $result->getErrMessage());
    }

    public function testExecProgramAppliesOverrides(): void
    {
        $result = self::client()->execProgram([
            'k_code_list' => ['alice = {age = 1}'],
            'overrides' => ['alice.age=18'],
        ]);
        $this->assertSame('{"alice": {"age": 18}}', $result->getJsonResult());
    }

    public function testUnknownFileRaisesKclException(): void
    {
        try {
            self::client()->execProgram(['k_filename_list' => ['definitely-not-there.k']]);
            $this->fail('expected KclException');
        } catch (KclException $e) {
            $this->assertStringStartsNotWith('ERROR:', $e->getMessage());
            $this->assertStringContainsStringIgnoringCase('cannot find the kcl file', $e->getMessage());
        }
    }

    public function testListMethodEnumeratesTheDispatcher(): void
    {
        // Cores that predate BuiltinService.ListMethod answer with an empty
        // list or raise; both are a skip, mirroring the Lua and Julia specs.
        try {
            $result = self::client()->listMethod();
        } catch (KclException) {
            $this->markTestSkipped('core does not list methods (old core)');
        }
        $names = iterator_to_array($result->getMethodNameList());
        if ($names === []) {
            $this->markTestSkipped('core lists no methods (old core)');
        }
        $this->assertContains('KclService.Ping', $names);
        $this->assertContains('KclService.ExecProgram', $names);
    }

    public function testPluginAgentReceivesKclPluginCalls(): void
    {
        $calls = [];
        $client = new ServiceClient(null, function (string $method, string $args, string $kwargs) use (&$calls): string {
            $calls[] = ['method' => $method, 'args' => $args, 'kwargs' => $kwargs];
            return '"joined-by-php"';
        });

        $result = $client->execProgram([
            'k_code_list' => ['import kcl_plugin.strings' . "\n" . 'result = strings.join("a", "b")'],
        ]);
        $this->assertSame('{"result": "joined-by-php"}', $result->getJsonResult());

        $this->assertCount(1, $calls);
        $this->assertSame('kcl_plugin.strings.join', $calls[0]['method']);
        $this->assertSame('["a", "b"]', $calls[0]['args']);
    }

    /** @return iterable<string, array{callable, string}> */
    public static function failingPluginAgentProvider(): iterable
    {
        $throw = static fn (string $message) => static fn () => throw new RuntimeException($message);

        yield 'exception' => [$throw('connection "refused"'), 'connection "refused"'];
        yield 'error' => [static fn () => intdiv(1, 0), 'Division by zero'];
        yield 'exception without a message' => [$throw(''), 'RuntimeException'];
        yield 'exception message that is not UTF-8' => [$throw("bad \xff byte"), "bad \u{FFFD} byte"];
        yield 'exception message larger than the reply buffer' => [$throw(str_repeat("\x01", 70000)), "\x01\x01"];
        yield 'result larger than the reply buffer' => [
            static fn () => json_encode(str_repeat('x', 65534)),
            'the plugin result of kcl_plugin.db.lookup exceeds 65535 bytes',
        ];
        yield 'result that is not JSON' => [
            static fn () => 'not json',
            'the plugin result of kcl_plugin.db.lookup is not JSON: Syntax error',
        ];
        yield 'no result' => [static fn () => null, 'is not JSON'];
    }

    #[DataProvider('failingPluginAgentProvider')]
    public function testAFailingPluginAgentFailsTheProgram(callable $agent, string $message): void
    {
        $result = self::lookupThrough(self::openLibrary(), $agent);

        $this->assertStringContainsString('EvaluationError', $result->getErrMessage());
        $this->assertStringContainsString($message, $result->getErrMessage());
        $this->assertSame('', $result->getJsonResult());
    }

    public function testPluginAgentResultsReachTheProgram(): void
    {
        foreach (['"a"', '{"b": [1, null]}', '{"\u0000": 1}', 'null', str_pad('1', 65535)] as $json) {
            $result = self::lookupThrough(self::openLibrary(), static fn () => $json);
            $this->assertSame('{"value": ' . trim($json) . '}', $result->getJsonResult());
        }
    }

    public function testAClientStaysUsableAfterItsPluginAgentFailed(): void
    {
        $fail = true;
        $agent = static function () use (&$fail): string {
            return $fail ? throw new RuntimeException('boom') : '1';
        };
        $lib = self::openLibrary();

        $this->assertStringContainsString('boom', self::lookupThrough($lib, $agent)->getErrMessage());
        $fail = false;
        $this->assertSame('{"value": 1}', self::lookupThrough($lib, $agent)->getJsonResult());
    }

    /** @return iterable<string, array{callable, callable}> */
    public static function pluginAgentPairProvider(): iterable
    {
        $invokable = static fn () => new class () {
            public function __invoke(): string
            {
                return '1';
            }
        };

        yield 'closures' => [static fn () => '1', static fn () => '2'];
        yield 'static methods' => [[self::class, 'one'], [self::class, 'two']];
        yield 'equal objects' => [$invokable(), $invokable()];
    }

    #[DataProvider('pluginAgentPairProvider')]
    public function testASecondPluginAgentIsNotMistakenForTheFirst(callable $first, callable $second): void
    {
        $lib = self::openLibrary();

        $this->assertSame('{"value": 1}', self::lookupThrough($lib, $first)->getJsonResult());
        $this->assertSame('{"value": 1}', self::lookupThrough($lib, $first)->getJsonResult());

        $this->expectException(RuntimeException::class);
        $this->expectExceptionMessage('one plugin agent per instance');
        self::lookupThrough($lib, $second);
    }

    public function testGetVersionReportsTheCore(): void
    {
        $result = self::client()->getVersion();
        $this->assertNotSame('', $result->getVersion());
    }

    public static function one(): string
    {
        return '1';
    }

    public static function two(): string
    {
        return '2';
    }

    /** Its own instance, because an instance keeps one plugin agent. */
    private static function openLibrary(): KclLib
    {
        return KclLib::open(getenv('KCL_PHP_LIB') ?: dirname(__DIR__, 2));
    }

    private static function lookupThrough(KclLib $lib, callable $agent): ExecProgramResult
    {
        return (new ServiceClient($lib, $agent))->execProgram([
            'k_code_list' => ["import kcl_plugin.db\nvalue = db.lookup()"],
        ]);
    }
}
