<?php

declare(strict_types=1);

namespace KclLib;

use ArrayAccess;
use ArrayIterator;
use Com\Kcl\Api\ExecProgramResult;
use Countable;
use IteratorAggregate;
use LogicException;
use OutOfBoundsException;

/**
 * The documents of a run, in order, plus the parts of the reply that belong to
 * the whole run. Counts, iterates and indexes like a read-only array.
 *
 * @implements IteratorAggregate<int, KclResult>
 * @implements ArrayAccess<int, KclResult>
 */
final class KclResultList implements ArrayAccess, Countable, IteratorAggregate
{
    /**
     * @param list<KclResult> $results
     * @param string $rawYamlResult the run's whole YAML output (kcl-go
     *        `GetRawYamlResult`)
     * @param string $rawJsonResult the run's whole JSON output, one value per
     *        line (kcl-go `GetRawJsonResult`)
     * @param string $logMessage what the run logged, e.g. print() output
     * @param string $sourcemap the Source Map v3 document requested with
     *        {@see KclOptions::$sourcemapOutput} (kcl-go `GetSourcemap`), or ''
     */
    private function __construct(
        private readonly array $results,
        public readonly string $rawYamlResult,
        public readonly string $rawJsonResult,
        public readonly string $logMessage,
        public readonly string $sourcemap,
    ) {
    }

    /**
     * Split a successful reply of {@see ServiceClient::execProgram()} into its
     * documents, as {@see Kcl::run()} does.
     *
     * @throws KclException when the reply holds invalid JSON
     */
    public static function fromExecProgramResult(ExecProgramResult $result): self
    {
        $yaml = $result->getYamlResult();
        $json = $result->getJsonResult();
        $isNotBlank = static fn (string $text): bool => trim($text) !== '';
        $yamlDocuments = array_values(array_filter(explode("\n---\n", $yaml), $isNotBlank));
        // One compact JSON value per line.
        $jsonDocuments = array_values(array_filter(explode("\n", $json), $isNotBlank));

        $results = [];
        if ($yamlDocuments === []) {
            // A run with `format: 'json'`.
            foreach ($jsonDocuments as $document) {
                $results[] = new KclResult('', $document);
            }
        } else {
            foreach (DocumentLayout::jsonIndexes($yamlDocuments, $jsonDocuments) as $i => $index) {
                $results[] = new KclResult($yamlDocuments[$i], $index === null ? null : $jsonDocuments[$index]);
            }
        }

        return new self($results, $yaml, $json, $result->getLogMessage(), $result->getSourcemap());
    }

    /** The first document, or null when the run returned none. */
    public function first(): ?KclResult
    {
        return $this->results[0] ?? null;
    }

    /** The last document, or null when the run returned none. */
    public function last(): ?KclResult
    {
        return $this->results[count($this->results) - 1] ?? null;
    }

    public function count(): int
    {
        return count($this->results);
    }

    /** @return ArrayIterator<int, KclResult> */
    public function getIterator(): ArrayIterator
    {
        return new ArrayIterator($this->results);
    }

    public function offsetExists(mixed $offset): bool
    {
        return isset($this->results[$offset]);
    }

    /** @throws OutOfBoundsException when there is no document at `$offset` */
    public function offsetGet(mixed $offset): KclResult
    {
        return $this->results[$offset]
            ?? throw new OutOfBoundsException("no document {$offset} in a result of " . count($this->results));
    }

    public function offsetSet(mixed $offset, mixed $value): never
    {
        throw new LogicException('KclResultList is read-only');
    }

    public function offsetUnset(mixed $offset): never
    {
        throw new LogicException('KclResultList is read-only');
    }
}
