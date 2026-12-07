namespace KclLib.Tests;

using System.Text.Json;
using KclLib.API;
using KclLib.Facade;

[TestClass]
public class FacadeTest
{
    static string parentDirectory = FindCsprojInParentDirectory(Environment.CurrentDirectory);

    // ------------------------------------------------------------------
    // Run: inline code
    // ------------------------------------------------------------------

    [TestMethod]
    public void TestRunInlineCode()
    {
        var result = Kcl.Run("a = 1\nb = \"x\"");
        Assert.AreEqual(1, result.Count);
        Assert.AreEqual(1L, result.First()!.Get("a"));
        Assert.AreEqual("x", result.First()!.Get<string>("b"));
        CollectionAssert.AreEquivalent(new[] { "a", "b" }, result.ToMap().Keys.ToList());
    }

    [TestMethod]
    public void TestRunInlineCodeJsonResult()
    {
        var result = Kcl.Run("a = 1");
        Assert.AreEqual("{\"a\": 1}", result.GetRawJsonResult());
        Assert.AreEqual("a: 1", result.GetRawYamlResult());
    }

    [TestMethod]
    public void TestRunWithOverrides()
    {
        var result = Kcl.Run("x = \"default\"", KclOptions.WithOverrides("x=\"bob\""));
        Assert.AreEqual("bob", result.First()!.Get("x"));
    }

    [TestMethod]
    public void TestRunWithSelectors()
    {
        var result = Kcl.Run("a = 1\nb = 2", KclOptions.WithSelectors("a"));
        Assert.AreEqual(1, result.Count);
        Assert.AreEqual("1", result.GetRawYamlResult());
        Assert.AreEqual(1L, result.First()!.Value);
    }

    [TestMethod]
    public void TestRunWithArgs()
    {
        var result = Kcl.Run("x = option(\"key\")", KclOptions.WithArgs("key=hello"));
        Assert.AreEqual("hello", result.First()!.Get("x"));
    }

    [TestMethod]
    public void TestRunWithKFilenamesAppendsInputs()
    {
        string dir = NewTempDir();
        try
        {
            File.WriteAllText(Path.Combine(dir, "main.k"), "a = 1");
            File.WriteAllText(Path.Combine(dir, "extra.k"), "b = 2");
            // WithKFilenames appends to the positional inputs. (Note: the
            // runtime only honours k_filename_list when k_code_list is empty,
            // so the entry point here is RunFiles.)
            var result = Kcl.RunFiles(
                new[] { Path.Combine(dir, "main.k") },
                KclOptions.WithKFilenames(Path.Combine(dir, "extra.k")));
            Assert.AreEqual(1L, result.First()!.Get("a"));
            Assert.AreEqual(2L, result.First()!.Get("b"));
        }
        finally
        {
            Directory.Delete(dir, true);
        }
    }

    // ------------------------------------------------------------------
    // RunFiles
    // ------------------------------------------------------------------

    [TestMethod]
    public void TestRunFiles()
    {
        var path = Path.Combine(parentDirectory, "test_data", "schema.k");
        var result = Kcl.RunFiles(new[] { path });
        Assert.AreEqual(1, result.Count);
        Assert.AreEqual(2L, result.First()!.Get("app.replicas"));
        var app = result.First()!.Get<Dictionary<string, object?>>("app");
        Assert.IsNotNull(app);
        Assert.AreEqual(2L, app["replicas"]);
    }

    [TestMethod]
    public void TestRunFilesMergeInputs()
    {
        string dir = NewTempDir();
        try
        {
            File.WriteAllText(Path.Combine(dir, "a.k"), "a = 1");
            File.WriteAllText(Path.Combine(dir, "b.k"), "b = 2");
            // Multiple input files merge into a single configuration document.
            var result = Kcl.RunFiles(new[]
            {
                Path.Combine(dir, "a.k"),
                Path.Combine(dir, "b.k"),
            });
            Assert.AreEqual(1, result.Count);
            Assert.AreEqual(1L, result.First()!.Get("a"));
            Assert.AreEqual(2L, result.First()!.Get("b"));
        }
        finally
        {
            Directory.Delete(dir, true);
        }
    }

    // ------------------------------------------------------------------
    // Error paths: a failed run throws KclException
    // ------------------------------------------------------------------

