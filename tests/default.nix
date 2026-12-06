{
  inputs,
  lib,
  self,
  ...
}: let
  fixture =
    self.lib.mkFlake {
      inputs =
        inputs
        // {
          self =
            fixture
            // {
              inherit inputs;
              outPath = "${self.outPath}/tests/fixture";
            };
        };
    } {
      systems = ["x86_64-linux"];
      imports = [./fixture/baseline.nix];
    };
in {
  baseline.formatters = {
    rust.enable = true;
    toml.enable = true;
  };

  perSystem = {system, ...}: {
    checks = lib.mapAttrs' (name: lib.nameValuePair "fixture-${name}") (removeAttrs fixture.checks.${system} ["treefmt"]);
    devShells.default = fixture.devShells.${system}.default;
    treefmt.settings.excludes = ["tests/fixture/Cargo.nix"];
  };
}
