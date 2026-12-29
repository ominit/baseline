use build-stats.nu
use units.nu

export def drv-paths [flake: string, system: string]: nothing -> table<name: string, drv: string> {
    [packages checks] | each {|output|
        let result = nix eval --json --option allow-import-from-derivation false --no-write-lock-file --option eval-cache false $"($flake)#($output).($system)" --apply 'builtins.mapAttrs (_: drv: drv.drvPath)' | complete
        if $result.exit_code != 0 {
            error make {msg: $"evaluating ($output) of ($flake) failed:\n($result.stderr)"}
        }
        $result.stdout | from json | transpose name drv | update name {|row| $"($output).($row.name)" }
    } | flatten
}

def store-path [name: string]: nothing -> string {
    $"/nix/store/($name)"
}

export def invalid-paths [paths: list<string>, --store: string = "auto"]: nothing -> list<string> {
    if ($paths | is-empty) {
        return []
    }
    let result = ^nix-store --store $store --check-validity --print-invalid ...$paths | complete
    if $result.exit_code != 0 {
        error make {msg: $"checking paths in ($store) failed:\n($result.stderr)"}
    }
    if $result.stderr != "" { print -en $result.stderr }
    $result.stdout | lines
}

def matching [rows: table, column: string, values: list<string>, --invert]: nothing -> table {
    let marks = $values | uniq | wrap $column | insert matched true
    $rows | join --left $marks $column | where {|row| ($row.matched? == true) != $invert } | reject --optional matched
}

def closure [flake: string, system: string, link: path] {
    let outputs = drv-paths $flake $system | get drv
    let graph = units rebuilds $flake $link --bundles
    let units = $graph | reject checks bundles | values | each { values } | flatten
    let bundles = if ($graph.bundles | is-empty) { {} } else {
        let reachable = ^nix-store --query --requisites ...$outputs | lines
        $graph.bundles | transpose wrapper drv | where wrapper in $reachable | transpose -rd
    }
    derivations ($outputs | append $units | append ($bundles | values) | uniq) $bundles
}

export def derivations [drvs: list<string>, bundles: record]: nothing -> table {
    ^nix derivation show --recursive ...$drvs | from json | get derivations | transpose drv info
    | where {|row|
        let outputs = $row.info.outputs | values
        let fixed = $outputs | any {|output| ($output | get --optional hash) != null }
        not $fixed
    }
    | each {|row|
        {
            drv: (store-path $row.drv)
            path: ($row.info.outputs | values | get -o path | compact | each { store-path $in } | get -o 0)
            inputs: ($row.info.inputs.drvs | columns | each {|name| store-path $name } | append ($bundles | get -o (store-path $row.drv) | default []))
        }
    }
}

def warm [changed: table] {
    let result = ^nix build --option allow-import-from-derivation false --no-link --keep-going --json ...($changed.drv | each { $in + "^*" }) | complete
    if $result.exit_code == 0 { return ($result.stdout | from json) }

    let missing = invalid-paths ($changed.path | compact)
    let valid = $changed | each {|row|
        if $row.path == null {
            let info = nix path-info --offline $"($row.drv)^out" | complete
            if $info.exit_code == 0 { {drvPath: $row.drv outputs: {out: ($info.stdout | str trim)}} }
        } else if $row.path not-in $missing {
            {drvPath: $row.drv outputs: {out: $row.path}}
        }
    }
    let failed = ($changed | length) - ($valid | length)
    if $failed == 0 or ($valid | is-empty) { error make {msg: $result.stderr} }
    print -e $"Failed derivations excluded from the build benchmark: ($failed)"
    $valid
}

def resolved-drvs [drvs: list<string>]: nothing -> record {
    if ($drvs | is-empty) { return {} }
    let build = ^nix build --offline --option allow-import-from-derivation false --no-link --log-format internal-json ...($drvs | each { $in + "^*" }) | complete
    if $build.exit_code != 0 { error make {msg: $build.stderr} }
    let resolved = $build.stderr | lines | where { $in starts-with '@nix ' }
        | each { str substring 5.. | from json } | where action == start and type == 111 | get fields | into record
    let missing = $drvs | where { $in not-in $resolved }
    if ($missing | is-not-empty) {
        error make {msg: $"Nix did not report a resolved derivation for ($missing.0)."}
    }
    $resolved
}