    [TestMethod]
    public void TestRunFilesThrowsForMissingFile()
    {
        var missing = Path.Combine(parentDirectory, "test_data", "file_not_found.k");
        var ex = Assert.ThrowsException<KclException>(() => Kcl.RunFiles(new[] { missing }));
        StringAssert.Contains(ex.Message, "Cannot find the kcl file");
    }

    [TestMethod]
    public void TestRunThrowsForCompileError()
    {
        // The exception message is the runtime's err_message.
        var ex = Assert.ThrowsException<KclException>(() => Kcl.Run("a = "));
        StringAssert.Contains(ex.Message, "E1001");
    }

    [TestMethod]
    public void TestRunFilesThrowsWithoutInput()
    {
        var ex = Assert.ThrowsException<KclException>(() => Kcl.RunFiles(Array.Empty<string>()));
        StringAssert.Contains(ex.Message, "no kcl file");
    }

    [TestMethod]
    public void TestRunThrowsForInvalidSettingsFile()
    {
        var ex = Assert.ThrowsException<KclException>(
            () => Kcl.Run("a = 1", KclOptions.WithSettings("/nonexistent/kcl.yaml")));
        StringAssert.Contains(ex.Message, "kcl.WithSettings(/nonexistent/kcl.yaml)");
    }

    // ------------------------------------------------------------------
    // Option merge semantics
    // ------------------------------------------------------------------

    [TestMethod]
    public void TestMergeListsAppendInOrder()
    {
        var result = Kcl.Run(
            "x = \"d\"",
            KclOptions.WithOverrides("x=\"first\""),
            KclOptions.WithOverrides("x=\"second\""));
        Assert.AreEqual("second", result.First()!.Get("x"));
    }

    [TestMethod]
    public void TestMergeScalarsLastWins()
    {
        // WithFormat is observable through which raw payload the runtime emits.
        var yamlResult = Kcl.Run(
            "a = 1",
            KclOptions.WithFormat("json"),
            KclOptions.WithFormat("yaml"));
        Assert.AreEqual("a: 1", yamlResult.GetRawYamlResult());
        Assert.AreEqual("", yamlResult.GetRawJsonResult());

        var jsonResult = Kcl.Run(
            "a = 1",
            KclOptions.WithFormat("yaml"),
            KclOptions.WithFormat("json"));
        Assert.AreEqual("", jsonResult.GetRawYamlResult());
        Assert.AreEqual("{\"a\": 1}", jsonResult.GetRawJsonResult());
    }

    [TestMethod]
    public void TestMergeBoolScalarsLastWins()
    {
        // disable_none=true omits None-valued attributes; the later explicit
        // false must win over the earlier true.
        var omitted = Kcl.Run("x = None\ny = 1", KclOptions.WithDisableNone(true));
        Assert.IsNull(omitted.First()!.Get("x"));
        Assert.AreEqual(1L, omitted.First()!.Get("y"));

        var restored = Kcl.Run(
            "x = None\ny = 1",
            KclOptions.WithDisableNone(true),
            KclOptions.WithDisableNone(false));
        // The key is present again (its value is the YAML null, so check the
        // map rather than Get, which returns null for both cases).
        Assert.IsTrue(restored.First()!.ToMap().ContainsKey("x"));
    }

    [TestMethod]
    public void TestMergeWorkDirLastWins()
    {
        string dir = NewTempDir();
        try
        {
            File.WriteAllText(Path.Combine(dir, "main.k"), "a = 1");
            var result = Kcl.RunFiles(
                Array.Empty<string>(),
                KclOptions.WithWorkDir("/nonexistent"),
                KclOptions.WithWorkDir(dir),
                KclOptions.WithKFilenames("main.k"));
            Assert.AreEqual(1L, result.First()!.Get("a"));
        }
        finally
        {
            Directory.Delete(dir, true);
        }
    }

    // ------------------------------------------------------------------
    // Output formats
    // ------------------------------------------------------------------

    [TestMethod]
    public void TestFormatJsonPopulatesJsonResult()
    {
        var result = Kcl.Run("a = 1", KclOptions.WithFormat("json"));
        Assert.AreEqual("", result.GetRawYamlResult());
        Assert.AreEqual(1L, result.First()!.Get("a"));
    }

