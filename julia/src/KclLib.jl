# KCL language core bindings for Julia.
#
# This module is a pure FFI consumer of the prebuilt `libkcl` shared library
# (the same binary the Go binding ships in `../go/lib/<platform>/`). It never
# builds Rust code. Messages are protobuf-encoded; the generated structs are
# vendored under `src/pb/` and can be regenerated with `make proto`.
#
# The native entry point is the universal dispatcher (see
# `c/include/kcl_ffi.h`):
#
#     uintptr_t call_native(const uint8_t *name_ptr, uintptr_t name_len,
#                           const uint8_t *args_ptr, uintptr_t args_len,
#                           uint8_t *result_ptr);
#
# `name` is the fully-qualified RPC name (e.g. "KclService.ExecProgram"),
# `args` the protobuf-encoded request, and the response is copied into the
# caller-owned buffer whose size cannot be queried up front, so every binding
# (C, C++, dotnet, Zig, and this one) passes the same 4 MiB scratch buffer.
# Error replies are the UTF-8 message prefixed with "ERROR:".

module KclLib

import Libdl
import ProtoBuf

# ---------------------------------------------------------------------------
# Vendored protobuf messages generated from ../spec/spec.proto (make proto).
# The generator namespaces them by the proto package, so the module is
# `com.kcl.api`; `KclLib.pb` is the shorthand alias.
# ---------------------------------------------------------------------------

include("pb/com/com.jl")

const pb = com.kcl.api

using .com.kcl.api

# Re-export every generated message type so callers can write
# `ExecProgramArgs(...)` instead of `KclLib.pb.ExecProgramArgs`. `Symbol` is
# the one clash with Base (the LoadPackage semantic-model message) and stays
# reachable as `KclLib.pb.Symbol`.
for name in names(com.kcl.api)
    name === :Symbol && continue
    @eval export $name
end
export pb

# ---------------------------------------------------------------------------
# Tolerant map decode for `LoadPackageResult.imports`
# ---------------------------------------------------------------------------
# The Rust runtime (prost) serializes a map entry whose value is a default
# (empty) message as a key-only entry on the wire. ProtoBuf.jl's generic
# Dict decoder unconditionally reads a key tag followed by a value tag, so it
# trips its `position(io) == pair_end_pos` assertion on such entries (seen on
# macOS against libkcl builds that emit `imports` for files without imports;
# whether the field is emitted at all varies by platform build). Read the
# value only when bytes remain inside the entry. Targeted at FileImports,
# the one map the runtime is known to encode this way.
function ProtoBuf.decode!(d::ProtoBuf.AbstractProtoDecoder, buffer::Dict{String,FileImports})
    io = ProtoBuf.Codecs.get_stream(d)
    pair_len = ProtoBuf.Codecs.vbyte_decode(io, UInt32)
    pair_end_pos = position(io) + pair_len
    field_number, wire_type = ProtoBuf.Codecs.decode_tag(d)
    key = ProtoBuf.decode(d, String)
    val = FileImports()
    if position(io) < pair_end_pos
        field_number, wire_type = ProtoBuf.Codecs.decode_tag(d)
        val = ProtoBuf.decode(d, Ref{FileImports})
    end
    @assert position(io) == pair_end_pos
    buffer[key] = val
    return nothing
end

# ---------------------------------------------------------------------------
# Errors
# ---------------------------------------------------------------------------

# Error thrown when the native dispatcher answers with an "ERROR:"-prefixed
# payload (the convention every KCL language binding relies on; the Rust
# source of truth is `crates/api/src/service/capi.rs`).
struct KclError <: Exception
    message::String
end

Base.showerror(io::IO, e::KclError) = print(io, e.message)

const ERROR_PREFIX = codeunits("ERROR:")

function _has_error_prefix(bytes::AbstractVector{UInt8})::Bool
    length(bytes) < length(ERROR_PREFIX) && return false
    @inbounds for i in eachindex(ERROR_PREFIX)
        bytes[i] == ERROR_PREFIX[i] || return false
    end
    return true
end

# ---------------------------------------------------------------------------
# LibKcl: dlopen + ccall binding of the universal dispatcher
# ---------------------------------------------------------------------------

module LibKcl

import Libdl

# Same 4 MiB scratch buffer as the C, C++ and dotnet bindings: the C side
# copies the whole response unconditionally and its length can exceed the
# request size unpredictably (e.g. ExecProgram JSON results).
const CALL_BUFFER_SIZE = 4 * 1024 * 1024

const _libkcl_path = Ref{Union{Nothing,String}}(nothing)

# go/lib layout produced by the KCL release pipeline. `KCL_JL_LIB` overrides
# the search: point it either at the shared library itself or at a directory
# that contains (or is) the platform subdirectory.
const PLATFORM_KEYS = (
    ("darwin", "aarch64") => ("darwin-arm64", "dylib"),
    ("darwin", "x86_64") => ("darwin-amd64", "dylib"),
    ("linux", "x86_64") => ("linux-amd64", "so"),
    ("linux", "aarch64") => ("linux-arm64", "so"),
    ("freebsd", "x86_64") => ("freebsd-amd64", "so"),
    ("freebsd", "aarch64") => ("freebsd-arm64", "so"),
    ("windows", "x86_64") => ("windows-amd64", "dll"),
    ("windows", "aarch64") => ("windows-arm64", "dll"),
)

function _platform_key()
    os = Sys.isapple() ? "darwin" : Sys.islinux() ? "linux" : Sys.iswindows() ? "windows" : Sys.isfreebsd() ? "freebsd" : nothing
    os === nothing && error("KclLib: unsupported operating system $(Sys.MACHINE)")
    arch = String(Sys.ARCH)
    for ((kos, karch), v) in PLATFORM_KEYS
        kos == os && karch == arch && return v
    end
    error("KclLib: unsupported platform $(Sys.MACHINE); set KCL_JL_LIB to the libkcl binary")
end

