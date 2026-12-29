{
  project,
  system ? builtins.currentSystem,
}: let
  locked = builtins.getFlake project;
  provider =
    if locked.inputs ? baseline
    then "baseline"
    else "flake-parts";
  input = locked.inputs.${provider};
  inputs =
    locked.inputs
    // {
      inherit self;
      ${provider} =
        input
        // {
          lib =
            input.lib
            // {
              mkFlake = args: module:
                input.lib.mkFlake args {
                  imports = [module];
                  debug = true;
                };
            };
        };
    };
  outputs = (import (locked.outPath + "/flake.nix")).outputs inputs;
  self =
    outputs
    // locked.sourceInfo
    // {
      inherit inputs outputs;
      inherit (locked) sourceInfo;
      _type = "flake";
    };
  config = outputs.allSystems.${system};
  inherit (config.baseline) unitLogs;
  inherit (config) checks;
  inherit (locked.inputs.nixpkgs) lib;
  features = builtins.mapAttrs (_: log: log.bundle) (removeAttrs unitLogs ["release" "cargo" "test" "perf"]);
  paths = builtins.mapAttrs (_: drv: drv.drvPath);
in
  unitLogs
  // rec {
    bundles = config.baseline.testBinaries;
    profiles = builtins.attrNames (removeAttrs unitLogs ["cargo"]);
    usesLock = !(outputs.debug.baseline.rust.dynamicDerivations.enable or false);
    rebuilds = {
      inherit (drvs) checks;
      inherit usesLock;
      units = builtins.mapAttrs (_: log:
        if usesLock
        then paths log.byKey
        else log.graph.drvPath) (removeAttrs unitLogs ["cargo"]);
    };
    report =
      rebuilds
      // {
        testChecks =
          builtins.mapAttrs (name: bundle: let
            settings = config.baseline.rust.tests.${name} or {};
          in {
            check = checks."test-${name}".drvPath;
            wrapper = bundle.drvPath;
            features = paths (lib.filterAttrs (profile: _: unitLogs.${profile}.member == name) features);
            env = builtins.mapAttrs (_: builtins.hashString "sha256") (settings.env or {});
            inputs = map toString (settings.inputs or []);
            vm = settings.vm or false;
          })
          bundles;
      };
    benchmark =
      rebuilds
      // {
        wrappers = {
          packages = paths config.baseline.crates;
          tests = paths (config.baseline.testBinaries // features);
        };
      };
    drvs = {
      release = paths unitLogs.release.byKey;
      test = paths unitLogs.test.byKey;
      packages = paths config.packages;
      tests = paths config.baseline.testBinaries;
      checks = paths {
        inherit (checks) clippy deny doc treefmt;
        clippy-dependencies = checks.clippy.dependencies;
        doc-dependencies = checks.doc.dependencies;
      };
    };
  }
