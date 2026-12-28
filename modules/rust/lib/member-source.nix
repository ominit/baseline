{
  lib,
  root,
  localPaths,
  locked,
}: let
  dependencyTables = import ./dependency-tables.nix;
  manifest = lib.importTOML (root + "/Cargo.toml");
  shared = manifest.workspace.dependencies or {};
  packages =
    map (path: {
      inherit path;
      cargo = lib.importTOML (root + "/${path}/Cargo.toml");
    })
    localPaths;
  local = lib.groupBy (package: package.cargo.package.name) packages;

  names = lib.concatMap (lib.mapAttrsToList (key: dep:
    if dep.workspace or false
    then shared.${key}.package or key
    else dep.package or key));
  onlyDev = name: let
    tables = kind: names (lib.concatMap (package: dependencyTables.${kind} package.cargo) local.${name});
  in
    lib.subtractLists (tables "build") (tables "dev");
  # Cargo.lock can omit versions and sources from edges. Include every matching package when a name is ambiguous.
  edges = lib.mapAttrs (name: entries:
    lib.unique (lib.concatMap (entry: let
        deps = map (dep: builtins.head (lib.splitString " " dep)) (entry.dependencies or []);
      in
        if entry ? source || !(local ? ${name})
        then deps
        else lib.subtractLists (onlyDev name) deps)
      entries)) (lib.groupBy (entry: entry.name) locked);
  sources = roots: let
    closure = builtins.genericClosure {
      startSet = map (key: {inherit key;}) (builtins.filter (key: edges ? ${key}) roots);
      operator = {key}: map (dep: {key = dep;}) edges.${key};
    };
  in
    lib.concatMap (item: map (package: package.path) (local.${item.key} or [])) closure;
  scriptDeps = names (lib.concatMap (package: dependencyTables.script package.cargo) packages);
  patches = names (map (lib.filterAttrs (_: dep: dep ? path)) (builtins.attrValues (manifest.patch or {})));
in {
  memberSources = name: sources [name];
  scriptSources = scriptPackages:
    lib.unique (sources (scriptDeps ++ patches) ++ lib.concatMap (name: map (package: package.path) local.${name}) scriptPackages);
}