function _candidates()
    dir, ext = _platform_key()
    libname = "libkcl.$ext"
    candidates = String[]
    if haskey(ENV, "KCL_JL_LIB")
        env = ENV["KCL_JL_LIB"]
        if isfile(env)
            push!(candidates, env)
        elseif isdir(env)
            push!(candidates, joinpath(env, dir, libname))
            push!(candidates, joinpath(env, libname))
        else
            error("KclLib: KCL_JL_LIB is set but does not exist: $env")
        end
    end
    # Repository layout: julia/src/KclLib.jl -> <repo>/go/lib/<platform>/.
    push!(candidates, joinpath(@__DIR__, "..", "..", "go", "lib", dir, libname))
    return candidates
end

function _resolve_path()::String
    for candidate in _candidates()
        isfile(candidate) && return abspath(candidate)
    end
    throw(ErrorException(
        "KclLib: could not locate libkcl. Tried:\n  " * join(_candidates(), "\n  ") *
        "\nSet KCL_JL_LIB to the libkcl shared library (see go/lib/<platform>)."
    ))
end

"Path of the libkcl shared library this binding will dlopen."
function lib_path()::String
    _libkcl_path[] === nothing && (_libkcl_path[] = _resolve_path())
    return _libkcl_path[]
end

# dlopen the library, failing fast with a descriptive error, and cache the
# resolved `call_native` entry point (dlsym once per process).
const _call_native_sym = Ref{Ptr{Cvoid}}(C_NULL)

function _symbol()::Ptr{Cvoid}
    if _call_native_sym[] == C_NULL
        path = lib_path()
        handle = try
            Libdl.dlopen(path)
        catch err
            ErrorException("KclLib: failed to dlopen $path: $err") |> throw
        end
        _call_native_sym[] = Libdl.dlsym(handle, :call_native)
    end
    return _call_native_sym[]
end

include("plugin.jl")

function call_native(name::Vector{UInt8}, args::Vector{UInt8})::Vector{UInt8}
    # A bound plugin agent can only travel with a service handle, so once one
    # is registered every call routes through it. `plugin_call` returns
    # `nothing` while nothing is bound, which keeps the stateless path intact
    # for programs that do not use plugins.
    routed = plugin_call(name, args)
    routed === nothing || return routed

    buf = Vector{UInt8}(undef, CALL_BUFFER_SIZE)
    written = ccall(_symbol(), UInt,
                    (Ptr{UInt8}, UInt, Ptr{UInt8}, UInt, Ptr{UInt8}),
                    name, length(name), args, length(args), buf)
    written > CALL_BUFFER_SIZE &&
        error("KclLib: native response ($(written) bytes) exceeds the $(CALL_BUFFER_SIZE) byte scratch buffer")
    return resize!(buf, written)
end

end # module LibKcl

# The plugin registry lives inside `LibKcl` next to the FFI declarations it
# depends on; these are the names callers use.
const register_plugin = LibKcl.register_plugin
const plugin_registered = LibKcl.plugin_registered
const disable_plugins = LibKcl.disable_plugins
const has_plugins = LibKcl.has_plugins
const PluginMethod = LibKcl.PluginMethod

# ---------------------------------------------------------------------------
# Universal dispatcher escape hatch
# ---------------------------------------------------------------------------

"""
    call(name::AbstractString, args_bytes::AbstractVector{UInt8}) -> Vector{UInt8}

Call any KCL service RPC by name with a protobuf-encoded request and return
the raw protobuf response bytes. `name` is the fully-qualified RPC name, e.g.
`"KclService.ExecProgram"` or `"BuiltinService.ListMethod"`.

This mirrors the universal dispatcher exposed by every other KCL language
binding (`call` in Python/Go/C/C++, `callNative` in Swift/dotnet) and lets
Julia callers reach the full spec surface even when no typed wrapper exists.

Throws a [`KclError`](@ref) when the native side answers with the
`"ERROR:"`-prefixed error convention.
"""
function call(name::AbstractString, args::AbstractVector{UInt8}=UInt8[])::Vector{UInt8}
    isempty(name) && throw(ArgumentError("KclLib.call: RPC name must not be empty"))
    result = LibKcl.call_native(Vector{UInt8}(codeunits(name)), Vector{UInt8}(args))
    _has_error_prefix(result) &&
        throw(KclError(String(@view result[(length(ERROR_PREFIX) + 1):end])))
    return result
end

# ---------------------------------------------------------------------------
# Typed wrappers over the 31 KclService RPCs + BuiltinService.ListMethod,
# in spec order (spec/spec.proto)
# ---------------------------------------------------------------------------

_encode(msg) = let io = IOBuffer()
    ProtoBuf.encode(ProtoBuf.ProtoEncoder(io), msg)
    take!(io)
end

_decode(::Type{T}, bytes::AbstractVector{UInt8}) where {T} =
    ProtoBuf.decode(ProtoBuf.ProtoDecoder(IOBuffer(bytes)), T)

function _rpc(name::AbstractString, request, ::Type{T}) where {T}
    response_bytes = call(name, _encode(request))
    return _decode(T, response_bytes)
end

"""
    ping(args::PingArgs) -> PingResult

Ping the KCL service; the result echoes back `args.value`. Equivalent to
`call("KclService.Ping", bytes)`.
"""
ping(args::PingArgs) = _rpc("KclService.Ping", args, PingResult)

"""
    get_version() -> GetVersionResult

Return the KCL version, checksum, git SHA and detailed version information.
Equivalent to `call("KclService.GetVersion", bytes)`.
"""
get_version() = _rpc("KclService.GetVersion", GetVersionArgs(), GetVersionResult)

"""
    parse_program(args::ParseProgramArgs) -> ParseProgramResult

Parse KCL program with entry files and return the AST JSON string, the
compile order of files and parse errors. Equivalent to
`call("KclService.ParseProgram", bytes)`.
"""
parse_program(args::ParseProgramArgs) = _rpc("KclService.ParseProgram", args, ParseProgramResult)

"""
    parse_file(args::ParseFileArgs) -> ParseFileResult

Parse a single KCL file to a Module AST JSON string with import dependencies
and parse errors. Equivalent to `call("KclService.ParseFile", bytes)`.
"""
parse_file(args::ParseFileArgs) = _rpc("KclService.ParseFile", args, ParseFileResult)

"""
    load_package(args::LoadPackageArgs) -> LoadPackageResult

Parse the KCL program and return its semantic model: symbols, scopes,
definitions, node mappings, etc. Equivalent to
`call("KclService.LoadPackage", bytes)`.
"""
load_package(args::LoadPackageArgs) = _rpc("KclService.LoadPackage", args, LoadPackageResult)

