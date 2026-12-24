{
  project,
  system ? builtins.currentSystem,
}: let
  locked = builtins.getFlake project;
  inherit (locked.inputs) baseline;
  inputs =
    locked.inputs
    // {
      inherit self;
      baseline =
        baseline
        // {
          lib =
            baseline.lib
            // {
              mkFlake = args: module:
                baseline.lib.mkFlake args {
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
  paths = builtins.mapAttrs (_: drv: drv.drvPath);
in
  unitLogs
  // {
    profiles = builtins.attrNames (removeAttrs unitLogs ["cargo"]);
    usesLock = !(outputs.debug.baseline.rust.dynamicDerivations.enable or false);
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
