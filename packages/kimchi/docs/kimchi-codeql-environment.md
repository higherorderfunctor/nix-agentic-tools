## The environment fact from CodeQL

> **Last verified:** 2027-01-02 — Kimchi 1.72.0; reads in the kimchi-bridge tree
> are attributed to `kimchi`. Literal arrays passed to a local helper resolve
> their names. Fixed names resolve through CommonJS property assignments and
> destructured reexports, literal callback arrays and object tables, and
> declared, arrow and function-expression key helpers. Guarded literal-table
> keys resolve through uppercase and literal-text regex replacement. Unresolved
> computed reads fail extraction unless their site is reviewed; stale site rows
> and changed occurrence counts fail the same transform.

`extracted.json`'s `environment` surface is one fact the CodeQL database
produces. `extract/environment.nix` runs the two-query pack
`packages/kimchi/ql/environment/` through `runQueries` and
`extract/environment.jq` over the decoded result sets; `package.nix` splices
that surface into the raw `extract.mjs` writes. The engine builds on
x86_64-linux only, which is the one system every row of `extracted/facts.json`
declares, so `passthru.extracted` exists on that system alone and
`kimchi-extracted` wires no other host.

### What the queries answer

`EnvironmentReads.ql` lists every named read of `process.env` with the runtime
that reads it: `kimchi/src/**` and the kimchi-bridge tree under
`kimchi/node_modules/@getkimchi/kimchi-bridge/` are `kimchi`, the other carried
dependencies under `kimchi/node_modules/` are `pi`. Here `pi` names the harness
runtime and its extensions, including pi-mcp-adapter, rather than only the
@earendil-works packages. The process object is `NodeJSLib::process()`, so the
global under any name, `globalThis.process`, and a default or namespace import
of `process` all count, and local flow follows aliases, `??` and `||` fallbacks,
parameter defaults and `const { env } = process`. Named reads also follow the
environment through known callees at the corresponding argument index, including
aliases and multiple helper calls; unrelated object arguments are not
environment sources. A computed name is evaluated by a QL copy of the
extractor's `stringConstant`: literals, templates, `.toUpperCase()`, identifiers
followed through their declarators, assignments to uninitialized bindings, and
ES imports (minified `export{a as K}` included), and a by-name fallback for a
constant with no reachable initializer, two strata deep, that fails when
same-named constants disagree. pi's `APP_NAME` takes `kimchi/package.json`'s
`piConfig.name`, as at runtime. `+` is not folded, a `delete` operand is not a
read, `+=` and `??=` are. For-of bindings never use the global by-name fallback:
their names come from dense literal arrays, including a destructured tuple
column and nested iteration. All table uses must belong to the traced
definitions and loop domains; escaping or mutated tables, sparse arrays, spreads
and unresolved elements fail. A `typeof key === "string"` conditional permits
function alternatives only when they are function literals or direct declared
helpers returning function literals. A literal array passed to a declared local
helper's parameter resolves each element when the helper is not exported, does
not use its `arguments` object, the parameter is not a rest parameter, and every
reference is a direct call with no spread argument and a fixed, non-spread array
at that parameter's index. Arrow and function-expression bindings do not take
this rule. Kimchi 1.59.0's `firstSet(env, ["KIMCHI_PROXY", ...])` in
`src/http/proxy-env.ts` is the live case.

`LaunchOverwrites.ql` names the variables `entry.ts` fixes on every launch, by
the rules `launchOverwrites` applied: top-level statements in order, entering
blocks and both arms of an if with an else, for writes and their refusals alike;
writes through `process.env` spelled out only; reads in function declarations
and in functions handed `process.env` counted first, a parameter's computed key
evaluated like any other and refused when it cannot be. Known declared helpers
may forward the environment through more helpers, local aliases and named object
patterns with rest bindings. Those names count as reads before a later write;
forwarding a rest copy to an unknown consumer still fails. The scan follows bare
calls with one resolved synchronous function declaration through the launch call
chain. A handoff or read controlled by a condition on a helper parameter does
not count as evidence of caller input. This covers both a site nested in a
branch and a site reached only after an early-return guard. The scan does not
evaluate conditions, so it refuses the read whatever value reaches the
parameter. The top-level entry gate is not a helper condition. The last helper
must read the named property directly from the parameter receiving
`process.env`. Any other ordinary call or `new` expression in the same helper
could change the live environment if it reaches an argument by local data flow.
The scan then refuses the read regardless of the other call's position. A
tracked write to that key or a possible write through an unresolved key in an
earlier or shared entry statement, or in a statically imported module, leaves
the order unresolved. Deferred callbacks and other unproven imported reads
retain the existing refusals. In Kimchi 1.43.1, `src/entry.ts:22-25` calls
`runProxy` before assigning `KIMCHI_CODING_AGENT_DIR` for normal startup. Its
stored-credential fallback reads the caller's directory through
`src/ssh-proxy.ts:73-85` and `src/auth/stored-bearer.ts:11-14`, so the fact
marks that variable as consumer-overridable. "After it suspends" follows the
extractor's children-first walk by end position, not the control-flow graph,
which would accept `if (c) { await 0 } else { process.env.X = "1" }`.

