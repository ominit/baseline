const clear = 3.29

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

export def report [name: string, samples: record, instructions: bool, --min-time-change: duration = 0ns]: nothing -> string {
    let minimum = $min_time_change / 1us
    let old = $samples.old
    let new = $samples.new
    let counts = if null not-in $old.instructions and null not-in $new.instructions {
        let format = {|v| $v | math round | into string --group-digits }
        $"    instructions  (verdict $old.instructions $new.instructions $format fewer more --percent 0.1)"
    } else if $instructions {
        print -e $"($name): perf couldn't count instructions on every run. Omitting instructions."
    }
    [
        $"  ($name) \(($samples.scope))"
        $"    wall time     (verdict $old.wall $new.wall {|v| format-time $v } faster slower --absolute $minimum --show-delta)"
        $"    CPU time      (verdict $old.cpu $new.cpu {|v| format-time $v } less more --absolute $minimum --show-delta)"
        $counts
        $"    memory        (verdict $old.memory $new.memory {|v| format-memory $v } less more --absolute 1024)"
    ] | compact | str join "\n"
}

def verdict [old: list<number>, new: list<number>, format: closure, lower: string, higher: string, --percent: float = 2.0, --absolute: number = 0, --show-delta]: nothing -> string {
    let before = $old | math median
    let after = $new | math median
    let difference = $after - $before
    let change = $difference / $before * 100
    let count = $old | length
    let wins = $old | each {|a| $new | each {|b| if $b > $a { 1.0 } else if $b == $a { 0.5 } else { 0.0 } } | math sum } | math sum
    let score = ($wins - $count * $count / 2) / (($count * $count * (2 * $count + 1) / 12) | math sqrt)
    let result = if ($score | math abs) < $clear {
        "no clear change"
    } else if ($change | math abs) < $percent or ($difference | math abs) < $absolute {
        "below threshold"
    } else if $change < 0 { $lower } else { $higher }
    let rounded = $change | math round --precision 1
    let delta = if $rounded == 0 { "0.0" } else if $rounded > 0 { $"+($rounded)" } else { $rounded }
    let amount = if $show_delta {
        let sign = if $difference > 0 { "+" } else if $difference < 0 { "-" } else { "" }
        $"($sign)(do $format ($difference | math abs)), "
    } else { "" }
    $"(do $format $before) -> (do $format $after) \(($amount)($delta)%, ($result))"
}

def digits [value: number]: nothing -> string {
    let precision = if $value < 10 { 2 } else if $value < 100 { 1 } else { 0 }
    $value | into string --decimals $precision
}

def format-time [micros: number]: nothing -> string {
    if $micros < 1000 { $"(digits $micros) µs" } else if $micros < 1000000 { $"(digits ($micros / 1000)) ms" } else { $"(digits ($micros / 1000000)) s" }
}

def format-memory [kibibytes: number]: nothing -> string {
    $"(digits ($kibibytes / 1024)) MiB"
}