    [TestMethod]
    public void TestFormatYamlParsesViaYamlFallback()
    {
        // With only yaml_result available the document is read through the
        // YamlDotNet fallback (indentless sequences included).
        var result = Kcl.Run(
            "a = 1\nb = {c = 2, d = [3, 4]}",
            KclOptions.WithFormat("yaml"));
        Assert.AreEqual("", result.GetRawJsonResult());
        Assert.AreEqual(1L, result.First()!.Get("a"));
        Assert.AreEqual(2L, result.First()!.Get("b.c"));
        Assert.AreEqual(4L, result.First()!.Get("b.d.1"));
    }

    [TestMethod]
    public void TestSortKeysObservable()
    {
        var sorted = Kcl.Run("z = 1\na = 2\nm = 3", KclOptions.WithSortKeys(true));
        CollectionAssert.AreEqual(new[] { "a", "m", "z" }, sorted.ToMap().Keys.ToList());

        var unsorted = Kcl.Run("z = 1\na = 2\nm = 3");
        CollectionAssert.AreEqual(new[] { "z", "a", "m" }, unsorted.ToMap().Keys.ToList());
    }

    // ------------------------------------------------------------------
    // Logger, print_override_ast, fast_eval and source maps
    // ------------------------------------------------------------------

    [TestMethod]
    public void TestWithLoggerReceivesPrintOutput()
    {
        var log = new StringWriter();
        var result = Kcl.Run("print(\"hello\")\na = 1", KclOptions.WithLogger(log));
        Assert.AreEqual("hello\n", log.ToString());
        Assert.AreEqual(1L, result.First()!.Get("a"));

        // The output is written before the evaluation error is raised.
        var failedLog = new StringWriter();
        Assert.ThrowsException<KclException>(
            () => Kcl.Run("print(\"before\")\nassert False", KclOptions.WithLogger(failedLog)));
        Assert.AreEqual("before\n", failedLog.ToString());
    }

    [TestMethod]
    public void TestWithPrintOverridesASTWritesOverridesBack()
    {
        string dir = NewTempDir();
        try
        {
            var main = Path.Combine(dir, "main.k");
            File.WriteAllText(main, "a = 1\n");

            // Without the flag the override only changes the result.
            var plain = Kcl.RunFiles(new[] { main }, KclOptions.WithOverrides("a=2"));
            Assert.AreEqual(2L, plain.First()!.Get("a"));
            Assert.AreEqual("a = 1\n", File.ReadAllText(main));

            // A later false wins over an earlier true.
            Kcl.RunFiles(
                new[] { main },
                KclOptions.WithOverrides("a=2"),
                KclOptions.WithPrintOverridesAST(true),
                KclOptions.WithPrintOverridesAST(false));
            Assert.AreEqual("a = 1\n", File.ReadAllText(main));

            var printed = Kcl.RunFiles(
                new[] { main },
                KclOptions.WithOverrides("a=2"),
                KclOptions.WithPrintOverridesAST(true));
            Assert.AreEqual(2L, printed.First()!.Get("a"));
            Assert.AreEqual("a = 2\n", File.ReadAllText(main));
        }
        finally
        {
            Directory.Delete(dir, true);
        }
    }

    [TestMethod]
    public void TestWithFastEval()
    {
        var result = Kcl.Run(
            "schema A:\n    x: int = 1\n    y: int = x * 2\n\na = A {x = 3}\nb = [i * 2 for i in range(3)]",
            KclOptions.WithFastEval(true));
        Assert.AreEqual(6L, result.First()!.Get("a.y"));
        Assert.AreEqual(4L, result.First()!.Get("b.2"));
    }

    [TestMethod]
    public void TestWithSourcemapOutput()
    {
        var path = Path.Combine(parentDirectory, "test_data", "schema.k");
        Assert.AreEqual("", Kcl.RunFiles(new[] { path }).GetSourcemap());

        var result = Kcl.RunFiles(new[] { path }, KclOptions.WithSourcemapOutput("schema.k.map"));
        Assert.AreEqual(2L, result.First()!.Get("app.replicas"));
        using var sourcemap = JsonDocument.Parse(result.GetSourcemap());
        Assert.AreEqual(3, sourcemap.RootElement.GetProperty("version").GetInt32());
        Assert.AreEqual("schema.k.map", sourcemap.RootElement.GetProperty("file").GetString());
        var sources = sourcemap.RootElement.GetProperty("sources");
        Assert.AreEqual(1, sources.GetArrayLength());
        StringAssert.EndsWith(sources[0].GetString(), "schema.k");

        // The map covers the YAML output, so a JSON-only run has none.
        var jsonOnly = Kcl.RunFiles(
            new[] { path },
            KclOptions.WithSourcemapOutput("schema.k.map"),
            KclOptions.WithFormat("json"));
        Assert.AreEqual(2L, jsonOnly.First()!.Get("app.replicas"));
        Assert.AreEqual("", jsonOnly.GetSourcemap());

        // A result without documents keeps the map too.
        var empty = Kcl.ExecResultToKclResult(new ExecProgramResult { Sourcemap = "{\"version\":3}" }, null);
        Assert.AreEqual(0, empty.Count);
        Assert.AreEqual("{\"version\":3}", empty.GetSourcemap());
    }

