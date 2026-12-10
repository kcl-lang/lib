"""High-level Python SDK facade mirroring ``kcl-lang.io/kcl-go``'s public API.

The thin ``kcl_lib.api.service.API`` class only exposes protobuf-shaped RPC
wrappers that force callers to construct ``ExecProgramArgs`` and decode
``yaml_result`` strings by hand. This module sits on top of that layer and
provides the same ergonomic surface as the Go SDK:

* top-level entry points :func:`run`, :func:`run_files`, :func:`must_run`
* functional options via ``with_*`` factories
* convenience wrappers (:func:`format_code`, :func:`format_path`,
  :func:`lint_path`, :func:`validate`, :func:`validate_code`,
  :func:`test`, :func:`get_full_schema_type_mapping_under_path`, ...)
* :class:`KCLResult` / :class:`KCLResultList` helpers that parse YAML,
  support dotted-key ``get`` access and ``to_dict`` conversion.

It is a pure-Python layer that does **not** modify :class:`API` or the
underlying pyo3 runtime; the only existing third-party dependency is
``protobuf`` (already declared in ``pyproject.toml``).
"""

from __future__ import annotations

import errno
import json as _json
import math
import os
import pathlib
import re
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional, Sequence, Tuple, Union

from .api.service import API
from .api.spec_pb2 import (
    Argument,
    ExecProgramArgs,
    ExecProgramResult,
    ExternalPkg,
    FormatCodeArgs,
    FormatPathArgs,
    FormatTestReportArgs,
    FormatTestReportResult,
    GenerateDocArgs,
    GenerateDocResult,
    GenerateKclArgs,
    GenerateKclResult,
    GenerateOpenAPIArgs,
    GenerateOpenAPIResult,
    GenerateProtoArgs,
    GenerateProtoResult,
    GenerateTomlArgs,
    GenerateTomlResult,
    GenerateRustArgs,
    GenerateRustResult,
    GeneratePythonArgs,
    GeneratePythonResult,
    GenerateGoArgs,
    GenerateGoResult,
    GenerateJavaArgs,
    GenerateJavaResult,
    GenerateTypeScriptArgs,
    GenerateTypeScriptResult,
    GetSchemaTypeMappingArgs,
    GetVersionArgs,
    GetVersionResult,
    KclType,
    LintPathArgs,
    ListVariablesArgs,
    LoadPackageArgs,
    LoadPackageResult,
    LoadSettingsFilesArgs,
    LoadSettingsFilesResult,
    ListOptionsResult,
    OverrideFileArgs,
    ParseProgramArgs,
    ParseProgramResult,
    PingArgs,
    RenameArgs,
    RenameCodeArgs,
    RenameCodeResult,
    RenameResult,
    SchemaTypes,
    TestArgs,
    TestResult,
    UpdateDependenciesArgs,
    UpdateDependenciesResult,
    ValidateCodeArgs,
    ValidateCodeResult,
)
from . import plugin as _plugin

__all__ = [
    "KCLResult",
    "KCLResultList",
    "Option",
    "TestOptions",
    "ValidateOptions",
    "with_code",
    "with_k_filenames",
    "with_options",
    "with_overrides",
    "with_selectors",
    "with_settings",
    "with_work_dir",
    "with_external_pkgs",
    "with_external_pkg_name_and_path",
    "with_disable_none",
    "with_sort_keys",
    "with_output_format",
    "with_include_schema_type_path",
    "with_full_type_path",
    "with_show_hidden",
    "with_strict_range_check",
    "with_fast_eval",
    "with_print_overrides_ast",
    "with_verbose",
    "with_debug",
    "with_error_format",
    "with_sourcemap_output",
    "with_logger",
    "with_plugin_agent",
    "run",
    "run_files",
    "must_run",
    "format_code",
    "format_path",
    "format_test_report",
    "generate_doc",
    "generate_kcl",
    "generate_openapi",
    "generate_proto",
    "generate_toml",
    "generate_rust",
    "generate_python",
    "generate_go",
    "generate_java",
    "generate_typescript",
    "lint_path",
    "override_file",
    "validate_code",
    "validate",
    "test",
    "get_schema_type",
    "get_full_schema_type",
    "get_full_schema_type_mapping",
    "get_full_schema_type_mapping_under_path",
    "list_dep_files",
    "list_upstream_files",
    "list_downstream_files",
    "get_version",
    "ping",
    "parse_program",
    "load_package",
    "list_variables",
    "list_options",
    "update_dependencies",
    "rename",
    "rename_code",
    "load_settings_files",
]


# ---------------------------------------------------------------------------
# Internal options plumbing
# ---------------------------------------------------------------------------


@dataclass
class ExecProgramOptions:
    """Mutable bag of options used to build ``ExecProgramArgs``.

    Mirrors the union of fields that the Go SDK's ``Option`` struct can
    populate. The dataclass is private; users build options via the
    ``with_*`` factories below.
    """

    work_dir: Optional[str] = None
    k_filename_list: List[str] = field(default_factory=list)
    k_code_list: List[str] = field(default_factory=list)
    # kcl -D key=value options (mirrors kcl-go's ``WithOptions``); each entry
    # is an ``Argument{name, value}`` pair materialised from "key=value".
    args: List[Argument] = field(default_factory=list)
    overrides: List[str] = field(default_factory=list)
    selectors: List[str] = field(default_factory=list)
    external_pkgs: List[ExternalPkg] = field(default_factory=list)
    disable_none: Optional[bool] = None
    sort_keys: Optional[bool] = None
    show_hidden: Optional[bool] = None
    include_schema_type_path: Optional[bool] = None
    # Keep the full package path in ``_type`` values (mirrors kcl-go's
    # ``WithFullTypePath``). Not a proto field: it turns
    # ``include_schema_type_path`` on and skips the ``_type`` rewrite in
    # :func:`_exec`.
    full_type_path: Optional[bool] = None
    strict_range_check: Optional[bool] = None
    fast_eval: Optional[bool] = None
    print_override_ast: Optional[bool] = None
    verbose: Optional[int] = None
    debug: Optional[int] = None
    # Diagnostic output format (``--error_format``): one of "pretty"
    # (default), "short", "arcanist" or "sarif".
    error_format: Optional[str] = None
    # Requested Source Map v3 output path (``--sourcemap``). ``None`` leaves
    # the proto's optional ``sourcemap_output`` unset.
    sourcemap_output: Optional[str] = None
    # Output format selector ("json", "yaml"). Not a real proto field in
    # the Python ``ExecProgramArgs``; stored here so result helpers can
    # pick the right representation. When ``output_format == "json"`` we
    # also set ``disable_yaml_result`` so the Rust runtime emits JSON.
    output_format: Optional[str] = None
    # Settings file path. The Python ``ExecProgramArgs`` does not yet
    # expose ``settings_file``; stored for future use and exposed via
    # :func:`load_settings_files`.
    settings_file: Optional[str] = None
    # File-like sink (anything with a ``write(str)`` method) that receives
    # the runtime's ``log_message`` output, e.g. what ``print()`` emitted.
    logger: Any = None
    # Integer handle for the plugin agent pointer.
    plugin_agent: Optional[int] = None


class Option:
    """Base class for functional options (mirrors kcl-go's ``Option``).

    Each ``with_*`` factory returns an :class:`Option` whose ``__call__``
    mutates an :class:`ExecProgramOptions` instance in place. This keeps
    the construction style identical to kcl-go:

    .. code-block:: python

        run(path, with_overrides(["name=\\"bob\\""]), with_disable_none(True))
    """

    def __call__(self, opts: ExecProgramOptions) -> None:
        raise NotImplementedError


def _apply(opts: ExecProgramOptions, options: Sequence[Option]) -> None:
    """Apply each :class:`Option` to ``opts`` in order."""
    for opt in options:
        opt(opts)


