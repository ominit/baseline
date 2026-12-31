#!/usr/bin/env nu

use std/assert
use project.nu

def members [names: list<string>] {
    let cargo = cargo metadata --offline --format-version 1 | from json
    let expected = $cargo.packages | where id in $cargo.workspace_members | get name | sort
    assert equal $expected $names
    let checks = nix eval --json .#checks.x86_64-linux --apply builtins.attrNames | from json
    assert equal ($checks | where $it =~ "^test-" | str replace "test-" "") $expected
    let packages = nix eval --json .#packages.x86_64-linux --apply builtins.attrNames | from json
    assert equal $packages $expected
}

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
      perSystem = {baseline, ...}: {
        packages = baseline.crates;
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
exclude = ["vendor"]
[workspace.dependencies]
backend = { package = "helper", path = "helper" }
other = { path = "other" }
' | save Cargo.toml
    for name in [app helper other vendor/hidden] {
        mkdir $"($name)/src"
        {package: {name: ($name | path basename), version: "0.1.0", edition: "2024"}} | save $"($name)/Cargo.toml"
    }
    '' | save other/src/lib.rs
    'pub fn external() {}' | save vendor/hidden/src/lib.rs
    '[dev-dependencies]
hidden = { path = "../vendor/hidden" }
' | save -a helper/Cargo.toml
    r#'
[target.'cfg(unix)'.dependencies]
backend = { workspace = true, optional = true }
[features]
fast = ["dep:backend"]
'# | save -a app/Cargo.toml
    'pub fn value() -> u32 { 7 }
#[test]
fn check() { hidden::external(); }' | save helper/src/lib.rs
    '#[cfg(feature = "fast")]
pub fn value() -> u32 { backend::value() }
#[test]
#[cfg(feature = "fast")]
fn check() { assert_eq!(value(), 7); }
' | save app/src/lib.rs

    project relock
    members [app helper]
    cargo test --offline --target-dir ($tmp | path join target) -p app --features fast
    let checks = [.#helper .#checks.x86_64-linux.test-helper .#checks.x86_64-linux.test-app .#checks.x86_64-linux.clippy.dependencies]
    nix build --no-link ...$checks
    project enable-dynamic
    rm baseline.lock
    members [app helper]
    nix build --no-link ...$checks

    mkdir src
    "" | save src/lib.rs
    open Cargo.toml
    | update workspace.members ["./app" "app"]
    | insert package {name: "root", version: "0.1.0", edition: "2024"}
    | save -f Cargo.toml
    open helper/Cargo.toml | reject dev-dependencies | save -f helper/Cargo.toml
    "pub fn value() -> u32 { 7 }" | save -f helper/src/lib.rs
    project relock
    members [app helper root]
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
