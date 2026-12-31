{inputs, ...}: {
  baseline.rust = {
    enable = true;
    dynamicDerivations.enable = true;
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
    baseline = {
      devShell.packages = [pkgs.time];
      rust.tests.baseline-lock.inputs = [pkgs.cargo];
      rust.tests.baseline-perf = {
        inputs = [baseline.rust.toolchain];
        perf = true;
      };
    };
    packages = baseline.crates;
    checks = import ./integration.nix {inherit inputs pkgs baseline;};
  };
}
