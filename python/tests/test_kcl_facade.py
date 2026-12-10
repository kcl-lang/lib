"""Tests for the high-level :mod:`kcl_lib.kcl` facade."""

from __future__ import annotations

import io
import json
import os
import pathlib
import tempfile

import pytest

import kcl_lib
from kcl_lib import (
    KCLResult,
    KCLResultList,
    TestOptions as KCLTestOptions,
    ValidateOptions,
    format_code,
    format_path,
    format_test_report,
    generate_doc,
    generate_kcl,
    generate_openapi,
    generate_proto,
    generate_toml,
    get_full_schema_type,
    get_full_schema_type_mapping,
    get_full_schema_type_mapping_under_path,
    get_version,
    lint_path,
    list_dep_files,
    list_downstream_files,
    list_upstream_files,
    load_package,
    must_run,
    run,
    test as kcl_test,
    validate,
    validate_code,
    with_debug,
    with_error_format,
    with_external_pkg_name_and_path,
    with_external_pkgs,
    with_fast_eval,
    with_full_type_path,
    with_include_schema_type_path,
    with_k_filenames,
    with_logger,
    with_options,
    with_output_format,
    with_overrides,
    with_print_overrides_ast,
    with_settings,
    with_sourcemap_output,
    with_strict_range_check,
    with_verbose,
    with_work_dir,
)
from kcl_lib.api.spec_pb2 import (
    ExecProgramArgs,
    ExternalPkg,
    FormatTestReportArgs,
    GenerateDocArgs,
    GenerateKclArgs,
    GenerateOpenAPIArgs,
    GenerateProtoArgs,
    GenerateTomlArgs,
    LoadPackageArgs,
    ParseProgramArgs,
)
from kcl_lib.kcl import (
    ExecProgramOptions,
    _apply_settings,
    _json_indexes,
    _to_args,
    _yaml_lines,
)


def _yaml_available() -> bool:
    """Return ``True`` when PyYAML is importable.

    The kcl.yaml parser in :mod:`kcl_lib.kcl` falls back to a stdlib-only
    reader when PyYAML is missing, but the fallback cannot handle the
    sequences and nested mappings that real-world ``kcl.yaml`` files
    contain. Tests that exercise the full settings-file surface mark
    themselves as skipped via this helper.
    """
    try:
        import yaml  # noqa: F401

        return True
    except ImportError:
        return False


@pytest.fixture
def tmp_k(tmp_path):
    """Yield a temp ``.k`` file with a simple schema and instance."""
    path = tmp_path / "test.k"
    path.write_text(
        'schema Foo:\n    name: str = "alice"\n\nx = Foo {}\n',
        encoding="utf-8",
    )
    yield str(path)


@pytest.fixture
def tmp_k(tmp_path):
    """Yield a temp ``.k`` file with a simple schema and instance."""
    path = tmp_path / "test.k"
    path.write_text(
        'schema Foo:\n    name: str = "alice"\n\nx = Foo {}\n',
        encoding="utf-8",
    )
    yield str(path)


def test_run_basic(tmp_k):
    """``run`` evaluates a file and returns a populated KCLResultList."""
    results, err = run(tmp_k)
    assert err is None
    assert isinstance(results, KCLResultList)
    assert len(results) >= 1
    payload = results.to_dict()
    assert payload["x"]["name"] == "alice"


def test_run_with_options(tmp_k):
    """``with_overrides`` propagates into the KCL evaluation."""
    results, err = run(tmp_k, with_overrides(['x.name="bob"']))
    assert err is None
    assert results.to_dict()["x"]["name"] == "bob"


def test_must_run_raises(tmp_path):
    """``must_run`` raises on a missing file."""
    missing = str(tmp_path / "nope.k")
    with pytest.raises(Exception) as excinfo:
        must_run(missing)
    assert "Cannot find" in str(excinfo.value) or "not found" in str(excinfo.value).lower()


def test_format_code():
    """``format_code`` normalises whitespace from a KCL source."""
    raw = "schema Person:\n    name:   str\n"
    out = format_code(raw)
    assert isinstance(out, bytes)
    assert b"name: str" in out


def test_validate_code():
    """``validate_code`` returns True for matching data/schema."""
    code = (
        "schema Person:\n"
        "    name: str\n"
        "    age: int\n"
        "    check:\n"
        "        0 < age < 120\n"
    )
    data = '{"name": "Alice", "age": 10}'
    assert validate_code(data, code, format="json") is True


def test_kclresult_to_dict(tmp_k):
    """``KCLResult.to_dict`` parses the YAML/JSON result."""
    results, _ = run(tmp_k)
    payload = results.first().to_dict()
    assert isinstance(payload, dict)
    assert "x" in payload
    assert payload["x"]["name"] == "alice"


def test_kclresult_get(tmp_k):
    """``KCLResult.get`` honours dotted keys and ``target`` coercion."""
    results, _ = run(tmp_k)
    first = results.first()
    # Plain lookup returns the raw value.
    assert first.get("x.name") == "alice"
    # ``target=str`` coerces the value.
    assert first.get("x.name", str) == "alice"
    # Missing keys return None.
    assert first.get("x.absent") is None


# ---------------------------------------------------------------------------
# run() result handling: err_message, with_logger, multi-document streams
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "code, message",
    [
        ('assert False, "boom"\n', "boom"),
        (
            "schema A:\n    x: int\n    check:\n        x > 1\n\na = A {x = 0}\n",
            "Check failed",
        ),
    ],
)
def test_run_reports_err_message(tmp_path, code, message):
    """Failures the runtime reports in ``err_message`` surface as errors.

    Failed ``check`` blocks and ``assert`` statements do not make the
    native call raise; they come back in ``ExecProgramResult.err_message``.
    """
    path = tmp_path / "main.k"
    path.write_text(code, encoding="utf-8")
    results, err = run(str(path))
    assert err is not None
    assert message in str(err)
    assert len(results) == 0
    with pytest.raises(Exception, match=message):
        must_run(str(path))


def test_with_logger_receives_log_message(tmp_path):
    """``with_logger`` is handed the output of KCL ``print()`` calls."""
    path = tmp_path / "main.k"
    path.write_text('print("hello")\na = 1\n', encoding="utf-8")
    sink = io.StringIO()
    results, err = run(str(path), with_logger(sink))
    assert err is None
    assert results.to_dict() == {"a": 1}
    assert sink.getvalue() == "hello\n"


def test_with_logger_receives_log_message_of_failed_run(tmp_path):
    """Log output printed before a failure still reaches the logger."""
    path = tmp_path / "main.k"
    path.write_text('print("before")\nassert False, "boom"\n', encoding="utf-8")
    sink = io.StringIO()
    _, err = run(str(path), with_logger(sink))
    assert err is not None
    assert sink.getvalue() == "before\n"


