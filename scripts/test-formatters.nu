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
            flake $baseline 'baseline.formatters.rust.enable = true;
      baseline.formatters.just.enable = true;
      debug = true;'
            mkdir tools/tasks
            let recipes = [jUsTfIlE tools/tasks/JUSTFILE tools/tasks/.JustFile tools/tasks/build.JuSt tools/tasks/test.jUSTfILE]
            for file in $recipes {
                "test:\n  echo hi\n" | save $file
            }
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
            let root = $"path:($tmp)#allSystems.x86_64-linux.treefmt.projectRoot"
            let source = nix eval --raw $root
            for file in $recipes {
                assert ((open --raw $file) == "test:\n    echo hi\n") $file
                assert ((open --raw ($source | path join $file)) == (open --raw $file)) $file
            }
            nix build --no-link $check
            let drv = nix eval --raw $"($check).drvPath"
            'unrelated' | save tools/tasks/notes.txt
            assert ((nix eval --raw $"($check).drvPath") == $drv)
            "test:\n  echo changed\n" | save -f tools/tasks/build.JuSt
            assert ((nix eval --raw $"($check).drvPath") != $drv)

            flake $baseline 'baseline.formatters.just.enable = true;
      perSystem.treefmt.settings.formatter.just.includes = ["recipe[0-9]"];
      debug = true;'
            assert ((nix eval --raw $root | path join tools/tasks/notes.txt) | path exists)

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
