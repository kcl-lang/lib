# KCL Artifact Lib for Node.js

## Installation

```shell
npm install @kcl-lib/native
```

## Quick Start

```typescript
import { execProgram, ExecProgramArgs } from "@kcl-lib/native";

function main() {
  const result = execProgram(new ExecProgramArgs(["schema.k"]));
  console.log(result.yamlResult);
}

main();
```

## Facade (high-level API)

For the common "run some KCL and read the result" flow, `@kcl-lib/native/facade`
provides an ergonomic wrapper around the raw RPC bindings — the same facade
surface as the Python/Java/Kotlin/.NET bindings of this repo:

```javascript
const { Kcl, KclError } = require("@kcl-lib/native/facade");

// Inline code
const results = Kcl.run("a = {replicas = 2}", { selectors: ["a"] });
console.log(results.first().get("replicas")); // 2

// Files, with kcl.yaml settings as the base and explicit options winning
const fromFiles = Kcl.runFiles(["main.k"], {
  settings: "kcl.yaml",
  overrides: ["replicas = 3"],
});

// option("key") values, the `-D key=value` flag
const configured = Kcl.runFiles("main.k", {
  args: { env: "prod", replicas: 3 },
});
```

`Kcl.run` / `Kcl.runFiles` are synchronous and throw `KclError` on failure
(`error.code` carries the runtime diagnostic code, e.g. `"E1001"`).
`KclResult` supports dotted-path `get()`, `toMap()`, and raw `yamlString` /
`jsonString`; `KclResultList` is array-like with `first()` / `last()`.
Settings files are resolved by the native `loadSettingsFiles` RPC — no YAML
parser is bundled.

`args` takes a name-to-value object or native `{ name, value }` entries. The
runtime decodes each value like the CLI's `-D` flag (`"3"` becomes an int), and
non-string values in the object form are JSON-encoded first, so numbers, booleans
and lists keep their type. Explicit `args` win over the settings file's
`kcl_options` for the same key. `printOverrideAst: true` also writes the
`overrides` back into the source files, and `sourcemapOutput: path` requests a
Source Map v3 document for the generated YAML, read with
`KclResultList.getSourcemap()`. See `facade.d.ts` for every option.

## Developing

- Install `node.js` and `pnpm`
- Install `cargo` (for Rust code)
- Install dependencies

```shell
pnpm install
```

### Building

```shell
pnpm build
```

### Testing

```shell
pnpm test
```

### Format

```shell
pnpm format
```

## API Reference

### execProgram

Execute KCL file with arguments and return the JSON/YAML result.

<details><summary>Example</summary>
<p>

The content of `schema.k` is

```python
schema AppConfig:
    replicas: int

app: AppConfig {
    replicas: 2
}
```

Node.js Code

```ts
import { execProgram, ExecProgramArgs } from "@kcl-lib/native";

const result = execProgram(new ExecProgramArgs(["schema.k"]));
```

</p>
</details>

A case with the file not found error

<details><summary>Example</summary>
<p>

```ts
import { execProgram, ExecProgramArgs } from "@kcl-lib/native";

try {
  const result = execProgram(new ExecProgramArgs(["file_not_found.k"]));
} catch (error) {
  console.log(error.message);
}
```

</p>
</details>

### parseFile

Parse KCL single file to Module AST JSON string with import dependencies and parse errors.

<details><summary>Example</summary>
<p>

The content of `schema.k` is

```python
schema AppConfig:
    replicas: int

app: AppConfig {
    replicas: 2
}
```

Node.js Code

```ts
import { parseFile, ParseFileArgs } from "@kcl-lib/native";

const result = parseFile(new ParseFileArgs("schema.k"));
```

</p>
</details>

### parseProgram

Parse KCL program with entry files and return the AST JSON string.

<details><summary>Example</summary>
<p>

The content of `schema.k` is

```python
schema AppConfig:
    replicas: int

app: AppConfig {
    replicas: 2
}
```

Node.js Code

```ts
import { parseProgram, ParseProgramArgs } from "@kcl-lib/native";

const result = parseProgram(new ParseProgramArgs(["schema.k"]));
```

</p>
</details>

### loadPackage

loadPackage provides users with the ability to parse KCL program and semantic model information including symbols, types, definitions, etc.

<details><summary>Example</summary>
<p>

The content of `schema.k` is