def test_with_logger_write_error_is_returned(tmp_path):
    """A logger that fails to write turns into the run's error."""

    class BrokenSink:
        def write(self, _text):
            raise OSError("sink closed")

    path = tmp_path / "main.k"
    path.write_text('print("hello")\na = 1\n', encoding="utf-8")
    results, err = run(str(path), with_logger(BrokenSink()))
    assert isinstance(err, OSError)
    assert len(results) == 0


@pytest.mark.parametrize("output_format", [None, "json"])
def test_run_splits_multi_document_stream(tmp_path, output_format):
    """Each document of a stream gets its own value and JSON rendering."""
    path = tmp_path / "main.k"
    path.write_text(
        "import manifests\n\n"
        'manifests.yaml_stream([{"name": "first"}, {"name": "second"}])\n',
        encoding="utf-8",
    )
    opts = [with_output_format(output_format)] if output_format else []
    results, err = run(str(path), *opts)
    assert err is None
    expected = [{"name": "first"}, {"name": "second"}]
    assert [r.to_dict() for r in results] == expected
    assert [json.loads(r.json_string()) for r in results] == expected


def test_run_mixed_stream_does_not_misalign_documents(tmp_path):
    """The JSON stream leaves out non-mapping documents, so it is not
    paired with the YAML documents by position."""
    path = tmp_path / "main.k"
    path.write_text(
        'import manifests\n\nmanifests.yaml_stream([[1, 2], {"a": 1}])\n',
        encoding="utf-8",
    )
    results, err = run(str(path))
    assert err is None
    assert [r.yaml_string() for r in results] == ["- 1\n- 2", "a: 1"]
    assert "a" not in results[0]
    assert results[1].to_dict() == {"a": 1}


def _run_stream(tmp_path, documents: str) -> KCLResultList:
    """Run ``manifests.yaml_stream(<documents>)`` and return its results."""
    path = tmp_path / "main.k"
    path.write_text(
        f"import manifests\n\nmanifests.yaml_stream({documents})\n", encoding="utf-8"
    )
    results, err = run(str(path))
    assert err is None
    return results


def _own_json_values(results: KCLResultList) -> list:
    """The value of each result's own JSON line, or ``None`` without one."""
    return [json.loads(r.raw.json_result) if r.raw.json_result else None for r in results]


def test_run_stream_documents_after_none_keep_their_own_values(tmp_path):
    """A ``None`` document has no line in the JSON stream, so the documents
    after it must not move up a line, even when the counts happen to agree
    (the two Pods of the list document make up for the ``None``)."""
    results = _run_stream(
        tmp_path,
        '[{kind = "Deployment", replicas = 2}, None, '
        '{kind = "ConfigMap", data = {a = "b"}}, '
        '[{kind = "Pod", name = "a"}, {kind = "Pod", name = "b"}]]',
    )
    assert [r.yaml_string() for r in results] == [
        "kind: Deployment\nreplicas: 2",
        "null",
        "kind: ConfigMap\ndata:\n  a: b",
        "- kind: Pod\n  name: a\n- kind: Pod\n  name: b",
    ]
    assert _own_json_values(results) == [
        {"kind": "Deployment", "replicas": 2},
        None,
        {"kind": "ConfigMap", "data": {"a": "b"}},
        None,
    ]
    assert results[1].to_dict() == {}
    assert results[2].to_dict() == {"kind": "ConfigMap", "data": {"a": "b"}}
    assert results[2].get("data.a") == "b"


@pytest.mark.parametrize(
    "documents, expected",
    [
        # The counts agree, but the mapping belongs to the list document.
        ('[[{"a": 1}], {"b": 2}]', [None, {"b": 2}]),
        ('[[{"a": 1}, {"b": 2}], None]', [None, None]),
        # Mappings in nested lists are in the JSON stream too...
        ('[[[{"a": 1}], {"b": 2}, 3], {"c": 3}]', [None, {"c": 3}]),
        # ...but mappings nested in mappings are not.
        ('[[{"a": {"b": 1}}, {"c": [{"d": 1}]}], {"e": 1}]', [None, {"e": 1}]),
        # A lone list document of one mapping.
        ('[[{"a": 1}]]', [None]),
    ],
)
def test_run_stream_list_documents_do_not_take_the_mappings_inside_them(
    tmp_path, documents, expected
):
    """The runtime puts every mapping inside a list document of a stream in
    the JSON stream, but none of those lines is the list document's own."""
    assert _own_json_values(_run_stream(tmp_path, documents)) == expected


def test_run_stream_mixing_mappings_scalars_and_none(tmp_path):
    """Quoted scalars that look like keys or items, ``{}`` and mappings
    whose keys the runtime writes as ``? `` complex keys."""
    results = _run_stream(
        tmp_path,
        '[{"a": 1}, "x: y", 1, "- z", None, {}, {"line\\nbreak": 1}, {"b": 2}]',
    )
    assert [r.yaml_string() for r in results] == [
        "a: 1",
        "'x: y'",
        "1",
        "'- z'",
        "null",
        "{}",
        "? |-\n  line\n  break\n: 1",
        "b: 2",
    ]
    assert _own_json_values(results) == [
        {"a": 1},
        None,
        None,
        None,
        None,
        {},
        {"line\nbreak": 1},
        {"b": 2},
    ]


def test_run_stream_mapping_documents_read_their_own_json_line(tmp_path):
    """With a ``None`` document in the stream the counts differ, and the
    mapping documents still read their values from their own JSON lines:
    a block string and the float ``1e20`` come back as the runtime emitted
    them, also without PyYAML."""
    results = _run_stream(
        tmp_path,
        '[{kind = "ConfigMap", data = {script = "echo a\\necho b\\n", big = 1e20}}, '
        "None]",
    )
    assert results[0].to_dict() == {
        "kind": "ConfigMap",
        "data": {"script": "echo a\necho b\n", "big": 1e20},
    }
    assert json.loads(results[0].json_string()) == results[0].to_dict()
    assert results[1].to_dict() == {}


@pytest.mark.parametrize(
    "yaml_docs, json_docs, expected",
    [
        # Counts and shapes agree: paired by position.
        (["a: 1", "- 1\n- 2", "x"], ['{"a": 1}', "[1, 2]", '"x"'], [0, 1, 2]),
        # A quoted key, a ``? `` complex key and ``{}`` start mappings.
        (
            ["'a b': 1", "? |-\n  k\n  v\n: 1", "{}", "null"],
            ['{"a b": 1}', '{"k\\nv": 1}', "{}"],
            [0, 1, 2, None],
        ),
        # Quoted and block scalars do not.
        (["'x: y'", "|-\n  a: b", "a: 1"], ['{"a": 1}'], [None, None, 0]),
        # A bare ``-`` item and a nested sequence in a list document.
        (
            ["-\n  a: 1\n- - b: 2\n  - 3", "c: 3"],
            ['{"a": 1}', '{"b": 2}', '{"c": 3}'],
            [None, 2],
        ),
        # A layout that does not add up gives no document a line...
        (["- a: 1", "b: 2"], ['{"b": 2}'], [None, None]),
        # ...and so does a mapping document whose line is not a mapping.
        (["a: 1", "null"], ["[1]"], [None, None]),
    ],
)
def test_json_indexes(yaml_docs, json_docs, expected):
    """:func:`kcl_lib.kcl._json_indexes` on its own, including the layouts
    that give no document a line rather than another document's."""
    assert _json_indexes(yaml_docs, json_docs) == expected


