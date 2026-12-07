{
  lib,
  pkgs,
  lockFile,
  outputHashes,
}: let
  vendored = pkgs.rustPlatform.importCargoLock {inherit lockFile outputHashes;};

  gitPackages = lib.concatMap (package: let
    parts = builtins.match "git\\+([^?]+)(\\?[^#]*)?#(.*)" (package.source or "");
  in
    lib.optional (parts != null) {
      inherit (package) name version;
      url = builtins.elemAt parts 0;
      rev = builtins.elemAt parts 2;
    })
  (lib.importTOML lockFile).package or [];

  hashes = lib.listToAttrs (lib.concatMap (package:
    lib.optional (outputHashes ? "${package.name}-${package.version}")
    (lib.nameValuePair package.rev outputHashes."${package.name}-${package.version}"))
  gitPackages);

  checkouts = lib.listToAttrs (map (package:
    lib.nameValuePair package.rev (pkgs.fetchgit {
      inherit (package) url rev;
      sha256 = hashes.${package.rev};
    }))
  gitPackages);

  spec = pkgs.writeText "git-packages.json" (builtins.toJSON (map (package: {
      inherit (package) name version rev;
      checkout = checkouts.${package.rev};
    })
    gitPackages));
in
  # Cargo builds a git dependency inside a checkout of its whole repository, and some crates read
  # files outside their own directory. Each git crate becomes a link into a copy of its checkout,
  # so relative paths resolve like they do under cargo.
  if gitPackages == []
  then vendored
  else
    pkgs.runCommand "cargo-vendor-dir" {
      nativeBuildInputs = [pkgs.python3];
      passthru = {inherit lockFile;};
    } ''
      python3 ${./cargo-vendor.py} ${vendored} ${spec} "$out"
    ''
