#!/usr/bin/env nu

use std assert
use build-stats.nu
use cache.nu
use cache-benchmark.nu
use project.nu
use units.nu

const code = [clippy doc treefmt]
const manifests = [clippy deny doc treefmt]
const dependencies = [clippy clippy-dependencies deny doc doc-dependencies treefmt]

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

def lock-check [tmp: path] {
    let dir = $tmp | path join lock-check
    ^cp -r $env.PWD $dir
    cd $dir
    nix fmt -- --quiet
    open --raw flake.nix | str replace 'packages = crates;' r#'packages = crates;
            treefmt.settings.on-unmatched = "fatal";
            treefmt.settings.excludes = [".gitignore"];
            treefmt.settings.formatter.baseline-lock = {lib, ...}: {
              config.includes = ["inner/Cargo.lock"];
              options.command = lib.mkOption {
                apply = command:
                  pkgs.writeShellScript "count-lock" ''
                    echo run >> "$out"
                    exec ${command} "$@"
                  '';
              };
            };'# | save -f flake.nix

    let check = '.#checks.x86_64-linux.treefmt'
    let build = {|| nix build --no-link --print-out-paths $check $"($check).lockCheck" | lines }
    mkdir inner
    cp Cargo.lock inner/Cargo.lock
    let before = do $build
    assert ((open --raw $before.0) == '') 'treefmt invoked the planner'
    assert ((open --raw $before.1) == "run\n") 'expected one lock validation'
    "\npub const PROBE: usize = 1;\n" | save -a crates/crate-0009/src/lib.rs
    let edited = do $build
    assert ($before.0 != $edited.0) 'Rust edit skipped treefmt'
    assert ($before.1 == $edited.1) 'Rust edit invalidated lock validation'

    "fn unformatted(  ){}\n" | save unformatted.rs
    let format = nix build --no-link -L $check | complete
    assert ($format.exit_code != 0 and $format.stderr =~ 'unformatted.rs') $format.stderr
    rm unformatted.rs

    let stale = {||
        let result = nix build --no-link -L $check | complete
        assert ($result.exit_code != 0 and $result.stderr =~ 'baseline.lock is out of date') $result.stderr
    }
    let target = 'crates/crate-0009/src/bin/added.rs'
    "fn main() {}\n" | save $target
    do $stale
    rm $target
    open --raw baseline.lock | str replace '"dirs": {' '"dirs": {"extra": "extra",' | save -f baseline.lock
    do $stale
}

def tools [baseline: path, tmp: path, original: record] {
    let flake = open --raw flake.lock
    let copy = $tmp | path join baseline
    ^cp -r $baseline $copy
    chmod -R u+w $copy
    "\n" | save --append ($copy | path join crates baseline-gen src main.rs)
    nix flake lock --override-input baseline $"path:($copy)" --output-lock-file flake.lock
    cache check 'baseline-gen edit' $original (cache snapshot) --checks [treefmt]

    do {
        cd $copy
        open --raw Cargo.toml | str replace '[workspace.dependencies]' "[workspace.dependencies]\nryu = \"=1.0.23\"" | save -f Cargo.toml
        open --raw crates/baseline-gen/Cargo.toml | str replace '[dependencies]' "[dependencies]\nryu.workspace = true" | save -f crates/baseline-gen/Cargo.toml
        cargo metadata --format-version 1 --quiet | ignore
    }
    nix flake lock --override-input baseline $"path:($copy)" --output-lock-file flake.lock
    cache check 'baseline-gen dependency' $original (cache snapshot) --checks [treefmt]
    "\n" | save --append ($copy | path join crates baseline-build src main.rs)
    nix flake lock --override-input baseline $"path:($copy)" --output-lock-file flake.lock
    cache check 'builder edit' $original (cache snapshot) ...($original.graph.dirs | columns) --checks [treefmt]
    $flake | save -f flake.lock
}

def update-dep [name: string, ...args: string] {
    with-env {RUSTC_BOOTSTRAP: '1'} { cargo update --quiet -p $name ...$args }
    cache stale Cargo.lock
    project write-lock
}

