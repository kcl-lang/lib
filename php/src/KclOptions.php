<?php

declare(strict_types=1);

namespace KclLib;

use Closure;
use Com\Kcl\Api\Argument;
use Com\Kcl\Api\ExecProgramArgs;
use Com\Kcl\Api\ExternalPkg;
use Com\Kcl\Api\LoadSettingsFilesArgs;
use JsonException;

/**
 * Options for {@see Kcl::run()} and {@see Kcl::runFiles()}, the counterpart of
 * kcl-go's `With*` options. Build it with named arguments:
 *
 *     new KclOptions(args: ['env' => 'prod'], sortKeys: true)
 *
 * `null` leaves an option alone, so `disableNone: false` is different from not
 * passing it: it turns the `disable_none: true` of a settings file back off.
 */
final class KclOptions
{
    /** Called with the run's log output, see {@see KclOptions::__construct()}. */
    public readonly ?Closure $logger;

    /**
     * @param ?string $workDir working directory of the run; relative `files`
     *        entries of the settings files resolve against it
     * @param string|list<string> $files KCL files of the run, placed before
     *        those passed to {@see Kcl::runFiles()}. In-memory code replaces
     *        the content of the run's files, in order, so
     *        `Kcl::run($code, new KclOptions(files: 'app/main.k'))` evaluates
     *        `$code` as `app/main.k`: errors name that file and, when it
     *        exists, relative imports resolve from its directory
     * @param string|list<string> $settings `kcl.yaml` settings files (the `-Y`
     *        flag), loaded by the runtime as the base of the run. The other
     *        options add to the files' lists and replace their other values
     * @param array<int|string, mixed> $args values read by `option("name")`
     *        (the `-D` flag), as `['env' => 'prod']` or `['env=prod']`. A
     *        string is decoded like on the command line, so `'3'` arrives as
     *        an int and `'"3"'` as a string; other values are JSON-encoded
     * @param list<string> $overrides override specs (the `-O` flag)
     * @param list<string> $selectors path selectors (the `-S` flag)
     * @param array<int|string, string> $externalPkgs external packages (the
     *        `-E` flag), as `['k8s' => '/path/to/k8s']` or
     *        `['k8s=/path/to/k8s']`
     * @param ?bool $disableNone drop `None` values from the output
     * @param ?bool $sortKeys sort the keys of the output
     * @param ?bool $showHidden keep hidden (`_`-prefixed) attributes
     * @param ?bool $includeSchemaTypePath add a `_type` attribute naming its
     *        schema to every schema instance
     * @param ?bool $strictRangeCheck fail when the result of a calculation
     *        doesn't fit in 32 bits
     * @param ?bool $compileOnly compile without evaluating: the run returns no
     *        documents
     * @param ?bool $fastEval use the runtime's fast evaluation mode
     * @param ?bool $printOverrideAst also write the overrides back to the KCL
     *        files
     * @param ?int $verbose verbose level
     * @param ?bool $debug debug mode
     * @param ?string $errorFormat diagnostic format: "pretty" (the default),
     *        "short", "arcanist" or "sarif"
     * @param ?string $format "json" or "yaml" to emit only that format; both
     *        by default
     * @param ?string $sourcemapOutput request a Source Map v3 document for the
     *        YAML output, read from {@see KclResultList::$sourcemap}. The
     *        runtime records this path as the map's `file` entry and writes no
     *        file; a run with `format: 'json'` returns no map
     * @param ?callable(string): mixed $logger called with the output of the
     *        run's print() calls, also when the run fails
     * @param ?ServiceClient $client the client to run with: one with a plugin
     *        agent, or over a {@see KclLib} opened from another path
     */
    public function __construct(
        public readonly ?string $workDir = null,
        public readonly string|array $files = [],
        public readonly string|array $settings = [],
        public readonly array $args = [],
        public readonly array $overrides = [],
        public readonly array $selectors = [],
        public readonly array $externalPkgs = [],
        public readonly ?bool $disableNone = null,
        public readonly ?bool $sortKeys = null,
        public readonly ?bool $showHidden = null,
        public readonly ?bool $includeSchemaTypePath = null,
        public readonly ?bool $strictRangeCheck = null,
        public readonly ?bool $compileOnly = null,
        public readonly ?bool $fastEval = null,
        public readonly ?bool $printOverrideAst = null,
        public readonly ?int $verbose = null,
        public readonly ?bool $debug = null,
        public readonly ?string $errorFormat = null,
        public readonly ?string $format = null,
        public readonly ?string $sourcemapOutput = null,
        ?callable $logger = null,
        public readonly ?ServiceClient $client = null,
    ) {
        $this->logger = $logger === null ? null : Closure::fromCallable($logger);
    }