def project-built [drvs: table] {
    if ($drvs | is-empty) { return [] }
    let known = $drvs | where path != null
    let upstream = if ($known | is-empty) { [] } else {
        let uncached = invalid-paths --store https://cache.nixos.org $known.path
        let cached = matching $known path $uncached --invert | get drv
        if ($cached | is-empty) { [] } else { ^nix-store --query --requisites ...$cached | lines }
    }
    let changed = matching $drvs drv $upstream --invert
    if ($changed | is-empty) { return [] }
    let outputs = warm $changed
    let deferred = $changed | where { $in.path == null and ($in.inputs | is-not-empty) } | get drv
    let resolved = resolved-drvs ($outputs.drvPath | where { $in in $deferred })
    $changed | where drv in $outputs.drvPath | select drv inputs | insert rebuild {|row| $resolved | get -o $row.drv | default $row.drv }
}

export def incremental [closures: list<any>]: nothing -> list<any> {
    let built = [0 1] | each {|i|
        let other = $closures | get (1 - $i)
        let changed = matching ($closures | get $i) drv $other.drv --invert
        project-built (matching $changed path ($other.path | compact) --invert)
    }
    [0 1] | each {|i|
        let reused = $built | get (1 - $i) | get -o rebuild
        $built | get $i | each {|row| if $row.rebuild in $reused { $row | update rebuild null } else { $row } }
    }
}

export def rebuild-targets [graph: list<any>]: nothing -> list<string> {
    $graph | get -o rebuild | compact | uniq
}

export def build-sample [graph: list<any>]: nothing -> record {
    let result = build-stats measure (rebuild-targets $graph | each { $in + "^*" }) --rebuild
    $result.stats | insert build ($result.times | values | append 0sec | math sum)
    | insert "critical path" (build-stats critical-path $graph $result.times)
}

export def eval-stats [flake: string, system: string]: nothing -> record {
    let tmp = mktemp -d
    try {
        let file = $tmp | path join stats.json
        let rss = $tmp | path join rss
        let result = with-env {NIX_SHOW_STATS: "1" NIX_SHOW_STATS_PATH: $file} {
            ^time -f '%M' -o $rss nix eval --json --option allow-import-from-derivation false --no-write-lock-file --option eval-cache false $"($flake)#checks.($system)" --apply 'builtins.mapAttrs (_: drv: drv.drvPath)' | complete
        }
        if $result.exit_code != 0 {
            error make {msg: $"evaluating checks of ($flake) failed:\n($result.stderr)"}
        }
        let stats = open $file
        {
            "eval cpu time": ($stats.cpuTime * 1sec)
            "peak rss": ((open --raw $rss | str trim | into int) * 1kib)
            "function calls": $stats.nrFunctionCalls
            thunks: $stats.nrThunks
            "bytes allocated": ($stats.gc.totalBytes | into filesize)
        }
    } finally {
        rm -rf $tmp
    }
}

export def medians [samples: table]: nothing -> record {
    $samples | columns | reduce --fold {} {|column, medians| $medians | insert $column ($samples | get $column | math median) }
}

# Measures both baselines `runs` times, alternating between them, and returns
# the medians for each. It evaluates the checks, which include every package,
# and reports the CPU time and the counters Nix keeps while evaluating. With
# --builds it also rebuilds the derivations that differ between the two
# baselines and that cache.nixos.org doesn't have, and reports their summed
# build time and the longest chain of them.
export def measure [flakes: list<string>, system: string, runs: int, --builds]: nothing -> table {
    if $runs < 1 { error make {msg: "--runs must be positive"} }
    let graphs = if $builds {
        let tmp = mktemp -d
        try {
            incremental ([0 1] | each {|i| closure ($flakes | get $i) $system ($tmp | path join ($i | into string)) })
        } finally {
            rm -rf $tmp
        }
    } else {
        [[] []]
    }
    let samples = 1..$runs | each {
        [0 1] | each {|index|
            let graph = $graphs | get $index
            let sample = eval-stats ($flakes | get $index) $system | insert index $index
            if $builds { $sample | merge (build-sample $graph) } else { $sample }
        }
    } | flatten
    [0 1] | each {|index|
        let mine = $samples | where index == $index | reject index
        let medians = medians $mine
        if $builds { {"changed derivations": (rebuild-targets ($graphs | get $index) | length)} | merge $medians } else { $medians }
    }
}

export def round [value: any]: nothing -> any {
    if ($value | describe) == duration { ($value / 1ms | math round) * 1ms } else { $value }
}

# Turns the before and after rows of `measure` into one row per metric.
export def compare [before: record, after: record]: nothing -> table {
    $before | columns | each {|metric|
        let old = $before | get $metric
        let new = $after | get $metric
        let change = if $old == ($old * 0) { "" } else { $"((($new / $old) - 1) * 100 | math round --precision 1)%" }
        {metric: $metric before: (round $old) after: (round $new) change: $change}
    }
}
