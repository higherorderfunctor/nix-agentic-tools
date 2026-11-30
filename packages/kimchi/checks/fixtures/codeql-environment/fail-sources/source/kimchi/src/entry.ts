import {
  ambiguousRead, arrowRead, asyncRead, deferredParameterRead, deferredRead,
  deferredRootRead, generatorRead, indirectRead, lateRead, launchConditionalRead,
  launchConstantRead, launchConstructorRead, launchDefaultRead, launchGuardedRead,
  launchMutatingRead, launchOpaqueRead, overwrittenInHelper, readViaAlias, readViaArgumentAlias, sameStatementRead,
} from "./resolver.js";
import { KEY } from "./missing.js";

process.env.KIMCHI_CODING_AGENT_DIR = "/tmp/kimchi";
void process.env[KEY];

deferredRead();
process.env.IMPORTED_DEFERRED = "fixed";
process.env.IMPORTED_LATE = "fixed";
lateRead();

deferredParameterRead();
process.env.IMPORTED_DEFERRED_PARAMETER = "fixed";

queueMicrotask(() => deferredRootRead());
process.env.IMPORTED_DEFERRED_ROOT = "fixed";
void asyncRead();
process.env.IMPORTED_ASYNC = "fixed";
generatorRead();
process.env.IMPORTED_GENERATOR = "fixed";

const receiver = { read: indirectRead };
receiver.read();
process.env.IMPORTED_INDIRECT = "fixed";
const maybeRead = Date.now() % 2 ? ambiguousRead : lateRead;
maybeRead();
process.env.IMPORTED_AMBIGUOUS = "fixed";
arrowRead();
process.env.IMPORTED_ARROW = "fixed";

readViaAlias();
process.env.IMPORTED_ALIAS = "fixed";
readViaArgumentAlias();
process.env.IMPORTED_ARGUMENT_ALIAS = "fixed";
overwrittenInHelper();
process.env.IMPORTED_WRITTEN_IN_HELPER = "fixed";
{
  process.env.IMPORTED_WRITTEN_IN_STATEMENT = "fixed";
  sameStatementRead();
}

launchConditionalRead();
process.env.IMPORTED_SKIPPED_BRANCH = "fixed";
launchConstantRead();
process.env.IMPORTED_CONSTANT_BRANCH = "fixed";
launchConstructorRead();
process.env.IMPORTED_CONSTRUCTOR = "fixed";
launchDefaultRead();
process.env.IMPORTED_DEFAULT_BRANCH = "fixed";
launchGuardedRead();
process.env.IMPORTED_GUARDED_BRANCH = "fixed";
launchMutatingRead();
process.env.IMPORTED_MUTATING_CALL = "fixed";
launchOpaqueRead();
process.env.IMPORTED_OPAQUE_CALL = "fixed";
