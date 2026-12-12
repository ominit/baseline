#!/usr/bin/env nu

use std assert
use cache.nu
use perf.nu
use project.nu
use units.nu

def edited-paths [member: string] {
    (cache edit $"crates/($member)/src/lib.rs").paths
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

def tools [baseline: path, tmp: path, original: record] {
    let flake = open --raw flake.lock
    let copy = $tmp | path join baseline
    ^cp -r $baseline $copy
    chmod -R u+w $copy
    "\n" | save --append ($copy | path join crates baseline-gen src main.rs)
    nix flake lock --override-input baseline $"path:($copy)" --output-lock-file flake.lock
    cache check 'baseline-gen edit' $original (cache snapshot)

    do {
        cd $copy
        open --raw Cargo.toml | str replace '[workspace.dependencies]' "[workspace.dependencies]\nryu = \"=1.0.23\"" | save -f Cargo.toml
        open --raw crates/baseline-gen/Cargo.toml | str replace '[dependencies]' "[dependencies]\nryu.workspace = true" | save -f crates/baseline-gen/Cargo.toml
        cargo metadata --format-version 1 --quiet | ignore
    }
    nix flake lock --override-input baseline $"path:($copy)" --output-lock-file flake.lock
    cache check 'baseline-gen dependency' $original (cache snapshot)
    "\n" | save --append ($copy | path join crates baseline-build src main.rs)
    nix flake lock --override-input baseline $"path:($copy)" --output-lock-file flake.lock
    cache check 'builder edit' $original (cache snapshot) ...($original.graph.dirs | columns)
    $flake | save -f flake.lock
}

def update-dep [name: string, ...args: string] {
    with-env {RUSTC_BOOTSTRAP: '1'} { cargo update --quiet -p $name ...$args }
    project write-lock
}

def registry [] {
    let manifest = 'crates/crate-0009/Cargo.toml'
    open --raw Cargo.toml | str replace '[workspace.dependencies]' "[workspace.dependencies]\nitoa = \">=1.0.18, <=1.0.19\"\nmemchr = \"=2.8.4\"" | save -f Cargo.toml
    let src = open --raw $manifest
    $src | str replace '[dependencies]' "[dependencies]\nmemchr.workspace = true" | save -f $manifest
    with-env {RUSTC_BOOTSTRAP: '1'} { cargo generate-lockfile --quiet }
    project write-lock
    let base = cache snapshot
    open --raw $manifest | str replace '[dependencies]' "[dependencies]\nitoa.workspace = true" | save -f $manifest
    update-dep crate-0009
    let added = cache snapshot
    cache check 'add dependency' $base $added crate-0009
    update-dep itoa "--precise" "1.0.18"
    let pinned = cache snapshot
    assert ('itoa@1.0.18 lib' in $pinned.paths.release and 'itoa@1.0.18 lib' not-in $added.paths.release) 'expected a registry version change'
    cache check 'registry version' $added $pinned
    open --raw $manifest | str replace "itoa.workspace = true\n" '' | save -f $manifest
    update-dep crate-0009
    let removed = cache snapshot
    cache check 'remove dependency' $pinned $removed crate-0009
    assert ($removed.paths == $base.paths) 'removing dependency did not recover original derivations'
    open --raw Cargo.toml | str replace 'memchr = "=2.8.4"' 'memchr = { version = "=2.8.4", default-features = false }' | save -f Cargo.toml
    project write-lock
    let root = cache snapshot
    assert ($root.graph.release != $removed.graph.release) 'expected a feature change'
    cache check 'workspace dependency features' $removed $root --also-allowed ($removed.graph.dirs | columns)
    open --raw $manifest | str replace 'memchr.workspace = true' 'memchr = { workspace = true, features = ["default"] }' | save -f $manifest
    project write-lock
    let local = cache snapshot
    assert ($local.graph.release == $removed.graph.release) 'member did not restore features'
    cache check 'member dependency features' $root $local crate-0009
}

def test [baseline: path, tmp: path] {
    formatter
    let original = cache snapshot
    let users = $original.graph.release.units | transpose key entry
    assert ($users | all { ($in.key starts-with 'crate-0009 ') or 'crate-0009 lib' not-in ($in.entry.deps? | default []) }) 'expected a leaf crate'
    assert (($users | where { 'crate-0003 lib' in ($in.entry.deps? | default []) } | length) > 2) 'expected a shared dependency'
    'unrelated' | save NOTES
    cache check 'unrelated workspace file' $original (cache snapshot)
    for member in [crate-0009 crate-0003] {
        cache check $"edit ($member)" $original (cache edit $"crates/($member)/src/lib.rs") $member
    }
    cache check 'build script' $original (cache edit crates/crate-0007/build.rs) crate-0007
    let integration = cache edit crates/crate-0003/tests/report.rs
    cache check 'integration test' $original $integration 'crate-0003 test:report test' --also-allowed [crate-0003]
    let binary = cache edit crates/crate-0009/src/bin/crate-0009-b0.rs
    cache check 'binary' $original $binary 'crate-0009 bin:crate-0009-b0' 'crate-0009 bin:crate-0009-b0 test' --also-allowed [crate-0009]
    tools $baseline $tmp $original

    let manifest = 'crates/crate-0003/Cargo.toml'
    let src = open --raw $manifest
    $src | str replace 'version.workspace = true' 'version = "0.2.0"' | save -f $manifest
    project relock
    cache check 'dependency version' $original (cache snapshot) crate-0003
    $src | save -f $manifest
    project relock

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
    let before = cache snapshot
    'pub const VALUE: u32 = 1;' | save -f helper/src/lib.rs
    let after = cache snapshot
    assert ($before.paths.test != $after.paths.test and $before.paths.release == $after.paths.release) "expected a test-only change"
    cache check 'test-only dependency' $before $after helper
    registry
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
