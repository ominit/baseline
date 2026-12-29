export def summarize [reports: list<string>]: nothing -> record {
    let lines = $reports | str join "\n" | lines
    let lost = $lines | parse -r '^# Total Lost Samples: (?<count>\d+)' | each { $in.count | into int } | reduce --fold 0 {|n total| $total + $n }
    let samples = $lines | parse -r '^\s*(?<count>\d+)\s*\|(?<dso>[^|]+)\|\[.\]\s+(?<symbol>.+)$'
    | each {|row|
        let name = $row.symbol | str trim
        let symbol = if $name =~ '^(0x[0-9a-fA-F]+|\[unknown\])$' { "[unresolved]" } else { $name }
        {count: ($row.count | into int) dso: ($row.dso | str trim) symbol: $symbol}
    }
    if ($samples | is-empty) { return {total: 0 lost: $lost rows: []} }
    let rows = $samples | group-by --to-table dso symbol
    | each {|group| {dso: $group.dso symbol: $group.symbol count: ($group.items.count | math sum)} }
    | sort-by count --reverse
    {total: ($samples.count | math sum) lost: $lost rows: $rows}
}

export def hotspots [reports: list<string>]: nothing -> int {
    let data = summarize $reports
    if $data.total == 0 {
        print -e "No user-space CPU samples. Try more runs with --runs N or a longer CPU workload."
        return 1
    }
    print $"($data.total) user-space CPU samples, ($data.lost) lost"
    if "[unresolved]" in $data.rows.symbol {
        print -e "Some symbols could not be resolved. Check whether the release profile strips symbols."
    }
    print "  Self %   Samples  Function [object]"
    for row in ($data.rows | first 20) {
        let percent = 100 * $row.count / $data.total | into string --decimals 1 | fill --width 7 --alignment right
        let count = $row.count | fill --width 9 --alignment right
        print $"($percent)% ($count)  ($row.symbol) [($row.dso)]"
    }
    0
}
