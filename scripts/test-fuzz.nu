#!/usr/bin/env nu

use std assert
use project.nu

def fixture [dir: path] {
    let baseline = project snapshot $env.PWD
    let sdk = nix eval --raw --impure --expr '(builtins.getFlake (toString ./.)).inputs.rewind.outPath' | path join sdk rust
    cargo build --release --quiet --package baseline-gen
    project generate ($env.PWD | path join target release) $baseline $dir 0 3 --dynamic
    cd $dir
    cp -r $sdk sdk
    chmod -R u+w sdk
    open --raw Cargo.toml | str replace '[workspace]' "[workspace]\nexclude = [\"sdk\"]" | save -f Cargo.toml
    '
[dev-dependencies]
rewind-sdk = { path = "../../sdk" }
' | save -a crates/crate-0000/Cargo.toml
    mkdir crates/crate-0000/tests
    r#'use std::os::unix::process::ExitStatusExt;
use std::process::Command;

#[test]
fn silent_failures() {
    let crash = Command::new("sh").args(["-c", "kill -SEGV $$"]).status().unwrap();
    assert_eq!(crash.signal(), Some(11));
    let mut child = Command::new("sleep").arg("100").spawn().unwrap();
    assert!(child.try_wait().unwrap().is_none());
    rewind_sdk::always!(false, "invalid-balance");
}
'# | save crates/crate-0000/tests/properties.rs
    open --raw flake.nix | str replace 'packages = crates;' 'packages = crates;
            baseline.rust.tests.crate-0001.fuzz = false;
            baseline.rust.tests.crate-0002.perf = true;' | save -f flake.nix
    project relock
}

def test [dir: path] {
    let r = nix run $"path:($dir)#fuzz" -- --schedules 1 | complete
    assert ($r.exit_code == 1) $r.stderr
    assert ($r.stdout | str contains 'silent_failures ... ok') $r.stdout
    for excluded in [crate-0001 crate-0002] {
        assert (not ($r.stdout | str contains $"Fuzzing ($excluded)")) $r.stdout
    }
    for violation in ['no-crash:' 'no-orphans:' 'sdk: always "invalid-balance" failed'] {
        assert ($r.stderr | str contains $violation) $r.stderr
    }
    let replay = $r.stderr | lines | parse 'Replay crate-0000: {program} replay {id}' | first
    let package = $replay.program | path dirname | path dirname
    let run = $env.REWIND_HOME | path join runs $replay.id
    let roots = nix-store --query --roots $package
    assert ($roots | str contains $run) $roots
    rm -rf $dir
    let result = ^($replay.program) replay $replay.id
    assert ($result | str contains 'identical to the recording') $result
    ^($replay.program) remove $replay.id
    assert (not ($run | path exists))
}

def main [] {
    cd ($env.FILE_PWD | path dirname)
    let tmp = mktemp -d
    try {
        $env.REWIND_HOME = $tmp | path join rewind
        let dir = $tmp | path join workspace
        fixture $dir
        test $dir
    } finally {
        rm -rf $tmp
    }
}
