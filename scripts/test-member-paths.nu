#!/usr/bin/env nu

use project.nu

def test [baseline: path, tmp: path] {
    let dir = $tmp | path join workspace
    mkdir $dir
    cd $dir
    $env.NIX_CONFIG = ($env.NIX_CONFIG? | default "") + "\nallow-import-from-derivation = false"
    cp ($baseline | path join rust-toolchain.toml) rust-toolchain.toml
    '{
  outputs = inputs:
    inputs.baseline.lib.mkFlake {inherit inputs;} {
      systems = ["x86_64-linux"];
      baseline.rust.enable = true;
      perSystem = {
        baseline.rust.tests.app.extraFeatureSets = [["fast"]];
      };
    };
  inputs = {
    baseline.url = "path:BASELINE";
    nixpkgs.follows = "baseline/nixpkgs";
  };
}
' | str replace BASELINE $baseline | save flake.nix
    nix flake lock $"path:($env.PWD)" --output-lock-file flake.lock

    '[workspace]
resolver = "3"
members = ["./app"]
[workspace.dependencies]
backend = { package = "helper", path = "helper" }
' | save Cargo.toml
    for name in [app helper] {
        mkdir $"($name)/src"
        {package: {name: $name, version: "0.1.0", edition: "2024"}} | save $"($name)/Cargo.toml"
    }
    r#'
[target.'cfg(unix)'.dependencies]
backend = { workspace = true, optional = true }
[features]
fast = ["dep:backend"]
'# | save -a app/Cargo.toml
    'pub fn value() -> u32 { 7 }' | save helper/src/lib.rs
    '#[cfg(feature = "fast")]
pub fn value() -> u32 { backend::value() }
#[test]
#[cfg(feature = "fast")]
fn check() { assert_eq!(value(), 7); }
' | save app/src/lib.rs

    project relock
    cargo test --offline --target-dir ($tmp | path join target) -p app --features fast
    let checks = [.#checks.x86_64-linux.test-app .#checks.x86_64-linux.clippy.dependencies]
    nix build --no-link ...$checks
    project enable-dynamic
    rm baseline.lock
    nix build --no-link ...$checks
}

def main [] {
    let tmp = mktemp -d
    try {
        let baseline = with-env {TMPDIR: $tmp} { project snapshot ($env.FILE_PWD | path dirname) }
        test $baseline $tmp
    } finally {
        rm -rf $tmp
    }
}