    [TestMethod]
    public void TestNewOptionsMaterialise()
    {
        var unset = new KclOptionBag().ToExecProgramArgs();
        Assert.IsFalse(unset.PrintOverrideAst);
        Assert.IsFalse(unset.FastEval);
        Assert.IsFalse(unset.HasSourcemapOutput);

        var bag = new KclOptionBag();
        KclOptions.WithPrintOverridesAST(true).Apply(bag);
        KclOptions.WithFastEval(true).Apply(bag);
        KclOptions.WithSourcemapOutput("out.map").Apply(bag);
        var args = bag.ToExecProgramArgs();
        Assert.IsTrue(args.PrintOverrideAst);
        Assert.IsTrue(args.FastEval);
        Assert.IsTrue(args.HasSourcemapOutput);
        Assert.AreEqual("out.map", args.SourcemapOutput);

        // Like the other flags, the last value given wins.
        KclOptions.WithFastEval(false).Apply(bag);
        Assert.IsFalse(bag.ToExecProgramArgs().FastEval);
    }

    // ------------------------------------------------------------------
    // KclResult / KclResultList accessors
    // ------------------------------------------------------------------

    [TestMethod]
    public void TestResultDottedGet()
    {
        var result = Kcl.Run("x = [{v = 1}, {v = 2}]\ny = {\"a-b\": {\"c\": 42}}");
        var doc = result.First()!;
        Assert.AreEqual(2L, doc.Get("x.1.v"));
        Assert.AreEqual(42L, doc.Get("y.a-b.c"));
        Assert.IsNull(doc.Get("x.9.v"));
        Assert.IsNull(doc.Get("missing.key"));
        Assert.AreEqual(2, doc.Get<List<object?>>("x")!.Count);
    }

    [TestMethod]
    public void TestResultListAccessors()
    {
        var result = Kcl.Run("a = 1");
        Assert.AreEqual(1, result.Count);
        Assert.AreSame(result.First(), result.Get(0));
        Assert.AreSame(result.First(), result.Last());
        Assert.IsNull(result.Get(1));
        Assert.ThrowsException<KclException>(() => result.ToList());
        Assert.ThrowsException<KclException>(() => result.First()!.ToList());
    }

    [TestMethod]
    public void TestResultToMapOnScalarThrows()
    {
        var result = Kcl.Run("x = [1, 2, 3]", KclOptions.WithSelectors("x"));
        Assert.AreEqual(3, result.ToList().Count);
        Assert.ThrowsException<KclException>(() => result.ToMap());
    }

    [TestMethod]
    public void TestResultJsonStringRoundTrip()
    {
        var result = Kcl.Run("a = 1\nb = \"x\"");
        StringAssert.Contains(result.First()!.JsonString(), "\"a\": 1");
    }

    // ------------------------------------------------------------------
    // SplitDocuments (internal, exercised here through InternalsVisibleTo)
    // ------------------------------------------------------------------

    [TestMethod]
    public void TestSplitDocuments()
    {
        var docs = Kcl.SplitDocuments("a: 1\n---\nb: 2\n");
        Assert.AreEqual(2, docs.Count);
        StringAssert.Contains(docs[0], "a: 1");
        StringAssert.Contains(docs[1], "b: 2");

        // Separators may carry trailing comments or whitespace.
        Assert.AreEqual(2, Kcl.SplitDocuments("a: 1\n--- # comment\nb: 2").Count);
        Assert.AreEqual(2, Kcl.SplitDocuments("a: 1\n--- \nb: 2").Count);

        // No separator: single document, empty input: none.
        Assert.AreEqual(1, Kcl.SplitDocuments("a: 1").Count);
        Assert.AreEqual(0, Kcl.SplitDocuments("").Count);

        // Anything but a comment after the separator is an error (kcl-go semantics).
        Assert.ThrowsException<KclException>(() => Kcl.SplitDocuments("a: 1\n--- oops\nb: 2"));
    }

