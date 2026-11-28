# Package the z.ai reader and its Python module for the chosen interpreter.
{
  ai.zhipuai-usage = {
    pythonModule = import ./python-module.nix;
    usageReader = import ./usage-reader.nix;
  };
}