def test_list_dep_files():
    """``list_dep_files`` returns a list (possibly empty for a fresh dir)."""
    with tempfile.TemporaryDirectory() as td:
        pathlib.Path(td, "main.k").write_text("x = 1\n", encoding="utf-8")
        result = list_dep_files(td)
    assert isinstance(result, list)


# ---------------------------------------------------------------------------
# load_package info fields (imports / kcl_mod / apps) + dep listing facade
# ---------------------------------------------------------------------------


@pytest.fixture(scope="module")
def dep_pkg(tmp_path_factory):
    """A small package whose entry imports ``base.base`` (mirrors the core
    ``load_pkg_info`` fixture): a ``kcl.mod`` at the root, ``main.k``
    importing ``base.base`` and a leaf ``base/base.k`` with no imports."""
    root = tmp_path_factory.mktemp("dep_pkg")
    (root / "base").mkdir()
    (root / "kcl.mod").write_text(
        '[package]\nname = "dep_pkg"\nedition = "0.1.0"\nversion = "0.1.0"\n',
        encoding="utf-8",
    )
    main = root / "main.k"
    main.write_text(
        "import base.base\n\n"
        "schema App:\n"
        "    name: str = base.app_name\n\n"
        "app = App {}\n",
        encoding="utf-8",
    )
    base = root / "base" / "base.k"
    base.write_text('app_name = "dep_pkg_app"\n', encoding="utf-8")
    return str(root), str(main), str(base)


def test_load_package_reports_imports_kcl_mod_and_apps(dep_pkg):
    """``load_package`` exposes the import graph, manifest and app scan."""
    root, main, base = dep_pkg
    result = load_package(LoadPackageArgs(parse_args=ParseProgramArgs(paths=[main])))
    main_k = os.path.realpath(main)
    base_k = os.path.realpath(base)

    # main.k directly imports base.base with the resolved dep file path.
    file_imports = result.imports.get(main_k)
    assert file_imports is not None, list(result.imports.keys())
    resolved = [info.resolved for info in file_imports.imports]
    assert base_k in resolved
    # base/base.k is part of the program but imports nothing.
    assert base_k in result.imports
    assert len(result.imports[base_k].imports) == 0

    # The parsed kcl.mod manifest of the package root.
    assert result.kcl_mod.package.name == "dep_pkg"

    # The fixture root is reported as an application directory.
    app_paths = [app.path for app in result.apps]
    assert os.path.realpath(root) in app_paths


def test_list_dep_files_resolves_imports(dep_pkg):
    """``list_dep_files`` on the entry file lists its deps, not itself."""
    _, main, base = dep_pkg
    files = list_dep_files(main)
    assert os.path.realpath(base) in files
    assert os.path.realpath(main) not in files


def test_list_dep_files_dir_input(dep_pkg):
    """``list_dep_files`` on the package dir lists every resolved dep."""
    root, main, base = dep_pkg
    files = list_dep_files(root)
    assert os.path.realpath(base) in files
    assert os.path.realpath(main) not in files


def test_list_upstream_files(dep_pkg):
    """``list_upstream_files`` on the entry file lists its imports."""
    _, main, base = dep_pkg
    files = list_upstream_files(main)
    assert os.path.realpath(base) in files
    assert os.path.realpath(main) not in files


def test_list_upstream_files_dir_input(dep_pkg):
    """Dir input: union of the closures of the files directly under it."""
    root, main, base = dep_pkg
    files = list_upstream_files(root)
    assert os.path.realpath(base) in files
    assert os.path.realpath(main) not in files


def test_list_downstream_files(dep_pkg):
    """``list_downstream_files`` walks the import graph backwards."""
    _, main, base = dep_pkg
    files = list_downstream_files(base)
    assert os.path.realpath(main) in files
    assert os.path.realpath(base) not in files


def test_list_dep_listings_not_found():
    """A path outside any package yields empty lists, not errors."""
    assert list_dep_files("/nonexistent/kcl/path.k") == []
    assert list_upstream_files("/nonexistent/kcl/path.k") == []
    assert list_downstream_files("/nonexistent/kcl/path.k") == []


def test_get_version():
    """``get_version`` returns a populated VersionResult."""
    v = get_version()
    assert v.version
    assert v.version_info
    assert "Version" in v.version_info


# ---------------------------------------------------------------------------
# Internal helpers: ``_to_args`` and ``_apply_settings``
# ---------------------------------------------------------------------------


def test_to_args_sets_format_field():
    """``with_output_format`` populates ``ExecProgramArgs.format`` directly."""
    opts = ExecProgramOptions(
        k_filename_list=["/tmp/x.k"],
        output_format="json",
    )
    args, output_format = _to_args(opts)
    assert output_format == "json"
    assert args.format == "json"
    # We no longer poke ``disable_yaml_result`` as a proxy for the format.
    assert args.disable_yaml_result is False


def test_to_args_default_format_is_yaml():
    """When no format is requested, ``format`` is empty and output_format falls back to yaml."""
    opts = ExecProgramOptions(k_filename_list=["/tmp/x.k"])
    args, output_format = _to_args(opts)
    assert output_format == "yaml"
    # Empty proto3 strings are not serialised, so no value comparison possible.


