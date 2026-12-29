{
  lib,
  root,
  cargoSources,
  cargoConfig,
  rustToolchain,
  perf,
  featureSets,
}: let
  hash = value: builtins.hashString "sha256" (builtins.toJSON value);
  inputs =
    lib.mapAttrs (_: _: "target") cargoSources.planTargets
    // lib.mapAttrs (_: hash) cargoSources.planManifests
    // {
      "Cargo.lock" = builtins.hashFile "sha256" (root + "/Cargo.lock");
      "rust-toolchain.toml" = rustToolchain.version;
      "performance tests" = perf;
    }
    // lib.optionalAttrs (featureSets != {}) {
      "extra test feature sets" = builtins.attrNames featureSets;
    }
    // lib.optionalAttrs (cargoConfig.plan != {}) {
      ${cargoConfig.path} = hash cargoConfig.plan;
    };
  file = root + "/baseline.lock";
  lock = lib.importJSON file;
  changed = old: let
    describe = key:
      if !(old ? ${key})
      then "added ${key}"
      else if !(inputs ? ${key})
      then "removed ${key}"
      else key;
    keys = builtins.filter (key: (old.${key} or null) != (inputs.${key} or null)) (builtins.attrNames (old // inputs));
  in
    lib.concatMapStringsSep ", " describe keys;
  stale = reason: throw "baseline: baseline.lock is out of date (${reason}). Run `nix fmt` to update it.";
in {
  inherit inputs stale;
  data =
    if !builtins.pathExists file
    then throw "baseline: missing baseline.lock. Run `nix fmt -- --no-cache` and track baseline.lock."
    else if !(lock ? inputs)
    then stale "missing plan inputs"
    else if lock.inputs != inputs
    then stale (changed lock.inputs)
    else lock;
}
