#!/usr/bin/env nu

use std/assert
use test-perf-profile.nu
use project.nu
use units.nu

const library = path self ../crates/baseline-perf/src

const work = path self test-perf/speed.rs

const timer_source = path self ../modules/rust/lib/time-test.c

const child_source = path self test-perf/child.c
const fixtures = path self test-perf

def commit [message: string] {
    git add --all
    git -c user.name=test -c user.email=test@example.com commit --quiet --message $message
}

def add-crate [] {
    mkdir crates/speed/src crates/speed/tests crates/baseline-perf/tests
    cp -r $library crates/baseline-perf/src
    '[package]
name = "baseline-perf"
version = "0.1.0"
edition = "2024"
' | save crates/baseline-perf/Cargo.toml
    '#[test] fn steady() {}
#[test] fn steady_more() {}' | save crates/baseline-perf/tests/local.rs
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
    '#[test] fn steady() {}' | save crates/speed/tests/other.rs
    let manifest = open Cargo.toml
    $manifest | update workspace.members { append [crates/speed crates/baseline-perf] }
    | upsert profile.release.strip true | to toml | save -f Cargo.toml
}

def write-tests [--new, --broken] {
    let added = if $broken {
        '#[test] fn added() { section(|| panic!("broken test")); }'
    } else if $new {
        '#[test] fn added() {}'
    } else { "" }
    let extra = if $new or $broken {
        '#[test]
fn added_inconsistent() {
    if NEW || std::fs::File::create_new(std::env::var_os("MARKER").unwrap()).is_ok() {
        section(|| spin(500_000));
    }
}

#[test]
fn added_later() { spin(500_000); }'
    } else { "" }
    (open --raw $work) + $"const NEW: bool = ($new);\n($added)\n($extra)\n" | save -f crates/speed/tests/speed.rs
}

def --wrapped perf [...args: string]: nothing -> record {
    let result = baseline perf ...$args | complete
    print $result.stdout
    $result
}

def results [output: string, name: string]: nothing -> string {
    let block = $output | lines | skip until { $in starts-with $"  test:speed::($name) " }
    $block | first | append ($block | skip 1 | take while { $in starts-with "    " }) | str join "\n"
}

def child-cpu-time [] {
    let dir = mktemp -d
    try {
        let timer = $dir | path join time-test
        cc -O2 -Wall -Werror $timer_source -o $timer
        let child = $dir | path join child
        cc -O2 -Wall -Werror $child_source -o $child
        let times = [reaped unreaped] | each {|name|
            ^$timer duration_time,task-clock-ns $child $name | parse -r '(?<ns>\d+) task-clock-ns' | get 0.ns | into int
        }
        assert ($times | all { $in > 45_000_000 }) $"CPU time for reaped and unreaped children: ($times)"
    } finally {
        rm -rf $dir
    }
}

def sections [test: path] {
    let dir = mktemp -d
    let control = $dir | path join control
    let ack = $dir | path join ack
    try {
        "ack\n\u{0}ack\n" | save $ack
        '' | save -f $control
        let nested = with-env {BASELINE_PERF_PROTOCOL: 1 BASELINE_PERF_CONTROL: $control BASELINE_PERF_ACK: $ack} {
            ^$test --include-ignored --exact nested | complete
        }
        assert ($nested.exit_code != 0 and ($nested.stdout | str contains "must not overlap")) $nested.stdout
        for name in [setup cancelled panicked] {
            '' | save -f $control
            let result = with-env {BASELINE_PERF_PROTOCOL: 1 BASELINE_PERF_CONTROL: $control BASELINE_PERF_ACK: $ack} {
                ^$test --include-ignored --exact $name | complete
            }
            assert ($result.exit_code == 0) $result.stdout
            assert ((open --raw $control) == "enable\ndisable\n") $"unbalanced section: ($name)"
        }
        for reply in ["ack" "bad\n" "ack\n\u{0}ack!\n"] {
            $reply | save -f $ack
            let result = with-env {BASELINE_PERF_PROTOCOL: 1 BASELINE_PERF_CONTROL: $control BASELINE_PERF_ACK: $ack} {
                ^$test --exact setup | complete
            }
            assert ($result.exit_code != 0 and ($result.stdout | str contains "unexpected perf reply")) $result.stdout
        }
    } finally {
        rm -rf $dir
    }
}