"""
    list_options(args::ParseProgramArgs) -> ListOptionsResult

Parse the KCL program and get all `option(...)` help information. Equivalent
to `call("KclService.ListOptions", bytes)`.
"""
list_options(args::ParseProgramArgs) = _rpc("KclService.ListOptions", args, ListOptionsResult)

"""
    list_variables(args::ListVariablesArgs) -> ListVariablesResult

Parse the KCL program and get all variables by specs, keyed by file.
Equivalent to `call("KclService.ListVariables", bytes)`.
"""
list_variables(args::ListVariablesArgs) = _rpc("KclService.ListVariables", args, ListVariablesResult)

"""
    exec_program(args::ExecProgramArgs) -> ExecProgramResult

Execute KCL files or inline code and return the JSON/YAML results.
**Note that it is not thread safe**, mirroring the spec. Equivalent to
`call("KclService.ExecProgram", bytes)`.
"""
exec_program(args::ExecProgramArgs) = _rpc("KclService.ExecProgram", args, ExecProgramResult)

"""
    override_file(args::OverrideFileArgs) -> OverrideFileResult

Override a KCL file with the given specs; the file is rewritten in place.
Equivalent to `call("KclService.OverrideFile", bytes)`.
"""
override_file(args::OverrideFileArgs) = _rpc("KclService.OverrideFile", args, OverrideFileResult)

"""
    get_schema_type_mapping(args::GetSchemaTypeMappingArgs) -> GetSchemaTypeMappingResult

Get the schema type mapping of the program selected by `exec_args`. Equivalent
to `call("KclService.GetSchemaTypeMapping", bytes)`.
"""
get_schema_type_mapping(args::GetSchemaTypeMappingArgs) =
    _rpc("KclService.GetSchemaTypeMapping", args, GetSchemaTypeMappingResult)

"""
    get_schema_type_mapping_under_path(args::GetSchemaTypeMappingArgs) -> GetSchemaTypeMappingUnderPathResult

Get the schema type mapping under the input paths, including all external
dependency packages, keyed by package name (e.g. `"__main__"`). Equivalent to
`call("KclService.GetSchemaTypeMappingUnderPath", bytes)`.
"""
get_schema_type_mapping_under_path(args::GetSchemaTypeMappingArgs) =
    _rpc("KclService.GetSchemaTypeMappingUnderPath", args, GetSchemaTypeMappingUnderPathResult)

"""
    format_code(args::FormatCodeArgs) -> FormatCodeResult

Format KCL source code. Equivalent to `call("KclService.FormatCode", bytes)`.
"""
format_code(args::FormatCodeArgs) = _rpc("KclService.FormatCode", args, FormatCodeResult)

"""
    format_path(args::FormatPathArgs) -> FormatPathResult

Format the KCL file or directory at `path` and return the changed file paths.
Equivalent to `call("KclService.FormatPath", bytes)`.
"""
format_path(args::FormatPathArgs) = _rpc("KclService.FormatPath", args, FormatPathResult)

"""
    lint_path(args::LintPathArgs) -> LintPathResult

Lint files and return error messages including errors and warnings. Equivalent
to `call("KclService.LintPath", bytes)`.
"""
lint_path(args::LintPathArgs) = _rpc("KclService.LintPath", args, LintPathResult)

"""
    validate_code(args::ValidateCodeArgs) -> ValidateCodeResult

Validate data against a schema given as code strings. **Note that it is not
thread safe**, mirroring the spec. Equivalent to
`call("KclService.ValidateCode", bytes)`.
"""
validate_code(args::ValidateCodeArgs) = _rpc("KclService.ValidateCode", args, ValidateCodeResult)

"""
    load_settings_files(args::LoadSettingsFilesArgs) -> LoadSettingsFilesResult

Build the setting file config from the work dir and setting files. Equivalent
to `call("KclService.LoadSettingsFiles", bytes)`.
"""
load_settings_files(args::LoadSettingsFilesArgs) =
    _rpc("KclService.LoadSettingsFiles", args, LoadSettingsFilesResult)

"""
    rename(args::RenameArgs) -> RenameResult

Rename all occurrences of the target symbol in the files; files that contain
the symbol are rewritten on disk. Equivalent to `call("KclService.Rename", bytes)`.
"""
rename(args::RenameArgs) = _rpc("KclService.Rename", args, RenameResult)

"""
    rename_code(args::RenameCodeArgs) -> RenameCodeResult

Rename all occurrences of the target symbol in the given source codes and
return the modified code without touching the file system. Equivalent to
`call("KclService.RenameCode", bytes)`.
"""
rename_code(args::RenameCodeArgs) = _rpc("KclService.RenameCode", args, RenameCodeResult)

"""
    test(args::TestArgs) -> TestResult

Run the KCL unit tests of the given packages. Equivalent to
`call("KclService.Test", bytes)`.
"""
test(args::TestArgs) = _rpc("KclService.Test", args, TestResult)

"""
    format_test_report(args::FormatTestReportArgs) -> FormatTestReportResult

Format a test result into a human-readable report. Equivalent to
`call("KclService.FormatTestReport", bytes)`.

The report is byte-identical to the kcl-go `PrettyReporter` format and is
deterministic for a given result. Every line, including the last one, ends
with `\\n`:

- One line per case in result order: `{name}: {STATUS} ({duration_ms}ms)` where
  STATUS is `PASS` or `FAIL` and the duration is the case duration in
  microseconds truncated to whole milliseconds (integer division, so 1500µs
  renders as `1ms`). A case with a non-empty log message gets the log on the
  next line; otherwise a failed case appends its error string as-is.
- A separator line of exactly 80 `-` characters.
- Only for non-zero counts, in this order: `PASS: {p}/{total}`,
  `FAIL: {f}/{total}`, `SKIPPED: {s}/{total}`.
- An empty result (no cases, no coverage) renders exactly `no test files`.
"""
format_test_report(args::FormatTestReportArgs) =
    _rpc("KclService.FormatTestReport", args, FormatTestReportResult)

