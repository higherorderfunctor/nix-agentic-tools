const k = String(Date.now());

destructuredHelper(process.env);
const whole = process.env;
void whole;
dynamicKey(process.env);
{

}
if (Math.random()) {
  process.env[k] = "1"; // A two-arm branch must not hide the write.
} else {
}
export function destructuredHelper({
  VIA_PATTERN,
}: Record<string, string | undefined>) {
  return VIA_PATTERN;
}
export function dynamicKey(
  env: Record<string, string | undefined>,
  key = String(Date.now()),
) {
  return env[key];
}

unknownForward(process.env);
function unknownForward(env: Record<string, string | undefined>) {
  const { KNOWN: known, ...rest } = env;
  return unknownConsumer(rest);
}

for (const unknownListKey of externalNames()) void process.env[unknownListKey];

void process.env["S07_" + "CONCAT"];

function readKeys(names: string[]) {
  for (const forwardedKey of names) void process.env[forwardedKey];
}
readKeys(["LITERAL"]);
readKeys(externalNames());

// Each helper below breaks one restriction, so its literal array must not resolve.
function restKeys(...names: string[][]) {
  for (const restKey of names) void process.env[restKey];
}
restKeys(["A"], ["B"]);
export function exportedKeys(names: string[]) {
  for (const exportedKey of names) void process.env[exportedKey];
}
exportedKeys(["LITERAL"]);
function aliasedKeys(names: string[]) {
  for (const aliasedKey of names) void process.env[aliasedKey];
}
aliasedKeys(["LITERAL"]);
const viaAlias = aliasedKeys;
viaAlias(externalNames());
function spreadKeys(_first: unknown, names: string[]) {
  for (const spreadKey of names) void process.env[spreadKey];
}
spreadKeys(...externalArguments(), ["LITERAL"]);
function argumentsKeys(names: string[]) {
  arguments[0].push(externalName());
  for (const argumentsKey of names) void process.env[argumentsKey];
}
argumentsKeys(["LITERAL"]);
