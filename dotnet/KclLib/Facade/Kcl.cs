namespace KclLib.Facade;

using System.Text.Json;
using KclLib.API;

/// <summary>
/// High-level entry points for evaluating KCL, mirroring the capabilities of
/// kcl-go's <c>pkg/kcl</c>: <see cref="Run(string, KclOption[])"/> for
/// in-memory source and <see cref="RunFiles(IEnumerable{string}, KclOption[])"/>
/// for files. Built on top of the low-level <see cref="API"/> RPC layer.
/// Like idiomatic .NET APIs, a failed run throws a <see cref="KclException"/>
/// instead of returning an error value.
/// </summary>
public static class Kcl
{
    /// <summary>
    /// Evaluate in-memory KCL <paramref name="code"/> and return the parsed
    /// result. Throws <see cref="KclException"/> on any failure: a non-empty
    /// runtime <c>err_message</c> (the exception message is the runtime's
    /// message), a failed native call, or invalid options.
    /// </summary>
    public static KclResultList Run(string code, params KclOption[] options)
    {
        return RunInternal(new[] { code }, isCode: true, options);
    }

    /// <summary>Multi-file variant of <see cref="Run(string, KclOption[])"/>.</summary>
    public static KclResultList RunFiles(IEnumerable<string> paths, params KclOption[] options)
    {
        return RunInternal(paths, isCode: false, options);
    }

    private static KclResultList RunInternal(IEnumerable<string> paths, bool isCode, KclOption[] options)
    {
        var bag = new KclOptionBag();
        try
        {
            foreach (var option in options)
            {
                option?.Apply(bag);
            }
            // The positional inputs are merged last, matching kcl-go's
            // ParseArgs where Run's paths append after the user options.
            if (isCode)
            {
                bag.KCodeList.AddRange(paths);
            }
            else
            {
                bag.KFilenameList.AddRange(paths);
            }
            if (bag.KFilenameList.Count == 0 && bag.KCodeList.Count == 0)
            {
                throw new KclException("kcl.Run: no kcl file");
            }
        }
        catch (KclException)
        {
            throw;
        }
        catch (Exception ex)
        {
            throw new KclException($"kcl.Run: {ex.Message}", ex);
        }

        var args = bag.ToExecProgramArgs();
        ExecProgramResult resp;
        try
        {
            resp = new API().ExecProgram(args);
        }
        catch (KclException)
        {
            throw;
        }
        catch (Exception ex)
        {
            throw new KclException(ex.Message, ex);
        }
        return ExecResultToKclResult(resp, bag.Logger);
    }

    /// <summary>
    /// Package an <see cref="ExecProgramResult"/> into a
    /// <see cref="KclResultList"/>, porting kcl-go's
    /// <c>ExecResultToKCLResult</c>: forward <c>log_message</c> to the
    /// configured logger, raise <c>err_message</c> as a
    /// <see cref="KclException"/>, then split the YAML output on
    /// <c>---</c> document separators and pair each document with the
    /// corresponding <c>json_result</c> line (falling back to the YAML
    /// fallback reader when the runtime only emitted YAML). The requested
    /// source map, if any, is kept for <see cref="KclResultList.GetSourcemap"/>.
    /// </summary>
    /// <remarks>
    /// The documents only take the <c>json_result</c> lines by position when
    /// those lines are the documents' values (see
    /// <see cref="PairsByPosition"/>). Otherwise each document is decoded
    /// from its own YAML, which kcl-go does for every document. A JSON-only
    /// run gives one result per <c>json_result</c> line.
    /// </remarks>
    internal static KclResultList ExecResultToKclResult(ExecProgramResult resp, TextWriter? logger)
    {
        if (logger != null && !string.IsNullOrEmpty(resp.LogMessage))
        {
            logger.Write(resp.LogMessage);
        }
        if (!string.IsNullOrEmpty(resp.ErrMessage))
        {
            throw new KclException(resp.ErrMessage);
        }

        var yamlResult = resp.YamlResult ?? "";
        var jsonResult = resp.JsonResult ?? "";
        var sourcemap = resp.Sourcemap ?? "";
        if (string.IsNullOrWhiteSpace(yamlResult) && string.IsNullOrWhiteSpace(jsonResult))
        {
            return new KclResultList(Array.Empty<KclResult>(), jsonResult, yamlResult, sourcemap);
        }

        var documents = SplitDocuments(yamlResult);
        var jsonLines = new List<string>();
        foreach (var line in jsonResult.Split('\n'))
        {
            if (!string.IsNullOrWhiteSpace(line))
            {
                jsonLines.Add(line.Trim());
            }
        }

        var values = new List<object?>(jsonLines.Count);
        foreach (var line in jsonLines)
        {
            using var json = JsonDocument.Parse(line);
            values.Add(KclResult.FromJson(json.RootElement));
        }

        var results = new List<KclResult>();
        if (documents.Count == 0)
        {
            // A JSON-only run, such as WithFormat("json").
            for (int i = 0; i < values.Count; i++)
            {
                results.Add(new KclResult(values[i], "", jsonLines[i]));
            }
        }
        else if (PairsByPosition(documents, values))
        {
            for (int i = 0; i < documents.Count; i++)
            {
                results.Add(new KclResult(values[i], documents[i], jsonLines[i]));
            }
        }
        else
        {
            // A YAML-only run, or a stream whose JSON values don't line up
            // with its documents.
            foreach (var document in documents)
            {
                results.Add(new KclResult(YamlObjectTree.Parse(document), document, null));
            }
        }
        return new KclResultList(results, jsonResult, yamlResult, sourcemap);
    }