"""
    update_dependencies(args::UpdateDependenciesArgs) -> UpdateDependenciesResult

Download and update the dependencies declared in the `kcl.mod` file at
`manifest_path`. Equivalent to `call("KclService.UpdateDependencies", bytes)`.
"""
update_dependencies(args::UpdateDependenciesArgs) =
    _rpc("KclService.UpdateDependencies", args, UpdateDependenciesResult)

"""
    generate_toml(args::GenerateTomlArgs) -> GenerateTomlResult

Execute the program described by `args.exec_args` and render its result as a
TOML document. Equivalent to `call("KclService.GenerateToml", bytes)`.

```julia
result = generate_toml(GenerateTomlArgs(
    exec_args=ExecProgramArgs(k_code_list=["a = {b = 1, c = [1, 2]}"])))
print(result.toml)  # "[a]\nb = 1\nc = [1, 2]\n"
```
"""
generate_toml(args::GenerateTomlArgs) = _rpc("KclService.GenerateToml", args, GenerateTomlResult)

"""
    generate_kcl(args::GenerateKclArgs) -> GenerateKclResult

Generate KCL source from data content. `args.format` is `"json"`, `"yaml"` or
`"toml"`; when empty it is inferred from the extension of `args.filename` and
falls back to JSON. Equivalent to `call("KclService.GenerateKcl", bytes)`.

```julia
result = generate_kcl(GenerateKclArgs(source="{\\"a\\": {\\"b\\": 1}}", filename="data.json"))
print(result.kcl)  # "a = {\n    b = 1\n}\n"
```
"""
generate_kcl(args::GenerateKclArgs) = _rpc("KclService.GenerateKcl", args, GenerateKclResult)

"""
    generate_openapi(args::GenerateOpenAPIArgs) -> GenerateOpenAPIResult

Generate an OpenAPI document from the schemas of the package selected by
`args.parse_args`. `args.version` is `"v3"` (the default) or `"v2"` for
Swagger 2.0. Equivalent to `call("KclService.GenerateOpenAPI", bytes)`.

```julia
result = generate_openapi(GenerateOpenAPIArgs(
    parse_args=ParseProgramArgs(paths=["main.k"]), version="v3"))
println(result.spec)
```
"""
generate_openapi(args::GenerateOpenAPIArgs) =
    _rpc("KclService.GenerateOpenAPI", args, GenerateOpenAPIResult)

"""
    generate_proto(args::GenerateProtoArgs) -> GenerateProtoResult

Generate proto3 definitions from the schemas of the package selected by
`args.parse_args`; `args.package` is the proto package name. Equivalent to
`call("KclService.GenerateProto", bytes)`.

```julia
result = generate_proto(GenerateProtoArgs(
    parse_args=ParseProgramArgs(paths=["main.k"]), package="example.v1"))
println(result.proto)
```
"""
generate_proto(args::GenerateProtoArgs) = _rpc("KclService.GenerateProto", args, GenerateProtoResult)

"""
    generate_rust(args::GenerateRustArgs) -> GenerateRustResult

Generate Rust DTOs from the schemas of the package selected by `args.parse_args`.
Equivalent to `call("KclService.GenerateRust", bytes)`.

```julia
result = generate_rust(GenerateRustArgs(
    parse_args=ParseProgramArgs(paths=["main.k"])))
println(result.rust_source)
```
"""
generate_rust(args::GenerateRustArgs) = _rpc("KclService.GenerateRust", args, GenerateRustResult)

"""
    generate_python(args::GeneratePythonArgs) -> GeneratePythonResult

Generate Python DTOs from the schemas of the package selected by
`args.parse_args`. Equivalent to `call("KclService.GeneratePython", bytes)`.

```julia
result = generate_python(GeneratePythonArgs(
    parse_args=ParseProgramArgs(paths=["main.k"])))
println(result.python_source)
```
"""
generate_python(args::GeneratePythonArgs) =
    _rpc("KclService.GeneratePython", args, GeneratePythonResult)

"""
    generate_go(args::GenerateGoArgs) -> GenerateGoResult

Generate Go DTOs from the schemas of the package selected by `args.parse_args`.
`args.package` is the Go package name of the generated file's `package`
clause, e.g. `"dto"`; when it is empty the runtime defaults to `"generated"`,
since Go requires a package clause. Equivalent to
`call("KclService.GenerateGo", bytes)`.

```julia
result = generate_go(GenerateGoArgs(
    parse_args=ParseProgramArgs(paths=["main.k"]), package="dto"))
println(result.go_source)
```
"""
generate_go(args::GenerateGoArgs) = _rpc("KclService.GenerateGo", args, GenerateGoResult)

"""
    generate_java(args::GenerateJavaArgs) -> GenerateJavaResult

Generate Java DTOs from the schemas of the package selected by
`args.parse_args`. `args.package` is the Java package name of the generated
file's `package` clause, e.g. `"com.example.dto"`; when it is empty the
package clause is omitted entirely (valid Java — the "default package")
rather than defaulting to a synthetic name as `generate_go` does, since Java
(unlike Go) does not require one. Equivalent to
`call("KclService.GenerateJava", bytes)`.

```julia
result = generate_java(GenerateJavaArgs(
    parse_args=ParseProgramArgs(paths=["main.k"]), package="com.example.dto"))
println(result.java_source)
```
"""
generate_java(args::GenerateJavaArgs) = _rpc("KclService.GenerateJava", args, GenerateJavaResult)

"""
    generate_typescript(args::GenerateTypeScriptArgs) -> GenerateTypeScriptResult

Generate TypeScript DTOs from the schemas of the package selected by
`args.parse_args`. Equivalent to `call("KclService.GenerateTypeScript", bytes)`.

```julia
result = generate_typescript(GenerateTypeScriptArgs(
    parse_args=ParseProgramArgs(paths=["main.k"])))
println(result.typescript_source)
```
"""
generate_typescript(args::GenerateTypeScriptArgs) =
    _rpc("KclService.GenerateTypeScript", args, GenerateTypeScriptResult)

