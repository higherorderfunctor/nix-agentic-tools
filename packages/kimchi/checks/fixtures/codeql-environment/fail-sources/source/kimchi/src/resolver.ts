export const dataHome =
  process.env.XDG_DATA_HOME && !process.env.KIMCHI_CODING_AGENT_DIR;
{
  const KEY = "FROM_A";
  void KEY;
}
{
  const KEY = "FROM_B";
  void KEY;
}

export function deferredRead() {
  queueMicrotask(() => readDeferredEnv(process.env));
}

function readDeferredEnv(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_DEFERRED;
}

export function lateRead() {
  return readLateEnv(process.env);
}

function readLateEnv(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_LATE;
}

export function deferredParameterRead() {
  readAfterLaunch(process.env);
}

function readAfterLaunch(env: NodeJS.ProcessEnv) {
  queueMicrotask(() => env.IMPORTED_DEFERRED_PARAMETER);
}

export function deferredRootRead() {
  return readDeferredRootEnv(process.env);
}

function readDeferredRootEnv(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_DEFERRED_ROOT;
}

export async function asyncRead() {
  await 0;
  return readAsyncEnv(process.env);
}

function readAsyncEnv(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_ASYNC;
}

export function* generatorRead() {
  yield readGeneratorEnv(process.env);
}

function readGeneratorEnv(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_GENERATOR;
}

export function indirectRead() {
  return readIndirectEnv(process.env);
}

function readIndirectEnv(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_INDIRECT;
}

export function ambiguousRead() {
  return readAmbiguousEnv(process.env);
}

function readAmbiguousEnv(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_AMBIGUOUS;
}

export const arrowRead = () => readArrowEnv(process.env);

function readArrowEnv(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_ARROW;
}

export function readViaAlias() {
  return readAliasedEnv(process.env);
}

function readAliasedEnv(env: NodeJS.ProcessEnv) {
  const alias = env;
  return alias.IMPORTED_ALIAS;
}

export function readViaArgumentAlias() {
  const alias = process.env;
  return readAliasedArgument(alias);
}

function readAliasedArgument(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_ARGUMENT_ALIAS;
}

export function overwrittenInHelper() {
  return writeAndRead(process.env);
}

function writeAndRead(env: NodeJS.ProcessEnv) {
  const alias = env;
  alias.IMPORTED_WRITTEN_IN_HELPER = "fixed";
  return env.IMPORTED_WRITTEN_IN_HELPER;
}

export function sameStatementRead() {
  return readStatementEnv(process.env);
}

function readStatementEnv(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_WRITTEN_IN_STATEMENT;
}

export function launchConditionalRead() {
  return credentials(false);
}

function credentials(useEnv: boolean) {
  if (useEnv) return readConditional(process.env);
}

function readConditional(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_SKIPPED_BRANCH;
}

export function launchConstantRead() {
  const useEnv = false;
  return constantCredentials(useEnv);
}

function constantCredentials(useEnv: boolean) {
  if (useEnv) return readConstant(process.env);
}

function readConstant(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_CONSTANT_BRANCH;
}

declare class Mutator {
  constructor(env: NodeJS.ProcessEnv);
}

export function launchConstructorRead() {
  new Mutator(process.env);
  return readAfterConstruction(process.env);
}

function readAfterConstruction(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_CONSTRUCTOR;
}

export function launchDefaultRead(useEnv = false) {
  if (useEnv) return readDefault(process.env);
}

function readDefault(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_DEFAULT_BRANCH;
}

export function launchGuardedRead(useEnv = false) {
  return guardedCredentials(useEnv);
}

function guardedCredentials(useEnv: boolean) {
  if (!useEnv) return;
  return readGuarded(process.env);
}

function readGuarded(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_GUARDED_BRANCH;
}

export function launchMutatingRead() {
  Object.assign(process.env, { IMPORTED_MUTATING_CALL: "fixed" });
  return readMutated(process.env);
}

function readMutated(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_MUTATING_CALL;
}

declare const opaque: { mutate(env: NodeJS.ProcessEnv): void };

export function launchOpaqueRead() {
  opaque.mutate(process.env);
  return readOpaque(process.env);
}

function readOpaque(env: NodeJS.ProcessEnv) {
  return env.IMPORTED_OPAQUE_CALL;
}
