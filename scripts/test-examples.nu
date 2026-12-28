#!/usr/bin/env nu

use std assert
use project.nu
use units.nu

const member = "crate-0001"

def example [tmp: path, body: string, --dynamic]: nothing -> record {
    $body | save -f $"crates/($member)/examples/probe.rs"
    project relock
    let cargo = with-env {RUSTC_BOOTSTRAP: '1'} {
        cargo test --offline --no-run --package $member --target-dir ($tmp | path join target) | complete
    }
    let paths = if $dynamic { (units generated $env.PWD).paths } else { units paths $env.PWD }
    let check = nix build --no-link $".#checks.x86_64-linux.test-($member)" | complete
    {cargo: $cargo check: $check paths: $paths}
}

def output [drv: path]: nothing -> string {
    nix build --no-link --print-out-paths $"($drv)^out" | str trim
}

def main [--dynamic] {
    let root = $env.FILE_PWD | path dirname
    let baseline = project snapshot $root
    cargo build --release --quiet --manifest-path ($root | path join Cargo.toml) --package baseline-gen
    let tmp = mktemp -d
    try {
        let dir = $tmp | path join workspace
        project generate ($root | path join target release) $baseline $dir 0 2 --dynamic=$dynamic
        do {
            cd $dir
            mkdir $"crates/($member)/examples"

            let passing = example $tmp 'fn main() { panic!("the example ran"); }' --dynamic=$dynamic
            assert ($passing.cargo.exit_code == 0) $passing.cargo.stderr
            assert ($passing.check.exit_code == 0) $passing.check.stderr
            let bundle = output ($passing.paths.tests | get $member)
            let built = output ($passing.paths.test | get $"($member) example:probe")
            assert ($built not-in (nix path-info --recursive $bundle | lines)) 'the test bundle retained an example'
            assert (not ((open --raw ($bundle | path join tests.json)) | str contains probe)) 'an example was listed as a test'

            let failing = example $tmp '#[link(name = "baseline_missing")]
unsafe extern "C" {
    fn missing();
}

fn main() {
    unsafe { missing() }
}' --dynamic=$dynamic
            for run in [cargo check] {
                let result = $failing | get $run
                assert ($result.exit_code != 0) $"($run) passed an example with a missing library"
                assert ($result.stderr | str contains 'baseline_missing') $result.stderr
            }
            assert ($failing.paths.tests.crate-0000 == $passing.paths.tests.crate-0000) 'an example invalidated another member'
        }
    } finally {
        rm -rf $tmp
    }
}
