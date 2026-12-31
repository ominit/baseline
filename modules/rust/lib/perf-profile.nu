def symbol [value: string] {
    let name = $value | str trim
    if $name =~ '^(0x[0-9a-fA-F]+|\[unknown\])$' { "[unresolved]" } else { $name }
}

def object [value: string, file: string] {
    let name = $value | str trim | path basename
    if $name == $file { $name | str replace -r '-[a-z0-9]{16}$' '' } else { $name }
}

def stacks [script: string, file: string] {
    $script | split row "\n\n" | where { ($in | str trim) != "" }
    | split column --number 2 "\n" period stack | default "" stack
    | group-by --to-table --prune stack
    | each {|group|
        let count = $group.items | length
        let period = $group.items.period | str trim | into int | math sum
        let lines = $group.stack | lines
        let frames = $lines | parse -r '^\s*[a-fA-F0-9]+\s+(?<symbol>.+) \((?<dso>.+)\)$'
        if ($frames | length) != ($lines | length) {
            error make {msg: "Could not read every frame of a CPU sample."}
        }
        if ($frames | is-empty) {
            return {count: $count period: $period dso: "[unknown]" symbol: "[unresolved]"}
        }
        let names = $frames.symbol | each { symbol $in }
        {count: $count period: $period dso: (object $frames.0.dso $file) symbol: ($names | str join ' <- ')}
    }
}

def sample-count [rows: list] {
    $rows | reduce --fold 0 {|row n| $row.count + $n }
}

def aggregate [rows: list] {
    $rows | group-by --to-table dso symbol
    | each {|group|
        {dso: $group.dso symbol: $group.symbol count: ($group.items.count | math sum) period: ($group.items.period | math sum)}
    }
    | sort-by count --reverse
}

export def parse-profile [output: string, file: string, callers: bool] {
    let parts = $output | split row "# Callers\n"
    let lines = $parts.0 | lines
    let lost = $lines | parse -r '^# Total Lost Samples: (?<count>\d+)' | each { $in.count | into int } | reduce --fold 0 {|n total| $total + $n }
    let flat = $lines | parse -r '^\s*(?<count>\d+)\s*\|\s*(?<period>\d+)\s*\|(?<dso>[^|]+)\|\[.\]\s+(?<symbol>.+)$'
    | each {|row|
        {count: ($row.count | into int) period: ($row.period | into int) dso: (object $row.dso $file) symbol: (symbol $row.symbol)}
    }
    let rows = if $callers {
        let samples = stacks $parts.1 $file
        let count = sample-count $flat
        let returned = sample-count $samples
        if $returned != $count {
            error make {msg: $"perf recorded ($count) samples but returned ($returned) stacks."}
        }
        aggregate $samples
    } else { $flat }
    {lost: $lost rows: $rows}
}

export def summarize [reports: list<record>, --by-object] {
    let rows = $reports | each { $in.rows } | flatten
    let total = sample-count $rows
    let grouped = if $by_object { $rows | update symbol "" } else { $rows }
    {total: $total lost: ($reports.lost | math sum) rows: (aggregate $grouped) runs: ($reports | length)}
}

def describe [data: record, label: string, callers: bool] {
    print $"($label)($data.total) user-space CPU samples, ($data.lost) lost"
    if $data.total == 0 {
        print -e "No user-space CPU samples. Try more runs with --runs N or a longer CPU workload."
        return false
    }
    if ($data.rows | any { "[unresolved]" in $in.symbol }) {
        print -e "Some symbols could not be resolved. Use --by-object to group samples by executable or library."
    }
    if $callers and not ($data.rows | any { " <- " in $in.symbol }) {
        print -e "No callers were recovered. Only the sampled functions are shown."
    }
    true
}

export def differences [old: record, new: record] {
    let before = $old.rows | each {|row| {symbol: $row.symbol dso: $row.dso old: ($row.period / $old.runs) new: 0} }
    let after = $new.rows | each {|row| {symbol: $row.symbol dso: $row.dso old: 0 new: ($row.period / $new.runs)} }
    $before | append $after | group-by --to-table dso symbol
    | each {|group|
        let a = ($group.items.old | math sum) / 1_000_000
        let b = ($group.items.new | math sum) / 1_000_000
        {symbol: $group.symbol dso: $group.dso old: $a new: $b delta: ($b - $a) magnitude: (($b - $a) | math abs)}
    } | sort-by magnitude --reverse
}

def ms [value: number] {
    $value | into string --decimals 2 | fill --width 10 --alignment right
}

def short-frame [frame: string] {
    if ($frame | str length -g) <= 72 { return $frame }
    let prefix = if ($frame starts-with "<") { "<" } else { "" }
    mut name = $frame | str replace -r '^<' ''
    loop {
        let shorter = $name | str replace -ar '<(?:->|[^<>])*>' '…'
        if $name == $shorter { break }
        $name = $shorter
    }
    let compact = $prefix + ($name | str replace -a '::…' '…')
    let short = $compact | str replace -r ' as (?:\w+::)+' ' as '
    if ($short | str length -g) <= 72 { return $short }
    ($short | str substring -g 0..<32) + "…" + ($short | str substring -g (-39)..)
}

export def labels [--by-object, --full-names] {
    let rows = $in | each {|row|
        let label = if $by_object {
            $row.dso
        } else {
            let name = if $full_names { $row.symbol } else {
                $row.symbol | split row " <- " | each { short-frame $in } | str join " <- "
            }
            $"($name) [($row.dso)]"
        }
        $row | insert label $label
    }
    let duplicates = $rows.label | uniq --repeated
    $rows | each {|row|
        if $row.label in $duplicates {
            $row | update label $"($row.label) #($row.symbol | hash sha256 | str substring 0..<8)"
        } else { $row }
    }
}

export def hotspots [
    results: record, against: oneof<string, nothing>, callers: bool
    --by-object
    --full-names
]: nothing -> int {
    let new = summarize $results.new --by-object=$by_object
    let title = if $by_object { "Executable or library" } else if $callers { "Function <- callers [object]" } else { "Function [object]" }
    if $against != null {
        let old = summarize $results.old --by-object=$by_object
        let a = describe $old $"($against): " $callers
        let b = describe $new "Working copy: " $callers
        if not ($a and $b) { return 1 }
        print "Estimated self CPU, ms/run, largest absolute changes first"
        print $"       Old        New      Delta  ($title)"
        for row in (differences $old $new | first 20 | labels --by-object=$by_object --full-names=$full_names) {
            print $"(ms $row.old) (ms $row.new) (ms $row.delta)  ($row.label)"
        }
    } else {
        if not (describe $new "" $callers) { return 1 }
        print $"  Self %   Samples  ($title)"
        for row in ($new.rows | first 20 | labels --by-object=$by_object --full-names=$full_names) {
            let percent = 100 * $row.count / $new.total | into string --decimals 1 | fill --width 7 --alignment right
            let count = $row.count | fill --width 9 --alignment right
            print $"($percent)% ($count)  ($row.label)"
        }
    }
    0
}