def vendor [snapshot: record] {
    nix-store --query --references $snapshot.paths.checks.clippy
    | lines | where { str ends-with "-cargo-vendor-dir.drv" } | first
}

def registry [] {
    let manifest = 'crates/crate-0009/Cargo.toml'
    open --raw Cargo.toml | str replace '[workspace.dependencies]' "[workspace.dependencies]\nitoa = \">=1.0.18, <=1.0.19\"\nmemchr = \"=2.8.4\"" | save -f Cargo.toml
    let src = open --raw $manifest
    $src | str replace '[dependencies]' "[dependencies]\nmemchr.workspace = true" | save -f $manifest
    with-env {RUSTC_BOOTSTRAP: '1'} { cargo generate-lockfile --quiet }
    open --raw flake.nix | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.crates.memchr.patch = "test -f Cargo.toml";' | save -f flake.nix
    project write-lock
    let base = cache snapshot
    open --raw $manifest | str replace '[dependencies]' "[dependencies]\nitoa.workspace = true" | save -f $manifest
    update-dep crate-0009
    let added = cache snapshot
    assert ((vendor $base) != (vendor $added)) 'adding a registry package reused stale vendor sources'
    cache check 'add dependency' $base $added crate-0009 --checks $dependencies
    update-dep itoa "--precise" "1.0.18"
    let pinned = cache snapshot
    assert ('itoa@1.0.18 lib' in $pinned.paths.release and 'itoa@1.0.18 lib' not-in $added.paths.release) 'expected a registry version change'
    cache check 'registry version' $added $pinned --checks $dependencies
    open --raw $manifest | str replace "itoa.workspace = true\n" '' | save -f $manifest
    update-dep crate-0009
    let removed = cache snapshot
    cache check 'remove dependency' $pinned $removed crate-0009 --checks $dependencies
    assert ($removed.paths == $base.paths) 'removing dependency did not recover original derivations'
    open --raw Cargo.toml | str replace 'memchr = "=2.8.4"' 'memchr = { version = "=2.8.4", default-features = false }' | save -f Cargo.toml
    cache stale Cargo.toml
    project write-lock
    let root = cache snapshot
    assert ($root.graph.release != $removed.graph.release) 'expected a feature change'
    cache check 'workspace dependency features' $removed $root crate-0009 --checks $dependencies
    open --raw $manifest | str replace 'memchr.workspace = true' 'memchr = { workspace = true, features = ["default"] }' | save -f $manifest
    project write-lock
    let local = cache snapshot
    assert ($local.graph.release == $removed.graph.release) 'member did not restore features'
    cache check 'member dependency features' $root $local crate-0009 --checks $dependencies
}

def matching-source-versions [] {
    mkdir itoa/src
    open Cargo.toml | update workspace.members { append itoa } | save -f Cargo.toml
    '[package]
name = "itoa"
version = "1.0.19"
edition.workspace = true

[dependencies]
upstream = { package = "itoa", version = "=1.0.19" }

[lints]
workspace = true
' | save itoa/Cargo.toml
    'pub use upstream::Buffer;' | save itoa/src/lib.rs
    project relock
    nix build --no-link .#itoa
}

def dynamic-package [] {
    nix build --option allow-import-from-derivation false --no-link --print-out-paths .#crate-0009
}

def output [drv: path, name: string = "out"] {
    nix build --option allow-import-from-derivation false --no-link --print-out-paths $"($drv)^($name)" | str trim
}

