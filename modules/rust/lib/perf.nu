const runs = 20
const clear = 3.29
const instruction_floor = 0.1

# Compare performance tests on another git revision and the working copy.
#
# Performance tests are the tests of crates with `perf = true` in the Nix config.
# They're built with the release profile. Each test runs 20 times on both sides,
# alternating, after a warmup on each side. Results are medians, revision first.
#
#   wall time        elapsed time
#   CPU time         time on all threads and child processes, including kernel time
#   instructions     user-space instructions only, if the CPU exposes a counter
#   memory           peak memory of the largest process over the whole test
#
# By default the whole test counts, including setup. If both revisions mark
# sections with BASELINE_PERF_CONTROL and BASELINE_PERF_ACK, only those sections
# count toward time and instructions. Sections add up. Memory always includes
# setup. See the README for the protocol.
#
# "no clear change" means the difference is within the variation between runs
# or below 2% for time and memory or 0.1% for instructions. Linux perf must be
# allowed to count events. Check kernel.perf_event_paranoid if it can't.
#
# If both sides build the same test binaries, it prints "unchanged" and times
# nothing. A test that only one side has is listed without a time. Tests marked
# #[ignore] are skipped. When a test fails, it prints the test's output and goes
# on with the next test.
#
# Tests run directly on this machine, even with `vm = true`, in a temporary HOME
# and working directory. Both sides get the programs and environment variables
# from the working copy's Nix config. Files that Git doesn't track aren't in the
# working copy's build.
#
# Exit status: 0 for a completed comparison, 1 if a build, test or measurement
# failed, 2 for invalid arguments.
def main [
    test?: string # Only tests with this in their name.
    --against: string # Required. Git revision to compare with.
] {
    if $against == null {
        print -e "Pass --against <revision>, the git revision to compare your working copy with. See --help."
        exit 2
    }
    let root = ^$git rev-parse --show-toplevel | complete
    if $root.exit_code != 0 {
        print -e "Run this in the project's git repository."
        exit 2
    }
    let root = $root.stdout | str trim
    let revision = ^$git -C $root rev-parse --verify --quiet --end-of-options $"($against)^{commit}" | complete
    if $revision.exit_code != 0 {
        print -e $"Git has no revision '($against)'."
        exit 2
    }

    let tmp = mktemp -d
    let status = try {
        compare $tmp $root ($revision.stdout | str trim) $against $test
    } finally {
        rm -rf $tmp
    }
    exit $status
}

def compare [tmp: path, root: path, revision: string, against: string, filter: oneof<string, nothing>]: nothing -> int {
    let names = $crates | columns
    let checks = $names | each { $"\"($in)\"" } | str join " "
    let old = nix eval --json $"git+file://($root)?rev=($revision)#checks.($system)" --apply $"checks: builtins.listToAttrs \(map \(name: {inherit name; value = checks.\"test-${name}\".perf.drvPath or null;}) [($checks)])" | from json
    let missing = $names | where {|name| ($old | get $name) == null }
    for name in $missing {
        print -e $"($name) isn't a performance test crate in ($against), so it can't be compared."
    }
    let names = $names | where { $in not-in $missing }
    if ($names | is-empty) { return 1 }

    let drvs = $names | each {|name| [($old | get $name) ($crates | get $name | get binaries)] }
    let built = nix build --json --out-link ($tmp | path join tests) ...($drvs | flatten | uniq | each { $in + "^out" }) | from json
    let compared = $names | zip $drvs | each {|pair|
        let settings = $crates | get $pair.0
        let binaries = $pair.1 | each {|drv| $built | where drvPath == $drv | first | get outputs.out | path expand }
        let sides = $binaries | each {|path| {binaries: $path env: $settings.env} }
        let tests = $sides | each {|side| tests $tmp $side | where { $filter == null or $filter in $in.test } }
        {name: $pair.0 sides: $sides tests: $tests}
    }
    if ($compared | all { ($in.tests | flatten | is-empty) }) {
        print -e (if $filter == null { "There are no performance tests." } else { $"No performance test has '($filter)' in its name." })
        return 2
    }

    mut failed = false
    mut events = ""
    for crate in $compared {
        if ($crate.tests | flatten | is-empty) { continue }
        print $"($crate.name), ($against) -> working copy"
        if $crate.sides.0 == $crate.sides.1 {
            print "  unchanged: both build the same test binaries"
            continue
        }
        let old = $crate.tests.0
        let new = $crate.tests.1
        let known = $old | get id
        let shared = $new | where id in $known
        for test in $shared {
            let others = $old | where id == $test.id | first
            if $events == "" { $events = available-events }
            let samples = sample $tmp $crate.sides [$others $test] $events
            if $samples == null {
                $failed = true
                continue
            }
            report $test.test $samples ("instructions" in $events)
        }
        let ids = $shared | get id
        for test in ($new | where id not-in $ids) { print $"  ($test.test) isn't in ($against), not compared" }
        for test in ($old | where id not-in $ids) { print $"  ($test.test) is only in ($against), not compared" }
    }
    if $failed { 1 } else { 0 }
}

