# Install the Cloudflare usage Reader package for the `cloudflare-usage` command and its type check.
{
  pkgs,
  python-stack,
}:
python-stack.pkgs.toPythonModule (pkgs.runCommand "cloudflare-usage" {} ''
  set -euETo pipefail
  shopt -s inherit_errexit 2>/dev/null || :
  package="$out/${python-stack.sitePackages}/cloudflare_usage/usage"
  mkdir -p "$package" # bare-commands: ok (runCommand builder PATH)
  cp ${../usage}/*.py ${../usage}/py.typed "$package/" # bare-commands: ok (runCommand builder PATH)
'')
