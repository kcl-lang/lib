<?php

declare(strict_types=1);

namespace KclLib;

use Com\Kcl\Api\ValidateCodeArgs;

/**
 * Options for {@see Kcl::validate()} and {@see Kcl::validateFile()}, mirroring
 * kcl-go's `validate.ValidateOptions`.
 */
final class ValidateOptions
{
    /**
     * @param string $schema the schema to validate against; the first one of
     *        the KCL code when empty
     * @param string $attributeName the name the data is assigned to in the
     *        generated KCL program
     * @param string $format the format of the data, "yaml" or "json". YAML
     *        reads JSON data too
     * @param array<int|string, string> $externalPkgs external packages the KCL
     *        code imports, as in {@see KclOptions::$externalPkgs}
     * @param ?ServiceClient $client the client to validate with, as in
     *        {@see KclOptions::$client}
     */
    public function __construct(
        public readonly string $schema = '',
        public readonly string $attributeName = '',
        public readonly string $format = 'yaml',
        public readonly array $externalPkgs = [],
        public readonly ?ServiceClient $client = null,
    ) {
    }

    /** @internal */
    public function toValidateCodeArgs(): ValidateCodeArgs
    {
        return new ValidateCodeArgs([
            'schema' => $this->schema,
            'attribute_name' => $this->attributeName,
            'format' => $this->format,
            'external_pkgs' => KclOptions::externalPkgs($this->externalPkgs),
        ]);
    }
}
