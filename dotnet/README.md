# KCL Artifact Library for .NET

This library is currently under development. Please check back later.

## Quick Start

```shell
dotnet add package KclLib
```

Write the code

```cs
using KclLib.API;

var api = new API();
var execArgs = new ExecProgramArgs();
var path = Path.Combine("test_data", "schema.k");
execArgs.KFilenameList.Add(path);
var result = api.ExecProgram(execArgs);
Console.WriteLine(result.YamlResult);
```

## High-level API

`KclLib.Facade.Kcl` is a facade modelled on kcl-go's `pkg/kcl`. `Kcl.Run` evaluates in-memory code and `Kcl.RunFiles` evaluates files. Options are built with the static `KclOptions.With*` factories. Each call returns a `KclResultList` with one `KclResult` per YAML document. A failed run, including an evaluation error such as a failed `check` block or `assert`, throws `KclException` with the runtime's message.

```cs
using KclLib.Facade;

var log = new StringWriter();
var result = Kcl.RunFiles(new[] { "main.k" },
    KclOptions.WithOverrides("app.replicas=3"),
    KclOptions.WithLogger(log), // receives the print() output
    KclOptions.WithSourcemapOutput("main.k.map"));
long replicas = result.First()!.Get<long>("app.replicas"); // dotted-path lookup
string sourcemap = result.GetSourcemap(); // Source Map v3 JSON document
```

`KclResult.Get(path)` looks up a dotted path, where integer segments index into lists. `ToMap()` and `ToList()` convert a document, and `KclResultList.GetRawYamlResult()` / `GetRawJsonResult()` return the runtime's output unchanged. Integers come back as `long`.

Run options. `WithCode`, `WithKFilenames`, `WithArgs`, `WithOverrides`, `WithSelectors` and the two external package options append to what earlier options gave. For the others, the last value given wins.

| Option | Notes |
| --- | --- |
| `WithCode(codes...)` | in-memory KCL source |
| `WithKFilenames(paths...)` | more KCL files to evaluate |
| `WithWorkDir(path)` | working directory for relative paths |
| `WithSettings(path)` | load a `kcl.yaml` settings file; options after it extend or replace its values |
| `WithArgs("key=value", ...)` | `-D` values read by `option("key")` |
| `WithOverrides(specs...)` | `-O` override specs |
| `WithPrintOverridesAST(b)` | also write the overrides back to the source files |
| `WithSelectors(selectors...)` | `-S` path selectors |
| `WithExternalPkgs("name=path", ...)`, `WithExternalPkgNameAndPath(name, path)` | `-E` external packages |
| `WithFormat(format)` | `yaml` or `json`: only produce that output |
| `WithErrorFormat(format)` | diagnostic format: `pretty` (default), `short`, `arcanist` or `sarif` |
| `WithSourcemapOutput(path)` | request a source map, read with `KclResultList.GetSourcemap()`; `path` becomes its `file` entry and no file is written. The map covers the YAML output, so `WithFormat("json")` gives none |
| `WithLogger(writer)` | write the `print()` output (`log_message`) to a `TextWriter`, also for failed runs |
| `WithDisableNone(b)` | drop `None` values (`-n`) |
| `WithSortKeys(b)` | sort mapping keys (`-k`) |
| `WithShowHidden(b)` | include hidden (`_`-prefixed) fields (`-H`) |
| `WithIncludeSchemaTypePath(b)` | add a `_type` attribute to each schema instance |
| `WithStrictRangeCheck(b)` | check numeric results against 32-bit ranges (`-r`) |
| `WithFastEval(b)` | fast evaluation mode |
| `WithVerbose(level)` | verbose level (`-v`) |
| `WithDebug(level)` | debug level (`-d`) |

## Developing and Testing

- Install `cargo`
- Install `dotnet 8.0+`

```shell
cargo build --release
dotnet test
```
