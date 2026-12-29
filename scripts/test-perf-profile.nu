#!/usr/bin/env nu

use std/assert
use ../modules/rust/lib/perf-profile.nu [parse-profile summarize differences]
use ../modules/rust/lib/perf-report.nu medians

export def main [] {
    let run = medians [
        {wall: 9000 cpu: 3000 instructions: 25 memory: 12288}
        {wall: 1000 cpu: 2000 instructions: 10 memory: 14336}
        {wall: 2000 cpu: 4000 instructions: 11 memory: 20480}
    ] true
    assert ($run =~ 'wall time +2\.00 ms' and $run =~ 'CPU time +3\.00 ms') $run
    assert ($run =~ 'instructions +11' and $run =~ 'memory +14\.0 MiB') $run

    let result = summarize [
        (parse-profile "# Total Lost Samples: 3\n 5 | 5000000 | app |[.] work \n  2 | 2000000 | lib |[.] work\n" app false)
        (parse-profile "# Total Lost Samples: 0\n 4 | 4000000 | app |[.] work \n 1 | 1000000 | lib |[.] 0x00001234\n" app false)
    ]
    assert ($result.total == 12 and $result.lost == 3)
    assert ($result.rows.count == [9 2 1])
    assert ($result.rows.2.symbol == "[unresolved]")
    assert ((summarize [(parse-profile "# No samples" app false)]).total == 0)
    let new = summarize [(parse-profile "10 | 10000000 | app-aaaaaaaaaaaaaaaa |[.] work\n" app-aaaaaaaaaaaaaaaa false)]
    let diff = differences $result $new
    assert ($diff.delta == [5.5 -1.0 -0.5])
    let stack = parse-profile "1 | 1003009 | app |[.] spin\n# Callers\n 1003009 \n\t a8 spin (/bin/app)\n\t ab parent (/bin/app)\n\n" app true
    assert ($stack.rows.0.symbol == 'spin <- parent')
    let partial = parse-profile "2 | 2006018 | app |[.] spin\n# Callers\n 1003009 \n\t a8 spin (/bin/app)\n\n 1003009 \n\n" app true
    assert (($partial.rows.symbol | sort) == ["[unresolved]" spin])
    assert (($partial.rows.period | math sum) == 2006018)
    assert error { parse-profile "1 | 1003009 | app |[.] spin\n# Callers\n 1003009 \n\t malformed\n\n" app true }
    assert error { parse-profile "2 | 1003009 | app |[.] missing\n# Callers\n" app true }
}
