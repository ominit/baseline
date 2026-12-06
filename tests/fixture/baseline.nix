{
  baseline.rust.enable = true;

  perSystem = {baseline, ...}: {
    packages.default = baseline.crates.fixture-cli;
  };
}