def allocations [] {
    mkdir crates/speed/src/bin
    cp ($fixtures | path join alloc-child.rs) crates/speed/src/bin/alloc-child.rs
    cp ($fixtures | path join allocations.rs) crates/speed/tests/allocations.rs
    git add crates/speed
    project relock

    for name in [steady ignored missing] {
        let result = perf allocs $name
        assert ($result.exit_code == 2) $result.stderr
    }
    let whole = perf allocs allocation_whole
    assert ($whole.exit_code == 0 and $whole.stdout =~ 'whole test') $whole.stderr
    assert ($whole.stdout =~ '900,001 +1 +allocations::allocate') $whole.stdout

    let total = $whole.stdout | lines | get 1
    let rows = $whole.stdout | str replace -a "," "" | lines | skip 3
        | parse -r '^\s*(?<bytes>\d+)\s+(?<calls>\d+)\s+' | into int bytes calls
    assert equal $total $"($rows.calls | math sum | into string --group-digits) allocation calls, ($rows.bytes | math sum | into string --group-digits) requested bytes"

    let cancelled = perf allocs allocation_async
    assert ($cancelled.exit_code == 0) $cancelled.stderr
    assert ($cancelled.stdout =~ '1 allocation call, 4,096 requested bytes') $cancelled.stdout
    assert ($cancelled.stdout =~ '4,096 +1 +allocations::aligned') $cancelled.stdout
    let empty = perf allocs allocation_empty
    assert ($empty.exit_code == 0 and $empty.stdout =~ '0 allocation calls, 0 requested bytes') $empty.stderr
    let sections = perf allocs speed::test:allocations::allocation_sections
    assert ($sections.exit_code == 0) $sections.stderr
    assert ($sections.stdout =~ '3 allocation calls, 2,048 requested bytes') $sections.stdout
    assert ($sections.stdout =~ '1,024 +2 +allocations::allocate') $sections.stdout

    let workers = perf allocs allocation_workers
    assert ($workers.exit_code == 0) $workers.stderr
    assert ($workers.stdout =~ '409,600 +400 +allocations::allocate') $workers.stdout
    let child = perf allocs allocation_child --full-names
    assert ($child.exit_code == 0) $child.stderr
    assert ($child.stdout =~ '10 allocation calls, 20,480 requested bytes') $child.stdout
    assert ($child.stdout =~ '20,480 +10 +alloc_child::child_work \[alloc-child\]') $child.stdout
}

def profiles [] {
    let list = perf list steady
    assert ($list.exit_code == 0) $list.stderr
    let whole = "speed::test:speed::steady"
    assert (($list.stdout | lines | sort) == ["speed::test:other::steady" $whole])
    for args in [[steady] [ignored] [missing] [steady --runs 0] [workload --by-object --callers] [workload --by-object --full-names]] {
        let error = perf profile ...$args
        assert ($error.exit_code == 2) $error.stderr
    }
    for args in [[steady] [ignored] [missing] [workers --runs 0]] {
        let error = perf run ...$args
        assert ($error.exit_code == 2) $error.stderr
    }
    let objects = perf profile workload --by-object
    assert ($objects.exit_code == 0) $objects.stderr
    assert ($objects.stdout =~ '(?m)^ +[0-9.]+% +[0-9]+ +speed$') $objects.stdout
    let caller = perf profile workload --callers --full-names
    assert ($caller.exit_code == 0) $caller.stderr
    assert ($caller.stdout | str contains "speed::spin <- speed::parent") $caller.stdout
    let unchanged = perf profile workload --against HEAD
    assert ($unchanged.exit_code == 0 and ($unchanged.stdout | str contains "unchanged")) $unchanged.stderr
    for case in [[test mode]; [$whole "whole test"] [workers sections]] {
        let run = perf run $case.test --runs 2
        assert ($run.exit_code == 0) $run.stderr
        assert ($run.stdout | str contains $"($case.mode), 2 runs, medians")
        for metric in ["wall time" "CPU time" memory] {
            assert ($run.stdout | str contains $metric) $run.stdout
        }
        let result = perf profile $case.test --runs 2
        assert ($result.exit_code == 0) $result.stderr
        assert ($result.stdout | str contains $"($case.mode), 2 runs")
        assert ($result.stdout =~ '[1-9][0-9]* user-space CPU samples')
        assert ($result.stdout | str contains 'speed::spin') $result.stdout
    }
}