    /**
     * The request for a run of `$code` and `$files` with these options.
     *
     * @internal
     * @param list<string> $code
     * @param list<string> $files
     * @throws KclException when a settings file cannot be loaded
     */
    public function toExecProgramArgs(ServiceClient $client, array $code, array $files): ExecProgramArgs
    {
        $args = new ExecProgramArgs();
        if ($this->settings !== []) {
            self::applySettings($args, $client, (array) $this->settings, $this->workDir ?? '.');
        }

        // Lists add to the entries of the settings files. The runtime keeps the
        // last value of a repeated `option()` name, so an explicit one wins.
        $args->setKFilenameList([...$args->getKFilenameList(), ...(array) $this->files, ...$files]);
        $args->setKCodeList($code);
        $args->setArgs([...$args->getArgs(), ...self::arguments($this->args)]);
        $args->setOverrides([...$args->getOverrides(), ...$this->overrides]);
        $args->setPathSelector([...$args->getPathSelector(), ...$this->selectors]);
        $args->setExternalPkgs(self::externalPkgs($this->externalPkgs));

        $scalars = [
            'setWorkDir' => $this->workDir,
            'setDisableNone' => $this->disableNone,
            'setSortKeys' => $this->sortKeys,
            'setShowHidden' => $this->showHidden,
            'setIncludeSchemaTypePath' => $this->includeSchemaTypePath,
            'setStrictRangeCheck' => $this->strictRangeCheck,
            'setCompileOnly' => $this->compileOnly,
            'setFastEval' => $this->fastEval,
            'setPrintOverrideAst' => $this->printOverrideAst,
            'setVerbose' => $this->verbose,
            'setDebug' => $this->debug === null ? null : (int) $this->debug,
            'setErrorFormat' => $this->errorFormat,
            'setFormat' => $this->format,
            'setSourcemapOutput' => $this->sourcemapOutput,
        ];
        foreach ($scalars as $setter => $value) {
            if ($value !== null) {
                $args->$setter($value);
            }
        }

        return $args;
    }

    /**
     * Turn `['name' => 'path']` entries and `name=path` specs into messages.
     *
     * @internal
     * @param array<int|string, string> $packages
     * @return list<ExternalPkg>
     */
    public static function externalPkgs(array $packages): array
    {
        $messages = [];
        foreach (self::pairs($packages) as [$name, $path]) {
            $messages[] = new ExternalPkg(['pkg_name' => $name, 'pkg_path' => $path]);
        }

        return $messages;
    }

    /**
     * Load `kcl.yaml` files through the LoadSettingsFiles RPC into `$args`,
     * like kcl-go's `WithSettings`. As in kcl-go, a file can only turn a flag
     * on. Its `output` sets the format, as in the other bindings' facades.
     *
     * @param list<string> $settings
     */
    private static function applySettings(
        ExecProgramArgs $args,
        ServiceClient $client,
        array $settings,
        string $workDir,
    ): void {
        $loaded = $client->loadSettingsFiles(
            new LoadSettingsFilesArgs(['work_dir' => $workDir, 'files' => $settings]),
        );

        $config = $loaded->getKclCliConfigs();
        if ($config !== null) {
            $args->setKFilenameList($config->getFiles());
            $args->setFormat($config->getOutput());
            $args->setOverrides($config->getOverrides());
            $args->setPathSelector($config->getPathSelector());
            $args->setStrictRangeCheck($config->getStrictRangeCheck());
            $args->setDisableNone($config->getDisableNone());
            $args->setVerbose($config->getVerbose());
            $args->setDebug((int) $config->getDebug());
            $args->setSortKeys($config->getSortKeys());
            $args->setShowHidden($config->getShowHidden());
            $args->setIncludeSchemaTypePath($config->getIncludeSchemaTypePath());
            $args->setFastEval($config->getFastEval());
        }

        $options = [];
        foreach ($loaded->getKclOptions() as $option) {
            $options[] = new Argument(['name' => $option->getKey(), 'value' => $option->getValue()]);
        }
        $args->setArgs($options);
    }

    /**
     * @param array<int|string, mixed> $args
     * @return list<Argument>
     */
    private static function arguments(array $args): array
    {
        $messages = [];
        foreach (self::pairs($args) as [$name, $value]) {
            if (!is_string($value)) {
                try {
                    $value = json_encode(
                        $value,
                        JSON_THROW_ON_ERROR | JSON_PRESERVE_ZERO_FRACTION
                            | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE,
                    );
                } catch (JsonException $e) {
                    throw new KclException("failed to encode the value of \"{$name}\": {$e->getMessage()}", 0, $e);
                }
            }
            $messages[] = new Argument(['name' => $name, 'value' => $value]);
        }

        return $messages;
    }

    /**
     * Read `['name' => value]` entries and `name=value` specs as pairs. A spec
     * without a name or a `=` is skipped, as in kcl-go.
     *
     * @param array<int|string, mixed> $entries
     * @return list<array{string, mixed}>
     */
    private static function pairs(array $entries): array
    {
        $pairs = [];
        foreach ($entries as $name => $value) {
            if (is_string($name)) {
                $pairs[] = [$name, $value];
                continue;
            }
            if (!is_string($value)) {
                throw new KclException(
                    "expected a 'name=value' string or a 'name' => value entry, got " . get_debug_type($value)
                );
            }
            $spec = explode('=', $value, 2);
            if (count($spec) === 2 && $spec[0] !== '') {
                $pairs[] = $spec;
            }
        }

        return $pairs;
    }
}
