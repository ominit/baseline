{
  lib,
  root,
  localPaths,
  locked,
}: let
  paths = lib.groupBy (path: (lib.importTOML (root + "/${path}/Cargo.toml")).package.name) localPaths;
  # Cargo.lock can omit versions and sources from edges. Include every matching package when a name is ambiguous.
  edges =
    lib.mapAttrs (_: packages:
      lib.unique (lib.concatMap (pkg: map (dep: builtins.head (lib.splitString " " dep)) (pkg.dependencies or [])) packages))
    (lib.groupBy (pkg: pkg.name) locked);
  local = key: paths.${key} or [];
in
  name: let
    closure = builtins.genericClosure {
      startSet = [{key = name;}];
      operator = {key}: map (dep: {key = dep;}) edges.${key};
    };
  in
    lib.concatMap (item: local item.key) closure