def build-timing [release: record] {
    let library = $release | get 'crate-0000 lib'
    let binary = $release | get 'crate-0009 bin:crate-0009-b0'
    let events = [
        {id: 1 action: start type: 105 at: 1sec fields: [$library]}
        {id: 2 action: start type: 105 at: 2sec fields: [$binary]}
        {id: 1 action: stop at: 3sec}
        {id: 3 action: start type: 109 at: 4sec fields: []}
        {id: 2 action: stop at: 5sec}
        {id: 3 action: stop at: 6sec}
    ]
    let result = build-stats summarize 8sec $events
    assert ($result.stats.compilations == 2)
    assert ($result.stats.compiling == 4sec)
    assert ($result.stats."cache only" == 1sec)
    assert ($result.stats."other wall" == 3sec)
    assert (($result.times | values | math sum) == 5sec)
    let graph = [
        [drv inputs rebuild];
        [C [B D] resolved-C]
        [A [cached] A]
        [D [] D]
        [B [A] B]
    ]
    assert ((build-stats critical-path $graph {A: 1sec B: 2sec resolved-C: 3sec D: 2sec}) == 6sec)
}

def dynamic-library [original: record] {
    let binary = 'crate-0001 bin:crate-0001-b0'
    let before = $original.paths.release | get $binary
    let built = output $before
    let tests = 'crates/crate-0000/src/tests.rs'
    let lib = 'crates/crate-0000/src/lib.rs'
    let readme = 'crates/crate-0000/README.md'
    let old_tests = open --raw $tests
    let old_lib = open --raw $lib
    try {
        "\nconst _: u8 = 1;\n" | save -a $tests
        let edited = (units generated $env.PWD).paths.release | get $binary
        assert ($edited != $before) 'test edit did not reach the release graph'
        assert ((output $edited) == $built) 'unchanged library invalidated a downstream binary'

        'readme' | save $readme
        let with_readme = (units generated $env.PWD).paths.release
        let log = output ($with_readme | get 'crate-0000 lib') compileLog
        assert ((open --raw $log) | str contains 'CARGO_PKG_README=README.md') 'compiler log missed the README'
        assert ((output ($with_readme | get $binary)) == $built) 'compiler log invalidated a downstream binary'

        "\npub const PROBE: &str = env!(\"CARGO_PKG_README\");\n" | save -a $lib
        let changed = output ((units generated $env.PWD).paths.release | get $binary)
        assert ($changed != $built) 'changed library reused a downstream binary'
        rm $readme
        let removed = output ((units generated $env.PWD).paths.release | get $binary)
        assert ($removed != $changed) 'a library that reads CARGO_PKG_README reused a stale binary'
    } finally {
        rm -f $readme
        $old_tests | save -f $tests
        $old_lib | save -f $lib
    }
}

def dynamic-tools [baseline: path, tmp: path, original: record] {
    let flake = open --raw flake.lock
    let copy = $tmp | path join dynamic-tools
    ^cp -r $baseline $copy
    chmod -R u+w $copy
    for file in [baseline-build/src/compile/tests.rs baseline-lock/src/lock/tests.rs] {
        "\n" | save -a ($copy | path join crates $file)
    }
    nix flake lock --override-input baseline $"path:($copy)" --output-lock-file flake.lock
    let unchanged = units generated $env.PWD
    assert ($original.plan == $unchanged.plan) 'tool tests invalidated the plan'
    assert ($original.dependencies == $unchanged.dependencies) 'tool tests invalidated the dependency graph'
    cache check 'dynamic tool tests' $original $unchanged

    let main = $copy | path join crates baseline-build src main.rs
    open --raw $main | str replace 'baseline-build: {error}' 'cache probe: {error}' | save -f $main
    nix flake lock --override-input baseline $"path:($copy)" --output-lock-file flake.lock
    let changed = units generated $env.PWD
    cache check 'dynamic builder edit' $original $changed ...($original.graph.dirs | columns)
    $flake | save -f flake.lock
}

def test-wrappers [] {
    const file = path self units.nix
    nix eval --json --impure --file $file --argstr project $"path:($env.PWD)" benchmark.wrappers.tests | from json
}

