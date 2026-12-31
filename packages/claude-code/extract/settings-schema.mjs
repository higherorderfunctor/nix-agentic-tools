// mkClaudeExtract runs the installed CLI offline. Both native builders and
// the fixture check project its stdout (settings schema, plus the initialize
// stream where `models` is declared) into the same owner facts.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const object = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
const name = (v) => typeof v === "string" && /^[\w$-]+$/.test(v);
const types = ["array", "boolean", "integer", "number", "object", "string"];
function json(label, text) {
  try {
    return JSON.parse(text);
  } catch (cause) {
    throw new Error(`${label}: invalid JSON`, { cause });
  }
}

// Only the matching success envelope identifies current resolutions. Several
// aliases can point at the same ID; alias spelling is not a catalog identity.
export function modelsFromInitialize(text, version) {
  const replies = [];
  for (const line of text.trimEnd().split("\n")) {
    const event = json("initialize", line);
    assert(object(event) && name(event.type), "invalid initialize event");
    if (event.type === "control_response") replies.push(event);
  }
  assert(replies.length === 1, "expected one initialize response");
  const { response } = replies[0];
  assert(response?.request_id === "a", "wrong initialize request_id");
  assert(response.subtype === "success", "initialize failed");
  const result = response.response;
  assert(
    version && result?.claude_code_version === version,
    "wrong initialize version",
  );
  assert(
    Array.isArray(result.models) && result.models.length,
    "missing initialize models",
  );
  const ids = result.models.map((row) => row?.resolvedModel);
  for (const id of ids) {
    assert(
      typeof id === "string" && /^claude-[a-z]+(?:-\d+)+$/.test(id),
      "invalid resolvedModel",
    );
  }
  for (const family of ["haiku", "opus", "sonnet"]) {
    assert(
      ids.some((id) => id.startsWith(`claude-${family}-`)),
      `missing ${family} model`,
    );
  }
  return [...new Set(ids)].sort();
}

// The CLI emits a subset of JSON Schema. Do not silently reinterpret a new
// structural keyword as an opaque leaf or drop a subtree on the next bump.
const keywords = new Set(
  `$schema additionalProperties anyOf const default description
  enum exclusiveMinimum format items maxLength maximum minItems minLength minimum
  not pattern properties propertyNames required type`.split(/\s+/),
);

function vocabulary(values, path) {
  assert(
    Array.isArray(values) &&
      values.length &&
      values.every((v) => typeof v === "string" && v),
    `invalid enum at ${path}`,
  );
  assert(new Set(values).size === values.length, `duplicate enum at ${path}`);
  return [...values].sort();
}