@pytest.mark.skipif(
    not _yaml_available(), reason="requires PyYAML to parse complex kcl.yaml fixtures"
)
def test_apply_settings_populates_files_and_format(tmp_path):
    """``_apply_settings`` reads ``kcl.yaml`` and seeds args fields.

    Requires PyYAML: ``kcl.yaml`` supports sequences (``files: [...]``)
    and nested mappings under ``kcl_options``, which the stdlib-only
    fallback parser in :func:`kcl_lib.kcl._load_yaml` cannot handle.
    Real-world kcl.yaml files almost always contain sequences, so the
    ``with_settings`` path will use PyYAML whenever it is available.
    """
    yaml = pytest.importorskip("yaml")
    kcl_yaml = tmp_path / "kcl.yaml"
    kcl_yaml.write_text(
        "kcl_cli_configs:\n"
        "  file:\n"
        "    - main.k\n"
        "  output: json\n"
        "  overrides:\n"
        "    - 'x.name=\"bob\"'\n"
        "  strict_range_check: true\n"
        "  disable_none: true\n"
        "  sort_keys: true\n"
        "  show_hidden: true\n"
        "  include_schema_type_path: true\n"
        "  verbose: 2\n"
        "  debug: true\n"
        "  package_maps:\n"
        "    k8s: ../vendor/k8s\n"
        "kcl_options:\n"
        "  - key: key1\n"
        "    value: val1\n"
        "  - key: key2\n"
        "    value:\n"
        "      a: 1\n",
        encoding="utf-8",
    )
    # Sanity check: PyYAML must produce a dict (otherwise the test fixture
    # itself is malformed).
    parsed = yaml.safe_load(kcl_yaml.read_text(encoding="utf-8"))
    assert isinstance(parsed, dict)
    # The caller does not provide k_filename_list, so the settings file's
    # ``file`` entry is allowed to populate it.
    args = _to_args(ExecProgramOptions(settings_file=str(kcl_yaml)))[0]
    # Format and overrides come from the settings file.
    assert args.format == "json"
    assert list(args.overrides) == ['x.name="bob"']
    # Toggles are propagated.
    assert args.strict_range_check is True
    assert args.disable_none is True
    assert args.sort_keys is True
    assert args.show_hidden is True
    assert args.include_schema_type_path is True
    assert args.verbose == 2
    assert args.debug == 1
    # Package maps → external_pkgs.
    pkg_names = sorted(p.pkg_name for p in args.external_pkgs)
    assert pkg_names == ["k8s"]
    assert args.external_pkgs[0].pkg_path == "../vendor/k8s"
    # kcl_options → args. The mapping value is serialised to JSON.
    args_by_name = {a.name: a.value for a in args.args}
    assert args_by_name["key1"] == "val1"
    assert args_by_name["key2"] == '{"a": 1}'
    # The settings file's ``file`` entry populated the filename list.
    files = list(args.k_filename_list)
    assert any(p.endswith("main.k") for p in files), files


def test_apply_settings_user_overrides_win(tmp_path):
    """Fields explicitly provided via ``with_*`` override the settings file."""
    kcl_yaml = tmp_path / "kcl.yaml"
    kcl_yaml.write_text(
        "kcl_cli_configs:\n"
        "  output: yaml\n"
        "  disable_none: false\n",
        encoding="utf-8",
    )
    args = _to_args(
        ExecProgramOptions(
            k_filename_list=[str(tmp_path / "explicit.k")],
            settings_file=str(kcl_yaml),
            output_format="json",
            disable_none=True,
        )
    )[0]
    assert args.format == "json"
    assert args.disable_none is True
    # Caller's filename list replaces the settings file's (empty) one.
    assert list(args.k_filename_list) == [str(tmp_path / "explicit.k")]


def test_apply_settings_missing_file_is_silent(tmp_path):
    """A missing settings file does not raise — it is treated as empty."""
    args = _to_args(
        ExecProgramOptions(
            k_filename_list=[str(tmp_path / "x.k")],
            settings_file=str(tmp_path / "nope.yaml"),
        )
    )[0]
    assert list(args.k_filename_list) == [str(tmp_path / "x.k")]
    assert list(args.overrides) == []


def test_with_settings_option_records_path(tmp_path):
    """``with_settings`` populates ``opts.settings_file`` for later merging."""
    settings = str(tmp_path / "kcl.yaml")
    settings_file = settings  # noqa: F841 — kept for clarity
    opts = ExecProgramOptions(k_filename_list=["/tmp/x.k"])
    with_settings(settings)(opts)
    assert opts.settings_file == settings


# ---------------------------------------------------------------------------
# lint_path
# ---------------------------------------------------------------------------


def test_lint_path_reports_unused_import():
    """``lint_path`` surfaces lint messages for the given files."""
    results = lint_path(["./tests/test_data/lint_path/test-lint.k"])
    assert any("Module 'math' imported but unused" in r for r in results)


def test_lint_path_clean_file():
    """A file without lint issues yields an empty message list."""
    assert lint_path(["./tests/test_data/schema.k"]) == []


# ---------------------------------------------------------------------------
# format_path dry_run
# ---------------------------------------------------------------------------


def test_format_path_dry_run_does_not_rewrite(tmp_path):
    """``dry_run=True`` reports would-change files but leaves them untouched."""
    target = tmp_path / "messy.k"
    target.write_text("a   =   1\n", encoding="utf-8")

    changed = format_path(str(tmp_path), dry_run=True)
    assert any(p.endswith("messy.k") for p in changed)
    assert target.read_text(encoding="utf-8") == "a   =   1\n"

    # A real run rewrites the file and reports it again.
    changed = format_path(str(tmp_path))
    assert any(p.endswith("messy.k") for p in changed)
    assert target.read_text(encoding="utf-8") == "a = 1\n"

    # Once formatted, nothing is reported as changed.
    assert format_path(str(tmp_path), dry_run=True) == []


# ---------------------------------------------------------------------------
# with_options / with_error_format
# ---------------------------------------------------------------------------


def test_with_options_feeds_option_values(tmp_path):
    """``with_options`` maps ``-D key=value`` strings onto ``option("key")``."""
    path = tmp_path / "opts.k"
    path.write_text(
        'a = option("key1")\nb = option("key2", default="dft")\n',
        encoding="utf-8",
    )
    results, err = run(str(path), with_options(["key1=hello", "key2=world"]))
    assert err is None
    assert results.to_dict() == {"a": "hello", "b": "world"}

    # Defaults still apply for options the caller did not provide.
    results, err = run(str(path), with_options(["key1=hello"]))
    assert err is None
    assert results.to_dict() == {"a": "hello", "b": "dft"}


def test_with_options_parses_key_value_pairs():
    """``with_options`` keeps ``name=value`` pairs and skips malformed entries.

    Mirrors kcl-go's ``WithOptions`` guard ``strings.Index(kv, "=") > 0``:
    entries without ``=`` or with an empty key are dropped.
    """
    opts = ExecProgramOptions(k_filename_list=["/tmp/x.k"])
    with_options(["a=1", "b=", "=skipped", "noequals"])(opts)
    args, _ = _to_args(opts)
    assert [(a.name, a.value) for a in args.args] == [("a", "1"), ("b", "")]


def test_with_options_overrides_settings_file_options(tmp_path):
    """Explicit ``with_options`` replaces the settings file's ``kcl_options``."""
    pytest.importorskip("yaml")
    kcl_yaml = tmp_path / "kcl.yaml"
    kcl_yaml.write_text(
        "kcl_cli_configs:\n"
        "  files:\n"
        "    - opts.k\n"
        "kcl_options:\n"
        "  - key: key1\n"
        "    value: from_settings\n",
        encoding="utf-8",
    )
    opts = ExecProgramOptions(
        k_filename_list=[str(tmp_path / "opts.k")],
        settings_file=str(kcl_yaml),
    )
    with_options(["key1=from_cli"])(opts)
    args, _ = _to_args(opts)
    assert [(a.name, a.value) for a in args.args] == [("key1", "from_cli")]


