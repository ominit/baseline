#!/usr/bin/env nu

use std/assert
use project.nu
use units.nu

const units_file = path self units.nix
const check = ".#checks.x86_64-linux.test-example"

export def fixture [baseline: path, --dynamic] {
    cp ($baseline | path join rust-toolchain.toml) rust-toolchain.toml
    '{
  outputs = inputs:
    inputs.baseline.lib.mkFlake {inherit inputs;} {
      systems = ["x86_64-linux"];
      baseline.rust.enable = true;
      perSystem = {baseline, ...}: {
        packages = baseline.crates;
        baseline.rust.tests.example.env.PROBE = "ok";
      };
    };
  inputs = {
    baseline.url = "path:BASELINE";
    nixpkgs.follows = "baseline/nixpkgs";
  };
}
' | str replace BASELINE $baseline | save flake.nix
    if $dynamic { project enable-dynamic }
    nix flake lock $"path:($env.PWD)" --output-lock-file flake.lock

    let members = [example helper test-support other]
    {workspace: {members: $members, resolver: "3"}} | save Cargo.toml
    for name in $members {
        mkdir $"($name)/src"
        {package: {name: $name, version: "0.1.0", edition: "2024"}} | save $"($name)/Cargo.toml"
    }
    'pub fn check() {}' | save test-support/src/lib.rs
    'pub fn unrelated() {}' | save other/src/lib.rs
    '[features]
fast = []
' | save -a helper/Cargo.toml
    'pub fn fast() -> bool { cfg!(feature = "fast") }
#[test] fn defaults() { assert!(!fast()); }
' | save helper/src/lib.rs
    '[dependencies]
helper = { path = "../helper" }

[dev-dependencies]
probe = { package = "test-support", path = "../test-support" }

[features]
default = ["base"]
base = []
a = ["helper/fast"]
"b.c" = []

[[test]]
name = "gated"
required-features = ["a", "b.c"]
' | save -a example/Cargo.toml
    '#[test]
fn config() {
    probe::check();
    assert!(cfg!(feature = "base"));
    assert_eq!(std::env::var("PROBE").unwrap(), "ok");
    assert_eq!(helper::fast(), cfg!(feature = "a"));
    std::fs::File::create_new("scratch").unwrap();
    let id = format!("run-{}-{}", cfg!(feature = "a"), cfg!(feature = "b.c"));
    std::fs::File::create_new(std::env::temp_dir().join(id)).unwrap();
}
' | save example/src/lib.rs
    mkdir example/tests
    '#[test] fn both() { assert!(helper::fast()); }' | save example/tests/gated.rs
    project relock
}

def paths [] {
    nix eval --json --impure --expr 'let
      flake = builtins.getFlake ("path:" + builtins.getEnv "PWD");
      checks = flake.checks.x86_64-linux;
    in {
      release = flake.packages.x86_64-linux.example.drvPath;
      helper = checks.test-helper.drvPath;
      fuzz = flake.devShells.x86_64-linux.default.baseline.fuzz.drvPath;
      test = checks.test-example.drvPath;
    }' | from json
}

def feature-graph [project: string] {
    let args = [--impure --file $units_file --argstr project $project]
    let plan = nix build --no-link --print-out-paths ...$args '"example:a".plan' | str trim | open --raw $in | from json
    assert equal ($plan | columns | sort) [dirs "example:a" profiles]
    let graphs = {|| nix eval --json ...$args rebuilds.units | from json | reject release test }
    let original = do $graphs
    "\n" | save -a other/src/lib.rs
    assert equal (do $graphs) $original
    "\n" | save -a test-support/src/lib.rs
    let changed = do $graphs
    for profile in ($original | columns) {
        assert (($changed | get $profile) != ($original | get $profile)) $profile
    }
}

export def test [tmp: path, compare: path, --dynamic, --check-logs] {
    let original = paths
    let flake = open --raw flake.nix
    let configure = {|sets|
        $flake | str replace 'packages = baseline.crates;' $"packages = baseline.crates; baseline.rust.tests.example.extraFeatureSets = ($sets);" | save -f flake.nix
    }
    do $configure '[["typo"]]'
    let bad = nix eval --raw $"($check).drvPath" | complete
    assert ($bad.exit_code != 0 and ($bad.stderr | str contains 'has no feature "typo"')) $bad.stderr

    do $configure '[["a" "base"] ["a"] ["b.c"] ["b.c" "a"] ["a" "b.c" "a"]]'
    if not $dynamic {
        let stale = nix eval --raw $"($check).drvPath" | complete
        assert ($stale.exit_code != 0 and ($stale.stderr | str contains 'extra test feature sets')) $stale.stderr
        mkdir inner/src
        {workspace: {}, package: {name: "inner", version: "0.1.0", edition: "2024"}} | save inner/Cargo.toml
        "fn main() {}\n" | save inner/src/main.rs
        cargo generate-lockfile --offline --manifest-path inner/Cargo.toml
        nix fmt -- --formatters baseline-lock --quiet --no-cache Cargo.lock inner/src/main.rs
        assert (not ("inner/baseline.lock" | path exists))
    }
    let updated = paths
    assert equal ($original | reject test) ($updated | reject test)
    assert ($original.test != $updated.test)
    nix build --no-link $check .#checks.x86_64-linux.test-helper
    if $check_logs {
        let log = nix log $check
        assert equal ($log | lines | where $it =~ 'test config \.\.\. ok' | length) 4
        assert equal ($log | lines | where $it =~ 'test both \.\.\. ok' | length) 1
    }
    let project = $"path:($env.PWD)"
    if $dynamic { feature-graph $project }
    let commands = units compare $project $compare
    assert $commands.ok $commands.report
    let report = units rebuilds $project ($tmp | path join report)
    assert equal ($report."test checks".test-example.features | columns | length) 4
    assert equal $report."example:a"."example lib test" $report."example:a,base"."example lib test"
    assert ($report."example:a"."helper lib" != $report."example:b.c"."helper lib")
    assert equal $report."example:a"."helper lib" $report."example:a,b.c"."helper lib"

    '#[test] fn broken() { panic!("gated test ran"); }' | save -f example/tests/gated.rs
    let changed = units rebuilds $project ($tmp | path join changed)
    assert equal $changed.test."helper lib test" $report.test."helper lib test"
    assert ($changed."example:a,b.c"."example test:gated test" != $report."example:a,b.c"."example test:gated test")
    nix build --no-link .#checks.x86_64-linux.test-helper
    if $check_logs {
        let failed = nix build --no-link $check -L | complete
        assert ($failed.exit_code != 0 and ($failed.stderr | str contains 'gated test ran')) $failed.stderr
    }
}

def main [--dynamic] {
    let root = $env.FILE_PWD | path dirname
    cargo build --release --quiet --manifest-path ($root | path join Cargo.toml) --package baseline-compare
    let tmp = mktemp -d
    try {
        let baseline = with-env {TMPDIR: $tmp} { project snapshot $root }
        mkdir ($tmp | path join workspace)
        do {
            cd ($tmp | path join workspace)
            $env.NIX_CONFIG = ($env.NIX_CONFIG? | default '') + "\nallow-import-from-derivation = false"
            fixture $baseline --dynamic=$dynamic
            test $tmp ($root | path join target release baseline-compare) --dynamic=$dynamic --check-logs
        }
    } finally {
        rm -rf $tmp
    }
}
