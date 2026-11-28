{
  ai.apps.mkCodex = import ./mkCodex.nix;
  ai.chatgpt-codex = {
    # The Codex usage Reader's Python package, for one python-stack interpreter.
    pythonModule = import ./python-module.nix;
    # The packaged `codex-usage` command.
    usageReader = import ./usage-reader.nix;
  };
}