def test_with_error_format_populates_proto_field():
    """``with_error_format`` lands in ``ExecProgramArgs.error_format``."""
    opts = ExecProgramOptions(k_filename_list=["/tmp/x.k"])
    with_error_format("sarif")(opts)
    args, _ = _to_args(opts)
    assert args.error_format == "sarif"
    # Unset stays unset (runtime default "pretty").
    args, _ = _to_args(ExecProgramOptions(k_filename_list=["/tmp/x.k"]))
    assert args.error_format == ""


def test_with_error_format_run_through(tmp_path):
    """The runtime honours a non-default error format on success and failure."""
    ok = tmp_path / "ok.k"
    ok.write_text("a = 1\n", encoding="utf-8")
    results, err = run(str(ok), with_error_format("short"))
    assert err is None
    assert results.to_dict() == {"a": 1}

    bad = tmp_path / "bad.k"
    bad.write_text("a = = =\n", encoding="utf-8")
    _, err = run(str(bad), with_error_format("short"))
    assert err is not None


# ---------------------------------------------------------------------------
# with_strict_range_check / with_fast_eval / with_verbose / with_debug /
# with_print_overrides_ast / with_sourcemap_output /
# with_external_pkg_name_and_path
# ---------------------------------------------------------------------------


def test_run_flag_options_populate_proto_fields():
    """Each option lands in its ``ExecProgramArgs`` field; unset stays unset."""
    opts = ExecProgramOptions(k_filename_list=["/tmp/x.k"])
    for opt in (
        with_strict_range_check(True),
        with_fast_eval(True),
        with_print_overrides_ast(True),
        with_verbose(2),
        with_debug(True),
        with_sourcemap_output("out.map"),
    ):
        opt(opts)
    args, _ = _to_args(opts)
    assert args.strict_range_check is True
    assert args.fast_eval is True
    assert args.print_override_ast is True
    assert args.verbose == 2
    assert args.debug == 1
    assert args.HasField("sourcemap_output")
    assert args.sourcemap_output == "out.map"

    args, _ = _to_args(ExecProgramOptions(k_filename_list=["/tmp/x.k"]))
    assert args.strict_range_check is False
    assert args.fast_eval is False
    assert args.print_override_ast is False
    assert args.verbose == 0
    assert args.debug == 0
    assert not args.HasField("sourcemap_output")


def test_run_flag_options_override_settings_file(tmp_path):
    """Explicit options win over the ``kcl.yaml`` values, even when falsy."""
    pytest.importorskip("yaml")
    kcl_yaml = tmp_path / "kcl.yaml"
    kcl_yaml.write_text(
        "kcl_cli_configs:\n"
        "  strict_range_check: true\n"
        "  verbose: 2\n"
        "  debug: true\n",
        encoding="utf-8",
    )
    opts = ExecProgramOptions(
        k_filename_list=[str(tmp_path / "x.k")], settings_file=str(kcl_yaml)
    )
    args, _ = _to_args(opts)
    assert (args.strict_range_check, args.verbose, args.debug) == (True, 2, 1)

    for opt in (with_strict_range_check(False), with_verbose(0), with_debug(0)):
        opt(opts)
    args, _ = _to_args(opts)
    assert (args.strict_range_check, args.verbose, args.debug) == (False, 0, 0)


def test_with_strict_range_check_rejects_32_bit_overflow(tmp_path):
    """Without the flag the value is 64-bit; with it the run fails."""
    path = tmp_path / "overflow.k"
    path.write_text("a = 2147483647 + 1\n", encoding="utf-8")
    results, err = run(str(path))
    assert err is None
    assert results.to_dict() == {"a": 2147483648}

    # The runtime reports the overflow in ``err_message`` and emits no
    # document.
    results, _ = run(str(path), with_strict_range_check(True))
    assert len(results) == 0


def test_with_fast_eval_run_through(tmp_path):
    """The fast evaluation mode produces the same result."""
    path = tmp_path / "main.k"
    path.write_text("a = 1\nb = [a, a + 1]\n", encoding="utf-8")
    results, err = run(str(path), with_fast_eval(True))
    assert err is None
    assert results.to_dict() == {"a": 1, "b": [1, 2]}


def test_with_print_overrides_ast_rewrites_source(tmp_path):
    """Overrides only touch the file when ``print_override_ast`` is set."""
    path = tmp_path / "main.k"
    source = 'schema A:\n    name: str\n\na = A {name = "x"}\n'
    path.write_text(source, encoding="utf-8")

    results, err = run(str(path), with_overrides(['a.name="y"']))
    assert err is None
    assert results.to_dict() == {"a": {"name": "y"}}
    assert path.read_text(encoding="utf-8") == source

    results, err = run(
        str(path), with_overrides(['a.name="y"']), with_print_overrides_ast(True)
    )
    assert err is None
    assert results.to_dict() == {"a": {"name": "y"}}
    assert 'a = A {name = "y"}' in path.read_text(encoding="utf-8")


def test_with_sourcemap_output_exposes_sourcemap(tmp_path):
    """``get_sourcemap`` returns the runtime's Source Map v3 document."""
    import json

    path = tmp_path / "main.k"
    path.write_text("a = 1\nb = {c = 2}\n", encoding="utf-8")
    results, err = run(str(path))
    assert err is None
    assert results.get_sourcemap() == ""

    map_path = str(tmp_path / "main.k.map")
    results, err = run(str(path), with_sourcemap_output(map_path))
    assert err is None
    assert results.to_dict() == {"a": 1, "b": {"c": 2}}
    sourcemap = json.loads(results.get_sourcemap())
    assert sourcemap["version"] == 3
    assert sourcemap["file"] == map_path
    assert any(source.endswith("main.k") for source in sourcemap["sources"])
    assert sourcemap["mappings"]


def test_with_external_pkg_name_and_path_resolves_imports():
    """Repeated name/path options accumulate like ``-E a=... -E b=...``."""
    root = pathlib.Path("./tests/test_data/get_schema_ty").resolve()
    results, err = run(
        str(root / "aaa" / "main.k"),
        with_external_pkg_name_and_path("bbb", str(root / "bbb")),
        with_external_pkg_name_and_path("ccc", str(root / "ccc")),
    )
    assert err is None
    assert results.to_dict() == {
        "a": {"name": "b instance in a"},
        "a_c": {"name": "c instance in a"},
    }


# ---------------------------------------------------------------------------
# with_include_schema_type_path / with_full_type_path (kcl-go's ``_type`` hook)
# ---------------------------------------------------------------------------


def _run_get_schema_ty(*opts):
    root = pathlib.Path("./tests/test_data/get_schema_ty").resolve()
    return run(
        str(root / "aaa" / "main.k"),
        with_external_pkg_name_and_path("bbb", str(root / "bbb")),
        with_external_pkg_name_and_path("ccc", str(root / "ccc")),
        *opts,
    )