// Project named children, map entries, list items and numbered union branches.
// A permissive catch-all beside named children is not a user-keyed map.
export function settingsFromSchema(text, internal) {
  const root = json("--settings-schema", text);
  assert(
    root?.type === "object" && object(root.properties),
    "missing settings properties",
  );
  const publicKeys = Object.keys(root.properties).sort();
  assert(publicKeys.length, "empty settings properties");
  const paths = Object.create(null);
  const effortLevels = root.properties.effortLevel?.enum;
  function walk(node, path) {
    assert(object(node), `invalid schema at ${path}`);
    for (const key of Object.keys(node))
      assert(keywords.has(key), `unsupported ${key} at ${path}`);
    const type =
      node.type ?? (node.anyOf ? "anyOf" : node.not ? "never" : "any");
    if ("type" in node)
      assert(types.includes(node.type), `invalid type at ${path}`);
    if ("not" in node)
      assert.deepEqual(node, { not: {} }, `unsupported not at ${path}`);
    const record = { type };
    if (path) paths[path] = record;
    if ("propertyNames" in node) {
      const names = node.propertyNames;
      assert(
        type === "object" &&
          names?.type === "string" &&
          Object.keys(names).every((k) => ["type", "enum"].includes(k)),
        `invalid propertyNames at ${path}`,
      );
      if ("enum" in names) record.enum = vocabulary(names.enum, path);
    }
    if ("enum" in node) {
      assert(type === "string", `unsupported enum at ${path}`);
      record.enum = vocabulary(node.enum, path);
    }
    if (/(^|\.)effortLevel$/.test(path)) {
      assert(record.enum, `missing effortLevel enum at ${path}`);
      assert.deepEqual(
        node.enum,
        effortLevels,
        `conflicting effortLevel at ${path}`,
      );
    }
    if ("properties" in node) {
      assert(
        type === "object" && object(node.properties),
        `invalid properties at ${path}`,
      );
      for (const [key, child] of Object.entries(node.properties)) {
        assert(name(key), `invalid setting name ${key}`);
        walk(child, path ? `${path}.${key}` : key);
      }
    }
    if ("additionalProperties" in node && node.additionalProperties !== false) {
      const extra = node.additionalProperties;
      assert(
        type === "object" && object(extra),
        `invalid additionalProperties at ${path}`,
      );
      const named = Object.keys(node.properties ?? {}).length;
      if (!named || Object.keys(extra).length) {
        assert(path && !named, `unsupported mixed map at ${path}`);
        walk(extra, `${path}.*`);
      }
    }
    if ("items" in node) {
      assert(type === "array", `unexpected items at ${path}`);
      walk(node.items, `${path}[]`);
    }
    if ("anyOf" in node) {
      assert(
        type === "anyOf" && Array.isArray(node.anyOf) && node.anyOf.length,
        `invalid anyOf at ${path}`,
      );
      for (const [i, branch] of node.anyOf.entries())
        walk(branch, `${path}|${i}`);
    }
  }
  walk(root, "");

  // nativeOptions and mkClaude depend on these shapes before any user settings exist.
  const required = {
    anyOf: "attribution extraKnownMarketplaces.*.source theme",
    array:
      "hooks.* hooks.*[].hooks permissions.allow permissions.ask permissions.deny",
    boolean: "enableWorkflows ultracode workflowKeywordTriggerEnabled",
    object: "env extraKnownMarketplaces hooks permissions",
    string:
      "attribution|1.commit attribution|1.pr effortLevel env.* model permissions.defaultMode tui",
  };
  for (const [type, keys] of Object.entries(required)) {
    for (const key of keys.split(" "))
      assert(paths[key]?.type === type, `expected ${key} to be ${type}`);
  }
  const hookEvents = paths.hooks.enum;
  assert(
    hookEvents?.includes("PreToolUse"),
    "hooks must have closed names including PreToolUse",
  );
  assert(publicKeys.length >= 100, "truncated settings: expected 100+ keys");
  assert(object(internal), "invalid internal settings");
  const internalKeys = Object.keys(internal).sort();
  for (const key of internalKeys) {
    const row = internal[key];
    assert(
      name(key) &&
        object(row) &&
        types.includes(row.type) &&
        typeof row.reason === "string" &&
        row.reason.trim() &&
        !/[\r\n]/.test(row.reason),
      `invalid internal setting ${key}`,
    );
    assert(!paths[key], `public/internal collision: ${key}`);
    paths[key] = { type: row.type };
  }
  return {
    effortLevels,
    hookEvents,
    settings: { internalKeys, paths, publicKeys },
  };
}

// Projects the captured CLI output into the owner facts. `initializeStream` is
// omitted on hosts the `models` row does not list (Darwin); the result
// then has no `models` member rather than an empty one.
export function extractFacts(schemaText, internal, version, initializeStream) {
  const facts = settingsFromSchema(schemaText, internal);
  return initializeStream === undefined
    ? facts
    : { ...facts, models: modelsFromInitialize(initializeStream, version) };
}

// Read only the captured stdout files after every probe succeeded. The optional
// third argument names the initialize stream.
if (import.meta.url === pathToFileURL(process.argv[1] || "").href) {
  const read = (file) => readFileSync(file, "utf8");
  const file = new URL("internal-settings.json", import.meta.url);
  const internal = json("internal settings", read(file));
  const [, , version, streamFile] = process.argv;
  const stream = streamFile && read(streamFile);
  console.log(
    JSON.stringify(
      extractFacts(read("schema.json"), internal, version, stream),
    ),
  );
}
