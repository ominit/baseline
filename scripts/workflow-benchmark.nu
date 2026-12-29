#!/usr/bin/env nu

use cache-benchmark.nu
use perf.nu
use project.nu

def workflows [] {
    let edits = cache-benchmark edits
    let check = 'path:.#checks.x86_64-linux.test-crate-0000'
    {
        "warm package": {target: $edits."leaf API".target}
        "warm check": {target: $check}
        "test then check": ($edits."test only" | update target $check)
    } | merge ($edits | rename --column {"test only": "test then pkg"})
}

def sample [dir: path, case: record] {
    cd $dir
    let result = cache-benchmark measure $case
    {
        wall: $result.stats.wall
        builds: ($result.times | columns | length)
        compiles: $result.stats.compilations
    }
}

def seconds [time: duration] {
    $time / 1sec | into string --decimals 3
}

def compare [dirs: record, case: record, runs: int] {
    let pairs = 1..$runs | each {|run|
        let order = if $run mod 2 == 1 { [before after] } else { [after before] }
        $order | each {|side| [$side (sample ($dirs | get $side) $case)] } | into record
    }
    let before = perf medians $pairs.before
    let after = perf medians $pairs.after
    let deltas = $pairs | each { $in.after.wall - $in.before.wall }
    {
        "before s": (seconds $before.wall)
        "after s": (seconds $after.wall)
        "delta s": (seconds ($deltas | math median))
        wins: ($deltas | where { $in < 0sec } | length)
        builds: ([$before.builds $after.builds] | into string | str join '/')
        compiles: ([$before.compiles $after.compiles] | into string | str join '/')
    }
}

def main [--before: string, --after: string, --runs: int = 4, --dynamic] {
    if $before == null { error make {msg: "Pass --before with a baseline flake reference."} }
    if $runs < 1 { error make {msg: "--runs must be positive"} }
    let root = $env.FILE_PWD | path dirname
    let revisions = {before: (project snapshot $before) after: (project snapshot ($after | default $root))}
    cargo build --release --quiet --manifest-path ($root | path join Cargo.toml) --package baseline-gen
    let tmp = mktemp -d
    try {
        let cases = workflows
        let targets = $cases | values | get target | uniq
        let dirs = $revisions | items {|side, baseline|
            print $"($side): ($baseline)"
            let dir = $tmp | path join $side
            project generate ($root | path join target release) $baseline $dir 0 10 --dynamic=$dynamic
            cd $dir
            nix build --option allow-import-from-derivation false --no-link ...$targets
            [$side $dir]
        } | into record
        let planner = if $dynamic { "dynamic" } else { "locked" }
        print $"Seed 0, 10 crates, ($planner) planner. Pairs per workflow: ($runs)."
        print "Medians. Delta is paired after minus before. Wins count pairs where after was faster."
        print "Nix builds and Rust compilations are before/after."
        let report = $cases | items {|name, case| {workflow: $name} | merge (compare $dirs $case $runs) }
        $report | table --index false
    } finally {
        rm -rf $tmp
    }
}
