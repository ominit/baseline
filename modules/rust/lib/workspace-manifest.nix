{
  lib,
  manifest,
}: {
  members,
  packages,
}: let
  dependencyTables = import ./dependency-tables.nix;
  inherited = lib.mergeAttrsList (map (lib.filterAttrs (_: dep: (dep.workspace or false) == true)) (lib.concatMap dependencyTables.all packages));
in
  manifest
  // {
    workspace =
      removeAttrs manifest.workspace ["default-members"]
      // {
        inherit members;
        dependencies = builtins.intersectAttrs inherited (manifest.workspace.dependencies or {});
      };
  }
