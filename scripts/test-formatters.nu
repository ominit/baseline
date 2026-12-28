#!/usr/bin/env nu

use std assert
use project.nu

def main [] {
    let baseline = project snapshot ($env.FILE_PWD | path dirname)
    let tmp = mktemp -d
    try {
        do {
            cd $tmp
            $"{
  outputs = inputs:
    inputs.baseline.lib.mkFlake {inherit inputs;} {
      systems = [\"x86_64-linux\"];
    };

  inputs = {
    baseline.url = \"path:($baseline)\";
    nixpkgs.follows = \"baseline/nixpkgs\";
  };
}
" | save flake.nix
            "{
  lib,
  unused,
  ...
}:
lib.id 1
" | save module.nix
            nix flake lock $"path:($tmp)"
            nix run $"path:($tmp)#formatter.x86_64-linux" -- --no-cache
            assert ((open --raw module.nix) == "{lib, ...}:\nlib.id 1\n")
            nix build --no-link $"path:($tmp)#checks.x86_64-linux.treefmt"
        }
    } finally {
        rm -rf $tmp
    }
}
