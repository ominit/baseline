{
  lib,
  root,
  manifest,
  locked,
}: let
  members = manifest.workspace.members;
  local = builtins.filter (package: !(package ? source)) locked;
  paths = dir: tables:
    lib.concatMap (table:
      lib.concatMap (
        dep:
          lib.optional (dep ? path) {key = dir + "/${dep.path}";}
      ) (builtins.attrValues table))
    tables;
  dependencyTables = import ./dependency-tables.nix;
  packages = builtins.genericClosure {
    startSet =
      map (dir: {key = root + "/${dir}";}) members
      ++ paths root ([(manifest.workspace.dependencies or {})] ++ builtins.attrValues (manifest.patch or {}));
    operator = {key}:
      if !lib.path.hasPrefix root key
      then throw "baseline: path dependency outside the workspace: ${toString key}"
      else paths key (dependencyTables.all (lib.importTOML (key + "/Cargo.toml")));
  };
in
  if builtins.length local == builtins.length members
  then members
  else map ({key}: lib.removePrefix "./" (lib.path.removePrefix root key)) packages