Either query can report a problem. The transform reports the remaining
diagnostics and stops extraction, except for unresolved reads covered by the
review described below.

### Known limits of imported reads

Two cases can yield a wrong `consumerOverridable: true`:

- A flag copied before its test (`const enabled = useEnv; if (enabled)`) is not
  traced back to the parameter, so it can let a guarded read count.
- A call that takes `process.env` while an imported module initializes, outside
  the helper, is not treated as an earlier write.

The scan can also refuse a read that always runs: a call inside a `switch` case
that every input reaches, or a call after a loop that every input eventually
exits. When that read is the only one counted before a definite startup
assignment, extraction rejects the unresolved imported read instead of
publishing a wrong fact. Check the result by hand when a release uses one of
these patterns. The intended follow-up is to replace the imported read witness
with a reviewed declared fact.

### Reads beyond the former TypeScript extractor

Destructuring `process.env` and a named `env` import from `node:process` count
as real reads. Kimchi 1.72.0's kimchi-bridge
`src/reconcile/work-attribution/scope.ts:37-43` reads `GIT_DIR`,
`GIT_COMMON_DIR`, `GIT_WORK_TREE` and `GIT_INDEX_FILE` through an object
pattern; the carried pi bundle also reads `HOMEDRIVE`, `HOMEPATH` and
`AWS_EXECUTION_ENV`.

The bundled std-env CI-provider table indexes a for-of tuple with
`row[1] || row[0]`. The query resolves literal numeric tuple columns and
evaluates the fallback separately for each row: `CIRCLECI` is the key for
`["CIRCLE", "CIRCLECI"]`, while `["GITHUB_ACTIONS"]` uses `GITHUB_ACTIONS`. A
comma expression around the literal table contributes its final operand. Other
literal-index uses of a tuple, including its returned metadata, do not make the
table escape.

Helpers whose parameter names the environment key contribute the names of
literal or constant call arguments at that parameter index. This includes
`boolEnv` and `nonEmptyEnv` in `src/oauth-config.ts:69-78`, `parseEnvInt` in
`src/shared/env-int.ts:6`, and pi's `getProviderEnvValue`. Declared functions,
arrow bindings and function-expression bindings share this rule. Parameter
forwarding through known helpers is followed to its call arguments, including
jiti’s boolean-to-JSON reader. A helper site resolves completely only when all
terminal call arguments resolve. `nonEmptyEnv` also receives a region template
at `src/oauth-config.ts:89-91`: the preceding falsy-lookup return guard
restricts `region.id` to the literal defaults table's keys, and uppercase plus
global literal-text regex replacement produces one name per key. Uninitialized
bundled bindings assigned string literals also resolve, including
`AWS_LAMBDA_FUNCTION_NAME` and `_X_AMZN_TRACE_ID` in
`bedrock-converse-stream.js:24`.

A computed environment read that resolves to no name and has no existing refusal
emits a `fail` row through `readFailure`. Extraction accepts it only when its
exact review key has a non-blank `reason` and its occurrence count matches
`sites` under `annotations.json`'s `environmentUnresolved`. A new unresolved key
fails with its review key and source location. A listed key that is no longer
unresolved also fails, asking to delete the stale row. Existing refusals cannot
be waived by these annotations.

A review key combines the module path, nearest named function (including through
anonymous callbacks), and the key expression's AST kind. Generated
eight-character chunk hashes are removed from filenames; a root
`dist/<module>.js` shares `<module>.ts`'s key. Function names distinguish the
helpers even when minified parameter names change. Identical helper reads,
including TypeScript and compiled JavaScript copies, share one annotation.
Columns distinguish occurrences in query diagnostics, so an additional
unresolved read in an already accepted helper changes its count and fails
review. Moving lines or changing a chunk hash needs no edit; changing the
function or key kind requires review. These are site reviews, not package-wide
exceptions.

A review row is either a genuinely dynamic key or an evaluator limitation whose
reason names the fixed names it leaves out. The AWS `fromEnvSigningName`
template remains a limitation (`AWS_BEARER_TOKEN_BEDROCK`, listed through
another site). The guarded region template in `oauth-config.ts` resolves
`KIMCHI_OAUTH_CLIENT_ID_US` and `KIMCHI_OAUTH_CLIENT_ID_EU` without a review
row. Fixed names resolve through CommonJS property assignments and the existing
unique by-name constant fallback using a destructured property's exported name.
That fallback also follows bundled literal assignments. Literal arrays passed
through element callbacks contribute their names when every element is a string
literal. An object table indexed by a runtime key contributes all its values
only when every property value is a string literal. These cover the pinned
Google certificate-config constant, AWS profile reexport, PR-cost CI array,
steer table and bug-report arrow helper without naming those constants in the
query.

