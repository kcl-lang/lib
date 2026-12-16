local output = require("kcl_lib.output")

describe("kcl_lib.output", function()
  describe("read_documents", function()
    it("gives no document a value when the layout does not add up", function()
      for _, json_result in ipairs({
        '{"a": 1}\n{"c": 1}', -- one value short
        '{"a": 1}\n{"b": 1}\n{"c": 1}\n{"d": 1}', -- one too many
      }) do
        local documents =
          output.read_documents("a: 1\n---\n- b: 1\n---\nc: 1", json_result)
        assert.are.same({
          { yaml = "a: 1", json = "" },
          { yaml = "- b: 1", json = "" },
          { yaml = "c: 1", json = "" },
        }, documents)
      end
    end)

    it("raises on an invalid JSON result", function()
      local ok, err = pcall(output.read_documents, "a: 1", '{"a": ')
      assert.is_false(ok)
      assert.is_not_nil(string.find(err, "failed to parse", 1, true))
    end)
  end)

  describe("shorten_yaml_types", function()
    for name, case in pairs({
      ["a nested attribute"] = { "a:\n  _type: p.q.App", "a:\n  _type: App" },
      ["the first key of a list item"] = { "- - _type: p.A", "- - _type: A" },
      ["the value of a complex key"] = {
        "? |-\n  a\n  b\n: _type: p.A",
        "? |-\n  a\n  b\n: _type: A",
      },
      ["an attribute after a block string"] = {
        "- |-\n  _type: p.A\n\n  _type: p.A\n- _type: p.A",
        "- |-\n  _type: p.A\n\n  _type: p.A\n- _type: A",
      },
      ["a document after a block string"] = {
        "|2-\n    _type: p.A\n---\n_type: p.A",
        "|2-\n    _type: p.A\n---\n_type: A",
      },
      ["a name that reads as a boolean"] = { "_type: p.On", "_type: 'On'" },
    }) do
      it("shortens " .. name, function()
        assert.are.equal(case[2], output.shorten_yaml_types(case[1]))
      end)
    end

    it("leaves everything else alone", function()
      local text = table.concat({
        "a: p.A",
        "_types: p.A",
        "b: '_type: p.A'",
        "c: |-",
        "  _type: p.A",
        "d:",
        "  _type: App",
        "e:",
        "  _type: 1.5",
        "f:",
        "  _type: 'x.y: z'",
      }, "\n")
      assert.are.equal(text, output.shorten_yaml_types(text))
    end)
  end)

  describe("shorten_json_types", function()
    it("only changes the type paths", function()
      assert.are.equal(
        '{"a": {"_type": "A", "b": "p.A"}, "c": "\\"_type\\": \\"p.A\\"", '
          .. '"_type": 1.5, "d": ["_type", "p.A", {"_type": "\\\\"}]}',
        output.shorten_json_types(
          '{"a": {"_type": "p.q.A", "b": "p.A"}, "c": "\\"_type\\": \\"p.A\\"", '
            .. '"_type": 1.5, "d": ["_type", "p.A", {"_type": "\\\\"}]}'
        )
      )
    end)
  end)
end)
