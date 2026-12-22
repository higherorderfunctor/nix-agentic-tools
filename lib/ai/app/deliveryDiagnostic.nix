# Shared envelope for an explicitly set option an active runtime cannot deliver.
{lib}: let
  separator = " is set but ";
  prefix = backend: runtime: path: "${lib.showOption path}${separator}${backend} does not deliver it to ${runtime}";
in {
  inherit prefix separator;
  message = backend: runtime: path: reason: "${prefix backend runtime path} (reason: ${reason})";
}
