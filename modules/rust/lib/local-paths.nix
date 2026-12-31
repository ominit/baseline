{
  lib,
  root,
  locked,
}: let
  manifest = lib.importTOML (root + "/Cargo.toml");
  shared = manifest.workspace.dependencies or {};
  excluded = map (path: root + "/${path}") (manifest.workspace.exclude or []);
  dependencyTables = import ./dependency-tables.nix;
  pathOf = dir: name: dep:
    if dep.workspace or false
    then lib.optional (shared ? ${name}.path) (package (root + "/${shared.${name}.path}"))
    else lib.optional (dep ? path) (package (dir + "/${dep.path}"));
  paths = dir: lib.concatMap (table: lib.concatLists (lib.mapAttrsToList (pathOf dir) table));
  prefix = "${toString root}/";
  package = dir: let
    cargo =
      if dir == root
      then manifest
      else lib.importTOML (dir + "/Cargo.toml");
  in {
    inherit dir cargo;
    key =
      if dir == root
      then "."
      else if lib.hasPrefix prefix (toString dir)
      then lib.removePrefix prefix (toString dir)
      else throw "baseline: path dependency outside the workspace: ${toString dir}";
    dependencies = paths dir (dependencyTables.all cargo);
  };
  roots = builtins.genericClosure {
    startSet =
      map (dir: package (root + "/${dir}")) (manifest.workspace.members or [])
      ++ lib.optional (manifest ? package) (package root);
    operator = _: [];
  };
  allListed =
    builtins.pathExists (root + "/Cargo.lock")
    && builtins.length (builtins.filter (pkg: !(pkg ? source)) locked) == builtins.length roots;
  members =
    if allListed
    then roots
    else
      builtins.genericClosure {
        startSet = roots;
        operator = pkg: builtins.filter (dep: !lib.any (dir: lib.path.hasPrefix dir dep.dir) excluded) pkg.dependencies;
      };
  manifests = entries: lib.listToAttrs (map (pkg: lib.nameValuePair pkg.key pkg.cargo) entries);
  memberManifests = manifests members;
  packages =
    if allListed
    then memberManifests
    else
      manifests (builtins.genericClosure {
        startSet = members ++ paths root ([shared] ++ builtins.attrValues (manifest.patch or {}));
        operator = pkg: pkg.dependencies;
      });
in {
  inherit manifest memberManifests packages;
  localPaths = builtins.attrNames packages;
  memberPaths = map (pkg: pkg.key) members;
}
