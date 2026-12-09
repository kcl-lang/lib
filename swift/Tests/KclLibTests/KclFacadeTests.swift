import Foundation
import XCTest

@testable import KclLib

/// Tests for the high-level `Kcl` facade (Kcl.swift), mirroring the coverage
/// of the Python/.NET facade suites: inline code, files, options, settings
/// merging, `_type` rewriting, validation and error propagation.
final class KclFacadeTests: XCTestCase {

    // MARK: - run (inline code)

    func testRunInlineCodeAndDottedGet() throws {
        let result = try Kcl.run("a = 1\nb = {c = 2}")
        XCTAssertEqual(1, result.count)
        XCTAssertEqual(1, result.get("a") as? Int)
        XCTAssertEqual(2, result.get("b.c") as? Int)
        XCTAssertNil(result.get("b.missing"))
        XCTAssertNil(result.get("missing.deep"))
        XCTAssertTrue(result.yamlResult.contains("a: 1"))
        XCTAssertEqual("", result.errMessage)
    }

    func testRunWithFormatJson() throws {
        var options = KclOptions()
        options.format = "json"
        let result = try Kcl.run("a = {x = 1}", options: options)
        XCTAssertFalse(result.jsonResult.isEmpty)
        XCTAssertTrue(result.yamlResult.isEmpty)
        XCTAssertEqual(1, result.get("a.x") as? Int)
        XCTAssertEqual("", result.first?.yamlString())
        XCTAssertTrue(result.first?.jsonString().contains("\"x\"") ?? false)
    }

    func testRunWithFormatYamlLeavesNoParsedValue() throws {
        var options = KclOptions()
        options.format = "yaml"
        let result = try Kcl.run("a = 1", options: options)
        XCTAssertFalse(result.yamlResult.isEmpty)
        XCTAssertTrue(result.jsonResult.isEmpty)
        XCTAssertTrue(result.first?.yamlString().contains("a: 1") ?? false)
        // Without a JSON result there is no tree to navigate.
        XCTAssertNil(result.first?.value)
        XCTAssertNil(result.get("a"))
        XCTAssertThrowsError(try result.toMap()) { error in
            guard case KclError.runtime(let message) = error else {
                return XCTFail("expected KclError.runtime, got \(error)")
            }
            XCTAssertTrue(message.contains("YAML only"), "unexpected message: \(message)")
        }
    }

    func testRunWithArgs() throws {
        var options = KclOptions()
        // Entries without an "=" separator are ignored (kcl-go WithOptions).
        options.args = ["who=swift", "mode=test", "noequals", "=emptykey"]
        let result = try Kcl.run(
            "result = option(\"who\") + \"-\" + option(\"mode\")", options: options)
        XCTAssertEqual("swift-test", result.get("result") as? String)
    }

    func testRunWithOverrides() throws {
        var options = KclOptions()
        options.overrides = ["x=\"opt\""]
        let result = try Kcl.run("x = \"default\"", options: options)
        XCTAssertEqual("opt", result.get("x") as? String)
    }

    func testRunWithSelectors() throws {
        var options = KclOptions()
        options.selectors = ["a"]
        let result = try Kcl.run("a = {x = 1}\nb = 2", options: options)
        XCTAssertEqual(1, result.count)
        // A selector lifts the selected value to the document root.
        XCTAssertEqual(1, result.get("x") as? Int)
        XCTAssertNil(result.get("b"))
        XCTAssertNil(result.get("a.x"))
    }

    func testRunWithSortKeys() throws {
        var options = KclOptions()
        options.sortKeys = true
        let result = try Kcl.run("z = 1\na = 2\nm = 3", options: options)
        let yaml = result.yamlResult
        guard let aPos = yaml.range(of: "a: 2")?.lowerBound,
            let mPos = yaml.range(of: "m: 3")?.lowerBound,
            let zPos = yaml.range(of: "z: 1")?.lowerBound
        else {
            return XCTFail("sorted keys missing from yaml: \(yaml)")
        }
        XCTAssertTrue(aPos < mPos && mPos < zPos, "expected sorted key order, got \(yaml)")
    }

    func testRunWithDisableNone() throws {
        var options = KclOptions()
        options.disableNone = true
        let result = try Kcl.run("a = None\nb = 1", options: options)
        XCTAssertNil(result.get("a"))
        XCTAssertEqual(1, result.get("b") as? Int)
        XCTAssertEqual("b: 1", result.yamlResult)
    }

