{
  lib,
  pkgs,
  root,
  dynamic,
}: pname: let
  member = "crates/${pname}";
  manifest = lib.importTOML (root + "/${member}/Cargo.toml");
  rootManifest = lib.importTOML (root + "/Cargo.toml");
  cargoToml = pkgs.writeText "Cargo.toml" (import ./to-toml.nix {inherit lib;} (import ./workspace-manifest.nix {
      inherit lib;
      manifest = rootManifest;
    } {
      members = [member];
      packages = [manifest];
    }));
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
    __contentAddressed = dynamic;
    version = rootManifest.workspace.package.version;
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
