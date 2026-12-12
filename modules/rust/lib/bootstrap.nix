{
  lib,
  pkgs,
  root,
}: let
  pname = "baseline-build";
  member = "crates/${pname}";
  manifest = lib.importTOML (root + "/${member}/Cargo.toml");
  inherit (lib.importTOML (root + "/Cargo.toml")) workspace;
  inherited = lib.filterAttrs (_: dep: dep.workspace or false) (manifest.dependencies // manifest.dev-dependencies);
  cargoToml = (pkgs.formats.toml {}).generate "Cargo.toml" {
    workspace =
      workspace
      // {
        members = [member];
        dependencies = builtins.intersectAttrs inherited workspace.dependencies;
      };
  };
  lock = lib.importTOML (root + "/Cargo.lock");
  packages = lib.listToAttrs (lib.concatMap (pkg:
    map (name: lib.nameValuePair name pkg) [
      pkg.name
      "${pkg.name} ${pkg.version}"
    ])
  lock.package);
  closure = builtins.genericClosure {
    startSet = [{key = pname;}];
    operator = item: map (key: {inherit key;}) (packages.${item.key}.dependencies or []);
  };
  lockFileContents = lib.concatLines (["version = ${toString lock.version}"]
    ++ map (item:
      "[[package]]\n" + lib.concatLines (lib.mapAttrsToList (field: value: "${field} = ${builtins.toJSON value}") packages.${item.key}))
    closure);
in
  pkgs.rustPlatform.buildRustPackage {
    inherit pname;
    version = workspace.package.version;
    src = lib.fileset.toSource {
      inherit root;
      fileset = root + "/${member}";
    };
    cargoLock = {inherit lockFileContents;};
    postPatch = ''
      cp ${cargoToml} Cargo.toml
      cp "$cargoDepsCopy/Cargo.lock" Cargo.lock
    '';
    doCheck = false;
    meta.mainProgram = pname;
  }
