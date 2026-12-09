{
  lib,
  pkgs,
  data,
  locked,
  stale,
}: let
  checkout = source: let
    withoutFragment = builtins.head (lib.splitString "#" (lib.removePrefix "git+" source));
    parts = lib.splitString "?" withoutFragment;
    revParameter = lib.findFirst (lib.hasPrefix "rev=") null (lib.splitString "&" (lib.concatStringsSep "?" (builtins.tail parts)));
  in
    pkgs.fetchgit {
      url = builtins.head parts;
      rev =
        if revParameter == null
        then lib.last (lib.splitString "#" source)
        else lib.removePrefix "rev=" revParameter;
      sha256 = data.git.${source} or (stale "no hash for ${source}");
    };
  checkouts = lib.mapAttrs (source: _: checkout source) data.git;
  packages = builtins.filter (package: lib.hasPrefix "git+" (package.source or "")) locked;
in {
  inherit checkouts;
  outputHashes = lib.listToAttrs (map (package: lib.nameValuePair "${package.name}-${package.version}" (data.git.${package.source} or (stale "no hash for ${package.source}"))) packages);
  crates = lib.concatMap (package: let
    dir = data.dirs."${package.source}#${package.name}@${package.version}" or data.dirs."${package.name}@${package.version}" or null;
  in
    lib.optional (dir != null) {
      inherit (package) name version source;
      inherit dir;
      checkout = checkouts.${package.source} or (stale "no hash for ${package.source}");
      rev = lib.last (lib.splitString "#" package.source);
    })
  packages;
}
