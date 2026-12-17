# kcl-lib — PHP binding for KCL

A PHP language binding for the [KCL configuration language](https://kcl-lang.io).
Like the other bindings in this repository, it is a thin wrapper around the
universal protobuf dispatcher shipped as a prebuilt `libkcl` shared library —
the PHP runtime never builds any Rust code. Messages are protobuf-encoded
and decoded with the official [`google/protobuf`][protobuf-php] PHP runtime;
the generated message code under `src/Api/` is checked in, following the
repository convention.

[protobuf-php]: https://github.com/protocolbuffers/protobuf/tree/main/php

## Installation

From a PHP project, install directly from this repository (the package lives
under the `php/` subdirectory):

```shell
composer require kcl-lang/kcl-lib-php:@dev
# with a VCS repository entry pointing at this monorepo's php/ directory
```

Requirements:

- **PHP 8.1 or later** with the FFI extension. On the CLI SAPI FFI is always
  enabled; under a web SAPI set `ffi.enable=true` in `php.ini` (the binding
  uses `FFI::cdef` at runtime, so `preload` is not enough there).
- **`libkcl` prebuilt binary for your platform.** Run `hack/download-libs.sh`
  from the repository root first — the development branches do not track it
  (see [docs/lib-vendoring.md](../docs/lib-vendoring.md)). By default the
  binding walks up from `src/KclLib.php` looking for the platform file under
  `go/lib/` in this checkout (`go/lib/darwin-arm64/libkcl.dylib` on Apple
  silicon, `go/lib/linux-amd64/libkcl.so` on Linux, …). Set the
  `KCL_PHP_LIB` environment variable to override it — either the shared
  library file itself or a directory whose layout matches `go/lib/`.

```shell
composer install          # in php/
```

## High-level API

`KclLib\Kcl` is a facade modelled on kcl-go's `pkg/kcl`, like the ones of the
other bindings in this repository. It runs KCL code or files and returns the
documents of the run. Code that fails raises `KclLib\KclException`, also for a
failed `assert` or `check`, and so does data that doesn't match its schema.

```php
<?php
require 'vendor/autoload.php';

use KclLib\{Kcl, KclOptions, ValidateOptions};

$results = Kcl::run('app = {replicas = 2, ports = [80, 443]}');
$results->first()->get('app.ports.1');        // 443
$results->first()->getInt('app.replicas');    // 2

$results = Kcl::runFiles('main.k', new KclOptions(
    args: ['env' => 'prod'],                  // option("env")
    overrides: ['app.replicas=3'],
    logger: function (string $text): void {   // print() output
        echo $text;
    },
));
foreach ($results as $result) {               // one per document
    echo $result->yamlDocument, "\n";
}
```

### Options

Pass options as named arguments of `KclOptions`. An option that isn't passed
keeps the value of the settings file, or the runtime's default.

| Option | Type | Notes |
| --- | --- | --- |
| `workDir` | `string` | working directory of the run |
| `files` | `string\|array` | KCL files. With `Kcl::run()`, the code replaces their content, in order |
| `settings` | `string\|array` | `kcl.yaml` settings files, see [Settings files](#settings-files) |
| `args` | `array` | `option("name")` values, `['env' => 'prod']` or `['env=prod']` |
| `overrides` | `array` | override specs, e.g. `['app.replicas=3']` |
| `selectors` | `array` | path selectors, e.g. `['app']` |
| `externalPkgs` | `array` | external packages, `['k8s' => '/path/to/k8s']` or `['k8s=/path/to/k8s']` |
| `disableNone` | `bool` | drop `None` values from the output |
| `sortKeys` | `bool` | sort the keys of the output |
| `showHidden` | `bool` | keep hidden (`_`-prefixed) attributes |
| `includeSchemaTypePath` | `bool` | add a `_type` attribute to every schema instance |
| `strictRangeCheck` | `bool` | fail when the result of a calculation doesn't fit in 32 bits |
| `compileOnly` | `bool` | compile without evaluating |
| `fastEval` | `bool` | fast evaluation mode |
| `printOverrideAst` | `bool` | also write the overrides back to the KCL files |
| `verbose`, `debug` | `int`, `bool` | verbose level and debug mode |
| `errorFormat` | `string` | `"pretty"`, `"short"`, `"arcanist"` or `"sarif"` |
| `format` | `string` | `"json"` or `"yaml"` to emit only that format |
| `sourcemapOutput` | `string` | request a Source Map v3 document of the YAML output |
| `logger` | `callable` | called with the `print()` output, also when the run fails |
| `client` | `ServiceClient` | the client to run with, e.g. one with a plugin agent |

A string in `args` is decoded like on the command line, so `'3'` arrives as an
int and `'"3"'` as a string. Other values are JSON-encoded:
`['replicas' => 3, 'tags' => ['a', 'b']]`.

`sourcemapOutput` becomes the map's `file` entry. The runtime writes no file:
read the map from `$results->sourcemap`. A run with `format: 'json'` returns
none.

### Settings files

Settings files are the base of a run, like kcl-go's `WithSettings`. The runtime
loads them, so PHP parses no YAML. The other options add to their lists
(`files`, `overrides`, `path_selector`, `kcl_options`) or replace their other
values: `disableNone: false` turns a file's `disable_none: true` back off.

```php
Kcl::runFiles([], new KclOptions(
    workDir: 'deploy',
    settings: 'deploy/kcl.yaml',
    args: ['env' => 'staging'],               // wins over the file's env
));
```

The `files` entries of a settings file resolve against `workDir`. The paths of
the settings files themselves are relative to the current directory. The
runtime doesn't return `package_maps`, so pass those packages as
`externalPkgs`.

### Results

`KclResultList` counts, iterates and indexes like a read-only array of
`KclResult`:

```php
$result = $results->first();                  // null when there are no documents
$result->value;                               // the document as PHP values
$result->yamlDocument;                        // its YAML
$result->jsonDocument;                        // its JSON

$result->get('app.owner', 'nobody');          // a default when the path is missing
$result->has('app.owner');
$result->getString('app.name');               // also getInt, getFloat, getBool, getArray:
                                              // raise for a missing path or another type
$result->toMap();                             // toList() for a list document

$results->rawYamlResult;                      // the output of the whole run
$results->rawJsonResult;
$results->logMessage;                         // print() output
$results->sourcemap;
```

The runtime's JSON for a multi-document `manifests.yaml_stream` only holds the
mappings. So a list, scalar or `None` document of such a stream has its YAML,
but a null `value` and `jsonDocument`.

### Validation

```php
$schema = "schema App:\n    name: str\n    replicas: int\n";

Kcl::validate($schema, '{"name": "web", "replicas": 2}');   // true
Kcl::validate($schema, "name: web\nreplicas: two");         // raises KclException

Kcl::validateFile('app.yaml', 'schemas/app.k', new ValidateOptions(
    schema: 'App',                            // default: the first schema
    externalPkgs: ['k8s' => '/path/to/k8s'],
));
```

The data is read as YAML, which includes JSON, unless `format: 'json'` is set.
`validateFile` hands both files to the runtime by path, so the schema file's
relative imports and the other files of its `kcl.mod` package resolve.

## Service client

`ServiceClient` has one method for every RPC:

```php
<?php
require 'vendor/autoload.php';

use KclLib\ServiceClient;

$client = new ServiceClient();

// Run KCL code from memory
$result = $client->execProgram(['k_code_list' => ['alice = {age = 18}']]);
echo $result->getYamlResult();   // alice:\n  age: 18

// Parse a file and walk the typed AST
$parsed = $client->parseFile(['path' => 'hello.k', 'source' => "a = 1\n"]);
$module = KclLib\Ast\Ast::parseModule($parsed->getAstJson());
foreach ($module->body as $stmt) {
    // each $stmt is a KclLib\Ast\NodeRef; $stmt->node is a typed Stmt
}

// Build AST nodes ergonomically
$one = KclLib\Ast\AstBuild::numberLit(value: KclLib\Ast\AstBuild::numberLitValue('Int', 1));

// Host KCL plugins: a PHP callable receives kcl_plugin.<module>.<method> and
// its JSON arguments, and returns the JSON result (under 64 KiB)
$client = new ServiceClient(null, function (string $method, string $args, string $kwargs): string {
    return '"joined"';
});
$client->execProgram(['k_code_list' => ['import kcl_plugin.strings' . "\n" . 'result = strings.join("a", "b")']]);
```

Every RPC in `spec/spec.proto` has one method on `ServiceClient`, in the
services' declaration order. Arguments accept the generated message classes
or plain arrays (converted through the protobuf-JSON codec). A native-side
failure — an unknown RPC, malformed request, or a KCL error — arrives with
the `ERROR:` prefix and is raised as `KclLib\KclException`.

An exception thrown by a plugin callable fails the KCL program, with the
exception's message in the result's `err_message`. So does a result that isn't
JSON or is too large.

## Layout

- `src/KclLib.php` — the FFI loader: `call_native`, the 4 MiB result buffer,
  library resolution (`KCL_PHP_LIB` or `go/lib/<platform>/`), and the
  plugin-agent entry point through the service-handle API.
- `src/ServiceClient.php` — one method per RPC: serialize, call, decode, raise.
- `src/Kcl.php` — the high-level API, with `KclOptions`, `ValidateOptions`,
  `KclResultList` and `KclResult`. `DocumentLayout` pairs the YAML documents of
  a stream with their JSON.
- `src/Api/` — `protoc --php_out` gencode from `spec/spec.proto` (pinned in
  `../spec/Makefile` and `Makefile` here).
- `src/Ast/` — the typed AST: one generated class per `ast.rs` struct plus
  the `Wire` decoders, `Ast::parseModule/parseProgram` entry points and the
  `AstBuild` constructors. Regenerate with `python3 tools/generate_ast.py`
  from the repository root.
- `ffi/kcl_ffi.h` — the verbatim copy of `c/include/kcl_ffi.h`; the runtime
  cdef in `KclLib` mirrors it (PHP's FFI parser has no C preprocessor).
- `tests/` — phpunit suites: the service client and the high-level API against
  the vendored dylib, the AST contract against the shared golden capture, and
  the cross-language consistency runner over `tests/consistency/cases.json`.

## Development

```shell
make test     # composer install && ./vendor/bin/phpunit
```

The binding is part of the repository's L3 checks: `hack/check_ast_field_types.rb`
and `hack/check_ast_constructors.rb` read the generated decoders and
constructors mechanically, and `hack/ast_diff.rb php` diffs this decoder's
output over the shared AST capture against every other binding.