def test_include_schema_type_path_shortens_type_to_schema_name():
    """Like kcl-go, ``_type`` holds the bare schema name by default."""
    results, err = _run_get_schema_ty(with_include_schema_type_path(True))
    assert err is None
    expected = {
        "a": {"name": "b instance in a", "_type": "B"},
        "a_c": {"name": "c instance in a", "_type": "C"},
    }
    assert results.to_dict() == expected
    assert json.loads(results.json_string()) == expected
    assert results.yaml_string() == (
        "a:\n  name: b instance in a\n  _type: B\n"
        "a_c:\n  name: c instance in a\n  _type: C"
    )
    # The raw results stay as the runtime emitted them.
    assert '"_type": "bbb.B"' in results.get_raw_json_result()
    assert "_type: bbb.B" in results.get_raw_yaml_result()


def test_with_full_type_path_keeps_package_path():
    """``with_full_type_path`` keeps the path and implies the type paths."""
    results, err = _run_get_schema_ty(with_full_type_path(True))
    assert err is None
    assert results.to_dict() == {
        "a": {"name": "b instance in a", "_type": "bbb.B"},
        "a_c": {"name": "c instance in a", "_type": "ccc.C"},
    }
    assert results.yaml_string() == results.get_raw_yaml_result()

    results, err = _run_get_schema_ty(
        with_include_schema_type_path(True), with_full_type_path(False)
    )
    assert err is None
    assert results.first().get("a._type") == "B"


def test_full_type_path_turns_on_include_schema_type_path():
    """Like kcl-go, ``with_full_type_path(True)`` wins over an explicit
    ``with_include_schema_type_path(False)``."""
    opts = ExecProgramOptions(k_filename_list=["/tmp/x.k"])
    with_include_schema_type_path(False)(opts)
    with_full_type_path(True)(opts)
    args, _ = _to_args(opts)
    assert args.include_schema_type_path is True

    args, _ = _to_args(ExecProgramOptions(k_filename_list=["/tmp/x.k"]))
    assert args.include_schema_type_path is False


@pytest.mark.parametrize("output_format", [None, "json", "yaml"])
def test_type_paths_shortened_in_nested_lists(tmp_path, output_format):
    """Schema instances inside lists are shortened too, in every format."""
    if output_format == "yaml":
        # A YAML-only result is decoded from its YAML, which needs PyYAML
        # for lists of mappings.
        pytest.importorskip("yaml")
    (tmp_path / "kcl.mod").write_text('[package]\nname = "app"\n', encoding="utf-8")
    (tmp_path / "sub").mkdir()
    (tmp_path / "sub" / "models.k").write_text(
        "schema Port:\n    port: int = 80\n\n"
        "schema Service:\n    name: str\n    ports: [Port] = [Port {}]\n",
        encoding="utf-8",
    )
    path = tmp_path / "main.k"
    path.write_text(
        'import sub\n\nsvc = sub.Service {name = "a"}\n'
        "lst = [sub.Port {port = 1}, {plain = 1}]\n",
        encoding="utf-8",
    )
    opts = [with_include_schema_type_path(True)]
    if output_format:
        opts.append(with_output_format(output_format))
    results, err = run(str(path), *opts)
    assert err is None
    expected = {
        "svc": {"name": "a", "ports": [{"port": 80, "_type": "Port"}], "_type": "Service"},
        "lst": [{"port": 1, "_type": "Port"}, {"plain": 1}],
    }
    assert results.to_dict() == expected
    assert json.loads(results.json_string()) == expected
    if output_format != "json":
        assert results.yaml_string() == (
            "svc:\n  name: a\n  ports:\n  - port: 80\n    _type: Port\n"
            "  _type: Service\nlst:\n- port: 1\n  _type: Port\n- plain: 1"
        )


def test_type_paths_without_package_keep_runtime_rendering(tmp_path):
    """A document with no qualified ``_type`` is not rendered again."""
    path = tmp_path / "main.k"
    path.write_text(
        "schema A:\n    s: str = 'multi\\nline'\n\na = A {}\n", encoding="utf-8"
    )
    results, err = run(str(path), with_include_schema_type_path(True))
    assert err is None
    assert results.to_dict() == {"a": {"s": "multi\nline", "_type": "A"}}
    assert results.yaml_string() == results.get_raw_yaml_result()


def test_settings_include_schema_type_path_shortens_type(tmp_path):
    """``include_schema_type_path: true`` in ``kcl.yaml`` gets the hook too."""
    pytest.importorskip("yaml")
    (tmp_path / "kcl.yaml").write_text(
        "kcl_cli_configs:\n  include_schema_type_path: true\n", encoding="utf-8"
    )
    root = pathlib.Path("./tests/test_data/get_schema_ty").resolve()
    results, err = run(
        str(root / "aaa" / "main.k"),
        with_settings(str(tmp_path / "kcl.yaml")),
        with_external_pkg_name_and_path("bbb", str(root / "bbb")),
        with_external_pkg_name_and_path("ccc", str(root / "ccc")),
    )
    assert err is None
    assert results.first().get("a._type") == "B"


@pytest.mark.parametrize(
    "value",
    [
        {"_type": "B", "s": "hello world", "u": "ünï", "path": "a/b.c-d"},
        {"y": "y", "no": "No", "null": None, "num": "123", "date": "2001-12-14"},
        {"colon": "a: b", "hash": "#x", "dash": "-x", "lead": " x", "end": "x "},
        {"quote": "it's", "nl": "multi\nline", "tab": "a\tb", "nel": "a\x85b"},
        {"emoji": "😀\x01", "floats": [1.5, 1e20, float("inf")], "empty": [{}, []]},
        {"nested": [[1, [2]], {"k": [{"a": None}]}], "": "", "bool": True},
    ],
)
def test_rendered_yaml_reads_back_as_the_same_value(value):
    """A re-rendered document loads back unchanged in a YAML reader."""
    yaml = pytest.importorskip("yaml")
    assert yaml.safe_load("\n".join(_yaml_lines(value))) == value


# ---------------------------------------------------------------------------
# get_full_schema_type / get_full_schema_type_mapping / ..._under_path
# ---------------------------------------------------------------------------


def test_get_full_schema_type_mapping():
    """The mapping variant returns schema name -> KclType for a file list."""
    pkg = pathlib.Path("./tests/test_data/get_schema_ty/bbb").resolve()
    mapping = get_full_schema_type_mapping([str(pkg)])
    assert set(mapping.keys()) == {"B"}
    assert mapping["B"].type == "schema"
    assert mapping["B"].properties["name"].type == "str"


def test_get_full_schema_type():
    """The values variant flattens the mapping (kcl-go ``getValues``)."""
    pkg = pathlib.Path("./tests/test_data/get_schema_ty/bbb").resolve()

    all_types = get_full_schema_type([str(pkg)])
    assert [t.schema_name for t in all_types] == ["B"]

    named = get_full_schema_type([str(pkg)], "B")
    assert [t.schema_name for t in named] == ["B"]

    missing = get_full_schema_type([str(pkg)], "Nope")
    assert missing == []


