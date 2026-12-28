{
  config,
  lib,
  self,
  ...
}: let
  cfg = config.baseline.formatters;
in {
  options.baseline.formatters = {
    json.enable = lib.mkEnableOption "JSON formatting";
    just.enable = lib.mkEnableOption "justfile formatting";
    nix.enable = lib.mkEnableOption "Nix formatting" // {default = true;};
    rust.enable = lib.mkEnableOption "Rust formatting";
    toml.enable = lib.mkEnableOption "TOML formatting";
    yaml.enable = lib.mkEnableOption "YAML formatting";
  };

  config.perSystem = {
    treefmt = lib.mkMerge [
      {
        projectRootFile = "flake.nix";
        # treefmt-nix's defaults, except for "*.lock", which would keep Cargo.lock from the formatter
        # that writes baseline.lock.
        enableDefaultExcludes = false;
        settings.global.excludes = [
          "*.diff"
          "*.patch"
          "package-lock.json"
          "go.mod"
          "go.sum"
          ".gitattributes"
          ".gitignore"
          ".gitmodules"
          ".hgignore"
          ".svnignore"
          "LICENSE"
        ];
      }
      ({config, ...}: {
        projectRoot = lib.mkDefault (import ./formatted-files.nix {
          inherit lib;
          root = /. + builtins.unsafeDiscardStringContext self.outPath;
          formatters = config.settings.formatter;
        });
      })
      (lib.mkIf cfg.json.enable {programs.jsonfmt.enable = true;})
      (lib.mkIf cfg.just.enable {programs.just.enable = true;})
      (lib.mkIf cfg.nix.enable {
        programs.alejandra = {
          enable = true;
          priority = 1;
        };
        programs.deadnix.enable = true;
      })
      (lib.mkIf cfg.rust.enable {programs.rustfmt.enable = true;})
      (lib.mkIf cfg.toml.enable {
        programs.taplo = {
          enable = true;
          settings.formatting = {
            reorder_arrays = false;
            reorder_keys = true;
          };
        };
      })
      (lib.mkIf cfg.yaml.enable {programs.yamlfmt.enable = true;})
    ];
  };
}
