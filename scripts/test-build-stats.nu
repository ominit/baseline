#!/usr/bin/env nu

use std/assert
use build-stats.nu
use perf.nu

const file = path self test-build-stats/graph.nix

def closure [revision: string, names: list<string>]: nothing -> record {
    let drvs = nix eval --json --impure --file $file --apply $"graph: builtins.mapAttrs \(_: drv: drv.drvPath\) \(graph { revision = \"($revision)\"; }\)" | from json | select ...$names
    {drvs: $drvs graph: (perf derivations ($drvs | values) {})}
}

def incremental [names: list<string>]: nothing -> list<any> {
    let before = closure before $names
    let after = closure after $names
    perf incremental [$before.graph $after.graph] | zip [$before.drvs $after.drvs] | each {|side|
        {graph: $side.0 drvs: $side.1 targets: (perf rebuild-targets $side.0)}
    }
}

def rebuild [side: record, name: string]: nothing -> any {
    $side.graph | where drv == ($side.drvs | get $name) | first | get rebuild
}

def longest-chain [side: record]: nothing -> duration {
    build-stats critical-path $side.graph ($side.targets | each { [$in 1sec] } | into record)
}

def shared-output [] {
    let sides = incremental [first second firstBinary secondBinary firstPackage secondPackage plain vendored]
    for side in $sides {
        assert ((rebuild $side first) != (rebuild $side second)) 'libraries with the same output share a rebuild'
        assert equal (rebuild $side firstBinary) null
        assert equal (rebuild $side secondBinary) null
        assert equal (rebuild $side firstPackage) (rebuild $side secondPackage)
        assert equal (rebuild $side plain) $side.drvs.plain
        assert ($side.drvs.vendored not-in $side.graph.drv) 'a fixed-output edit rebuilt a derivation with the same output path'
        assert equal ($side.targets | length) 4
        assert equal (longest-chain $side) 2sec

        let result = build-stats measure ($side.targets | each { $in + "^*" }) --rebuild
        assert equal ($result.times | columns | sort) ($side.targets | sort)
    }
    assert equal ($sides.0.targets | where { $in in $sides.1.targets }) []
}

def everything-reused [] {
    for side in (incremental [normalized]) {
        assert equal ($side.graph | length) 1
        assert equal $side.targets []
        assert equal (longest-chain $side) 0sec
        assert equal (perf build-sample $side.graph | get build) 0sec
    }
}

def unchanged [] {
    let closure = (closure before [first plain]).graph
    for graph in (perf incremental [$closure $closure]) {
        assert equal $graph []
        assert equal (perf rebuild-targets $graph) []
        let sample = perf build-sample $graph
        assert equal [$sample.wall $sample.build $sample."critical path"] [0sec 0sec 0sec]
    }
}

def main [] {
    shared-output
    everything-reused
    unchanged
}
