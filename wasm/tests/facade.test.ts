import { expect, test } from "@jest/globals";
import { init, MemFS } from "@wasmer/wasi";
import * as kcl from "../src";

// Note: a MemFS instance cannot be shared by two WASM instances
// (@wasmer/wasi rejects the second `load()` with "recursive use of an
// object detected"), so every test builds its own sandbox.

async function loadWithMemFS(
  files: Record<string, string> = {}
): Promise<WebAssembly.Instance> {
  await init();
  const fs = new MemFS();
  for (const [path, content] of Object.entries(files)) {
    const dir = path.slice(0, path.lastIndexOf("/"));
    if (dir && dir !== "/") {
      try {
        fs.createDir(dir);
      } catch {
        // directory already exists
      }
    }
    const f = fs.open(path, { read: true, write: true, create: true });
    f.writeString(content);
    f.free();
  }
  return kcl.load({ fs });
}

test("run evaluates inline code and exposes raw results", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(
    inst,
    'print("hello-log")\nperson = {name = "Alice", age = 18}'
  );
  expect(result.yamlResult).toBe("person:\n  name: Alice\n  age: 18");
  expect(JSON.parse(result.jsonResult)).toEqual({
    person: { name: "Alice", age: 18 },
  });
  expect(result.logMessage).toBe("hello-log\n");
  expect(result.errMessage).toBe("");
  expect(result.toObject()).toEqual({ person: { name: "Alice", age: 18 } });
});

test("get navigates dotted paths through maps and lists", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(inst, "a = {b = {c = 42}}\nlist = [{v = 1}, {v = 2}]");
  expect(result.get("a.b.c")).toBe(42);
  expect(result.get("list.1.v")).toBe(2);
  expect(result.get("list.5.v")).toBeUndefined();
  expect(result.get("a.missing.path")).toBeUndefined();
  expect(result.get()).toEqual({
    a: { b: { c: 42 } },
    list: [{ v: 1 }, { v: 2 }],
  });
});

test("runFiles evaluates files from the sandbox filesystem", async () => {
  const inst = await loadWithMemFS({
    "/work/main.k": 'name = "from-file"\nreplicas = 2\n',
  });
  const result = kcl.runFiles(inst, ["/work/main.k"]);
  expect(result.get("name")).toBe("from-file");
  expect(result.get("replicas")).toBe(2);
});

test("runFiles accepts a single path string", async () => {
  const inst = await loadWithMemFS({ "/main.k": "a = 1\n" });
  expect(kcl.runFiles(inst, "/main.k").get("a")).toBe(1);
});

test("overrides rewrite values (the -O flag)", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(inst, "a = 1", { overrides: ["a=99"] });
  expect(result.get("a")).toBe(99);
  expect(result.yamlResult).toBe("a: 99");
});

test("selectors filter the emitted result (the -S flag)", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(inst, "a = 1\nb = 2", { selectors: ["b"] });
  expect(result.yamlResult).toBe("2");
  expect(result.get()).toBe(2);
});

test("args feed option() values (the -D flag)", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(inst, 'who = option("who")', {
    args: ['who="kcl"'],
  });
  expect(result.get("who")).toBe("kcl");
});

test("format json emits JSON only", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(inst, "a = 1", { format: "json" });
  expect(result.yamlResult).toBe("");
  expect(result.jsonResult).toBe('{"a": 1}');
  expect(result.get("a")).toBe(1);
});

test("format yaml keeps value access unavailable with a clear error", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(inst, "a = 1", { format: "yaml" });
  expect(result.jsonResult).toBe("");
  expect(result.yamlResult).toBe("a: 1");
  expect(() => result.get("a")).toThrow(kcl.KclError);
  expect(() => result.get("a")).toThrow(/format "yaml"/);
});

test("compile errors raise KclError with the diagnostic code", async () => {
  const inst = await loadWithMemFS();
  let thrown: unknown;
  try {
    kcl.run(inst, "a = = 1");
  } catch (err) {
    thrown = err;
  }
  expect(thrown).toBeInstanceOf(kcl.KclError);
  expect((thrown as kcl.KclError).code).toBe("E1001");
  expect((thrown as Error).message).toContain("InvalidSyntax");
});

