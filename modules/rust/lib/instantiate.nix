let
  pkgs = import (builtins.getEnv "nixpkgsSrc") {
    config = {};
    overlays = [];
  };
  inherit (pkgs) lib;
  params = lib.importJSON (builtins.getEnv "parametersPath");
  restore = param: builtins.appendContext (builtins.fromJSON param.json) param.context;
  template = param: let
    attrs = builtins.fromJSON param.json;
  in
    attrs // {builder = builtins.appendContext attrs.builder param.context;};
  root = /. + builtins.getEnv "src";
  units = import (builtins.getEnv "unitsFile") {
    inherit lib pkgs root;
    templates.default = template params.templates.default;
    templates.crates = lib.mapAttrs (_: template) params.templates.crates;
    builder = restore params.builder;
    patches = lib.mapAttrs (_: restore) params.patches;
    git.checkouts = lib.mapAttrs (_: restore) params.checkouts;
    data = lib.importJSON (builtins.getEnv "plan");
    locked = (lib.importTOML (root + "/Cargo.lock")).package;
    stale = message: throw "baseline: invalid Cargo plan: ${message}";
  };
  paths = lib.mapAttrs (_: drv: drv.drvPath);
in {
  release = paths units.release.units;
  test = paths units.test.units;
  packages = lib.mapAttrs (_: member: member.build.drvPath) units.members;
  tests = lib.mapAttrs (_: member: member.testBinaries.drvPath) units.members;
  logs.release = units.release.log.drvPath;
  logs.test = units.test.log.drvPath;
}