The database also recognizes bracket `env`, asserted environments,
`require("process").env`, and process aliases. The overwrite analysis
establishes writes only through `process.env` spelled out.

### Annotations

The transform reads `extract/annotations.json`'s `environmentUnresolved` map of
review keys to `{reason, sites}` rows. Its stale-row comparison happens here
because raw query sites are absent from the variable fact reconciled downstream.
`rules.nix` applies `environment` and `environmentIgnored` downstream, against
`environment.variables.<name>`. Ordinary new names need no annotation. The
std-env table's `INPUT_AZURE_STATIC_WEB_APPS_API_TOKEN` matches the shared
secret classifier, so its required `controls` row records that std-env tests its
presence for CI-provider detection.

### The guard

`kimchi-codeql-environment-guard` runs the pack and transform over each tree
under `checks/fixtures/codeql-environment/`, laid out like the real source root
and extracted by `kimchi-codeql-create-database <dir> <tree>`. `reads` holds
seven read shapes absent from the pinned tree in one Kimchi file: bracket `env`,
an asserted environment, a process alias, bracket `globalThis.process`, literal
`require("process")`, a namespace process import, and `+=`. Concatenation
remains unevaluated and is refused in `fail-shapes`. The release query covers
its actual read shapes, including pi's APP_NAME and bundled imports. The reads
fixture also holds the adapter's `KIMCHI_MANAGES_MCP_PROJECT_TRUST` read outside
the @earendil-works scope, attributed to `pi`, and a `BRIDGE_READ` in the bridge
tree, attributed to `kimchi`. The network fixture's bridge request
(`checks/fixtures/network-expected.txt`) pins the same attribution in
`network.jq`. `overwrites` holds the launch-order mix; `fail-shapes`,
`fail-order` and `fail-sources` exercise the retained refusal classes, with
helper declarations merged into their case. The reads fixture also checks a
nested literal table with string/function alternatives and an aliased
environment passed through two helpers, alongside unrelated objects that must
add no names; fail-shapes refuses an unresolved iteration key and rest copies
passed to unknown functions. These query-tree fixtures use an empty annotation
map so that the release's site reviews cannot exempt their reads or appear
stale. The positive reads fixture uses two rows from std-env's provider table:
`["GITHUB_ACTIONS"]` and `["CIRCLE", "CIRCLECI"]`, checking two environment
keys. It also checks literal and constant helper arguments and a binding
assigned a string literal before its computed read. A guarded region table with
a hyphenated key checks multiple values through uppercase, replacement and a
helper's template argument. The overwrites fixture checks reads through helper
forwarding, aliases, rest copies and a synchronous imported call chain before
writes. The fail-sources fixture checks deferred calls and reads, async
functions and generators, indirect and ambiguous targets, aliases, and reads
following possible writes. It also checks parameter-controlled branches with
literal, locally bound and defaulted flags, an early-return guard, and handoffs
where another call or `new` expression takes the live environment. A new shape
goes into one of these trees, not into a mutant of the real source: a real-tree
mutant costs a database build each.

`kimchi-codeql-environment-review-guard` feeds decoded query rows directly to
the same transform, with one annotated site. It checks that the reviewed site
produces no variable, and that a blank reason, a second occurrence or a stale
review row fails with its own diagnostic.

### Running it without Nix

```bash
devenv tasks run codeql:kimchi-db        # once per pin
state=.devenv/state/codeql/kimchi
for q in EnvironmentReads LaunchOverwrites; do
  "$state/engine/bin/codeql" query run --database="$state/db" \
    --additional-packs=packages/kimchi/ql --output="/tmp/$q.bqrs" \
    "packages/kimchi/ql/environment/$q.ql"
  "$state/engine/bin/codeql" bqrs decode --format=json "/tmp/$q.bqrs" \
    | jq --sort-keys 'map_values(.tuples |= sort)' > "/tmp/$q.json"
done
jq -S -n -f packages/kimchi/extract/environment.jq \
  --slurpfile reads /tmp/EnvironmentReads.json \
  --slurpfile overwrites /tmp/LaunchOverwrites.json \
  --slurpfile annotations packages/kimchi/extract/annotations.json > /tmp/environment.json
jq -S .environment packages/kimchi/extracted/extracted.json | cmp - /tmp/environment.json
```

The fourth column of a reads row and the third of an overwrites row is the site,
`path:line`, for reading a result back; unresolved reads also carry the column
so separate occurrences remain separate rows. The transform uses these rows to
check reviewed occurrence counts and includes locations in failure messages.

### Patches the tree does not carry

Kimchi 1.19.1 patches the MCP client and playwright-core too, packages the
source root does not carry, so the queries never see their added lines. The
extractor read them as text. `source` refuses an added line in one of them that
names `env`, with the fix: carry the package. Joining a patch's `+` lines into a
file does not work here: CodeQL drops a file with any syntax error, and the
earlier seven-patch experiment left five joined patches with none of their code
extracted.
