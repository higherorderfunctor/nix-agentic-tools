# config/fragment-categories.nix — central config.fragments.categories
# contribution.
#
# Declares shared/workspace categories. Owner-specific category rows live in
# packages/<owner>/registry.nix. lib/facets/registry.nix evaluates both through
# the options in lib/fragments-registry.nix; dev/generate.nix reads that result
# into one `ai.rules` entry per scoped category (dev/ai.nix). Each row pairs
# scope globs with the markdown sources composed into it.
#
# Order within a `scopes` list is load-bearing: the globs are emitted verbatim
# as the rule's `matcher`, into every runtime's frontmatter and the AGENTS.md
# index, so reordering them churns every generated instruction file.
# `scopes = null` means "always-loaded" (no scoping). Entries are sorted in
# BYTE order (LC_ALL=C) — what `lib.sort lib.lessThan` produces. So
# `lib/fragments-registry.nix` correctly precedes `lib/fragments.nix`,
# because `-` (0x2D) sorts below `.` (0x2E). A locale-aware collation that
# ignores punctuation flips that pair; that is not the convention here, so do
# not "correct" it. Not every list here is sorted, though: `overlays` orders
# its globs by meaning, specific before recursive.
#
# A `sources` entry is either a bare string (shorthand for a fragment in
# dev/fragments/<category>/) or an attrset selecting a co-located fragment
# under packages/<dir>/docs/.
#
# Put package-specific rows beside their owner; keep cross-owner policy here.
{
  config,
  lib,
  ...
}: {
  config.fragments.categories = {
    # Shared packaging guidance covers the AI CLI owners and their recipes.
    ai-clis = {
      scopes = [
        "packages/chatgpt-codex/packages/ai/chatgpt-codex/package.nix"
        "packages/claude-code/packages/ai/claude-code/package.nix"
        "packages/copilot-cli/packages/ai/copilot-cli/package.nix"
        "packages/kimchi/packages/ai/kimchi/package.nix"
        "packages/kiro-cli/packages/ai/kiro-cli/package.nix"
        "packages/kiro-gateway/packages/ai/kiro-gateway/package.nix"
        "packages/chatgpt-codex/**"
        "packages/copilot-cli/**"
        "packages/kiro-cli/**"
      ];
      sources = ["copilot-config-delivery" "packaging-guide"];
    };
    # ai-config-scope: whether a devenv-delivered runtime reads the
    # developer's user-global config, and why every runtime answers "yes".
    # Scoped to the factories and wrappers that COULD redirect a config root,
    # plus dev/ai.nix and devenv.nix, where project runtime settings live.
    # Deliberately NOT scoped to package recipes under `packages/*/packages/**`
    # — a recipe packages a binary and never decides where that binary looks
    # for config.
    ai-config-scope = {
      scopes = [
        "dev/ai.nix"
        "devenv.nix"
        # The five AI CLI factories, listed explicitly. `packages/*/lib/mk*.nix`
        # used to stand here and matched 24 files — every MCP server factory,
        # glab, beads and semble included — so editing an unrelated `mk*.nix`
        # pulled this whole category for nothing.
        "packages/chatgpt-codex/lib/mkCodex.nix"
        "packages/claude-code/lib/mkClaude.nix"
        "packages/copilot-cli/lib/mkCopilot.nix"
        "packages/kimchi/lib/mkKimchi.nix"
        "packages/kiro-cli/lib/mkKiro.nix"
        "packages/*/modules/devenv/**"
      ];
      sources = ["host-config-merge"];
    };
    # Directory ingestion belongs to its helpers, option expansion, native
    # agent suffix declarations and the evaluations that exercise those inputs.
    ai-dir-helpers = {
      scopes = [
        "checks/ai-context/module-eval.nix"
        "checks/ai-factory/factory-eval.nix"
        "lib/ai/agent.nix"
        "lib/ai/ai-common.nix"
        "lib/ai/app/checkRecord.nix"
        "lib/ai/app/mkBackendTransform.nix"
        "lib/ai/app/mkRuntime.nix"
        "lib/ai/default.nix"
        "lib/ai/dir-helpers.nix"
        "lib/ai/sharedOptions.nix"
        "packages/chatgpt-codex/checks/module-eval.nix"
        "packages/chatgpt-codex/lib/mkCodex.nix"
        "packages/claude-code/checks/module-eval.nix"
        "packages/claude-code/lib/mkClaude.nix"
        "packages/copilot-cli/checks/module-eval.nix"
        "packages/kimchi/checks/module-eval.nix"
        "packages/kimchi/lib/mkKimchi.nix"
        "packages/kiro-cli/checks/module-eval.nix"
        "packages/kiro-cli/lib/mkKiro.nix"
      ];
      sources = [
        {
          dir = "ai-module";
          name = "dir-helpers";
        }
      ];
    };
    # ai-inference: selection and the resolved endpoint for runtimes.
    ai-inference = {
      scopes = [
        "checks/ai-inference/**"
        "lib/ai/app/mkBackendTransform.nix"
        "lib/ai/inference/**"
        "packages/chatgpt-codex/lib/inference.nix"
        "packages/claude-code/lib/inference.nix"
      ];
      sources = ["ai-inference"];
    };
    # ai-inference-runtimes: how Claude and Codex render the resolved endpoint.
    ai-inference-runtimes = {
      scopes = [
        "packages/chatgpt-codex/checks/chatgpt-codex-inference.nix"
        "packages/chatgpt-codex/checks/inference-test.py"
        "packages/chatgpt-codex/lib/inference.nix"
        "packages/claude-code/checks/claude-inference.nix"
        "packages/claude-code/lib/inference.nix"
      ];
      sources = [
        {
          dir = "ai-inference";
          name = "ai-inference-runtimes";
        }
      ];
    };
    # ai-module: fanout semantics and per-CLI enable-as-sole-gate.
    # The files and activation contract has one separate rule below.
    # Post-factory, the fanout logic lives in each per-package factory
    # (packages/*/lib/mk*.nix + packages/*/modules/) and the shared
    # options barrel (lib/ai/sharedOptions.nix).
    ai-module = {
      scopes = [
        # Home of the provenance guard enforcing the root-write prohibition
        # (`rootPoolViolations`). Editing it without the fanout and collision
        # fragments loaded is how the rule gets "simplified" back out.
        "checks/*/module-eval.nix"
        "checks/module-provenance/**"
        # The delivery facts the warning readers share with the layer's
        # runtime records.
        "config/ai-delivery*.nix"
        "lib/ai/agent.nix"
        # Home of both merge helpers these fragments describe (`mergePool`,
        # `resolveOverride`) — previously
        # unscoped, so editing them loaded no guidance.
        "lib/ai/ai-common.nix"
        "lib/ai/app/**"
        "lib/ai/default.nix"
        "lib/ai/hooks.nix"
        # The shared launcher; `shell-option` documents the environment it bakes.
        "lib/ai/launcher.nix"
        # The one factory that contributes to the pools from inside this repo,
        # so it is exactly where collision-semantics' "where a MODULE may
        # contribute" rule has to be read before editing. Previously unscoped.
        "lib/ai/mkSkillPackageModule.nix"
        # Portable program option-tree factory. Like `mkRuntime`, it declares
        # capability-gated runtime paths and resolves root/runtime values.
        "lib/ai/program.nix"
        # The runtime registry that file and sharedOptions.nix share.
        "lib/ai/runtimes.nix"
        "lib/ai/sharedOptions.nix"
        # The store tree each runtime's generated files are formatted, guarded
        # and checked in.
        "lib/generated.nix"
        "lib/generated-guard.py"
        "lib/markdown/**"
        "lib/testing/module-harness.nix"
        "packages/*/checks/module-eval.nix"
        # Entry validation, legacy drain and the sole native-sink lowering.
        "packages/ai-module/**"
        # The five AI CLI factories, listed explicitly. `packages/*/lib/mk*.nix`
        # used to stand here and matched 24 files — every MCP server factory,
        # glab, beads and semble included — so editing an unrelated `mk*.nix`
        # pulled this whole category for nothing.
        "packages/chatgpt-codex/lib/mkCodex.nix"
        "packages/chatgpt-codex/modules/**"
        "packages/claude-code/lib/mkClaude.nix"
        "packages/claude-code/modules/**"
        "packages/copilot-cli/lib/mkCopilot.nix"
        "packages/copilot-cli/modules/**"
        "packages/delegate-routing/modules/**"
        "packages/kimchi/lib/mkKimchi.nix"
        "packages/kiro-cli/lib/mkKiro.nix"
        "packages/kiro-cli/modules/**"
        # `ai-module-fanout.md` discusses this file as the repo's only
        # `mkProgram` consumer; the retired glob caught `lib/mkSemble.nix`
        # instead, which is a 37-line MCP defaults record.
        "packages/semble/modules/common.nix"
      ];
      sources = [
        "ai-module-fanout"
        "collision-semantics"
        "layered-fanout"
        "runtime-support"
        "shell-option"
      ];
    };
    # One contract rule covers every previous reader without repeating the
    # same source when a runtime module matches both ai-module and its backend.
    ai-module-contract = {
      scopes = lib.sort lib.lessThan (lib.unique (lib.concatMap
        (category: config.fragments.categories.${category}.scopes)
        ["ai-module" "devenv" "hm-modules"]));
      sources = [
        {
          dir = "ai-module";
          location = "package";
          name = "contract";
        }
      ];
    };
    # Network proxy semantics and runtime delivery tiers.
    ai-proxy = {
      scopes = [
        "checks/ai-proxy/**"
        "checks/ai-warnings/default.nix"
        "config/ai-delivery-facts.nix"
        "lib/ai/app/mkBackendTransform.nix"
        "lib/ai/delivery-warnings.nix"
        "lib/ai/environment-defaults.nix"
        "lib/ai/launcher.nix"
        "lib/ai/proxy.nix"
        "lib/ai/sharedOptions.nix"
        "packages/airlock/checks/airlock-instances.nix"
        "packages/airlock/modules/instances.nix"
        "packages/chatgpt-codex/lib/mkCodex.nix"
        "packages/claude-code/lib/mkClaude.nix"
        "packages/copilot-cli/lib/mkCopilot.nix"
        "packages/kimchi/lib/mkKimchi.nix"
        "packages/kiro-cli/lib/mkKiro.nix"
        "packages/kiro-cli/lib/usageTracking.nix"
        "packages/kiro-cli/lib/wrapPackage.nix"
      ];
      sources = ["ai-proxy"];
    };
    # ai-skills: uniform skill layout through the shared `mkSkillFiles` helper.
    # Scoped to the runtime implementations, package factory modules, and skill
    # helper.
    ai-skills = {
      scopes = [
        "lib/ai/hm-helpers.nix"
        "lib/ai/mkSkillPackageModule.nix"
        "packages/chatgpt-codex/lib/mkCodex.nix"
        "packages/chatgpt-codex/modules/**"
        "packages/claude-code/lib/mkClaude.nix"
        "packages/claude-code/modules/**"
        "packages/copilot-cli/lib/mkCopilot.nix"
        "packages/copilot-cli/modules/**"
        "packages/delegate-routing/modules/**"
        "packages/kimchi/lib/mkKimchi.nix"
        "packages/kimchi/modules/**"
        "packages/kiro-cli/lib/mkKiro.nix"
        "packages/kiro-cli/modules/**"
        "packages/peer-communication/modules/**"
        "packages/stacked-workflows/modules/**"
      ];
      sources = ["skills-fanout-pattern"];
    };
    # The architecture router applies to every repository task; the decisions
    # live in the owner documents it lists.
    architecture = {
      scopes = null;
      sources = ["architecture"];
    };
    # devenv: devenv files.* internals + skills layout walker. Scoped
    # to per-package devenv modules and the helper file.
    devenv = {
      scopes = [
        ".github/workflows/devenv-test.yml"
        "devenv.nix"
        "lib/ai/hm-helpers.nix"
        "packages/*/modules/devenv/**"
      ];
      sources = [
        "ci-lean-closure"
        "files-internals"
      ];
    };
    extracted = {
      scopes = [
        "checks/extracted/**"
        "lib/extracted/**"
        "lib/git-tool-settings/**"
        "packages/*/extract/**"
        "packages/*/extracted/**"
        "packages/*/sources.json"
        "packages/chatgpt-codex/lib/**"
        "packages/claude-code/lib/**"
        "packages/cliproxyapi/lib/**"
        "packages/cpa-manager-plus/lib/**"
        "packages/cpa-manager-plus/sources-v2.json"
        "packages/delegate-routing/probes/**"
        "packages/git-absorb/lib/**"
        "packages/git-branchless/lib/**"
        "packages/git-revise/lib/**"
        "packages/glab/lib/**"
        "packages/kimchi/lib/**"
        "packages/kiro-cli/lib/**"
        "packages/semble/lib/**"
      ];
      sources = ["extraction-method" "facts-architecture" "facts-contract" "typed-settings"];
    };
    facets = {
      scopes = [
        "checks/**"
        "flake.nix"
        "lib/facets.nix"
        "lib/facets/**"
        "lib/testing/**"
        "packages/*/checks.nix"
        "packages/*/checks/**"
        "packages/*/packages/**"
        "packages/*/registry.nix"
      ];
      sources = [
        "check-fixtures"
        "package-ownership"
      ];
    };
    # flake: binary cache config + flake-level settings. Scoped to
    # files that touch nixConfig or cachix settings so consumers
    # editing their flake inputs get the rule, and consumers
    # editing ai modules don't.
    flake = {
      scopes = [
        ".github/actions/check-cache/**"
        ".github/workflows/hestia-gc.yml"
        "flake.nix"
        "devenv.nix"
      ];
      sources = ["binary-cache"];
    };
    # hm-modules: cross-cutting module conventions. Scoped to every
    # HM module file so conventions load whenever a contributor is
    # touching any module. Post-factory, HM modules live in
    # packages/*/modules/homeManager/.
    # The shared census + generator for git tools' own config keys: the
    # tree-walking extractors' helpers, the sidecar schema, and the typed
    # option generator every git-tool owner calls.
    # The `git.*` option root: packages/git and the three git tool owners
    # declare it together, and the stacked-workflows preset sets it.
    git = {
      scopes = [
        "checks/git-config/**"
        "lib/git-tool-settings/ini-type.nix"
        "lib/git-tool-settings/repo-config.nix"
        "lib/git-tool-settings/repo-config.sh"
        "lib/git-tool-settings/tool-module.nix"
        "packages/git-absorb/modules/**"
        "packages/git-branchless/modules/**"
        "packages/git-revise/modules/**"
        "packages/git/**"
        "packages/stacked-workflows/modules/**"
      ];
      sources = [
        {
          dir = "git";
          location = "package";
          name = "git";
        }
      ];
    };
    git-tool-settings = {
      scopes = [
        "checks/git-tool-settings/**"
        "lib/git-tool-settings/**"
        "packages/git-absorb/**"
        "packages/git-branchless/**"
        "packages/git-revise/**"
      ];
      sources = ["git-tool-settings"];
    };
    hm-modules = {
      scopes = [
        "packages/*/modules/homeManager/**"
      ];
      sources = [
        "module-conventions"
      ];
    };
    # ifd: import-from-derivation eval cost and the warm-ifd composite that
    # pays it down. Split out of `overlays` because the fragment asserts a
    # same-commit update duty on paths `overlays/**` never matched — the
    # shared `.github/actions/warm-ifd/action.yml` composite and the warm
    # steps that consume it in ci.yml / devenv-test.yml / update.yml — five
    # call sites across three workflows. A fragment claiming
    # authority over a path it does not scope is unreachable from the very
    # edit it governs, and that is not hypothetical: PR #946 edited
    # warm-ifd/action.yml and loaded none of it. Scoping it here rather than
    # widening `overlays` keeps a ci.yml editor from being handed
    # packaging guidance, which has nothing to say about CI.
    ifd = {
      scopes = [
        ".github/actions/warm-ifd/**"
        ".github/workflows/ci.yml"
        ".github/workflows/devenv-test.yml"
        ".github/workflows/update.yml"
        "lib/facets/**"
        "lib/testing/**"
        "lib/packaging.nix"
        "packages/*/lib/packaging.nix"
        "packages/*/packages/**/*.nix"
        "packages/*/packages/**"
      ];
      sources = [
        {
          name = "ifd-patterns";
          dir = "overlays";
        }
      ];
    };
    # markdown-formatting: treefmt owns markdown wrapping, and the one
    # markdown defect here that NO check can catch (a line broken
    # mid-token). Scoped broadly to `**/*.md` on purpose — since the
    # defect is not lintable, reaching the author before they write is
    # the only real control, so this has to load on any markdown edit
    # rather than only when the formatter config is touched. The config
    # paths are listed too, for whoever reconsiders `proseWrap` or the
    # formatter choice, along with both prose scanners and the
    # `markdown-scan.nix` file set they share — the reflow this fragment
    # documents is what forces the doubled-word scan to look across a
    # newline, so the two cannot be reasoned about separately.
    markdown-formatting = {
      scopes = [
        "**/*.md"
        "checks/markdown/doubled-words-fixtures.nix"
        "checks/markdown/doubled-words-fixtures.py"
        "checks/markdown/doubled-words.nix"
        "checks/markdown/doubled-words.py"
        "checks/markdown/fixtures/doubled-words/**"
        "checks/markdown/fixtures/guards-consumer/**"
        "checks/markdown/generated-files.nix"
        "checks/markdown/guards-consumer.nix"
        "checks/markdown/markdown-scan.nix"
        "checks/markdown/markdown-scanners.nix"
        "checks/markdown/split-code-spans.nix"
        "lib/generated.nix"
        "lib/generated-guard.py"
        "lib/markdown/**"
        "lib/treefmt-module.nix"
        "treefmt.nix"
      ];
      sources = ["markdown-formatting"];
    };
    # mcp-secrets: SOPS/agenix-injectable http MCP headers + url, the Kiro
    # `${env:VAR}` / activation-envsubst delivery, the read-only mcp.json,
    # and managed proxy ownership/lowering. Scoped to the ownership and
    # transform paths, schema, shared renderer, shared Caddy helpers, proxy
    # checks, Kiro secret preprocessor, the launcher wrapper that exports the
    # decrypted values at runtime, and the remote server module that places
    # a token header.
    mcp-secrets = {
      scopes = [
        "checks/*/factory-eval.nix"
        "checks/*/module-eval.nix"
        "lib/ai/app/mkBackendTransform.nix"
        "lib/ai/caddy.nix"
        "lib/ai/env-var-name.nix"
        "lib/ai/mcpProxy.nix"
        "lib/ai/mcpServer/**"
        "lib/ai/sharedOptions.nix"
        "lib/mcp.nix"
        "lib/testing/factory-harness.nix"
        "lib/testing/module-harness.nix"
        "packages/*/checks/factory-eval.nix"
        "packages/*/checks/module-eval.nix"
        "packages/kiro-cli/lib/mcpSecrets.nix"
        "packages/kiro-cli/lib/mkKiro.nix"
        "packages/kiro-cli/lib/wrapPackage.nix"
        "packages/slack-mcp/modules/mcp-server.nix"
      ];
      sources = ["mcp-secrets"];
    };
    mcp-servers = {
      scopes = [
        "packages/*/packages/ai/mcpServers/**"
      ];
      sources = [
        "js-server-packaging"
        "overlay-guide"
      ];
    };
    # mcp-services: managed HTTP service capability metadata, especially the
    # bind-address contract shared by native servers and the mcp-proxy bridge.
    mcp-services = {
      scopes = [
        "checks/*/factory-eval.nix"
        "checks/*/module-eval.nix"
        "lib/ai/mcpServer/mkServiceModule.nix"
        "lib/ai/mcpServer/serviceSchema.nix"
        "lib/testing/factory-harness.nix"
        "lib/testing/module-harness.nix"
        "packages/*/checks/factory-eval.nix"
        "packages/*/checks/module-eval.nix"
        "packages/*/modules/mcp-server.nix"
        "packages/mcp-services/modules/homeManager/default.nix"
      ];
      sources = ["service-host-contract"];
    };
    # monorepo: always-loaded orientation — no scoping.
    monorepo = {
      scopes = null;
      sources = [
        "build-commands"
        "change-propagation"
        "operating-policy"
        "project-overview"
      ];
    };
    # nix-standards: broad Nix code conventions. Applies to any
    # .nix file in the tree.
    nix-standards = {
      scopes = ["**/*.nix"];
      sources = ["nix-standards"];
    };
    open-keys = {
      scopes = [
        "checks/open-keys/**"
        "lib/open-keys/**"
        "lib/redact/classify.nix"
        "packages/chatgpt-codex/lib/mkCodex.nix"
        "packages/claude-code/lib/mkClaude.nix"
        "packages/kiro-cli/lib/mkKiro.nix"
      ];
      sources = ["open-keys"];
    };
    # overlays: package sets, toolchains, and recipe patterns.
    # Scoped to package recipe files under `packages/*/packages/**`. IFD
    # guidance is NOT
    # here any more — it moved to the `ifd` row above, which re-scopes these
    # same two globs plus the CI paths that warm the IFD cache, so an
    # recipe editor still gets it.
    # Excludes content-only fragments dirs. The old exclusion for
    # `packages/*/overlay.nix` (stacked-workflows) is dropped: that file no
    # longer exists — its content derivation is now
    # `packages/stacked-workflows/packages/stacked-workflows-content/package.nix`.
    # Three globs
    # (`packages/{ai-clis,git-tools,mcp-servers}/*.nix`) were dropped here:
    # all three directories are gone, and every file they aimed at now lives
    # under `packages/<owner>/packages/**`, covered by the two globs below.
    overlays = {
      scopes = [
        "lib/facets/**"
        "lib/testing/**"
        "lib/packaging.nix"
        "lib/toolchains.nix"
        "packages/*/lib/packaging.nix"
        "packages/*/packages/**/*.nix"
        "packages/*/packages/**"
        "packages/*/patches/**"
      ];
      sources = [
        "overlay-pattern"
        "source-patches"
      ];
    };
    # packaging: naming conventions + platform handling for overlay
    # packages. Scoped to the packages tree plus config/update-targets.nix.
    packaging = {
      scopes = [
        "config/update-targets.nix"
        "packages/**/*.nix"
      ];
      sources = [
        "naming-conventions"
        "platforms"
      ];
    };
    # pipeline: fragment composition, ecosystem transforms, update
    # pipeline, and CI workflow. Scoped to every file in the dev
    # fragment chain, update scripts, CI workflow, and both
    # registries — config.fragments.categories
    # (this file + lib/fragments-registry.nix) and
    # config.update.targets, plus the Renovate config and the
    # Actions allowlist manifest it depends on.
    pipeline = {
      scopes = [
        ".github/actions/check-cache/**"
        ".github/actions/warm-ifd/**"
        ".github/repo-settings.yml"
        ".github/workflows/ci.yml"
        ".github/workflows/hestia-gc.yml"
        ".github/workflows/update.yml"
        "config/fragment-categories.nix"
        "config/update-targets.nix"
        "dev/ai.nix"
        "dev/ci-check-evaluator.nix"
        "dev/generate.nix"
        "dev/scripts/ci-*.py"
        "dev/scripts/test-ci-*.py"
        "dev/scripts/test-update-*.py"
        "dev/scripts/update-*.py"
        "dev/scripts/update-*.sh"
        "dev/tasks/generate.nix"
        "lib/ai/transformers/**"
        "lib/fragments-registry.nix"
        "lib/fragments.nix"
        "lib/generated.nix"
        "lib/update.nix"
        "packages/*/registry.nix"
        "renovate.json5"
      ];
      sources = [
        "ci-update-workflow"
        "fragment-pipeline"
        "generation-architecture"
        "update-pipeline"
      ];
    };
    # redact: references, sealed types, the reader and `assign` for secrets
    # kept out of the Nix store.
    redact = {
      scopes = [
        "checks/redact/**"
        "lib/redact/**"
      ];
      sources = ["redact"];
    };
    # shell-activation: why this repo activates through direnv rather than
    # `devenv hook`, and what a migration would silently cost.
    #
    # The scope is DELIBERATELY three paths, and widening it is a regression.
    # `devenv.nix` is the obvious candidate and is excluded on purpose: it
    # already pulls the two `devenv` fragments (~21 KB) for edits that have
    # nothing to do with shell activation, and issue #1427 tracks the
    # always-loaded projection already costing the Copilot reviewer ~19k
    # tokens per review. The three paths below are the ones whose editor is
    # actually deciding something about activation: the direnv entry point,
    # the devenv input set it resolves, and the module whose only remaining
    # consumer is direnv's watch list.
    shell-activation = {
      scopes = [
        ".envrc"
        "devenv.yaml"
        "lib/traceSource.nix"
      ];
      sources = ["activation-mechanism"];
    };
  };
}
