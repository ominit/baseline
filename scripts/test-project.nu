#!/usr/bin/env nu

def drv-paths [project: string, system: string, baseline: any]: nothing -> table<name: string, drv: string> {
    let overrides = if $baseline == null { [] } else { [--override-input baseline $baseline] }
    [packages checks] | each {|output|
        let result = nix eval --json --no-write-lock-file ...$overrides $"($project)#($output).($system)" --apply 'builtins.mapAttrs (_: drv: drv.drvPath)' | complete
        if $result.exit_code != 0 {
            error make {msg: $"evaluating ($output) of ($project) failed:\n($result.stderr)"}
        }
        $result.stdout | from json | transpose name drv | update name {|row| $"($output).($row.name)" }
    } | flatten
}

def build [drvs: list<string>]: nothing -> table<drv: string, status: string> {
    if ($drvs | is-empty) {
        return []
    }
    let result = nix build --no-link --keep-going ...($drvs | each { $in + "^*" }) | complete
    $result.stderr
    | parse --regex `Cannot build '/nix/store/[0-9a-z]+-(?<drv>[^']+)\.drv'\.\s+Reason: builder failed`
    | get drv
    | uniq
    | each { print --stderr $"builder failed: ($in)" }
    | ignore
    $drvs | each {|drv|
        let built = ^nix-store --query --outputs $drv | lines | all { path exists }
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

# Evaluates the packages and checks of a project that uses baseline under two
# baselines, then builds what changed. Whatever fails with the new baseline is
# also built with the old one, so the report tells new failures apart from old
# ones.
def main [
    project: path # Checkout of the project.
    --before: string # Flake reference of the old baseline, the one in the project's flake.lock by default.
    --after: string # Flake reference of the new baseline, this working copy by default.
] {
    let root = $env.FILE_PWD | path dirname
    let project = $project | path expand
    let after = $after | default $"git+file://($root)"
    let system = nix eval --raw --impure --expr builtins.currentSystem

    let sides = [$before $after] | enumerate | par-each {|side|
        {index: $side.index drvs: (drv-paths $project $system $side.item)}
    } | sort-by index | get drvs
    let changes = $sides.0 | rename name before | join --outer ($sides.1 | rename name after) name
    | where {|row| $row.before != $row.after }
    | sort-by name

    let built = build ($changes | get after | compact)
    let rebuilt = build ($changes | where {|row| $row.before != null and (status $built $row.after "") == "failed" } | get before)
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
    if ($broken | is-not-empty) { exit 1 }
}
