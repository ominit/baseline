{
  baseline.rust = {
    enable = true;
    deny.settings.licenses.allow = [
      "Apache-2.0"
      "MIT"
      "Unicode-3.0"
    ];
  };

  perSystem = {baseline, ...}: {
    packages.default = baseline.crates.baseline-gen;
  };
}