    func testLoggerReceivesLogMessage() throws {
        var options = KclOptions()
        var logged = ""
        options.logger = { logged += $0 }
        let result = try Kcl.run("print(\"hello-log\")", options: options)
        _ = result
        XCTAssertTrue(logged.contains("hello-log"), "expected print output in log, got: \(logged)")
    }

    // kcl-go's ExecResultToKCLResult writes the log before it raises
    // `err_message`, so a failed run keeps its `print()` output.
    func testLoggerReceivesLogMessageOfAFailedRun() throws {
        var options = KclOptions()
        var logged = ""
        options.logger = { logged += $0 }
        XCTAssertThrowsError(
            try Kcl.run("print(\"before\")\nassert False, \"boom\"", options: options)
        ) { error in
            guard case KclError.runtime(let message) = error else {
                return XCTFail("expected KclError.runtime, got \(error)")
            }
            XCTAssertTrue(message.contains("boom"), "unexpected error message: \(message)")
        }
        XCTAssertEqual("before\n", logged)
    }

    // MARK: - runFiles

    func testRunFiles() throws {
        let result = try Kcl.runFiles(["test_data/schema.k"])
        XCTAssertEqual(2, result.get("app.replicas") as? Int)
        XCTAssertEqual("app:\n  replicas: 2", result.yamlResult)
    }

    func testRunFilesThrowsForMissingFile() throws {
        XCTAssertThrowsError(try Kcl.runFiles(["file_not_found"])) { error in
            guard case KclError.runtime(let message) = error else {
                return XCTFail("expected KclError.runtime, got \(error)")
            }
            XCTAssertTrue(
                message.contains("Cannot find the kcl file"),
                "unexpected error message: \(message)")
        }
    }

    func testRunFilesThrowsWithoutInput() throws {
        XCTAssertThrowsError(try Kcl.runFiles([])) { error in
            guard case KclError.runtime(let message) = error else {
                return XCTFail("expected KclError.runtime, got \(error)")
            }
            XCTAssertTrue(message.contains("no kcl file or code"), "got: \(message)")
        }
    }

    // MARK: - Source map

    func testSourcemapIsEmptyWithoutTheOption() throws {
        XCTAssertEqual("", try Kcl.run("a = 1").sourcemap)
    }

