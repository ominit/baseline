#!/usr/bin/env nu

use std assert
use project.nu
use units.nu

const work = 'use std::hint::black_box;

fn spin(rounds: u64) {
    assert_ne!((0..rounds).fold(1u64, |sum, value| black_box(sum.wrapping_mul(31) ^ value)), 0);
}

#[test]
fn steady() {
    assert!(!cfg!(debug_assertions));
    spin(20_000_000);
}

#[test]
fn changing() {
    spin(ROUNDS);
    assert_eq!(black_box(vec![1u8; BYTES]).iter().map(|byte| u64::from(*byte)).sum::<u64>(), BYTES as u64);
}

#[test]
#[ignore]
fn ignored() {
    panic!();
}
'

def commit [message: string] {
    git add --all
    git -c user.name=test -c user.email=test@example.com commit --quiet --message $message
}

def add-crate [] {
    mkdir crates/speed/src crates/speed/tests
    '[package]
name = "speed"
version = "0.1.0"
edition = "2024"

[dependencies]
crate-0000 = { path = "../crate-0000" }
' | save crates/speed/Cargo.toml
    '' | save crates/speed/src/lib.rs
    let manifest = open Cargo.toml
    $manifest | update workspace.members { append 'crates/speed' } | to toml | save -f Cargo.toml
    project relock
}

def write-tests [rounds: int, bytes: int, extra: string = ""] {
    $work + $"const ROUNDS: u64 = ($rounds);\nconst BYTES: usize = ($bytes);\n($extra)" | save -f crates/speed/tests/speed.rs
}

def --wrapped perf [...args: string]: nothing -> record {
    let result = nix run .#perf -- ...$args | complete
    print $result.stdout
    $result
}

def test [compare: path, --dynamic] {
    git init --quiet
    commit 'Without performance tests'
    let plain = git rev-parse HEAD | str trim

    add-crate
    write-tests 60_000_000 40_000_000
    open --raw flake.nix | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.tests.speed.perf = true;' | save -f flake.nix
    if not $dynamic {
        git add --all
        let stale = nix eval .#checks.x86_64-linux.test-speed.drvPath | complete
        assert ($stale.stderr | str contains 'no plan for the performance tests') $stale.stderr
        nix fmt -- --quiet
        let lock = open --raw baseline.lock | from json
        assert ($lock.perf.roots | all { $in starts-with 'speed ' }) ($lock.perf.roots | to nuon)
    }
    commit 'Add performance tests'
    let units = units compare $"path:($env.PWD)" $compare
    assert $units.ok $units.report
    nix build --no-link .#checks.x86_64-linux.test-speed

    let result = perf
    assert ($result.exit_code == 2 and ($result.stderr | str contains 'Pass --against')) $result.stderr
    let result = perf --against missing
    assert ($result.exit_code == 2 and ($result.stderr | str contains "no revision 'missing'")) $result.stderr
    let result = perf --against $plain
    assert ($result.exit_code == 1 and ($result.stderr | str contains "isn't a performance test crate")) $result.stderr
    let result = perf --against HEAD
    assert ($result.exit_code == 0 and ($result.stdout | str contains 'unchanged')) $result.stderr
    let result = perf --against HEAD absent
    assert ($result.exit_code == 2 and ($result.stderr | str contains "No performance test has 'absent'")) $result.stderr

    write-tests 20_000_000 10_000_000 "#[test]\nfn added() {}\n"
    let result = perf --against HEAD
    assert ($result.exit_code == 0) $result.stderr
    let lines = $result.stdout | lines
    let changing = $lines | where { $in starts-with '  changing' } | first
    assert (($changing | str contains 'faster') and ($changing | str contains 'less')) $changing
    let steady = $lines | where { $in starts-with '  steady' } | first
    assert ($steady | str contains 'memory') $steady
    assert ("  added isn't in HEAD, not compared" in $lines) $result.stdout
    assert (not ($result.stdout | str contains 'ignored')) $result.stdout
    commit 'Speed up'

    write-tests 60_000_000 40_000_000
    let result = perf --against HEAD changing
    let changing = $result.stdout | lines | where { $in starts-with '  changing' } | first
    assert (($changing | str contains 'slower') and ($changing | str contains 'more')) $changing
    assert (not ($result.stdout | str contains 'steady')) $result.stdout

    write-tests 60_000_000 40_000_000 "#[test]\nfn added() { panic!(\"broken test\"); }\n"
    let result = perf --against HEAD added
    assert ($result.exit_code == 1 and ($result.stderr | str contains 'broken test')) $result.stderr
}

# Adds performance tests to a generated workspace and checks what `nix run
# .#perf` says about changes to them. Run it from `nix develop`.
def main [--dynamic] {
    let root = $env.FILE_PWD | path dirname
    let baseline = project snapshot $root
    cargo build --release --quiet --manifest-path ($root | path join Cargo.toml) --package baseline-gen --package baseline-compare
    let bin = $root | path join target release
    let tmp = mktemp -d
    try {
        let dir = $tmp | path join workspace
        project generate $bin $baseline $dir 0 2 --dynamic=$dynamic
        do {
            cd $dir
            test ($bin | path join baseline-compare) --dynamic=$dynamic
        }
    } finally {
        rm -rf $tmp
    }
}
