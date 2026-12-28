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
  crates = validateNames "crates" (map (pkg: pkg.name) locked) (name: "Cargo.lock has no package named ${name}") rust.crates;
  patched = lib.findFirst (pkg: !(pkg ? source) && (crates.${pkg.name}.patch or "") != "") null locked;
in
  if crates != {} && patched != null
  then throw "baseline: baseline.rust.crates.${patched.name}.patch targets a local package. Change its source instead."
  else
    rust
    // {
      tests = validateTests members rust.tests;
      perf = builtins.attrNames (validateTests candidates (lib.filterAttrs (_: test: test.perf) rust.tests));
    }
