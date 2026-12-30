let
  pkgs = import (builtins.getEnv "nixpkgsSrc") {
    config = {};
    overlays = [];
  };
  lib = import (builtins.getEnv "nixpkgsSrc" + "/lib");
  params = lib.importJSON (builtins.getEnv "parametersPath");
  restore = param: builtins.appendContext (builtins.fromJSON param.json) param.context;
  template = param: let
    attrs = builtins.fromJSON param.json;
  in
    attrs // {builder = builtins.appendContext attrs.builder param.context;};
  profile = builtins.getEnv "profile";
  release = profile == "release";
  dependencies = builtins.getEnv "dependencies";
  # readFile attaches the context of every referenced .drv. Restore only the context of each individual input.
  saved = builtins.fromJSON (builtins.unsafeDiscardStringContext (builtins.readFile dependencies));
  save = lib.mapAttrs (_: drv: {
    inherit (drv) drvPath;
    path = drv.outPath;
  });
  load = lib.mapAttrs (_: drv: {
    inherit (drv) drvPath;
    outPath = builtins.appendContext drv.path {${drv.drvPath}.outputs = ["out"];};
  });
  localSources = builtins.fromJSON (builtins.getEnv "localSources");
  units = import (builtins.getEnv "unitsFile") {
    registrySource = import (builtins.getEnv "registrySourceFile") {inherit lib pkgs;};
    localSource = dir: restore localSources.${dir};
    cached = lib.optionalAttrs (dependencies != "") {
      ${profile} = load saved.${profile};
      stores = lib.mapAttrs (_: src: builtins.appendContext src.store src.context) (saved.stores or {});
    };
    inherit lib pkgs;
    dynamic = true;
    doctestPaths =
      if builtins.getEnv "doctestPaths" == ""
      then null
      else builtins.storePath (builtins.getEnv "doctestPaths");
    templates.default = template params.templates.default;
    templates.bundle = template params.templates.bundle;
    templates.crates = lib.mapAttrs (_: template) params.templates.crates;
    unitTemplate = builtins.getEnv "unitTemplate";
    shell = restore params.shell;
    builder = builtins.storePath (builtins.getEnv "baselineBuilder");
    config = restore params.config;
    patches = lib.mapAttrs (_: restore) params.patches;
    inherit (params) perf framePointers;
    git.checkouts = lib.mapAttrs (_: restore) params.checkouts;
    data = lib.importJSON (builtins.getEnv "plan");
    locked = (lib.importTOML (builtins.getEnv "lockFile")).package;
    stale = message: throw "baseline: invalid Cargo plan: ${message}";
  };
  paths = lib.mapAttrs (_: drv: drv.drvPath);
  member = builtins.getEnv "member";
  built =
    if units.featureBinaries ? ${profile}
    then {${profile}.testBinaries = units.featureBinaries.${profile};}
    else if release
    then units.members
    else lib.filterAttrs (_: pkg: pkg.testProfile or null == profile) units.members;
in
  if dependencies == ""
  then {
    ${profile} = save units.${profile}.dependencies;
    stores = lib.optionalAttrs release (lib.mapAttrs (_: store: {
        inherit store;
        context = builtins.getContext store;
      })
      units.externalStores);
  }
  else if builtins.getEnv "collectPaths" == "1"
  then units.${profile}.pathInputs.drvPath
  else if member != ""
  then
    if release
    then units.members.${member}.build.drvPath
    else built.${member}.testBinaries.drvPath or (throw "baseline: no Cargo tests for ${member}")
  else {
    ${profile} = paths units.${profile}.units;
    ${
      if release
      then "packages"
      else "tests"
    } =
      lib.mapAttrs (_: pkg:
        if release
        then pkg.build.drvPath
        else pkg.testBinaries.drvPath)
      built;
    logs.${profile} = units.${profile}.log.drvPath;
  }
