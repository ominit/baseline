{
  lib,
  locked,
  rust,
  members,
  candidates,
}: let
  validateNames = option: names: reason: values: let
    unknown = builtins.attrNames (removeAttrs values names);
    name = builtins.head unknown;
  in
    if values == {} || unknown == []
    then values
    else throw "baseline: baseline.rust.${option}.${name} is set, but ${reason name}.";
  validateTests = names: validateNames "tests" names (name: "there is no test target for ${name}");
  names = builtins.attrNames candidates;
  configured = validateTests names (lib.filterAttrs (_: test: test.extraFeatureSets != []) rust.tests);
  featureSets = lib.listToAttrs (lib.concatLists (lib.mapAttrsToList (name: test:
      map (features: let
        unknown = lib.subtractLists candidates.${name} features;
        flags = lib.concatStringsSep "," (lib.sort builtins.lessThan (lib.unique features));
      in
        if unknown != []
        then throw "baseline: baseline.rust.tests.${name}.extraFeatureSets: ${name} has no feature ${builtins.toJSON (builtins.head unknown)}"
        else lib.nameValuePair "${name}:${flags}" {inherit name flags;})
      test.extraFeatureSets)
    configured));
  crates = validateNames "crates" (map (pkg: pkg.name) locked) (name: "Cargo.lock has no package named ${name}") rust.crates;
  crateEnvs =
    lib.mapAttrsToList (name: crate:
      lib.mapAttrs (_: value: {inherit name value;}) crate.env)
    crates;
  sharedValue = key: entries: let
    first = builtins.head entries;
    conflict = lib.findFirst (entry: entry.value != first.value) null entries;
  in
    if conflict == null
    then first.value
    else throw "baseline: baseline.rust.crates has conflicting values for ${key} in ${first.name} and ${conflict.name}. The dev shell and Cargo checks need a single value.";
  patched = lib.findFirst (pkg: !(pkg ? source) && (crates.${pkg.name}.patch or "") != "") null locked;
in
  if crates != {} && patched != null
  then throw "baseline: baseline.rust.crates.${patched.name}.patch targets a local package. Change its source instead."
  else
    rust
    // {
      inherit featureSets;
      sharedEnv = rust.env // lib.zipAttrsWith sharedValue crateEnvs;
      tests = builtins.seq featureSets (validateTests members rust.tests);
      perf = builtins.attrNames (validateTests names (lib.filterAttrs (_: test: test.perf) rust.tests));
    }
