{
  lib,
  pkgs,
  data,
  locked,
  stale,
}: let
  location = source: let
    parts = lib.splitString "#" (lib.removePrefix "git+" source);
  in {
    url = builtins.head (lib.splitString "?" (builtins.head parts));
    rev = lib.last parts;
  };
  pinned = source: let
    tree = builtins.fetchGit (location source
      // {
        shallow = true;
        submodules = true;
      });
  in
    builtins.convertHash {
      hash = tree.narHash;
      toHashFormat = "nix32";
    };
  hashes =
    if data == null
    then lib.genAttrs (map (p: p.source) packages) pinned
    else data.git;
  checkout = source:
    pkgs.fetchgit (location source
      // {
        sha256 = hashes.${source} or (stale "no hash for ${source}");
      });
  checkouts = lib.mapAttrs (source: _: checkout source) hashes;
  packages = builtins.filter (package: lib.hasPrefix "git+" (package.source or "")) locked;
in {
  inherit checkouts;
  outputHashes = lib.listToAttrs (map (package: lib.nameValuePair "${package.name}-${package.version}" (hashes.${package.source} or (stale "no hash for ${package.source}"))) packages);
  crates =
    map (package: {
      inherit (package) name version source;
      checkout = checkouts.${package.source} or (stale "no hash for ${package.source}");
      hash = hashes.${package.source} or (stale "no hash for ${package.source}");
    })
    packages;
}
