#!/usr/bin/env nu

use std/assert
use perf.nu
use project.nu
use rebuilds/explain.nu

const command = path self rebuilds.nu

def commit [message: string] {
    git add --all
    git -c user.name=test -c user.email=test@example.com commit --quiet --message $message
}

def report [revision: string = "HEAD"] {
    let result = nu $command $env.PWD --against $revision | complete
    assert ($result.exit_code == 0) $result.stderr
    print $result.stdout
    $result.stdout
}

def test-check-source [tmp: path] {
    let old = $tmp | path join old-source
    let new = $tmp | path join new-source
    let advisory = $tmp | path join advisory-source
    mkdir $old $new $advisory
    'fn probe() {}' | save ($new | path join lib.rs)
    let deny = {|src| {env: {src: $src} sources: [$advisory $src] drvs: []} }
    let changes = [{group: checks key: deny before: old after: new}]
    let causes = explain causes $changes {old: (do $deny $old) new: (do $deny $new)}
    assert equal $causes.reason ["source: lib.rs"]
}

def test [--dynamic] {
    git init --quiet
    commit 'Initial workspace'
    'not tracked' | save crates/crate-0003/notes
    assert ((report) | str contains 'No unit or check derivations changed.')
    rm crates/crate-0003/notes

    let flake = open --raw flake.nix
    $flake | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.tests.crate-0009.env.TEST_PROBE = "probe-value";' | save -f flake.nix
    let env_report = report
    assert ($env_report | str contains 'test checks: 1 of 10 changed')
    assert ($env_report | str contains "test environment: TEST_PROBE\n    test-crate-0009")
    assert (not ($env_report | str contains 'probe-value'))
    assert (not ($env_report | str contains 'test: '))
    assert (not ($env_report | str contains 'release: '))

    $flake | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.tests.crate-0009.inputs = [pkgs.git];
            baseline.rust.tests.crate-0001.vm = true;' | save -f flake.nix
    let runner = report
    assert ($runner | str contains 'test checks: 2 of 10 changed')
    assert ($runner | str contains "test inputs changed\n    test-crate-0009")
    assert ($runner | str contains "test VM enabled\n    test-crate-0001")
    $flake | save -f flake.nix

    let file = 'crates/crate-0003/tests/report.rs'
    let original = open --raw $file
    $"\nconst _: &str = \"(random uuid)\";\n" | save --append $file
    let edited = report
    assert ($edited | str contains $"source: ($file)")
    let pending = if $dynamic { 'deferred' } else { 'would build' }
    assert ($edited | str contains $"release: 7 of 27 changed \(7 ($pending)\)")
    assert ($edited | str contains 'dependent units: 6 in crate-0005, crate-0006, crate-0007, crate-0008')
    assert ($edited | str contains 'test: 18 of 44 changed')
    assert ($edited | str contains 'clippy, doc, treefmt')
    assert ($edited | str contains 'test checks: 5 of 10 changed')
    assert ($edited | str contains "test bundle changed\n    test-crate-0003, test-crate-0005, test-crate-0006, test-crate-0007, test-crate-0008")
    nix build --no-link .#crate-0003
    let built = report
    assert ($built | str contains $"release: 7 of 27 changed \(1 local, 6 ($pending)\)")
    $original | save -f $file

    let member = 'crates/crate-0009/Cargo.toml'
    open --raw $member | str replace 'default = []' 'default = ["f0"]' | save -f $member
    if not $dynamic { nix fmt -- --formatters baseline-lock --quiet }
    commit 'Enable f0'
    let features = report HEAD^
    assert ($features | str contains 'features: +f0')
    assert ($features | str contains 'features: +f1')
    assert ($features | str contains "added\n    crate-0009 bin:crate-0009-b1")

    open --raw $member | str replace 'default = ["f0"]' 'default = []' | save -f $member
    if not $dynamic { nix fmt -- --formatters baseline-lock --quiet }
    let removed = report
    assert ($removed | str contains "removed\n    crate-0009 bin:crate-0009-b1")
    assert ($removed | str contains 'features: -f0')

    open --raw flake.nix | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.crates.crate-0009.env.REBUILD_PROBE = "probe-value";' | save -f flake.nix
    open --raw Cargo.toml | str replace 'codegen-units = 1' 'codegen-units = 2' | save -f Cargo.toml
    if not $dynamic { nix fmt -- --formatters baseline-lock --quiet }
    let settings = report HEAD^
    assert ($settings | str contains 'profile: codegen_units')
    assert ($settings | str contains 'environment: REBUILD_PROBE')
    assert (not ($settings | str contains 'probe-value'))
}

def main [--dynamic] {
    let root = $env.FILE_PWD | path dirname
    let baseline = project snapshot $root
    assert error { perf invalid-paths [$baseline] --store 'unsupported://' }
    cargo build --release --quiet --manifest-path ($root | path join Cargo.toml) --package baseline-gen
    let tmp = mktemp -d
    try {
        test-check-source $tmp
        let dir = $tmp | path join project
        project generate ($root | path join target release) $baseline $dir 0 10 --dynamic=$dynamic
        do {
            cd $dir
            test --dynamic=$dynamic
        }
    } finally {
        rm -rf $tmp
    }
}