"""
    generate_doc(args::GenerateDocArgs) -> GenerateDocResult

Generate documentation from the schemas of the package selected by
`args.parse_args`. `args.format` is `"md"` (the default), `"openapi"` or
`"json-schema"`; `"html"` is not supported yet. Equivalent to
`call("KclService.GenerateDoc", bytes)`.

```julia
result = generate_doc(GenerateDocArgs(
    parse_args=ParseProgramArgs(paths=["main.k"]), format="md"))
println(result.content)
```
"""
generate_doc(args::GenerateDocArgs) = _rpc("KclService.GenerateDoc", args, GenerateDocResult)

"""
    list_method() -> ListMethodResult

List the methods exposed by the native KCL dispatcher. Equivalent to
`call("BuiltinService.ListMethod", bytes)`.

`ListMethod` is the one RPC the core registers under the service name
`spec.proto` gives it, rather than under `KclService` like the other 31.
`KclService.ListMethod` is not registered and makes the dispatcher raise
`unknown method name`.

`BuildProgram` and `ExecArtifact` are the other way round: `spec.proto`
declares them, but the core deliberately keeps them out of its registry, so
the dispatcher raises `unknown method name` for them. They have no wrapper
here on purpose.
"""
list_method() = _rpc("BuiltinService.ListMethod", ListMethodArgs(), ListMethodResult)

# ---------------------------------------------------------------------------
# High-level facade
#
# Mirrors the Python facade (python/kcl_lib/kcl.py) and kcl-go's `kcl`
# package: `run`/`run_files` assemble [`ExecProgramArgs`](@ref) from keyword
# arguments, call [`exec_program`](@ref), raise [`KclError`](@ref) when the
# runtime reports an error and return a [`KCLResult`](@ref). Note that unlike
# kcl-go's `kcl.Run` (which returns an error value), Julia's `run` raises on
# failure; `must_run` exists for API parity and additionally accepts the
# file list positionally.
# ---------------------------------------------------------------------------

"""
    KCLResult

Ergonomic wrapper around an [`ExecProgramResult`](@ref) in the spirit of
kcl-go's `kcl.KCLResult`: keeps the raw JSON/YAML output and offers
dotted-path `get` access over the parsed JSON document. [`documents`](@ref)
splits a `manifests.yaml_stream` into its documents; `get` and `to_dict` read
the first one.

Normally produced by [`run`](@ref), [`run_files`](@ref) or [`must_run`](@ref);
`KCLResult(raw)` wraps any raw result returned by [`exec_program`](@ref).
"""
struct KCLResult
    raw::ExecProgramResult
end

"Raw YAML document emitted by the runtime (`raw.yaml_result`)."
yaml_string(r::KCLResult) = r.raw.yaml_result

"Raw JSON document emitted by the runtime (`raw.json_result`)."
json_string(r::KCLResult) = r.raw.json_result

"""
    log_message(r::KCLResult) -> String

What the run logged, i.e. the output of its `print()` calls. The `logger`
keyword of [`run`](@ref) receives the same text, also when the run fails.
"""
log_message(r::KCLResult) = r.raw.log_message

"""
    sourcemap(r::KCLResult) -> String

The Source Map v3 document (JSON) requested with the `sourcemap_output` keyword
of [`run`](@ref), mapping the YAML output to the KCL source. Empty when none
was requested, and for a `format="json"` run.
"""
sourcemap(r::KCLResult) = r.raw.sourcemap

"""
    to_dict(r::KCLResult) -> Dict{String,Any}

Parse the JSON of the run's first document into a plain dictionary. Returns an
empty dict when that document is not a mapping or has no JSON, as in a
`format="yaml"` run. Use [`documents`](@ref) to read the others.
"""
function to_dict(r::KCLResult)::Dict{String,Any}
    docs = documents(r)
    return isempty(docs) ? Dict{String,Any}() : to_dict(first(docs))
end

"""
    get(r::KCLResult, path::AbstractString, default=nothing)

Look up `path` in the JSON of the run's first document: `.`-separated keys,
where an integer is a zero-based index into a list, as in KCL. Returns
`default` as soon as any segment is missing. Use [`documents`](@ref) to read
the other documents.

```julia
result = KclLib.run(code="a = {b = {c = 42}, d = [{e = 1}]}")
get(result, "a.b.c")    # 42
get(result, "a.d.0.e")  # 1
get(result, "a.x", 0)   # 0
```
"""
function Base.get(r::KCLResult, path::AbstractString, default=nothing)
    docs = documents(r)
    return isempty(docs) ? default : get(first(docs), path, default)
end

# Minimal JSON reader covering exactly what the runtime emits in
# `json_result`: objects, arrays, strings with escapes (including `\\uXXXX`
# surrogate pairs), numbers, booleans and null. The facade deliberately
# keeps the dependency footprint at zero instead of pulling in JSON.jl.

const _JSON_ESCAPES = Dict{UInt8,UInt8}(
    UInt8('"') => 0x22,
    UInt8('\\') => 0x5c,
    UInt8('/') => 0x2f,
    UInt8('b') => 0x08,
    UInt8('f') => 0x0c,
    UInt8('n') => 0x0a,
    UInt8('r') => 0x0d,
    UInt8('t') => 0x09,
)

mutable struct _JsonCursor
    data::Vector{UInt8}
    pos::Int
end

_json_at_end(p::_JsonCursor) = p.pos > length(p.data)

_json_fail(p::_JsonCursor, msg::AbstractString) =
    throw(ArgumentError("KclLib: invalid JSON document at byte $(p.pos): $msg"))

_json_parse(text::AbstractString) = _json_value!(_JsonCursor(Vector{UInt8}(String(text)), 1))

function _json_skip_ws!(p)
    while !_json_at_end(p)
        b = p.data[p.pos]
        (b == 0x20 || b == 0x09 || b == 0x0a || b == 0x0d) || return
        p.pos += 1
    end
end

function _json_value!(p)
    _json_skip_ws!(p)
    _json_at_end(p) && _json_fail(p, "unexpected end of input")
    b = p.data[p.pos]
    if b == UInt8('{')
        return _json_object!(p)
    elseif b == UInt8('[')
        return _json_array!(p)
    elseif b == UInt8('"')
        return _json_string!(p)
    elseif b == UInt8('t')
        _json_literal!(p, "true")
        return true
    elseif b == UInt8('f')
        _json_literal!(p, "false")
        return false
    elseif b == UInt8('n')
        _json_literal!(p, "null")
        return nothing
    end
    return _json_number!(p)
