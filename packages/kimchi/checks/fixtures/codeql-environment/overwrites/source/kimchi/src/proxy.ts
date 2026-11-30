export function launchProxy() {
  return credentials();
}

function credentials() {
  return readDirectory(process.env);
}

function readDirectory(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_EARLY;
}
