{
  lib,
  pkgs,
  nixpkgs,
  src,
  root,
  memberPaths,
  checkouts,
  plan,
  unitInputs,
}: let
  serialize = value: let
    json = builtins.toJSON value;
  in {
    inherit json;
    context = builtins.getContext json;
  };
  parameters = builtins.toJSON {
    templates = {
      default = serialize unitInputs.templates.default;
      crates = lib.mapAttrs (_: serialize) unitInputs.templates.crates;
    };
    builder = serialize unitInputs.builder;
    patches = lib.mapAttrs (_: serialize) unitInputs.patches;
    checkouts = lib.mapAttrs (_: serialize) checkouts;
  };
  graph =
    pkgs.runCommand "baseline-graph" {
      requiredSystemFeatures = ["recursive-nix"];
      nativeBuildInputs = [pkgs.nix];
      # The planner needs the .drv files, not their outputs. Restore each unit's output dependencies inside nix-instantiate.
      parameters =
        builtins.appendContext (builtins.unsafeDiscardStringContext parameters)
        (lib.mapAttrs (_: _: {path = true;}) (builtins.getContext parameters));
      passAsFile = ["parameters"];
      inherit src plan;
      nixpkgsSrc = nixpkgs.outPath;
      unitsFile = ./units.nix;
    } ''
      export HOME=$TMPDIR
      nix-instantiate --option allow-import-from-derivation false --eval --strict --json --read-write-mode ${./instantiate.nix} > "$out"
    '';
  select = name: path: let
    drv =
      pkgs.runCommand "${name}.drv" {
        outputHashMode = "text";
        outputHashAlgo = "sha256";
      } ''
        cp "$(${lib.getExe pkgs.jq} -er --argjson path ${lib.escapeShellArg (builtins.toJSON path)} 'getpath($path)' ${graph})" "$out"
      '';
    output =
      if builtins ? outputOf
      then builtins.outputOf drv.outPath "out"
      else throw "baseline: enable dynamic-derivations, ca-derivations and recursive-nix in Nix, or set baseline.rust.dynamicDerivations.enable = false and run nix fmt.";
  in
    pkgs.runCommand name {passthru = {inherit graph plan;};} ''
      ln -s ${output} "$out"
    '';
  member = path: let
    inherit (lib.importTOML (root + "/${path}/Cargo.toml")) package;
    inherit (package) name;
    version =
      if package.version.workspace or false
      then (lib.importTOML (root + "/Cargo.toml")).workspace.package.version
      else package.version or "0.0.0";
  in
    lib.nameValuePair name {
      build = (select "${name}-${version}" ["packages" name]) // {inherit version;};
      testBinaries = select "${name}-tests-${version}" ["tests" name];
    };
in {
  members = lib.listToAttrs (map member memberPaths);
  release.log = select "baseline-release.log" ["logs" "release"];
  test.log = select "baseline-test.log" ["logs" "test"];
}
