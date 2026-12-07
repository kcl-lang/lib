package com.kcl;

import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;

import org.junit.Assert;
import org.junit.Rule;
import org.junit.Test;
import org.junit.rules.TemporaryFolder;

import com.kcl.api.Spec.ExecProgramArgs;

/**
 * Tests for the high-level {@link Kcl} facade: inline code runs, file runs, error propagation, kcl.yaml settings
 * parsing, option merging and {@link KCLResult} accessors.
 */
public class KclFacadeTest {

    private static final String FACADE_DIR = "./src/test_data/facade";

    @Rule
    public TemporaryFolder tmp = new TemporaryFolder();

    @Test
    public void testRunInlineCode() {
        KCLResultList result = Kcl.run("a = 1\nb = {c = \"x\"}");
        Assert.assertEquals(1, result.size());
        KCLResult first = result.first();
        Assert.assertEquals(Optional.of(1), first.getInt("a"));
        Assert.assertEquals(Optional.of("x"), first.getString("b.c"));
        Assert.assertEquals("x", first.get("b", Map.class).orElse(null).get("c"));
        Assert.assertEquals(2, first.toMap().size());
        Assert.assertTrue(result.getRawYamlResult().contains("a: 1"));
        Assert.assertTrue(result.getRawJsonResult().contains("\"a\": 1"));
    }

    @Test
    public void testRunInlineCodeWithOverrides() {
        KCLResultList result = Kcl.run("a = 1", Kcl.withOverrides("a=2"));
        Assert.assertEquals(Optional.of(2), result.first().getInt("a"));
    }

    @Test
    public void testRunInlineCodeWithSelectors() {
        KCLResultList result = Kcl.run("a = 1\nb = {c = 2}", Kcl.withSelectors("b"));
        Assert.assertNull(result.first().get("a"));
        Assert.assertEquals(Optional.of(2), result.first().getInt("c"));
        Assert.assertNull(result.first().get("missing.key"));
    }

    @Test
    public void testRunMultiDocumentYaml() {
        KCLResultList result = Kcl.run("import manifests\nmanifests.yaml_stream([{x = 1}, {y = 2}])");
        Assert.assertEquals(2, result.size());
        Assert.assertEquals(Optional.of(1), result.get(0).getInt("x"));
        Assert.assertEquals(Optional.of(2), result.get(1).getInt("y"));
        Assert.assertEquals(Optional.of(2), result.tail().getInt("y"));
        Assert.assertTrue(result.getRawYamlResult().contains("---"));
        Assert.assertTrue(result.get(0).yamlString().contains("x: 1"));
    }

    @Test
    public void testRunMixedStreamDocuments() {
        // The runtime's JSON stream only holds the mapping documents of a
        // stream; None, lists and scalars are in yaml_result alone.
        String code = "import manifests\nmanifests.yaml_stream([{a = 1}, None, {b = 2}, [1, 2], \"s\", {c = 3}])";
        KCLResultList result = Kcl.run(code);
        Assert.assertEquals(6, result.size());
        Assert.assertEquals(Optional.of(1), result.get(0).getInt("a"));
        Assert.assertEquals("null", result.get(1).yamlString());
        Assert.assertNull(result.get(1).getValue());
        Assert.assertEquals("b: 2", result.get(2).yamlString());
        Assert.assertEquals(Optional.of(2), result.get(2).getInt("b"));
        Assert.assertNull(result.get(2).get("c"));
        Assert.assertEquals(Arrays.asList(1, 2), result.get(3).toList());
        Assert.assertEquals("s", result.get(4).getValue());
        Assert.assertEquals(Optional.of(3), result.get(5).getInt("c"));

        // a scalar ahead of a mapping
        KCLResultList scalarFirst = Kcl.run("import manifests\nmanifests.yaml_stream([1, {a = 1}])");
        Assert.assertEquals(2, scalarFirst.size());
        Assert.assertEquals(1, scalarFirst.get(0).getValue());
        Assert.assertEquals(Optional.of(1), scalarFirst.get(1).getInt("a"));
    }

