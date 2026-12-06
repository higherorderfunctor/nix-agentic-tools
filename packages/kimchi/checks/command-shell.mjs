// Execute the patched registration and the real execution path offline.
// Only external collaborators are replaced; shell selection is observed where
// the actual tool hands its local operations to the process registry.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { stripTypeScriptTypes } from "node:module";
import { join } from "node:path";
import { SourceTextModule, SyntheticModule } from "node:vm";

const root = process.argv[2];
const paths = {
  "./bash-background-tool.js":
    "src/extensions/bash-background/bash-background-tool.ts",
  entry: "src/extensions/bash-background/index.ts",
};
const modules = new Map();
const calls = [];
let shellPath;
let registered;
let sessionStart;
let settingsReads = 0;
const registry = {
  displaySnapshot: () => ({}),
  getEntry() {},
  onRunningCountChange() {},
  persistOutput: () => "/output.log",
  snapshotSince: () => ({}),
  snapshotTail: () => ({ text: "" }),
  spawn: (operations) => {
    calls.push(operations);
    return "handle";
  },
};
const dependencies = {
  "../../cli-args.js": { resolveBashProcessLimitSeconds() {} },
  "../../components/status-line.js": { SHELLS_STATUS_KEY: "shells" },
  "../../settings-watcher.js": {
    getSettingsManager: () => {
      settingsReads++;
      return { getShellPath: () => shellPath };
    },
  },
  "../../shared/background-work.js": {
    registerBackgroundWorkProvider: () => () => {},
  },
  "../../shared/bash-background-settle.js": {
    BASH_BACKGROUND_SETTLE_MESSAGE_TYPE: "bash-background-settle",
  },
  "../agents/subagent-bash-clamp.js": { DEFAULT_BASH_TIMEOUT_SECONDS: 120 },
  "../bash-tool-guard.js": { bashToolDescription: () => "bash" },
  "../e2e-seam.js": { readE2eSeam() {} },
  "../work-attribution/commits.js": {
    createWorkCommitTrackingOperations: (_ctx, _id, operations) => operations,
  },
  "./bash-control-tool.js": { BASH_CONTROL_TOOL_NAME: "bash_control" },
  "./bash-display.js": { createBashRenderers: () => ({}) },
  "./commands-panel.js": { CommandsPanel: class {} },
  "./process-registry.js": {
    createProcessRegistry: () => registry,
    ABORTED_REASON: "aborted",
    TIMEOUT_REASON: "timeout",
    USER_STOP_REASON: "stopped",
    DEFAULT_BASH_PROCESS_LIMIT_SECONDS: 3600,
    elapsedSecondsSince: () => 0,
  },
  "./review-coordinator.js": {
    createReviewCoordinator: () => ({
      awaitInitialHandoff: async () => "running",
      handleSpawned() {},
    }),
  },
  "./session-policy.js": { bashSessionKindFromContext: () => "unattended" },
  "./session-registry.js": { getSessionState() {}, setSessionState() {} },
  "./status-text.js": {
    handoffGuidanceText: () => "",
    outputLogNoticeText: () => "",
    runningResultText: () => "",
    terminalResultText: () => "",
  },
  "./terminal-delivery.js": { createTerminalDelivery: () => ({}) },
  "./terminal-status.js": { appendStatus() {}, throwIfTerminal() {} },
  "./unsettled-handoffs.js": { findUnsettledHandoffs: () => [] },
  "@earendil-works/pi-coding-agent": {
    createBashToolDefinition: () => ({ description: "bash" }),
    createLocalBashOperations: (options) => options,
  },
  typebox: {
    Type: Object.fromEntries(
      ["Intersect", "Number", "Object", "Optional", "String"].map((key) => [
        key,
        () => ({}),
      ]),
    ),
  },
};
function load(name) {
  if (!modules.has(name)) {
    const values = dependencies[name];
    assert.ok(paths[name] || values, `unexpected dependency: ${name}`);
    modules.set(
      name,
      paths[name]
        ? new SourceTextModule(
            stripTypeScriptTypes(readFileSync(join(root, paths[name]), "utf8")),
            { identifier: name },
          )
        : new SyntheticModule(Object.keys(values), function () {
            for (const [key, value] of Object.entries(values))
              this.setExport(key, value);
          }),
    );
  }
  return modules.get(name);
}
const entry = load("entry");
await entry.link(load);
await entry.evaluate();
const api = {
  // Keep the registered tool on its real background execution path.
  getActiveTools: () => [
    dependencies["./bash-control-tool.js"].BASH_CONTROL_TOOL_NAME,
  ],
  on: (event, callback) => {
    if (event === "session_start") sessionStart = callback;
  },
  registerCommand() {},
  registerTool: (tool) => {
    registered = tool;
  },
};
entry.namespace.bashBackgroundExtension(api);
const injectedOperations = { exec() {} };
for (const { name, setting, expected, operations } of [
  {
    name: "configured shell reaches spawned operations",
    setting: "/configured/shell",
    expected: { shellPath: "/configured/shell" },
  },
  {
    name: "unset shell setting does not override the default or reuse the previous shell",
    setting: undefined,
    expected: { shellPath: undefined },
  },
  {
    name: "host-provided operations reach the registry without reading shellPath",
    setting: "/configured/shell",
    expected: injectedOperations,
    operations: injectedOperations,
  },
]) {
  if (operations) entry.namespace.bashBackgroundExtension(api, { operations });
  settingsReads = 0;
  shellPath = setting;
  sessionStart(
    {},
    {
      cwd: "/project",
      sessionManager: { getEntries: () => [], getSessionId: () => "session" },
      ui: { setStatus() {} },
    },
  );
  if (!operations) {
    await assert.rejects(
      registered.execute(
        "cwd",
        { command: "true", cwd: "/other" },
        undefined,
        undefined,
        {},
      ),
      /A cwd parameter is not enabled/,
    );
    assert.deepEqual(calls, []);
  }
  await registered.execute(
    "call",
    { command: "true" },
    undefined,
    undefined,
    {},
  );
  const [actual] = calls.splice(0);
  assert.deepEqual(actual, expected, name);
  assert.equal(settingsReads, operations ? 0 : 1, name);
  if (operations) assert.equal(actual, operations, name);
}
console.log(
  "PASS: local shellPath and host-injected operations reach the registry",
);
