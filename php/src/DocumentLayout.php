<?php

declare(strict_types=1);

namespace KclLib;

/**
 * Works out which line of the runtime's JSON output belongs to which YAML
 * document of a run.
 *
 * They line up one to one for a plain run, a value picked with a path selector
 * and a stream of mappings. The JSON of a `manifests.yaml_stream`, though,
 * holds one line for each mapping document and one for each mapping inside a
 * list document (nested lists are flattened), but none for the list itself, and
 * none for a scalar or `None` unless it is the only document.
 *
 * PHP bundles no YAML parser, so a document's shape is read from its first
 * line. That is enough for the YAML the runtime emits.
 *
 * @internal
 */
final class DocumentLayout
{
    private const MAPPING = 'mapping';
    private const SEQUENCE = 'sequence';
    private const SCALAR = 'scalar';

    /** A quoted key at the start of a line, e.g. `'a: b': 1`. */
    private const QUOTED_KEY = <<<'REGEX'
        /^(?:'(?:[^']++|'')*+'|"(?:[^"\\]++|\\.)*+")[ \t]*:(?:[ \t]|$)/
        REGEX;

    /**
     * The index of each document's line in `$jsonDocuments`, or null when it
     * has none. They are paired by position when the counts agree and every
     * line has its document's shape. Otherwise each mapping takes its own line,
     * and lists and scalars get none. If that does not add up either, no
     * document gets a line: a missing value is better than another document's.
     *
     * @param list<string> $yamlDocuments
     * @param list<string> $jsonDocuments
     * @return list<?int>
     */
    public static function jsonIndexes(array $yamlDocuments, array $jsonDocuments): array
    {
        $shapes = array_map(self::documentShape(...), $yamlDocuments);
        $jsonShapes = array_map(self::jsonShape(...), $jsonDocuments);
        if ($shapes === $jsonShapes) {
            return array_keys($yamlDocuments);
        }

        $indexes = [];
        $next = 0;
        foreach ($shapes as $i => $shape) {
            $indexes[] = $shape === self::MAPPING ? $next : null;
            $next += match ($shape) {
                self::MAPPING => 1,
                self::SEQUENCE => self::mappingsInSequence($yamlDocuments[$i]),
                self::SCALAR => 0,
            };
        }

        $addsUp = $next === count($jsonDocuments);
        foreach ($indexes as $index) {
            $addsUp = $addsUp && ($index === null || $jsonShapes[$index] === self::MAPPING);
        }

        return $addsUp ? $indexes : array_fill(0, count($yamlDocuments), null);
    }

    private static function documentShape(string $document): string
    {
        $document = ltrim($document, "\n");

        return self::shape(substr($document, 0, strcspn($document, "\n")));
    }

    private static function jsonShape(string $document): string
    {
        return match ($document[0]) {
            '{' => self::MAPPING,
            '[' => self::SEQUENCE,
            default => self::SCALAR,
        };
    }

    /**
     * The shape of the YAML node that starts with `$line`. The runtime quotes
     * every string that reads like something else (`'a: b'`, `'- x'`, `'key:'`)
     * and writes a key that holds a line break, or is over 1024 characters
     * long, as a `? ` complex key.
     */
    private static function shape(string $line): string
    {
        if (str_starts_with($line, '{') || str_starts_with($line, '? ')) {
            return self::MAPPING;
        }
        if ($line === '-' || str_starts_with($line, '- ') || str_starts_with($line, '[')) {
            return self::SEQUENCE;
        }
        $isQuoted = str_starts_with($line, "'") || str_starts_with($line, '"');

        return preg_match($isQuoted ? self::QUOTED_KEY : '/:(?:[ \t]|$)/', $line) === 1
            ? self::MAPPING
            : self::SCALAR;
    }

    /**
     * How many lines the runtime's JSON holds for a list document: one for
     * every item that is a mapping, looking into nested lists but not into the
     * mappings.
     */
    private static function mappingsInSequence(string $document): int
    {
        $isNotBlank = static fn (string $line): bool => trim($line) !== '';
        $lines = array_values(array_filter(explode("\n", $document), $isNotBlank));
        $count = 0;
        if (self::isItemAt($lines[0], 0)) {
            self::walkSequence($lines, 0, 0, $count);
        }

        return $count;
    }

    /**
     * Count the mappings of the block sequence whose first item is at column
     * `$indent` of `$lines[$i]`.
     *
     * @param list<string> $lines
     * @return int the index of the first line after the sequence
     */
    private static function walkSequence(array $lines, int $i, int $indent, int &$count): int
    {
        do {
            $content = ltrim(substr($lines[$i], $indent + 1), ' ');
            if ($content === '') {
                // A bare `-`: the item starts on the next line, deeper.
                $i++;
                $content = isset($lines[$i]) && self::indentOf($lines[$i]) > $indent ? ltrim($lines[$i], ' ') : '';
            }
            if ($content === '-' || str_starts_with($content, '- ')) {
                // A nested sequence, whose first item is on this line.
                $i = self::walkSequence($lines, $i, strlen($lines[$i]) - strlen($content), $count);
            } elseif ($content !== '') {
                $count += self::shape($content) === self::MAPPING ? 1 : 0;
                $i++;
            }
            // The rest of the item is indented deeper than its `-`.
            while (isset($lines[$i]) && self::indentOf($lines[$i]) > $indent) {
                $i++;
            }
        } while (isset($lines[$i]) && self::isItemAt($lines[$i], $indent));

        return $i;
    }

    private static function indentOf(string $line): int
    {
        return strspn($line, ' ');
    }

    private static function isItemAt(string $line, int $indent): bool
    {
        return self::indentOf($line) === $indent && preg_match('/^-(?: |$)/', substr($line, $indent)) === 1;
    }
}
