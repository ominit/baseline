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
in
  if settings.include or [] != []
  then throw "baseline: ${path} uses include, which baseline cannot track. Move the included settings into ${path}."
  else {
    inherit path;
    plan = shared;
    build = builtins.toFile "cargo-config.toml" (import ./to-toml.nix {inherit lib;} build);
  }
