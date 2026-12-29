#!/usr/bin/env nu

use units.nu
use rebuilds/store.nu
use rebuilds/explain.nu

def changes [before: record, after: record] {
    $before | columns | append ($after | columns) | uniq | each {|group|
        let a = $before | get -o $group | default {}
        let b = $after | get -o $group | default {}
        explain changed $a $b | each {|key|
            let old = $a | get -o $key
            let new = $b | get -o $key
            if $group == "test checks" {
                let reasons = explain test-check $old $new
                if ($reasons | is-not-empty) {
                    {group: $group key: $key before: $old.check? after: $new.check? reasons: $reasons}
                }
            } else {
                {group: $group key: $key before: $old after: $new}
            }
        }
    } | flatten
}

def report [before: record, after: record] {
    let changes = changes $before $after
    if ($changes | is-empty) {
        print "No unit or check derivations changed."
        return
    }
    let drvs = store read $changes
    let status = store status $drvs ($changes.after | compact)
    for group in ($changes.group | uniq) {
        let rows = $changes | where group == $group
        let total = $after | get -o $group | default {} | columns | length
        let actions = $rows | each {|row| if $row.after == null { "removed" } else { $status | get $row.after } }
        let counts = $actions | uniq --count | each { $"($in.count) ($in.value)" } | str join ", "
        let changed = $rows.after | compact | length
        print $"\n($group): ($changed) of ($total) changed \(($counts))"
        for cause in (explain causes $rows $drvs) {
            print $"  ($cause.reason)"
            print $"    (explain names $cause.keys)"
            if ($cause.users | is-not-empty) {
                let crates = $cause.users | each { split row ' ' | first } | uniq
                print $"    dependent units: ($cause.users | length) in (explain names $crates)"
            }
        }
    }
}

def main [project: path = ".", --against: string = "HEAD"] {
    let root = git -C $project rev-parse --show-toplevel | str trim
    let revision = git -C $root rev-parse --verify --quiet --end-of-options $"($against)^{commit}" | complete
    if $revision.exit_code != 0 {
        print -e $"Git has no revision '($against)'."
        exit 2
    }
    let flake = $"git+file://($root | url encode)"
    let tmp = mktemp -d
    try {
        let before = units rebuilds $"($flake)?rev=($revision.stdout | str trim)" ($tmp | path join before)
        let after = units rebuilds $flake ($tmp | path join after)
        print $"($against) -> working copy"
        report $before $after
    } finally {
        rm -rf $tmp
    }
}