def test-selectors [tmp: path] {
    open --raw flake.nix | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.tests.crate-0002.perf = true;
            baseline.rust.tests.crate-0007.perf = true;' | save -f flake.nix
    let project = $"path:($env.PWD)"
    let graph = units rebuilds $project ($tmp | path join test-graph) --bundles
    let selectors = test-wrappers
    let names = [crate-0000 crate-0002 crate-0007 crate-0009]
    let drvs = $names | each {|name| $selectors | get $name }
    let expected = $drvs | each {|drv| $graph.bundles | get $drv }
    let outputs = nix build --no-link --json ...($drvs | append $expected | each { $in + "^out" }) | from json
    for pair in ($outputs | first ($names | length) | zip ($outputs | skip ($names | length))) {
        assert (($pair.0.outputs.out | path expand) == $pair.1.outputs.out) "selected test bundle differs from the full graph"
    }
    let file = 'crates/crate-0009/src/lib.rs'
    "\nconst _: u32 = 2;\n" | save -a $file
    let edited = test-wrappers
    assert ($selectors.crate-0009 != $edited.crate-0009)
    assert (($selectors | reject crate-0009) == ($edited | reject crate-0009)) "leaf edit invalidated an unrelated test selector"
}

def dynamic [baseline: path, bin: path, tmp: path, locked: record, --runs: int] {
    let dir = $tmp | path join dynamic
    project generate $bin $baseline $dir 0 10 --dynamic
    cd $dir
    if $runs != null { print (cache-benchmark $runs | table --index false) }
    nix fmt -- --quiet Cargo.lock
    assert (not ("baseline.lock" | path exists)) 'dynamic formatter wrote baseline.lock'
    let original = units generated $dir
    cache same-plan $locked $original
    build-timing $original.paths.release
    dynamic-tools $baseline $tmp $original
    dynamic-library $original

    let config = open --raw .cargo/config.toml
    "\n[alias]\nprobe = \"check\"\n" | save -a .cargo/config.toml
    let alias = units generated $dir
    assert ($original.plan == $alias.plan) 'cargo alias invalidated an identical plan'
    assert ($original.dependencies == $alias.dependencies) 'cargo alias invalidated the dependency graph'
    $config | save -f .cargo/config.toml
    'invalid' | save baseline.lock
    let package = dynamic-package
    let target = output $original.paths.packages.crate-0009
    assert ((readlink ($package | str trim) | str trim) == $target) "selected package differs from generated build"
    let manifest = 'crates/crate-0003/Cargo.toml'
    open --raw $manifest | str replace 'version.workspace = true' 'version = "0.2.0"' | save -f $manifest
    with-env {RUSTC_BOOTSTRAP: '1'} { cargo generate-lockfile --offline --quiet }
    let changed = units generated $dir
    cache check 'dynamic dependency version' $original $changed crate-0003 --checks $dependencies
    assert ($package == (dynamic-package)) 'dynamic build invalidated an unrelated package'
    let unrelated = nix eval --raw .#crate-0000.drvPath
    let file = 'crates/crate-0009/src/lib.rs'
    "\npub const PROBE: usize = 1;\n" | save -a $file
    assert ($unrelated == (nix eval --raw .#crate-0000.drvPath)) 'leaf edit invalidated an unrelated selector'
    let edited = units generated $dir
    assert ($edited.plan == $changed.plan) 'editing Rust source invalidated the Cargo plan'
    assert ($edited.dependencies == $changed.dependencies) 'editing Rust source invalidated the dependency graph'
    cache check 'dynamic leaf' $changed $edited crate-0009 --checks $code
    assert ($package != (dynamic-package)) 'dynamic build reused a changed package'
    '' | save crates/crate-0009/src/extra.rs
    'notes' | save crates/crate-0009/README.md
    let files = units generated $dir
    assert ($files.plan == $edited.plan) 'a file that is no target invalidated the Cargo plan'
    cache check 'dynamic new files' $edited $files crate-0009 --checks $code
    mkdir crates/crate-0009/tests
    '#[test] fn added() {}' | save crates/crate-0009/tests/added.rs
    let added = units generated $dir
    assert ($added.plan != $files.plan) 'a new integration test reused the old plan'
    assert ('crate-0009 test:added test' in $added.paths.test) 'Cargo did not discover the new integration test'
    test-selectors $tmp
}

def dynamic-registry [dir: path] {
    let expected = cache snapshot
    let copy = $dir | path join registry
    ^cp -r $env.PWD $copy
    cd $copy
    rm baseline.lock
    project enable-dynamic
    let start = units generated $copy
    cache same-plan $expected $start
    let package = nix eval --raw .#crate-0009.drvPath
    let release = open --raw $start.dependencies.release | from json
    let test = open --raw $start.dependencies.test | from json
    assert ('memchr@2.8.4 lib' in $release.release and 'test' not-in $release) 'expected only release dependencies'
    assert ('memchr@2.8.4 lib' in $test.test and 'release' not-in $test) 'expected only test dependencies'
    assert ('helper lib' not-in $test.test) 'path dependency cached without its source'
    let tests = test-wrappers
    "\n" | save -a helper/src/lib.rs
    let edited = test-wrappers
    assert ($tests.crate-0009 != $edited.crate-0009)
    assert (($tests | reject crate-0009) == ($edited | reject crate-0009)) "dev dependency invalidated an unrelated test selector"
    let changed = units generated $copy
    assert ($start.dependencies == $changed.dependencies) 'path dependency edit invalidated registry units'
    assert ($package == (nix eval --raw .#crate-0009.drvPath)) 'dev dependency edit invalidated a release package'
    cache check 'dynamic path dependency' $start $changed helper --checks [clippy clippy-dependencies doc doc-dependencies treefmt]
    "\n" | save -a crates/crate-0007/build.rs
    let script = units generated $copy
    assert ($changed.dependencies == $script.dependencies) 'build script edit invalidated registry units'
    cache check 'dynamic build script' $changed $script crate-0007 --checks $code
}

def plan [] {
    for edit in [
        [file from to];
        [Cargo.toml 'codegen-units = 1' 'codegen-units = 2']
        [Cargo.toml 'debug = false' 'debug = true']
        [Cargo.toml ', "crates/crate-0009"' '']
        [crates/crate-0009/Cargo.toml 'default = []' 'default = ["f0"]']
        [rust-toolchain.toml (open rust-toolchain.toml | get toolchain.channel) '1.100.1']
    ] {
        let text = open --raw $edit.file
        $text | str replace $edit.from $edit.to | save -f $edit.file
        cache stale $edit.file
        $text | save -f $edit.file
    }

    let lock = open --raw baseline.lock
    $lock | from json | reject inputs | to json | save -f baseline.lock
    cache stale 'missing plan inputs'
    nix fmt -- --formatters baseline-lock --quiet
    assert ((open --raw baseline.lock) == $lock) 'nix fmt did not upgrade the lock'

    let dir = 'crates/crate-0009'
    mkdir $"($dir)/tests"
    for path in [build.rs src/bin/added.rs tests/added.rs] {
        let target = $dir | path join $path
        '' | save $target
        cache stale $"added ($target)"
        rm $target
    }
    let file = $"($dir)/tests/added.rs"
    '#[test] fn added() {}' | save $file
    nix fmt -- --formatters baseline-lock --quiet $file
    assert ('crate-0009 test:added test' in (cache snapshot).paths.test) 'nix fmt missed the new test'
    rm $file
    cache stale $"removed ($file)"
    nix fmt -- --formatters baseline-lock --quiet
    assert ((open --raw baseline.lock) == $lock) 'nix fmt missed the deleted test'
}

def test [baseline: path, tmp: path, --dynamic] {
    formatter
    plan
    lock-check $tmp
    let original = cache snapshot
    let users = $original.graph.release.units | transpose key entry
    assert ($users | all { ($in.key starts-with 'crate-0009 ') or 'crate-0009 lib' not-in ($in.entry.deps? | default []) }) 'expected a leaf crate'
    assert (($users | where { 'crate-0003 lib' in ($in.entry.deps? | default []) } | length) > 2) 'expected a shared dependency'
    assert (($users | where { 'crate-0004 lib' in ($in.entry.deps? | default []) } | get key) == ['crate-0005 lib']) 'expected a single consumer'
    'unrelated' | save NOTES
    cache check 'unrelated workspace file' $original (cache snapshot)
    let everything = $original.graph.dirs | columns
    cache check 'nextest config' $original (cache add-text .config/nextest.toml "[profile.default]\n") --checks [treefmt]
    cache check 'clippy config' $original (cache add-text clippy.toml "msrv = \"1.85\"\n") --checks [clippy treefmt]
    cache check 'cargo alias' $original (cache add-text .cargo/config.toml "\n[alias]\nprobe = \"check\"\n") --checks $dependencies
    let config = open --raw .cargo/config.toml
    "\n[target.x86_64-unknown-linux-gnu]\nrustflags = [\"--cfg\", \"probe\"]\n" | save -a .cargo/config.toml
    cache stale .cargo/config.toml
    project write-lock
    cache check 'cargo flags' $original (cache snapshot) ...$everything --checks $dependencies
    $config | save -f .cargo/config.toml
    project write-lock
    cache check 'crate readme' $original (cache add-text crates/crate-0009/README.md 'notes') crate-0009 --checks [clippy doc]
    cache check 'crate license' $original (cache add-text crates/crate-0009/LICENSE 'terms') crate-0009 --checks [clippy deny doc]
    cache check 'new module' $original (cache add-text crates/crate-0009/src/extra.rs '') crate-0009 --checks $code
    cache check 'crate metadata' $original (cache add-text crates/crate-0009/Cargo.toml "\n[package.metadata.probe]\nkey = 1\n") crate-0009 --checks $manifests
    let root = open --raw Cargo.toml
    $root | str replace '[workspace.dependencies]' "[workspace.dependencies]\nunused = \"1.0.0\"" | save -f Cargo.toml
    cache check 'unrelated workspace dependency' $original (cache snapshot) --checks $manifests
    $root | str replace "\n[workspace.lints.rust]\n" "\n[workspace.lints.rust]\nunused_labels = \"warn\"\n" | save -f Cargo.toml
    cache check 'workspace lint' $original (cache snapshot) ...$everything --checks $manifests
    $root | save -f Cargo.toml
    for member in [crate-0009 crate-0003] {
        cache check $"edit ($member)" $original (cache edit $"crates/($member)/src/lib.rs") $member --checks $code
    }
    cache check 'build script' $original (cache edit crates/crate-0007/build.rs) crate-0007 --checks $code
    let integration = cache edit crates/crate-0003/tests/report.rs
    cache check 'integration test' $original $integration 'crate-0003 test:report test' --also-allowed [crate-0003] --checks $code
    let binary = cache edit crates/crate-0009/src/bin/crate-0009-b0.rs
    cache check 'binary' $original $binary 'crate-0009 bin:crate-0009-b0' 'crate-0009 bin:crate-0009-b0 test' --also-allowed [crate-0009] --checks $code
    tools $baseline $tmp $original

    let manifest = 'crates/crate-0003/Cargo.toml'
    let src = open --raw $manifest
    $src | str replace 'version.workspace = true' 'version = "0.2.0"' | save -f $manifest
    project relock
    let changed = cache snapshot
    assert ((vendor $original) == (vendor $changed)) 'a local version change invalidated vendor sources'
    cache check 'dependency version' $original $changed crate-0003 --checks $dependencies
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
    cache check 'test-only dependency' $before $after helper --checks [clippy clippy-dependencies doc doc-dependencies treefmt]
    registry
    matching-source-versions
    if $dynamic { dynamic-registry $tmp }
}

def main [--perf, --runs: int = 3, --dynamic] {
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
            if $dynamic {
                dynamic $baseline $bin $tmp (cache snapshot) --runs (if $perf { $runs })
            } else if $perf {
                print (cache-benchmark $runs | table --index false)
            }
            test $baseline $tmp --dynamic=$dynamic
        }
    } finally {
        rm -rf $tmp
    }
}