def _apply_settings(args: ExecProgramArgs, settings_file: str) -> None:
    """Populate ``args`` from a ``kcl.yaml`` settings file.

    Mirrors kcl-go's :func:`settings.SettingsFile.To_ExecProgramArgs`. Only
    fields that the caller has not already set are populated, so user
    ``with_*`` options naturally take precedence over file defaults.
    """
    try:
        text = pathlib.Path(settings_file).read_text(encoding="utf-8")
    except OSError:
        return
    parsed = _load_yaml(text)
    if not isinstance(parsed, dict):
        return
    config = parsed.get("kcl_cli_configs") or {}
    if not isinstance(config, dict):
        config = {}

    work_dir = args.work_dir or "."

    # ``file`` / ``files`` → k_filename_list (with ${PWD} substitution).
    files: List[str] = []
    for key in ("file", "files"):
        vals = config.get(key) or []
        if isinstance(vals, list):
            files.extend(str(v) for v in vals if v)
    for s in files:
        s = s.replace("${PWD}", work_dir)
        if s.startswith("."):
            args.k_filename_list.append(str(pathlib.Path(work_dir) / s))
        elif not s.startswith("${") and not pathlib.PurePath(s).is_absolute():
            args.k_filename_list.append(str(pathlib.Path(work_dir) / s))
        else:
            args.k_filename_list.append(s)

    # ``output`` → ``format`` (yaml / json).
    output = config.get("output")
    if output:
        args.format = str(output)

    # ``overrides`` and ``path_selector``.
    overrides = config.get("overrides")
    if isinstance(overrides, list):
        for o in overrides:
            if o:
                args.overrides.append(str(o))
    selector = config.get("path_selector")
    if isinstance(selector, list):
        for p in selector:
            if p:
                args.path_selector.append(str(p))

    # Booleans.
    if config.get("strict_range_check"):
        args.strict_range_check = True
    if config.get("disable_none"):
        args.disable_none = True
    if config.get("sort_keys"):
        args.sort_keys = True
    if config.get("show_hidden"):
        args.show_hidden = True
    if config.get("include_schema_type_path"):
        args.include_schema_type_path = True

    # ``verbose`` (int) and ``debug`` (bool → 0/1).
    verbose = config.get("verbose")
    if verbose is not None:
        try:
            args.verbose = int(verbose)
        except (TypeError, ValueError):
            pass
    if config.get("debug"):
        args.debug = 1

    # ``package_maps`` → ``external_pkgs``.
    pkg_maps = config.get("package_maps") or {}
    if isinstance(pkg_maps, dict):
        for name, path in pkg_maps.items():
            pkg = args.external_pkgs.add()
            pkg.pkg_name = str(name)
            pkg.pkg_path = str(path)

    # ``kcl_options`` is a list of ``{key, value}`` → ``args`` (Argument list).
    options = parsed.get("kcl_options")
    if isinstance(options, list):
        for opt in options:
            if not isinstance(opt, dict):
                continue
            key = opt.get("key")
            if key is None:
                continue
            value = opt.get("value")
            arg = args.args.add()
            arg.name = str(key)
            if value is None:
                arg.value = ""
            elif isinstance(value, (dict, list)):
                arg.value = _json.dumps(value)
            else:
                arg.value = str(value)


def _to_args(opts: ExecProgramOptions) -> Tuple[ExecProgramArgs, str]:
    """Materialise :class:`ExecProgramOptions` into an ``ExecProgramArgs`` proto.

    Returns the ``(args, output_format)`` tuple so the caller can pick the
    right document representation in :func:`_wrap_response` without having
    to smuggle state through the proto.

    When ``opts.settings_file`` is set, the file is parsed and used as the
    base set of fields. Anything the caller explicitly populated via the
    ``with_*`` options overrides the file defaults — matching kcl-go's
    layered ``Option``/``SettingsFile`` semantics.
    """
    args = ExecProgramArgs()

    # 1. Pull defaults from the settings file (if any).
    if opts.settings_file:
        _apply_settings(args, opts.settings_file)

    # 2. Overlay fields the caller explicitly provided.
    if opts.work_dir:
        args.work_dir = opts.work_dir
    if opts.k_filename_list:
        del args.k_filename_list[:]
        args.k_filename_list.extend(opts.k_filename_list)
    if opts.k_code_list:
        del args.k_code_list[:]
        args.k_code_list.extend(opts.k_code_list)
    if opts.args:
        del args.args[:]
        args.args.extend(opts.args)
    if opts.overrides:
        del args.overrides[:]
        args.overrides.extend(opts.overrides)
    if opts.selectors:
        del args.path_selector[:]
        args.path_selector.extend(opts.selectors)
    if opts.external_pkgs:
        del args.external_pkgs[:]
        args.external_pkgs.extend(opts.external_pkgs)
    if opts.disable_none is not None:
        args.disable_none = opts.disable_none
    if opts.sort_keys is not None:
        args.sort_keys = opts.sort_keys
    if opts.show_hidden is not None:
        args.show_hidden = opts.show_hidden
    if opts.include_schema_type_path is not None:
        args.include_schema_type_path = opts.include_schema_type_path
    if opts.full_type_path:
        # Like kcl-go's ``WithFullTypePath``, asking for the full paths also
        # turns the schema type paths on.
        args.include_schema_type_path = True
    if opts.strict_range_check is not None:
        args.strict_range_check = opts.strict_range_check
    if opts.fast_eval is not None:
        args.fast_eval = opts.fast_eval
    if opts.print_override_ast is not None:
        args.print_override_ast = opts.print_override_ast
    if opts.verbose is not None:
        args.verbose = opts.verbose
    if opts.debug is not None:
        args.debug = opts.debug
    if opts.error_format:
        args.error_format = opts.error_format
    if opts.sourcemap_output is not None:
        args.sourcemap_output = opts.sourcemap_output

    output_format = opts.output_format or "yaml"
    if opts.output_format:
        # Forward the user's requested format directly via the proto; the
        # runtime uses ``format`` to decide whether to populate ``yaml_result``,
        # ``json_result``, or both. No more ``disable_yaml_result`` proxy.
        args.format = opts.output_format
    return args, output_format


# ---------------------------------------------------------------------------
# ``with_*`` option factories
# ---------------------------------------------------------------------------


class _Code(Option):
    def __init__(self, code: Union[bytes, bytearray, str]) -> None:
        if isinstance(code, (bytes, bytearray)):
            self.code = bytes(code).decode("utf-8")
        else:
            self.code = code

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.k_code_list.append(self.code)


def with_code(code: Union[bytes, bytearray, str]) -> Option:
    """Append an in-memory KCL source ``code`` to the program."""
    return _Code(code)


class _KFilenames(Option):
    def __init__(self, paths: Sequence[str]) -> None:
        self.paths = list(paths)

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.k_filename_list.extend(self.paths)


def with_k_filenames(paths: Sequence[str]) -> Option:
    """Append a list of file paths to ``k_filename_list``."""
    return _KFilenames(paths)


class _Overrides(Option):
    def __init__(self, specs: Sequence[str]) -> None:
        self.specs = list(specs)

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.overrides.extend(self.specs)


def with_overrides(specs: Sequence[str]) -> Option:
    """Set override specs (``-O`` equivalent)."""
    return _Overrides(specs)


class _Options(Option):
    """kcl -D key=value options, parsed into ``Argument`` entries.

    Mirrors kcl-go's ``WithOptions``: each ``"key=value"`` string becomes
    one ``Argument{name, value}`` appended to ``ExecProgramArgs.args``.
    Entries without an ``=`` separator (or with an empty key) are skipped,
    matching the Go implementation's ``strings.Index(kv, "=") > 0`` guard.
    """

    def __init__(self, specs: Sequence[str]) -> None:
        self.args: List[Argument] = []
        for kv in specs:
            name, sep, value = str(kv).partition("=")
            if sep and name:
                self.args.append(Argument(name=name, value=value))

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.args.extend(self.args)


def with_options(specs: Sequence[str]) -> Option:
    """Set CLI-style ``option("key")`` values (``-D key=value`` equivalent).

    Accepts a list of ``"key=value"`` strings, e.g.
    ``with_options(["env=prod", "replicas=3"])``.
    """
    return _Options(specs)


class _Selectors(Option):
    def __init__(self, selectors: Sequence[str]) -> None:
        self.selectors = list(selectors)

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.selectors.extend(self.selectors)


def with_selectors(selectors: Sequence[str]) -> Option:
    """Set path selectors (``-S`` equivalent)."""
    return _Selectors(selectors)


class _Settings(Option):
    def __init__(self, settings: str) -> None:
        self.settings = settings

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.settings_file = self.settings


def with_settings(settings: str) -> Option:
    """Record a ``kcl.yaml`` settings file path."""
    return _Settings(settings)


class _WorkDir(Option):
    def __init__(self, work_dir: str) -> None:
        self.work_dir = work_dir

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.work_dir = self.work_dir


def with_work_dir(work_dir: str) -> Option:
    """Set the working directory for the KCL evaluation."""
    return _WorkDir(work_dir)


