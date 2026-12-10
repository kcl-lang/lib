#include "kcl_facade.hpp"
#include <iostream>

// High-level facade example (kcl-go style): run(code), run_files with
// overrides, dotted-path get(), the `_type` rewriting hook, validate and
// error handling, the logger, source maps, fast_eval, ValidateOptions and
// validate_file. Non-zero exit code fails the CI example run.

static int check(bool cond, const char* msg)
{
    if (!cond) {
        std::cerr << "FAIL: " << msg << "\n";
        return 1;
    }
    return 0;
}

// True when `validate` returns true. A KclError counts as false, so a check
// that fails reports its message instead of ending the example.
template <typename F>
static bool accepts(F&& validate)
{
    try {
        return validate();
    } catch (const kcl_lib::KclError&) {
        return false;
    }
}

// True when `validate` returns false or throws KclError, the two ways the
// facade reports data that does not validate.
template <typename F>
static bool rejects(F&& validate)
{
    try {
        return !validate();
    } catch (const kcl_lib::KclError&) {
        return true;
    }
}

// The message of the KclError `fn` throws, or "" when it throws none.
template <typename F>
static std::string error_of(F&& fn)
{
    try {
        fn();
    } catch (const kcl_lib::KclError& err) {
        return err.what();
    }
    return "";
}

