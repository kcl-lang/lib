<?php

declare(strict_types=1);

namespace KclLib;

use JsonException;

/**
 * One document of a {@see KclResultList}.
 */
final class KclResult
{
    /**
     * The document as PHP values, with maps and lists as arrays. Null for a
     * `None` document, and when the runtime emitted no JSON for the document,
     * see {@see KclResult::$jsonDocument}.
     */
    public readonly mixed $value;

    /**
     * @param string $yamlDocument the document's YAML; empty in a run with
     *        `format: 'json'`
     * @param ?string $jsonDocument the document's JSON. Null when the runtime
     *        emitted none: in a run with `format: 'yaml'`, and for a list,
     *        scalar or `None` document of a multi-document
     *        `manifests.yaml_stream`, whose JSON only holds the mappings
     * @throws KclException when `$jsonDocument` is not valid JSON
     */
    public function __construct(
        public readonly string $yamlDocument,
        public readonly ?string $jsonDocument,
    ) {
        try {
            $this->value = $jsonDocument === null
                ? null
                : json_decode($jsonDocument, true, 512, JSON_THROW_ON_ERROR);
        } catch (JsonException $e) {
            throw new KclException("failed to parse the KCL JSON result: {$e->getMessage()}", 0, $e);
        }
    }

    /**
     * Look up a dotted path, e.g. `app.replicas`. Integer segments index into
     * lists: `app.ports.0`.
     *
     * @return mixed `$default` when the path does not exist
     */
    public function get(string $path, mixed $default = null): mixed
    {
        return $this->find($path, $value) ? $value : $default;
    }

    /** Whether the dotted path exists, also when its value is null. */
    public function has(string $path): bool
    {
        return $this->find($path, $value);
    }

    /** @throws KclException when the path does not exist or is not an int */
    public function getInt(string $path): int
    {
        $value = $this->require($path);

        return is_int($value) ? $value : throw self::mismatch($path, 'int', $value);
    }

    /**
     * Ints are widened to float.
     *
     * @throws KclException when the path does not exist or is not a number
     */
    public function getFloat(string $path): float
    {
        $value = $this->require($path);

        return is_int($value) || is_float($value) ? (float) $value : throw self::mismatch($path, 'float', $value);
    }

    /** @throws KclException when the path does not exist or is not a string */
    public function getString(string $path): string
    {
        $value = $this->require($path);

        return is_string($value) ? $value : throw self::mismatch($path, 'string', $value);
    }

    /** @throws KclException when the path does not exist or is not a bool */
    public function getBool(string $path): bool
    {
        $value = $this->require($path);

        return is_bool($value) ? $value : throw self::mismatch($path, 'bool', $value);
    }

    /**
     * @return array<mixed> the map or list at `$path`
     * @throws KclException when the path does not exist or is neither
     */
    public function getArray(string $path): array
    {
        $value = $this->require($path);

        return is_array($value) ? $value : throw self::mismatch($path, 'array', $value);
    }

    /**
     * @return array<mixed> the document, which has to be a map
     * @throws KclException when it is anything else
     */
    public function toMap(): array
    {
        return $this->root('map');
    }

    /**
     * @return list<mixed> the document, which has to be a list
     * @throws KclException when it is anything else
     */
    public function toList(): array
    {
        return $this->root('list');
    }

    /**
     * PHP arrays don't tell `{}` from `[]`, nor `{"0": 1}` from `[1]`, so the
     * document's type is read from its JSON.
     *
     * @return array<mixed>
     */
    private function root(string $type): array
    {
        if ($this->jsonDocument === null) {
            throw new KclException(
                "failed to convert the document to a {$type}: the runtime emitted no JSON for it, because the run " .
                'was YAML only or it is a list, scalar or None document of a manifests.yaml_stream; ' .
                'read yamlDocument instead'
            );
        }
        $actual = match ($this->jsonDocument[0]) {
            '{' => 'map',
            '[' => 'list',
            default => get_debug_type($this->value),
        };
        if ($actual !== $type) {
            throw new KclException("failed to convert the document to a {$type}: got {$actual}");
        }

        return $this->value;
    }

    private function require(string $path): mixed
    {
        return $this->find($path, $value)
            ? $value
            : throw new KclException("failed to get \"{$path}\": no such path in the result");
    }

    /** @param-out mixed $value */
    private function find(string $path, mixed &$value): bool
    {
        $value = $this->value;
        foreach (explode('.', $path) as $segment) {
            if (!is_array($value) || !array_key_exists($segment, $value)) {
                return false;
            }
            $value = $value[$segment];
        }

        return true;
    }

    private static function mismatch(string $path, string $type, mixed $value): KclException
    {
        return new KclException("failed to convert \"{$path}\" to {$type}: got " . get_debug_type($value));
    }
}
