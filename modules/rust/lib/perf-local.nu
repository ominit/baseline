# List the working copy's performance tests by crate, target and test name.
def "main perf list" [filter?: string] {
    with-project perf {|tmp config| local-tests $tmp $config $filter null }
}

# Sample a single release test's user-space CPU hotspots in the working copy.
def "main perf profile" [
    test?: string # A full name from baseline perf list or a unique substring.
    --runs: int = 1 # Record this many runs after the warmup.
] {
    if $runs < 1 or ($test | is-empty) {
        print -e "Usage: baseline perf profile TEST [--runs N]. Choose one test and a positive run count."
        exit 2
    }
    with-project perf {|tmp config| local-tests $tmp $config $test $runs }
}

def local-tests [tmp: path, config: record, filter: oneof<string, nothing>, repeats: oneof<int, nothing>]: nothing -> int {
    if ($config.crates | is-empty) {
        print -e "No performance test crates. Set baseline.rust.tests.NAME.perf = true; in perSystem."
        return 2
    }
    let built = build-tests $tmp ($config.crates | values | get binaries)
    let matches = $config.crates | items {|name settings|
        let side = test-side $config $built $name $settings.binaries
        tests $tmp $side | each {|test|
            let id = $"($name)::($test.id)"
            if $filter == null or $filter in $id { {id: $id test: $test side: $side} }
        }
    } | flatten
    if ($matches | is-empty) {
        print -e "No matching performance tests."
        return 2
    }
    if $repeats == null {
        print ($matches.id | str join "\n")
        return 0
    }
    let exact = $matches | where id == $filter
    if ($matches | length) > 1 and ($exact | length) != 1 {
        print -e $"Choose one performance test:\n($matches.id | str join "\n")"
        return 2
    }
    let selected = if ($exact | is-empty) { $matches.0 } else { $exact.0 }
    profile-test $tmp $selected $repeats
}

def profile-test [tmp: path, selected: record, repeats: int]: nothing -> int {
    let side = $selected.side
    let test = $selected.test
    let warmup = measure $tmp $side $test duration_time sections
    if $warmup == null { return 1 }
    let scope = if $warmup.duration_time == "0" { "whole" } else { "sections" }
    let label = if $scope == "whole" { "whole test" } else { "sections" }
    let count = if $repeats == 1 { "1 run" } else { $"($repeats) runs" }
    print $"($selected.id) \(($label), ($count))"
    mut reports = []
    for index in 1..$repeats {
        let result = run-test $tmp $side $test.file $test.test profile $scope
        if $result.exit_code != 0 {
            print -e $"Recording failed on run ($index):\n($result.stderr)"
            return 1
        }
        if ($result.stderr | is-not-empty) and $result.stderr !~ "data has no samples!" {
            print -e $result.stderr
        }
        $reports = $reports | append $result.stdout
    }
    hotspots $reports
}