int main()
{
    int rc = 0;

    // 1. run(code) + dotted-path get().
    {
        auto result = kcl_lib::Kcl::run(
            "name = \"kcl\"\n"
            "server = {host = \"localhost\", port = 8080}\n");
        rc |= check(result.getInt("server.port") == 8080,
            "run(code): get(\"server.port\") == 8080");
        std::cout << "run(code) name=" << result.getString("name")
                  << " server.port=" << result.getInt("server.port") << "\n";
        std::cout << "yaml_result:\n"
                  << result.yaml_result() << "\n";
    }

    // 2. run_files(paths, opts) + overrides (-O).
    {
        auto result = kcl_lib::Kcl::run_files({ "../test_data/schema.k" },
            kcl_lib::Options {
                .overrides = { "app.replicas=5" },
            });
        rc |= check(result.getInt("app.replicas") == 5,
            "run_files + overrides: app.replicas == 5");
        std::cout << "overridden app.replicas=" << result.getInt("app.replicas") << "\n";
    }

    // 2b. The portable typed accessors. They behave identically whichever
    //     JSON backend is compiled in, so this block also runs unchanged from
    //     the `facade_bundled_json` target.
    {
        auto result = kcl_lib::Kcl::run(
            "enabled = True\n"
            "ratio = 1.5\n"
            "items = [{name = \"web\"}, {name = \"api\"}]\n"
            "labels = {env = \"prod\", tier = \"gold\"}\n");
        rc |= check(result.getBool("enabled"), "getBool(\"enabled\")");
        rc |= check(result.getFloat("ratio") == 1.5, "getFloat(\"ratio\") == 1.5");

        const auto items = result.getArray("items");
        rc |= check(items.size() == 2, "getArray(\"items\").size() == 2");
        rc |= check(items[1].dump() == "{\"name\":\"api\"}", "getArray element is readable");

        const auto labels = result.getObject("labels");
        rc |= check(labels.size() == 2, "getObject(\"labels\").size() == 2");
        rc |= check(labels[0].first == "env" && labels[1].first == "tier",
            "getObject preserves the runtime's key order");

        // Integer segments index into lists, like kcl-go's Get("items.0.name").
        rc |= check(result.getString("items.0.name") == "web",
            "get(\"items.0.name\") indexes into lists");

        // A missing path or a type mismatch is an error, not a default.
        bool threw = false;
        try {
            result.getInt("enabled");
        } catch (const kcl_lib::KclError&) {
            threw = true;
        }
        rc |= check(threw, "getInt on a bool raises KclError");
        threw = false;
        try {
            result.getInt("no_such_path");
        } catch (const kcl_lib::KclError&) {
            threw = true;
        }
        rc |= check(threw, "getInt on a missing path raises KclError");
    }

    // 3. include_schema_type_path: `_type` is rewritten to the short schema
    //    name by default (kcl-go's typeAttributeHook). aaa/main.k imports
    //    schema B from the external "bbb" package, so the full path is
    //    "bbb.B" (external packages resolve through Options::external_pkgs).
    {
        auto result = kcl_lib::Kcl::run_files({ "../test_data/get_schema_ty/aaa/main.k" },
            kcl_lib::Options {
                .external_pkgs = { { "bbb", "../test_data/get_schema_ty/bbb" },
                    { "ccc", "../test_data/get_schema_ty/ccc" } },
                .include_schema_type_path = true,
            });
        std::cout << "short _type=" << result.getString("a._type") << "\n";
        rc |= check(result.getString("a._type") == "B",
            "include_schema_type_path: _type rewritten to B");
        // The hook rewrites yaml_result as well, not just json_result.
        rc |= check(result.yaml_result().find("_type: B") != std::string::npos,
            "include_schema_type_path: yaml_result carries the short _type");
        std::cout << "short yaml_result:\n"
                  << result.yaml_result() << "\n";
    }

    // 4. ...unless full_type_path is set, which keeps the full pkg path.
    {
        auto result = kcl_lib::Kcl::run_files({ "../test_data/get_schema_ty/aaa/main.k" },
            kcl_lib::Options {
                .external_pkgs = { { "bbb", "../test_data/get_schema_ty/bbb" },
                    { "ccc", "../test_data/get_schema_ty/ccc" } },
                .full_type_path = true,
            });
        std::cout << "full _type=" << result.getString("a._type") << "\n";
        rc |= check(result.getString("a._type") == "bbb.B",
            "full_type_path: _type keeps the full path");
    }

    // 5. validate(code, data, format).
    {
        const std::string schema = "schema Person:\n"
                                   "    name: str\n"
                                   "    age: int\n"
                                   "    check:\n"
                                   "        0 < age < 120\n";
        bool good_ok = kcl_lib::Kcl::validate(schema, "{\"name\": \"Alice\", \"age\": 10}", "json");
        rc |= check(good_ok, "validate: valid data passes");
        bool bad_ok = true;
        try {
            bad_ok = kcl_lib::Kcl::validate(schema, "{\"name\": \"Alice\", \"age\": 1110}", "json");
        } catch (const kcl_lib::KclError&) {
            bad_ok = false;
        }
        rc |= check(!bad_ok, "validate: invalid data rejected");
        std::cout << "validate good_ok=" << good_ok << " bad_ok=" << bad_ok << "\n";
    }

    // 6. Compile errors surface as KclError (bridge errors are wrapped).
    {
        bool threw = false;
        try {
            kcl_lib::Kcl::run("a = = 1");
        } catch (const kcl_lib::KclError& err) {
            threw = true;
            std::cout << "caught KclError: " << err.what() << "\n";
        }
        rc |= check(threw, "compile error raises KclError");
    }

    // 7. logger receives the output of print() calls (kcl-go WithLogger),
    //    also from a failed run, before KclError is thrown.
    {
        std::string logged;
        int calls = 0;
        auto logger = [&](const std::string& text) {
            logged += text;
            ++calls;
        };
        auto result = kcl_lib::Kcl::run("print(\"hello\")\na = 1\n",
            kcl_lib::Options {
                .logger = logger,
            });
        rc |= check(logged == "hello\n" && calls == 1, "logger: receives the print() output once");
        rc |= check(result.log_message() == "hello\n", "logger: log_message() still holds the log");

        logged.clear();
        const std::string error = error_of([&] {
            kcl_lib::Kcl::run("print(\"before\")\nassert False, \"boom\"\n",
                kcl_lib::Options {
                    .logger = logger,
                });
        });
        rc |= check(error.find("boom") != std::string::npos, "logger: a failed assert still raises KclError");
        rc |= check(logged == "before\n", "logger: receives the log of a failed run");

        calls = 0;
        kcl_lib::Kcl::run("a = 1\n",
            kcl_lib::Options {
                .logger = logger,
            });
        rc |= check(calls == 0, "logger: not called without log output");
        std::cout << "log of the failed run: " << logged;
    }

    // 8. sourcemap_output requests a Source Map v3 document, read through
    //    sourcemap() (kcl-go WithSourcemapOutput / GetSourcemap).
    {
        auto plain = kcl_lib::Kcl::run_files({ "../test_data/schema.k" });
        rc |= check(plain.sourcemap().empty(), "sourcemap: empty without sourcemap_output");

        auto mapped = kcl_lib::Kcl::run_files({ "../test_data/schema.k" },
            kcl_lib::Options {
                .sourcemap_output = "schema.k.map",
            });
        const std::string& map = mapped.sourcemap();
        rc |= check(map.find("\"version\":3") != std::string::npos, "sourcemap: a Source Map v3 document");
        rc |= check(map.find("\"file\":\"schema.k.map\"") != std::string::npos,
            "sourcemap: its file is the sourcemap_output path");
        rc |= check(map.find("schema.k\"]") != std::string::npos, "sourcemap: its sources name schema.k");
        rc |= check(map.find("\"mappings\":[{") != std::string::npos, "sourcemap: it has mappings");
        std::cout << "sourcemap=" << map << "\n";

        auto json_only = kcl_lib::Kcl::run_files({ "../test_data/schema.k" },
            kcl_lib::Options {
                .format = "json",
                .sourcemap_output = "schema.k.map",
            });
        rc |= check(json_only.sourcemap().empty(), "sourcemap: none for format = \"json\"");
    }

    // 9. fast_eval (-K) runs the program with the runtime's fast evaluator.
    {
        auto result = kcl_lib::Kcl::run_files({ "../test_data/schema.k" },
            kcl_lib::Options {
                .overrides = { "app.replicas=3" },
                .fast_eval = true,
            });
        rc |= check(result.getInt("app.replicas") == 3, "fast_eval: app.replicas == 3");
    }

    // 10. validate(code, data, ValidateOptions): kcl-go's ValidateOptions.
    {
        const std::string code = "schema Person:\n"
                                 "    name: str\n"
                                 "\n"
                                 "schema Pet:\n"
                                 "    kind: str\n";
        const std::string pet = "{\"kind\": \"cat\"}";

        // schema: the first schema in the code by default, else by name.
        const auto defaults = kcl_lib::ValidateOptions();
        const kcl_lib::ValidateOptions pet_schema { .schema = "Pet" };
        const kcl_lib::ValidateOptions missing_schema { .schema = "Missing" };
        rc |= check(rejects([&] { return kcl_lib::Kcl::validate(code, pet, defaults); }),
            "ValidateOptions: Pet data fails the first schema, Person");
        rc |= check(accepts([&] { return kcl_lib::Kcl::validate(code, pet, pet_schema); }),
            "ValidateOptions: schema = \"Pet\" passes");
        rc |= check(rejects([&] { return kcl_lib::Kcl::validate(code, pet, missing_schema); }),
            "ValidateOptions: an unknown schema fails");

        // attribute_name: the data is assigned to it in the generated
        // program, so a name the code already defines fails.
        const std::string with_value = "value = 1\n\n" + code;
        const kcl_lib::ValidateOptions taken_name { .schema = "Pet", .attribute_name = "value" };
        const kcl_lib::ValidateOptions free_name { .schema = "Pet", .attribute_name = "pet" };
        rc |= check(rejects([&] { return kcl_lib::Kcl::validate(with_value, pet, taken_name); }),
            "ValidateOptions: an attribute_name the code defines fails");
        rc |= check(accepts([&] { return kcl_lib::Kcl::validate(with_value, pet, free_name); }),
            "ValidateOptions: a free attribute_name passes");

        // format: empty reads YAML (and JSON), "json" rejects YAML data.
        const std::string yaml_pet = "kind: cat\n";
        const kcl_lib::ValidateOptions json_pet { .schema = "Pet", .format = "json" };
        rc |= check(accepts([&] { return kcl_lib::Kcl::validate(code, yaml_pet, pet_schema); }),
            "ValidateOptions: YAML data by default");
        rc |= check(rejects([&] { return kcl_lib::Kcl::validate(code, yaml_pet, json_pet); }),
            "ValidateOptions: format = \"json\" rejects YAML data");

        // external_pkgs: the packages the code imports.
        const std::string owner = "import bbb\n\nschema Owner:\n    pet: bbb.B\n";
        const std::string owner_data = "{\"pet\": {\"name\": \"rex\"}}";
        const kcl_lib::ValidateOptions with_bbb {
            .external_pkgs = { { "bbb", "../test_data/get_schema_ty/bbb" } },
        };
        rc |= check(rejects([&] { return kcl_lib::Kcl::validate(owner, owner_data, defaults); }),
            "ValidateOptions: import bbb fails without external_pkgs");
        rc |= check(accepts([&] { return kcl_lib::Kcl::validate(owner, owner_data, with_bbb); }),
            "ValidateOptions: external_pkgs resolves import bbb");
    }

    // 11. validate_file(data_file, schema_file, options) (kcl-go
    //     validate.Validate): the runtime compiles the schema file by its
    //     path, so service.k's `import .helper` resolves, and so do the
    //     declarations of the other files in pkg/app.k's kcl.mod package.
    {
        const std::string dir = "../test_data/validate/";
        const std::string schema_file = dir + "service.k";
        const kcl_lib::ValidateOptions json_data { .format = "json" };
        rc |= check(accepts([&] { return kcl_lib::Kcl::validate_file(dir + "service.yaml", schema_file); }),
            "validate_file: valid data passes");
        rc |= check(rejects([&] { return kcl_lib::Kcl::validate_file(dir + "bad_service.yaml", schema_file); }),
            "validate_file: invalid data fails");
        rc |= check(accepts([&] { return kcl_lib::Kcl::validate_file(dir + "service.json", schema_file, json_data); }),
            "validate_file: JSON data with format = \"json\"");

        const kcl_lib::ValidateOptions app_schema { .schema = "App" };
        rc |= check(accepts([&] { return kcl_lib::Kcl::validate_file(dir + "app.yaml", dir + "pkg/app.k", app_schema); }),
            "validate_file: a type from another file of the kcl.mod package");
        rc |= check(rejects([&] { return kcl_lib::Kcl::validate_file(dir + "bad_app.yaml", dir + "pkg/app.k", app_schema); }),
            "validate_file: invalid data for the kcl.mod package fails");

        const std::string missing_data = error_of([&] {
            kcl_lib::Kcl::validate_file(dir + "missing.yaml", schema_file);
        });
        rc |= check(missing_data.find("missing.yaml") != std::string::npos,
            "validate_file: a missing data file raises KclError");
        const std::string missing_schema = error_of([&] {
            kcl_lib::Kcl::validate_file(dir + "service.yaml", dir + "missing.k");
        });
        rc |= check(missing_schema.find("missing.k") != std::string::npos,
            "validate_file: a missing schema file raises KclError");
        std::cout << "validate_file missing schema: " << missing_schema << "\n";
    }

    if (rc == 0) {
        std::cout << "OK: C++ facade example passed\n";
    }
    return rc;
}
