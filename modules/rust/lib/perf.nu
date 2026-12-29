const runs = 20

# Compare, list or profile performance tests.
#
#   baseline perf --against REV [test-name-filter]
#   baseline perf --against HEAD parse
#   baseline perf list [filter]
#   baseline perf profile TEST [--runs N]
#
# List and profile use the working copy, with no Git revision required.
# Profile accepts a unique substring or a full name from list. It reports
# where user-space CPU samples landed, not time spent in callers or waiting.
# A warmup detects measured sections. Use --runs to repeat short workloads.
#
# For a comparison, pass a Git revision such as main or HEAD.
# The optional filter matches part of a test name.
# Enable performance tests with baseline.rust.tests.NAME.perf = true; in perSystem.
# Tests use the release profile. Comparisons run 20 times on both sides,
# alternating, after a warmup on each side. Results are medians, revision first.
#
#   wall time        elapsed time
#   CPU time         time on all threads and child processes, including kernel time
#   instructions     user-space instructions only, if the CPU exposes a counter
#   memory           peak memory of the largest process over the whole test
#
# By default the whole test counts. If both revisions use baseline-perf's
# section or section_async, only those sections count toward time and
# instructions. Sections add up. Memory always includes setup.
#
# "no clear change" means the difference is within the variation between runs.
# "below threshold" means a clear difference fell short of the minimum.
# Time needs 2%, instructions 0.1%, and memory both 2% and 1 MiB.
# Linux perf must be allowed to count events. Check kernel.perf_event_paranoid if it can't.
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
def "main perf" [
    test?: string # Only tests with this in their name.
    --against: string # Required. Git revision to compare with.
] {
    if $against == null {
        print -e "Pass --against <revision>, the git revision to compare your working copy with. See --help."
        exit 2
    }
    with-project perf {|tmp config| compare $tmp $config $against $test }
}

def compare [tmp: path, config: record, against: string, filter: oneof<string, nothing>]: nothing -> int {
    let git = $config.git
    let crates = $config.crates
    let root = ^$git rev-parse --show-toplevel | complete
    if $root.exit_code != 0 {
        print -e "Run this in the project's git repository."
        return 2
    }
    let root = $root.stdout | str replace -r '\n$' ''
    let revision = ^$git -C $root rev-parse --verify --quiet --end-of-options $"($against)^{commit}" | complete
    if $revision.exit_code != 0 {
        print -e $"Git has no revision '($against)'."
        return 2
    }
    let revision = $revision.stdout | str trim
    let names = $crates | columns
    let current = $names | each { $"\"($in)\"" } | str join " "
    let query = 'checks: {
      drvs = builtins.listToAttrs (map (name: {
        inherit name;
        value = checks."test-${name}".perf.drvPath or null;
      }) [' + $current + ']);
      crates = builtins.concatMap (key:
        let match = builtins.match "test-(.+)" key;
        in if match != null && (builtins.tryEval (checks.${key} ? perf)).value then match else []
      ) (builtins.attrNames checks);
    }'
    let old = nix eval --json $"git+file://($root | url encode)?rev=($revision)#checks.($system)" --apply $query | from json
    for name in ($old.crates | where { $in not-in $names }) {
        print $"performance test crate ($name) is only in ($against), not compared"
    }
    if ($names | is-empty) {
        if ($old.crates | is-not-empty) { return 0 }
        print -e "No performance test crates. Set baseline.rust.tests.NAME.perf = true; in perSystem."
        return 2
    }
    let missing = $names | where {|name| ($old.drvs | get $name) == null }
    for name in $missing {
        print -e $"($name) isn't a performance test crate in ($against), so it can't be compared."
    }
    let names = $names | where { $in not-in $missing }
    if ($names | is-empty) { return 1 }

    let drvs = $names | each {|name| [($old.drvs | get $name) ($crates | get $name | get binaries)] }
    let built = build-tests $tmp ($drvs | flatten)
    let compared = $names | zip $drvs | each {|pair|
        let sides = $pair.1 | each {|drv| test-side $config $built $pair.0 $drv }
        let tests = $sides | each {|side| tests $tmp $side | where { $filter == null or $filter in $in.id or $filter == $"($pair.0)::($in.id)" } }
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
            if $events == "" { $events = available-events $config.timer }
            let samples = sample $tmp $crate.sides [$others $test] $events
            if $samples == null {
                $failed = true
                continue
            }
            print (report $test.id $samples ("instructions" in $events))
        }
        let ids = $shared | get id
        for test in ($new | where id not-in $ids) { print $"  ($test.id) isn't in ($against), not compared" }
        for test in ($old | where id not-in $ids) { print $"  ($test.id) is only in ($against), not compared" }
    }
    if $failed { 1 } else { 0 }
}

def build-tests [tmp: path, drvs: list<string>] {
    let outputs = $drvs | uniq | each { $in + "^out" }
    nix build --json --out-link ($tmp | path join tests) ...$outputs
    | from json | each { [$in.drvPath ($in.outputs.out | path expand)] } | into record
}

def test-side [config: record, built: record, crate: string, drv: string] {
    {binaries: ($built | get $drv) env: ($config.crates | get $crate | get env) timer: $config.timer}
}

def run-test [tmp: path, side: record, ...args: string]: nothing -> record {
    let dir = mktemp -d --tmpdir-path $tmp
    let home = $dir | path join home
    mkdir $home
    let result = ^env -i $"HOME=($home)" $"TMPDIR=($dir)" ...$side.env $side.timer $side.binaries ...$args | complete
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
            {id: $"($binary.target.kind):($binary.target.name)::($row.test)" file: $binary.file test: $row.test}
        }
    } | flatten
}

def counters [output: string]: nothing -> record {
    $output
    | parse -r '(?m)^ *(?<value>[\d.]+) +(?<event>duration_time|task-clock-ns|instructions|KiB)\b'
    | where { $in.event not-in [instructions task-clock-ns] or $in.value != "0" }
    | reduce --fold {} {|row counts| $counts | insert $row.event $row.value }
}

def available-events [time_test: path]: nothing -> string {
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

def reading [counts: record]: nothing -> record {
    if $counts.task-clock-ns? == null {
        error make {msg: "perf didn't count CPU time. Check kernel.perf_event_paranoid."}
    }
    {
        wall: (($counts.duration_time | into int) / 1000)
        cpu: (($counts.task-clock-ns | into int) / 1000)
        instructions: (if $counts.instructions? != null { $counts.instructions | into int })
        memory: ($counts.KiB | into int)
    }
}

def sample [tmp: path, sides: list<record>, tests: list<record>, events: string]: nothing -> any {
    let labels = ["the comparison revision" "the working copy"]
    let run = {|index mode|
        let test = $tests | get $index
        let result = measure $tmp ($sides | get $index) $test $events $mode
        if $result == null {
            print -e $"  ($test.id) failed in ($labels | get $index)"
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
            if $mode == "sections" and $result.duration_time == "0" {
                print -e $"  ($tests.0.id) failed in ($labels | get $index): no section measured on run ($round)"
                return null
            }
            $row = $row | insert ([old new] | get $index) (reading $result)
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
