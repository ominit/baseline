{
  flake-parts-lib,
  lib,
  ...
}: {
  options.perSystem = flake-parts-lib.mkPerSystemOption ({pkgs, ...}: {
    options.baseline.devShell = {
      packages = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = [];
        description = "Packages in the default dev shell.";
      };
      buildInputs = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = [];
        internal = true;
        description = "Libraries of the default dev shell.";
      };
      env = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = {};
        description = "Environment variables of the default dev shell.";
      };
      stdenv = lib.mkOption {
        type = lib.types.package;
        default = pkgs.stdenv;
        defaultText = lib.literalExpression "pkgs.stdenv";
        description = "stdenv of the default dev shell.";
      };
    };
  });

  config.perSystem = {
    config,
    pkgs,
    ...
  }: let
    cfg = config.baseline.devShell;
  in {
    devShells.default = lib.mkDefault ((pkgs.mkShell.override {inherit (cfg) stdenv;}) {
      inherit (cfg) packages buildInputs env;
    });
  };
}
