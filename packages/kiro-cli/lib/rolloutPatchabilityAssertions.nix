# Return one module assertion per rollout from feature enables and facts.
# Read patchability only for enabled rollouts that need a patch. The module and
# its check share this lookup so the check can exercise refusal on any pin.
{
  features,
  kiroFact,
  rolloutFeatures,
}: let
  inherit (import ../extract/rollout-coverage.nix) needsPatch;
in
  map (name: {
    assertion = !features.${name}.enable || !needsPatch (kiroFact "rolloutStates.${name}") || kiroFact "rolloutPatchability.${name}.patchable";
    message = "ai.kiro.cli.features.${name}.enable: the pinned rollout entry is not patchable (extracted rolloutPatchability.${name}.patchable is false); the patcher would refuse this manifest entry.";
  })
  rolloutFeatures
