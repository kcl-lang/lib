package com.kcl

import com.fasterxml.jackson.databind.MappingIterator
import com.kcl.api.API
import com.kcl.api.Spec.Argument
import com.kcl.api.Spec.ExecProgramArgs
import com.kcl.api.Spec.ExecProgramResult
import com.kcl.api.Spec.ExternalPkg
import java.io.IOException

/**
 * High-level entry points for evaluating KCL, modelled on the capabilities
 * of kcl-go's `pkg/kcl` with a Kotlin-first shape: [run] evaluates in-memory
 * source, [runFiles] evaluates files, every entry point takes either
 * [KclOption] factories or a trailing configuration lambda, and failures
 * always raise [KclException] rather than returning error values.
 *
 * ```kotlin
 * val result = Kcl.run("a = 1\nb = {c = \"x\"}") {
 *     overrides += "a=2"
 * }
 * val doc = Kcl.runFiles(listOf("main.k"), Kcl.withWorkDir("."))
 * ```
 */
object Kcl {

    // ------------------------------------------------------------------
    // Entry points
    // ------------------------------------------------------------------

    /**
     * Evaluate the in-memory KCL source [code] with optional [options].
     * Mirrors kcl-go's `Run` combined with `WithCode`.
     *
     * @throws KclException when no input is given, the settings file is
     *     invalid, or the run fails (transport error or non-empty
     *     `err_message`)
     */
    @JvmStatic
    fun run(code: String, vararg options: KclOption): KCLResultList =
        exec(options.asList(), kCodes = listOf(code))

    /** DSL variant of [run] with a trailing configuration lambda. */
    fun run(code: String, configure: KclOptionBag.() -> Unit): KCLResultList =
        run(code, KclOption { bag -> bag.apply(configure) })

    /** Evaluate the KCL file at [path]. Single-file variant of [runFiles]. */
    @JvmStatic
    fun runFiles(path: String, vararg options: KclOption): KCLResultList =
        runFiles(listOf(path), *options)

    /**
     * Evaluate the KCL files in [paths] with optional [options]. Mirrors
     * kcl-go's `RunFiles`.
     */
    @JvmStatic
    fun runFiles(paths: List<String>, vararg options: KclOption): KCLResultList =
        exec(options.asList(), kFilenames = paths)

    /** DSL variant of [runFiles] with a trailing configuration lambda. */
    fun runFiles(paths: List<String>, configure: KclOptionBag.() -> Unit): KCLResultList =
        runFiles(paths, KclOption { bag -> bag.apply(configure) })

    /**
     * Evaluate with only [options] (no seeded input); specify files or code
     * through [withKFilenames]/[withCode] or a settings file. Equivalent to
     * kcl-go's `RunWithOpts`.
     *
     * @throws KclException when no input is given, the settings file is
     *     invalid, or the run fails
     */
    @JvmStatic
    fun runWithOpts(vararg options: KclOption): KCLResultList = exec(options.asList())

    // ------------------------------------------------------------------
    // Option factories
    // ------------------------------------------------------------------

    /** Append in-memory KCL source codes to the program (kcl-go `WithCode`). */
    fun withCode(vararg codes: String): KclOption = KclOption { it.kCodes += codes }

    /** Append KCL file paths to the program (kcl-go `WithKFilenames`). */
    fun withKFilenames(vararg paths: String): KclOption = KclOption { it.kFilenames += paths }

    /** Set the working directory for the evaluation (kcl-go `WithWorkDir`). */
    fun withWorkDir(workDir: String): KclOption = KclOption { it.workDir = workDir }

    /** Set override specs (the `-O` flag). */
    fun withOverrides(vararg specs: String): KclOption = KclOption { it.overrides += specs }

    /** Set override specs (the `-O` flag). */
    fun withOverrides(specs: List<String>): KclOption = KclOption { it.overrides += specs }

    /** Set path selectors (the `-S` flag). */
    fun withSelectors(vararg selectors: String): KclOption = KclOption { it.selectors += selectors }

    /** Set path selectors (the `-S` flag). */
    fun withSelectors(selectors: List<String>): KclOption = KclOption { it.selectors += selectors }

    /**
     * Record a `kcl.yaml` settings file whose fields provide the base program
     * arguments (kcl-go `WithSettings`). Explicit `with*` options override
     * the file. An unreadable or invalid file fails the run.
     */
    fun withSettings(path: String): KclOption = KclOption { it.settingsPath = path }

