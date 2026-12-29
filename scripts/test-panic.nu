#!/usr/bin/env nu

use std/assert
use project.nu
use units.nu

def fixture [baseline: path, --dynamic] {
    cp ($baseline | path join rust-toolchain.toml) rust-toolchain.toml
    '{
  inputs.baseline.url = "path:BASELINE";
  inputs.nixpkgs.follows = "baseline/nixpkgs";
  outputs = inputs: inputs.baseline.lib.mkFlake {inherit inputs;} {
    systems = ["x86_64-linux"];
    baseline.rust.enable = true;
    perSystem = {baseline, ...}: {
      packages = baseline.crates;
      baseline.rust.tests.app.perf = true;
    };
  };
}
' | str replace BASELINE $baseline | save flake.nix
    if $dynamic { project enable-dynamic }
    nix flake lock $"path:($env.PWD)" --output-lock-file flake.lock

    let members = [app shared]
    {workspace: {members: $members, resolver: "3"}, profile: {dev: {panic: abort}, release: {panic: abort}}} | save Cargo.toml
    for name in $members {
        mkdir $"($name)/src"
        {package: {name: $name, version: "0.1.0", edition: "2024"}} | save $"($name)/Cargo.toml"
    }
    '[features]
build = []
' | save -a shared/Cargo.toml
    'pub fn modes() -> (bool, bool) { (cfg!(panic = "abort"), cfg!(feature = "build")) }' | save shared/src/lib.rs
    '[dependencies]
renamed = { package = "shared", path = "../shared" }

[build-dependencies]
renamed = { package = "shared", path = "../shared", features = ["build"] }
' | save -a app/Cargo.toml
    'fn main() { assert_eq!(renamed::modes(), (false, true)); }' | save app/build.rs
    'pub fn check(abort: bool) {
    assert_eq!(cfg!(panic = "abort"), abort);
    assert_eq!(renamed::modes(), (abort, false));
}' | save app/src/lib.rs
    'fn main() { app::check(true); }' | save app/src/main.rs
    project relock
}

def test [tmp: path, compare: path] {
    let project = $"path:($env.PWD)"
    let before = units rebuilds $project ($tmp | path join before)
    mkdir app/tests
    '#[test]
fn binary() {
    app::check(false);
    let status = std::process::Command::new(env!("CARGO_BIN_EXE_app")).status().unwrap();
    assert!(status.success());
}' | save app/tests/run.rs
    project relock
    let after = units rebuilds $project ($tmp | path join after)
    assert ("shared lib" in $after.release and "shared lib abort" not-in $after.release)
    for profile in [test perf] {
        let old = $before | get $profile
        let new = $after | get $profile
        assert equal $old."shared lib" $new."shared lib"
        assert equal $old."shared lib host" $new."shared lib host"
        assert ("shared lib abort" not-in $old and "shared lib abort" in $new)
    }
    let commands = units compare $project $compare --members [app shared]
    assert $commands.ok $commands.report
    print $commands.report
    nix build --no-link $"($project)#checks.x86_64-linux.test-app"
}

def main [--dynamic] {
    let root = $env.FILE_PWD | path dirname
    cargo build --quiet --manifest-path ($root | path join Cargo.toml) --package baseline-compare
    let tmp = mktemp -d
    try {
        let baseline = with-env {TMPDIR: $tmp} { project snapshot $root }
        mkdir ($tmp | path join workspace)
        do {
            cd ($tmp | path join workspace)
            $env.NIX_CONFIG = ($env.NIX_CONFIG? | default '') + "\nallow-import-from-derivation = false"
            fixture $baseline --dynamic=$dynamic
            test $tmp ($root | path join target debug baseline-compare)
        }
    } finally {
        rm -rf $tmp
    }
}
