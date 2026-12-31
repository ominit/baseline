{
  lib,
  local,
  locked,
}: let
  dependencyTables = import ./dependency-tables.nix;
  inherit (local) manifest packages;
  shared = manifest.workspace.dependencies or {};
  byName = lib.groupBy (path: packages.${path}.package.name) local.localPaths;

  names = lib.concatMap (lib.mapAttrsToList (key: dep:
    if dep.workspace or false
    then shared.${key}.package or key
    else dep.package or key));
  onlyDev = name: let
    tables = kind: names (lib.concatMap (path: dependencyTables.${kind} packages.${path}) byName.${name});
  in
    lib.subtractLists (tables "build") (tables "dev");
  # Cargo.lock can omit versions and sources from edges. Include every matching package when a name is ambiguous.
  edges = includeDev:
    lib.mapAttrs (name: entries:
      lib.unique (lib.concatMap (entry: let
          deps = map (dep: builtins.head (lib.splitString " " dep)) (entry.dependencies or []);
        in
          if includeDev || entry ? source || !(byName ? ${name})
          then deps
          else lib.subtractLists (onlyDev name) deps)
        entries)) (lib.groupBy (entry: entry.name) locked);
  sources = includeDev: let
    graph = edges includeDev;
  in
    roots: let
      closure = builtins.genericClosure {
        startSet = map (key: {inherit key;}) (builtins.filter (key: graph ? ${key}) roots);
        operator = {key}: map (dep: {key = dep;}) graph.${key};
      };
    in
      lib.concatMap (item: byName.${item.key} or []) closure;
  buildSources = sources false;
  testSources = sources true;
  scriptDeps = names (lib.concatMap dependencyTables.script (builtins.attrValues packages));
  patches = names (map (lib.filterAttrs (_: dep: dep ? path)) (builtins.attrValues (manifest.patch or {})));
in {
  memberSources = name: buildSources [name];
  inherit testSources;
  scriptSources = scriptPackages:
    lib.unique (buildSources (scriptDeps ++ patches) ++ lib.concatMap (name: byName.${name}) scriptPackages);
}
