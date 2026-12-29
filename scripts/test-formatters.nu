#!/usr/bin/env nu

use std assert
use project.nu

def flake [baseline: path, settings: string] {
    $"{
  outputs = inputs:
    inputs.baseline.lib.mkFlake {inherit inputs;} {
      systems = [\"x86_64-linux\"];
      ($settings)
    };

  inputs = {
    baseline.url = \"path:($baseline)\";
    nixpkgs.follows = \"baseline/nixpkgs\";
  };
}
" | save -f flake.nix
}

def main [] {
    let baseline = project snapshot ($env.FILE_PWD | path dirname)
    let tmp = mktemp -d
    try {
        do {
            cd $tmp
            flake $baseline 'baseline.formatters.rust.enable = true;'
            "{
  lib,
  unused,
  ...
}:
lib.id 1
" | save module.nix
            'fn main(){}' | save main.rs
            nix flake lock $"path:($tmp)"
            let formatter = $"path:($tmp)#formatter.x86_64-linux"
            let check = $"path:($tmp)#checks.x86_64-linux.treefmt"
            nix run $formatter -- --no-cache
            assert ((open --raw module.nix) == "{lib, ...}:\nlib.id 1\n")
            assert ((open --raw main.rs) == "fn main() {}\n")
            nix build --no-link $check

            let rust = 'baseline.rust.enable = true;
      baseline.rust.dynamicDerivations.enable = true;
      debug = true;'
            flake $baseline $rust
            open --raw ($baseline | path join rust-toolchain.toml) | save rust-toolchain.toml
            mkdir member/src
            '[workspace]
members = ["member"]
resolver = "2"

[workspace.package]
edition = "2021"
' | save Cargo.toml
            '[package]
edition.workspace = true
name = "member"
version = "0.1.0"
' | save member/Cargo.toml
            'pub async fn gen(){}' | save member/src/lib.rs
            let config = nix eval --json $"path:($tmp)#allSystems.x86_64-linux" --apply 's: {
              inherit (s.treefmt.settings.formatter.rustfmt) command;
              pinned = "${s.baseline.rust.toolchain.availableComponents.rustfmt}/bin/rustfmt";
            }' | from json
            assert ($config.command == $config.pinned) $"expected ($config.pinned), got ($config.command)"
            nix run $formatter -- --no-cache
            assert ((open --raw member/src/lib.rs) == "pub async fn gen() {}\n")
            nix build --no-link $check

            open Cargo.toml | reject workspace.package | save -f Cargo.toml
            open member/Cargo.toml | update package.edition "2021" | save -f member/Cargo.toml
            let channel = open rust-toolchain.toml | get toolchain.channel
            {toolchain: {channel: $channel}} | save -f rust-toolchain.toml
            nix run $formatter -- --no-cache --fail-on-change member/src/lib.rs

            {toolchain: {channel: $channel, profile: minimal, components: [clippy]}} | save -f rust-toolchain.toml
            let missing = nix eval --raw $"($formatter).drvPath" | complete
            assert ($missing.exit_code != 0 and $missing.stderr =~ 'rustfmt.*rust-toolchain.toml') $missing.stderr
            flake $baseline ($rust + "\n      baseline.formatters.rust.enable = false;")
            nix eval --raw $"($formatter).drvPath" | ignore
        }
    } finally {
        rm -rf $tmp
    }
}