    @Test
    public void testRunStreamListsHoldingMappings() {
        // The JSON stream also holds each mapping found inside a list
        // document, but not the list itself, so the counts can agree while a
        // document is paired with another one's value.
        KCLResultList result = Kcl.run("import manifests\nmanifests.yaml_stream([[{a = 1}], {b = 2}])");
        Assert.assertEquals(2, result.size());
        Assert.assertEquals(Collections.singletonList(Collections.singletonMap("a", 1)), result.get(0).toList());
        Assert.assertEquals(Optional.of(2), result.get(1).getInt("b"));

        // a lone list document holding a mapping
        KCLResultList single = Kcl.run("import manifests\nmanifests.yaml_stream([[1, {a = 1}]])");
        Assert.assertEquals(1, single.size());
        Assert.assertEquals(Arrays.asList(1, Collections.singletonMap("a", 1)), single.get(0).toList());

        // a list picked with a path selector is the JSON result itself
        KCLResultList selected = Kcl.run("a = [1, {b = 2}]", Kcl.withSelectors("a"));
        Assert.assertEquals(1, selected.size());
        Assert.assertEquals(Arrays.asList(1, Collections.singletonMap("b", 2)), selected.get(0).toList());
    }

    @Test
    public void testRunFiles() {
        KCLResultList result = Kcl.runFiles("./src/test_data/schema.k");
        Assert.assertEquals(Optional.of(2), result.first().getInt("app.replicas"));

        KCLResultList listed = Kcl.runFiles(Arrays.asList("./src/test_data/schema.k"));
        Assert.assertEquals(Optional.of(2), listed.first().getInt("app.replicas"));
    }

    @Test
    public void testRunFilesWithExternalPkgs() {
        Map<String, String> pkgs = new HashMap<String, String>();
        // The external package root must live outside the main file's package
        // tree: mapping a directory inside the current package is rejected as
        // an ambiguity between the current and vendor package.
        pkgs.put("pkg", "./src/ext_test_data/pkg");
        KCLResultList result = Kcl.runFiles("./src/ext_test_data/main/schema.k", Kcl.withExternalPkgs(pkgs));
        Assert.assertEquals(Optional.of(2), result.first().getInt("app.replicas"));
    }

    @Test
    public void testRunThrowsOnEvalError() {
        KclException err = Assert.assertThrows(KclException.class, () -> Kcl.run("a = = 1"));
        Assert.assertFalse(err.getMessage().isEmpty());
    }

    @Test
    public void testRunThrowsWhenNoInputOrBadSettings() {
        Assert.assertThrows(KclException.class, () -> Kcl.runWithOpts());
        Assert.assertThrows(KclException.class, () -> Kcl.run("a = 1", Kcl.withSettings("no/such/kcl.yaml")));
    }

    @Test
    public void testSettingsRun() {
        KCLResultList result = Kcl.runWithOpts(Kcl.withSettings(FACADE_DIR + "/kcl.yaml"), Kcl.withWorkDir(FACADE_DIR));
        // path_selector selects INTO the path, yielding the app subtree
        Map<String, Object> doc = result.toMap();
        Assert.assertEquals(2, doc.size());
        Assert.assertTrue(doc.containsKey("replicas"));
        // overrides are applied
        Assert.assertEquals(Optional.of(4), result.first().getInt("replicas"));
        // kcl_options become option() arguments
        Assert.assertEquals(Optional.of("prod"), result.first().getString("name"));
        // sort_keys is observable in the raw YAML key order
        Assert.assertTrue(result.getRawYamlResult().indexOf("name:") < result.getRawYamlResult().indexOf("replicas:"));
    }

