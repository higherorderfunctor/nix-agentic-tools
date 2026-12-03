// Read the server's direct options and duration parser for the typed settings
// checks. The options module imports generated siblings, so it must be loaded
// from the installed bundle rather than copied out of it.
//
// Method (the repository ranks CodeQL > eval > AST > regex; see
// dev/fragments/extracted/extraction-method.md): eval. The question is the
// values of exports, not a code path. Imports, spreads and computed defaults
// make evaluating the bundle simpler than reconstructing it from source.
import { pathToFileURL } from "node:url";

const fail = (message) => {
  throw new Error(message);
};

const isPlainObject = (value) =>
  value !== null &&
  typeof value === "object" &&
  !Array.isArray(value) &&
  Object.getPrototypeOf(value) === Object.prototype;

// JSON values are copied; functions (yargs coercions and the duration parser)
// keep both a stable name and their source.
const encode = (value, path) => {
  if (
    value === null ||
    value === false ||
    value === true ||
    typeof value === "string"
  )
    return value;
  if (typeof value === "number") {
    if (!Number.isFinite(value)) fail(`${path} is not a JSON number`);
    return value;
  }
  if (Array.isArray(value))
    return value.map((item, index) => encode(item, `${path}[${index}]`));
  if (typeof value === "function") {
    return {
      function: {
        name: value.name || "<anonymous>",
        source: String(value),
      },
    };
  }
  if (!isPlainObject(value))
    fail(`${path} has an unknown value shape ${typeof value}`);
  return Object.fromEntries(
    Object.keys(value)
      .sort()
      .map((key) => [key, encode(value[key], `${path}.${key}`)]),
  );
};

const extract = async (source) => {
  const { CONFLICTING_ARGS, mcpOptions } = await import(source);
  if (!isPlainObject(mcpOptions)) fail("mcpOptions is not an object");

  const options = {};
  for (const [name, option] of Object.entries(mcpOptions)) {
    if (!isPlainObject(option)) fail(`mcpOptions.${name} is not an object`);
    if (!("type" in option) || option.type === undefined)
      fail(`mcpOptions.${name} has no type`);
    if (Object.hasOwn(options, name))
      fail(`duplicate canonical option name ${name}`);
    options[name] = Object.fromEntries(
      Object.keys(option)
        .sort()
        .map((property) => [
          property,
          encode(option[property], `mcpOptions.${name}.${property}`),
        ]),
    );
  }

  // ServerConfig refuses more than one active argument within each group.
  // Preserve the groups verbatim; the settings renderer consumes this shape.
  if (!Array.isArray(CONFLICTING_ARGS) || CONFLICTING_ARGS.length === 0)
    fail("CONFLICTING_ARGS must be a non-empty array of groups");
  for (const [index, group] of CONFLICTING_ARGS.entries()) {
    if (!Array.isArray(group) || group.length < 2)
      fail(`CONFLICTING_ARGS[${index}] must contain at least two options`);
    for (const name of group) {
      if (typeof name !== "string" || !Object.hasOwn(options, name))
        fail(
          `CONFLICTING_ARGS[${index}] names an unknown option ${String(name)}`,
        );
    }
    if (new Set(group).size !== group.length)
      fail(`CONFLICTING_ARGS[${index}] repeats an option`);
  }

  const { MAX_SET_TIMEOUT_MS, parseDurationMs } = await import(
    new URL("../utils/duration.js", pathToFileURL(source))
  );
  return {
    cli: {
      conflicts: { mcp: encode(CONFLICTING_ARGS, "CONFLICTING_ARGS") },
      duration: {
        maxSetTimeoutMs: encode(MAX_SET_TIMEOUT_MS, "MAX_SET_TIMEOUT_MS"),
        parseDurationMs: encode(parseDurationMs, "parseDurationMs"),
      },
      options: { mcp: options },
    },
  };
};

const [source] = process.argv.slice(2);
if (!source) fail("usage: mcp-options.mjs <installed-mcp-options.js>");
try {
  console.log(JSON.stringify(await extract(source), null, 2));
} catch (error) {
  process.stderr.write(`chrome-devtools-mcp-extract: ${error.message}\n`);
  process.exitCode = 1;
}