```python
schema AppConfig:
    replicas: int

app: AppConfig {
    replicas: 2
}
```

Node.js Code

```ts
import { loadPackage, LoadPackageArgs } from "@kcl-lib/native";

const result = loadPackage(new LoadPackageArgs(["schema.k"], [], true));
```

</p>
</details>

### listVariable

listVariables provides users with the ability to parse KCL program and get all variables by specs.

<details><summary>Example</summary>
<p>

The content of `schema.k` is

```python
schema AppConfig:
    replicas: int

app: AppConfig {
    replicas: 2
}
```

Node.js Code

```ts
import { listVariables, ListVariablesArgs } from "@kcl-lib/native";

const result = listVariables(new ListVariablesArgs(["schema.k"], []));
```

</p>
</details>

### listOptions

listOptions provides users with the ability to parse KCL program and get all option information.

<details><summary>Example</summary>
<p>

The content of `options.k` is

```python
a = option("key1")
b = option("key2", required=True)
c = {
    metadata.key = option("metadata-key")
}
```

Node.js Code

```ts
import { listOptions, ListOptionsArgs } from "@kcl-lib/native";

const result = listOptions(new ListOptionsArgs(["options.k"]));
```

</p>
</details>

### getSchemaTypeMapping

Get schema type mapping defined in the program.

<details><summary>Example</summary>
<p>

The content of `schema.k` is

```python
schema AppConfig:
    replicas: int

app: AppConfig {
    replicas: 2
}
```

Node.js Code

```ts
import {
  getSchemaTypeMapping,
  GetSchemaTypeMappingArgs,
} from "@kcl-lib/native";

const result = getSchemaTypeMapping(new GetSchemaTypeMappingArgs(["schema.k"]));
```

</p>
</details>

### overrideFile

