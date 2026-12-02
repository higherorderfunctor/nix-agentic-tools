# CI-only VM check; the package and guest use the repository's locked inputs.
{
  description = "Run Airlock's crate tests as an ordinary user with a trusted home";

  inputs.flake-compat = {
    url = "github:edolstra/flake-compat";
    flake = false;
  };

  outputs = {flake-compat, ...}: let
    repo = (import flake-compat {src = ../..;}).defaultNix;
  in {
    checks.x86_64-linux.airlock-tests = import ./test.nix {
      inherit (repo.checks.x86_64-linux.airlock-instance-runtime) interceptingTest;
      inherit (repo.packages.x86_64-linux) airlock;
      pkgs = repo.inputs.nixpkgs.legacyPackages.x86_64-linux;
    };
  };
}
