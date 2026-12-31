// Exercise the native projection with small 2.1.358 subtrees. Omit prose and
// unrelated fields; synthetic booleans keep the production size guard active.
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";

const file = pathToFileURL(`${process.argv[2]}/settings-schema.mjs`);
const { extractFacts, modelsFromInitialize, settingsFromSchema } = await import(
  file
);
const str = { type: "string" };
const bool = { type: "boolean" };
const list = (items) => ({ type: "array", items });
const map = (value) => ({ type: "object", additionalProperties: value });
const record = (properties) => ({ ...map({}), properties });
const union = (...anyOf) => ({ anyOf });
const strings = list(str);
const properties = {
  attribution: union(bool, record({ commit: str, pr: str })),
  effortLevel: { ...str, enum: ["low", "medium", "high", "xhigh"] },
  enableWorkflows: bool,
  env: map(str),
  extraKnownMarketplaces: map(record({ source: union(record({ url: str })) })),
  hooks: {
    ...map(list(record({ hooks: list(union(record({ command: str }))) }))),
    propertyNames: { ...str, enum: ["PreToolUse", "PostToolUse"] },
  },
  model: str,
  permissions: record({
    allow: strings,
    ask: strings,
    defaultMode: { ...str, enum: ["default", "manual"] },
    deny: strings,
  }),
  theme: union(str, str),
  tui: { ...str, enum: ["default", "fullscreen"] },
  ultracode: bool,
  workflowKeywordTriggerEnabled: bool,
};
const schema = { ...properties };
for (let i = 0; i < 100; i++) schema[`key${i}`] = bool;
const parse = (keys, internal = {}) =>
  settingsFromSchema(JSON.stringify(record(keys)), internal);
const project = (changes, internal) =>
  parse({ ...schema, ...changes }, internal);
const declared = { ...bool, reason: "fixture consumer" };
const facts = project({}, { privateKey: declared });
const { internalKeys, paths, publicKeys } = facts.settings;
assert.deepEqual(internalKeys, ["privateKey"]);
assert.deepEqual(paths.privateKey, bool);
assert(!publicKeys.includes("privateKey") && publicKeys.includes("hooks"));
assert.deepEqual(facts.effortLevels, ["low", "medium", "high", "xhigh"]);
assert.deepEqual(facts.hookEvents, ["PostToolUse", "PreToolUse"]);
assert.deepEqual(paths["hooks.*[].hooks[]|0.command"], str);
assert.deepEqual(paths.effortLevel.enum, ["high", "low", "medium", "xhigh"]);
assert.deepEqual(paths["permissions.defaultMode"].enum, ["default", "manual"]);
assert(!paths["permissions.*"]);
assert.throws(() => settingsFromSchema("!", {}), /invalid JSON/);
assert.throws(() => parse({}), /empty settings/);
assert.throws(() => parse(properties), /truncated/);
const hooks = { ...properties.hooks, propertyNames: undefined };
for (const [changes, internal, error] of [
  [
    { changed: { ...map(str), properties: { named: bool } } },
    {},
    /unsupported mixed map/,
  ],
  [{ env: undefined }, {}, /expected env/],
  [{ ultracode: str }, {}, /ultracode to be boolean/],
  [{ hooks }, {}, /closed names/],
  [{ hooks: { ...hooks, propertyNames: str } }, {}, /closed names/],
  [{ changed: { $ref: "#" } }, {}, /unsupported \$ref/],
  [
    { nested: record({ effortLevel: { ...str, enum: ["low"] } }) },
    {},
    /conflicting effortLevel/,
  ],
  [{}, { model: declared }, /collision/],
  [{}, { key: bool }, /invalid internal/],
  [{}, { key: { ...declared, type: "typo" } }, /invalid internal/],
])
  assert.throws(() => project(changes, internal), error);

// The default and opus aliases resolve to the same ID. Aliases are not IDs.
const version = "2.1.358";
const resolutions = "opus-5-6 opus-5-6 fable-5-2 sonnet-5-6 haiku-5-5";
const models = resolutions
  .split(" ")
  .map((id) => ({ resolvedModel: `claude-${id}` }));
const reply = (rows = models, changes = {}) =>
  JSON.stringify({
    type: "control_response",
    response: {
      request_id: "a",
      subtype: "success",
      response: { models: rows, claude_code_version: version },
      ...changes,
    },
  });
const event = '{"type":"system"}';
const ids = (stream) => modelsFromInitialize(stream, version);
assert.deepEqual(ids(`${event}\n${reply()}\n`), [
  "claude-fable-5-2",
  "claude-haiku-5-5",
  "claude-opus-5-6",
  "claude-sonnet-5-6",
]);
for (const family of ["haiku", "opus", "sonnet"]) {
  const rest = models.filter((row) => !row.resolvedModel.includes(family));
  assert.throws(() => ids(reply(rest)), new RegExp(`missing ${family}`));
}
for (const [stream, error] of [
  [event, /one initialize/],
  [`${reply()}\n${reply()}`, /one initialize/],
  [`!\n${reply()}`, /invalid JSON/],
  [`null\n${reply()}`, /invalid initialize event/],
  [reply(models, { request_id: "b" }), /request_id/],
  [reply(models, { subtype: "error" }), /initialize failed/],
  [
    reply(models, { response: { models, claude_code_version: "old" } }),
    /version/,
  ],
  [reply([]), /missing initialize models/],
  [reply([...models, { resolvedModel: "opus" }]), /invalid resolvedModel/],
])
  assert.throws(() => ids(stream), error);

// Darwin captures no initialize stream: settings are still validated and the
// result has no models member. An empty stream is a failed probe, not an absent one.
const schemaText = JSON.stringify(record(schema));
const settingsOnly = extractFacts(schemaText, {}, version);
assert(!("models" in settingsOnly) && settingsOnly.settings.publicKeys.length);
assert.deepEqual(
  extractFacts(schemaText, {}, version, `${reply()}\n`).models,
  ids(reply()),
);
assert.throws(
  () => extractFacts("!", {}, version),
  /--settings-schema: invalid/,
);
assert.throws(
  () => extractFacts(schemaText, {}, version, ""),
  /initialize: invalid JSON/,
);
console.log("ok: public schema, internal declarations and current models");