    @Test
    public void testSettingsDisableNoneAndOverlay() {
        // settings file sets disable_none: true, so `nothing` is omitted
        KCLResultList disabled = Kcl.runWithOpts(Kcl.withSettings(FACADE_DIR + "/kcl_none.yaml"),
                Kcl.withWorkDir(FACADE_DIR));
        Assert.assertNull(disabled.first().get("nothing"));
        Assert.assertEquals(Optional.of("dev"), disabled.first().getString("app.name"));

        // kcl-go merge semantics: withDisableNone(false) does not turn the
        // flag back off, `nothing` stays omitted
        KCLResultList overlay = Kcl.runWithOpts(Kcl.withSettings(FACADE_DIR + "/kcl_none.yaml"),
                Kcl.withWorkDir(FACADE_DIR), Kcl.withDisableNone(false));
        Assert.assertNull(overlay.first().get("nothing"));

        // without a settings file the explicit true takes effect
        KCLResultList plain = Kcl.run("nothing = None\nother = 1", Kcl.withDisableNone(true));
        Assert.assertNull(plain.first().get("nothing"));
        Assert.assertEquals(Optional.of(1), plain.first().getInt("other"));
        // and by default None values are kept
        KCLResultList withNone = Kcl.run("nothing = None\nother = 1");
        Assert.assertTrue(withNone.first().toMap().containsKey("nothing"));
    }

    @Test
    public void testSettingsParsingDetails() {
        ExecProgramArgs args = loadSettings(FACADE_DIR + "/kcl.yaml", FACADE_DIR);
        // relative file entries resolve against the work dir
        Assert.assertEquals(Arrays.asList("src/test_data/facade/main.k"), args.getKFilenameListList());
        Assert.assertTrue(args.getDisableNone());
        Assert.assertTrue(args.getSortKeys());
        Assert.assertTrue(args.getStrictRangeCheck());
        Assert.assertTrue(args.getShowHidden());
        Assert.assertEquals(2, args.getVerbose());
        Assert.assertEquals(1, args.getDebug());
        Assert.assertEquals(Arrays.asList("app"), args.getPathSelectorList());
        Assert.assertEquals(Arrays.asList("app.replicas=4"), args.getOverridesList());
        // kcl_options: scalars become plain strings
        Assert.assertEquals("prod", args.getArgs(0).getValue());
        // kcl_options: map values become JSON with document order preserved
        Assert.assertEquals("{\"b\":2,\"a\":1}", args.getArgs(1).getValue());

        // singular `file:` is honoured too
        ExecProgramArgs singular = loadSettings(FACADE_DIR + "/kcl_file.yaml", FACADE_DIR);
        Assert.assertEquals(Arrays.asList("src/test_data/facade/main.k"), singular.getKFilenameListList());
    }

    private static ExecProgramArgs loadSettings(String path, String workDir) {
        ExecProgramArgs.Builder builder = ExecProgramArgs.newBuilder();
        KclSettingsFile.load(path).applyTo(builder, workDir);
        return builder.build();
    }

    @Test
    public void testShowHiddenOption() {
        String code = "_hidden = 1\nvisible = 2";
        Assert.assertNull(Kcl.run(code).first().get("_hidden"));
        Assert.assertEquals(Optional.of(1), Kcl.run(code, Kcl.withShowHidden(true)).first().getInt("_hidden"));
    }

    @Test
    public void testArgsOption() {
        Map<String, String> args = new HashMap<String, String>();
        args.put("env", "staging");
        KCLResultList result = Kcl.run("name = option(\"env\")", Kcl.withArgs(args));
        Assert.assertEquals(Optional.of("staging"), result.first().getString("name"));
    }

