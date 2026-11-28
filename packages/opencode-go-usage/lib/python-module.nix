# Install the OpenCode Go usage Reader package for the `opencode-usage` command and its type check.
{
  pkgs,
  python-stack,
}:
python-stack.pkgs.toPythonModule (pkgs.runCommand "opencode-go-usage" {} ''
  set -euETo pipefail
  shopt -s inherit_errexit 2>/dev/null || :
  package="$out/${python-stack.sitePackages}/opencode_go/usage"
  mkdir -p "$package" # bare-commands: ok (runCommand builder PATH)
  cp ${../usage}/*.py ${../usage}/py.typed "$package/" # bare-commands: ok (runCommand builder PATH)
'')