end

function _json_literal!(p, word::AbstractString)
    for c in codeunits(word)
        (_json_at_end(p) || p.data[p.pos] != c) && _json_fail(p, "expected '$word'")
        p.pos += 1
    end
end

function _json_object!(p)
    p.pos += 1  # consume '{'
    obj = Dict{String,Any}()
    _json_skip_ws!(p)
    if !_json_at_end(p) && p.data[p.pos] == UInt8('}')
        p.pos += 1
        return obj
    end
    while true
        _json_skip_ws!(p)
        (_json_at_end(p) || p.data[p.pos] != UInt8('"')) && _json_fail(p, "expected an object key")
        key = _json_string!(p)
        _json_skip_ws!(p)
        (_json_at_end(p) || p.data[p.pos] != UInt8(':')) && _json_fail(p, "expected ':' after an object key")
        p.pos += 1
        obj[key] = _json_value!(p)
        _json_skip_ws!(p)
        _json_at_end(p) && _json_fail(p, "unterminated object")
        b = p.data[p.pos]
        p.pos += 1
        if b == UInt8(',')
            continue
        elseif b == UInt8('}')
            return obj
        else
            _json_fail(p, "expected ',' or '}' in an object")
        end
    end
end

function _json_array!(p)
    p.pos += 1  # consume '['
    arr = Any[]
    _json_skip_ws!(p)
    if !_json_at_end(p) && p.data[p.pos] == UInt8(']')
        p.pos += 1
        return arr
    end
    while true
        push!(arr, _json_value!(p))
        _json_skip_ws!(p)
        _json_at_end(p) && _json_fail(p, "unterminated array")
        b = p.data[p.pos]
        p.pos += 1
        if b == UInt8(',')
            continue
        elseif b == UInt8(']')
            return arr
        else
            _json_fail(p, "expected ',' or ']' in an array")
        end
    end
end

function _json_string!(p)
    p.pos += 1  # consume opening quote
    buf = UInt8[]
    while !_json_at_end(p)
        b = p.data[p.pos]
        if b == UInt8('"')
            p.pos += 1
            return String(buf)
        elseif b == UInt8('\\')
            p.pos += 1
            _json_at_end(p) && _json_fail(p, "unterminated escape sequence")
            esc = p.data[p.pos]
            p.pos += 1
            if esc == UInt8('u')
                append!(buf, Vector{UInt8}(string(Char(_json_unicode!(p)))))
            else
                decoded = get(_JSON_ESCAPES, esc, nothing)
                decoded === nothing && _json_fail(p, "invalid escape sequence")
                push!(buf, decoded)
            end
        else
            push!(buf, b)
            p.pos += 1
        end
    end
    _json_fail(p, "unterminated string")
end

function _json_hex4(p)::UInt16
    value = 0x0000
    for _ in 1:4
        _json_at_end(p) && _json_fail(p, "truncated unicode escape")
        d = tryparse(UInt8, string(Char(p.data[p.pos])); base=16)
        d === nothing && _json_fail(p, "invalid hex digit in unicode escape")
        value = (value << 4) | d
        p.pos += 1
    end
    return value
end

function _json_unicode!(p)::UInt32
    cp = UInt32(_json_hex4(p))
    if 0xd800 <= cp <= 0xdbff
        # High surrogate: a "\\uXXXX" low surrogate must immediately follow.
        if p.pos + 1 <= length(p.data) && p.data[p.pos] == UInt8('\\') && p.data[p.pos + 1] == UInt8('u')
            p.pos += 2
            lo = UInt32(_json_hex4(p))
            (0xdc00 <= lo <= 0xdfff) || _json_fail(p, "invalid low surrogate")
            return 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00)
        end
        _json_fail(p, "lone high surrogate")
    end
    return cp
end

function _json_number!(p)
    start = p.pos
    while !_json_at_end(p)
        b = p.data[p.pos]
        if (UInt8('0') <= b <= UInt8('9')) || b == UInt8('-') || b == UInt8('+') ||
           b == UInt8('.') || b == UInt8('e') || b == UInt8('E')
            p.pos += 1
        else
            break
        end
    end
    p.pos == start && _json_fail(p, "expected a JSON value")
    s = String(p.data[start:p.pos - 1])
    int_val = tryparse(Int64, s)
    int_val !== nothing && return int_val
    float_val = tryparse(Float64, s)
    (float_val === nothing) && _json_fail(p, "malformed number '$s'")
    return float_val
end

include("documents.jl")

# `run` accepts `Argument`s or plain "key=value" strings (the kcl `-D`
# spelling) for its `args` keyword, and `ExternalPkg`s or "name=path" strings
# (`-E`) for `external_pkgs`.
_to_arguments(list) = _from_specs(Argument, list)
_to_external_pkgs(list) = _from_specs(ExternalPkg, list)

_from_specs(::Type{T}, spec::AbstractString) where {T} = _from_specs(T, [spec])
function _from_specs(::Type{T}, list)::Vector{T} where {T}
    out = T[]
    for item in list
        if item isa AbstractString
            eq = findfirst('=', item)
            (eq === nothing || eq == 1) && continue  # the Go guard: Index(kv, "=") > 0
            push!(out, T(item[1:prevind(item, eq)], item[eq + 1:end]))
        else
            push!(out, item)
        end
    end
    return out
end

_file_list(files::AbstractString) = [String(files)]
_file_list(files::AbstractVector{<:AbstractString}) = String.(files)
_file_list(::Nothing) = String[]

# Load the `kcl.yaml` files of the `settings` keyword. The runtime parses and
# merges them, resolves their relative `files` entries against `work_dir` and
# renders the `kcl_options` values as KCL literals.
function _load_settings(files::Vector{String}, work_dir::AbstractString)
    isempty(files) && return CliConfig(), Argument[]
    loaded = load_settings_files(LoadSettingsFilesArgs(
        work_dir=isempty(work_dir) ? "." : String(work_dir), files=files))
    config = something(loaded.kcl_cli_configs, CliConfig())
    return config, Argument[Argument(kv.key, kv.value) for kv in loaded.kcl_options]
end

