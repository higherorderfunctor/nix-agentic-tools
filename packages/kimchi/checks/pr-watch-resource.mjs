// cspell:ignore unconfigured
// Prove the extensions.pr-watch resource gate in a Kimchi source tree.
// Called by pr-watch-resource.nix with the tree root as argv[2]. The real
// resource registry, store, filter and pr-watch session policy run here;
// only org policy (a network fetch) and the permission policy derived from it,
// ACP host detection and the definitions' constant and discovery imports are
// stubbed. cli.ts and the ACP server are too large to load, so their wiring is
// checked as source.
import assert from "node:assert/strict";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { stripTypeScriptTypes } from "node:module";
import { tmpdir } from "node:os";
import { dirname, join, normalize } from "node:path";
import { SourceTextModule, SyntheticModule } from "node:vm";

const root = process.argv[2];
const resource = "extensions.pr-watch";
let acpHost = false;
const scratch = mkdtempSync(join(tmpdir(), "kimchi-pr-watch-"));
process.on("exit", () => rmSync(scratch, { recursive: true, force: true }));
let scenarios = 0;

const realModules = new Set([
  "src/agent-dir",
  "src/config/json",
  "src/extensions/pr-watch/session-policy",
  "src/resources/definitions",
  "src/resources/filter",
  "src/resources/store",
  "src/resources/types",
]);
// Bare package specifiers resolve to a stub by name, not by path.
const stubs = {
  "@getkimchi/kimchi-bridge/reconcile": {
    COST_PER_PR_RESOURCE_ID: "extensions.stub-cost-per-pr",
  },
  "src/extensions/claude-code-skills/definition": {
    CLAUDE_CODE_SKILLS_RESOURCE_ID: "skills.stub-claude-code",
  },
  "src/extensions/factories/index": {
    FACTORIES_RESOURCE_ID: "extensions.stub-factories",
  },
  "src/extensions/ferment-v2/constants": {
    FERMENT_V2_RESOURCE_ID: "extensions.stub-ferment-v2",
  },
  "src/extensions/memory/config": {
    MEMORY_RESOURCE_ID: "extensions.stub-memory",
  },
  "src/extensions/pi-package-lookup/index": {
    PI_PACKAGE_LOOKUP_RESOURCE_ID: "extensions.stub-pi-package-lookup",
  },
  "src/extensions/pii-redaction/resource": {
    PII_REDACTION_RESOURCE_ID: "extensions.stub-pii-redaction",
  },
  "src/extensions/prompt-construction/claude-code-instructions-resource": {
    CLAUDE_CODE_INSTRUCTIONS_RESOURCE_ID:
      "extensions.stub-claude-code-instructions",
  },
  "src/extensions/side-chat/resource": {
    SIDE_CHAT_PILL_RESOURCE_ID: "extensions.stub-side-chat-pill",
  },
  "src/extensions/permissions/policy": { getAllowedModes: () => [] },
  "src/extensions/work-collapse/quiet-work-resource": {
    QUIET_WORK_RESOURCE_ID: "extensions.stub-quiet-work",
  },
  "src/modes/acp/state": { isAcpSessionHost: () => acpHost },
  "src/org-policy": {
    getOrgPolicy: () => undefined,
    getOrgReportingRevision: () => 0,
  },
  "src/resources/bash-hook-discovery": { discoverBashHookResources: () => [] },
  "src/resources/claude-code-hook-resources": {
    discoverClaudeCodeHookResourceDefinitions: () => [],
  },
  "src/resources/kimchi-hook-resources": {
    discoverKimchiHookResourceDefinitions: () => [],
  },
  "src/resources/package-resources": { discoverPackageResources: () => [] },
};

const modules = new Map();
function synthetic(values) {
  return new SyntheticModule(Object.keys(values), function () {
    for (const [key, value] of Object.entries(values))
      this.setExport(key, value);
  });
}
async function link(specifier, referrer) {
  if (specifier.startsWith("node:"))
    return synthetic({ ...(await import(specifier)) });
  const id = specifier.startsWith(".")
    ? normalize(
        join(dirname(referrer.identifier), specifier.replace(/\.js$/, "")),
      )
    : specifier;
  if (!modules.has(id)) {
    assert.ok(realModules.has(id) || stubs[id], `unexpected import: ${id}`);
    modules.set(
      id,
      stubs[id]
        ? synthetic(stubs[id])
        : new SourceTextModule(
            stripTypeScriptTypes(readFileSync(join(root, `${id}.ts`), "utf8")),
            { identifier: id },
          ),
    );
  }
  return modules.get(id);
}
async function load(id) {
  const module = await link(`./${id}.js`, { identifier: "." });
  // A module an earlier load already linked as a dependency comes back linked.
  if (module.status === "unlinked") await module.link(link);
  await module.evaluate();
  return module.namespace;
}
function withResources({ env, settings }, run) {
  const agentDir = join(scratch, String(scenarios++));
  mkdirSync(agentDir);
  writeFileSync(
    join(agentDir, "settings.json"),
    JSON.stringify({ resources: settings ?? {} }),
  );
  process.env.KIMCHI_CODING_AGENT_DIR = agentDir;
  if (env === undefined) delete process.env.KIMCHI_ENABLE_RESOURCES;
  else process.env.KIMCHI_ENABLE_RESOURCES = env;
  run();
}

