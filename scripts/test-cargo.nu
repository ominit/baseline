#!/usr/bin/env nu

use std assert
use project.nu
use units.nu

def fixture [] {
    'include!(concat!(env!("CARGO_MANIFEST_DIR"), "/src/included.rs"));
' | save -a crates/crate-0000/src/lib.rs
    'pub fn check_source_path() {
    assert_eq!(file!(), concat!(env!("CARGO_MANIFEST_DIR"), "/src/included.rs"));
}
' | save crates/crate-0000/src/included.rs
    let bin = "crates/crate-0000/src/bin/crate-0000-b0.rs"
    open --raw $bin | str replace "fn main() {" "fn main() {\n    crate_0000::check_source_path();" | save -f $bin
    open --raw flake.nix | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.tests.crate-0001.env = { CHOICE = "runner"; EMPTY = ""; FORCED = "runner"; RUST_BACKTRACE = "full"; };' | str replace 'cargo test --workspace' 'CHOICE=runner EMPTY= FORCED=runner RUST_BACKTRACE=full cargo test --workspace' | save -f flake.nix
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
    let exe = env!("CARGO_BIN_EXE_crate-0001-b1");
    assert_eq!(std::env::var("CARGO_BIN_EXE_crate-0001-b1").unwrap(), exe);
    assert!(std::path::Path::new(exe).ends_with("crate-0001-b1"));
    assert!(std::process::Command::new(exe).output().unwrap().status.success());
    assert_eq!(std::env::var("RUST_BACKTRACE").unwrap(), "full");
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
    std::env::var("NUM_JOBS").unwrap().parse::<usize>().unwrap();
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
    let missing = $tmp | path join missing-compiler
    with-env {CARGO_HOME: $home RUSTC: $missing RUSTC_WRAPPER: $missing RUSTC_WORKSPACE_WRAPPER: $missing} {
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

def invalid-settings [] {
    let flake = open --raw flake.nix
    let reject = {|setting expected args|
        $flake | str replace 'packages = crates;' $"packages = crates; baseline.($setting);" | save -f flake.nix
        let result = nix eval ...$args | complete
        assert ($result.exit_code != 0 and ($result.stderr | str contains $expected)) $"($setting): ($result.stderr)"
    }
    try {
        let checks = [--json .#checks.x86_64-linux --apply builtins.attrNames]
        for option in ['env.PROBE = "yes"' 'inputs = []' 'fuzz = false' 'vm = true' 'perf = true'] {
            do $reject $"rust.tests.missing.($option)" 'baseline.rust.tests.missing' $checks
        }
        do $reject 'rust.crates.missing.env.PROBE = "yes"' 'baseline.rust.crates.missing is set, but Cargo.lock' $checks
        do $reject 'rust.crates.crate-0000.patch = "true"' 'baseline.rust.crates.crate-0000.patch targets a local package' $checks
        let conflict = 'rust.crates = {
          crate-0000.env.PROBE = "first";
          crate-0001.env.PROBE = "second";
        }'
        for target in [devShells.x86_64-linux.default checks.x86_64-linux.clippy checks.x86_64-linux.doc] {
            do $reject $conflict 'conflicting values for PROBE in crate-0000 and crate-0001' [$".#($target).drvPath"]
        }
        let same = $conflict | str replace 'second' 'first'
        $flake | str replace 'packages = crates;' $"packages = crates; baseline.($same);" | save -f flake.nix
        assert ((nix develop -c printenv PROBE | str trim) == "first")
        let drv = [.#checks.x86_64-linux.test-crate-0001.drvPath]
        for key in [CARGO_MANIFEST_DIR CARGO_MANIFEST_PATH] {
            do $reject $"rust.tests.crate-0001.env.($key) = \"test\"" $"baseline.rust.tests.crate-0001.env.($key) is set by the test runner" $drv
        }
        do $reject 'rust.tests.crate-0001.env."BAD=KEY" = "test"' 'invalid environment variable name "BAD=KEY"' $drv
        do $reject 'rust.crates.crate-0001.env."" = "test"' 'invalid environment variable name ""' $drv
        do $reject 'devShell.env."BAD=KEY" = "test"' 'baseline.devShell.env has an invalid' [.#devShells.x86_64-linux.default.drvPath]
    } finally {
        $flake | save -f flake.nix
    }
}

def included-config [config: path] {
    let original = open --raw $config
    try {
        '[profile.release]
opt-level = 1' | save .cargo/extra.toml
        "include = [\"extra.toml\"]\n" + $original | save -f $config
        let result = nix eval --raw .#crate-0000.drvPath | complete
        assert ($result.exit_code != 0 and ($result.stderr | str contains $"($config) uses include")) $result.stderr
    } finally {
        rm .cargo/extra.toml
        $original | save -f $config
    }
}

def doctest-paths [plan: closure, before: record] {
    "\nconst _: u32 = 1;\n" | save -a crates/crate-0001/src/bin/crate-0001-b1.rs
    let edited = do $plan
    assert ($before.test."crate-0001 build-script run" != $edited.test."crate-0001 build-script run")
    assert ($before.test."crate-0001 lib doctest" != $edited.test."crate-0001 lib doctest")
    assert ($before.test."crate-0000 lib doctest" == $edited.test."crate-0000 lib doctest")

    let script = 'crates/crate-0001/build.rs'
    open --raw $script | str replace 'fn main() {' 'fn main() {
    println!("cargo::rustc-link-search=native=/shared");
    println!("cargo::rustc-link-search=native={}/local", std::env::var("OUT_DIR").unwrap());' | save -f $script
    let changed = do $plan | get test
    let doc = $changed."crate-0000 lib doctest"
    assert ($doc != $edited.test."crate-0000 lib doctest")
    let out = nix build --no-link --print-out-paths $"($doc)^out" | str trim
    let run = nix build --no-link --print-out-paths $"($changed."crate-0001 build-script run")^out" | str trim
    for cores in [1 2] {
        nix build --no-link --rebuild --cores $cores $"($changed."crate-0001 build-script run")^out"
    }
    let local = open ($run | path join nix-support baseline-unit.json) | get outDir | path join local
    let log = open --raw ($out | path join nix-support baseline-log)
    assert ($log | split row " rustdoc " | first | str contains $local) $log
    assert ($log | str contains "-L 'native=/shared'") $log
    assert ($log | str contains $"-L 'native=($local)'") $log
}

def isolated-tests [tmp: path] {
    mv .cargo/config .cargo/config.toml
    let members = [app plugin opt-out]
    open Cargo.toml | update workspace.members { append $members } | save -f Cargo.toml
    for name in $members {
        mkdir $"($name)/src"
        {package: {name: $name, version: "0.1.0", edition: "2024"}, lints: {workspace: true}} | save $"($name)/Cargo.toml"
        let src = if $name == "app" { "main.rs" } else { "lib.rs" }
        '#[test]
fn own_manifest() {
    assert_eq!(std::fs::read_to_string("Cargo.toml").unwrap(), include_str!("../Cargo.toml"));
}
' | save ($name | path join src $src)
    }
    'fn main() {}' | save -a app/src/main.rs
    "\n[lib]\ncrate-type = [\"cdylib\"]\n" | save -a plugin/Cargo.toml
    "\n[lib]\ndoctest = false\n" | save -a opt-out/Cargo.toml
    'fn main() { panic!("unrelated build script"); }' | save -f crates/crate-0001/build.rs
    project relock
    let packages = $members | each { $"--package=($in)" }
    RUSTC_BOOTSTRAP=1 cargo test --offline --target-dir ($tmp | path join target) ...$packages
    let checks = $members | each { $".#checks.x86_64-linux.test-($in)" }
    nix build --no-link ...$checks
}

def implicit-member [--dynamic] {
    open Cargo.toml | update workspace.members { where $it != "crates/crate-0000" } | save -f Cargo.toml
    open --raw flake.nix | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.tests.crate-0000.env.PROBE = "implicit";' | save -f flake.nix
    '
#[test]
fn configured_member() {
    assert_eq!(std::env::var("PROBE").unwrap(), "implicit");
}
' | save -a crates/crate-0000/src/lib.rs
    project relock
    nix build --no-link .#checks.x86_64-linux.test-crate-0000
    open --raw flake.nix | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.tests.crate-0000.perf = true;' | save -f flake.nix
    if not $dynamic { project write-lock }
    nix build --no-link .#checks.x86_64-linux.test-crate-0000.perf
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
            invalid-settings
            included-config (if $dynamic { ".cargo/config" } else { ".cargo/config.toml" })
            let checks = [cargo-test release-outputs test-crate-0001 clippy doc] | each { $".#checks.x86_64-linux.($in)" }
            nix build --no-link ...$checks
            let plan = {|| units rebuilds $"path:($dir)" ($tmp | path join graph) --bundles }
            let graph = do $plan
            assert (($graph.bundles | columns | length) == (if $dynamic { 8 } else { 0 }))
            let before = $graph.release
            "changed" | save -f README.md
            let changed = do $plan
            let after = $changed.release
            assert (($before | get "crate-0001 lib") != ($after | get "crate-0001 lib"))
            assert (($before | get "crate-0000 lib") == ($after | get "crate-0000 lib"))
            if $dynamic { doctest-paths $plan $changed }
            implicit-member --dynamic=$dynamic
            if $dynamic { isolated-tests $tmp }
        }
    } finally {
        rm -rf $tmp
    }
}