# Turn the `logger` keyword into a function taking the log text.
_log_sink(::Nothing) = text -> nothing
_log_sink(io::IO) = text -> print(io, text)
function _log_sink(logger)
    applicable(logger, "") || throw(ArgumentError(
        "KclLib.run: `logger` must be an IO or callable with a String, got $(typeof(logger))"))
    return logger
end

"""
    run(; code=nothing, files=nothing, settings=nothing, logger=nothing, kwargs...) -> KCLResult

Evaluate KCL from in-memory `code` and/or `files` and return a
[`KCLResult`](@ref). Convenience keywords `code` and `files` append to the
lower-level `k_code_list` / `k_filename_list`; the remaining keywords mirror
the `ExecProgramArgs` fields (`args`, `overrides`, `path_selector`,
`sort_keys`, `disable_none`, `show_hidden`, `include_schema_type_path`,
`work_dir`, `format`, `error_format`, `strict_range_check`, `compile_only`,
`fast_eval`, `verbose`, `debug`, `external_pkgs`, `sourcemap_output`, ...).
`args` and `external_pkgs` also take `"name=value"` strings.

- `settings` is the path of a `kcl.yaml` settings file, or a list of them, to
  use as the base of the run (kcl-go's `WithSettings`). The other keywords add
  to the file's lists (`files`, `overrides`, `path_selector`, `kcl_options`)
  and replace its other values, so `disable_none=false` turns the file's
  `disable_none: true` back off. Its relative `files` entries resolve against
  `work_dir`, which defaults to the current directory. The runtime reads `code`
  as the content of the first input file, in place of the file's first entry.
- `logger` receives the output of the run's `print()` calls (kcl-go's
  `WithLogger`): an `IO` is written to, anything else is called with the text.
  It is also called when the run fails, before the error is raised, and not at
  all when there is no output.
- `sourcemap_output` requests a source map, see [`sourcemap`](@ref). The
  runtime records the path as the map's `file` entry and writes no file.

Raises [`KclError`](@ref) when the runtime reports an error — unlike
kcl-go's `kcl.Run`, no error value is returned.

`run` is deliberately **not exported**: `Base.run` already owns the name and
`using KclLib` would leave every reference ambiguous. Call it qualified as
`KclLib.run(...)` or bring it in explicitly with `import KclLib: run`.

```julia
KclLib.run(code="a = 1")
KclLib.run(files=["main.k", "base.k"], overrides=["replicas=3"])
KclLib.run(code="env = option(\\"env\\")", args=["env=prod"])
KclLib.run(settings="kcl.yaml", disable_none=false, logger=stderr)
```
"""
function run(; code::Union{AbstractString,Nothing}=nothing,
               files::Union{AbstractString,AbstractVector{<:AbstractString},Nothing}=nothing,
               settings::Union{AbstractString,AbstractVector{<:AbstractString},Nothing}=nothing,
               k_filename_list::AbstractVector{<:AbstractString}=String[],
               k_code_list::AbstractVector{<:AbstractString}=String[],
               args=Argument[],
               overrides::AbstractVector{<:AbstractString}=String[],
               path_selector::AbstractVector{<:AbstractString}=String[],
               work_dir::AbstractString="",
               format::AbstractString="",
               error_format::AbstractString="",
               sort_keys::Union{Bool,Nothing}=nothing,
               disable_none::Union{Bool,Nothing}=nothing,
               show_hidden::Union{Bool,Nothing}=nothing,
               include_schema_type_path::Union{Bool,Nothing}=nothing,
               disable_yaml_result::Bool=false,
               strict_range_check::Union{Bool,Nothing}=nothing,
               compile_only::Bool=false,
               fast_eval::Union{Bool,Nothing}=nothing,
               print_override_ast::Bool=false,
               verbose::Union{Integer,Nothing}=nothing,
               debug::Union{Integer,Nothing}=nothing,
               external_pkgs=ExternalPkg[],
               sourcemap_output::AbstractString="",
               logger=nothing)::KCLResult
    sink = _log_sink(logger)  # checked before the run
    config, options = _load_settings(_file_list(settings), work_dir)
    filenames = String[config.files; _file_list(files); k_filename_list]
    codes = String[]
    code !== nothing && push!(codes, String(code))
    append!(codes, String.(k_code_list))
    isempty(filenames) && isempty(codes) && throw(ArgumentError(
        "KclLib.run: at least one of `code` or `files` must be provided" *
        (settings === nothing ? "" : ", as the settings files list no input files")))
    result = exec_program(ExecProgramArgs(
        work_dir=String(work_dir),
        k_filename_list=filenames,
        k_code_list=codes,
        args=Argument[options; _to_arguments(args)],
        overrides=String[config.overrides; overrides],
        path_selector=String[config.path_selector; path_selector],
        sort_keys=something(sort_keys, config.sort_keys),
        disable_none=something(disable_none, config.disable_none),
        show_hidden=something(show_hidden, config.show_hidden),
        include_schema_type_path=something(include_schema_type_path, config.include_schema_type_path),
        disable_yaml_result=disable_yaml_result,
        strict_range_check=something(strict_range_check, config.strict_range_check),
        compile_only=compile_only,
        fast_eval=something(fast_eval, config.fast_eval),
        print_override_ast=print_override_ast,
        verbose=Int32(something(verbose, config.verbose)),
        debug=Int32(something(debug, config.debug)),
        external_pkgs=_to_external_pkgs(external_pkgs),
        error_format=String(error_format),
        format=String(isempty(format) ? config.output : format),
        sourcemap_output=String(sourcemap_output),
    ))
    # As in kcl-go, the log goes out first, so a failed run keeps its output.
    isempty(result.log_message) || sink(result.log_message)
    isempty(result.err_message) || throw(KclError(result.err_message))
    return KCLResult(result)
end

"""
    run_files(files; kwargs...) -> KCLResult

Multi-file variant of [`run`](@ref): `run_files(files; kwargs...)` is
`run(; files=files, kwargs...)`. Not exported, like the rest of the
`run` family: call it as `KclLib.run_files(...)` or
`import KclLib: run_files`.
"""
run_files(files::Union{AbstractString,AbstractVector{<:AbstractString}}; kwargs...) =
    run(; files=files, kwargs...)

