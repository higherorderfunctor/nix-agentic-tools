# Serialize one offline sparse fixture using the Semble runtime's own Model2Vec.
pkgs:
pkgs.runCommand "semble-fixture-sparse-model" {} ''
  ${import ./semble-script.nix pkgs "fixture-sparse-model" pkgs.ai.semble ./fixture-sparse-model.py} "$out"
''
