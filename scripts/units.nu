const file = path self units.nix

export def paths [dir: path]: nothing -> record {
    nix eval --json --impure --file $file --argstr project $"path:($dir)" drvs | from json
}

export def checks [dir: path]: nothing -> record {
    nix eval --json --impure --file $file --argstr project $"path:($dir)" drvs.checks | from json
}

export def rebuilds [project: string, link: path, --bundles]: nothing -> record {
    let attr = if $bundles { "benchmark" } else { "report" }
    let report = nix eval --option allow-import-from-derivation false --json --impure --file $file --argstr project $project $attr | from json
    let graphs = if $report.usesLock {
        $report.units
    } else {
        let drvs = $report.units | values | each { $in + "^out" }
        nix build --option allow-import-from-derivation false --json --out-link $link ...$drvs
        | from json | each { open --raw $in.outputs.out | from json | reject logs }
        | reduce {|graph, all| $all | merge deep $graph }
    }
    let units = $graphs | reject -o packages tests | insert checks $report.checks
    if not $bundles {
        let checks = $report.testChecks | items {|name check|
            let bundle = if $report.usesLock { $check.wrapper } else { $graphs.tests | get -o $name }
            if $bundle != null {
                let features = if $report.usesLock { $check.features } else {
                    $check.features | items {|profile _| [$profile ($graphs.tests | get $profile)] } | into record
                }
                [$"test-($name)" ($check | update features $features | insert bundle $bundle)]
            }
        } | into record
        return ($units | insert "test checks" $checks)
    }
    let paths = [packages tests] | each {|kind|
        $graphs | get -o $kind | default {} | transpose name drv | each {|row|
            [($report.wrappers | get $kind | get $row.name) $row.drv]
        } | into record
    }
    $units | insert bundles ($paths.0 | merge $paths.1)
}

export def generated [dir: path]: nothing -> record {
    let outputs = nix build --no-link --json --option allow-import-from-derivation false --impure --file $file --argstr project $"path:($dir)" release.graph test.graph release.plan release.dependencies test.dependencies
        | from json | each { $in.outputs.out }
    let release = open --raw $outputs.0 | from json
    let test = open --raw $outputs.1 | from json
    {
        paths: ($release | merge $test | reject logs | insert checks (checks $dir))
        graph: (open --raw $outputs.2 | from json)
        plan: $outputs.2
        dependencies: {release: $outputs.3 test: $outputs.4}
    }
}

# Builds a project's workspace with cargo and with baseline's builder under a
# baseline flake, then compares the commands the two run with baseline-compare.
export def compare [project: string, compare: path, --members: list<string>, --generated]: nothing -> record<ok: bool, report: string> {
    let profiles = nix eval --json --impure --file $file --argstr project $project profiles | from json
    let bundles = $members | default [] | each { $"bundles.($in)" }
    let attrs = $profiles | each { $'"($in)"' }
    let build = nix build --no-link --json --impure --file $file --argstr project $project cargo ...$attrs ...$bundles | complete
    if $build.exit_code != 0 {
        return {ok: false report: $build.stderr}
    }
    let outputs = $build.stdout | from json | each { $in.outputs.out }
    let results = $profiles | zip ($outputs | skip 1) | each {|log|
        let flags = if $log.0 == "perf" { [--perf] } else if $generated and $log.0 == "test" { [--generated] } else { [] }
        ^$compare ...$flags ($outputs.0 | path join $"($log.0).log") $log.1 | complete
    }
    let tests = if $members == null {
        {ok: true report: ""}
    } else {
        test-binaries ($outputs.0 | path join test.log) ($members | zip ($outputs | skip (1 + ($profiles | length))))
    }
    {
        ok: ($tests.ok and ($results | all { $in.exit_code == 0 }))
        report: (($results | each { $in.stdout + $in.stderr } | str join) + $tests.report)
    }
}

def test-binaries [log: path, bundles: list]: nothing -> record<ok: bool, report: string> {
    let expected = open --raw $log
    | parse --regex '(?m)^ *Executable .*/(?<package>[^/]+)/[0-9a-f]+/out/(?<name>[^/]+)-[0-9a-f]+`$'
    | each { $"($in.package) ($in.name)" }
    | sort
    let actual = $bundles | each {|pair|
        let tests = try { open ($pair.1 | path join tests.json) | columns } catch { [] }
        $tests | each { $"($pair.0) ($in | str replace --regex '-[^-]+$' '')" }
    } | flatten | sort

    let missing = $expected | where $it not-in $actual | each { $"missing ($in)\n" }
    let unexpected = $actual | where $it not-in $expected | each { $"unexpected ($in)\n" }
    {
        ok: (($expected | is-not-empty) and $expected == $actual)
        report: $"($missing | append $unexpected | str join)($actual | length) test binaries, cargo builds ($expected | length)\n"
    }
}
