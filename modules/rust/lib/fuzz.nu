def main [
    --crate: string
    --schedules: int = 8
] {
    if $schedules < 1 {
        print -e "--schedules must be positive"
        exit 2
    }
    if $crate != null and $crate not-in $runners {
        print -e $"Unknown crate '($crate)'. Choose from: ($runners | columns | str join ', ')"
        exit 2
    }

    let recipe = if $crate == null { $workspace } else { $runners | get $crate }
    let suite = (nix build --no-print-missing --no-link --print-out-paths $"($recipe)^out" | str trim)
    let rewind = (nix build --no-link --print-out-paths -f $engine | str trim | path join bin rewind)
    let seed = random int 0..2147483647
    let options = [
        --json --property exit-zero --seed $seed --schedules $schedules
        --cores $vm.cores --mem $vm.memSize --cwd /build --store-path $suite
    ]
    let crates = if $crate == null { $runners | columns } else { [$crate] }
    mut failed = []
    for name in $crates {
        print $"Fuzzing ($name) with ($schedules) schedules, seed ($seed)"
        let runner = if $crate == null { $suite | path join $name } else { $suite }
        let result = (
            ^$rewind check ...$options --name $name -- $runner
            | tee --stderr { lines | each {|line| print -e $line } | ignore }
            | complete
        )
        if $result.exit_code == 0 { continue }
        if ($result.stdout | is-empty) { exit $result.exit_code }

        let failure = ($result.stdout | from json | get schedules | where { $in.violations | is-not-empty } | first)
        print -e $"Replay ($name): ($rewind) replay ($failure.id)"
        ^$rewind log $failure.id
        $failed = ($failed | append $name)
    }
    if ($failed | is-not-empty) {
        print -e $"Failed: ($failed | str join ', ')"
        exit 1
    }
}