test("runtime errors raise KclError from err_message", async () => {
  const inst = await loadWithMemFS();
  let thrown: unknown;
  try {
    kcl.run(
      inst,
      "schema P:\n  age: int\n  check:\n    age > 0\n\np = P {age = -1}"
    );
  } catch (err) {
    thrown = err;
  }
  expect(thrown).toBeInstanceOf(kcl.KclError);
  expect((thrown as Error).message).toContain("Instance check failed");
});

test("settings files merge through LoadSettingsFiles", async () => {
  const inst = await loadWithMemFS({
    "/work/kcl.yaml":
      "kcl_cli_configs:\n  sort_keys: true\nkcl_options:\n  - key: who\n    value: from-settings\n",
  });
  // kcl_options from the settings file feed option(); sort_keys from the
  // settings file is applied to the emitted YAML.
  const result = kcl.run(inst, 'who = option("who")\nb = {z = 1, a = 2}', {
    settings: "/work/kcl.yaml",
    workDir: "/work",
  });
  expect(result.get("who")).toBe("from-settings");
  expect(result.yamlResult).toBe("b:\n  a: 2\n  z: 1\nwho: from-settings");
});

test("explicit options win over settings values", async () => {
  const inst = await loadWithMemFS({
    "/work/kcl.yaml": "kcl_options:\n  - key: who\n    value: from-settings\n",
  });
  const result = kcl.run(inst, 'who = option("who")', {
    settings: "/work/kcl.yaml",
    workDir: "/work",
    args: ['who="explicit"'],
  });
  expect(result.get("who")).toBe("explicit");
});

test("runFiles picks up files from settings", async () => {
  const inst = await loadWithMemFS({
    "/work/main.k": 'name = "settings-file"\n',
    "/work/kcl.yaml": "kcl_cli_configs:\n  files:\n    - /work/main.k\n",
  });
  const result = kcl.runFiles(inst, [], {
    settings: "/work/kcl.yaml",
    workDir: "/work",
  });
  expect(result.get("name")).toBe("settings-file");
});

test("run with code supersedes settings-provided files", async () => {
  const inst = await loadWithMemFS({
    "/work/main.k": 'name = "settings-file"\n',
    "/work/kcl.yaml":
      "kcl_cli_configs:\n  files:\n    - /work/main.k\nkcl_options:\n  - key: who\n    value: kept\n",
  });
  // The settings file lists /work/main.k, but inline code wins for the
  // program contents while the settings kcl_options still apply.
  const result = kcl.run(inst, 'who = option("who")\nmarker = "inline"', {
    settings: "/work/kcl.yaml",
    workDir: "/work",
  });
  expect(result.get("marker")).toBe("inline");
  expect(result.get("who")).toBe("kept");
  expect(result.get("name")).toBeUndefined();
});

test("includeSchemaTypePath exposes _type on schema instances", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(
    inst,
    'schema Person:\n  name: str\n\nperson = Person {name = "Alice"}',
    { includeSchemaTypePath: true }
  );
  // The default (fullTypePath: false) rewrites _type to the bare schema
  // name, mirroring kcl-go's typeAttributeHook.
  expect(result.get("person._type")).toBe("Person");
  expect(result.get("person.name")).toBe("Alice");
});

test("validate checks data against a schema", async () => {
  const inst = await loadWithMemFS();
  const code =
    "schema Person:\n  name: str\n  age: int\n  check:\n    0 < age < 120";
  expect(kcl.validate(inst, code, '{"name": "Alice", "age": 10}', "json")).toBe(
    true
  );
  expect(
    kcl.validate(inst, code, '{"name": "Alice", "age": 200}', "json")
  ).toBe(false);
});

test("validate reports invalid KCL as a graceful false", async () => {
  const inst = await loadWithMemFS();
  expect(
    kcl.validate(inst, "schema Person:\n  name: str\n  check", '{"name": "x"}')
  ).toBe(false);
});

