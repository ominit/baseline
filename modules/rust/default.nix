{localInputs}: {
  config,
  flake-parts-lib,
  lib,
  self,
  ...
}: let
  cfg = config.baseline.rust;
  root = /. + builtins.unsafeDiscardStringContext self.outPath;
  tomlValue = with lib.types;
    nullOr (oneOf [bool int float str path (attrsOf tomlValue) (listOf tomlValue)])
    // {description = "TOML value";};
in {
  options = {
    baseline.rust = {
      enable = lib.mkEnableOption "Rust workspace support";

      deny.settings = lib.mkOption {
        type = lib.types.attrsOf tomlValue;
        default = {};
        description = "cargo-deny configuration, written to the deny.toml the deny check uses.";
      };
    };

    perSystem = flake-parts-lib.mkPerSystemOption {
      options.baseline.crates = lib.mkOption {
        type = lib.types.lazyAttrsOf lib.types.package;
        default = {};
        description = "Release builds of the workspace members, by crate name.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    baseline.formatters = {
      rust.enable = lib.mkDefault true;
      toml.enable = lib.mkDefault true;
    };

    baseline.rust.deny.settings = {
      advisories = {
        unmaintained = lib.mkDefault "workspace";
        unused-ignored-advisory = lib.mkDefault "deny";
      };
      licenses = {
        unused-allowed-license = lib.mkDefault "deny";
        private.ignore = lib.mkDefault true;
      };
      sources = {
        unknown-git = lib.mkDefault "deny";
        unknown-registry = lib.mkDefault "deny";
        unused-allowed-source = lib.mkDefault "deny";
      };
    };

    perSystem = import ./per-system.nix {inherit localInputs cfg root;};
  };
}
