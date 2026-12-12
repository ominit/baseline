{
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
    baseline.devShell.packages = [pkgs.time];
    packages = baseline.crates;
  };
}
