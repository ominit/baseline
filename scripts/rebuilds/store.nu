use ../perf.nu

def inspect [paths: list<string>]: nothing -> record {
    if ($paths | is-empty) { return {} }
    let store = $paths.0 | path dirname
    $paths | uniq | chunks 500 | each {|batch|
        nix derivation show ...$batch | from json | get derivations | transpose path drv
        | each {|item|
            let inputs = $item.drv.inputs
            {
                path: ($store | path join $item.path)
                drv: {
                    env: $item.drv.env
                    out: (if 'path' in $item.drv.outputs.out { $item.drv.env.out } else { "" })
                    drvs: ($inputs.drvs | columns | each {|name| $store | path join $name })
                    sources: ($inputs.srcs | each {|name| $store | path join $name })
                }
            }
        }
    } | flatten | transpose -rd
}

export def read [changes: table]: nothing -> record {
    let paths = $changes | get before | append $changes.after | compact | uniq
    let drvs = inspect $paths
    let inputs = $drvs | values | get drvs | flatten | where { $in =~ '-(source|baseline-unit-environment)\.drv$' }
    $drvs | merge (inspect $inputs)
}

export def status [drvs: record, paths: list<string>]: nothing -> record {
    if ($paths | is-empty) { return {} }
    let outputs = $paths | uniq | each {|path| {path: $path out: ($drvs | get $path | get out)} }
    let missing = perf invalid-paths ($outputs.out | where { $in != "" })
    let plan = $outputs | where out in $missing | get path | chunks 500 | each {|batch|
        let result = nix build --dry-run --no-link --log-format raw ...($batch | each { $in + "^out" }) | complete
        if $result.exit_code != 0 {
            print -e $result.stderr
            print -e "Nix dry run failed. Reporting only local availability for this batch."
            []
        } else {
            $result.stderr | lines | str trim
        }
    } | flatten
    $outputs | each {|item|
        let action = if $item.out == "" {
            let info = nix path-info --offline $"($item.path)^out" | complete
            if $info.exit_code == 0 { "local" } else { "deferred" }
        } else if $item.out not-in $missing {
            "local"
        } else if $item.path in $plan {
            "would build"
        } else if $item.out in $plan {
            "would fetch"
        } else {
            "not local"
        }
        {path: $item.path action: $action}
    } | transpose -rd
}