    /**
     * Toggle `disable_none` (the `-n` flag). Like kcl-go's `Merge`, only
     * `true` takes effect; `false` leaves the current value untouched.
     */
    fun withDisableNone(disableNone: Boolean): KclOption = KclOption { it.disableNone = disableNone }

    /** Toggle `sort_keys` (the `-k` flag); only `true` takes effect. */
    fun withSortKeys(sortKeys: Boolean): KclOption = KclOption { it.sortKeys = sortKeys }

    /** Toggle `show_hidden` (the `-H` flag); only `true` takes effect. */
    fun withShowHidden(showHidden: Boolean): KclOption = KclOption { it.showHidden = showHidden }

    /** Toggle `include_schema_type_path`; only `true` takes effect. */
    fun withIncludeSchemaTypePath(include: Boolean): KclOption =
        KclOption { it.includeSchemaTypePath = include }

    /** Toggle `strict_range_check`; only `true` takes effect. */
    fun withStrictRangeCheck(strict: Boolean): KclOption = KclOption { it.strictRangeCheck = strict }

    /**
     * Toggle `print_override_ast`: also write the [withOverrides] specs back
     * to the source files (kcl-go `WithPrintOverridesAST`); only `true`
     * takes effect.
     */
    fun withPrintOverridesAST(printOverridesAST: Boolean): KclOption =
        KclOption { it.printOverrideAst = printOverridesAST }

    /** Toggle `fast_eval`, the fast evaluation mode; only `true` takes effect. */
    fun withFastEval(fastEval: Boolean): KclOption = KclOption { it.fastEval = fastEval }

    /**
     * Request a Source Map v3 document mapping the YAML output back to the
     * KCL source (kcl-go `WithSourcemapOutput`). The document is returned in
     * [KCLResultList.sourcemap]; [path] is recorded as its `file` entry, and
     * no file is written.
     */
    fun withSourcemapOutput(path: String): KclOption = KclOption { it.sourcemapOutput = path }

    /**
     * Write the runtime's `log_message`, the output of `print()`, to
     * [logger] (kcl-go `WithLogger`). Any [Appendable] works, such as
     * `System.out`, a [java.io.Writer] or a [StringBuilder]. The output is
     * written before an evaluation error is raised, so it is kept for failed
     * runs too. A failed write raises [KclException].
     */
    fun withLogger(logger: Appendable): KclOption = KclOption { it.logger = logger }

    /** Attach external packages (the `-E` flag) as package name to path entries. */
    fun withExternalPkgs(nameToPath: Map<String, String>): KclOption = KclOption { bag ->
        bag.externalPkgs += nameToPath.map { (name, path) ->
            ExternalPkg.newBuilder().setPkgName(name).setPkgPath(path).build()
        }
    }

    /** Set `option(...)` arguments (the `-D` flag). */
    fun withArgs(nameToValue: Map<String, String>): KclOption = KclOption { bag ->
        bag.args += nameToValue.map { (name, value) ->
            Argument.newBuilder().setName(name).setValue(value).build()
        }
    }

    /** Set the verbose level; only positive values take effect. */
    fun withVerbose(verbose: Int): KclOption = KclOption { it.verbose = verbose }

    /** Set the debug level; only non-zero values take effect. */
    fun withDebug(debug: Boolean): KclOption = KclOption { it.debug = if (debug) 1 else 0 }

    // ------------------------------------------------------------------
    // Internal plumbing
    // ------------------------------------------------------------------

    private fun exec(
        options: List<KclOption>,
        kCodes: List<String> = emptyList(),
        kFilenames: List<String> = emptyList(),
    ): KCLResultList {
        val bag = KclOptionBag()
        options.forEach { it.apply(bag) }
        bag.kCodes += kCodes
        bag.kFilenames += kFilenames
        val args = bag.toExecProgramArgs()
        if (args.kFilenameListCount == 0 && args.kCodeListCount == 0) {
            throw KclException("kcl.Run: no kcl file or code")
        }
        val resp = try {
            API().execProgram(args)
        } catch (e: Exception) {
            throw KclException(e.message ?: "kcl exec failed", e)
        }
        writeLogMessage(bag.logger, resp.logMessage)
        return execResultToKCLResult(resp)
    }