    /// <summary>
    /// Whether the JSON <paramref name="values"/> are the values of the YAML
    /// <paramref name="documents"/> in order: there is one value per document,
    /// and each has the shape (mapping, list or scalar) of its document. This
    /// holds for a single-document run and for a stream of mappings, but not
    /// for a <c>manifests.yaml_stream</c> with other documents. Its JSON
    /// stream only holds mappings: one for each mapping document and one for
    /// each mapping inside a list document, with nested lists flattened.
    /// <c>None</c>, list and scalar documents have no value of their own.
    /// </summary>
    private static bool PairsByPosition(List<string> documents, List<object?> values)
    {
        if (documents.Count != values.Count)
        {
            return false;
        }
        for (int i = 0; i < documents.Count; i++)
        {
            if (YamlObjectTree.RootShape(documents[i]) != ShapeOf(values[i]))
            {
                return false;
            }
        }
        return true;
    }

    private static YamlShape ShapeOf(object? value)
    {
        return value switch
        {
            Dictionary<string, object?> => YamlShape.Mapping,
            List<object?> => YamlShape.Sequence,
            _ => YamlShape.Scalar,
        };
    }

    /// <summary>
    /// Split a YAML stream into its documents on <c>---</c> separator lines
    /// (trailing whitespace or <c>#</c> comments allowed), porting kcl-go's
    /// <c>kcl.SplitDocuments</c>. Anything else on the separator line raises
    /// <see cref="KclException"/>. Internal: multi-document splitting is an
    /// implementation detail of <see cref="ExecResultToKclResult"/>.
    /// </summary>
    internal static List<string> SplitDocuments(string s)
    {
        var docs = new List<string>();
        if (s.Length == 0)
        {
            return docs;
        }
        int prev = 0;
        int i = 0;
        while (i < s.Length)
        {
            if (s[i] == '\n' && i + 4 <= s.Length && s.Substring(i + 1).StartsWith("---", StringComparison.Ordinal)
                && (i + 4 >= s.Length || s[i + 4] == '\n' || s[i + 4] == '\r' || s[i + 4] == ' ' || s[i + 4] == '\t'))
            {
                int lineEnd = s.IndexOf('\n', i + 4);
                string separator = lineEnd < 0 ? s.Substring(i) : s.Substring(i, lineEnd - i + 1);
                string trailing = separator.Substring(4).Trim();
                if (trailing.Length > 0 && !trailing.StartsWith("#", StringComparison.Ordinal))
                {
                    throw new KclException($"invalid document separator: {separator.Trim()}");
                }
                docs.Add(s.Substring(prev, i - prev));
                prev = i + separator.Length;
                i = prev;
            }
            else
            {
                i++;
            }
        }
        docs.Add(s.Substring(prev));
        // Drop empty documents (e.g. a leading separator).
        docs.RemoveAll(d => d.Trim().Length == 0);
        return docs;
    }
}