class _ExternalPkgs(Option):
    def __init__(self, pkgs: Sequence[ExternalPkg]) -> None:
        self.pkgs = list(pkgs)

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.external_pkgs.extend(self.pkgs)


def with_external_pkgs(pkgs: Sequence[ExternalPkg]) -> Option:
    """Attach pre-resolved external KCL packages."""
    return _ExternalPkgs(pkgs)


def with_external_pkg_name_and_path(name: str, path: str) -> Option:
    """Attach one external KCL package by name and path (``-E name=path``).

    Shorthand for ``with_external_pkgs([ExternalPkg(pkg_name=name,
    pkg_path=path)])``; mirrors kcl-go's ``WithExternalPkgNameAndPath``.
    """
    return _ExternalPkgs([ExternalPkg(pkg_name=name, pkg_path=path)])


class _BoolOption(Option):
    """Toggle a boolean flag on :class:`ExecProgramOptions`.

    Subclasses set ``_field`` to the dataclass attribute they want to
    toggle; this keeps the surface small for the many ``with_*(b: bool)``
    factories.
    """

    _field: str = ""  # populated by subclasses

    def __init__(self, value: bool) -> None:
        self.value = value

    def __call__(self, opts: ExecProgramOptions) -> None:
        setattr(opts, self._field, self.value)


def with_disable_none(b: bool) -> Option:
    """Toggle ``disable_none`` (``-n``)."""
    opt = _BoolOption(b)
    opt._field = "disable_none"
    return opt


def with_sort_keys(b: bool) -> Option:
    """Toggle ``sort_keys`` (``-k``)."""
    opt = _BoolOption(b)
    opt._field = "sort_keys"
    return opt


def with_show_hidden(b: bool) -> Option:
    """Toggle ``show_hidden`` (``-H``)."""
    opt = _BoolOption(b)
    opt._field = "show_hidden"
    return opt


def with_include_schema_type_path(b: bool) -> Option:
    """Add a ``_type`` attribute naming its schema to each schema instance.

    Like kcl-go, the facade shortens every ``_type`` value to the bare
    schema name (``pkg.sub.Model`` -> ``Model``); use
    :func:`with_full_type_path` to keep the full path.
    """
    opt = _BoolOption(b)
    opt._field = "include_schema_type_path"
    return opt


def with_full_type_path(b: bool) -> Option:
    """Keep the full package path in ``_type`` values (``pkg.sub.Model``).

    Without it, the ``_type`` values that
    :func:`with_include_schema_type_path` adds are shortened to the bare
    schema name, the way kcl-go's default result hook does. ``True`` also
    turns ``include_schema_type_path`` on. Mirrors kcl-go's
    ``WithFullTypePath``.
    """
    opt = _BoolOption(b)
    opt._field = "full_type_path"
    return opt


def with_strict_range_check(b: bool) -> Option:
    """Toggle ``strict_range_check`` (``-r``).

    Numeric results are then checked against the 32-bit integer and float
    ranges, and an overflow fails the run.
    """
    opt = _BoolOption(b)
    opt._field = "strict_range_check"
    return opt


def with_fast_eval(b: bool) -> Option:
    """Toggle the runtime's fast evaluation mode (``fast_eval``)."""
    opt = _BoolOption(b)
    opt._field = "fast_eval"
    return opt


def with_print_overrides_ast(b: bool) -> Option:
    """Write ``with_overrides`` changes back to the KCL source files.

    Sets ``print_override_ast``: besides evaluating with the overrides
    applied, the runtime rewrites the overridden files in place. Mirrors
    kcl-go's ``WithPrintOverridesAST``.
    """
    opt = _BoolOption(b)
    opt._field = "print_override_ast"
    return opt


class _IntOption(Option):
    """Set an integer field on :class:`ExecProgramOptions`.

    The integer counterpart of :class:`_BoolOption`: the factories below
    set ``_field`` to the dataclass attribute to assign.
    """

    _field: str = ""  # populated by the factories

    def __init__(self, value: int) -> None:
        self.value = int(value)

    def __call__(self, opts: ExecProgramOptions) -> None:
        setattr(opts, self._field, self.value)


def with_verbose(level: int) -> Option:
    """Set the runtime's verbose level (``-v``)."""
    opt = _IntOption(level)
    opt._field = "verbose"
    return opt


def with_debug(level: int) -> Option:
    """Set the runtime's debug level (``-d``); non-zero enables debug mode.

    ``with_debug(True)`` is accepted and stored as level ``1``, the value a
    ``debug: true`` entry in a ``kcl.yaml`` settings file maps to.
    """
    opt = _IntOption(level)
    opt._field = "debug"
    return opt


class _OutputFormat(Option):
    def __init__(self, fmt: str) -> None:
        self.fmt = fmt

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.output_format = self.fmt


def with_output_format(fmt: str) -> Option:
    """Request a specific output format (``"json"`` or ``"yaml"``)."""
    return _OutputFormat(fmt)


class _ErrorFormat(Option):
    def __init__(self, fmt: str) -> None:
        self.fmt = fmt

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.error_format = self.fmt


def with_error_format(fmt: str) -> Option:
    """Set the diagnostic output format (``--error_format``).

    One of ``"pretty"`` (default), ``"short"``, ``"arcanist"`` or
    ``"sarif"``. When set to anything other than ``"pretty"``, the runtime
    mirrors compile/eval errors to stderr in the chosen machine-readable
    format (mirrors kcl-go's ``WithErrorFormat``).
    """
    return _ErrorFormat(fmt)


class _SourcemapOutput(Option):
    def __init__(self, path: str) -> None:
        self.path = path

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.sourcemap_output = self.path


def with_sourcemap_output(path: str) -> Option:
    """Request a Source Map v3 document for the generated YAML (``--sourcemap``).

    The map links each generated YAML line back to the KCL source location
    that produced it; read it from :meth:`KCLResultList.get_sourcemap`.
    ``path`` is recorded as the map's ``file`` entry. Mirrors kcl-go's
    ``WithSourcemapOutput``.
    """
    return _SourcemapOutput(path)


class _Logger(Option):
    def __init__(self, logger: Any) -> None:
        self.logger = logger

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.logger = self.logger


def with_logger(logger: Any) -> Option:
    """Forward the runtime's log output to ``logger``.

    ``logger`` is any file-like object with a ``write(str)`` method (e.g.
    ``sys.stdout`` or an :class:`io.StringIO`). After each run the
    runtime's ``log_message`` — the output of KCL ``print()`` calls — is
    written to it, also when the run fails (mirrors kcl-go's
    ``WithLogger``).
    """
    return _Logger(logger)


class _PluginAgent(Option):
    def __init__(self, addr: int) -> None:
        self.addr = addr

    def __call__(self, opts: ExecProgramOptions) -> None:
        opts.plugin_agent = self.addr


def with_plugin_agent(addr: int) -> Option:
    """Set the plugin agent address used by the runtime."""
    return _PluginAgent(addr)


# ---------------------------------------------------------------------------
# Result helpers
# ---------------------------------------------------------------------------


def _load_yaml(text: str) -> Any:
    """Parse a YAML document using PyYAML if available.

    PyYAML is **not** a declared dependency of ``kcl_lib`` (only
    ``protobuf`` is). The runtime, however, always emits a JSON mirror in
    :attr:`ExecProgramResult.json_result`, so the only time PyYAML is
    genuinely required is when callers request ``to_dict()`` /
    :meth:`KCLResult.get` on a result that lacks ``json_result``. In that
    case we fall back to a tiny pure-stdlib YAML reader that handles the
    subset of YAML KCL emits (mappings, sequences and scalars indented
    with spaces, ``---`` document separators). Anything more exotic
    raises :class:`RuntimeError` with installation instructions.
    """
    try:
        import yaml  # type: ignore
        return yaml.safe_load(text)
    except ImportError:
        return _minimal_yaml_load(text)


def _minimal_yaml_load(text: str) -> Any:
    """Parse the subset of YAML emitted by KCL using only the stdlib."""
    docs: List[Any] = []
    current: List[str] = []
    for line in text.splitlines():
        if line.strip() == "---":
            docs.append(_yaml_block_to_obj("\n".join(current)))
            current = []
        else:
            current.append(line)
    if current:
        docs.append(_yaml_block_to_obj("\n".join(current)))
    if len(docs) == 1:
        return docs[0]
    return docs


