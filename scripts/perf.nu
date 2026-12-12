export def drv-paths [flake: string, system: string]: nothing -> table<name: string, drv: string> {
    [packages checks] | each {|output|
        let result = nix eval --json --no-write-lock-file --option eval-cache false $"($flake)#($output).($system)" --apply 'builtins.mapAttrs (_: drv: drv.drvPath)' | complete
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
    ^nix-store --store $store --check-validity --print-invalid ...$paths | lines
}

def matching [rows: table, column: string, values: list<string>, --invert]: nothing -> table {
    let marks = $values | uniq | wrap $column | insert matched true
    $rows | join --left $marks $column | where {|row| ($row.matched? == true) != $invert } | reject --optional matched
}

def closure [drvs: list<string>]: nothing -> table<drv: string, paths: list<string>, inputs: list<string>> {
    if ($drvs | is-empty) {
        return []
    }
    ^nix derivation show --recursive ...$drvs | from json | get derivations | transpose drv info
    | where {|row|
        let outputs = $row.info.outputs | values
        let fixed = $outputs | any {|output| ($output | get --optional hash) != null }
        not $fixed and ($outputs | all {|output| ($output | get --optional path) != null })
    }
    | each {|row|
        {
            drv: (store-path $row.drv)
            paths: ($row.info.outputs | values | each {|output| store-path $output.path })
            inputs: ($row.info.inputs.drvs | columns | each {|name| store-path $name })
        }
    }
}

def project-built [drvs: table<drv: string, paths: list<string>, inputs: list<string>>]: nothing -> table<drv: string, inputs: list<string>> {
    if ($drvs | is-empty) {
        return []
    }
    let firsts = $drvs | each {|row| {drv: $row.drv path: ($row.paths | first)} }
    let uncached = invalid-paths --store https://cache.nixos.org ($firsts | get path)
    let cached = matching $firsts path $uncached --invert | get drv
    let upstream = if ($cached | is-empty) { [] } else { ^nix-store --query --requisites ...$cached | lines }
    let built = matching $drvs drv $upstream --invert
    if ($built | is-empty) {
        return []
    }
    ^nix build --no-link --keep-going ...($built | each {|row| $row.drv + "^*" }) | complete | ignore
    let outputs = $built | each {|row| $row.paths | each {|path| {drv: $row.drv path: $path} } } | flatten
    let failed = matching $outputs path (invalid-paths ($outputs | get path)) | get drv
    let valid = matching $built drv $failed --invert
    if ($valid | is-empty) {
        return []
    }
    let order = ^nix-store --query --requisites ...($valid | get drv) | lines | wrap drv
    $order | join $valid drv | select drv inputs
}

def build-times [drvs: list<string>]: nothing -> record {
    if ($drvs | is-empty) {
        return {}
    }
    let events = ^nix build --rebuild --keep-going --no-link --log-format internal-json ...($drvs | each { $in + "^*" }) o+e>| lines
    | each {|line| {time: (date now) line: $line} }
    | where {|event| $event.line starts-with "@nix " }
    | each {|event| $event.line | str substring 5.. | from json | insert time $event.time }
    | where {|message| $message.action in [start stop] }
    | each {|message| {id: $message.id action: $message.action type: ($message.type? | default 0) drv: ($message.fields?.0? | default "") time: $message.time} }
    let stops = $events | where action == "stop" | select id time | rename id stop
    $events | where action == "start" and type == 105 | join $stops id | reduce --fold {} {|event, times|
        $times | upsert $event.drv ($event.stop - $event.time)
    }
}

def critical-path [graph: table<drv: string, inputs: list<string>>, times: record]: nothing -> duration {
    let finish = $graph | reduce --fold {} {|node, finish|
        let start = $node.inputs | each {|input| $finish | get --optional $input | default 0sec } | append 0sec | math max
        $finish | insert $node.drv ($start + ($times | get --optional $node.drv | default 0sec))
    }
    $finish | values | append 0sec | math max
}

export def eval-stats [flake: string, system: string]: nothing -> record {
    let tmp = mktemp -d
    try {
        let file = $tmp | path join stats.json
        let rss = $tmp | path join rss
        let result = with-env {NIX_SHOW_STATS: "1" NIX_SHOW_STATS_PATH: $file} {
            ^time -f '%M' -o $rss nix eval --json --no-write-lock-file --option eval-cache false $"($flake)#checks.($system)" --apply 'builtins.mapAttrs (_: drv: drv.drvPath)' | complete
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
    let graphs = if $builds {
        let closures = $flakes | each {|flake| closure (drv-paths $flake $system | get drv) }
        [0 1] | each {|index| project-built (matching ($closures | get $index) drv ($closures | get (1 - $index) | get drv) --invert) }
    } else {
        [[] []]
    }
    let samples = 1..$runs | each {
        [0 1] | each {|index|
            let graph = $graphs | get $index
            let sample = eval-stats ($flakes | get $index) $system | insert index $index
            if $builds {
                let times = build-times ($graph | get --optional drv | default [])
                $sample | insert build ($times | values | append 0sec | math sum) | insert "critical path" (critical-path $graph $times)
            } else {
                $sample
            }
        }
    } | flatten
    [0 1] | each {|index|
        let mine = $samples | where index == $index | reject index
        let medians = medians $mine
        if $builds { {"changed derivations": ($graphs | get $index | length)} | merge $medians } else { $medians }
    }
}

def round [value: any]: nothing -> any {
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
