{inputs}: {
  imports = [
    inputs.treefmt-nix.flakeModule
    ./checks.nix
    ./formatters.nix
    (inputs.flake-parts.lib.importApply ./rust {inherit inputs;})
    ({
      flake-parts-lib,
      lib,
      ...
    }: {
      options.perSystem = flake-parts-lib.mkPerSystemOption ({config, ...}: {
        options.baseline = lib.mkOption {
          type = lib.types.submodule {};
          default = {};
        };
        config._module.args.baseline = config.baseline;
      });
    })
  ];
}
