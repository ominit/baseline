{
  lib,
  pkgs,
}: let
  path = lib.makeBinPath [pkgs.coreutils pkgs.gnutar pkgs.gzip];
in
  package:
    if package.source != "registry+https://github.com/rust-lang/crates.io-index"
    then throw "baseline: ${package.name} comes from ${package.source}, which baseline can't fetch"
    else
      derivation {
        name = "${package.name}-${package.version}";
        inherit (pkgs.stdenv.buildPlatform) system;
        builder = pkgs.runtimeShell;
        PATH = path;
        tarball = import <nix/fetchurl.nix> {
          name = "crate-${package.name}-${package.version}.tar.gz";
          url = "https://static.crates.io/crates/${package.name}/${package.version}/download";
          sha256 = package.checksum;
        };
        inherit (package) checksum;
        args = [
          "-ec"
          ''
            mkdir "$out"
            tar xf "$tarball" -C "$out" --strip-components=1
            printf '{"files":{},"package":"%s"}' "$checksum" > "$out/.cargo-checksum.json"
          ''
        ];
      }