Override KCL file with arguments. See [https://www.kcl-lang.io/docs/user_docs/guides/automation](https://www.kcl-lang.io/docs/user_docs/guides/automation) for more override spec guide.

<details><summary>Example</summary>
<p>

The content of `main.k` is

```python
schema AppConfig:
    replicas: int

app: AppConfig {replicas: 4}
```

Node.js Code

```ts
import { overrideFile, OverrideFileArgs } from "@kcl-lib/native";

const result = overrideFile(
  new OverrideFileArgs("main.k", ["app.replicas=4"], [])
);
```

</p>
</details>

### formatCode

Format the code source.

<details><summary>Example</summary>
<p>

Node.js Code

```ts
import { formatCode, FormatCodeArgs } from "@kcl-lib/native";

const schemaCode = `
schema Person:
    name:   str
    age:    int

    check:
        0 <   age <   120
`;
const result = formatCode(new FormatCodeArgs(schemaCode));
console.log(result.formatted);
```

</p>
</details>

### formatPath

Format KCL file or directory path contains KCL files and returns the changed file paths.

<details><summary>Example</summary>
<p>

The content of `format_path.k` is

```python
schema Person:
    name:   str
    age:    int

    check:
        0 <   age <   120
```

Node.js Code

```ts
import { formatPath, FormatPathArgs } from "@kcl-lib/native";

const result = formatPath(new FormatPathArgs("format_path.k"));
```

</p>
</details>

### lintPath

Lint files and return error messages including errors and warnings.

<details><summary>Example</summary>
<p>

The content of `lint_path.k` is

```python
import math

a = 1
```

Node.js Code

```ts
import { lintPath, LintPathArgs } from "@kcl-lib/native";

const result = lintPath(new LintPathArgs(["lint_path.k"]));
```

</p>
</details>

### validateCode

Validate code using schema and JSON/YAML data strings.

<details><summary>Example</summary>
<p>

Node.js Code

```ts
import { validateCode, ValidateCodeArgs } from "@kcl-lib/native";

const code = `
schema Person:
    name: str
    age: int

    check:
        0 < age < 120
`;
const data = '{"name": "Alice", "age": 10}';
const result = validateCode(
  new ValidateCodeArgs(undefined, data, undefined, code)
);
```

</p>
</details>

### rename

Rename all the occurrences of the target symbol in the files. This API will rewrite files if they contain symbols to be renamed. Return the file paths that got changed.

<details><summary>Example</summary>
<p>

The content of `main.k` is

```python
a = 1
b = a
```

Node.js Code

```ts
import { rename, RenameArgs } from "@kcl-lib/native";

const args = new RenameArgs(".", "a", ["main.k"], "a2");
const result = rename(args);
```

</p>
</details>

### renameCode

Rename all the occurrences of the target symbol and return the modified code if any code has been changed. This API won't rewrite files but return the changed code.

<details><summary>Example</summary>
<p>

Node.js Code

```ts
import { renameCode, RenameCodeArgs } from "@kcl-lib/native";

const args = RenameCodeArgs(
  "/mock/path",
  "a",
  { "/mock/path/main.k": "a = 1\nb = a" },
  "a2"
);
const result = renameCode(args);
```

</p>
</details>

### test

Test KCL packages with test arguments.

<details><summary>Example</summary>
<p>

Node.js Code

```ts
import { test as kclTest, TestArgs } from "@kcl-lib/native";

const result = kclTest(new TestArgs(["/path/to/test/module/..."]));
```

</p>
</details>

### loadSettingsFiles

Load the setting file config defined in `kcl.yaml`

<details><summary>Example</summary>
<p>

The content of `kcl.yaml` is

```yaml
kcl_cli_configs:
  strict_range_check: true
kcl_options:
  - key: key
    value: value
```

Node.js Code

```ts
import { loadSettingsFiles, LoadSettingsFilesArgs } from "@kcl-lib/native";

const result = loadSettingsFiles(new LoadSettingsFilesArgs(".", ["kcl.yaml"]));
```

</p>
</details>

### updateDependencies

Download and update dependencies defined in the `kcl.mod` file and return the external package name and location list.

<details><summary>Example</summary>
<p>

The content of `module/kcl.mod` is

```yaml
[package]
name = "mod_update"
edition = "0.0.1"
version = "0.0.1"

[dependencies]
helloworld = { oci = "oci://ghcr.io/kcl-lang/helloworld", tag = "0.1.0" }
flask = { git = "https://github.com/kcl-lang/flask-demo-kcl-manifests", commit = "ade147b" }
```

Node.js Code

```ts
import { updateDependencies, UpdateDependenciesArgs } from "@kcl-lib/native";

const result = updateDependencies(new UpdateDependenciesArgs("module", false));
```

</p>
</details>

Call `execProgram` with external dependencies

<details><summary>Example</summary>
<p>

The content of `module/kcl.mod` is

```yaml
[package]
name = "mod_update"
edition = "0.0.1"
version = "0.0.1"

[dependencies]
helloworld = { oci = "oci://ghcr.io/kcl-lang/helloworld", tag = "0.1.0" }
flask = { git = "https://github.com/kcl-lang/flask-demo-kcl-manifests", commit = "ade147b" }
```

The content of `module/main.k` is

```python
import helloworld
import flask

a = helloworld.The_first_kcl_program
```

Node.js Code

```ts
import {
  execProgram,
  ExecProgramArgs,
  updateDependencies,
  UpdateDependenciesArgs,
} from "../index.js";

const result = updateDependencies(new UpdateDependenciesArgs("module", false));
const execResult = execProgram(
  new ExecProgramArgs(
    ["module/main.k"],
    undefined,
    undefined,
    undefined,
    undefined,
    undefined,
    undefined,
    undefined,
    undefined,
    undefined,
    result.externalPkgs
  )
);
```

</p>
</details>

### registerPlugin

Register a KCL plugin so KCL code can call JavaScript functions through `kcl_plugin.<name>` while `execProgram` runs. Each method is called as `method(args, kwargs)` with the JSON arguments from KCL, and its return value is serialized back to JSON. If a method throws, the error is reported in the `errMessage` of the exec result.

<details><summary>Example</summary>
<p>

The content of `plugin.k` is

```python
import kcl_plugin.my_plugin

result = my_plugin.add(1, 1)
```

Node.js Code

```ts
import { execProgram, ExecProgramArgs, registerPlugin } from "@kcl-lib/native";

registerPlugin("my_plugin", {
  add: (args, _kwargs) => args[0] + args[1],
});
const result = execProgram(new ExecProgramArgs(["plugin.k"]));
```

</p>
</details>

### getVersion

Return the KCL service version information.

<details><summary>Example</summary>
<p>

Node.js Code

```ts
import { getVersion } from "../index.js";

const result = getVersion();
console.log(result.versionInfo);
```

</p>
</details>
