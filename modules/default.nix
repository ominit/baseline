{localInputs}: {
  imports = [
    localInputs.treefmt-nix.flakeModule
    ./checks.nix
    ./formatters.nix
    (localInputs.flake-parts.lib.importApply ./rust {inherit localInputs;})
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
