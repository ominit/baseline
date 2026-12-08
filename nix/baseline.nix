{lib, ...}: {
  baseline.rust = {
    enable = true;
    deny.settings.licenses.allow = [
      "Apache-2.0"
      "MIT"
      "Unicode-3.0"
    ];
  };

  perSystem = {
    baseline,
    pkgs,
    ...
  }: {
    packages.default = baseline.crates.baseline-gen;

    checks.nix-tests = let
      failures = import ../modules/rust/lib/crates/tests.nix {inherit lib;};
    in
      if failures == []
      then pkgs.runCommand "nix-tests" {} "touch $out"
      else throw "baseline: Nix tests failed: ${builtins.toJSON failures}";
  };
}
