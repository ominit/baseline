{
  lib,
  manifest,
}: {
  dir,
  cargo,
}: let
  dependencyTables = import ./dependency-tables.nix;

  inherited = lib.mergeAttrsList (map (lib.filterAttrs (_: dep: (dep.workspace or false) == true)) (dependencyTables cargo));
  toToml = value:
    if lib.isAttrs value
    then "{${lib.concatStringsSep ", " (lib.mapAttrsToList (name: field: "${builtins.toJSON name} = ${toToml field}") value)}}"
    else if lib.isList value
    then "[${lib.concatMapStringsSep ", " toToml value}]"
    else builtins.toJSON value;
in
  lib.concatLines (lib.mapAttrsToList (name: value: "${builtins.toJSON name} = ${toToml value}") (manifest
    // {
      workspace =
        removeAttrs manifest.workspace ["default-members"]
        // {
          members = [dir];
          dependencies = builtins.intersectAttrs inherited (manifest.workspace.dependencies or {});
        };
    }))
