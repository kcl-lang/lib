local output = require("kcl_lib.output")

local M = {}

---Look up a value using a dotted path. Integer segments are zero-based list
---indexes, as in KCL. Returns nil when any segment is missing.
---@param value any
---@param path string
---@return any
local function lookup(value, path)
  for part in string.gmatch(path, "[^%.]+") do
    local key = part
    local shape = output.value_shape(value)
    if shape == "scalar" then
      return nil
    elseif shape == "list" then
      key = part:find("^%d+$") and tonumber(part) + 1
    end
    value = value[key]
    if value == nil then
      return nil
    end
  end
  return value
end

---One document of a run, see `RunResponse:documents`.
---
---The runtime emits no JSON in a run with ``format = "yaml"``, and none for
---the list, scalar and `None` documents of a `manifests.yaml_stream` with
---several documents: the JSON of a stream only holds its mappings. Read their
---`yaml` instead.
---@class kcl_lib.types.Document
---@field private inner table The document as read by `kcl_lib.output`.
local Document = {}
Document.__index = Document

---Return the YAML text of the document, or an empty string in a run with
---``format = "json"``.
---@return string
function Document:yaml()
  return self.inner.yaml
end

---Return the JSON text of the document, or an empty string when the runtime
---emitted none.
---@return string
function Document:json()
  return self.inner.json
end

---Return the document as a Lua value, or nil when it is `None` or has no JSON.
---@return any
function Document:object()
  return self.inner.value
end

---Look up a value in the document, see `RunResponse:get`.
---@param path string
---@return any
function Document:get(path)
  return lookup(self.inner.value, path)
end

M.Document = Document

---@class kcl_lib.types.RunResponse
---@field private inner table The inner ExecProgramResult object this is wrapping.
local RunResponse = {}

---Create a RunResponse from an ExecProgramResult.
---@param result table The ExecProgramResult to use as the source.
---@return kcl_lib.types.RunResponse
function RunResponse:from_exec_program_result(result)
  local o = {
    inner = result,
  }
  setmetatable(o, self)
  self.__index = self
  o.overrides = {}
  return o
end

---Return the YAML output from the program execution as a string.
---@return string
function RunResponse:yaml()
  return self.inner.yaml_result
end

---Return the JSON output from the program execution as a string.
---@return string
function RunResponse:json()
  return self.inner.json_result
end

---Return the documents of the run, in order. A plain run has one, and a
---`manifests.yaml_stream` has one per ``---`` separated document. Each comes
---with its own JSON value or with none, never with another document's.
---@return kcl_lib.types.Document[]
function RunResponse:documents()
  if self._documents_cache == nil then
    local documents = {}
    local read =
      output.read_documents(self.inner.yaml_result, self.inner.json_result)
    for i, inner in ipairs(read) do
      documents[i] = setmetatable({ inner = inner }, Document)
    end
    self._documents_cache = documents
  end
  return self._documents_cache
end

---Return the first document of the run as a Lua object, or an empty table
---when it has no JSON value.
---@return table
function RunResponse:object()
  local first = self:documents()[1]
  local value = first and first:object()
  if value == nil then
    return {}
  end
  return value
end

---Return the error message from the program execution, or an empty string.
---@return string
function RunResponse:err_message()
  return self.inner.err_message
end

---Return the output of the program's `print()` calls, or an empty string.
---@return string
function RunResponse:log_message()
  return self.inner.log_message or ""
end

---Return the Source Map v3 document (JSON) requested with the
---`sourcemap_output` option, mapping the YAML output to the KCL source. It is
---an empty string when none was requested and for a run with
---``format = "json"``.
---@return string
function RunResponse:sourcemap()
  return self.inner.sourcemap or ""
end

---Look up a value in the first document of the run using a dotted path (e.g.
---`"app.ports.0"`). Integer segments are zero-based list indexes, as in KCL.
---Returns nil when any segment is missing.
---@param path string
---@return any
function RunResponse:get(path)
  local first = self:documents()[1]
  return first and first:get(path)
end

M.RunResponse = RunResponse

return M
