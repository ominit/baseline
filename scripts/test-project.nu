#!/usr/bin/env nu

use build.nu
use perf.nu
use project.nu
use units.nu

def outcomes [drvs: list<string>]: nothing -> table<drv: string, status: string> {
    if ($drvs | is-empty) {
        return []
    }
    let result = build ($drvs | each { $in + "^*" })
    $result.failed | each { print --stderr $"($in.drv): ($in.reason)" } | ignore
    if not $result.ok and ($result.failed | is-empty) {
        print --stderr $"nix build failed without naming a derivation:\n($result.log | lines | last 40 | str join "\n")"
    }
    $drvs | each {|drv|
        let built = $result.ok or (nix path-info ($drv + "^*") | complete).exit_code == 0
        {drv: $drv status: (if $built { "ok" } else { "failed" })}
    }
}

def status [results: table<drv: string, status: string>, drv: any, unbuilt: string]: nothing -> string {
    if $drv == null {
        "missing"
    } else {
        let found = $results | where drv == $drv
        if ($found | is-empty) { $unbuilt } else { $found.0.status }
    }
}

def test [flakes: list<string>, system: string]: nothing -> int {
    let sides = $flakes | par-each --keep-order {|flake| perf drv-paths $flake $system }
    let changes = $sides.0 | rename name before | join --outer ($sides.1 | rename name after) name
    | where {|row| $row.before != $row.after }
    | sort-by name

    let built = outcomes ($changes | get after | compact)
    let rebuilt = outcomes ($changes | where {|row| $row.before != null and (status $built $row.after "") == "failed" } | get before)
    let report = $changes | each {|row|
        {
            name: $row.name
            before: (status $rebuilt $row.before "not built")
            after: (status $built $row.after "not built")
        }
    }

    if ($report | is-not-empty) {
        print $report
    }
    let broken = $report | where after == "failed" and before != "failed"
    let outputs = $sides.0 | append $sides.1 | get name | uniq | length
    print $"($outputs) outputs, ($changes | length) changed, ($broken | length) newly failing"
    $broken | length
}

# Evaluates the packages and checks of projects that use baseline under two
# baselines, then builds what changed. Whatever fails with the new baseline is
# also built with the old one, so the report tells new failures apart from old
# ones. It also builds each project with cargo and with baseline's builder under
# the new baseline and compares the commands the two run. Run it from
# `nix develop`.
def main [
    ...projects: string # Flake references or checkouts of the projects, the ones in projects.nuon and projects.local.nuon by default.
    --before: string # Flake reference of the old baseline, the one in each project's flake.lock by default.
    --after: string # Flake reference of the new baseline, this working copy by default.
    --perf # Also compare how expensive evaluation is under the two baselines.
    --builds # With --perf, also compare build times.
    --runs: int = 3 # Measurements of each baseline with --perf.
] {
    let root = $env.FILE_PWD | path dirname
    let projects = if ($projects | is-empty) {
        [projects.nuon projects.local.nuon]
        | each {|file| $env.FILE_PWD | path join $file }
        | where { path exists }
        | each { open $in }
        | flatten
    } else { $projects }
    let after = project snapshot ($after | default $root)
    let before = if $before != null { project snapshot $before }
    let system = nix eval --raw --impure --expr builtins.currentSystem
    cargo build --release --quiet --manifest-path ($root | path join Cargo.toml) --package baseline-compare
    let compare = $root | path join target release baseline-compare

    let broken = $projects | each {|project|
        let project = if ($project | path exists) { $project | path expand } else { $project }
        print $"(ansi attr_bold)($project)(ansi reset)"
        let source = project snapshot $project
        let tmp = mktemp -d
        try {
            let old = if $before == null { $source } else { project prepare $source $before ($tmp | path join before) }
            let new = project prepare $source $after ($tmp | path join after)
            let broken = test [$old $new] $system
            let units = units compare $new $compare
            print $units.report
            if $perf {
                let measured = perf measure [$old $new] $system $runs --builds=$builds
                print (perf compare $measured.0 $measured.1)
            }
            $broken + (if $units.ok { 0 } else { 1 })
        } finally {
            rm -rf $tmp
        }
    } | math sum
    if $broken > 0 { exit 1 }
}