test("Kcl instance methods mirror the standalone functions", async () => {
  const inst = await loadWithMemFS({ "/main.k": "a = 7\n" });
  const facade = new kcl.Kcl(inst);
  expect(facade.run("a = 1").get("a")).toBe(1);
  expect(facade.runFiles(["/main.k"]).get("a")).toBe(7);
  expect(
    facade.validate("schema P:\n  name: str", '{"name": "x"}', "json")
  ).toBe(true);
});

test("documents holds the one document of a plain run", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(inst, "a = 1\nb = {c = 2}");
  expect(result.documents).toHaveLength(1);
  const [doc] = result.documents;
  expect(doc).toBeInstanceOf(kcl.KclDocument);
  expect(doc.value).toEqual({ a: 1, b: { c: 2 } });
  expect(doc.yamlString).toBe("a: 1\nb:\n  c: 2");
  expect(doc.jsonString).toBe('{"a": 1, "b": {"c": 2}}');
  expect(doc.get("b.c")).toBe(2);
  expect(doc.toObject()).toBe(result.toObject());
  expect(result.documents).toBe(result.documents);
  expect(Object.isFrozen(result.documents)).toBe(true);
});

test("a multi-document stream splits into documents with their own values", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(
    inst,
    "import manifests\nmanifests.yaml_stream([{a = 1}, {b = 2}])"
  );
  expect(result.documents.map((doc) => doc.yamlString)).toEqual([
    "a: 1",
    "b: 2",
  ]);
  expect(result.documents.map((doc) => doc.value)).toEqual([
    { a: 1 },
    { b: 2 },
  ]);
  expect(result.documents.map((doc) => doc.jsonString)).toEqual([
    '{"a": 1}',
    '{"b": 2}',
  ]);
  // The raw streams are kept verbatim.
  expect(result.yamlResult).toBe("a: 1\n---\nb: 2");
  expect(result.jsonResult).toBe('{"a": 1}\n{"b": 2}');
  // Run-level value access does not pick one of the documents.
  expect(() => result.get("a")).toThrow(kcl.KclError);
  expect(() => result.get("a")).toThrow(/2 documents.*`documents`/);
  expect(() => result.toObject()).toThrow(/2 documents/);
});

test("stream documents the JSON stream leaves out get no value, not a neighbour's", async () => {
  // The runtime's JSON stream only carries the mapping documents of a
  // multi-document stream: None, list and scalar documents have no line.
  const inst = await loadWithMemFS();
  const result = kcl.run(
    inst,
    [
      "import manifests",
      'deployment = {kind = "Deployment"}',
      'service = {kind = "Service"}',
      'manifests.yaml_stream([deployment, None, [1, 2], "text", service, {}])',
    ].join("\n")
  );
  const docs = result.documents;
  expect(docs.map((doc) => doc.yamlString)).toEqual([
    "kind: Deployment",
    "null",
    "- 1\n- 2",
    "text",
    "kind: Service",
    "{}",
  ]);
  expect(docs.map((doc) => doc.value)).toEqual([
    { kind: "Deployment" },
    undefined,
    undefined,
    undefined,
    { kind: "Service" },
    {},
  ]);
  expect(docs.map((doc) => doc.jsonString)).toEqual([
    '{"kind": "Deployment"}',
    "",
    "",
    "",
    '{"kind": "Service"}',
    "{}",
  ]);
  expect(docs[4].get("kind")).toBe("Service");
  expect(() => docs[1].get("kind")).toThrow(kcl.KclError);
  expect(() => docs[2].toList()).toThrow(/yaml_stream/);
});

test("mapping documents with quoted or tricky keys keep their values in a stream", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(
    inst,
    "import manifests\n" +
      'manifests.yaml_stream(["a: b", {"a: b" = 1}, "it\'s", {"it\'s" = 2}, {"null" = 3}, "http://x", {"-x" = 4}])'
  );
  expect(result.documents.map((doc) => doc.yamlString)).toEqual([
    "'a: b'",
    "'a: b': 1",
    "it's",
    "it's: 2",
    "'null': 3",
    "http://x",
    "'-x': 4",
  ]);
  expect(result.documents.map((doc) => doc.value)).toEqual([
    undefined,
    { "a: b": 1 },
    undefined,
    { "it's": 2 },
    { null: 3 },
    undefined,
    { "-x": 4 },
  ]);
});

