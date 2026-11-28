# Build the module and command with the caller's interpreter.
{
  ai.opencode-go-usage = {
    pythonModule = import ./python-module.nix;
    usageReader = import ./usage-reader.nix;
  };
}
