# Count requested bytes and glibc allocation calls by function in one release test.
#
# Recording starts at profiler initialization, so early library constructors may
# be missed. See baseline help perf for section scope and child process coverage.
def "main perf allocs" [
    test?: string # A full name from baseline perf list or a unique substring.
    --full-names # Show function names without shortening generic arguments.
] {
    if ($test | is-empty) {
        print -e "Usage: baseline perf allocs TEST [--full-names]. Choose one test."
        exit 2
    }
    with-project perf-allocs {|tmp config|
        local-tests $tmp $config $test allocs 1 --full-names=$full_names
    }
}

def allocation-site [line: string, file: string] {
    let fields = $line | split row "\t"
    if ($fields | length) mod 2 != 0 {
        error make {msg: "Incomplete allocation stack."}
    }
    let frames = $fields | skip 2 | chunks 2
    let caller = $frames | where {|frame|
        $frame.1 !~ '^(<?(alloc::(alloc|raw_vec)|std::alloc)::|(__rustc::)?__(rust|rdl)_(alloc|realloc))'
    } | get -o 0
    let site = $caller | default ($frames | get -o 0) | default ["[unknown]" "[unresolved]"]
    let dso = if $site.0 == $file { $file | str replace -r '-[a-z0-9]{16}$' '' } else { $site.0 }
    {calls: ($fields.0 | into int) bytes: ($fields.1 | into int) dso: $dso symbol: $site.1}
}

def allocations [tmp: path, selected: record, --full-names]: nothing -> int {
    let result = run-test $tmp $selected.side $selected.test.file $selected.test.test
    if $result.exit_code != 0 {
        print -e $result.stderr
        return 1
    }
    let lines = $result.stdout | lines
    if ($lines | is-empty) or $lines.0 not-in ["sections" "whole test"] {
        print -e "Missing allocation capture."
        return 1
    }
    print $"($selected.id) \(($lines.0), glibc allocations including instrumented children)"
    let sites = $lines | skip 1 | each { allocation-site $in $selected.test.file }
    if ($sites | is-empty) {
        print "0 allocation calls, 0 requested bytes"
        return 0
    }
    let rows = $sites | group-by --to-table dso symbol | each {|group|
        {dso: $group.dso symbol: $group.symbol calls: ($group.items.calls | math sum) bytes: ($group.items.bytes | math sum)}
    } | sort-by bytes calls symbol dso --reverse
    let calls = $rows.calls | math sum
    let unit = if $calls == 1 { "allocation call" } else { "allocation calls" }
    print $"($calls | into string --group-digits) ($unit), ($rows.bytes | math sum | into string --group-digits) requested bytes"
    let missing = $rows | where symbol == "[unresolved]"
    if ($missing | is-not-empty) {
        print -e $"Could not resolve the caller of ($missing.calls | math sum) allocation calls."
    }
    print "           Bytes         Calls  Function [object]"
    let top = $rows | first 20 | labels --full-names=$full_names
    let rest = $rows | skip ($top | length)
    let report = if ($rest | is-empty) { $top } else {
        $top | append {
            bytes: ($rest.bytes | math sum)
            calls: ($rest.calls | math sum)
            label: $"Other locations: ($rest | length)"
        }
    }
    for row in $report {
        let bytes = $row.bytes | into string --group-digits | fill --alignment right --width 16
        let calls = $row.calls | into string --group-digits | fill --alignment right --width 12
        print $"($bytes)  ($calls)  ($row.label)"
    }
    0
}