def run-test [tmp: path, side: record, ...args: string]: nothing -> record {
    let dir = mktemp -d --tmpdir-path $tmp
    let home = $dir | path join home
    mkdir $home
    let result = ^env -i $"HOME=($home)" $"TMPDIR=($dir)" ...$side.env $time_test $side.binaries ...$args | complete
    rm -rf $dir
    $result
}

def tests [tmp: path, side: record]: nothing -> table<id: string, file: string, test: string> {
    open ($side.binaries | path join tests.json) | transpose file target | each {|binary|
        let list = run-test $tmp $side $binary.file
        if $list.exit_code != 0 {
            error make {msg: $"($binary.target.name) can't list its tests:\n($list.stderr)"}
        }
        $list.stdout | lines | parse "{test}: test" | each {|row|
            {id: $"($binary.target.kind) ($binary.target.name) ($row.test)" file: $binary.file test: $row.test}
        }
    } | flatten
}

def counters [output: string]: nothing -> record {
    $output
    | parse -r '(?m)^ *(?<value>[\d.]+) +(?<event>duration_time|task-clock-ns|instructions|seconds time elapsed|KiB)\b'
    | where { $in.event not-in [instructions task-clock-ns] or $in.value != "0" }
    | reduce --fold {} {|row counts| $counts | insert $row.event $row.value }
}

def available-events []: nothing -> string {
    let events = "duration_time,software/config=1,name=task-clock-ns/"
    let all = $"($events),instructions:u"
    let probe = ^env -i $time_test $all | complete
    if $probe.exit_code == 0 {
        let counts = counters $probe.stdout
        if $counts.task-clock-ns? != null and $counts.instructions? != null { return $all }
    }
    let probe = ^env -i $time_test $events | complete
    if $probe.exit_code != 0 or (counters $probe.stdout).task-clock-ns? == null {
        error make {msg: $"perf can't count CPU time. Check kernel.perf_event_paranoid.\n($probe.stderr)"}
    }
    print -e "perf can't count user-space instructions. Omitting instructions."
    $events
}

def measure [tmp: path, side: record, test: record, events: string, mode: string]: nothing -> any {
    let result = run-test $tmp $side $test.file $test.test $events $mode
    if $result.exit_code == 2 {
        error make {msg: $"perf failed. Check kernel.perf_event_paranoid.\n($result.stderr)"}
    }
    if $result.exit_code != 0 {
        print -e $result.stderr
        return null
    }
    counters $result.stdout
}

