{
  lib,
  root,
}: let
  file = lib.findFirst builtins.pathExists null [
    (root + "/.cargo/config")
    (root + "/.cargo/config.toml")
  ];
  settings = lib.optionalAttrs (file != null) (lib.importTOML file);
in
  # The build plan already has the profiles and features, and the rest is about how Cargo itself runs.
  builtins.toFile "cargo-config.toml" (import ./to-toml.nix {inherit lib;} (removeAttrs settings [
    "alias"
    "cache"
    "cargo-new"
    "credential-alias"
    "doc"
    "future-incompat-report"
    "http"
    "install"
    "net"
    "profile"
    "registries"
    "registry"
    "resolver"
    "source"
    "term"
  ]))
