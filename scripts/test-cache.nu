#!/usr/bin/env nu

use std assert
use perf.nu
use project.nu
use units.nu

def affected [graph: record, member: any] {
    if $member == null { return [] }
    mut keys = $graph.units | columns | where { $in starts-with $"($member) " }
    loop {
        let previous = $keys
        $keys = $graph.units | columns | where {|key|
            $key in $previous or (($graph.units | get $key).deps? | default [] | any { $in in $previous })
        }
        if $keys == $previous { return $keys }
    }
}

def check [label: string, before: record, after: record, member?: string] {
    let graph = open --raw baseline.lock | from json
    let release = affected $graph.release $member
    let packages = $graph.release.roots | where { $in in $release } | each { split row ' ' | first } | uniq
    let expected = {release: $release test: (affected $graph.test $member) packages: $packages}
    for group in [release test packages] {
        let old = $before | get $group
        let new = $after | get $group
        let changed = $old | columns | append ($new | columns) | uniq | where {|key|
            ($old | get -o $key) != ($new | get -o $key)
        }
        let wanted = $expected | get $group | sort
        assert (($changed | sort) == $wanted) $"($label) ($group): expected ($wanted | to nuon), got ($changed | to nuon)"
    }
    print $"($label) passed. Changed units: release ($release | length), test ($expected.test | length). Packages: ($packages | length)."
}

def edited-paths [member: string] {
    let file = $"crates/($member)/src/lib.rs"
    let src = open --raw $file
    "\npub const CACHE_PROBE: usize = 1;\n" | save --append $file
    let paths = units paths $env.PWD
    $src | save -f $file
    $paths
}

def formatter [] {
    let expected = open --raw baseline.lock
    let flake = open --raw flake.lock
    nix fmt -- --formatters baseline-lock --quiet
    rm baseline.lock
    nix fmt -- --formatters baseline-lock --quiet
    assert (not ("baseline.lock" | path exists)) "treefmt cache was not warm"
    "\n" | save -a flake.lock
    nix fmt -- --formatters baseline-lock --quiet
    assert ((open --raw baseline.lock) == $expected) "flake.lock did not refresh baseline.lock"
    $flake | save -f flake.lock
    print 'cached formatter passed'
}

def test [baseline: path, tmp: path] {
    formatter
    let original = units paths $env.PWD
    let graph = open --raw baseline.lock | from json
    let leaf = affected $graph.release crate-0009
    assert (($leaf | is-not-empty) and ($leaf | all { $in starts-with "crate-0009 " })) "expected a leaf crate"
    assert ((affected $graph.release crate-0003 | each { split row " " | first } | uniq | length) > 2) "expected a shared dependency"
    for member in [crate-0009 crate-0003] {
        check $"edit ($member)" $original (edited-paths $member) $member
    }

    let manifest = 'crates/crate-0003/Cargo.toml'
    let src = open --raw $manifest
    $src | str replace 'version.workspace = true' 'version = "0.2.0"' | save -f $manifest
    project relock
    check 'dependency version' $original (units paths $env.PWD) crate-0003
    $src | save -f $manifest
    project relock

    let flake = open --raw flake.lock
    let copy = $tmp | path join baseline
    ^cp -r $baseline $copy
    chmod -R u+w $copy
    "\n" | save --append ($copy | path join crates baseline-gen src main.rs)
    nix flake lock --override-input baseline $"path:($copy)" --output-lock-file flake.lock
    check 'baseline-gen edit' $original (units paths $env.PWD)

    $flake | save -f flake.lock
    open --raw Cargo.toml | str replace '[workspace]' "[workspace]\nexclude = [\"helper\"]" | save -f Cargo.toml
    mkdir helper/src
    '[package]
name = "helper"
version = "0.1.0"
edition = "2024"
' | save helper/Cargo.toml
    'pub const VALUE: u32 = 0;' | save helper/src/lib.rs
    '
[dev-dependencies]
helper = { path = "../../helper" }
' | save --append crates/crate-0009/Cargo.toml
    project relock
    let before = units paths $env.PWD
    'pub const VALUE: u32 = 1;' | save -f helper/src/lib.rs
    let after = units paths $env.PWD
    assert ($before.test != $after.test and $before.release == $after.release) "expected a test-only change"
    check 'test-only dependency' $before $after helper
}

def build [paths: record] {
    let drvs = $paths.packages | values | each { $in + '^*' }
    let result = nix build --no-link ...$drvs | complete
    if $result.exit_code != 0 { error make {msg: $result.stderr} }
}

def benchmark [runs: int] {
    let system = nix eval --raw --impure --expr builtins.currentSystem
    let manifest = open --raw Cargo.toml
    build (units paths $env.PWD)
    let samples = 1..$runs | each {
        $manifest + $"\n[workspace.metadata]\nprobe = \"(random uuid)\"\n" | save -f Cargo.toml
        let stats = perf eval-stats $env.PWD $system
        let clean = units paths $env.PWD
        let full = timeit { build $clean }
        let edits = [crate-0009 crate-0003] | each {|member|
            let paths = edited-paths $member
            timeit { build $paths }
        }
        $stats | merge {clean: $full leaf: $edits.0 shared: $edits.1}
    }
    $manifest | save -f Cargo.toml
    print (perf medians $samples)
}

def main [--perf, --runs: int = 3] {
    assert ($runs > 0) "--runs must be positive"
    let root = $env.FILE_PWD | path dirname
    let baseline = project snapshot $root
    cargo build --release --quiet --manifest-path ($root | path join Cargo.toml) --package baseline-gen
    let bin = $root | path join target release
    let tmp = mktemp -d
    try {
        let dir = $tmp | path join workspace
        project generate $bin $baseline $dir 0 10
        do {
            cd $dir
            if $perf { benchmark $runs }
            test $baseline $tmp
        }
    } finally {
        rm -rf $tmp
    }
}
