#!/usr/bin/env nu

use std/assert
use project.nu
use units.nu

const units_file = path self units.nix
const toolchain = path self ../rust-toolchain.toml

def fixture [baseline: path, --dynamic] {
    cp $toolchain rust-toolchain.toml
    $"{
  outputs = inputs:
    inputs.baseline.lib.mkFlake {inherit inputs;} {
      systems = [\"x86_64-linux\"];
      baseline.rust.enable = true;
      perSystem = {baseline, ...}: {
        packages = baseline.crates;
        baseline.rust.tests.unit.perf = true;
      };
    };
  inputs = {
    baseline.url = \"path:($baseline)\";
    nixpkgs.follows = \"baseline/nixpkgs\";
  };
}
" | save flake.nix
    if $dynamic { project enable-dynamic }
    nix flake lock $"path:($env.PWD)" --output-lock-file flake.lock

    let bins = [silent extra integration compile]
    let libs = {
        off: {test: false, doctest: false}
        docs: {test: false}
        unit: {doctest: false}
    }
    let members = $bins | append ($libs | columns)
    {workspace: {members: $members, resolver: "3"}} | save Cargo.toml
    for name in $members {
        mkdir $"($name)/src"
        let target = if $name in $bins {
            'fn main() {}' | save $"($name)/src/main.rs"
            {bin: [{name: $name, test: false}]}
        } else {
            '#[test] fn check() {}' | save $"($name)/src/lib.rs"
            {lib: ($libs | get $name)}
        }
        {package: {name: $name, version: "0.1.0", edition: "2024"}} | merge $target | save $"($name)/Cargo.toml"
    }
    open silent/Cargo.toml | insert package.autoexamples false | insert test [{name: optout, test: false}] | save -f silent/Cargo.toml
    mkdir silent/examples silent/tests extra/src/bin integration/tests/check compile/examples
    'compile_error!("disabled example");' | save silent/examples/ignored.rs
    'compile_error!("disabled test");' | save silent/tests/optout.rs
    'fn main() {}' | save extra/src/bin/other.rs
    '#[test] fn check() {}' | save integration/tests/check/main.rs
    'fn main() { panic!("should not run"); }' | save compile/examples/probe.rs
    project relock
}

def test [tmp: path, --dynamic] {
    let graph = RUSTC_BOOTSTRAP=1 cargo test --workspace --offline --no-run --unit-graph -Z unstable-options | from json
    let expected = $graph.roots | each {|i|
        $graph.units | get $i | get pkg_id | split row / | last | split row '#' | first
    } | uniq | sort
    assert equal $expected [compile docs extra integration unit]
    cargo test --workspace --offline --quiet --target-dir ($tmp | path join target)
    let checks = $expected | each { $"test-($in)" }
    let out = nix build --no-link --print-out-paths .#silent ...($checks | each { $".#checks.x86_64-linux.($in)" })
    assert ($out | lines | first | path join bin silent | path exists)
    let names = nix eval --json .#checks.x86_64-linux --apply builtins.attrNames | from json
    assert equal ($names | where { $in starts-with 'test-' }) $checks
    let wrappers = nix eval --impure --json --file $units_file --argstr project $"path:($env.PWD)" benchmark.wrappers | from json
    assert equal ($wrappers.tests | columns) $expected
    assert equal ($wrappers.packages | columns) (open Cargo.toml | get workspace.members | sort)
    if $dynamic {
        let graph = units rebuilds $"path:($env.PWD)" ($tmp | path join graph) --bundles
        assert equal ($graph.bundles | columns | sort) ($wrappers.packages | values | append ($wrappers.tests | values) | sort)
    }
    let help = nix develop -c baseline help
    assert ($help | str contains "baseline perf --against")
    assert ($help | str contains "baseline fuzz --schedules")
    let fuzz = baseline fuzz --schedules 1 --crate missing | complete
    let choices = $expected | where $it != unit | str join ', '
    assert ($fuzz.exit_code == 2 and ($fuzz.stderr | str contains $"Choose from: ($choices)")) $fuzz.stderr
    let flake = open --raw flake.nix
    for setting in ['vm = true' 'perf = true'] {
        $flake | str replace 'packages = baseline.crates;' $"packages = baseline.crates; baseline.rust.tests.silent.($setting);" | save -f flake.nix
        let result = nix eval --json .#checks.x86_64-linux --apply builtins.attrNames | complete
        assert ($result.exit_code != 0 and ($result.stderr | str contains 'there is no test target for silent')) $result.stderr
    }
    $flake | save -f flake.nix
}

def gated-test [tmp: path] {
    let manifest = open silent/Cargo.toml
    | update test [{name: optout, required-features: [extra]}]
    | insert features {extra: []}
    '#[test] fn check() {}' | save -f silent/tests/optout.rs
    for enabled in [false true] {
        let defaults = if $enabled { [extra] } else { [] }
        $manifest | insert features.default $defaults | save -f silent/Cargo.toml
        project relock
        let report = units rebuilds $"path:($env.PWD)" ($tmp | path join report)
        assert equal ('test-silent' in $report."test checks") $enabled
        if $enabled {
            nix build --no-link .#checks.x86_64-linux.test-silent
        } else {
            nix build --no-link .#checks.x86_64-linux.test-extra
        }
    }
}

def main [--dynamic] {
    let tmp = mktemp -d
    try {
        let baseline = with-env {TMPDIR: $tmp} { project snapshot ($env.FILE_PWD | path dirname) }
        let dir = $tmp | path join workspace
        mkdir $dir
        do {
            cd $dir
            $env.NIX_CONFIG = ($env.NIX_CONFIG? | default '') + "\nallow-import-from-derivation = false"
            fixture $baseline --dynamic=$dynamic
            test $tmp --dynamic=$dynamic
            gated-test $tmp
        }
    } finally {
        rm -rf $tmp
    }
}
