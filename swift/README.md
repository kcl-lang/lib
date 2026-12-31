# KCL Artifact Library for Swift

This repo is under development, PRs welcome!

## Facade (high-level API)

For the common "run some KCL and read the result" flow, the `KclLib` module
provides an ergonomic facade over the raw protobuf RPC bindings — the same
facade surface as the Python/.NET/Java/Node.js bindings of this repo
(mirroring kcl-go's `pkg/kcl`):

```swift
import KclLib

// Inline code; throws KclError on any failure.
let result = try Kcl.run("a = {replicas = 2}")
print(result.get("a.replicas") as? Int) // Optional(2)

// Files, with options.
let fromFiles = try Kcl.runFiles(["main.k"], options: {
    var o = KclOptions()
    o.overrides = ["replicas = 3"]
    o.args = ["env=prod"] // -D key=value
    return o
}())
```

`Kcl.run` / `Kcl.runFiles` return a `KclResultList` — a collection of
per-document `KclResult` values with dotted-path `get("a.b.c")` navigation,
`toMap()` / `toList()` conversions and raw `yamlResult` / `jsonResult`
payloads. Options live in the value-type `KclOptions` struct covering the
kcl-go `With*` set: `workDir`, `args`, `overrides`, `selectors`,
`settings` (`kcl.yaml` files resolved through the native `LoadSettingsFiles`
RPC — no YAML parser is bundled), `disableNone`, `sortKeys`, `showHidden`,
`includeSchemaTypePath` / `fullTypePath`, `strictRangeCheck`, `verbose` /
`debug`, `format` (`"json"` / `"yaml"`), `errorFormat`, `externalPkgs`
(`"name=path"`), `compileOnly`, `fastEval`, `printOverrideAst`,
`disableYamlResult`, `sourcemapOutput` and a `log_message` `logger` sink.
Explicit option fields win over settings-file values; repeated fields append
after them, matching kcl-go's `Option.Merge` order semantics.

`sourcemapOutput` requests a Source Map v3 document that maps the generated
YAML back to the KCL source (kcl-go's `WithSourcemapOutput`), returned as
`KclResultList.sourcemap`. The runtime records the path as the map's `file`
entry and writes no file. The map covers the YAML output, so a run with
`format: "json"` returns none.

```swift
var withMap = KclOptions()
withMap.sourcemapOutput = "main.k.map"
let mapped = try Kcl.runFiles(["main.k"], options: withMap)
print(mapped.sourcemap) // {"version":3,"file":"main.k.map","sources":[...],...}
```

With `includeSchemaTypePath` on, the facade rewrites `_type` attributes to
their short name (`bbb.B` → `B`), mirroring kcl-go's `DefaultHooks`; pass
`fullTypePath: true` to keep the qualified paths.

In a multi-document `manifests.yaml_stream`, the runtime's JSON stream only
holds mappings: one for each mapping document and one for each mapping inside
a list document. Every mapping document gets its own value, while list,
scalar and `None` documents keep their `yamlString()` and have a `nil`
`value`, as in a YAML-only run (`format: "yaml"`). The `logger` receives the
`print()` output of a failed run too, before `KclError` is thrown.

```swift
// Validate data against a schema in memory (ValidateCode RPC).
let ok = try Kcl.validate(
    code: "schema Person:\n    name: str\n    check:\n        name",
    data: "{\"name\": \"Alice\"}",
    format: "json")

// Validate a data file against a schema file, picking the schema and the
// packages it imports (kcl-go's Validate and ValidateOptions).
let valid = try Kcl.validate(
    dataFile: "deployment.json",
    schemaFile: "schemas/deployment.k",
    options: ValidateOptions(
        schema: "Deployment", format: "json", externalPkgs: ["k8s=/path/to/k8s"]))
```

`ValidateOptions` mirrors kcl-go's: `schema` (the first schema of the code
when unset), `attributeName`, `format` (YAML, which accepts JSON as well,
when unset; the `format` argument of `validate(code:data:format:options:)`
wins over it) and `externalPkgs` (`"name=path"`).
`validate(dataFile:schemaFile:options:)` hands the schema file to the runtime
by path, so its imports resolve relative to it and, inside a `kcl.mod`
package, the declarations of its sibling files are visible too; a missing
data or schema file throws `KclError`. Both functions return `false` when the
data does not match the schema, and also when the schema code fails to
compile, e.g. for an unknown `schema`. The runtime's explanation is the
`errMessage` of `API().validateCode(_:)`.

## Plugins (host callbacks)

KCL code can call back into Swift through the plugin protocol: register a
`PluginContext`, attach it to an `API` instance (or pass it as a
`KclOptions.pluginContext` for the facade), and import the plugin from KCL.

```swift
let context = PluginContext()
context.registerPlugin("my_plugin", methods: [
    "add": { args, _ in
        ((args[0] as? NSNumber)?.intValue ?? 0)
            + ((args[1] as? NSNumber)?.intValue ?? 0)
    },
])

let api = API()
api.attachPluginContext(context)
var execArgs = ExecProgramArgs()
execArgs.kFilenameList.append("main.k")
let result = try api.execProgram(execArgs) // main.k: `import kcl_plugin.my_plugin`
api.detachPluginContext()
```

```kcl
import kcl_plugin.my_plugin

result = my_plugin.add(1, 1) # 2
```

Closures receive the positional `args` and keyword `kwargs` as JSON-decoded
Swift values and return any JSON-serializable value (`nil` becomes `None`);
throwing fails the evaluation and surfaces the message in `err_message`.
Register single methods with `registerMethod(_:name:callback:)`. The native
plugin callback resolves the context through a process-wide slot, so one
context is active at a time — attaching a context replaces the previous one.


## Developing

**Prerequisites**

+ Swift 5.8+
+ Cargo

If you build on macos, you can set the environment to prevent link errors.

```shell
# Set cargo build target on macos
export MACOSX_DEPLOYMENT_TARGET='10.13'
```

**Build**

```shell
make
```

`make` compiles the Rust crate and copies `libkcl_lib_c.a` into
`Sources/CKclLib/lib/`. That archive is gitignored: GitHub rejects files
over 100 MB, and the static library is larger than that. Tagged releases
publish the macOS archives as GitHub Release assets
(`libkcl_lib_c-darwin-arm64.a`, `libkcl_lib_c-darwin-x86_64.a`, and
`libkcl_lib_c-darwin-universal.a`). On a macOS checkout of a release that
published those assets:

```shell
make download VERSION=v0.13.5
```

**Test**

```shell
make test
```