test("a mapping that starts with a complex key keeps its value", async () => {
  // The runtime writes a key holding a line break as a `? ` complex key.
  const inst = await loadWithMemFS();
  const selected = kcl.run(inst, 'x = {"a\\nb" = 1}', { selectors: ["x"] });
  expect(selected.yamlResult).toBe("? |-\n  a\n  b\n: 1");
  expect(selected.get()).toEqual({ "a\nb": 1 });

  const inst2 = await loadWithMemFS();
  const stream = kcl.run(
    inst2,
    'import manifests\nmanifests.yaml_stream([{"a\\nb" = 1}, None, {c = 2}])'
  );
  expect(stream.documents.map((doc) => doc.value)).toEqual([
    { "a\nb": 1 },
    undefined,
    { c: 2 },
  ]);
});

test("the mappings inside list documents do not shift the stream values", async () => {
  // The runtime also puts every mapping it finds in a list document, through
  // nested lists, in the JSON stream, but not the list itself.
  const inst = await loadWithMemFS();
  const result = kcl.run(
    inst,
    [
      "import manifests",
      "manifests.yaml_stream([",
      "    [{a = 1}], {b = 2}, [1, [{c = 3}, 4], {d = [{e = 5}]}],",
      "    {f = [{g = 6}]}, [], {h = 7},",
      "])",
    ].join("\n")
  );
  expect(result.documents.map((doc) => doc.yamlString)).toEqual([
    "- a: 1",
    "b: 2",
    "- 1\n- - c: 3\n  - 4\n- d:\n  - e: 5",
    "f:\n- g: 6",
    "[]",
    "h: 7",
  ]);
  expect(result.documents.map((doc) => doc.value)).toEqual([
    undefined,
    { b: 2 },
    undefined,
    { f: [{ g: 6 }] },
    undefined,
    { h: 7 },
  ]);
});

test("a list document is not paired by position when the counts agree", async () => {
  // Two documents and two JSON values, but the first value is the mapping
  // inside the list document, not the list itself.
  const inst = await loadWithMemFS();
  const result = kcl.run(
    inst,
    "import manifests\nmanifests.yaml_stream([[{a = 1}], {b = 2}])"
  );
  expect(result.jsonResult).toBe('{"a": 1}\n{"b": 2}');
  expect(result.documents.map((doc) => doc.value)).toEqual([
    undefined,
    { b: 2 },
  ]);
});

test("a single-document result keeps its list or scalar value", async () => {
  const inst = await loadWithMemFS();
  const selected = kcl.run(inst, "a = [1, {b = 2}]", { selectors: ["a"] });
  expect(selected.documents).toHaveLength(1);
  expect(selected.documents[0].toList()).toEqual([1, { b: 2 }]);
  expect(selected.get("1.b")).toBe(2);
  expect(() => selected.toObject()).toThrow(/got list/);

  const inst2 = await loadWithMemFS();
  const scalar = kcl.run(
    inst2,
    'import manifests\nmanifests.yaml_stream(["only"])'
  );
  expect(scalar.get()).toBe("only");
  expect(() => scalar.documents[0].toList()).toThrow(/got string/);

  // A lone list document of a stream only has its mappings in the JSON.
  const inst3 = await loadWithMemFS();
  const list = kcl.run(
    inst3,
    "import manifests\nmanifests.yaml_stream([[1, {a = 1}]])"
  );
  expect(list.documents.map((doc) => doc.yamlString)).toEqual(["- 1\n- a: 1"]);
  expect(list.documents[0].value).toBeUndefined();
  expect(() => list.get()).toThrow(/no JSON/);
});

test("format json yields one document per JSON stream value", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(
    inst,
    "import manifests\nmanifests.yaml_stream([{a = 1}, None, {b = 2}])",
    { format: "json" }
  );
  expect(result.documents.map((doc) => doc.value)).toEqual([
    { a: 1 },
    { b: 2 },
  ]);
  expect(result.documents.map((doc) => doc.yamlString)).toEqual(["", ""]);
});

