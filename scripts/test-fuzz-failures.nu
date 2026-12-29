#!/usr/bin/env nu

use std/assert

const fuzz = path self ../modules/rust/lib/fuzz.nu
const cli = path self ../modules/rust/lib/cli.nu

def fixture [] {
    'const system = "x86_64-linux"
' + (open --raw $cli) + (open --raw $fuzz) | save baseline
    {runners: {}, workspace: "suite", enabled: ["example"], vm: {cores: 1 memSize: 512}, engine: "engine"} | save config.json

    mkdir bin
    let header = $"#!($nu.current-exe) -n\n"
    $header + 'def --wrapped main [...args] {
    if ($args | last | str ends-with ".baseline.fuzz") {
        print ($env.PWD | path join config.json)
    } else {
        print $env.PWD
    }
}' | save bin/nix
    $header + 'def --wrapped main [...args: string] {
    $"($args.1)\n" | save --append $env.ROOTS
    exit ($env.ROOT_STATUS | into int)
}' | save bin/nix-store
    $header + 'def --wrapped main [command: string ...args] {
    if $command == "check" {
        if ($env.REPORT | is-not-empty) { print --raw $env.REPORT }
        exit ($env.CHECK_STATUS | into int)
    }
    if $command == "log" and $args == ["run-1"] {
        print "test output"
        exit ($env.LOG_STATUS | into int)
    }
    exit 2
}' | save bin/rewind
    chmod +x bin/nix bin/nix-store bin/rewind
}

def recording [id: string, schedule: int, violations: list<any>] {
    {id: $id dir: ($env.PWD | path join $id) schedule: $schedule violations: $violations}
}

def fuzz [report: any, --check: int = 1, --root: int = 0, --log: int = 0] {
    rm -f roots
    $env.PATH = $env.PATH | prepend ($env.PWD | path join bin)
    $env.ROOTS = $env.PWD | path join roots
    $env.REPORT = if $report == null { "" } else { $report | to json --raw }
    $env.CHECK_STATUS = $check | into string
    $env.ROOT_STATUS = $root | into string
    $env.LOG_STATUS = $log | into string
    let result = nu -n baseline fuzz --schedules 3 | complete
    $result | insert roots (if ("roots" | path exists) { open --raw roots | lines } else { [] })
}

def summary [result: record] {
    $result.stderr | lines | where { not ($in | str starts-with "warning: ") }
}

def cases [] {
    let rewind = $env.PWD | path join bin rewind
    let crash = {step: 42 property: no-crash why: SIGSEGV}
    let base = recording run-0 0 []
    let found = recording run-1 1 [$crash]
    let original = ["example, schedule 1, step 42: no-crash: SIGSEGV" $"Replay example: ($rewind) replay run-1"]
    let narrowed = {
        schedule: 1 from: 30 until: 35 deciding_step: 34
        passing: (recording run-3 1 [] | select id dir)
        failing: (recording run-2 1 [] | select id dir)
        violations: [{step: 40 property: exit-zero why: "ended exited:1"} {step: null property: no-orphans why: "left sleep"}]
    }
    let bad_base = recording run-1 0 [$crash]
    let passing = recording run-4 2 []
    [
        {
            name: "no narrowing"
            report: {sometimes_never: [] schedules: [$base $found] narrowed: null}
            summary: $original
            roots: [run-1]
        }
        {
            name: "narrowed failure"
            report: {sometimes_never: [] schedules: [$base $found] narrowed: $narrowed}
            summary: [
                ...$original
                "example, schedule 1 fails when only steps 30-34 are perturbed. Step 34 decides it."
                "example, schedule 1 narrowed, step 40: exit-zero: ended exited:1"
                "example, schedule 1 narrowed: no-orphans: left sleep"
                $"Replay example, narrowed failing run: ($rewind) replay run-2"
            ]
            roots: [run-1 run-2]
        }
        {
            name: "narrowed to one step"
            report: {sometimes_never: [] schedules: [$base $found] narrowed: ($narrowed | update from 34 | update violations [])}
            summary: [
                ...$original
                "example, schedule 1 fails when only step 34 is perturbed. Step 34 decides it."
                $"Replay example, narrowed failing run: ($rewind) replay run-2"
            ]
            roots: [run-1 run-2]
        }
        {
            name: "no shorter window fails"
            report: {sometimes_never: [] schedules: [$base $found] narrowed: ($narrowed | update failing ($found | select id dir) | update violations [$crash])}
            summary: [
                ...$original
                "example, schedule 1 fails when only steps 30-34 are perturbed. Step 34 decides it."
            ]
            roots: [run-1]
        }
        {
            name: "schedule 0 fails and another passes"
            report: {
                sometimes_never: []
                schedules: [$bad_base $passing]
                narrowed: ($narrowed | update schedule 2 | update failing ($bad_base | select id dir) | update violations [$crash])
            }
            summary: [
                "example, schedule 0, step 42: no-crash: SIGSEGV"
                $"Replay example: ($rewind) replay run-1"
                "example, schedule 2 passes when only steps 30-34 are perturbed. Step 34 decides it."
                $"Replay example, narrowed passing run: ($rewind) replay run-3"
            ]
            roots: [run-1 run-3]
        }
    ]
}

def test [dir: path] {
    cd $dir
    fixture
    for case in (cases) {
        for status in [[root log]; [0 3] [4 0] [4 3] [0 0]] {
            let result = fuzz $case.report --root $status.root --log $status.log
            assert equal $result.exit_code 1 $"($case.name): ($result.stderr)"
            assert ($result.stdout | str contains "test output") $result.stdout
            assert equal (summary $result) [...$case.summary "Failed: example"] $case.name
            let roots = $case.roots | each { [$dir $in baseline-rewind] | path join }
            assert equal $result.roots $roots $case.name
            for root in $roots {
                let warning = $"could not create GC root ($root). Replay before Nix garbage collection"
                assert (($result.stderr | str contains $warning) == ($status.root != 0)) $result.stderr
            }
            assert (($result.stderr | str contains "could not read log for run-1") == ($status.log != 0)) $result.stderr
        }
    }

    let passed = fuzz {sometimes_never: [rare] schedules: [(recording run-0 0 [])] narrowed: null} --check 0
    assert equal $passed.exit_code 0 $passed.stderr
    assert equal ($passed.stderr | lines) ["warning: example: no schedule satisfied sometimes 'rare'"]
    assert equal $passed.roots []

    let broken = fuzz null --check 2
    assert equal $broken.exit_code 2 $broken.stderr
    assert equal ($broken.stderr | lines) []
}

def main [] {
    let tmp = mktemp -d
    try {
        test $tmp
    } finally {
        rm -rf $tmp
    }
}
