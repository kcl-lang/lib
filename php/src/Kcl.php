<?php

declare(strict_types=1);

namespace KclLib;

use Com\Kcl\Api\ValidateCodeArgs;

/**
 * High-level API mirroring kcl-go's `pkg/kcl`, on top of {@see ServiceClient}:
 * it builds the request from a {@see KclOptions}, splits the reply into
 * documents and raises a {@see KclException} when the KCL code fails.
 *
 *     $results = Kcl::run('app = {replicas = 2}');
 *     $results->first()->get('app.replicas'); // 2
 *
 *     Kcl::runFiles('main.k', new KclOptions(overrides: ['app.replicas=3']));
 */
final class Kcl
{
    private function __construct()
    {
    }

    /**
     * Evaluate in-memory KCL code.
     *
     * @param string|list<string> $code one or more sources, evaluated as the
     *        files of one program
     * @throws KclException when the program does not compile or fails
     */
    public static function run(string|array $code, KclOptions $options = new KclOptions()): KclResultList
    {
        return self::exec((array) $code, [], $options);
    }

    /**
     * Evaluate KCL files (kcl-go `RunFiles`).
     *
     * @param string|list<string> $files may be empty when the options or
     *        their settings files name the input files
     * @throws KclException when the program does not compile or fails
     */
    public static function runFiles(string|array $files, KclOptions $options = new KclOptions()): KclResultList
    {
        return self::exec([], (array) $files, $options);
    }

    /**
     * Validate `$data` against the schema in `$code`, both in memory (kcl-go
     * `ValidateCode`).
     *
     * @return bool always true: data that does not match raises
     * @throws KclException with the runtime's explanation when the data does
     *         not match the schema or `$code` does not compile
     */
    public static function validate(
        string $code,
        string $data,
        ValidateOptions $options = new ValidateOptions(),
    ): bool {
        return self::runValidation($options->toValidateCodeArgs()->setCode($code)->setData($data), $options);
    }

    /**
     * Validate a data file against a schema file (kcl-go `Validate`). Both go
     * to the runtime by path, so the schema file's relative imports and the
     * other files of its `kcl.mod` package resolve.
     *
     * @return bool always true: data that does not match raises
     * @throws KclException with the runtime's explanation when the data does
     *         not match the schema, the schema file does not compile, or
     *         either file cannot be read
     */
    public static function validateFile(
        string $dataFile,
        string $schemaFile,
        ValidateOptions $options = new ValidateOptions(),
    ): bool {
        return self::runValidation(
            $options->toValidateCodeArgs()->setDatafile($dataFile)->setFile($schemaFile),
            $options,
        );
    }

    /**
     * @param list<string> $code
     * @param list<string> $files
     */
    private static function exec(array $code, array $files, KclOptions $options): KclResultList
    {
        $client = $options->client ?? new ServiceClient();
        $result = $client->execProgram($options->toExecProgramArgs($client, $code, $files));

        // As in kcl-go, the log goes out before `err_message` is raised, so a
        // failed run keeps the output of its print() calls.
        if ($options->logger !== null && $result->getLogMessage() !== '') {
            ($options->logger)($result->getLogMessage());
        }
        if ($result->getErrMessage() !== '') {
            throw new KclException($result->getErrMessage());
        }

        return KclResultList::fromExecProgramResult($result);
    }

    private static function runValidation(ValidateCodeArgs $args, ValidateOptions $options): bool
    {
        $result = ($options->client ?? new ServiceClient())->validateCode($args);
        if (!$result->getSuccess()) {
            throw new KclException($result->getErrMessage());
        }

        return true;
    }
}