    /**
     * Write `log_message` to the logger before `err_message` is checked, as
     * kcl-go's `ExecResultToKCLResult` does.
     */
    private fun writeLogMessage(logger: Appendable?, logMessage: String) {
        if (logger == null || logMessage.isEmpty()) {
            return
        }
        try {
            logger.append(logMessage)
        } catch (e: IOException) {
            throw KclException("failed to write the KCL log message: ${e.message}", e)
        }
    }

    /**
     * Turn an [ExecProgramResult] into a [KCLResultList], mirroring kcl-go's
     * `ExecResultToKCLResult`: a non-empty `err_message` becomes an
     * exception, and the document list is built by splitting `yaml_result`
     * on `---` separators.
     *
     * The values come from the runtime JSON stream when it lines up with the
     * documents. In a multi-document run the stream only carries mappings:
     * one for each mapping document and one for each mapping inside a list
     * document, while `None`, lists and scalars of a `manifests.yaml_stream`
     * appear in `yaml_result` alone. So the values are paired with the
     * documents by position only when they line up (see [pairsByPosition]);
     * otherwise every document is decoded from its own YAML, as kcl-go does
     * for all documents.
     */
    internal fun execResultToKCLResult(resp: ExecProgramResult): KCLResultList {
        if (resp.errMessage.isNotEmpty()) {
            throw KclException(resp.errMessage)
        }
        val json = resp.jsonResult
        val yaml = resp.yamlResult
        if (json.isBlank()) {
            return KCLResultList(emptyList(), json, yaml, resp.sourcemap)
        }
        val documents = splitDocuments(yaml).filter { it.isNotBlank() }
        val values = parseJsonStream(json)
        val results = when {
            documents.isEmpty() -> values.map { KCLResult(it, null) }
            pairsByPosition(documents, values) ->
                documents.zip(values) { document, value -> KCLResult(value, document) }
            else -> documents.map { KCLResult(parseYamlDocument(it), it) }
        }
        return KCLResultList(results, json, yaml, resp.sourcemap)
    }

    /**
     * Whether the JSON stream values belong to the documents at the same
     * positions: their counts agree and no list document is paired with
     * anything but a list. The stream of a `manifests.yaml_stream` holds the
     * mappings found inside a list document, but never the list itself, so
     * with a list of mappings in the stream the counts can agree while a
     * document is paired with another one's value.
     */
    private fun pairsByPosition(documents: List<String>, values: List<Any?>): Boolean =
        documents.size == values.size &&
            documents.indices.none { isListDocument(documents[it]) && values[it] !is List<*> }

    /**
     * Whether a YAML document emitted by the runtime is a list: its first
     * line opens a block or flow sequence.
     */
    private fun isListDocument(document: String): Boolean {
        val line = document.lines().firstOrNull { it.isNotBlank() } ?: return false
        return line == "-" || line.startsWith("- ") || line.startsWith("[")
    }

    /**
     * Split a YAML stream into its documents. A separator is any line
     * starting with `---`; only whitespace or comments may follow on the
     * same line. Mirrors kcl-go's `SplitDocuments`.
     */
    internal fun splitDocuments(yaml: String?): List<String> {
        val docs = mutableListOf<String>()
        if (yaml.isNullOrEmpty()) {
            return docs
        }
        val lines = yaml.lines()
        var current = mutableListOf<String>()
        var valid = true
        for (rawLine in lines) {
            val line = rawLine.removeSuffix("\r")
            if (line.startsWith("---")) {
                val rest = line.substring(3).trim()
                if (rest.isNotEmpty() && !rest.startsWith("#")) {
                    valid = false
                    break
                }
                docs.add(current.joinToString("\n"))
                current = mutableListOf()
            } else {
                current.add(rawLine)
            }
        }
        if (!valid) {
            return mutableListOf()
        }
        docs.add(current.joinToString("\n"))
        return docs
    }

    private fun parseJsonStream(json: String): List<Any?> = try {
        val iterator: MappingIterator<Any> =
            KclMappers.json.readerFor(Any::class.java).readValues(json)
        iterator.readAll()
    } catch (e: IOException) {
        throw KclException("failed to parse KCL JSON result: ${e.message}", e)
    }

    private fun parseYamlDocument(document: String?): Any? {
        if (document.isNullOrBlank()) {
            return null
        }
        return try {
            KclSettingsFile.yaml().load<Any>(document)
        } catch (e: RuntimeException) {
            throw KclException("failed to parse KCL YAML document: ${e.message}", e)
        }
    }
}
