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
    getSettingsManager: () => ({ getShellPath: () => shellPath }),
  },
  "../../shared/background-work.js": { registerBackgroundWorkProvider() {} },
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
    ABORTED_REASON: "aborted",
    createProcessRegistry: () => registry,
    DEFAULT_BASH_PROCESS_LIMIT_SECONDS: 3600,
    elapsedSecondsSince: () => 0,
    TIMEOUT_REASON: "timeout",
    USER_STOP_REASON: "user-stop",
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
// Registers the extension once and returns a function that runs one background
// bash call in a fresh session on that registration and returns the one spawn.
function register(options) {
  entry.namespace.bashBackgroundExtension(
    {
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
    },
    options,
  );
  return async () => {
    sessionStart(
      {},
      {
        cwd: "/project",
        sessionManager: { getEntries: () => [], getSessionId: () => "session" },
        ui: { setStatus() {} },
      },
    );
    await registered.execute(
      "call",
      { command: "true" },
      undefined,
      undefined,
      {},
    );
    assert.equal(calls.length, 1, "exactly one spawn per call");
    return calls.splice(0)[0];
  };
}
// One registration serves both sessions: the second must read the setting
// again instead of reusing the shell the first session saw.
const spawn = register();
for (const { name, setting, expected } of [
  {
    name: "configured shell reaches spawned operations",
    setting: "/configured/shell",
    expected: "/configured/shell",
  },
  {
    name: "unset shell setting does not override the default or reuse the previous shell",
    setting: undefined,
    expected: undefined,
  },
]) {
  shellPath = setting;
  assert.deepEqual((await spawn()).shellPath, expected, name);
}
// Host-injected operations (for example a sandbox) must not be replaced.
shellPath = "/configured/shell";
const injected = { exec() {} };
const spawnInjected = register({ operations: injected });
assert.equal(
  await spawnInjected(),
  injected,
  "injected operations win over the shell setting",
);
console.log(
  "PASS: configured and absent shellPath reach the spawned operations; injected operations win",
);
