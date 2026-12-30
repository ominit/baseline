export def medians [runs: list<record>, instructions: bool]: nothing -> string {
    let counts = if null not-in $runs.instructions {
        $"  instructions  ($runs.instructions | math median | math round | into string --group-digits)"
    } else if $instructions {
        print -e "perf couldn't count instructions on every run. Omitting instructions."
    }
    [
        $"  wall time     (format-time ($runs.wall | math median))"
        $"  CPU time      (format-time ($runs.cpu | math median))"
        $counts
        $"  memory        (format-memory ($runs.memory | math median))"
    ] | compact | str join "\n"
}

export def report [name: string, samples: record, instructions: bool]: nothing -> string {
    let old = $samples.old
    let new = $samples.new
    let counts = if null not-in $old.instructions and null not-in $new.instructions {
        let format = {|v| $v | into string --group-digits }
        $"    instructions  (change $old.instructions $new.instructions $format)"
    } else if $instructions {
        print -e $"($name): perf couldn't count instructions on every run. Omitting instructions."
    }
    [
        $"  ($name) \(($samples.scope))"
        $"    wall time     (change $old.wall $new.wall {|v| format-time $v })"
        $"    CPU time      (change $old.cpu $new.cpu {|v| format-time $v })"
        $counts
        $"    memory        (change $old.memory $new.memory {|v| format-memory $v })"
    ] | compact | str join "\n"
}

def change [old: list<number>, new: list<number>, format: closure]: nothing -> string {
    let before = $old | math median
    let after = $new | math median
    let diff = $after - $before
    let sign = if $diff > 0 { "+" } else if $diff < 0 { "-" } else { "" }
    let amount = $diff | math abs
    let percent = if $before == 0 {
        "n/a"
    } else {
        let value = $amount / $before * 100
        let decimals = if $value > 0 and $value < 1 { 2 } else { 1 }
        $"($sign)($value | into string --decimals $decimals)%"
    }
    $"(do $format $before) -> (do $format $after) \(($sign)(do $format $amount), ($percent))"
}

def digits [value: number]: nothing -> string {
    let precision = if $value < 10 { 2 } else if $value < 100 { 1 } else { 0 }
    $value | into string --decimals $precision
}

def format-time [micros: number]: nothing -> string {
    if $micros > 0 and $micros < 1 { return $"(digits ($micros * 1000)) ns" }
    if $micros < 1000 { $"(digits $micros) µs" } else if $micros < 1000000 { $"(digits ($micros / 1000)) ms" } else { $"(digits ($micros / 1000000)) s" }
}

def format-memory [kibibytes: number]: nothing -> string {
    if $kibibytes < 1024 { return $"($kibibytes) KiB" }
    $"(digits ($kibibytes / 1024)) MiB"
}