def _yaml_block_to_obj(text: str) -> Any:
    """Parse a single YAML document block into Python data."""
    lines = [l for l in text.splitlines() if l.strip()]
    if not lines:
        return None
    if len(lines) == 1 and ":" not in lines[0]:
        return _yaml_scalar(lines[0].strip())
    stack: List[Tuple[int, Any]] = [(-1, {})]
    for line in lines:
        indent = len(line) - len(line.lstrip(" "))
        stripped = line.strip()
        if stripped.startswith("- "):
            value = stripped[2:].strip()
            while stack and stack[-1][0] >= indent:
                stack.pop()
            parent_indent, parent = stack[-1]
            if not isinstance(parent, list):
                parent = []
                stack[-1] = (parent_indent, parent)
                if len(stack) >= 2:
                    grandparent_indent, grandparent = stack[-2]
                    if isinstance(grandparent, dict):
                        keys = list(grandparent.keys())
                        if keys:
                            grandparent[keys[-1]] = parent
                    elif isinstance(grandparent, list):
                        grandparent.append(parent)
                stack.append((indent, parent))
            stack.append((indent + 2, None))
            if ":" in value:
                k, _, v = value.partition(":")
                k = k.strip()
                v = v.strip()
                item: Any = {}
                if v:
                    item[k] = _yaml_scalar(v)
                else:
                    item[k] = None
                parent.append(item)
                stack.append((indent + 2, item))
            else:
                parent.append(_yaml_scalar(value))
                stack.pop()
        elif ":" in stripped:
            key, _, value = stripped.partition(":")
            key = key.strip()
            value = value.strip()
            while stack and stack[-1][0] >= indent:
                stack.pop()
            _, parent = stack[-1]
            if not isinstance(parent, dict):
                raise RuntimeError(
                    "Unrecognised YAML structure; install PyYAML for full "
                    "support: `pip install pyyaml`."
                )
            if value:
                parent[key] = _yaml_scalar(value)
            else:
                parent[key] = None
                stack.append((indent, parent))
                stack.append((indent + 2, parent[key]))
        else:
            raise RuntimeError(
                "Unrecognised YAML line {!r}; install PyYAML for full "
                "support: `pip install pyyaml`.".format(line)
            )
    return stack[0][1]


def _yaml_scalar(value: str) -> Any:
    """Decode a YAML scalar into its most likely Python type."""
    if value.startswith('"') and value.endswith('"'):
        return value[1:-1]
    if value.startswith("'") and value.endswith("'"):
        return value[1:-1]
    if value in ("null", "~", ""):
        return None
    if value == "true":
        return True
    if value == "false":
        return False
    try:
        if value.startswith("0") and value != "0" and not value.startswith("0."):
            raise ValueError
        return int(value)
    except ValueError:
        pass
    try:
        return float(value)
    except ValueError:
        return value


def _shorten_type_paths(value: Any) -> bool:
    """Shorten every ``_type`` value in ``value`` to its last path segment.

    Port of kcl-go's ``typeAttributeHook`` (``pkg.sub.Model`` -> ``Model``),
    applied in place. kcl-go only walks nested mappings; this also walks
    lists, so schema instances inside a list are shortened too (as in the
    C++ and Swift facades). Returns ``True`` when a value changed.
    """
    changed = False
    if isinstance(value, dict):
        for key, item in value.items():
            if key == "_type" and isinstance(item, str):
                short = item.rsplit(".", 1)[-1]
                if short != item:
                    value[key] = short
                    changed = True
            elif _shorten_type_paths(item):
                changed = True
    elif isinstance(value, list):
        for item in value:
            if _shorten_type_paths(item):
                changed = True
    return changed


# Plain YAML scalars that a YAML 1.1 or 1.2 reader would not load as a
# string: they are quoted when emitted.
_YAML_RESERVED_WORDS = frozenset(
    ("null", "true", "false", "yes", "no", "on", "off", "y", "n")
)
# Strings that stay plain: they start with a letter or ``_`` (so they can't
# be read as a number, date or YAML indicator) and hold no ``:`` or ``#``.
_YAML_PLAIN_STR = re.compile(r"[^\W\d][\w ./-]*")


def _yaml_str(text: str) -> str:
    """Render ``text`` as a YAML scalar that reads back as the same string."""
    if (
        _YAML_PLAIN_STR.fullmatch(text)
        and not text.endswith(" ")
        and text.lower() not in _YAML_RESERVED_WORDS
    ):
        return text
    if text.isprintable():
        return "'" + text.replace("'", "''") + "'"
    out = []
    for ch in text:
        if ch in '"\\':
            out.append("\\" + ch)
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\t":
            out.append("\\t")
        elif ch.isprintable():
            out.append(ch)
        elif ord(ch) <= 0xFF:
            out.append(f"\\x{ord(ch):02x}")
        elif ord(ch) <= 0xFFFF:
            out.append(f"\\u{ord(ch):04x}")
        else:
            out.append(f"\\U{ord(ch):08x}")
    return '"' + "".join(out) + '"'


def _yaml_flow_scalar(value: Any) -> str:
    """Render a scalar, an empty mapping or an empty list on one line."""
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        if math.isnan(value):
            return ".nan"
        if math.isinf(value):
            return ".inf" if value > 0 else "-.inf"
        text = repr(value)
        # YAML 1.1 readers (PyYAML) need a ``.`` to load ``1e+20`` as a float.
        if "." not in text and "e" in text:
            text = text.replace("e", ".0e", 1)
        return text
    if isinstance(value, dict):
        return "{}"
    if isinstance(value, list):
        return "[]"
    return _yaml_str(str(value))


def _yaml_lines(value: Any) -> List[str]:
    """Render ``value`` as block YAML lines in the runtime's layout."""
    if isinstance(value, dict) and value:
        lines: List[str] = []
        for key, item in value.items():
            name = _yaml_str(str(key))
            if isinstance(item, dict) and item:
                lines.append(name + ":")
                lines.extend("  " + line for line in _yaml_lines(item))
            elif isinstance(item, list) and item:
                # The runtime does not indent a list under its key.
                lines.append(name + ":")
                lines.extend(_yaml_lines(item))
            else:
                lines.append(name + ": " + _yaml_flow_scalar(item))
        return lines
    if isinstance(value, list) and value:
        lines = []
        for item in value:
            first, *rest = _yaml_lines(item)
            lines.append("- " + first)
            lines.extend("  " + line for line in rest)
        return lines
    return [_yaml_flow_scalar(value)]


def _shorten_document_type_paths(yaml_doc: str, json_doc: str) -> Tuple[str, str]:
    """Apply :func:`_shorten_type_paths` to one ``(yaml, json)`` document.

    A document without a qualified ``_type`` is returned unchanged, so it
    keeps the runtime's rendering. A rewritten document is rendered again
    from its value, and always gets a JSON rendering so
    :meth:`KCLResult.to_dict` does not have to read the new YAML back.
    """
    try:
        value = _json.loads(json_doc) if json_doc else _load_yaml(yaml_doc)
    except Exception:
        # Leave a document we cannot decode as the runtime emitted it;
        # ``KCLResult.to_dict`` reports the problem when it is read.
        return yaml_doc, json_doc
    if not _shorten_type_paths(value):
        return yaml_doc, json_doc
    new_yaml = "\n".join(_yaml_lines(value)) if yaml_doc else ""
    return new_yaml, _json.dumps(value, ensure_ascii=False)


