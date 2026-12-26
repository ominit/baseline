{
  lib,
  root,
}: let
  path = lib.findFirst (name: builtins.pathExists (root + "/${name}")) null [".cargo/config" ".cargo/config.toml"];
  settings = lib.optionalAttrs (path != null) (lib.importTOML (root + "/${path}"));
  shared = removeAttrs settings [
    "alias"
    "cache"
    "cargo-new"
    "credential-alias"
    "doc"
    "future-incompat-report"
    "http"
    "install"
    "net"
    "term"
  ];
  build = removeAttrs shared [
    "profile"
    "registries"
    "registry"
    "resolver"
    "source"
  ];
in {
  inherit path;
  plan = shared;
  build = builtins.toFile "cargo-config.toml" (import ./to-toml.nix {inherit lib;} build);
}
