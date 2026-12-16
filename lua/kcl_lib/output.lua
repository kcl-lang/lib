local json = require("dkjson")

-- Reads the two texts a run returns, `yaml_result` and `json_result`: splits
-- them into documents and shortens the `_type` attributes in place.
--
-- There is no YAML parser here. The functions only look at the layout the
-- runtime emits: one node per line, block style, and quotes around every
-- string that would read as something else (`'a: b'`, `'- x'`, `'{}'`).
local M = {}

---Return the index of the quote that closes the string opened at `start`, in
---JSON or YAML.
---@param text string
---@param start integer
---@return integer|nil
local function closing_quote(text, start)
  local special = text:sub(start, start) == '"' and '["\\]' or "'"
  local pos = text:find(special, start + 1)
  while pos ~= nil do
    local pair = text:sub(pos, pos + 1)
    if pair ~= "''" and pair:sub(1, 1) ~= "\\" then
      return pos
    end
    pos = text:find(special, pos + 2)
  end
  return nil
end

---Read the mapping key at index `from` of a YAML line.
---@param line string
---@param from integer
---@return string|nil key The key as written, or nil when there is none.
---@return integer|nil value The index where its value starts.
local function read_key(line, from)
  local colon
  if line:find("^['\"]", from) then
    colon = (closing_quote(line, from) or #line) + 1
  else
    colon = line:find(": ", from, true) or #line
  end
  local mark = line:sub(colon, colon + 1)
  if mark ~= ": " and mark ~= ":" then
    return nil
  end
  return line:sub(from, colon - 1), colon + 2
end

---Return the shape of the YAML node at index `from` of a line.
---@param line string
---@param from integer
---@return "mapping"|"list"|"scalar"
local function yaml_shape(line, from)
  -- `? ` starts a key that holds a line break or is over 1024 bytes long.
  if line:find("^{", from) or line:find("^%? ", from) then
    return "mapping"
  end
  if line:find("^%[", from) or line:find("^%- ", from) then
    return "list"
  end
  if line:find("^[|>]", from) then
    return "scalar"
  end
  return read_key(line, from) and "mapping" or "scalar"
end

---Return the shape of a value decoded by dkjson.
---@param value any
---@return "mapping"|"list"|"scalar"
function M.value_shape(value)
  if type(value) ~= "table" then
    return "scalar"
  end
  return getmetatable(value).__jsontype == "array" and "list" or "mapping"
end

---Iterate over the lines of a text.
---@param text string
local function each_line(text)
  return (text .. "\n"):gmatch("(.-)\n")
end

---Decode a JSON stream (the runtime writes one value per line).
---@param text string
---@return table values The decoded values; a null leaves a hole.
---@return string[] texts The source text of each value.
local function read_json(text)
  local values, texts = {}, {}
  local pos = text:find("%S")
  while pos ~= nil do
    local value, stop, err = json.decode(text, pos)
    if err ~= nil then
      error("failed to parse the KCL JSON result: " .. err, 0)
    end
    texts[#texts + 1] = text:sub(pos, stop - 1)
    values[#texts] = value
    pos = text:find("%S", stop)
  end
  return values, texts
end

---Split a YAML stream on its `---` lines, which can carry a comment when the
---program sets the `sep` option of `manifests.yaml_stream`.
---@param text string
---@return {text: string, lines: string[]}[] The documents, each with its
---lines that are neither blank nor a comment.
local function read_yaml(text)
  local docs = {}
  local all, lines = {}, {}
  local function close()
    if #lines > 0 then
      docs[#docs + 1] = { text = table.concat(all, "\n"), lines = lines }
    end
    all, lines = {}, {}
  end
  for line in each_line(text) do
    if line:find("^%-%-%-%s*$") or line:find("^%-%-%-%s*#") then
      close()
    else
      all[#all + 1] = line
      if line:find("^[ \t]*[^ \t\r#]") then
        lines[#lines + 1] = line
      end
    end
  end
  close()
  return docs
end

---Count the mappings of a YAML list, looking into nested lists but not into
---the mappings themselves.
---@param lines string[]
---@return integer
local function count_mappings(lines)
  local count = 0
  local item = math.huge -- the column where the current item starts
  for _, line in ipairs(lines) do
    local from = line:find("[^ ]")
    if from < item then
      while line:find("^%- ", from) do -- `- - x` opens a nested list
        from = from + 2
      end
      item = from
      if yaml_shape(line, from) == "mapping" then
        count = count + 1
      end
    end
  end
  return count
end

---Find the JSON value of each YAML document.
---
---They line up one to one, except in a `manifests.yaml_stream` that holds
---other documents than mappings. Its JSON has one value for each mapping
---document and one for each mapping inside a list document (nested lists
---included), and nothing for the list itself, a scalar or `None`. If the
---layout does not add up no document gets a value: none is better than
---another document's.
---@param docs table[] The documents of `read_yaml`.
---@param values table
---@param count integer The number of values.
---@return table<integer, integer> indexes The index of the value by document.
local function pair(docs, values, count)
  local shapes, indexes = {}, {}
  local aligned = #docs == count
  for i, doc in ipairs(docs) do
    shapes[i] = yaml_shape(doc.lines[1], 1)
    indexes[i] = i
    aligned = aligned and shapes[i] == M.value_shape(values[i])
  end
  if aligned then
    return indexes
  end

  indexes = {}
  local taken = 0
  for i, doc in ipairs(docs) do
    if shapes[i] == "mapping" then
      taken = taken + 1
      indexes[i] = taken
      if M.value_shape(values[taken]) ~= "mapping" then
        return {}
      end
    elseif shapes[i] == "list" then
      taken = taken + count_mappings(doc.lines)
    end
  end
  return taken == count and indexes or {}
end

---Split a run's output into its documents, each with its own JSON value or
---with none. A JSON-only run has one document per JSON value.
---@param yaml_result string
---@param json_result string
---@return {yaml: string, json: string, value: any}[]
function M.read_documents(yaml_result, json_result)
  local values, texts = read_json(json_result)
  local docs = read_yaml(yaml_result)
  local result = {}
  if #docs == 0 then
    for i, text in ipairs(texts) do
      result[i] = { yaml = "", json = text, value = values[i] }
    end
    return result
  end
  local indexes = pair(docs, values, #texts)
  for i, doc in ipairs(docs) do
    result[i] = { yaml = doc.text, json = "" }
    local index = indexes[i]
    if index ~= nil then
      result[i].json = texts[index]
      result[i].value = values[index]
    end
  end
  return result
end

-- ---------------------------------------------------------------------------
-- Type attribute hook (mirrors kcl-go's hook.go)
-- ---------------------------------------------------------------------------

-- Schema names a YAML reader would not load as a string without quotes.
local RESERVED = {}
for word in ("y yes n no on off true false null"):gmatch("%a+") do
  RESERVED[word] = true
end

---Return the last segment of a schema type path (``pkg.sub.AppConfig`` ->
---``AppConfig``), or nil when `path` is not one.
---@param path string
---@return string|nil
local function schema_name(path)
  return path:match(
    "^[%a_\128-\255][%w_%-%.\128-\255]*%.([%a_\128-\255][%w_\128-\255]*)$"
  )
end

---Shorten the type paths of the ``_type`` attributes in a JSON text. The rest
---of the text does not change.
---@param text string
---@return string
function M.shorten_json_types(text)
  local out, copied = {}, 1
  local pos = text:find('"', 1, true)
  while pos ~= nil do
    local stop = closing_quote(text, pos)
    if text:sub(pos, stop) == '"_type"' then
      local value = text:match('^%s*:%s*()"', stop + 1)
      if value ~= nil then
        stop = closing_quote(text, value)
        local name = schema_name(text:sub(value + 1, stop - 1))
        if name ~= nil then
          out[#out + 1] = text:sub(copied, value) .. name
          copied = stop
        end
      end
    end
    pos = text:find('"', stop + 1, true)
  end
  out[#out + 1] = text:sub(copied)
  return table.concat(out)
end

---Shorten the type paths of the ``_type`` attributes in a YAML text. The rest
---of the text does not change, so a source map of it stays valid.
---@param text string
---@return string
function M.shorten_yaml_types(text)
  local out = {}
  local block -- the column a block string has to be indented past
  for line in each_line(text) do
    local from = line:find("[^ ]")
    if block ~= nil and from ~= nil and from <= block then
      block = nil
    end
    if block == nil and from ~= nil then
      -- `- a: 1`, `? a` and `: a: 1` open a node on the same line.
      while line:find("^[-?:] ", from) do
        from = from + 2
      end
      local key, value = read_key(line, from)
      if line:find("^[|>][%d+-]*$", value or from) then
        block = math.max(key ~= nil and from or from - 1, 1)
      elseif key == "_type" then
        local name = schema_name(line:sub(value))
        if name ~= nil then
          name = RESERVED[name:lower()] and "'" .. name .. "'" or name
          line = line:sub(1, value - 1) .. name
        end
      end
    end
    out[#out + 1] = line
  end
  return table.concat(out, "\n")
end

return M