class KCLResult:
    """Wrapper around :class:`ExecProgramResult` for ergonomic access.

    Mirrors kcl-go's :class:`KCLResult` by exposing ``get`` (dotted key),
    ``to_dict`` (raw parsed mapping), ``json_string`` / ``yaml_string``
    helpers and dictionary-style ``__getitem__`` access.
    """

    def __init__(self, raw: ExecProgramResult, output_format: Optional[str] = None) -> None:
        self.raw = raw
        self._output_format = output_format or "yaml"
        self._dict_cache: Optional[dict] = None

    def yaml_string(self) -> str:
        """Return this document's YAML as emitted by the runtime.

        A document whose ``_type`` values were shortened (see
        :func:`with_include_schema_type_path`) is rendered again from its
        value. Empty when the run only produced JSON
        (``with_output_format("json")``).
        """
        return self.raw.yaml_result

    def json_string(self) -> str:
        """Return the JSON representation of this document.

        Prefers the document's line of the runtime-emitted ``json_result``
        stream when present (rendered again when its ``_type`` values were
        shortened) and falls back to converting ``yaml_result`` via
        :func:`json.dumps`.
        """
        if self.raw.json_result:
            return self.raw.json_result
        return _json.dumps(self.to_dict(), indent=2, default=str)

    def to_dict(self) -> dict:
        """Parse the YAML/JSON result into a plain Python ``dict``."""
        if self._dict_cache is not None:
            return self._dict_cache
        value: Any = None
        if self.raw.json_result:
            try:
                value = _json.loads(self.raw.json_result)
            except _json.JSONDecodeError:
                value = None
        if value is None and self.raw.yaml_result:
            loaded = _load_yaml(self.raw.yaml_result)
            if isinstance(loaded, list) and loaded:
                loaded = loaded[0]
            value = loaded
        value = value if isinstance(value, dict) else {}
        self._dict_cache = value
        return value

    def get(self, key: str, target: Any = None) -> Any:
        """Look up ``key`` (dotted path supported) in the parsed dict.

        When ``target`` is supplied, attempts a typed conversion:

        * ``str`` / ``int`` / ``float`` / ``bool`` — coerced in place.
        * ``dict`` / ``list`` — populated when the value has the right shape.
        """
        value: Any = self.to_dict()
        for part in key.split("."):
            if isinstance(value, dict) and part in value:
                value = value[part]
            else:
                return None
        if target is None:
            return value
        return _coerce(value, target)

    def __getitem__(self, key: str) -> Any:
        value = self.get(key)
        if value is None and key not in self.to_dict():
            raise KeyError(key)
        return value

    def __contains__(self, key: str) -> bool:
        return self.get(key) is not None


class KCLResultList:
    """Collection of :class:`KCLResult` items produced by a run."""

    def __init__(
        self,
        results: Sequence[KCLResult],
        raw: Optional[ExecProgramResult] = None,
    ) -> None:
        self._results: List[KCLResult] = list(results)
        # Keep a reference to the underlying proto so callers can fall
        # back to the raw fields (mirrors kcl-go's GetRawJsonResult /
        # GetRawYamlResult).
        self._raw = raw

    def __len__(self) -> int:
        return len(self._results)

    def __iter__(self):
        return iter(self._results)

    def __getitem__(self, index: Union[int, str]) -> KCLResult:
        if isinstance(index, str):
            for r in self._results:
                if index in r:
                    return r
            raise KeyError(index)
        return self._results[index]

    def first(self) -> Optional[KCLResult]:
        return self._results[0] if self._results else None

    def get(self, index: int) -> Optional[KCLResult]:
        if 0 <= index < len(self._results):
            return self._results[index]
        return None

    def to_dict(self) -> dict:
        """Return the first result as a dict (or ``{}`` when empty)."""
        first = self.first()
        return first.to_dict() if first is not None else {}

    def json_string(self) -> str:
        first = self.first()
        return first.json_string() if first is not None else ""

    def yaml_string(self) -> str:
        first = self.first()
        return first.yaml_string() if first is not None else ""

    def get_raw_json_result(self) -> str:
        return self._raw.json_result if self._raw is not None else ""

    def get_raw_yaml_result(self) -> str:
        return self._raw.yaml_result if self._raw is not None else ""

    def get_sourcemap(self) -> str:
        """Return the Source Map v3 JSON document for the generated YAML.

        Empty unless the run was started with :func:`with_sourcemap_output`
        (mirrors kcl-go's ``KCLResultList.GetSourcemap``).
        """
        return self._raw.sourcemap if self._raw is not None else ""


def _coerce(value: Any, target: Any) -> Any:
    """Best-effort conversion of ``value`` into the shape of ``target``."""
    if target is None or value is None:
        return value
    if target is str:
        return value if isinstance(value, str) else str(value)
    if target is int:
        try:
            return int(value)
        except (TypeError, ValueError):
            return None
    if target is float:
        try:
            return float(value)
        except (TypeError, ValueError):
            return None
    if target is bool:
        return bool(value)
    if isinstance(target, list):
        return value if isinstance(value, list) else None
    if isinstance(target, dict):
        return value if isinstance(value, dict) else None
    return value


# ---------------------------------------------------------------------------
# Pairing the YAML documents of a run with its JSON stream
# ---------------------------------------------------------------------------

# The shape of a YAML document, a YAML sequence item or a JSON value.
_MAPPING = "mapping"
_LIST = "list"
_SCALAR = "scalar"

# A quoted mapping key at the start of a line, ``'key':`` or ``"key":``,
# whose ``:`` is followed by a blank or the end of the line.
_YAML_QUOTED_KEY = re.compile(
    r"""(?:'(?:[^']|'')*'|"(?:[^"\\]|\\.)*")[ \t]*:(?:[ \t]|$)"""
)
# The ``:`` that ends an unquoted mapping key: followed by a blank or the
# end of the line.
_YAML_PLAIN_KEY = re.compile(r":(?:[ \t]|$)")
# The first non-blank line of a document.
_YAML_FIRST_LINE = re.compile(r"^[ \t]*\S.*$", re.MULTILINE)


def _yaml_shape(line: str) -> str:
    """Return the shape of the node that starts the runtime-emitted YAML ``line``.

    ``{}``, a ``key:`` line whose key is plain or quoted, or a ``? ``
    complex key (the runtime writes a key that holds a line break, or is
    over 1024 characters long, that way) is a mapping, and ``- ``, a bare
    ``-`` or ``[`` starts a list. Anything else is a scalar: the first line
    of a block string is just its ``|`` or ``>`` header, and a scalar never
    starts with ``? `` or holds an unquoted ``: `` or a trailing ``:``,
    because the runtime quotes such strings (``'? x'``, ``'a: b'``,
    ``'key:'``).
    """
    if line.startswith(("{", "? ")) or line == "?":
        return _MAPPING
    if line == "-" or line.startswith(("- ", "[")):
        return _LIST
    if line.startswith(("'", '"')):
        return _MAPPING if _YAML_QUOTED_KEY.match(line) else _SCALAR
    return _MAPPING if _YAML_PLAIN_KEY.search(line) else _SCALAR


def _json_shape(line: str) -> str:
    """Return the shape of the compact JSON value on ``line``."""
    head = line.lstrip()[:1]
    if head == "{":
        return _MAPPING
    if head == "[":
        return _LIST
    return _SCALAR


def _first_line(document: str) -> str:
    """Return the first non-blank line of ``document``, without a trailing
    ``\\r``, without reading the lines after it."""
    match = _YAML_FIRST_LINE.search(document)
    return match.group(0).rstrip("\r") if match else ""


def _non_blank_lines(document: str) -> List[str]:
    """Return the non-blank lines of ``document``, without a trailing ``\\r``."""
    return [line.rstrip("\r") for line in document.split("\n") if line.strip()]


def _indent_of(line: str) -> int:
    """Return the width of the blanks that start ``line``."""
    return len(line) - len(line.lstrip(" \t"))


def _is_item_at(line: str, indent: int) -> bool:
    """Whether ``line`` holds a block sequence item (``- ...`` or a bare
    ``-``) at column ``indent``."""
    return (
        _indent_of(line) == indent
        and line[indent : indent + 1] == "-"
        and line[indent + 1 : indent + 2] in ("", " ")
    )


def _stream_mappings_in_list(document: str) -> int:
    """Count the JSON stream values of the list ``document`` of a stream.

    The runtime puts one value in the JSON stream for every item of a
    ``manifests.yaml_stream`` list document that is a mapping, looking into
    nested lists but not into the mappings themselves.
    """
    lines = _non_blank_lines(document)
    count = 0

    def walk(i: int, indent: int) -> int:
        # Walk the block sequence whose first item is at column ``indent`` of
        # ``lines[i]`` and return the index of the first line after it.
        nonlocal count
        while True:
            rest = lines[i][indent + 1 :]
            content = rest.lstrip(" \t")
            if not content:
                # A bare ``-``: the item's node starts on the next, deeper line.
                i += 1
                if i < len(lines) and _indent_of(lines[i]) > indent:
                    item_indent = _indent_of(lines[i])
                    if _is_item_at(lines[i], item_indent):
                        i = walk(i, item_indent)
                    elif _yaml_shape(lines[i][item_indent:]) == _MAPPING:
                        count += 1
            elif content == "-" or content.startswith("- "):
                # ``- - ...``: a nested sequence whose first item is on this line.
                i = walk(i, indent + 1 + len(rest) - len(content))
            else:
                if _yaml_shape(content) == _MAPPING:
                    count += 1
                i += 1
            # The rest of the item (more keys, nested values, block text) is
            # indented deeper than its ``-``.
            while i < len(lines) and _indent_of(lines[i]) > indent:
                i += 1
            if i >= len(lines) or not _is_item_at(lines[i], indent):
                return i

    if lines and _is_item_at(lines[0], 0):
        walk(0, 0)
    return count


