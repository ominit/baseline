#!/usr/bin/env nu

use std assert
use project.nu
use units.nu

const library = path self ../crates/baseline-perf/src

const work = 'use std::hint::black_box;
use std::thread;
use std::time::Duration;

use baseline_perf::section;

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
    const BYTES: usize = if NEW { 10_000_000 } else { 40_000_000 };
    spin(if NEW { 20_000_000 } else { 60_000_000 });
    assert_eq!(black_box(vec![1u8; BYTES]).iter().map(|byte| u64::from(*byte)).sum::<u64>(), BYTES as u64);
}

#[test]
fn setup() {
    if NEW {
        thread::sleep(Duration::from_millis(60));
        black_box(vec![1u8; 20_000_000]);
    }
    section(|| thread::sleep(Duration::from_millis(15)));
}

#[test]
fn workers() {
    let work = || thread::spawn(|| spin(12_000_000)).join().unwrap();
    section(work);
    if NEW {
        section(work);
    }
}

#[test]
fn one_side() {
    let work = || thread::sleep(Duration::from_millis(10));
    if NEW {
        thread::sleep(Duration::from_millis(50));
        section(work);
    } else {
        work();
    }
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
    mkdir crates/speed/src crates/speed/tests crates/baseline-perf
    cp -r $library crates/baseline-perf/src
    '[package]
name = "baseline-perf"
version = "0.1.0"
edition = "2024"
' | save crates/baseline-perf/Cargo.toml
    '[package]
name = "speed"
version = "0.1.0"
edition = "2024"

[dependencies]
crate-0000 = { path = "../crate-0000" }

[dev-dependencies]
baseline-perf = { path = "../baseline-perf" }
' | save crates/speed/Cargo.toml
    '' | save crates/speed/src/lib.rs
    let manifest = open Cargo.toml
    $manifest | update workspace.members { append [crates/speed crates/baseline-perf] } | to toml | save -f Cargo.toml
}

def write-tests [--new, --broken] {
    let added = if $broken {
        '#[test] fn added() { section(|| panic!("broken test")); }'
    } else if $new {
        '#[test] fn added() {}'
    } else { "" }
    $work + $"const NEW: bool = ($new);\n($added)\n" | save -f crates/speed/tests/speed.rs
}

def --wrapped perf [...args: string]: nothing -> record {
    let result = nix run .#perf -- ...$args | complete
    print $result.stdout
    $result
}

def results [output: string, name: string]: nothing -> string {
    let block = $output | lines | skip until { $in starts-with $"  ($name) " }
    $block | first | append ($block | skip 1 | take while { $in starts-with "    " }) | str join "\n"
}

def test [compare: path, --dynamic] {
    git init --quiet
    commit 'Without performance tests'
    let plain = git rev-parse HEAD | str trim

    add-crate
    write-tests
    project relock
    open --raw flake.nix | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.tests.speed.perf = true;' | save -f flake.nix
    if not $dynamic {
        git add --all
        let stale = nix eval .#checks.x86_64-linux.test-speed.drvPath | complete
        assert ($stale.stderr | str contains 'baseline.lock is out of date (performance tests)') $stale.stderr
        nix fmt -- --quiet
        let lock = open --raw baseline.lock | from json
        assert ($lock.perf.roots | all { $in starts-with 'speed ' }) ($lock.perf.roots | to nuon)
    }
    commit 'Add performance tests'
    let units = units compare $"path:($env.PWD)" $compare
    assert $units.ok $units.report
    nix build --no-link .#checks.x86_64-linux.test-speed
    let binaries = nix build --no-link --print-out-paths .#checks.x86_64-linux.test-speed.perf | str trim
    let file = open ($binaries | path join tests.json) | transpose file target | where target.kind == test | first | get file
    let test = $binaries | path join tests $file
    for case in [[protocol update]; [0 'baseline flake'] [999 'baseline-perf crate']] {
        let result = with-env {BASELINE_PERF_PROTOCOL: $case.protocol} { ^$test --exact setup | complete }
        assert ($result.exit_code != 0 and ($result.stdout | str contains $"Update the ($case.update)")) $result.stdout
    }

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

    write-tests --new
    let result = perf --against HEAD
    assert ($result.exit_code == 0) $result.stderr
    let lines = $result.stdout | lines
    let changing = results $result.stdout changing
    assert ($changing =~ 'wall time.*faster' and $changing =~ 'memory.*less') $changing
    let steady = results $result.stdout steady
    assert ($steady =~ 'whole test' and $steady =~ 'CPU time' and $steady =~ 'memory') $steady

    let setup = results $result.stdout setup
    assert ($setup =~ 'setup \(sections\)' and $setup =~ 'wall time.*no clear change') $setup
    assert ($setup =~ 'memory.*more') $setup
    let workers = results $result.stdout workers
    assert ($workers =~ 'wall time.*slower' and $workers =~ 'CPU time.*more') $workers
    assert ($workers =~ 'CPU time +[0-9.]+ ms') $workers
    if $result.stderr !~ 'Omitting instructions' {
        assert ($workers =~ 'instructions.*more') $workers
        let counts = $workers | parse -r 'instructions +(.+?) -> (.+?) ' | first | values | str replace -ar '\D' '' | into int
        let ratio = $counts.1 / $counts.0
        assert ($counts.0 > 12_000_000 and $ratio > 1.9 and $ratio < 2.1) $workers
    }
    let one_side = results $result.stdout one_side
    assert ($one_side =~ 'whole test, only one revision used sections' and $one_side =~ 'wall time.*slower') $one_side
    assert ($result.stderr !~ 'Events (enabled|disabled)') $result.stderr
    assert ("  added isn't in HEAD, not compared" in $lines) $result.stdout
    assert (not ($result.stdout | str contains 'ignored')) $result.stdout
    commit 'Speed up'

    write-tests
    let result = perf --against HEAD changing
    let changing = results $result.stdout changing
    assert ($changing =~ 'wall time.*slower' and $changing =~ 'memory.*more') $changing
    assert (not ($result.stdout | str contains 'steady')) $result.stdout

    write-tests --broken
    let result = perf --against HEAD added
    assert ($result.exit_code == 1 and ($result.stderr | str contains 'broken test')) $result.stderr
    assert ($result.stderr !~ 'Events (enabled|disabled)') $result.stderr
    assert ($result.stderr | str contains 'added failed in the working copy') $result.stderr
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
