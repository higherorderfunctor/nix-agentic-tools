# Build the module assertion for a named rollout from its enable switch and
# measured facts. Both mkKiro and module-eval use this so refusal can be checked
# even when every rollout in the pinned release is patchable.
name: {
  enabled,
  needsPatch,
  patchable,
}: {
  assertion = !enabled || !needsPatch || patchable;
  message = "ai.kiro.cli.features.${name}.enable: the pinned rollout entry is not patchable (extracted rolloutPatchability.${name}.patchable is false); the patcher would refuse this manifest entry.";
}
