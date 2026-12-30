{
  lib,
  root,
  manifest,
  locked,
}: let
  members = manifest.workspace.members;
  local = builtins.filter (package: !(package ? source)) locked;
  shared = manifest.workspace.dependencies or {};
  excluded = map (path: root + "/${path}") (manifest.workspace.exclude or []);
  pathOf = dir: name: dep:
    if dep.workspace or false
    then lib.optional (shared ? ${name}.path) {key = root + "/${shared.${name}.path}";}
    else lib.optional (dep ? path) {key = dir + "/${dep.path}";};
  paths = dir: lib.concatMap (table: lib.concatLists (lib.mapAttrsToList (pathOf dir) table));
  dependencyTables = import ./dependency-tables.nix;
  roots = map (dir: {key = root + "/${dir}";}) members;
  closure = startSet: include: let
    packages = builtins.genericClosure {
      inherit startSet;
      operator = {key}:
        if !lib.path.hasPrefix root key
        then throw "baseline: path dependency outside the workspace: ${toString key}"
        else builtins.filter include (paths key (dependencyTables.all (lib.importTOML (key + "/Cargo.toml"))));
    };
  in
    map ({key}: lib.removePrefix "./" (lib.path.removePrefix root key)) packages;
in
  if builtins.length local == builtins.length members
  then {
    localPaths = members;
    memberPaths = members;
  }
  else {
    localPaths = closure (roots ++ paths root ([shared] ++ builtins.attrValues (manifest.patch or {}))) (_: true);
    memberPaths = closure roots ({key}: !lib.any (dir: lib.path.hasPrefix dir key) excluded);
  }
