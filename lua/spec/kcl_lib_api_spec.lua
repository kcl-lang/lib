local json = require("dkjson")

local api = require("kcl_lib.api")

describe("kcl_lib.api", function()
  describe("run", function()
    it("takes a file to run and returns its output", function()
      local expected = [[app:
  replicas: 2]]
      local result = api:run("./spec/test_data/schema.k")
      assert.are.equal(expected, result:yaml())
    end)

    it("can take a list of files to run", function()
      local result =
        api:run({ "./spec/test_data/schema.k", "./spec/test_data/data.k" })
      local tbl = result:object()
      assert.are.equal(2, tbl.app.replicas)
      assert.are.equal(4, tbl.app2.replicas)
    end)

    it("takes a code string to run and returns its output", function()
      local result = api:run("a = 1\nb = 2")
      assert.are.equal([[a: 1
b: 2]], result:yaml())
    end)

    it("reads values via a dotted path with get", function()
      local result = api:run("app = {replicas = 2, metadata = {name = \"x\"}}")
      assert.are.equal(2, result:get("app.replicas"))
      assert.are.equal("x", result:get("app.metadata.name"))
    end)

    it("returns nil from get for missing paths", function()
      local result = api:run("app = {replicas = 2}")
      assert.is_nil(result:get("app.missing"))
      assert.is_nil(result:get("missing.replicas"))
      assert.is_nil(result:get("app.replicas.deeper"))
    end)

    it("applies -D args as option values", function()
      local result = api:run('name = option("name", default = "d")', {
        args = { "name=hello" },
      })
      assert.are.equal("hello", result:get("name"))
    end)

    it("skips -D args specs without a name", function()
      local result = api:run('name = option("name", default = "d")', {
        args = { "=noname", "name=hello" },
      })
      assert.are.equal("hello", result:get("name"))
    end)

    it("applies overrides", function()
      local result = api:run("a = 1\nb = 2", {
        overrides = { "b=3" },
      })
      assert.are.equal(1, result:get("a"))
      assert.are.equal(3, result:get("b"))
    end)

    it("applies overrides to files", function()
      local result = api:run("./spec/test_data/schema.k", {
        overrides = { "app.replicas=5" },
      })
      assert.are.equal(5, result:get("app.replicas"))
    end)

    it("selects output paths with selectors", function()
      local result = api:run({
        "./spec/test_data/schema.k",
        "./spec/test_data/data.k",
      }, { selectors = { "app2" } })
      assert.are.equal([[replicas: 4]], result:yaml())
    end)

    it("requests json output with format", function()
      local result = api:run("a = 1", { format = "json" })
      assert.are.equal("", result:yaml())
      assert.are.equal(1, result:get("a"))
    end)

    it("omits none values with disable_none", function()
      local result = api:run("a = None\nb = 1", { disable_none = true })
      assert.are.equal("b: 1", result:yaml())
    end)

    it("shows hidden attributes with show_hidden", function()
      local result = api:run("_hidden = 1", { show_hidden = true })
      assert.are.equal("_hidden: 1", result:yaml())
    end)

    it("raises an error with a non-empty err_message", function()
      local ok, err = pcall(function()
        api:run("a =")
      end)
      assert.is_false(ok)
      assert.is_not_nil(string.find(tostring(err), "InvalidSyntax", 1, true))
    end)

    it("returns the error in the response with strict = false", function()
      local result = api:run("a =", { strict = false })
      assert.is_not_nil(
        string.find(result:err_message(), "InvalidSyntax", 1, true)
      )
    end)

    it("takes explicit code via opts", function()
      local result = api:run(nil, { code = "x = 1" })
      assert.are.equal(1, result:get("x"))
    end)

    it("takes explicit files via opts", function()
      local result = api:run(nil, {
        files = { "./spec/test_data/schema.k" },
      })
      assert.are.equal(2, result:get("app.replicas"))
    end)

    describe("settings", function()
      it("merges kcl_options from a settings file", function()
        local result = api:run('v = option("key")', {
          settings = { "./spec/test_data/kcl-settings.yaml" },
        })
        assert.are.equal("value", result:get("v"))
      end)

      it("runs files listed in a settings file", function()
        local result = api:run(nil, {
          settings = { "./spec/test_data/kcl-settings-with-files.yaml" },
          work_dir = "./spec/test_data",
        })
        assert.are.equal(2, result:get("app.replicas"))
      end)

      it("lets explicit opts take precedence over settings", function()
        local result = api:run('v = option("key")', {
          settings = { "./spec/test_data/kcl-settings.yaml" },
          args = { "key=override" },
        })
        assert.are.equal("override", result:get("v"))
      end)
    end)

    describe("schema type path", function()
      it("rewrites _type attributes to the short name", function()
        local result = api:run("./spec/test_data/typepath/main.k", {
          include_schema_type_path = true,
        })
        assert.are.equal("AppConfig", result:get("app._type"))
        assert.is_not_nil(
          string.find(result:yaml(), "_type: AppConfig", 1, true)
        )
      end)

      it("keeps the full type path with full_schema_type_path", function()
        local result = api:run("./spec/test_data/typepath/main.k", {
          full_schema_type_path = true,
        })
        assert.are.equal("sub.AppConfig", result:get("app._type"))
        assert.is_not_nil(
          string.find(result:yaml(), "_type: sub.AppConfig", 1, true)
        )
      end)

      it("only changes the _type attributes of the output", function()
        local code = [=[
import typepath.sub

items = [[sub.AppConfig {replicas = 1}], sub.AppConfig {replicas = 2}]
data = {
    empty = []
    none = None
    list = [1, None, 2]
    word = "yes"
    date = "2020-01-01"
    ratio = 1.0
    text = "_type: sub.AppConfig\n  _type: sub.AppConfig"
    quote = "\"_type\": \"sub.AppConfig\""
    "b\nk" = sub.AppConfig {replicas = 3}
}]=]
        local external_pkgs = { "typepath=./spec/test_data/typepath" }
        local full = api:run(code, {
          external_pkgs = external_pkgs,
          full_schema_type_path = true,
        })
        local short = api:run(code, {
          external_pkgs = external_pkgs,
          include_schema_type_path = true,
        })
        assert.are.equal(
          [[
items:
- - replicas: 1
    _type: AppConfig
- replicas: 2
  _type: AppConfig
data:
  empty: []
  none: null
  list:
  - 1
  - null
  - 2
  word: 'yes'
  date: '2020-01-01'
  ratio: 1.0
  text: |-
    _type: sub.AppConfig
      _type: sub.AppConfig
  quote: '"_type": "sub.AppConfig"'
  ? |-
    b
    k
  : replicas: 3
    _type: AppConfig]],
          short:yaml()
        )
        local path = '"_type": "typepath.sub.AppConfig"'
        assert.is_not_nil(string.find(full:json(), path, 1, true))
        assert.are.equal(
          (full:json():gsub(path, '"_type": "AppConfig"')),
          short:json()
        )
      end)
    end)

    describe("documents", function()
      local function stream(documents, opts)
        local code = "import manifests\nmanifests.yaml_stream(["
          .. documents
          .. "])"
        return api:run(code, opts)
      end

      it("returns the one document of a plain run", function()
        local result = api:run("a = {b = [1, {c = False}]}")
        local documents = result:documents()
        assert.are.equal(1, #documents)
        assert.are.equal(result:yaml(), documents[1]:yaml())
        assert.are.equal(result:json(), documents[1]:json())
        assert.are.equal(1, documents[1]:object().a.b[1])
        -- Path segments are zero-based, as in KCL.
        assert.are.equal(1, documents[1]:get("a.b.0"))
        assert.is_false(result:get("a.b.1.c"))
        assert.is_nil(result:get("a.b.2"))
        assert.is_nil(result:get("a.b.x"))
      end)

      it("splits a stream", function()
        local result = stream('{kind = "A"}, {kind = "B"}')
        local documents = result:documents()
        assert.are.equal(2, #documents)
        assert.are.equal("kind: B", documents[2]:yaml())
        assert.are.equal('{"kind": "B"}', documents[2]:json())
        assert.are.same({ kind = "B" }, documents[2]:object())
        assert.are.equal("B", documents[2]:get("kind"))
        -- The result itself reads the first one.
        assert.are.equal("A", result:get("kind"))
        assert.are.same({ kind = "A" }, result:object())
      end)

      it("never hands out the JSON of another document", function()
        local result = stream(table.concat({
          '[{kind = "in", l = [{x = 1}]}, [[{x = 2}], "a: b"], {}, {"k\\ny" = 3}]',
          '{kind = "A"}',
          "None",
          '"kind: B"',
          "1",
          '{"a: b" = 2}',
          '{"it\'s: x" = [], z = 1}',
          '{"k\\ny" = 4}',
          "{}",
        }, ", "))
        local texts = {}
        for i, document in ipairs(result:documents()) do
          texts[i] = document:json()
        end
        assert.are.same({
          "",
          '{"kind": "A"}',
          "",
          "",
          "",
          '{"a: b": 2}',
          '{"it\'s: x": [], "z": 1}',
          '{"k\\ny": 4}',
          "{}",
        }, texts)
        assert.are.equal("null", result:documents()[3]:yaml())
        assert.is_nil(result:documents()[1]:object())
        assert.is_nil(result:documents()[1]:get("kind"))
        -- The first document is a list, not the mapping inside it.
        assert.is_nil(result:get("kind"))
        assert.are.same({}, result:object())
      end)

      it("compares the shapes when the counts agree", function()
        local documents = stream('[{kind = "in"}], {kind = "A"}'):documents()
        assert.is_nil(documents[1]:object())
        assert.are.equal("A", documents[2]:get("kind"))
      end)

      it("accepts comments in the separator", function()
        local code = [[
import manifests
manifests.yaml_stream([{a = 1}, {a = 2}], opts = {sep = "--- # x\n# next"})]]
        local result = api:run(code)
        assert.are.equal(2, #result:documents())
        assert.are.equal(2, result:documents()[2]:get("a"))
      end)

      it("reads a run with one format only", function()
        local documents =
          stream("{a = 1}, {a = 2}", { format = "json" }):documents()
        assert.are.equal("", documents[2]:yaml())
        assert.are.equal(2, documents[2]:get("a"))
        documents = stream("{a = 1}, {a = 2}", { format = "yaml" }):documents()
        assert.are.equal("a: 2", documents[2]:yaml())
        assert.are.equal("", documents[2]:json())
        assert.is_nil(documents[2]:get("a"))
      end)

      it("keeps the value of a selected list or scalar", function()
        local function select(value)
          return api:run("a = " .. value, { selectors = { "a" } })
        end
        assert.are.equal(2, select("[1, {b = 2}]"):get("1.b"))
        assert.are.equal("x: y", select('"x: y"'):object())
        assert.is_false(select("False"):object())
        assert.are.same({}, select("None"):object())
      end)

      it("is empty for a failed run", function()
        local result = api:run("a =", { strict = false })
        assert.are.same({}, result:documents())
        assert.are.same({}, result:object())
        assert.is_nil(result:get("a"))
      end)
    end)

    describe("logger", function()
      local code = 'print("hello")\na = 1'

      it("hands the print output to a function", function()
        local seen = {}
        local function logger(text)
          seen[#seen + 1] = text
        end
        assert.are.equal(
          "hello\n",
          api:run(code, { logger = logger }):log_message()
        )
        api:run("a = 1", { logger = logger }) -- no output, no call
        assert.are.same({ "hello\n" }, seen)
      end)

      it("writes the print output to a file", function()
        local file = assert(io.tmpfile())
        api:run(code, { logger = file })
        file:seek("set")
        assert.are.equal("hello\n", file:read("*a"))
        file:close()
      end)

      it("keeps the print output of a failed run", function()
        local failing = 'print("last words")\nassert False, "boom"'
        for _, strict in ipairs({ true, false }) do
          local seen
          local ok = pcall(api.run, api, failing, {
            strict = strict,
            logger = function(text)
              seen = text
            end,
          })
          assert.are.equal(not strict, ok)
          assert.are.equal("last words\n", seen)
        end
      end)

      it("rejects a bad logger before the run", function()
        for _, logger in ipairs({ "stdout", 1, {} }) do
          local ok, err = pcall(api.run, api, "a =", { logger = logger })
          assert.is_false(ok)
          assert.is_not_nil(string.find(err, "run: logger must be", 1, true))
        end
      end)
    end)

    describe("sourcemap_output", function()
      it("returns the source map of the YAML output", function()
        local path = os.tmpname()
        os.remove(path)
        local result = api:run("a = 1\nb = 2", { sourcemap_output = path })
        local sourcemap = json.decode(result:sourcemap())
        assert.are.equal(3, sourcemap.version)
        assert.are.equal(path, sourcemap.file)
        assert.are.equal(2, #sourcemap.mappings)
        assert.is_nil(io.open(path, "r")) -- the runtime writes no file
      end)

      it("returns an empty string without one", function()
        assert.are.equal("", api:run("a = 1"):sourcemap())
        local opts = { sourcemap_output = "main.k.map", format = "json" }
        assert.are.equal("", api:run("a = 1", opts):sourcemap())
      end)
    end)
  end)

  describe("validate", function()
    it("validates data against a schema", function()
      local result = api:validate({
        code = "schema Person:\n  name: str",
        data = "name: Alice",
      })
      assert.is_true(result.success)
    end)

    it("validates json data against a schema", function()
      local result = api:validate({
        code = "schema Person:\n  name: str",
        data = '{"name": "Alice"}',
        format = "json",
      })
      assert.is_true(result.success)
    end)

    it("raises an error when validation fails", function()
      local ok, err = pcall(function()
        api:validate({
          code = "schema Person:\n  name: str",
          data = '{"name": 123}',
          format = "json",
        })
      end)
      assert.is_false(ok)
      assert.is_not_nil(string.find(tostring(err), "expected str", 1, true))
    end)
  end)

  describe("format_code", function()
    it("formats an in-memory source string", function()
      local formatted = api:format_code("a   =   1")
      assert.are.equal("a = 1\n", formatted)
    end)
  end)

  describe("format_path", function()
    it("formats files under a path and returns the changed paths", function()
      local filename = os.tmpname() .. ".k"
      local file = assert(
        io.open(filename, "w"),
        "failed to open test file for formatting"
      )
      file:write("a   =   1\n")
      file:close()
      local changed = api:format_path(filename)
      assert.are.same({ filename }, changed)
      assert(os.remove(filename))
    end)

    it("reports changes without rewriting them with dry_run", function()
      local filename = os.tmpname() .. ".k"
      local unformatted = "a   =   1\n"
      local file = assert(
        io.open(filename, "w"),
        "failed to open test file for formatting"
      )
      file:write(unformatted)
      file:close()
      local changed = api:format_path(filename, { dry_run = true })
      assert.are.same({ filename }, changed)
      file = assert(
        io.open(filename, "r"),
        "failed to open unformatted file for reading"
      )
      local data = file:read("*a")
      file:close()
      assert.are.equal(unformatted, data)
      assert(os.remove(filename))
    end)
  end)

  describe("lint_path", function()
    it("returns lint diagnostics for a list of paths", function()
      local results = api:lint_path({ "./spec/test_data/lint_err.k" })
      assert.are.equal("Module 'math' imported but unused", results[1])
    end)

    it("accepts a single path string and returns an empty list when clean",
      function()
        local results = api:lint_path("./spec/test_data/schema.k")
        assert.are.same({}, results)
      end)
  end)

  describe("test", function()
    it("runs KCL unit tests and returns the case info", function()
      local result = api:test({ pkg_list = { "./spec/test_data/test/..." } })
      assert.are.equal(3, #result.info)
    end)
  end)

  describe("rename", function()
    it("renames a symbol across files", function()
      local filename = os.tmpname()
      assert(
        os.execute("cp ./spec/test_data/options.k " .. filename),
        "failed to copy options.k to temporary file"
      )
      local result = api:rename({
        package_root = filename:match("^(.*)/[^/]*$") or ".",
        symbol_path = "a",
        file_paths = { filename },
        new_name = "z",
      })
      -- The runtime canonicalizes paths (/tmp -> /private/tmp on macOS),
      -- so only the number of changed files is asserted here.
      assert.are.equal(1, #result.changed_files)
      local file = assert(
        io.open(filename, "r"),
        "failed to open renamed file for reading"
      )
      local data = file:read("*a")
      file:close()
      local expected_content = [[z = option("key1")
b = option("key2", required=True)
c = {
    metadata.key = option("metadata-key")
}]]
      assert.are.equal(expected_content, data)
      assert(os.remove(filename))
    end)
  end)

  describe("rename_code", function()
    it("renames a symbol in in-memory sources", function()
      local result = api:rename_code({
        package_root = "/tmp",
        symbol_path = "a",
        source_codes = { ["/tmp/rename.k"] = "a = 1" },
        new_name = "z",
      })
      assert.are.equal("z = 1", result.changed_codes["/tmp/rename.k"])
    end)
  end)

  describe("parse_file", function()
    it("parses a file into an AST", function()
      local result = api:parse_file("./spec/test_data/schema.k")
      assert(json.decode(result.ast_json))
    end)
  end)
end)