def _json_indexes(yaml_docs: List[str], json_docs: List[str]) -> List[Optional[int]]:
    """Map each YAML document to the index of its JSON line, or ``None``.

    A plain result, or a stream whose documents are all mappings, has one
    JSON line per document. A ``manifests.yaml_stream`` of other values does
    not: the runtime puts only mappings in its JSON stream, one for every
    mapping document and one for every mapping inside a list document
    (nested lists included), and nothing for scalars and ``None``. So the
    documents are paired by position only when the counts agree and every
    line has its document's shape. Otherwise they are matched against that
    layout: mappings take their own line, while lists and scalars have none.
    If the layout does not add up, no document gets a line, rather than
    another document's.
    """
    shapes = [_yaml_shape(_first_line(doc)) for doc in yaml_docs]
    json_shapes = [_json_shape(line) for line in json_docs]
    if shapes == json_shapes:
        return list(range(len(yaml_docs)))
    indexes: List[Optional[int]] = []
    next_line = 0
    for doc, shape in zip(yaml_docs, shapes):
        if shape == _MAPPING:
            indexes.append(next_line)
            next_line += 1
        else:
            indexes.append(None)
            if shape == _LIST:
                next_line += _stream_mappings_in_list(doc)
    if next_line == len(json_docs) and all(
        index is None or json_shapes[index] == _MAPPING for index in indexes
    ):
        return indexes
    return [None] * len(yaml_docs)


# ---------------------------------------------------------------------------
# Top-level entry points
# ---------------------------------------------------------------------------


def _exec(
    args: ExecProgramArgs,
    plugin_agent: int,
    output_format: str,
    logger: Any = None,
    full_type_path: bool = False,
) -> Tuple[KCLResultList, Optional[Exception]]:
    """Call :meth:`API.exec_program` and package the response.

    Returns ``(KCLResultList, None)`` on success or
    ``(empty_KCLResultList, exception)`` on failure — mirroring kcl-go's
    ``Run`` signature.

    Like kcl-go's ``ExecResultToKCLResult``, the runtime's ``log_message``
    is written to ``logger`` first (so ``print()`` output survives a failed
    run), then a non-empty ``err_message`` is reported as the error. The
    runtime returns evaluation failures — failed ``check`` blocks,
    ``assert``, integer overflow under ``strict_range_check``, plugin
    errors — in ``err_message`` instead of raising.

    When the run includes schema type paths and ``full_type_path`` is off,
    the documents get kcl-go's ``_type`` rewrite (see
    :func:`_shorten_type_paths`).
    """
    api = API(plugin_agent=plugin_agent)
    try:
        resp = api.exec_program(args)
    except Exception as err:  # propagate as the second tuple item
        return KCLResultList([], raw=None), err
    if logger is not None and resp.log_message:
        try:
            logger.write(resp.log_message)
        except Exception as err:
            return KCLResultList([], raw=resp), err
    if resp.err_message:
        return KCLResultList([], raw=resp), Exception(resp.err_message)
    shorten = args.include_schema_type_path and not full_type_path
    return _wrap_response(resp, output_format, shorten_type_paths=shorten), None


def _wrap_response(
    resp: ExecProgramResult, output_format: str, shorten_type_paths: bool = False
) -> KCLResultList:
    """Turn a single ``ExecProgramResult`` into a list of :class:`KCLResult`.

    A multi-document run (``manifests.yaml_stream``) emits its YAML
    documents separated by ``---`` and a JSON stream holding one compact
    value per line. Each :class:`KCLResult` gets its own YAML document and,
    when it has one, its own JSON line (see :func:`_json_indexes`). The JSON
    stream only carries mappings, so the list, scalar and ``None`` documents
    of a stream have no line and are decoded from their YAML.

    With ``shorten_type_paths``, each document's ``_type`` values are
    shortened to the bare schema name. The raw results
    (:meth:`KCLResultList.get_raw_yaml_result` and friends) are left as the
    runtime emitted them.
    """
    yaml_docs = [d for d in resp.yaml_result.split("\n---\n") if d.strip()]
    json_docs = [line for line in resp.json_result.split("\n") if line.strip()]
    pairs: List[Tuple[str, str]]
    if not yaml_docs:
        # JSON-only run (``with_output_format("json")``).
        pairs = [("", doc) for doc in json_docs]
    else:
        indexes = _json_indexes(yaml_docs, json_docs)
        pairs = [
            (doc, "" if index is None else json_docs[index])
            for doc, index in zip(yaml_docs, indexes)
        ]
    if shorten_type_paths:
        pairs = [_shorten_document_type_paths(y, j) for y, j in pairs]
    results = [
        KCLResult(
            ExecProgramResult(yaml_result=yaml_doc, json_result=json_doc),
            output_format=output_format,
        )
        for yaml_doc, json_doc in pairs
    ]
    return KCLResultList(results, raw=resp)


def run(path: str, *opts: Option) -> Tuple[KCLResultList, Optional[Exception]]:
    """Evaluate ``path`` with optional ``opts`` and return ``(results, error)``.

    Mirrors ``kcl.Run``: ``error`` is ``None`` on success, otherwise the
    results are empty and ``error`` carries the runtime's message (a parse
    or type error, a failed ``check`` block or ``assert``, ...).
    """
    options = ExecProgramOptions(k_filename_list=[path])
    _apply(options, opts)
    args, output_format = _to_args(options)
    agent = options.plugin_agent if options.plugin_agent is not None else _plugin.plugin_agent_addr
    return _exec(args, agent, output_format, options.logger, bool(options.full_type_path))


def run_files(paths: Sequence[str], *opts: Option) -> Tuple[KCLResultList, Optional[Exception]]:
    """Multi-file variant of :func:`run`. Mirrors ``kcl.RunFiles``."""
    options = ExecProgramOptions(k_filename_list=list(paths))
    _apply(options, opts)
    args, output_format = _to_args(options)
    agent = options.plugin_agent if options.plugin_agent is not None else _plugin.plugin_agent_addr
    return _exec(args, agent, output_format, options.logger, bool(options.full_type_path))


def must_run(path: str, *opts: Option) -> KCLResultList:
    """Like :func:`run` but raises the first error it encounters.

    Mirrors ``kcl.MustRun``. Returns the :class:`KCLResultList` on success.
    """
    result, err = run(path, *opts)
    if err is not None:
        raise err
    return result


# ---------------------------------------------------------------------------
# Convenience methods
# ---------------------------------------------------------------------------


def format_code(code: Union[bytes, bytearray, str]) -> bytes:
    """Format an in-memory KCL source. Returns the formatted ``bytes``."""
    source = bytes(code).decode("utf-8") if isinstance(code, (bytes, bytearray)) else code
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    resp = api.format_code(FormatCodeArgs(source=source))
    return bytes(resp.formatted)


def format_path(path: str, dry_run: bool = False) -> List[str]:
    """Format KCL file(s) under ``path``. Returns the list of changed paths.

    With ``dry_run=True`` the files that *would* be reformatted are reported
    without being rewritten (kcl-go's ``format.FormatPathWithOptions``).
    """
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    resp = api.format_path(FormatPathArgs(path=path, dry_run=dry_run))
    return list(resp.changed_paths)


def lint_path(paths: Sequence[str]) -> List[str]:
    """Lint KCL file(s) and return the list of error/warning messages.

    An empty list means the files passed every lint rule (mirrors kcl-go's
    ``lint.LintPath``).
    """
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    resp = api.lint_path(LintPathArgs(paths=[str(p) for p in paths]))
    return list(resp.results)