const { policyManagedExtensionFactories } = await load("src/resources/filter");
// Each factory returns its id, so running the wrapped list shows what loaded.
const enabledIds = (ids) =>
  policyManagedExtensionFactories(ids.map((id) => ({ id, factory: () => id })))
    .map((wrapped) => wrapped({}))
    .filter(Boolean);
const managed = [resource, "extensions.remote-run", "extensions.teleport"];

// Fails on a missing definition (unknown ids default on) or defaultEnabled true.
withResources({}, () =>
  assert.deepEqual(
    enabledIds(managed),
    ["extensions.remote-run", "extensions.teleport"],
    "unconfigured pr-watch must not load; unrelated factories stay enabled",
  ),
);
// An unknown id also defaults on, so the default-on result above cannot tell
// a defined teleport resource from a missing one.
const { STATIC_RESOURCE_DEFINITIONS } = await load("src/resources/definitions");
assert.ok(
  STATIC_RESOURCE_DEFINITIONS.some(
    (definition) => definition.id === "extensions.teleport",
  ),
  "extensions.teleport needs a resource definition",
);
// Fails when the resource cannot be enabled through either delivery path:
// Home Manager writes settings.json, devenv sets KIMCHI_ENABLE_RESOURCES.
for (const [label, delivery] of [
  ["devenv environment", { env: resource }],
  ["Home Manager settings", { settings: { [resource]: true } }],
])
  withResources(delivery, () =>
    assert.deepEqual(
      enabledIds([resource]),
      [resource],
      `${label} must enable pr-watch`,
    ),
  );

const policy = await load("src/extensions/pr-watch/session-policy");
// Fails when the extension's own gate ignores the resource, which would leave
// ACP sessions (and any caller outside cli.ts's list) watching PRs.
for (const host of [false, true]) {
  acpHost = host;
  const mode = host ? "ACP" : "CLI";
  policy.setPRMonitoringPermitted(true);
  withResources({}, () => {
    assert.equal(
      policy.isPRMonitoringPermitted(),
      false,
      `${mode}: permission cannot bypass a disabled resource`,
    );
  });
  withResources({ env: resource }, () => {
    assert.equal(
      policy.isPRMonitoringPermitted(),
      true,
      `${mode}: enabled resource permits monitoring after opt-in`,
    );
    policy.setPRMonitoringPermitted(false);
    assert.equal(
      policy.isPRMonitoringPermitted(),
      !host,
      `${mode}: only ACP also needs client opt-in`,
    );
  });
}

// Fails when cli.ts lists an extension outside a policyManagedExtensionFactories
// array argument as well as in it: each name may appear only as its import and
// its managed entry, never as a direct registration that would skip the resource.
const cli = readFileSync(join(root, "src/cli.ts"), "utf8");
const managedFactoryLists = [
  ...cli.matchAll(
    /policyManagedExtensionFactories\(\[([\s\S]*?)\]\s*(?:satisfies\s+[\w.]+\[\]\s*)?\)/g,
  ),
].map((call) => call[1]);
for (const [id, name] of [
  [resource, "prWatchExtension"],
  ["extensions.teleport", "teleportExtension"],
]) {
  assert.ok(
    managedFactoryLists.some((list) =>
      list.includes(`{ id: "${id}", factory: ${name} }`),
    ),
    `cli.ts must manage ${name} through ${id}`,
  );
  assert.equal(
    cli.match(new RegExp(`\\b${name}\\b`, "g")).length,
    2,
    `${name} appears only as its import and its managed entry`,
  );
}
// Fails when an ACP site trusts the client's opt-in without the resource.
// initialize's setPRMonitoringPermitted is covered by isPRMonitoringPermitted.
const server = readFileSync(join(root, "src/modes/acp/server.ts"), "utf8");
assert.match(
  server,
  /\[PR_MONITORING_CAPABILITY\]: isPRWatchResourceEnabled\(\),/,
);
const gatedOptIn =
  "isPRWatchResourceEnabled() && getClientOptedIntoPRMonitoring(this.clientCapabilities)";
const normalizedServer = server.replace(/\s+/g, " ").replace(/\( /g, "(");
for (const [site, expected] of [
  ["command handling", `const prWatchArgs = ${gatedOptIn} &&`],
  [
    "command listing",
    `composeAvailableCommands(record.skillCommands, ${gatedOptIn},`,
  ],
])
  assert.ok(
    normalizedServer.includes(expected),
    `ACP ${site} must gate PR monitoring`,
  );

for (const line of server.split("\n")) {
  if (
    line.includes("getClientOptedIntoPRMonitoring(") &&
    !line.includes("setPRMonitoringPermitted(")
  )
    assert.ok(line.includes(gatedOptIn), `ungated ACP opt-in: ${line.trim()}`);
}

console.log(
  "PASS: pr-watch stays off by default and every entry point honours its resource",
);
