#!/usr/bin/env nu

use std assert
use project.nu
use units.nu

def fixture [] {
    open --raw flake.nix | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.tests.crate-0001.env = { CHOICE = "runner"; EMPTY = ""; FORCED = "runner"; };' | str replace 'cargo test --workspace' 'CHOICE=runner EMPTY= FORCED=runner cargo test --workspace' | save -f flake.nix
    open --raw Cargo.toml | str replace '[workspace.package]' '[workspace.package]
readme = "README.md"
license-file = "terms.txt"' | save -f Cargo.toml
    let member = 'crates/crate-0001/Cargo.toml'
    open --raw $member | str replace '[package]' '[package]
readme.workspace = true
license-file.workspace = true' | save -f $member
    'hello' | save README.md
    'terms' | save terms.txt
    '
[env]
CHOICE = "default"
EMPTY = "default"
FALLBACK = "a $literal value"
FORCED = { value = "forced", force = true }' | save -a .cargo/config.toml
    mkdir crates/crate-0001/tests
    '#[test]
fn cargo_environment() {
    let exe = std::path::Path::new(env!("CARGO_BIN_EXE_crate-0001-b1"));
    assert!(exe.ends_with("crate-0001-b1"));
    assert!(std::process::Command::new(exe).output().unwrap().status.success());
    assert_eq!(std::env::var("CHOICE").unwrap(), "runner");
    assert_eq!(std::env::var("EMPTY").unwrap(), "");
    assert_eq!(std::env::var("FALLBACK").unwrap(), "a $literal value");
    assert_eq!(std::env::var("FORCED").unwrap(), "forced");
    assert_eq!(include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/", env!("CARGO_PKG_README"))), "hello");
    assert_eq!(include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/", env!("CARGO_PKG_LICENSE_FILE"))), "terms");
    let member = std::path::PathBuf::from(std::env::var_os("CARGO_MANIFEST_DIR").unwrap());
    assert_eq!(member, std::env::current_dir().unwrap());
    assert_eq!(member.join("Cargo.toml"), std::path::PathBuf::from(std::env::var_os("CARGO_MANIFEST_PATH").unwrap()));
    for (key, expected) in [("CARGO_PKG_README", "hello"), ("CARGO_PKG_LICENSE_FILE", "terms")] {
        let path = member.join(std::env::var_os(key).unwrap());
        assert_eq!(std::fs::read_to_string(path).unwrap(), expected);
    }
    std::fs::write(member.join("scratch"), "ok").unwrap();
}
' | save crates/crate-0001/tests/environment.rs
    'fn main() {
    let rustc = std::process::Command::new("rustc").args(["--print", "target-libdir"]).output().unwrap();
    let dirs = std::env::var_os("LD_LIBRARY_PATH").unwrap();
    let lib = String::from_utf8(rustc.stdout).unwrap();
    assert!(std::env::split_paths(&dirs).any(|dir| dir == std::path::Path::new(lib.trim())));
}
' | save crates/crate-0001/build.rs
}

def home [tmp: path] {
    let expected = open --raw baseline.lock
    let home = $tmp | path join cargo-home
    mkdir $home
    'include = ["build.toml"]
[net]
offline = true' | save ($home | path join config)
    '[profile.release]
opt-level = 1
[profile.test]
debug = false' | save ($home | path join build.toml)
    with-env {CARGO_HOME: $home} {
        project write-lock
        assert ((open --raw baseline.lock) == $expected)
        let config = open --raw .cargo/config.toml
        "\n[profile.test]\nopt-level = 2\n" | save -a .cargo/config.toml
        project write-lock
        let profiles = open --raw baseline.lock | from json | get profiles | transpose key value
        assert (($profiles | where key starts-with "test-" | get value.opt_level) | any { $in == "2" })
        $config | save -f .cargo/config.toml
        project write-lock
        assert ((open --raw baseline.lock) == $expected)
    }
}

def invalid-test-settings [] {
    let flake = open --raw flake.nix
    try {
        for option in ['env.PROBE = "yes"' 'inputs = []' 'fuzz = false' 'vm = true' 'perf = true'] {
            $flake | str replace 'packages = crates;' $"packages = crates; baseline.rust.tests.missing.($option);" | save -f flake.nix
            let result = nix eval --json .#checks.x86_64-linux --apply builtins.attrNames | complete
            assert ($result.exit_code != 0 and ($result.stderr | str contains 'baseline.rust.tests.missing')) $result.stderr
        }
    } finally {
        $flake | save -f flake.nix
    }
}

def main [--dynamic] {
    let root = $env.FILE_PWD | path dirname
    let baseline = project snapshot $root
    cargo build --release --quiet --manifest-path ($root | path join Cargo.toml) --package baseline-gen
    let tmp = mktemp -d
    try {
        let dir = $tmp | path join workspace
        project generate ($root | path join target release) $baseline $dir 0 4 --dynamic=$dynamic
        do {
            cd $dir
            fixture
            if $dynamic { mv .cargo/config.toml .cargo/config }
            project relock
            if not $dynamic { home $tmp }
            invalid-test-settings
            let checks = [cargo-test test-crate-0001 clippy doc] | each { $".#checks.x86_64-linux.($in)" }
            nix build --no-link ...$checks
            let plan = {|| units rebuilds $"path:($dir)" ($tmp | path join graph) --bundles }
            let graph = do $plan
            assert (($graph.bundles | columns | length) == (if $dynamic { 8 } else { 0 }))
            let before = $graph.release
            "changed" | save -f README.md
            let after = do $plan | get release
            assert (($before | get "crate-0001 lib") != ($after | get "crate-0001 lib"))
            assert (($before | get "crate-0000 lib") == ($after | get "crate-0000 lib"))
        }
    } finally {
        rm -rf $tmp
    }
}