def reading [counts: record, mode: string]: nothing -> record {
    if $mode == "sections" and $counts.duration_time == "0" {
        error make {msg: "The test didn't measure a section on every run."}
    }
    if $counts.task-clock-ns? == null {
        error make {msg: "perf didn't count CPU time. Check kernel.perf_event_paranoid."}
    }
    let wall = if $mode == "sections" {
        ($counts.duration_time | into int) / 1000
    } else {
        ($counts."seconds time elapsed" | into float) * 1000000
    }
    {
        wall: $wall
        cpu: (($counts.task-clock-ns | into int) / 1000)
        instructions: (if $counts.instructions? != null { $counts.instructions | into int })
        memory: ($counts.KiB | into int)
    }
}

def sample [tmp: path, sides: list<record>, tests: list<record>, events: string]: nothing -> any {
    let run = {|index mode|
        let test = $tests | get $index
        let result = measure $tmp ($sides | get $index) $test $events $mode
        if $result == null {
            let side = if $index == 0 { "the comparison revision" } else { "the working copy" }
            print -e $"  ($test.test) failed in ($side)"
        }
        $result
    }
    let old = do $run 0 sections
    if $old == null { return null }
    let new = do $run 1 sections
    if $new == null { return null }
    let sectioned = [$old $new] | where duration_time != "0" | length
    let mode = if $sectioned == 2 { "sections" } else { "whole" }

    mut samples = []
    for round in 1..$runs {
        let order = if $round mod 2 == 0 { [0 1] } else { [1 0] }
        mut row = {}
        for index in $order {
            let result = do $run $index $mode
            if $result == null { return null }
            $row = $row | insert ([old new] | get $index) (reading $result $mode)
        }
        $samples = $samples | append $row
    }
    let scope = match $sectioned {
        0 => "whole test"
        1 => "whole test, only one revision used sections"
        2 => "sections"
    }
    {scope: $scope old: ($samples | get old) new: ($samples | get new)}
}

def report [name: string, samples: record, instructions: bool] {
    let old = $samples.old
    let new = $samples.new
    print $"  ($name) \(($samples.scope))"
    print $"    wall time     (verdict $old.wall $new.wall {|v| format-time $v } faster slower)"
    print $"    CPU time      (verdict $old.cpu $new.cpu {|v| format-time $v } less more)"
    if null not-in $old.instructions and null not-in $new.instructions {
        let format = {|v| $v | math round | into string --group-digits }
        print $"    instructions  (verdict $old.instructions $new.instructions $format fewer more $instruction_floor)"
    } else if $instructions {
        print -e $"($name): perf couldn't count instructions on every run. Omitting instructions."
    }
    print $"    memory        (verdict $old.memory $new.memory {|v| format-memory $v } less more)"
}

def verdict [old: list<number>, new: list<number>, format: closure, lower: string, higher: string, smallest: float = 2.0]: nothing -> string {
    let before = $old | math median
    let after = $new | math median
    let change = ($after - $before) / $before * 100
    let count = $old | length
    let wins = $old | each {|a| $new | each {|b| if $b > $a { 1.0 } else if $b == $a { 0.5 } else { 0.0 } } | math sum } | math sum
    let score = ($wins - $count * $count / 2) / (($count * $count * (2 * $count + 1) / 12) | math sqrt)
    let result = if ($score | math abs) < $clear or ($change | math abs) < $smallest {
        "no clear change"
    } else if $change < 0 { $lower } else { $higher }
    let rounded = $change | math round --precision 1
    let delta = if $rounded == 0 { "0.0" } else if $rounded > 0 { $"+($rounded)" } else { $rounded }
    $"(do $format $before) -> (do $format $after) \(($delta)%, ($result))"
}

def digits [value: number]: nothing -> string {
    let precision = if $value < 10 { 2 } else if $value < 100 { 1 } else { 0 }
    $value | into string --decimals $precision
}

def format-time [micros: number]: nothing -> string {
    if $micros < 1000 { $"(digits $micros) µs" } else if $micros < 1000000 { $"(digits ($micros / 1000)) ms" } else { $"(digits ($micros / 1000000)) s" }
}

def format-memory [kibibytes: number]: nothing -> string {
    $"(digits ($kibibytes / 1024)) MiB"
}