    @Test
    public void testLoggerReceivesPrintOutput() {
        StringBuilder log = new StringBuilder();
        KCLResultList result = Kcl.run("print(\"hello\")\na = 1", Kcl.withLogger(log));
        Assert.assertEquals("hello\n", log.toString());
        Assert.assertEquals(Optional.of(1), result.first().getInt("a"));

        // the output is written before the evaluation error is raised
        StringBuilder failedLog = new StringBuilder();
        Assert.assertThrows(KclException.class,
                () -> Kcl.run("print(\"before\")\nassert False", Kcl.withLogger(failedLog)));
        Assert.assertEquals("before\n", failedLog.toString());

        // a logger that cannot be written to fails the run
        Appendable broken = new Appendable() {
            @Override
            public Appendable append(CharSequence csq) throws IOException {
                throw new IOException("disk full");
            }

            @Override
            public Appendable append(CharSequence csq, int start, int end) throws IOException {
                throw new IOException("disk full");
            }

            @Override
            public Appendable append(char c) throws IOException {
                throw new IOException("disk full");
            }
        };
        KclException err = Assert.assertThrows(KclException.class,
                () -> Kcl.run("print(\"x\")", Kcl.withLogger(broken)));
        Assert.assertTrue(err.getMessage().contains("disk full"));
        // without print() output the logger is not called
        Assert.assertEquals(Optional.of(1), Kcl.run("a = 1", Kcl.withLogger(broken)).first().getInt("a"));
    }

    @Test
    public void testPrintOverridesASTWritesOverridesBack() throws IOException {
        File main = tmp.newFile("main.k");
        Files.write(main.toPath(), "a = 1\n".getBytes(StandardCharsets.UTF_8));

        KCLResultList plain = Kcl.runFiles(main.getPath(), Kcl.withOverrides("a=2"));
        Assert.assertEquals(Optional.of(2), plain.first().getInt("a"));
        Assert.assertEquals("a = 1\n", readFile(main));

        KCLResultList printed = Kcl.runFiles(main.getPath(), Kcl.withOverrides("a=2"), Kcl.withPrintOverridesAST(true));
        Assert.assertEquals(Optional.of(2), printed.first().getInt("a"));
        Assert.assertEquals("a = 2\n", readFile(main));
    }

    private static String readFile(File file) throws IOException {
        return new String(Files.readAllBytes(file.toPath()), StandardCharsets.UTF_8);
    }

    @Test
    public void testSourcemapOutput() throws IOException {
        Assert.assertEquals("", Kcl.runFiles("./src/test_data/schema.k").getSourcemap());

        KCLResultList result = Kcl.runFiles("./src/test_data/schema.k", Kcl.withSourcemapOutput("schema.k.map"));
        Assert.assertEquals(Optional.of(2), result.first().getInt("app.replicas"));
        Map<?, ?> sourcemap = KclMappers.json().readValue(result.getSourcemap(), Map.class);
        Assert.assertEquals(3, sourcemap.get("version"));
        Assert.assertEquals("schema.k.map", sourcemap.get("file"));
        List<?> sources = (List<?>) sourcemap.get("sources");
        Assert.assertEquals(1, sources.size());
        Assert.assertTrue(sources.get(0).toString().endsWith("schema.k"));
    }

    @Test
    public void testFastEvalOption() {
        KCLResultList result = Kcl.run("a = [i * 2 for i in range(3)]", Kcl.withFastEval(true));
        Assert.assertEquals(Arrays.asList(0, 2, 4), result.first().get("a"));
    }

    @Test
    public void testRunOptionsReachExecProgramArgs() {
        ExecProgramArgs unset = materialize(Kcl.withCode("a = 1"));
        Assert.assertFalse(unset.getPrintOverrideAst());
        Assert.assertFalse(unset.getFastEval());
        Assert.assertFalse(unset.hasSourcemapOutput());

        ExecProgramArgs set = materialize(Kcl.withPrintOverridesAST(true), Kcl.withFastEval(true),
                Kcl.withSourcemapOutput("first.map"), Kcl.withSourcemapOutput("main.k.map"));
        Assert.assertTrue(set.getPrintOverrideAst());
        Assert.assertTrue(set.getFastEval());
        // the last path wins
        Assert.assertEquals("main.k.map", set.getSourcemapOutput());
    }

