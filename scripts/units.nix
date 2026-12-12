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
in
  outputs.allSystems.${system}.baseline.unitLogs