def revision [override: string] {
    let flake = open --raw flake.nix
    $flake | str replace 'outputs = inputs:' 'outputs = inputs: let original ='
    | str replace '  inputs = {' ('
    in { checks.x86_64-linux = original.checks.x86_64-linux // { ' + $override + ' }; };
  inputs = {')
    | save -f flake.nix
    commit $override
    $flake | save -f flake.nix
    git rev-parse HEAD | str trim
}

def test [compare: path, --dynamic] {
    git init --quiet
    commit 'Without performance tests'
    let plain = git rev-parse HEAD | str trim

    add-crate
    write-tests
    let flake = open --raw flake.nix | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.tests.speed.perf = true;'
    $flake | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.tests.baseline-perf.perf = true;
            checks.test-unrelated = throw "unrelated test unavailable";' | save -f flake.nix
    project relock
    'compile_error!("broken profile build");' | save -a crates/speed/tests/speed.rs
    commit 'Break the previous profile build'
    let broken_profile = git rev-parse HEAD | str trim
    let exact = "baseline-perf::test:local::steady"
    let run = perf run $exact --runs 1
    assert ($run.exit_code == 0 and ($run.stdout | str contains $exact)) $run.stderr
    let profile = perf profile $exact --against HEAD --callers
    assert ($profile.exit_code == 0 and ($profile.stdout | str contains "unchanged")) $profile.stderr
    let partial_id = perf run baseline-perf::test:local::stead
    assert ($partial_id.exit_code == 1 and ($partial_id.stderr | str contains "broken profile build")) $partial_id.stderr
    write-tests
    let partial = revision 'test-baseline-perf.perf = null;'
    let invalid = revision 'test-speed.perf = ./.;'
    let unsupported = revision 'test-speed.perf.callers = null;'
    let throwing = revision 'test-speed = throw "broken previous check";'
    commit 'Enable performance tests for both crates'
    let mixed = perf --against $partial
    assert ($mixed.exit_code == 0 and ($mixed.stdout | str contains "unchanged")) $mixed.stderr
    assert ($mixed.stderr | str contains "baseline-perf isn't a performance test crate") $mixed.stderr
    let both = perf --against HEAD
    assert ($both.exit_code == 0 and ($both.stdout | str contains "unchanged")) $both.stderr
    let ambiguous = perf run steady
    assert ($ambiguous.exit_code == 2 and ($ambiguous.stderr | str contains $exact) and ($ambiguous.stderr | str contains "speed::test:speed::steady")) $ambiguous.stderr

    $flake | save -f flake.nix
    if not $dynamic {
        git add --all
        let stale = nix eval .#checks.x86_64-linux.test-speed.drvPath | complete
        assert ($stale.stderr | str contains 'baseline.lock is out of date (performance tests)') $stale.stderr
        nix fmt -- --quiet
        let lock = open --raw baseline.lock | from json
        assert ($lock.perf.roots | all { $in starts-with 'speed ' }) ($lock.perf.roots | to nuon)
    }
    commit 'Keep performance tests only for speed'
    let units = units compare $"path:($env.PWD)" $compare
    assert $units.ok $units.report
    nix build --no-link .#checks.x86_64-linux.test-speed
    let binaries = nix build --no-link --print-out-paths .#checks.x86_64-linux.test-speed.perf | str trim
    let file = open ($binaries | path join tests.json) | transpose file target | where target.kind == test and target.name == speed | first | get file
    let test = $binaries | path join tests $file
    assert ((^readelf -SW $test) | str contains ".symtab")
    let package = nix build --no-link --print-out-paths .#packages.x86_64-linux.crate-0000 | str trim
    assert (not ((^readelf -SW ($package | path join bin crate-0000-b0)) | str contains ".symtab"))
    sections $test
    profiles
    for case in [[protocol update]; [0 'baseline flake'] [999 'baseline-perf crate']] {
        let result = with-env {BASELINE_PERF_PROTOCOL: $case.protocol} { ^$test --exact setup | complete }
        assert ($result.exit_code != 0 and ($result.stdout | str contains $"Update the ($case.update)")) $result.stdout
    }

    let result = perf
    assert ($result.exit_code == 2 and ($result.stderr | str contains 'Pass --against')) $result.stderr
    let result = perf --against missing
    assert ($result.exit_code == 2 and ($result.stderr | str contains "no revision 'missing'")) $result.stderr
    for rev in [$plain $invalid $unsupported] {
        let profile = perf profile workload --against $rev
        assert ($profile.exit_code == 2 and ($profile.stderr | str contains "isn't a performance test crate")) $profile.stderr
        assert ($profile.stderr !~ 'does not provide attribute|not a derivation') $profile.stderr
    }
    let callers = perf profile workload --against $unsupported --callers
    assert ($callers.exit_code == 2 and ($callers.stderr | str contains "No frame-pointer build")) $callers.stderr
    for args in [[] [profile workload]] {
        let failure = perf ...$args --against $throwing
        assert ($failure.exit_code == 1 and ($failure.stderr | str contains "broken previous check")) $failure.stderr
        assert ($failure.stderr !~ "isn't a performance test crate") $failure.stderr
    }
    let profile = perf profile workload --against $broken_profile
    assert ($profile.exit_code != 0 and $profile.exit_code != 2) $profile.stderr
    assert ($profile.stderr | str contains "broken profile build") $profile.stderr
    let result = perf --against $plain
    assert ($result.exit_code == 1 and ($result.stderr | str contains "isn't a performance test crate")) $result.stderr
    let result = perf --against HEAD
    assert ($result.exit_code == 0 and ($result.stdout | str contains 'unchanged')) $result.stderr

    write-tests --new
    for flags in [[] [--callers]] {
        let diff = perf profile workload --against HEAD --runs 2 ...$flags
        assert ($diff.exit_code == 0) $diff.stderr
        assert ($diff.stdout | str contains "Estimated self CPU, ms/run") $diff.stdout
        assert ($diff.stdout =~ '(?m)^ +0\.00 +[1-9][0-9]*\.\d+ +[1-9][0-9]*\.\d+ +speed::introduced_work') $diff.stdout
    }
    let missing = perf profile speed::test:speed::added --against HEAD
    assert ($missing.exit_code == 2 and ($missing.stderr | str contains "found 0")) $missing.stderr
    let result = perf --against HEAD^
    assert ($result.exit_code == 0) $result.stderr
    let lines = $result.stdout | lines
    let removed = $lines | where { $in ends-with 'is only in HEAD^, not compared' }
    assert ($removed == ['performance test crate baseline-perf is only in HEAD^, not compared']) $result.stdout
    assert ($result.stdout | str contains 'test:other::steady') $result.stdout
    let changing = results $result.stdout changing
    assert ($changing =~ 'wall time.*\(-' and $changing =~ 'memory.*\(-') $changing
    let steady = results $result.stdout steady
    assert ($steady =~ 'whole test' and $steady =~ 'CPU time' and $steady =~ 'memory') $steady

    let setup = results $result.stdout setup
    assert ($setup =~ 'setup \(sections\)') $setup
    let elapsed = $setup | parse -r 'wall time +[\d.]+ ms -> (?<new>[\d.]+) ms' | get 0.new | into float
    assert ($elapsed < 60) $setup
    assert ($setup =~ 'memory.*\(\+') $setup
    let workers = results $result.stdout workers
    assert ($workers =~ 'wall time.*\(\+' and $workers =~ 'CPU time.*\(\+') $workers
    assert ($workers =~ 'CPU time +[0-9.]+ ms') $workers
    if $result.stderr !~ 'Omitting instructions' {
        assert ($workers =~ 'instructions.*\(\+') $workers
        let counts = $workers | parse -r 'instructions +(.+?) -> (.+?) ' | first | values | str replace -a ',' '' | into float
        let ratio = $counts.1 / $counts.0
        assert ($counts.0 > 12_000_000 and $ratio > 1.9 and $ratio < 2.1) $workers
    }
    let one_side = results $result.stdout one_side
    assert ($one_side =~ 'whole test, only one revision used sections' and $one_side =~ 'wall time.*\(\+') $one_side
    assert ($result.stderr !~ 'Events (enabled|disabled)') $result.stderr
    assert ("  test:speed::added isn't in HEAD^, not compared" in $lines) $result.stdout
    assert (not ($result.stdout | str contains 'ignored')) $result.stdout
    commit 'Speed up'

    write-tests
    let result = perf --against HEAD test:other::steady
    assert ($result.exit_code == 0 and ($result.stdout | str contains 'test:other::steady')) $result.stderr
    assert (not ($result.stdout | str contains 'test:speed::steady')) $result.stdout
    let result = perf --against HEAD changing
    let changing = results $result.stdout changing
    assert ($changing =~ 'wall time.*\(\+' and $changing =~ 'memory.*\(\+') $changing
    assert (not ($result.stdout | str contains 'steady')) $result.stdout

    write-tests --broken
    let marker = $env.PWD | path dirname | path join marker
    open --raw flake.nix | str replace "packages = crates;" $"packages = crates; baseline.rust.tests.speed.env.MARKER = \"($marker)\";" | save -f flake.nix
    let broken = perf run speed::test:speed::added --runs 2
    assert ($broken.exit_code == 1 and ($broken.stderr | str contains "broken test")) $broken.stderr
    let failed = perf allocs speed::test:speed::added
    assert ($failed.exit_code == 1 and $failed.stderr =~ "broken test") $failed.stderr
    let profile = perf profile added_inconsistent
    assert ($profile.exit_code == 1 and ($profile.stderr | str contains "No section was measured")) $profile.stderr
    rm -f $marker
    let result = perf --against HEAD added
    assert ($result.exit_code == 1 and ($result.stderr | str contains 'broken test')) $result.stderr
    assert ($result.stderr !~ 'Events (enabled|disabled)') $result.stderr
    assert ($result.stderr | str contains 'added failed in the working copy') $result.stderr
    assert ($result.stderr | str contains 'test:speed::added_inconsistent failed in the working copy: no section measured on run 1') $result.stderr
    assert ($result.stdout | str contains 'test:speed::added_later (whole test)') $result.stdout
}

# Adds performance tests to a generated workspace and checks what `baseline perf`
# says about changes to them. Run it from `nix develop`.
def main [--dynamic] {
    test-perf-profile
    child-cpu-time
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
            allocations
        }
        let renamed = $tmp | path join "workspace %20"
        mv $dir $renamed
        do {
            cd $renamed
            let result = perf --against HEAD absent
            assert ($result.exit_code == 2 and ($result.stderr | str contains "No performance test has 'absent'")) $result.stderr
        }
    } finally {
        rm -rf $tmp
    }
}
