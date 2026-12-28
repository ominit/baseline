#!/usr/bin/env nu

use std assert

const fuzz = path self ../modules/rust/lib/fuzz.nu

def fixture [] {
    'const runners = {}
const workspace = "suite"
const workspace_crates = ["example"]
const vm = {cores: 1 memSize: 512}
const engine = "engine"
' + (open --raw $fuzz) | save fuzz.nu

    mkdir bin
    let header = $"#!($nu.current-exe) -n\n"
    $header + 'print $env.PWD' | save bin/nix
    $header + 'exit ($env.ROOT_STATUS | into int)' | save bin/nix-store
    $header + 'def --wrapped main [command: string ...args] {
    if $command == "check" {
        let violation = {step: 42 property: no-crash why: SIGSEGV}
        let failure = {schedule: 1 id: run-1 dir: $env.PWD violations: [$violation]}
        print ({sometimes_never: [] schedules: [{schedule: 0 violations: []} $failure]} | to json)
        exit 1
    }
    if $command == "log" and $args == ["run-1"] {
        print "test output"
        exit ($env.LOG_STATUS | into int)
    }
    exit 2
}' | save bin/rewind
    chmod +x bin/nix bin/nix-store bin/rewind
}

def test [dir: path] {
    cd $dir
    fixture
    $env.PATH = $env.PATH | prepend ($dir | path join bin)
    for case in [[root log]; [0 3] [4 0] [4 3] [0 0]] {
        $env.ROOT_STATUS = $case.root | into string
        $env.LOG_STATUS = $case.log | into string
        let result = nu -n fuzz.nu --schedules 2 | complete
        assert ($result.stdout | str contains "test output") $result.stdout
        for line in [
            "example, schedule 1, step 42: no-crash: SIGSEGV"
            $"Replay example: ($dir)/bin/rewind replay run-1"
            "Failed: example"
        ] {
            assert ($line in ($result.stderr | lines)) $"Missing '($line)' in stderr:\n($result.stderr)"
        }
        let warning = $"could not create GC root ($dir)/baseline-rewind. Replay before Nix garbage collection"
        assert (($result.stderr | str contains $warning) == ($case.root != 0)) $result.stderr
        assert (($result.stderr | str contains "could not read log for run-1") == ($case.log != 0)) $result.stderr
        assert ($result.exit_code == 1) $result.stderr
    }
}

def main [] {
    let tmp = mktemp -d
    try {
        test $tmp
    } finally {
        rm -rf $tmp
    }
}