def override_file(
    file: str,
    specs: Sequence[str],
    import_paths: Sequence[str],
) -> bool:
    """Rewrite ``file`` with override ``specs``."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    resp = api.override_file(
        OverrideFileArgs(file=file, specs=list(specs), import_paths=list(import_paths))
    )
    return bool(resp.result)


@dataclass
class ValidateOptions:
    """Options for :func:`validate` and :func:`validate_code`.

    Mirrors kcl-go's ``ValidateOptions``. Fields left at their defaults
    keep the runtime's behaviour.
    """

    # Schema the data is validated against. Empty selects the first schema
    # the KCL code defines.
    schema: str = ""
    # Name the data is assigned to in the generated KCL program
    # (``kcl vet --attribute_name``).
    attribute_name: str = ""
    # Data format, ``"json"`` or ``"yaml"``. Empty reads the data as YAML,
    # which accepts JSON as well.
    format: str = ""
    # External KCL packages the schema code imports (``-E name=path``).
    external_pkgs: List[ExternalPkg] = field(default_factory=list)


def _validate(
    args: ValidateCodeArgs,
    format: Optional[str],
    opts: Optional[ValidateOptions],
) -> bool:
    """Complete ``args`` from ``format`` and ``opts`` and run ``ValidateCode``."""
    if opts is None:
        opts = ValidateOptions()
    args.schema = opts.schema
    args.attribute_name = opts.attribute_name
    args.format = format or opts.format or "yaml"
    args.external_pkgs.extend(opts.external_pkgs)
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    resp: ValidateCodeResult = api.validate_code(args)
    return bool(resp.success)


def validate_code(
    data: Union[bytes, bytearray, str],
    code: Union[bytes, bytearray, str],
    format: Optional[str] = None,
    opts: Optional[ValidateOptions] = None,
) -> bool:
    """Validate ``data`` against the schema defined in ``code``, in memory.

    Mirrors kcl-go's ``ValidateCode``: ``opts`` picks the schema, the
    attribute name and the external packages ``code`` imports. ``data`` is
    read as ``format`` (``"json"`` or ``"yaml"``), else as ``opts.format``,
    else as YAML.

    Returns ``False`` when the data does not satisfy the schema, and also
    when ``code`` fails to compile, e.g. for an unknown ``opts.schema``.
    The runtime's explanation is in the ``err_message`` returned by
    ``kcl_lib.api.API().validate_code``.
    """
    args = ValidateCodeArgs(
        data=bytes(data).decode("utf-8") if isinstance(data, (bytes, bytearray)) else data,
        code=bytes(code).decode("utf-8") if isinstance(code, (bytes, bytearray)) else code,
    )
    return _validate(args, format, opts)


def validate(
    data_file: str,
    code_file: str,
    opts: Optional[ValidateOptions] = None,
) -> bool:
    """Validate the data in ``data_file`` against the schema in ``code_file``.

    Mirrors kcl-go's ``Validate``: ``code_file`` is handed to the runtime
    by path, so its imports resolve relative to it and, inside a
    ``kcl.mod`` package, the declarations of the sibling files are visible
    too. ``opts`` works as in :func:`validate_code`; the data is read as
    YAML unless ``opts.format`` says otherwise.
    """
    data = pathlib.Path(data_file).read_bytes()
    code_path = os.fspath(code_file)
    # The runtime reports a missing schema file as a failed validation,
    # which a ``False`` result cannot tell apart from invalid data. Raise
    # instead, as reading ``data_file`` above does.
    if not os.path.exists(code_path):
        raise FileNotFoundError(errno.ENOENT, os.strerror(errno.ENOENT), code_path)
    args = ValidateCodeArgs(data=data.decode("utf-8"), file=code_path)
    return _validate(args, None, opts)


@dataclass
class TestOptions:
    """Options for :func:`test` (mirrors kcl-go's ``testing.TestOptions``)."""

    pkg_list: List[str] = field(default_factory=list)
    run_regexp: str = ""
    fail_fast: bool = False
    # Opt-in. Defaults to false; cases then share the values the package defines.
    eval_once: bool = False


def test(
    test_opts: Optional[Union[TestOptions, TestArgs]] = None,
    *opts: Option,
) -> TestResult:
    """Run KCL unit tests and return the populated ``TestResult``.

    Mirrors kcl-go's ``testing.Test``: ``pkg_list`` selects the packages to
    test (``["path/to/pkg/..."]`` scans recursively), ``run_regexp`` filters
    test cases by name and ``fail_fast`` stops at the first failure. The
    usual ``with_*`` run options configure the underlying program.

    For convenience a raw ``TestArgs`` proto is accepted as well (the
    original facade behaviour); in that mode ``opts`` is ignored. Each
    ``result.info[i].error`` is empty exactly when that case passed
    (``TestCaseInfo.Pass()`` in kcl-go).
    """
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    if isinstance(test_opts, TestArgs):
        # Raw-proto passthrough — backwards compatible with the original
        # facade signature.
        return api.test(test_opts)
    options = ExecProgramOptions()
    _apply(options, opts)
    exec_args, _ = _to_args(options)
    if test_opts is None:
        test_opts = TestOptions()
    args = TestArgs(
        exec_args=exec_args,
        pkg_list=list(test_opts.pkg_list),
        run_regexp=test_opts.run_regexp,
        fail_fast=test_opts.fail_fast,
        eval_once=test_opts.eval_once,
    )
    return api.test(args)


def format_test_report(args: FormatTestReportArgs) -> FormatTestReportResult:
    """Format a :class:`TestResult` into a human-readable report."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.format_test_report(args)


def get_schema_type(filename: str, src: Union[bytes, bytearray, str], schema_name: str):
    """Return schema types from a KCL file or in-memory source."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    source = bytes(src).decode("utf-8") if isinstance(src, (bytes, bytearray)) else src
    exec_args = ExecProgramArgs(
        k_filename_list=[filename],
        k_code_list=[source] if source else [],
    )
    args = GetSchemaTypeMappingArgs(exec_args=exec_args, schema_name=schema_name)
    resp = api.get_schema_type_mapping(args)
    if not schema_name:
        return list(resp.schema_type_mapping.values())
    target = resp.schema_type_mapping.get(schema_name)
    return [target] if target is not None else []


def get_full_schema_type_mapping(
    path_list: Sequence[str],
    schema_name: str = "",
    *opts: Option,
) -> Dict[str, KclType]:
    """Return the full schema type mapping for the program built from ``path_list``.

    Mirrors kcl-go's ``kcl.GetFullSchemaTypeMapping``: the usual ``with_*``
    run options (``with_external_pkgs``, ``with_work_dir``, ...) apply.
    Pass ``schema_name=""`` to return every schema in the program.
    """
    options = ExecProgramOptions(k_filename_list=[str(p) for p in path_list])
    _apply(options, opts)
    exec_args, _ = _to_args(options)
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    resp = api.get_schema_type_mapping(
        GetSchemaTypeMappingArgs(exec_args=exec_args, schema_name=schema_name)
    )
    return dict(resp.schema_type_mapping)


def get_full_schema_type(
    path_list: Sequence[str],
    schema_name: str = "",
    *opts: Option,
) -> List[KclType]:
    """Return the full schema types for the program built from ``path_list``.

    Mirrors kcl-go's ``kcl.GetFullSchemaType`` — the values of
    :func:`get_full_schema_type_mapping`, in mapping order.
    """
    mapping = get_full_schema_type_mapping(path_list, schema_name, *opts)
    return list(mapping.values())


def get_full_schema_type_mapping_under_path(
    path_list: Sequence[str],
    schema_name: str = "",
    *opts: Option,
) -> Dict[str, SchemaTypes]:
    """Return the schema type mapping across the program rooted at ``path_list``
    and all of its (external) dependency packages.

    Mirrors kcl-go's ``kcl.GetFullSchemaTypeMappingUnderPath`` (the fix for
    https://github.com/kcl-lang/kcl/issues/1546): the result is keyed by
    package name (e.g. ``"__main__"``, ``"bbb"``) and each value holds that
    package's schema list with correct ``pkg_path`` / ``base_schema`` fields.
    """
    options = ExecProgramOptions(k_filename_list=[str(p) for p in path_list])
    _apply(options, opts)
    exec_args, _ = _to_args(options)
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    resp = api.get_schema_type_mapping_under_path(
        GetSchemaTypeMappingArgs(exec_args=exec_args, schema_name=schema_name)
    )
    return dict(resp.schema_type_mapping)


def _canonical_path(path: str) -> str:
    """Normalize ``path`` the way the runtime canonicalizes RPC paths.

    ``LoadPackage`` keys its ``imports`` map by absolute, symlink-resolved
    paths (``adjust_canonicalization`` on the Rust side, which collapses
    macOS ``/var`` → ``/private/var`` among others). ``os.path.realpath``
    performs the same normalization so caller-supplied paths line up with
    the graph keys.
    """
    return os.path.realpath(path)


def _dep_graph(path: str) -> Dict[str, List[str]]:
    """Load the package at ``path`` and return its direct-import graph.

    Performs a single ``LoadPackage`` RPC and maps each importing file's
    absolute path to the sorted list of absolute paths it directly imports.
    Import entries without a resolved path (builtins, unresolvable
    specifiers) are dropped. Returns an empty graph when the RPC fails.
    """
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    args = LoadPackageArgs(parse_args=ParseProgramArgs(paths=[path]))
    try:
        result = api.load_package(args)
    except Exception:
        return {}
    graph: Dict[str, List[str]] = {}
    for importer, file_imports in result.imports.items():
        resolved = sorted({info.resolved for info in file_imports.imports if info.resolved})
        graph[importer] = resolved
    return graph


def _transitive_closure(
    starts: List[str], adjacency: Dict[str, List[str]]
) -> set:
    """Files reachable from ``starts`` following ``adjacency`` edges.

    Plain iterative DFS; the start nodes themselves are not included in the
    returned set (callers subtract them explicitly when a start can be
    re-reached through a cycle).
    """
    seen: set = set()
    stack = list(starts)
    while stack:
        node = stack.pop()
        for nxt in adjacency.get(node, ()):
            if nxt not in seen:
                seen.add(nxt)
                stack.append(nxt)
    return seen


def _graph_entries_under(graph: Dict[str, List[str]], directory: str) -> List[str]:
    """Graph keys that are files located directly under ``directory``."""
    return sorted(k for k in graph if os.path.dirname(k) == directory)


def _reverse_graph(graph: Dict[str, List[str]]) -> Dict[str, List[str]]:
    """Flip the import edges: importer-of -> imported-by."""
    reverse: Dict[str, List[str]] = {}
    for importer, targets in graph.items():
        for target in targets:
            reverse.setdefault(target, []).append(importer)
    return {target: sorted(importers) for target, importers in reverse.items()}


def list_dep_files(path: str) -> List[str]:
    """List dependency files reachable from ``path``.

    For a file input this is the transitive closure of the file's resolved
    imports (the entry itself excluded). For a directory input (or a file
    that is not part of the loaded program's import graph) it falls back to
    every resolved dependency target of the loaded program. Results are
    sorted; an empty graph yields ``[]``.
    """
    graph = _dep_graph(path)
    if not graph:
        return []
    key = _canonical_path(path)
    if key in graph:
        return sorted(_transitive_closure([key], graph) - {key})
    return sorted({target for targets in graph.values() for target in targets})


def list_upstream_files(path: str) -> List[str]:
    """List upstream (imported) files reachable from ``path``.

    For a file input this is the transitive closure of the file's resolved
    imports (the entry itself excluded). For a directory input it is the
    union of the closures of the files located directly under the directory
    that appear in the import graph. Not found yields ``[]``.
    """
    graph = _dep_graph(path)
    if not graph:
        return []
    key = _canonical_path(path)
    if key in graph:
        return sorted(_transitive_closure([key], graph) - {key})
    if os.path.isdir(key):
        starts = _graph_entries_under(graph, key)
        return sorted(_transitive_closure(starts, graph) - set(starts))
    return []


def _package_root(path: str) -> str:
    """Scope for downstream lookups of file ``path``: the nearest ancestor
    directory holding a ``kcl.mod`` manifest, falling back to the file's own
    directory (the innermost application directory) when none exists.

    ``LoadPackage`` only loads the queried file's own import closure, which
    by definition contains no importers of the file — so a downstream search
    rooted at the file itself could never find anything. Rooting at the
    package makes the whole import graph of the enclosing package visible.
    """
    directory = os.path.dirname(_canonical_path(path))
    current = directory
    while True:
        if os.path.exists(os.path.join(current, "kcl.mod")):
            return current
        parent = os.path.dirname(current)
        if parent == current:
            return directory
        current = parent


def list_downstream_files(path: str) -> List[str]:
    """List downstream files that (transitively) import ``path``.

    The package containing ``path`` is loaded (see :func:`_package_root`)
    and its import graph is walked backwards from the entry file. For a
    directory input the reverse closures of the files located directly
    under the directory are unioned. The queried entry itself is never
    included. Not found yields ``[]``.
    """
    key = _canonical_path(path)
    root = key if os.path.isdir(key) else _package_root(key)
    graph = _dep_graph(root)
    if not graph:
        return []
    reverse = _reverse_graph(graph)
    if os.path.isdir(key):
        starts = _graph_entries_under(graph, key)
        return sorted(_transitive_closure(starts, reverse) - set(starts))
    return sorted(_transitive_closure([key], reverse) - {key})


def get_version() -> GetVersionResult:
    """Return the underlying KCL runtime version."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.get_version()


def ping(value: str) -> str:
    """Round-trip a value through the runtime."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    resp = api.call("KclService.Ping", PingArgs(value=value))
    return resp.value


def parse_program(
    src: Union[bytes, bytearray, str],
    path: str = "",
) -> ParseProgramResult:
    """Parse a KCL program into an AST JSON string."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    source = bytes(src).decode("utf-8") if isinstance(src, (bytes, bytearray)) else src
    # ``ParseProgramArgs`` carries an in-memory source list (``sources``,
    # repeated) rather than a singular ``source`` field — the latter
    # would be silently rejected by the proto descriptor.
    args = ParseProgramArgs(paths=[path] if path else [], sources=[source])
    return api.parse_program(args)


def load_package(args: LoadPackageArgs) -> LoadPackageResult:
    """Load a KCL package and return its semantic model."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.load_package(args)


def list_variables(args: ListVariablesArgs):
    """List variables defined in the program."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.list_variables(args)


def list_options(args: ParseProgramArgs) -> ListOptionsResult:
    """List ``option(...)`` declarations."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.list_options(args)


def update_dependencies(args: UpdateDependenciesArgs) -> UpdateDependenciesResult:
    """Download and update dependencies declared in ``kcl.mod``."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.update_dependencies(args)


def generate_toml(args: GenerateTomlArgs) -> GenerateTomlResult:
    """Serialize the evaluated result of a KCL program to TOML."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.generate_toml(args)


def generate_kcl(args: GenerateKclArgs) -> GenerateKclResult:
    """Generate KCL source from data content (JSON, YAML or TOML)."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.generate_kcl(args)


def generate_openapi(args: GenerateOpenAPIArgs) -> GenerateOpenAPIResult:
    """Generate an OpenAPI spec from the schemas of a KCL package."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.generate_openapi(args)


def generate_proto(args: GenerateProtoArgs) -> GenerateProtoResult:
    """Generate proto3 definitions from the schemas of a KCL package."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.generate_proto(args)


def generate_doc(args: GenerateDocArgs) -> GenerateDocResult:
    """Generate documentation from the schemas of a KCL package."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.generate_doc(args)


def generate_rust(args: GenerateRustArgs) -> GenerateRustResult:
    """Generate Rust source from the schemas of a KCL package."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.generate_rust(args)


def generate_python(args: GeneratePythonArgs) -> GeneratePythonResult:
    """Generate Python source from the schemas of a KCL package."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.generate_python(args)


def generate_go(args: GenerateGoArgs) -> GenerateGoResult:
    """Generate Go source from the schemas of a KCL package."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.generate_go(args)


def generate_java(args: GenerateJavaArgs) -> GenerateJavaResult:
    """Generate Java source from the schemas of a KCL package."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.generate_java(args)


def generate_typescript(args: GenerateTypeScriptArgs) -> GenerateTypeScriptResult:
    """Generate TypeScript source from the schemas of a KCL package."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    return api.generate_typescript(args)


def rename(
    package_root: str,
    symbol_path: str,
    file_paths: Sequence[str],
    new_name: str,
) -> RenameResult:
    """Rename ``symbol_path`` across ``file_paths``."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    args = RenameArgs(
        package_root=package_root,
        symbol_path=symbol_path,
        file_paths=list(file_paths),
        new_name=new_name,
    )
    return api.rename(args)


def rename_code(
    package_root: str,
    symbol_path: str,
    source_codes: dict,
    new_name: str,
) -> RenameCodeResult:
    """Rename a symbol inside ``source_codes`` (no files touched)."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    args = RenameCodeArgs(
        package_root=package_root,
        symbol_path=symbol_path,
        source_codes=dict(source_codes),
        new_name=new_name,
    )
    return api.rename_code(args)


def load_settings_files(
    work_dir: str,
    files: Sequence[str],
) -> LoadSettingsFilesResult:
    """Load ``kcl.yaml`` settings files into a merged config."""
    api = API(plugin_agent=_plugin.plugin_agent_addr)
    args = LoadSettingsFilesArgs(work_dir=work_dir, files=list(files))
    return api.load_settings_files(args)