"""
    must_run(; kwargs...) -> KCLResult
    must_run(files; kwargs...) -> KCLResult

Like [`run`](@ref), additionally accepting the file list positionally
(mirroring kcl-go's `kcl.MustRun(path)`). Since Julia's `run` already raises
[`KclError`](@ref) on failure instead of returning an error value, this is
purely API parity. Not exported: call it as `KclLib.must_run(...)` or
`import KclLib: must_run`.
"""
must_run(; kwargs...) = run(; kwargs...)
must_run(files::Union{AbstractString,AbstractVector{<:AbstractString}}; kwargs...) =
    run_files(files; kwargs...)

"""
    validate_code(data::AbstractString, code::AbstractString; format="json", schema="",
                  attribute_name="", external_pkgs=ExternalPkg[]) -> Bool

Convenience wrapper around `validate_code(::ValidateCodeArgs)`: validate
`data` against the schema given as a `code` string, entirely in memory.
Returns `true` when the runtime reports success; when it returns `false`,
the detailed message is available from the raw wrapper.

The keywords are the fields of kcl-go's `ValidateOptions`:

- `format`: the format of the data, `"json"` or `"yaml"`.
- `schema`: the schema to check against, by default the first one in `code`.
- `attribute_name`: the name of the attribute the runtime assigns the data to
  in the program it generates. A name that `code` already defines fails.
- `external_pkgs`: the packages `code` imports, as `ExternalPkg`s or
  `"name=path"` strings.
"""
function validate_code(data::AbstractString, code::AbstractString;
                       format::AbstractString="json",
                       schema::AbstractString="",
                       attribute_name::AbstractString="",
                       external_pkgs=ExternalPkg[])::Bool
    result = validate_code(ValidateCodeArgs(
        data=String(data), code=String(code), format=String(format), schema=String(schema),
        attribute_name=String(attribute_name), external_pkgs=_to_external_pkgs(external_pkgs)))
    return result.success
end

"""
    validate_file(data_file::AbstractString, schema_file::AbstractString; format="", schema="",
                  attribute_name="", external_pkgs=ExternalPkg[]) -> Bool

Validate a JSON or YAML file against a KCL file, like kcl-go's `Validate`. The
runtime reads both, so the relative imports of `schema_file` resolve, and so do
the other files of its `kcl.mod` package.

The result and the keywords are those of [`validate_code`](@ref), except that
`format` defaults to `"json"` for a `.json` file and to `"yaml"` for any other.
Raises [`KclError`](@ref) when a file does not exist.

```julia
validate_file("app.yaml", "schemas/app.k"; schema="App")
```
"""
function validate_file(data_file::AbstractString, schema_file::AbstractString;
                       format::AbstractString="",
                       schema::AbstractString="",
                       attribute_name::AbstractString="",
                       external_pkgs=ExternalPkg[])::Bool
    # The runtime reports these as a failed validation, which `false` could
    # not tell apart from invalid data.
    isfile(data_file) || throw(KclError("cannot find the data file $data_file"))
    isfile(schema_file) || throw(KclError("cannot find the schema file $schema_file"))
    if isempty(format)
        format = lowercase(splitext(data_file)[2]) == ".json" ? "json" : "yaml"
    end
    result = validate_code(ValidateCodeArgs(
        datafile=String(data_file), file=String(schema_file), format=String(format),
        schema=String(schema), attribute_name=String(attribute_name),
        external_pkgs=_to_external_pkgs(external_pkgs)))
    return result.success
end

# ---------------------------------------------------------------------------
# Typed AST. `ast.jl` sits on top of `parse_file` / `parse_program` and the
# internal JSON reader above, so it is included last.
# ---------------------------------------------------------------------------

include("ast.jl")

export call, KclError,
    ping, get_version, parse_program, parse_file, load_package, list_options,
    list_variables, exec_program, override_file, get_schema_type_mapping,
    get_schema_type_mapping_under_path, format_code, format_path, lint_path,
    validate_code, load_settings_files, rename, rename_code, test,
    format_test_report, update_dependencies,
    generate_toml, generate_kcl, generate_openapi, generate_proto, generate_rust,
    generate_python, generate_go, generate_java, generate_typescript,
    generate_doc,
    list_method,
    register_plugin, plugin_registered, disable_plugins, has_plugins,
    PluginMethod,
    KCLResult, KCLDocument, documents, yaml_string, json_string, to_dict,
    log_message, sourcemap, validate_file

# Typed AST (src/ast.jl). Every struct and abstract type is exported - callers
# dispatch with `isa` / `node_type`, so the variant names are the API. The
# `*_from_wire` decoders stay unexported: callers go through `parse_module` /
# `parse_program_ast` rather than poking at the wire format directly.
#
# The names follow the Java binding's vocabulary (`Compare`, `ListComp`,
# `SchemaConfig`, `Decorator`, ...), which is the one the cross-binding
# checkers and docs key on. `KclModule` is the one exception that is exported
# as well, kept as an alias so the pre-rename name still resolves.
export parse_module, parse_program_ast, node_type,
    Pos, Node, Comment,
    AstType, AnyType, BasicType, NamedType, ListType, DictType,
    UnionType, LiteralType, FunctionType, UnknownType,
    Identifier, MemberOrIndex, Member, Index, Target, Keyword, Arguments,
    ConfigEntry, Decorator, SchemaConfig, SchemaIndexSignature,
    KclExpr, TargetExpr, IdentifierExpr, UnaryExpr, BinaryExpr, IfExpr,
    SelectorExpr, CallExpr, ParenExpr, QuantExpr, ListExpr, ListIfItemExpr,
    CompClause, ListComp, StarredExpr, DictComp, ConfigIfEntryExpr,
    SchemaExpr, ConfigExpr, CheckExpr, LambdaExpr, Subscript, KeywordExpr,
    ArgumentsExpr, Compare, NumberLit, StringLit,
    NameConstantLit, JoinedString, FormattedValue, MissingExpr,
    UnknownExpr,
    KclStmt, TypeAliasStmt, ExprStmt, UnificationStmt, AssignStmt, AugAssignStmt,
    AssertStmt, IfStmt, ImportStmt, SchemaAttr, SchemaStmt, RuleStmt, UnknownStmt,
    Module, KclModule

end # module KclLib