    // ------------------------------------------------------------------
    // Settings files
    // ------------------------------------------------------------------

    [TestMethod]
    public void TestWithSettings()
    {
        string dir = NewTempDir();
        try
        {
            File.WriteAllText(Path.Combine(dir, "main.k"),
                "result = option(\"who\") + \"-\" + option(\"mode\")\nz = 1\na = 2");
            File.WriteAllText(Path.Combine(dir, "kcl.yaml"), """
kcl_cli_configs:
  files:
    - main.k
  sort_keys: true
  disable_none: true
  strict_range_check: true
  verbose: 1
kcl_options:
  - key: who
    value: settings
  - key: mode
    value: fast
""");
            var result = Kcl.RunFiles(
                Array.Empty<string>(),
                KclOptions.WithWorkDir(dir),
                KclOptions.WithSettings(Path.Combine(dir, "kcl.yaml")));
            Assert.AreEqual("settings-fast", result.First()!.Get("result"));
            // sort_keys from the settings file took effect.
            CollectionAssert.AreEqual(new[] { "a", "result", "z" }, result.ToMap().Keys.ToList());
        }
        finally
        {
            Directory.Delete(dir, true);
        }
    }

    [TestMethod]
    public void TestWithSettingsOverridesAndMergeOrder()
    {
        string dir = NewTempDir();
        try
        {
            File.WriteAllText(Path.Combine(dir, "main.k"), "x = \"default\"");
            File.WriteAllText(Path.Combine(dir, "kcl.yaml"), """
kcl_cli_configs:
  files:
    - main.k
  overrides:
    - 'x="settings"'
""");
            // Settings overrides apply on their own...
            var fromSettings = Kcl.RunFiles(
                Array.Empty<string>(),
                KclOptions.WithWorkDir(dir),
                KclOptions.WithSettings(Path.Combine(dir, "kcl.yaml")));
            Assert.AreEqual("settings", fromSettings.First()!.Get("x"));

            // ...and options applied after WithSettings win for scalars/lists
            // appended later (kcl-go Option.Merge order semantics).
            var fromOption = Kcl.RunFiles(
                Array.Empty<string>(),
                KclOptions.WithWorkDir(dir),
                KclOptions.WithSettings(Path.Combine(dir, "kcl.yaml")),
                KclOptions.WithOverrides("x=\"option\""));
            Assert.AreEqual("option", fromOption.First()!.Get("x"));
        }
        finally
        {
            Directory.Delete(dir, true);
        }
    }

    [TestMethod]
    public void TestWithSettingsPackageMaps()
    {
        string dir = NewTempDir();
        try
        {
            File.WriteAllText(Path.Combine(dir, "main.k"), "a = 1");
            File.WriteAllText(Path.Combine(dir, "kcl.yaml"), """
kcl_cli_configs:
  files:
    - main.k
  package_maps:
    mypkg: /vendor/mypkg
""");
            var result = Kcl.RunFiles(
                Array.Empty<string>(),
                KclOptions.WithWorkDir(dir),
                KclOptions.WithSettings(Path.Combine(dir, "kcl.yaml")));
            Assert.AreEqual(1L, result.First()!.Get("a"));
        }
        finally
        {
            Directory.Delete(dir, true);
        }
    }

    [TestMethod]
    public void TestWithSettingsExistingTestDataFile()
    {
        // The repo's own settings fixture: strict_range_check + one kcl_option.
        var settings = Path.Combine(parentDirectory, "test_data", "settings", "kcl.yaml");
        var result = Kcl.Run("a = 1", KclOptions.WithSettings(settings));
        Assert.AreEqual(1L, result.First()!.Get("a"));
    }

    static string NewTempDir()
    {
        string dir = Path.Combine(Path.GetTempPath(), "kcl-facade-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(dir);
        return dir;
    }

    static string FindCsprojInParentDirectory(string directory)
    {
        string parent = Directory.GetParent(directory).FullName;
        string csprojFilePath = Directory.GetFiles(parent, "*.csproj").FirstOrDefault();

        if (csprojFilePath != null)
        {
            return parent;
        }
        else if (parent == directory)
        {
            return null;
        }
        else
        {
            return FindCsprojInParentDirectory(parent);
        }
    }
}
