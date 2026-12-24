const runs = 20
const clear = 3.29
const smallest = 2.0

# Times the workspace's performance tests on another git revision and on the
# working copy, and says whether their time or memory changed.
#
# Performance tests are the tests of crates with `perf = true` in the Nix config.
# They're built with the release profile. Each one runs 20 times on both sides,
# alternating, after all builds have finished.
#
# It prints a line for each test, with the other revision on the left:
#   parse  time 120 ms -> 90.0 ms (-25.0%, faster)  memory 8.00 MiB -> 8.00 MiB (0.0%, no clear change)
#
#   time             median wall time of the whole test, including its setup
#   memory           median peak memory of the test's largest process
#   no clear change  the difference is under 2%, or within the variation
#                    between runs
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
# Exit status: 0 if every test ran, whatever the result, 1 if a build or test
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
        let width = $shared | get test | str length | append 0 | math max
        for test in $shared {
            let others = $old | where id == $test.id | first
            let samples = sample $tmp $crate.sides [$others $test]
            if $samples == null {
                print -e $"  ($test.test) failed"
                $failed = true
                continue
            }
            let time = verdict ($samples | get old.time) ($samples | get new.time) {|value| format-time $value } "faster" "slower"
            let memory = verdict ($samples | get old.memory) ($samples | get new.memory) {|value| format-memory $value } "less" "more"
            print $"  ($test.test | fill --width $width)  time ($time)  memory ($memory)"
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

def sample [tmp: path, sides: list<record>, tests: list<record>]: nothing -> any {
    let time = {|index|
        let test = $tests | get $index
        let result = run-test $tmp ($sides | get $index) $test.file $test.test
        if $result.exit_code != 0 {
            print -e $result.stderr
            null
        } else {
            $result.stdout | parse "{time} {memory}" | into int time memory | first
        }
    }
    mut samples = []
    for round in 0..$runs {
        let order = if $round mod 2 == 0 { [0 1] } else { [1 0] }
        mut row = {}
        for index in $order {
            let result = do $time $index
            if $result == null { return null }
            $row = $row | insert ([old new] | get $index) $result
        }
        if $round > 0 { $samples = $samples | append $row }
    }
    $samples
}

def verdict [old: list<int>, new: list<int>, format: closure, lower: string, higher: string]: nothing -> string {
    let before = $old | math median
    let after = $new | math median
    let change = ($after - $before) / $before * 100
    let count = $old | length
    let wins = $old | each {|a| $new | each {|b| if $b > $a { 1.0 } else if $b == $a { 0.5 } else { 0.0 } } | math sum } | math sum
    let score = ($wins - $count * $count / 2) / (($count * $count * (2 * $count + 1) / 12) | math sqrt)
    let result = if ($score | math abs) < $clear or ($change | math abs) < $smallest {
        "no clear change"
    } else if $change < 0 { $lower } else { $higher }
    let sign = if $change > 0 { "+" } else { "" }
    $"(do $format $before) -> (do $format $after) \(($sign)($change | math round --precision 1)%, ($result))"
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
