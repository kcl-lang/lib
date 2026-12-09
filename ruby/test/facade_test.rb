# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "stringio"
require "tmpdir"

require "kcl_lib"

class FacadeTest < Minitest::Test
  # `api_test.rb` defines a top-level TEST_FILE constant; keep this one
  # class-local to avoid the "already initialized constant" warning.
  SCHEMA_FILE = "./test_data/schema.k"
  SETTINGS_DIR = "./test_data/facade_settings"
  SETTINGS_FILE = "./test_data/facade_settings/kcl.yaml"
  SETTINGS_FLAGS_FILE = "./test_data/facade_settings/kcl_flags.yaml"

  # -------------------------------------------------------------------------
  # Kcl.run / Kcl.run_files
  # -------------------------------------------------------------------------

  def test_run_with_code
    results = KclLib::Kcl.run("a = 1")
    assert_kind_of KclLib::KclResultList, results
    assert_equal 1, results.length
    assert_equal 1, results.first.get("a")
  end

  def test_run_with_files
    results = KclLib::Kcl.run_files(TEST_FILE)
    assert_equal 2, results.first.get("app.replicas")
  end

  def test_run_accepts_array_for_files
    results = KclLib::Kcl.run_files([TEST_FILE])
    assert_equal 2, results.first.get("app.replicas")
  end

  def test_run_raises_on_error
    error = assert_raises(KclLib::KclError) { KclLib::Kcl.run("a = undefined_name + 1") }
    assert_match(/name 'undefined_name' is not defined/, error.message)
  end

  def test_run_raises_on_missing_file
    assert_raises(KclLib::KclError) { KclLib::Kcl.run_files("file_not_found") }
  end

  def test_run_with_no_input_raises
    # A run with neither code nor files is a facade-level programming error.
    assert_raises(KclLib::KclError) { KclLib::Kcl.exec }
  end

  def test_run_with_overrides
    results = KclLib::Kcl.run_files(TEST_FILE, overrides: ["app.replicas=5"])
    assert_equal 5, results.first.get("app.replicas")
  end

  def test_run_with_args_string_form
    results = KclLib::Kcl.run('env = option("env")', args: ["env=prod"])
    assert_equal "prod", results.first.get("env")
  end

  def test_run_with_args_hash_form
    results = KclLib::Kcl.run('env = option("env")', args: [{ name: "env", value: "staging" }])
    assert_equal "staging", results.first.get("env")
  end

  def test_run_with_args_skips_malformed_specs
    # Mirrors kcl-go's `strings.Index(kv, "=") > 0` guard: entries without "="
    # or starting with "=" are dropped rather than raising.
    results = KclLib::Kcl.run('env = option("env")', args: ["no_equals", "=leading", "env=ok"])
    assert_equal "ok", results.first.get("env")
  end

  def test_run_with_sort_keys
    results = KclLib::Kcl.run("a = 2\nb = 1", sort_keys: true)
    assert_equal ["a", "b"], results.first.to_map.keys
  end

  def test_run_with_disable_none
    results = KclLib::Kcl.run("a = 1\nb = None", disable_none: true)
    refute results.first.to_map.key?("b")
  end

  def test_run_rejects_non_string_code
    assert_raises(KclLib::KclError) { KclLib::Kcl.run(42) }
  end

  def test_run_rejects_non_string_files
    assert_raises(KclLib::KclError) { KclLib::Kcl.run_files(42) }
  end

  # -------------------------------------------------------------------------
  # KclResult
  # -------------------------------------------------------------------------

  def test_result_get_dotted_path
    result = KclLib::Kcl.run("app = {replicas = 2, name = \"web\"}").first
    assert_equal 2, result.get("app.replicas")
    assert_equal "web", result.get("app.name")
  end

  def test_result_get_missing_path_returns_default
    result = KclLib::Kcl.run("a = 1").first
    assert_nil result.get("missing")
    assert_equal :fallback, result.get("a.b.c", :fallback)
  end

  def test_result_get_indexes_lists
    result = KclLib::Kcl.run("items = [{name = \"web\"}, {name = \"api\"}]").first
    assert_equal "web", result.get("items.0.name")
    assert_equal "api", result.get("items.1.name")
    assert_nil result.get("items.9.name")
  end

  def test_result_yaml_document
    result = KclLib::Kcl.run_files(TEST_FILE).first
    assert_equal "app:\n  replicas: 2", result.yaml_document
  end

  def test_result_to_map
    result = KclLib::Kcl.run("a = 1").first
    assert_equal({ "a" => 1 }, result.to_map)
  end

  def test_result_to_list_raises_on_non_list
    result = KclLib::Kcl.run("a = 1").first
    assert_raises(KclLib::KclError) { result.to_list }
  end

  # -------------------------------------------------------------------------
  # KclResult typed getters (mirrors kcl-go's Get(key, &target))
  # -------------------------------------------------------------------------

  def test_get_int
    result = KclLib::Kcl.run("a = 3").first
    assert_equal 3, result.get_int("a")
  end

  def test_get_int_raises_on_type_mismatch
    result = KclLib::Kcl.run('a = "x"').first
    error = assert_raises(KclLib::KclError) { result.get_int("a") }
    assert_match(/failed to convert/, error.message)
  end

  def test_get_int_raises_on_missing_path
    result = KclLib::Kcl.run("a = 3").first
    assert_raises(KclLib::KclError) { result.get_int("missing") }
  end

  def test_get_float_widens_int
    result = KclLib::Kcl.run("a = 3").first
    assert_in_delta 3.0, result.get_float("a")
  end

  def test_get_float_on_float
    result = KclLib::Kcl.run("a = 3.5").first
    assert_in_delta 3.5, result.get_float("a")
  end

  def test_get_str
    result = KclLib::Kcl.run('a = "hello"').first
    assert_equal "hello", result.get_str("a")
  end

  def test_get_bool
    result = KclLib::Kcl.run("a = True").first
    assert_equal true, result.get_bool("a")
  end

  def test_get_as_with_nested_path
    result = KclLib::Kcl.run("app = {replicas = 2}").first
    assert_equal 2, result.get_int("app.replicas")
  end

  def test_get_as_accepts_alternate_types
    result = KclLib::Kcl.run("a = True").first
    assert_equal true, result.get_as("a", [TrueClass, FalseClass])
  end

  def test_get_returns_nil_for_explicit_null
    result = KclLib::Kcl.run("a = None").first
    assert_nil result.get("a")
    # But the path does exist, so the strict getter finds it.
    assert_raises(KclLib::KclError) { result.get_int("a") }
  end

  def test_result_type_name
    assert_equal "map", KclLib::Kcl.run("a = 1").first.type_name
  end

  # -------------------------------------------------------------------------
  # KclResultList
  # -------------------------------------------------------------------------

  def test_result_list_first_and_last
    results = KclLib::Kcl.run_files(TEST_FILE)
    assert_equal results[0], results.first
    assert_equal results[-1], results.last
  end

  def test_result_list_is_an_array
    results = KclLib::Kcl.run_files(TEST_FILE)
    assert_kind_of Array, results
    assert_kind_of KclLib::KclResult, results.map(&:itself).first
  end

  def test_result_list_raw_results_and_log_message
    results = KclLib::Kcl.run("print(\"hello\")\na = 1")
    assert_equal "a: 1", results.raw_yaml_result
    assert_equal '{"a": 1}', results.raw_json_result
    assert_equal "hello\n", results.log_message
  end

  def test_result_list_without_documents_keeps_the_reply
    results = KclLib::Kcl.run("a = 1", compile_only: true)
    assert_empty results
    assert_equal "", results.raw_yaml_result
    assert_equal "", results.log_message
    assert_equal "", results.sourcemap
  end

  # -------------------------------------------------------------------------
  # :settings (kcl.yaml files, kcl-go WithSettings)
  # -------------------------------------------------------------------------

  def test_run_files_with_settings
    results = KclLib::Kcl.run_files([], settings: SETTINGS_FILE, work_dir: SETTINGS_DIR)
    assert_equal 1, results.length
    result = results.first
    # `files` names the entry file, `kcl_options` feed option(), the
    # override applies and `disable_none` drops `empty`.
    assert_equal "prod", result.get_str("app.env")
    assert_equal 3, result.get_int("app.replicas")
    assert_equal "from-settings", result.get_str("app.name")
    refute result.to_map.key?("empty")
  end

  def test_settings_accepts_an_array
    results = KclLib::Kcl.run_files([], settings: [SETTINGS_FILE], work_dir: SETTINGS_DIR)
    assert_equal "prod", results.first.get_str("app.env")
  end

  def test_settings_maps_every_flag
    args = KclLib::Options.build(code: "a = 1", settings: SETTINGS_FLAGS_FILE)
    assert_equal "json", args.format
    assert_equal ["app"], args.path_selector.to_a
    assert args.strict_range_check
    assert args.sort_keys
    assert args.show_hidden
    assert args.include_schema_type_path
    assert args.fast_eval
    assert_equal 2, args.verbose
    assert_equal 1, args.debug
  end

  def test_settings_come_before_explicit_list_options
    args = KclLib::Options.build(
      settings: SETTINGS_FILE, work_dir: SETTINGS_DIR,
      files: "extra.k", overrides: ["app.replicas=7"], args: ["env=staging"]
    )
    assert_equal File.realpath("main.k", SETTINGS_DIR), File.realpath(args.k_filename_list[0])
    assert_equal "extra.k", args.k_filename_list[1]
    assert_equal ['app.name="from-settings"', "app.replicas=7"], args.overrides.to_a
    # The runtime renders the `kcl_options` values as KCL literals.
    assert_equal [%w[env "prod"], %w[replicas 3], %w[env staging]],
                 args.args.map { |arg| [arg.name, arg.value] }
  end

  def test_explicit_options_win_over_settings
    results = KclLib::Kcl.run_files(
      [], settings: SETTINGS_FILE, work_dir: SETTINGS_DIR, disable_none: false, overrides: ["app.replicas=7"]
    )
    result = results.first
    # An explicit `false` turns the file's flag back off.
    assert result.to_map.key?("empty")
    # Both the file's override and the explicit one apply.
    assert_equal "from-settings", result.get_str("app.name")
    assert_equal 7, result.get_int("app.replicas")

    scalars = KclLib::Options.build(code: "a = 1", settings: SETTINGS_FLAGS_FILE, format: "yaml", sort_keys: false)
    assert_equal "yaml", scalars.format
    refute scalars.sort_keys
  end

  def test_explicit_args_win_over_settings_options_for_their_key_only
    results = KclLib::Kcl.run_files([], settings: SETTINGS_FILE, work_dir: SETTINGS_DIR, args: ["env=staging"])
    assert_equal "staging", results.first.get_str("app.env")
    assert_equal 3, results.first.get_int("app.replicas")
  end

  def test_settings_missing_file_raises
    error = assert_raises(KclLib::KclError) do
      KclLib::Kcl.run("a = 1", settings: "./test_data/facade_settings/missing.yaml")
    end
    assert_match(/no such file/, error.message)
  end

  def test_settings_invalid_file_raises
    Dir.mktmpdir do |dir|
      path = File.join(dir, "kcl.yaml")
      File.write(path, "kcl_cli_configs: [unclosed\n")
      error = assert_raises(KclLib::KclError) { KclLib::Kcl.run("a = 1", settings: path) }
      assert_match(/invalid setting file format/, error.message)
    end
  end

  def test_settings_rejects_non_string
    assert_raises(KclLib::KclError) { KclLib::Kcl.run("a = 1", settings: 42) }
  end

  # -------------------------------------------------------------------------
  # :logger (kcl-go WithLogger)
  # -------------------------------------------------------------------------

  def test_logger_writes_print_output_to_an_io
    io = StringIO.new
    results = KclLib::Kcl.run("print(\"hello\")\na = 1", logger: io)
    assert_equal "hello\n", io.string
    assert_equal 1, results.first.get("a")
  end

  def test_logger_calls_a_callable
    messages = []
    KclLib::Kcl.run("print(\"hello\")\na = 1", logger: ->(message) { messages << message })
    assert_equal ["hello\n"], messages
  end

  def test_logger_receives_the_log_of_a_failed_run
    io = StringIO.new
    error = assert_raises(KclLib::KclError) do
      KclLib::Kcl.run("print(\"before\")\nassert False, \"boom\"", logger: io)
    end
    assert_equal "before\n", io.string
    assert_match(/boom/, error.message)
  end

  def test_logger_is_not_called_without_log_output
    KclLib::Kcl.run("a = 1", logger: ->(message) { flunk "unexpected log #{message.inspect}" })
  end

  def test_logger_rejects_objects_without_write_or_call
    error = assert_raises(KclLib::KclError) { KclLib::Kcl.run("a = 1", logger: 42) }
    assert_match(/logger must respond to #write or #call/, error.message)
  end

  # -------------------------------------------------------------------------
  # :sourcemap_output / :fast_eval
  # -------------------------------------------------------------------------

  def test_sourcemap_output
    Dir.mktmpdir do |dir|
      path = File.join(dir, "schema.k.map")
      results = KclLib::Kcl.run_files(TEST_FILE, sourcemap_output: path)
      sourcemap = JSON.parse(results.sourcemap)
      assert_equal 3, sourcemap["version"]
      assert_equal path, sourcemap["file"]
      assert_equal [File.realpath(TEST_FILE)], sourcemap["sources"].map { |source| File.realpath(source) }
      refute_empty sourcemap["mappings"]
    end
  end

  def test_sourcemap_is_empty_without_the_option
    assert_equal "", KclLib::Kcl.run_files(TEST_FILE).sourcemap
  end

  def test_sourcemap_is_empty_for_json_output
    assert_equal "", KclLib::Kcl.run_files(TEST_FILE, sourcemap_output: "schema.k.map", format: "json").sourcemap
  end

  def test_fast_eval
    assert KclLib::Options.build(code: "a = 1", fast_eval: true).fast_eval
    refute KclLib::Options.build(code: "a = 1").fast_eval
    assert_equal 2, KclLib::Kcl.run_files(TEST_FILE, fast_eval: true).first.get("app.replicas")
  end

  # -------------------------------------------------------------------------
  # Kcl.validate
  # -------------------------------------------------------------------------

  def test_validate_success
    code = "schema Person:\n    name: str\n    age: int\n    check:\n        0 < age < 120\n"
    assert KclLib::Kcl.validate(code, '{"name": "Alice", "age": 10}')
  end

  def test_validate_raises_on_check_failure
    code = "schema Person:\n    name: str\n    age: int\n    check:\n        0 < age < 120\n"
    error = assert_raises(KclLib::KclError) do
      KclLib::Kcl.validate(code, '{"name": "Alice", "age": 1110}')
    end
    refute_empty error.message
  end

  def test_validate_with_yaml_format
    code = "schema Person:\n    name: str\n"
    assert KclLib::Kcl.validate(code, "name: Alice", format: "yaml")
  end

  # -------------------------------------------------------------------------
  # Kcl.split_documents
  # -------------------------------------------------------------------------

  def test_split_documents
    assert_equal ["a: 1", "b: 2"], KclLib::Kcl.split_documents("a: 1\n---\nb: 2\n")
  end

  def test_split_documents_allows_trailing_space
    assert_equal ["a: 1", "c: 3"], KclLib::Kcl.split_documents("a: 1\n--- \nc: 3")
  end

  def test_split_documents_allows_comment
    assert_equal ["a: 1", "c: 3"], KclLib::Kcl.split_documents("a: 1\n--- # trailing\nc: 3")
  end

  def test_split_documents_empty
    assert_equal [], KclLib::Kcl.split_documents("")
    assert_equal [], KclLib::Kcl.split_documents(nil)
  end

  def test_split_documents_drops_empty_documents
    assert_equal ["a: 1"], KclLib::Kcl.split_documents("---\na: 1\n---\n")
  end

  def test_split_documents_single_document
    assert_equal ["a: 1"], KclLib::Kcl.split_documents("a: 1")
  end

  def test_split_documents_raises_on_content_after_separator
    error = assert_raises(KclLib::KclError) do
      KclLib::Kcl.split_documents("a: 1\n--- b: 2\n")
    end
    assert_match(/invalid document separator/, error.message)
  end

  def test_split_documents_handles_crlf
    assert_equal ["a: 1", "b: 2"], KclLib::Kcl.split_documents("a: 1\r\n---\r\nb: 2\r\n")
  end

  # -------------------------------------------------------------------------
  # Multi-document streams: the JSON stream only holds the mappings
  # -------------------------------------------------------------------------

  def run_stream(items, **options)
    KclLib::Kcl.run("import manifests\nmanifests.yaml_stream([#{items}])", **options)
  end

  def test_stream_documents_after_none_keep_their_own_values
    results = run_stream('{kind = "Deployment"}, None, {kind = "ConfigMap"}, [1, 2]')
    assert_equal ["kind: Deployment", "null", "kind: ConfigMap", "- 1\n- 2"], results.map(&:yaml_document)
    assert_equal [{ "kind" => "Deployment" }, nil, { "kind" => "ConfigMap" }, nil], results.map(&:value)
    assert_equal ['{"kind": "Deployment"}', nil, '{"kind": "ConfigMap"}', nil], results.map(&:json_document)
    error = assert_raises(KclLib::KclError) { results.last.to_list }
    assert_match(/no JSON for this document/, error.message)
  end

  def test_stream_list_documents_do_not_take_the_mappings_inside_them
    # The counts agree here (two documents, two JSON values), the shapes do not.
    results = run_stream("[{a = 1}], {b = 2}")
    assert_equal [nil, { "b" => 2 }], results.map(&:value)

    # Nested lists are flattened into the JSON stream, and do not add results.
    results = run_stream("[[{a = 1}], {b = 2}], {c = 3}")
    assert_equal ["- - a: 1\n- b: 2", "c: 3"], results.map(&:yaml_document)
    assert_equal [nil, { "c" => 3 }], results.map(&:value)

    results = run_stream("[{a = 1}, {b = 2}]")
    assert_equal 1, results.length
    assert_nil results.first.value
  end

  def test_stream_mixing_mappings_lists_scalars_and_none
    results = run_stream('"x: y", {a = 1}, 2, None, [{b = 2}, 3], {}, {c = [{d = 4}]}')
    assert_equal ["'x: y'", "a: 1", "2", "null", "- b: 2\n- 3", "{}", "c:\n- d: 4"], results.map(&:yaml_document)
    assert_equal [nil, { "a" => 1 }, nil, nil, nil, {}, { "c" => [{ "d" => 4 }] }], results.map(&:value)
  end

  def test_complex_key_mappings_keep_their_values
    # The runtime writes a key with a line break, or over 1024 characters
    # long, as a `? ` complex key.
    long_key = "k" * 1100
    results = run_stream("{\"a\\nb\" = 1}, None, {\"#{long_key}\" = 2}")
    assert_equal [{ "a\nb" => 1 }, nil, { long_key => 2 }], results.map(&:value)

    results = KclLib::Kcl.run("x = {\"a\\nb\" = 1}", path_selector: ["x"])
    assert_equal [{ "a\nb" => 1 }], results.map(&:value)
  end

  def test_single_documents_keep_their_json_value
    assert_equal [[1, 2]], KclLib::Kcl.run("a = [1, 2]", path_selector: ["a"]).map(&:value)
    assert_equal ["s"], run_stream('"s"').map(&:value)
    none = run_stream("None").first
    assert_nil none.value
    assert_equal "null", none.json_document
  end

  def test_stream_with_format_json_or_yaml
    json_only = run_stream("{a = 1}, None, {b = 2}", format: "json")
    assert_equal ["", ""], json_only.map(&:yaml_document)
    assert_equal [{ "a" => 1 }, { "b" => 2 }], json_only.map(&:value)

    yaml_only = run_stream("{a = 1}, None, {b = 2}", format: "yaml")
    assert_equal ["a: 1", "null", "b: 2"], yaml_only.map(&:yaml_document)
    assert_equal [nil, nil, nil], yaml_only.map(&:value)
  end

  def test_document_layout_json_indexes
    layout = KclLib::DocumentLayout
    assert_equal [0, 1], layout.json_indexes(["a: 1", "- 1"], [{ "a" => 1 }, [1]])
    # The list's mapping takes a value of its own, between the documents'.
    assert_equal [0, nil, 2], layout.json_indexes(["a: 1", "- b: 2", "c: 3"], [{ "a" => 1 }, { "b" => 2 }, { "c" => 3 }])
    # Two mappings but one JSON value: neither gets it.
    assert_equal [nil, nil], layout.json_indexes(["a: 1", "b: 2"], [{ "a" => 1 }])
    # A mapping document whose value is not a mapping.
    assert_equal [nil, nil], layout.json_indexes(["a: 1", "null"], [[1]])
    # A document that is not YAML.
    assert_equal [nil, nil], layout.json_indexes(["a: [", "b: 2"], [{ "b" => 2 }])
  end
end
