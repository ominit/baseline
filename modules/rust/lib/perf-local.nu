# List the working copy's performance tests by crate, target and test name.
def "main perf list" [filter?: string] {
    with-project perf {|tmp config| local-tests $tmp $config $filter list 1 }
}

# Measure a single release test in the working copy, without a Git comparison.
def "main perf run" [
    test?: string # A full name from baseline perf list or a unique substring.
    --runs: int = 20 # Measurements after the warmup.
] {
    if $runs < 1 or ($test | is-empty) {
        print -e "Usage: baseline perf run TEST [--runs N]. Choose one test and a positive run count."
        exit 2
    }
    with-project perf {|tmp config| local-tests $tmp $config $test run $runs }
}

# Sample a release test's user-space CPU hotspots.
def "main perf profile" [
    test?: string # A full name from baseline perf list or a unique substring.
    --runs: int = 1 # Record this many runs per side after the warmup.
    --against: string # Compare with the same test in this Git revision.
    --callers # Rebuild Rust dependencies with frame pointers and show caller paths.
    --by-object # Group samples by the executable or shared library containing the sampled instruction.
    --full-names # Show complete function names, including nested generic arguments.
] {
    if $runs < 1 or ($test | is-empty) {
        print -e "Usage: baseline perf profile TEST [--runs N] [--against REV] [--by-object | --callers] [--full-names]. Choose one test and a positive run count."
        exit 2
    }
    if $by_object and ($callers or $full_names) {
        print -e "--by-object groups samples instead of showing functions. Omit --callers and --full-names."
        exit 2
    }
    let command = if $callers { "perf-callers" } else { "perf" }
    with-project $command {|tmp config|
        local-tests $tmp $config $test profile $runs --against $against --callers=$callers --by-object=$by_object --full-names=$full_names
    }
}

def matching-tests [tmp: path, config: record, crates: record, filter: oneof<string, nothing>] {
    let built = build-tests (mktemp -d --tmpdir-path $tmp) ($crates | values | get binaries)
    $crates | items {|name settings|
        let side = test-side $config $built $name $settings.binaries
        tests $tmp $side | each {|test|
            let id = $"($name)::($test.id)"
            if $filter == null or $filter in $id { {id: $id crate: $name test: $test side: $side} }
        }
    } | flatten
}

def local-tests [
    tmp: path, config: record, filter: oneof<string, nothing>, action: string, repeats: int
    --against: oneof<string, nothing>
    --callers
    --by-object
    --full-names
]: nothing -> int {
    if ($config.crates | is-empty) {
        print -e "No performance test crates. Set baseline.rust.tests.NAME.perf = true; in perSystem."
        return 2
    }
    let checks = if $against != null { revision-checks $config.git $against }
    if $against != null and $checks == null { return 2 }
    let crates = $config.crates
    let name = if $action != "list" and ($crates | columns | length) > 1 {
        $filter | parse '{crate}::{kind}:{target}::{test}' | get -o 0.crate
    }
    let targeted = $name != null and $name in $crates
    let first = if $targeted { $crates | select $name } else { $crates }
    let matches = matching-tests $tmp $config $first $filter
    let exact = $matches | where id == $filter
    let matches = if $targeted and ($exact | length) != 1 {
        let others = matching-tests $tmp $config ($crates | reject $name) $filter
        $matches | append $others | sort-by crate
    } else { $matches }
    if ($matches | is-empty) {
        print -e "No matching performance tests."
        return 2
    }
    if $action == "list" {
        print ($matches.id | str join "\n")
        return 0
    }
    if ($matches | length) > 1 and ($exact | length) != 1 {
        print -e $"Choose one performance test:\n($matches.id | str join "\n")"
        return 2
    }
    let selected = if ($exact | is-empty) { $matches.0 } else { $exact.0 }
    if $action == "allocs" {
        return (allocations $tmp $selected --full-names=$full_names)
    }
    let count = if $repeats == 1 { "1 run" } else { $"($repeats) runs" }
    if $action == "run" {
        let events = available-events $config.timer
        let results = sample $tmp [$selected] $repeats $events
        if $results == null { return 1 }
        print $"($selected.id) \(($results.scope), ($count), medians)"
        print (medians $results.new ("instructions" in $events))
        return 0
    }

    let cases = if $checks == null {
        [$selected]
    } else {
        let old = previous-test $tmp $checks $selected $against $callers
        if $old == null { return 2 }
        if $old.side.binaries == $selected.side.binaries {
            print $"($selected.id) unchanged: both build the same test binaries"
            return 0
        }
        [$old $selected]
    }
    let results = sample $tmp $cases $repeats duration_time --profile --callers=$callers
    if $results == null { return 1 }
    let build = if $callers { ", frame pointers" } else { "" }
    print $"($selected.id) \(($results.scope), ($count)($build))"
    hotspots $results $against $callers --by-object=$by_object --full-names=$full_names
}

def previous-test [tmp: path, checks: string, selected: record, against: string, callers: bool] {
    let name = $selected.crate
    let target = if $callers { "perf.callers" } else { "perf" }
    let build = nix build --json --out-link ($tmp | path join previous) $"($checks).test-($name).($target)" | complete
    let output = if $build.exit_code == 0 {
        match ($build.stdout | from json) {
            [{drvPath: $drv outputs: {out: $out}}] if $drv != null => $out
            _ => null
        }
    }
    if $output == null {
        if (revision-drv $checks $name $target) != null {
            print -en $build.stderr
            error make {msg: $"Failed to build the performance tests for ($name) in ($against)."}
        }
        if $callers {
            print -e $"No frame-pointer build for ($name) in ($against). Omit --callers to compare regular release profiles."
        } else {
            print -e $"($name) isn't a performance test crate in ($against)."
        }
        return null
    }
    print -en $build.stderr
    let binaries = $output | path expand
    if $binaries == $selected.side.binaries { return $selected }
    let side = $selected.side | update binaries $binaries
    let matches = tests $tmp $side | where id == $selected.test.id
    if ($matches | length) != 1 {
        print -e $"Expected one test named ($selected.id) in ($against), found ($matches | length)."
        return null
    }
    {test: $matches.0 side: $side}
}

def record-profile [tmp: path, case: record, mode: string, callers: bool] {
    let flags = if $callers { [callers] } else { [] }
    let result = run-test $tmp $case.side $case.test.file $case.test.test profile $mode ...$flags
    if $result.exit_code != 0 {
        print -e $result.stderr
        return null
    }
    if ($result.stderr | is-not-empty) and $result.stderr !~ "data has no samples!" {
        print -e $result.stderr
    }
    parse-profile $result.stdout $case.test.file $callers
}