    // kcl-go's WithSourcemapOutput: the runtime returns the map and records
    // the requested path as its `file` entry, but writes nothing to it.
    func testSourcemapOutputReturnsTheMap() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = "\(dir)/schema.k.map"
        var options = KclOptions()
        options.sourcemapOutput = path
        let result = try Kcl.runFiles(["test_data/schema.k"], options: options)
        XCTAssertEqual(2, result.get("app.replicas") as? Int)
        let map = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(result.sourcemap.utf8)) as? [String: Any])
        XCTAssertEqual(3, map["version"] as? Int)
        XCTAssertEqual(path, map["file"] as? String)
        let sources = try XCTUnwrap(map["sources"] as? [String])
        XCTAssertEqual(1, sources.count)
        XCTAssertTrue(sources[0].hasSuffix("schema.k"), "unexpected sources: \(sources)")
        XCTAssertNotNil(map["mappings"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    // The map covers the YAML output, so a JSON-only run returns none.
    func testSourcemapIsEmptyForJsonFormat() throws {
        var options = KclOptions()
        options.sourcemapOutput = "main.k.map"
        options.format = "json"
        let result = try Kcl.run("a = 1", options: options)
        XCTAssertEqual(1, result.get("a") as? Int)
        XCTAssertEqual("", result.sourcemap)
    }

    // MARK: - Errors

    // A failing schema check is reported through `err_message` (not a
    // transport error), which the facade must raise as KclError.
    func testRunThrowsForFailedSchemaCheck() throws {
        let code = """
            schema P:
                age: int

                check:
                    age > 0

            p = P {age = -1}
            """
        XCTAssertThrowsError(try Kcl.run(code)) { error in
            guard case KclError.runtime(let message) = error else {
                return XCTFail("expected KclError.runtime, got \(error)")
            }
            XCTAssertTrue(
                message.lowercased().contains("check failed"),
                "unexpected error message: \(message)")
        }
    }

    // Syntax errors fail the native call itself (the "ERROR:" prefix path).
    func testRunThrowsForCompileError() throws {
        XCTAssertThrowsError(try Kcl.run("a = ")) { error in
            guard case KclError.runtime(let message) = error else {
                return XCTFail("expected KclError.runtime, got \(error)")
            }
            XCTAssertTrue(message.contains("E1001"), "unexpected error message: \(message)")
        }
    }

    // MARK: - validate

    func testValidateCode() throws {
        let schema = """
            schema Person:
                name: str
                age: int

                check:
                    0 < age < 120

            """
        XCTAssertTrue(
            try Kcl.validate(
                code: schema, data: #"{"name": "Alice", "age": 10}"#, format: "json"))
        XCTAssertFalse(
            try Kcl.validate(
                code: schema, data: #"{"name": "Alice", "age": 200}"#, format: "json"))
    }

    private static let personAndPet = """
        schema Person:
            name: str

        schema Pet:
            kind: str

        """

    // Without `schema` the data is checked against the first schema.
    func testValidateSchemaOptionSelectsTheSchema() throws {
        let pet = #"{"kind": "cat"}"#
        XCTAssertFalse(try Kcl.validate(code: Self.personAndPet, data: pet))
        XCTAssertTrue(
            try Kcl.validate(
                code: Self.personAndPet, data: pet, options: ValidateOptions(schema: "Pet")))
        XCTAssertFalse(
            try Kcl.validate(
                code: Self.personAndPet, data: pet, options: ValidateOptions(schema: "Person")))
        XCTAssertFalse(
            try Kcl.validate(
                code: Self.personAndPet, data: pet, options: ValidateOptions(schema: "Missing")))
    }

    // The data is assigned to `attributeName` in the generated program, so a
    // name the code already defines is rejected.
    func testValidateAttributeNameOption() throws {
        let code = "value = 1\n\nschema Pet:\n    kind: str\n"
        let pet = #"{"kind": "cat"}"#
        XCTAssertFalse(
            try Kcl.validate(
                code: code, data: pet,
                options: ValidateOptions(schema: "Pet", attributeName: "value")))
        XCTAssertTrue(
            try Kcl.validate(
                code: code, data: pet,
                options: ValidateOptions(schema: "Pet", attributeName: "pet")))
    }

    // `options.format` picks the data format; the `format` argument wins.
    func testValidateFormatOption() throws {
        let yamlPet = "kind: cat\n"
        let asJson = ValidateOptions(schema: "Pet", format: "json")
        XCTAssertTrue(
            try Kcl.validate(
                code: Self.personAndPet, data: yamlPet, options: ValidateOptions(schema: "Pet")))
        XCTAssertFalse(try Kcl.validate(code: Self.personAndPet, data: yamlPet, options: asJson))
        XCTAssertTrue(
            try Kcl.validate(
                code: Self.personAndPet, data: yamlPet, format: "yaml", options: asJson))
    }

    // `externalPkgs` resolves the packages the schema code imports.
    func testValidateExternalPkgsOption() throws {
        let bbb = swiftPackageRoot().appendingPathComponent(
            "test_data/get_schema_ty_under_path/bbb")
        let code = "import bbb\n\nschema Owner:\n    pet: bbb.B\n"
        let data = #"{"pet": {"n": "x", "name": "rex"}}"#
        XCTAssertFalse(
            try Kcl.validate(code: code, data: data, options: ValidateOptions(schema: "Owner")))
        XCTAssertTrue(
            try Kcl.validate(
                code: code, data: data,
                options: ValidateOptions(schema: "Owner", externalPkgs: ["bbb=\(bbb.path)"])))
    }

    // The schema file is passed by path, so its relative imports resolve.
    func testValidateFileResolvesImportsRelativeToTheSchemaFile() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try "type Port = int\n".write(
            toFile: "\(dir)/helper.k", atomically: true, encoding: .utf8)
        try "import .helper\n\nschema Service:\n    port: helper.Port\n".write(
            toFile: "\(dir)/service.k", atomically: true, encoding: .utf8)
        try "port: 80\n".write(toFile: "\(dir)/service.yaml", atomically: true, encoding: .utf8)
        XCTAssertTrue(
            try Kcl.validate(dataFile: "\(dir)/service.yaml", schemaFile: "\(dir)/service.k"))
        try "port: \"80\"\n".write(
            toFile: "\(dir)/service.yaml", atomically: true, encoding: .utf8)
        XCTAssertFalse(
            try Kcl.validate(dataFile: "\(dir)/service.yaml", schemaFile: "\(dir)/service.k"))
    }

    // Inside a `kcl.mod` package, the declarations of the schema file's
    // sibling files are visible.
    func testValidateFileSeesTheKclModPackageOfTheSchemaFile() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let pkg = "\(dir)/pkg"
        try FileManager.default.createDirectory(atPath: pkg, withIntermediateDirectories: true)
        try "[package]\nname = \"pkg\"\nversion = \"0.0.1\"\n".write(
            toFile: "\(pkg)/kcl.mod", atomically: true, encoding: .utf8)
        try "schema App:\n    name: str\n    replicas: Replicas\n".write(
            toFile: "\(pkg)/app.k", atomically: true, encoding: .utf8)
        try "type Replicas = int\n".write(
            toFile: "\(pkg)/types.k", atomically: true, encoding: .utf8)
        let options = ValidateOptions(schema: "App", format: "json")
        try #"{"name": "web", "replicas": 2}"#.write(
            toFile: "\(dir)/app.json", atomically: true, encoding: .utf8)
        XCTAssertTrue(
            try Kcl.validate(
                dataFile: "\(dir)/app.json", schemaFile: "\(pkg)/app.k", options: options))
        try #"{"name": "web", "replicas": "two"}"#.write(
            toFile: "\(dir)/app.json", atomically: true, encoding: .utf8)
        XCTAssertFalse(
            try Kcl.validate(
                dataFile: "\(dir)/app.json", schemaFile: "\(pkg)/app.k", options: options))
    }

    // The runtime reports a missing schema file as a failed validation,
    // which `false` cannot tell apart from invalid data, so a missing schema
    // file throws, and so does a missing data file.
    func testValidateFileThrowsForMissingFiles() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try "name: a\n".write(toFile: "\(dir)/data.yaml", atomically: true, encoding: .utf8)
        XCTAssertThrowsError(
            try Kcl.validate(dataFile: "\(dir)/data.yaml", schemaFile: "\(dir)/missing.k")
        ) { error in
            guard case KclError.runtime(let message) = error else {
                return XCTFail("expected KclError.runtime, got \(error)")
            }
            XCTAssertTrue(message.contains("missing.k"), "unexpected message: \(message)")
        }
        XCTAssertThrowsError(
            try Kcl.validate(dataFile: "\(dir)/missing.yaml", schemaFile: "test_data/schema.k")
        ) { error in
            guard case KclError.runtime(let message) = error else {
                return XCTFail("expected KclError.runtime, got \(error)")
            }
            XCTAssertTrue(message.contains("missing.yaml"), "unexpected message: \(message)")
        }
    }

    // MARK: - Settings files

    func testSettingsProvideBaseOptions() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try "result = option(\"who\")\nz = 1\na = 2".write(
            toFile: "\(dir)/main.k", atomically: true, encoding: .utf8)
        try """
            kcl_cli_configs:
              files:
                - main.k
              sort_keys: true
            kcl_options:
              - key: who
                value: settings
            """.write(toFile: "\(dir)/kcl.yaml", atomically: true, encoding: .utf8)

        var options = KclOptions()
        options.workDir = dir
        options.settings = ["\(dir)/kcl.yaml"]
        // Input files come from the settings file, so no positional paths.
        let result = try Kcl.runFiles([], options: options)
        XCTAssertEqual("settings", result.get("result") as? String)
        // sort_keys from the settings file took effect.
        let yaml = result.yamlResult
        guard let aPos = yaml.range(of: "a: 2")?.lowerBound,
            let resultPos = yaml.range(of: "result: settings")?.lowerBound,
            let zPos = yaml.range(of: "z: 1")?.lowerBound
        else {
            return XCTFail("sorted keys missing from yaml: \(yaml)")
        }
        XCTAssertTrue(aPos < resultPos && resultPos < zPos, "expected sorted order, got \(yaml)")
    }

    func testSettingsExplicitOptionsWin() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try "x = \"default\"".write(
            toFile: "\(dir)/main.k", atomically: true, encoding: .utf8)
        try """
            kcl_cli_configs:
              files:
                - main.k
              overrides:
                - 'x="settings"'
            """.write(toFile: "\(dir)/kcl.yaml", atomically: true, encoding: .utf8)

        var base = KclOptions()
        base.workDir = dir
        base.settings = ["\(dir)/kcl.yaml"]
        // Settings overrides apply on their own...
        let fromSettings = try Kcl.runFiles([], options: base)
        XCTAssertEqual("settings", fromSettings.get("x") as? String)

        // ...and explicit options applied after the file win (kcl-go
        // Option.Merge order semantics).
        var overlay = base
        overlay.overrides = ["x=\"option\""]
        let fromOption = try Kcl.runFiles([], options: overlay)
        XCTAssertEqual("option", fromOption.get("x") as? String)
    }

    // MARK: - `_type` rewriting (kcl-go DefaultHooks)

    // Schema instances from external packages carry a qualified `_type`
    // (e.g. "bbb.B"); with includeSchemaTypePath on, the facade shortens it
    // to the last segment — like kcl-go's typeAttributeHook.
    func testTypeAttributeRewrittenToShortName() throws {
        let root = swiftPackageRoot().appendingPathComponent(
            "test_data/get_schema_ty_under_path")
        var options = KclOptions()
        options.externalPkgs = ["bbb=\(root.path)/bbb"]
        options.includeSchemaTypePath = true
        let code = "import bbb\nb = bbb.B {n = \"x\", name = \"y\"}"
        let result = try Kcl.run(code, options: options)
        XCTAssertEqual("B", result.get("b._type") as? String)
        // The raw runtime payload stays unmodified ("原样" access)...
        XCTAssertTrue(result.jsonResult.contains("bbb.B"))
        // ...while the rewritten document is re-rendered with the short name.
        XCTAssertTrue(result.first?.yamlString().contains("_type: B") ?? false)
        XCTAssertFalse(result.first?.jsonString().contains("bbb.B") ?? true)
    }

    // kcl-go's WithFullTypePath keeps the qualified path (and implies
    // include_schema_type_path).
    func testFullTypePathKeepsQualifiedName() throws {
        let root = swiftPackageRoot().appendingPathComponent(
            "test_data/get_schema_ty_under_path")
        var options = KclOptions()
        options.externalPkgs = ["bbb=\(root.path)/bbb"]
        options.fullTypePath = true
        let code = "import bbb\nb = bbb.B {n = \"x\", name = \"y\"}"
        let result = try Kcl.run(code, options: options)
        XCTAssertEqual("bbb.B", result.get("b._type") as? String)
        XCTAssertTrue(result.jsonResult.contains("bbb.B"))
    }

    // MARK: - splitDocuments

    func testSplitDocuments() throws {
        let docs = try Kcl.splitDocuments("a: 1\n---\nb: 2\n")
        XCTAssertEqual(2, docs.count)
        XCTAssertTrue(docs[0].contains("a: 1"))
        XCTAssertTrue(docs[1].contains("b: 2"))

        // Separators may carry trailing comments or whitespace.
        XCTAssertEqual(2, try Kcl.splitDocuments("a: 1\n--- # comment\nb: 2").count)
        XCTAssertEqual(2, try Kcl.splitDocuments("a: 1\n--- \nb: 2").count)

        // No separator: single document; empty input: none.
        XCTAssertEqual(1, try Kcl.splitDocuments("a: 1").count)
        XCTAssertEqual(0, try Kcl.splitDocuments("").count)

        // Anything but a comment after the separator is an error (kcl-go
        // semantics).
        XCTAssertThrowsError(try Kcl.splitDocuments("a: 1\n--- oops\nb: 2"))
    }

    // MARK: - Multi-document streams

    // The JSON stream of a `manifests.yaml_stream` only carries mappings, so a
    // `None` document has no value of its own and must not take the next
    // document's.
    func testStreamDocumentsAfterNoneKeepTheirOwnValues() throws {
        let code = """
            import manifests

            deployment = {kind = "Deployment", replicas = 2}
            enableService = False
            service = {kind = "Service", port = 80}
            configMap = {kind = "ConfigMap", data = {a = "b"}}

            manifests.yaml_stream([deployment, service if enableService else None, configMap, [1, 2]])
            """
        let result = try Kcl.run(code)
        XCTAssertEqual(4, result.count)
        XCTAssertEqual("Deployment", result[0].get("kind") as? String)
        XCTAssertEqual(2, result[0].get("replicas") as? Int)
        XCTAssertEqual("null", result[1].yamlString())
        XCTAssertNil(result[1].value)
        XCTAssertEqual("", result[1].jsonString())
        XCTAssertEqual("ConfigMap", result[2].get("kind") as? String)
        XCTAssertEqual("b", result[2].get("data.a") as? String)
        XCTAssertTrue(result[2].jsonString().contains("ConfigMap"))
        XCTAssertEqual("- 1\n- 2", result[3].yamlString())
        XCTAssertNil(result[3].value)
        XCTAssertThrowsError(try result[3].toList()) { error in
            guard case KclError.runtime(let message) = error else {
                return XCTFail("expected KclError.runtime, got \(error)")
            }
            XCTAssertTrue(message.contains("no JSON"), "unexpected message: \(message)")
        }
    }

    // The runtime emits one JSON value for every mapping inside a list
    // document, nested lists included. A list document takes none of them,
    // even when the counts happen to agree, and they create no extra results.
    func testStreamListDocumentsDoNotTakeTheMappingsInsideThem() throws {
        let agree = try Kcl.run("import manifests\nmanifests.yaml_stream([[{a = 1}], {b = 2}])")
        XCTAssertEqual(2, agree.count)
        XCTAssertEqual("- a: 1", agree[0].yamlString())
        XCTAssertNil(agree[0].value)
        XCTAssertEqual(2, agree[1].get("b") as? Int)
        XCTAssertNil(agree[1].get("a"))

        let nested = try Kcl.run(
            "import manifests\nmanifests.yaml_stream([[[{a = 1}, 2], {b = 2}], {c = 3}])")
        XCTAssertEqual(2, nested.count)
        XCTAssertNil(nested[0].value)
        XCTAssertEqual(3, nested[1].get("c") as? Int)
        XCTAssertEqual(["c"], (nested[1].value as? [String: Any])?.keys.sorted())
    }

    func testStreamMixingMappingsListsScalarsAndNone() throws {
        let result = try Kcl.run(
            """
            import manifests
            manifests.yaml_stream([{a = 1}, None, {b = 2}, [{c = 3}], "s", "x: y", {d = 4}])
            """)
        XCTAssertEqual(
            ["a: 1", "null", "b: 2", "- c: 3", "s", "'x: y'", "d: 4"],
            result.map { $0.yamlString() })
        XCTAssertEqual(1, result[0].get("a") as? Int)
        XCTAssertNil(result[1].value)
        XCTAssertEqual(2, result[2].get("b") as? Int)
        XCTAssertNil(result[3].value)
        XCTAssertNil(result[4].value)
        // A quoted scalar that looks like a mapping is still a scalar.
        XCTAssertNil(result[5].value)
        XCTAssertEqual(4, result[6].get("d") as? Int)
    }

    // The runtime writes a key that holds a line break as a `? ` complex key,
    // so such a mapping must still be read as a mapping.
    func testComplexKeyMappingsKeepTheirValues() throws {
        let stream = try Kcl.run(
            "import manifests\nmanifests.yaml_stream([None, {\"a\\nb\" = 1}])")
        XCTAssertEqual(2, stream.count)
        XCTAssertNil(stream[0].value)
        XCTAssertTrue(stream[1].yamlString().hasPrefix("? "), stream[1].yamlString())
        XCTAssertEqual(1, (stream[1].value as? [String: Any])?["a\nb"] as? Int)

        var options = KclOptions()
        options.selectors = ["x"]
        let selected = try Kcl.run("x = {\"a\\nb\" = 1}", options: options)
        XCTAssertEqual(1, selected.count)
        XCTAssertEqual(1, (selected.first?.value as? [String: Any])?["a\nb"] as? Int)
    }

    // A JSON-only run has no YAML documents to pair: one result per JSON
    // value. A YAML-only run keeps every document, none with a value.
    func testStreamWithFormatJsonOrYaml() throws {
        let code = "import manifests\nmanifests.yaml_stream([{a = 1}, None, {b = 2}])"
        var json = KclOptions()
        json.format = "json"
        let fromJson = try Kcl.run(code, options: json)
        XCTAssertEqual(2, fromJson.count)
        XCTAssertEqual(1, fromJson[0].get("a") as? Int)
        XCTAssertEqual(2, fromJson[1].get("b") as? Int)
        XCTAssertEqual("", fromJson[1].yamlString())

        var yaml = KclOptions()
        yaml.format = "yaml"
        let fromYaml = try Kcl.run(code, options: yaml)
        XCTAssertEqual(["a: 1", "null", "b: 2"], fromYaml.map { $0.yamlString() })
        XCTAssertTrue(fromYaml.allSatisfy { $0.value == nil })
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> String {
        let dir = NSTemporaryDirectory() + "kcl-swift-facade-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func swiftPackageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // KclLibTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // swift package root
    }
}
