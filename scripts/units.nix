{
  project,
  baseline,
  system ? builtins.currentSystem,
}: let
  new = builtins.getFlake baseline;
  locked = builtins.getFlake project;
  inherit (new.inputs.nixpkgs) lib;
  lockFile = locked.outPath + "/flake.lock";
  lock = lib.importJSON lockFile;
  follows =
    lib.filterAttrs (_: ref: builtins.isList ref && builtins.head ref == "baseline")
    (lib.optionalAttrs (builtins.pathExists lockFile) lock.nodes.${lock.root}.inputs);
  inputs =
    locked.inputs
    // lib.mapAttrs (_: ref: lib.foldl' (flake: name: flake.inputs.${name}) new (builtins.tail ref)) follows
    // {
      inherit self;
      baseline =
        new
        // {
          lib =
            new.lib
            // {
              mkFlake = args: module:
                new.lib.mkFlake args {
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
