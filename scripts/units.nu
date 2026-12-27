const file = path self units.nix

export def paths [dir: path]: nothing -> record {
    nix eval --json --impure --file $file --argstr project $"path:($dir)" drvs | from json
}

export def checks [dir: path]: nothing -> record {
    nix eval --json --impure --file $file --argstr project $"path:($dir)" drvs.checks | from json
}

export def rebuilds [project: string, link: path]: nothing -> record {
    let report = nix eval --option allow-import-from-derivation false --json --impure --file $file --argstr project $project rebuilds | from json
    let graphs = if $report.usesLock {
        $report.units
    } else {
        let drvs = $report.units | values | each { $in + "^out" }
        nix build --option allow-import-from-derivation false --json --out-link $link ...$drvs
        | from json | each { open --raw $in.outputs.out | from json | reject --optional packages tests logs }
        | reduce {|graph, all| $all | merge $graph }
    }
    $graphs | insert checks $report.checks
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
export def compare [project: string, compare: path]: nothing -> record<ok: bool, report: string> {
    let profiles = nix eval --json --impure --file $file --argstr project $project profiles | from json
    let build = nix build --no-link --json --impure --file $file --argstr project $project cargo ...$profiles | complete
    if $build.exit_code != 0 {
        return {ok: false report: $build.stderr}
    }
    let logs = $build.stdout | from json | each { $in.outputs.out }
    let results = $profiles | zip ($logs | skip 1) | each {|log|
        ^$compare ($logs.0 | path join $"($log.0).log") $log.1 | complete
    }
    {
        ok: ($results | all { $in.exit_code == 0 })
        report: ($results | each { $in.stdout + $in.stderr } | str join)
    }
}
