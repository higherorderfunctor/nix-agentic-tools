# Build the Cloudflare module and standalone Reader for the same interpreter.
{
  ai.cloudflare-usage = {
    pythonModule = import ./python-module.nix;
    usageReader = import ./usage-reader.nix;
  };
}