def test_get_full_schema_type_resolves_external_pkgs():
    """``with_external_pkgs`` lets the file list pull in dependency schemas."""
    root = pathlib.Path("./tests/test_data/get_schema_ty").resolve()
    mapping = get_full_schema_type_mapping(
        [str(root / "aaa")],
        "",
        with_external_pkgs(
            [
                ExternalPkg(pkg_name="bbb", pkg_path=str(root / "bbb")),
                ExternalPkg(pkg_name="ccc", pkg_path=str(root / "ccc")),
            ]
        ),
    )
    # The mapping is keyed by top-level name; each value carries the schema
    # type resolved from the external package.
    assert set(mapping.keys()) == {"a", "a_c"}
    assert mapping["a"].schema_name == "B"
    assert mapping["a"].pkg_path == "bbb"
    assert mapping["a_c"].schema_name == "C"
    assert mapping["a_c"].pkg_path == "ccc"


def test_get_full_schema_type_mapping_under_path():
    """Under-path mapping is keyed by package with correct pkgpath/base."""
    root = pathlib.Path("./tests/test_data/get_schema_ty_under_path").resolve()
    mapping = get_full_schema_type_mapping_under_path(
        [str(root / "aaa")],
        "",
        with_external_pkgs(
            [ExternalPkg(pkg_name="bbb", pkg_path=str(root / "bbb"))]
        ),
    )

    assert "__main__" in mapping
    assert "bbb" in mapping

    main_schemas = {s.schema_name: s for s in mapping["__main__"].schema_type}
    assert "A" in main_schemas

    bbb_schemas = {s.schema_name: s for s in mapping["bbb"].schema_type}
    assert {"Base", "B"} <= set(bbb_schemas)
    # Regression for https://github.com/kcl-lang/kcl/issues/1546: schemas
    # from the dependency keep their own pkgpath and base schema.
    assert bbb_schemas["Base"].pkg_path == "bbb"
    assert bbb_schemas["B"].pkg_path == "bbb"
    assert bbb_schemas["B"].HasField("base_schema")
    assert bbb_schemas["B"].base_schema.schema_name == "Base"
    assert bbb_schemas["B"].base_schema.pkg_path == "bbb"


def test_get_full_schema_type_mapping_under_path_schema_name_filter():
    """A non-empty ``schema_name`` filters across every package."""
    root = pathlib.Path("./tests/test_data/get_schema_ty_under_path").resolve()
    mapping = get_full_schema_type_mapping_under_path(
        [str(root / "aaa")],
        "B",
        with_external_pkgs(
            [ExternalPkg(pkg_name="bbb", pkg_path=str(root / "bbb"))]
        ),
    )
    total = sum(len(s.schema_type) for s in mapping.values())
    assert total == 1
    bbb_schemas = {s.schema_name: s for s in mapping["bbb"].schema_type}
    assert "B" in bbb_schemas
    assert "Base" not in bbb_schemas


# ---------------------------------------------------------------------------
# validate / validate_code with ValidateOptions
# ---------------------------------------------------------------------------


_PERSON_AND_PET = (
    "schema Person:\n"
    "    name: str\n"
    "    age: int\n"
    "    check:\n"
    "        0 < age < 120\n"
    "\n"
    "schema Pet:\n"
    "    kind: str\n"
)


def test_validate_code_rejects_invalid_data():
    """Data that fails the schema's ``check`` block validates to ``False``."""
    assert validate_code('{"name": "Alice", "age": 10}', _PERSON_AND_PET) is True
    assert validate_code('{"name": "Alice", "age": 1000}', _PERSON_AND_PET) is False


def test_validate_code_schema_option_selects_the_schema():
    """Without ``schema`` the data is checked against the first schema."""
    pet = '{"kind": "cat"}'
    assert validate_code(pet, _PERSON_AND_PET) is False
    assert validate_code(pet, _PERSON_AND_PET, opts=ValidateOptions(schema="Pet")) is True
    assert validate_code(pet, _PERSON_AND_PET, opts=ValidateOptions(schema="Person")) is False
    assert validate_code(pet, _PERSON_AND_PET, opts=ValidateOptions(schema="Missing")) is False


def test_validate_code_attribute_name_option():
    """The data is assigned to ``attribute_name`` in the generated program,
    so a name the code already defines is rejected."""
    code = "value = 1\n\nschema Pet:\n    kind: str\n"
    pet = '{"kind": "cat"}'
    clash = ValidateOptions(schema="Pet", attribute_name="value")
    assert validate_code(pet, code, opts=clash) is False
    free = ValidateOptions(schema="Pet", attribute_name="pet")
    assert validate_code(pet, code, opts=free) is True


def test_validate_code_format_option():
    """``opts.format`` picks the data format; the ``format`` argument wins."""
    yaml_pet = "kind: cat\n"
    as_json = ValidateOptions(schema="Pet", format="json")
    assert validate_code(yaml_pet, _PERSON_AND_PET, opts=ValidateOptions(schema="Pet")) is True
    assert validate_code(yaml_pet, _PERSON_AND_PET, opts=as_json) is False
    assert validate_code(yaml_pet, _PERSON_AND_PET, "yaml", as_json) is True


def test_validate_code_external_pkgs_option():
    """``external_pkgs`` resolves the packages the schema code imports."""
    bbb = pathlib.Path("./tests/test_data/get_schema_ty/bbb").resolve()
    code = "import bbb\n\nschema Owner:\n    pet: bbb.B\n"
    data = '{"pet": {"name": "rex"}}'
    assert validate_code(data, code, opts=ValidateOptions(schema="Owner")) is False
    opts = ValidateOptions(
        schema="Owner",
        external_pkgs=[ExternalPkg(pkg_name="bbb", pkg_path=str(bbb))],
    )
    assert validate_code(data, code, opts=opts) is True


def test_validate_resolves_imports_relative_to_the_schema_file(tmp_path):
    """The schema file is passed by path, so its relative imports resolve."""
    (tmp_path / "helper.k").write_text("type Port = int\n", encoding="utf-8")
    schema = tmp_path / "service.k"
    schema.write_text(
        "import .helper\n\nschema Service:\n    port: helper.Port\n",
        encoding="utf-8",
    )
    data = tmp_path / "service.yaml"
    data.write_text("port: 80\n", encoding="utf-8")
    assert validate(str(data), str(schema)) is True
    data.write_text('port: "80"\n', encoding="utf-8")
    assert validate(str(data), str(schema)) is False