    private static ExecProgramArgs materialize(KclOption... options) {
        KclOptionBag bag = new KclOptionBag();
        bag.applyAll(Arrays.asList(options));
        return bag.toExecProgramArgs();
    }

    @Test
    public void testKclResultTypedAccessors() {
        KCLResult result = Kcl.run("s = \"1\"\ni = 2\nf = 1.5\nt = True\nl = [1, 2]").first();
        Assert.assertEquals(Optional.of("1"), result.getString("s"));
        Assert.assertEquals(Optional.of(2), result.getInt("i"));
        Assert.assertEquals(Optional.of(1.5), result.getDouble("f"));
        Assert.assertEquals(Optional.of(true), result.getBoolean("t"));
        Assert.assertEquals(Optional.of(2), result.getInt("l.1"));
        Assert.assertFalse(result.getInt("missing").isPresent());
        Assert.assertThrows(KclException.class, () -> result.getInt("s"));
        Assert.assertThrows(KclException.class, result::toList);
    }

    @Test
    public void testExecResultToKCLResult() {
        // one JSON stream value per YAML document
        com.kcl.api.Spec.ExecProgramResult multi = com.kcl.api.Spec.ExecProgramResult.newBuilder()
                .setJsonResult("{\"x\": 1}\n{\"y\": 2}").setYamlResult("x: 1\n---\n'y': 2").build();
        KCLResultList parsed = Kcl.execResultToKCLResult(multi);
        Assert.assertEquals(2, parsed.size());
        Assert.assertEquals(Optional.of(1), parsed.get(0).getInt("x"));
        Assert.assertEquals(Optional.of(2), parsed.get(1).getInt("y"));
        Assert.assertEquals("x: 1", parsed.get(0).yamlString().trim());

        // a stream holding a single whole-document list
        com.kcl.api.Spec.ExecProgramResult listDoc = com.kcl.api.Spec.ExecProgramResult.newBuilder()
                .setJsonResult("[[1, 2]]").setYamlResult("- 1\n- 2").build();
        Assert.assertEquals(Arrays.asList(1, 2), Kcl.execResultToKCLResult(listDoc).first().toList());

        // fewer JSON values than documents: every document is decoded from its YAML
        com.kcl.api.Spec.ExecProgramResult mixed = com.kcl.api.Spec.ExecProgramResult.newBuilder()
                .setJsonResult("{\"x\": 1}\n{\"y\": 2}").setYamlResult("x: 1\n---\nnull\n---\n'y': 2\n---\n- 3")
                .build();
        KCLResultList mixedParsed = Kcl.execResultToKCLResult(mixed);
        Assert.assertEquals(4, mixedParsed.size());
        Assert.assertEquals(Optional.of(1), mixedParsed.get(0).getInt("x"));
        Assert.assertNull(mixedParsed.get(1).getValue());
        Assert.assertEquals(Optional.of(2), mixedParsed.get(2).getInt("y"));
        Assert.assertEquals(Arrays.asList(3), mixedParsed.get(3).toList());

        // err_message becomes an exception
        com.kcl.api.Spec.ExecProgramResult failed = com.kcl.api.Spec.ExecProgramResult.newBuilder()
                .setErrMessage("boom").build();
        KclException err = Assert.assertThrows(KclException.class, () -> Kcl.execResultToKCLResult(failed));
        Assert.assertEquals("boom", err.getMessage());

        // a blank JSON mirror yields an empty result list
        com.kcl.api.Spec.ExecProgramResult noJson = com.kcl.api.Spec.ExecProgramResult.newBuilder()
                .setYamlResult("a: 1").build();
        Assert.assertTrue(Kcl.execResultToKCLResult(noJson).isEmpty());
    }

    @Test
    public void testOptionMergeOrderAppends() {
        KCLResultList result = Kcl.run("a = \"seed\"", Kcl.withCode("b = \"extra\""));
        Assert.assertEquals(Optional.of("seed"), result.first().getString("a"));
        Assert.assertEquals(Optional.of("extra"), result.first().getString("b"));
    }
}