test("format yaml splits a stream into documents without values", async () => {
  const inst = await loadWithMemFS();
  const result = kcl.run(
    inst,
    "import manifests\nmanifests.yaml_stream([{a = 1}, {b = 2}])",
    { format: "yaml" }
  );
  expect(result.documents.map((doc) => doc.yamlString)).toEqual([
    "a: 1",
    "b: 2",
  ]);
  expect(result.documents.map((doc) => doc.value)).toEqual([
    undefined,
    undefined,
  ]);
  expect(() => result.documents[0].toObject()).toThrow(/format "yaml"/);
});

test("logger receives the print() output", async () => {
  const inst = await loadWithMemFS();
  const messages: string[] = [];
  const result = kcl.run(inst, 'print("hello")\nprint("world")\na = 1', {
    logger: (message) => messages.push(message),
  });
  expect(messages).toEqual(["hello\nworld\n"]);
  expect(result.get("a")).toBe(1);

  const inst2 = await loadWithMemFS();
  const silent: string[] = [];
  kcl.run(inst2, "a = 1", { logger: (message) => silent.push(message) });
  expect(silent).toEqual([]);
});

test("logger accepts an object with a write method", async () => {
  class Sink {
    readonly chunks: string[] = [];
    write(chunk: string): boolean {
      this.chunks.push(chunk);
      return true;
    }
  }
  const inst = await loadWithMemFS();
  const sink = new Sink();
  new kcl.Kcl(inst).run('print("to the sink")', { logger: sink });
  expect(sink.chunks).toEqual(["to the sink\n"]);
});

test("logger receives the output printed before a failure", async () => {
  const inst = await loadWithMemFS();
  const messages: string[] = [];
  expect(() =>
    kcl.run(inst, 'print("replicas: 3")\nreplicas = 3\nassert replicas < 2', {
      logger: (message) => messages.push(message),
    })
  ).toThrow(kcl.KclError);
  expect(messages).toEqual(["replicas: 3\n"]);
});

test("an invalid logger is rejected before the run", async () => {
  const inst = await loadWithMemFS();
  for (const logger of ["stdout", {}, null]) {
    // The code does not compile: running it would raise E1001 instead.
    expect(() =>
      kcl.run(inst, "a = = 1", { logger: logger as unknown as kcl.KclLogger })
    ).toThrow(
      /options.logger must be a function or an object with a write method/
    );
  }
});

test("an error thrown by the logger is raised as KclError", async () => {
  const inst = await loadWithMemFS();
  const failure = new Error("disk full");
  let thrown: unknown;
  try {
    kcl.run(inst, 'print("x")', {
      logger: () => {
        throw failure;
      },
    });
  } catch (err) {
    thrown = err;
  }
  expect(thrown).toBeInstanceOf(kcl.KclError);
  expect((thrown as Error).message).toBe(
    "failed to write the log message: disk full"
  );
  expect((thrown as kcl.KclError).cause).toBe(failure);
});

test("sourcemapOutput returns the source map of the generated YAML", async () => {
  const inst = await loadWithMemFS({ "/work/main.k": "a = 1\nb = {c = 2}\n" });
  expect(kcl.runFiles(inst, "/work/main.k").sourcemap).toBe("");

  const result = kcl.runFiles(inst, "/work/main.k", {
    sourcemapOutput: "/work/main.k.map",
  });
  expect(result.toObject()).toEqual({ a: 1, b: { c: 2 } });
  const sourcemap = JSON.parse(result.sourcemap);
  expect(sourcemap.version).toBe(3);
  expect(sourcemap.file).toBe("/work/main.k.map");
  expect(sourcemap.sources).toEqual(["/work/main.k"]);
  expect(sourcemap.mappings.length).toBeGreaterThan(0);
  // The runtime only returns the map; it writes no file.
  expect(
    kcl
      .run(inst, 'import file\nexists = file.exists("/work/main.k.map")')
      .get("exists")
  ).toBe(false);

  // The map covers the YAML output, so a JSON-only run has none.
  const json = kcl.runFiles(inst, "/work/main.k", {
    sourcemapOutput: "/work/main.k.map",
    format: "json",
  });
  expect(json.sourcemap).toBe("");
});
