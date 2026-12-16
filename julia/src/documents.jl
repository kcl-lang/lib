# The documents of a run: `KCLDocument`, and the pairing of the YAML documents
# with the JSON values the runtime emits next to them.
#
# The YAML is never parsed here, which would need a YAML package: only the
# shape of a document (mapping, list or scalar) is read, off its first line.
# The values always come from the JSON.

"""
    KCLDocument

One document of a run, see [`documents`](@ref):

- `value`: the parsed JSON value, `nothing` when the document is `None` or the
  runtime emitted no JSON for it.
- `yaml`: the YAML text, `""` in a `format="json"` run.
- `json`: the JSON text, `""` when the runtime emitted none.

The runtime emits no JSON in a `format="yaml"` run, and none for the list,
scalar and `None` documents of a `manifests.yaml_stream` with several
documents: the JSON of a stream only holds its mappings. Their `yaml` is
always there.

`yaml_string`, `json_string`, `to_dict` and `get` work on a document as they do
on a [`KCLResult`](@ref).
"""
struct KCLDocument
    value::Any
    yaml::String
    json::String
end

yaml_string(d::KCLDocument) = d.yaml

json_string(d::KCLDocument) = d.json

to_dict(d::KCLDocument)::Dict{String,Any} =
    d.value isa AbstractDict ? Dict{String,Any}(d.value) : Dict{String,Any}()

function Base.get(d::KCLDocument, path::AbstractString, default=nothing)
    value = d.value
    for part in split(path, '.')
        if value isa AbstractDict && haskey(value, part)
            value = value[part]
        elseif value isa AbstractVector
            # KCL's (and every other binding's) zero-based list index.
            index = tryparse(Int, part)
            index !== nothing && 0 <= index < length(value) || return default
            value = value[index + 1]
        else
            return default
        end
    end
    return value
end

"""
    documents(r::KCLResult) -> Vector{KCLDocument}

Split a run into its documents, in order. A plain run has one, and a
`manifests.yaml_stream` has one per `---` separated document (in a
`format="json"` run, one per JSON value). Every document comes with its own
JSON value or with none, never with another document's, see
[`KCLDocument`](@ref).

The output is parsed on every call, so keep the returned vector around when
reading more than one value from it.

```julia
result = KclLib.run(code="import manifests\\nmanifests.yaml_stream([{kind = \\"A\\"}, {kind = \\"B\\"}])")
[get(doc, "kind") for doc in documents(result)]  # ["A", "B"]
```
"""
function documents(r::KCLResult)::Vector{KCLDocument}
    values, texts = _json_stream(r.raw.json_result)
    yamls = _split_documents(r.raw.yaml_result)
    isempty(yamls) &&
        return KCLDocument[KCLDocument(v, "", t) for (v, t) in zip(values, texts)]
    return KCLDocument[
        i === nothing ? KCLDocument(nothing, yaml, "") : KCLDocument(values[i], yaml, texts[i])
        for (yaml, i) in zip(yamls, _json_indexes(yamls, values))
    ]
end

# The values of a JSON stream (the runtime writes one value per line), each
# with its source text.
function _json_stream(text::AbstractString)
    values, texts = Any[], String[]
    p = _JsonCursor(Vector{UInt8}(String(text)), 1)
    _json_skip_ws!(p)
    while !_json_at_end(p)
        start = p.pos
        push!(values, _json_value!(p))
        push!(texts, String(p.data[start:p.pos - 1]))
        _json_skip_ws!(p)
    end
    return values, texts
end

# Split a YAML stream on its `---` lines, which can carry a comment when the
# program sets the `sep` option of `manifests.yaml_stream`.
function _split_documents(text::AbstractString)::Vector{String}
    docs = [SubString{String}[]]
    for line in split(String(text), '\n')
        if occursin(r"^---\s*(#|$)", line)
            push!(docs, SubString{String}[])
        else
            push!(docs[end], line)
        end
    end
    return String[join(lines, '\n') for lines in docs if any(_has_content, lines)]
end

# Blanks are spaces and tabs only: the runtime writes other white space, such
# as U+00A0, unquoted.
_has_content(line::AbstractString) = occursin(r"^[ \t]*[^ \t\r#]", line)

# The index into the JSON stream `values` of each YAML document's value, or
# `nothing` when it has none.
#
# They line up one to one, except in a `manifests.yaml_stream` that holds other
# documents than mappings. Its JSON has one value for each mapping document and
# one for each mapping inside a list document (nested lists included), and
# nothing for the list itself, a scalar or `None`. If the layout does not add up
# no document gets a value: none is better than another document's.
function _json_indexes(docs::Vector{String}, values::Vector{Any})::Vector{Union{Int,Nothing}}
    contents = [filter(_has_content, split(doc, '\n')) for doc in docs]
    shapes = [_yaml_shape(first(lines)) for lines in contents]
    shapes == map(_json_shape, values) && return collect(eachindex(docs))

    indexes = Union{Int,Nothing}[]
    taken = 0
    for (lines, shape) in zip(contents, shapes)
        if shape === :mapping
            taken += 1
            push!(indexes, taken)
        else
            shape === :list && (taken += _mappings_in_list(lines))
            push!(indexes, nothing)
        end
    end
    fits = taken == length(values) &&
        all(i -> i === nothing || values[i] isa AbstractDict, indexes)
    return fits ? indexes : fill!(indexes, nothing)
end

_json_shape(value) =
    value isa AbstractDict ? :mapping : value isa AbstractVector ? :list : :scalar

# The shape of the node that starts the runtime-emitted YAML `line`. A `? `
# introduces a key that holds a line break or is over 1024 characters long. The
# runtime quotes every scalar that would read as one of the others, such as
# `'a: b'`, `'- x'` or `'{}'`. The quantifiers are possessive so that a long
# string cannot exhaust the regex engine's stack.
function _yaml_shape(line::AbstractString)
    startswith(line, r"\{|\? ") && return :mapping
    startswith(line, r"\[|- ") && return :list
    startswith(line, r"[|>]") && return :scalar
    key = startswith(line, r"['\"]") ?
        r"^(?:'(?:[^']++|'')*+'|\"(?:[^\"\\]++|\\.)*+\"):(?: |$)" : r":(?: |$)"
    return occursin(key, line) ? :mapping : :scalar
end

# How many mappings the list document made of `lines` holds, looking into
# nested lists but not into the mappings themselves.
function _mappings_in_list(lines)::Int
    count = 0
    column = typemax(Int)  # where the content of the current item starts
    for line in lines
        content = lstrip(line, ' ')
        indent = ncodeunits(line) - ncodeunits(content)
        indent >= column && continue  # still the current item
        while startswith(content, "- ")  # `- - x` opens a nested list
            content = lstrip(SubString(content, 2), ' ')
        end
        column = ncodeunits(line) - ncodeunits(content)
        _yaml_shape(content) === :mapping && (count += 1)
    end
    return count
end