def test_validate_sees_the_kcl_mod_package_of_the_schema_file(tmp_path):
    """Inside a ``kcl.mod`` package, sibling files' declarations are visible."""
    pkg = tmp_path / "pkg"
    pkg.mkdir()
    (pkg / "kcl.mod").write_text(
        '[package]\nname = "pkg"\nversion = "0.0.1"\n', encoding="utf-8"
    )
    (pkg / "app.k").write_text(
        "schema App:\n    name: str\n    replicas: Replicas\n", encoding="utf-8"
    )
    (pkg / "types.k").write_text("type Replicas = int\n", encoding="utf-8")
    data = tmp_path / "app.json"
    data.write_text('{"name": "web", "replicas": 2}', encoding="utf-8")
    opts = ValidateOptions(schema="App", format="json")
    assert validate(str(data), str(pkg / "app.k"), opts) is True
    # ``os.PathLike`` paths work as well.
    assert validate(data, pkg / "app.k", opts) is True


def test_validate_missing_schema_file_raises(tmp_path):
    """A missing schema file is an error, not a failed validation."""
    data = tmp_path / "data.json"
    data.write_text("{}", encoding="utf-8")
    with pytest.raises(FileNotFoundError):
        validate(str(data), str(tmp_path / "missing.k"))


# ---------------------------------------------------------------------------
# test() — KCL unit test runner
# ---------------------------------------------------------------------------


def test_test_runs_kcl_unit_tests():
    """``test(TestOptions(...))`` runs KCL ``*_test.k`` cases via the facade."""
    result = kcl_test(KCLTestOptions(pkg_list=["./tests/test_data/testing/..."]))
    assert len(result.info) == 2
    for case in result.info:
        assert case.error == ""


def test_test_run_regexp_filter():
    """``run_regexp`` selects a subset of the discovered test cases."""
    result = kcl_test(
        KCLTestOptions(
            pkg_list=["./tests/test_data/testing/..."], run_regexp="test_func_0"
        )
    )
    assert len(result.info) == 1
    assert result.info[0].name == "test_func_0"


def test_test_accepts_raw_test_args():
    """A raw ``TestArgs`` proto keeps the original facade passthrough working."""
    from kcl_lib.api.spec_pb2 import TestArgs

    result = kcl_test(TestArgs(pkg_list=["./tests/test_data/testing/..."]))
    assert len(result.info) == 2

# ---------------------------------------------------------------------------
# generate_* / format_test_report pass-through facades
# ---------------------------------------------------------------------------


def test_generate_toml():
    """``generate_toml`` serializes the evaluated program result to TOML."""
    result = generate_toml(
        GenerateTomlArgs(exec_args=ExecProgramArgs(k_code_list=["a = {b = 1, c = [1, 2]}"]))
    )
    assert "[a]" in result.toml
    assert "b = 1" in result.toml


def test_generate_toml_sort_keys():
    """``sort_keys=True`` sorts the TOML keys (source order keeps ``c`` first)."""
    plain = generate_toml(
        GenerateTomlArgs(exec_args=ExecProgramArgs(k_code_list=["a = {c = [1, 2], b = 1}"]))
    )
    assert plain.toml.index("c") < plain.toml.index("b = 1")

    sorted_result = generate_toml(
        GenerateTomlArgs(
            exec_args=ExecProgramArgs(k_code_list=["a = {c = [1, 2], b = 1}"]),
            sort_keys=True,
        )
    )
    assert sorted_result.toml.index("b = 1") < sorted_result.toml.index("c")


def test_generate_kcl():
    """``generate_kcl`` converts inline JSON data to KCL source."""
    result = generate_kcl(GenerateKclArgs(source='{"a": {"b": 1}}'))
    assert "a = {" in result.kcl
    assert "b = 1" in result.kcl


def test_generate_kcl_infers_format_from_filename():
    """A ``.yaml`` filename selects the YAML parser without an explicit format."""
    result = generate_kcl(GenerateKclArgs(source="a:\n  b: 1\n", filename="data.yaml"))
    assert "a = {" in result.kcl
    assert "b = 1" in result.kcl


@pytest.fixture(scope="module")
def schema_pkg(tmp_path_factory):
    """Package with two schemas, one referencing the other."""
    root = tmp_path_factory.mktemp("schema_pkg")
    (root / "kcl.mod").write_text(
        '[package]\nname = "schema_pkg"\nedition = "0.1.0"\nversion = "0.1.0"\n',
        encoding="utf-8",
    )
    main = root / "main.k"
    main.write_text(
        "schema Container:\n"
        "    name: str\n"
        "    image: Image\n"
        "\n"
        "schema Image:\n"
        "    repo: str\n"
        "    tag: str\n",
        encoding="utf-8",
    )
    return str(root), str(main)


def test_generate_openapi(schema_pkg):
    """``generate_openapi`` exports the package schemas as an OpenAPI v3 spec."""
    _, main = schema_pkg
    result = generate_openapi(
        GenerateOpenAPIArgs(parse_args=ParseProgramArgs(paths=[main]), version="v3")
    )
    assert '"openapi": "3.0.0"' in result.spec
    assert "Container" in result.spec
    assert "Image" in result.spec


def test_generate_openapi_v2(schema_pkg):
    """``version="v2"`` switches the export to a Swagger 2.0 spec."""
    _, main = schema_pkg
    result = generate_openapi(
        GenerateOpenAPIArgs(parse_args=ParseProgramArgs(paths=[main]), version="v2")
    )
    assert '"swagger": "2.0"' in result.spec


def test_generate_proto(schema_pkg):
    """``generate_proto`` exports the package schemas as proto3 messages."""
    _, main = schema_pkg
    result = generate_proto(
        GenerateProtoArgs(
            parse_args=ParseProgramArgs(paths=[main]), package="example.v1"
        )
    )
    assert 'syntax = "proto3";' in result.proto
    assert "package example.v1;" in result.proto
    assert "message Container" in result.proto
    assert "message Image" in result.proto


def test_generate_doc(schema_pkg):
    """``generate_doc`` renders Markdown documentation for the schemas."""
    _, main = schema_pkg
    result = generate_doc(
        GenerateDocArgs(parse_args=ParseProgramArgs(paths=[main]), format="md")
    )
    assert "## " in result.content
    assert "Container" in result.content
    assert "Image" in result.content


def test_format_test_report():
    """``format_test_report`` pretty-prints pass/fail cases with summary lines."""
    from kcl_lib.api.spec_pb2 import TestCaseInfo, TestResult

    result = TestResult(
        info=[
            TestCaseInfo(name="test_ok", error="", duration=1500, log_message=""),
            TestCaseInfo(
                name="test_bad",
                error="Error: assert failed",
                duration=2500,
                log_message="",
            ),
        ]
    )
    report = format_test_report(FormatTestReportArgs(result=result)).report
    assert "test_ok: PASS (1ms)" in report
    assert "test_bad: FAIL (2ms)" in report
    assert "PASS: 1/2" in report
    assert "FAIL: 1/2" in report
    assert "-" * 80 in report
