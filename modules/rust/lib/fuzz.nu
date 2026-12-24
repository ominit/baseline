def main [
    --crate: string
    --schedules: int
] {
    if $schedules == null {
        print -e "Pass --schedules <count>, the number of thread schedules to run per crate. More schedules catch rarer bugs but take longer."
        exit 2
    }
    if $schedules < 1 {
        print -e "--schedules must be positive"
        exit 2
    }
    if $crate != null and $crate not-in $runners {
        print -e $"Unknown crate '($crate)'. Choose from: ($runners | columns | str join ', ')"
        exit 2
    }

    let tmp = mktemp -d
    let status = try {
        fuzz $tmp $schedules $crate
    } finally {
        rm -rf $tmp
    }
    exit $status
}

def fuzz [tmp: path, schedules: int, crate: oneof<string, nothing>]: nothing -> int {
    let recipe = if $crate == null { $workspace } else { $runners | get $crate }
    let suite = (nix build --no-print-missing --out-link ($tmp | path join suite) --print-out-paths $"($recipe)^out" | str trim)
    let package = (nix build --out-link ($tmp | path join rewind) --print-out-paths -f $engine | str trim)
    let rewind = $package | path join bin rewind
    let seed = random int 0..2147483647
    let perturbed = $schedules - 1
    let options = [
        --json --seed $seed --schedules $perturbed
        --property exit-zero --property no-crash --property no-orphans --property sdk
        --cores $vm.cores --mem $vm.memSize --cwd /build --store-path $suite
    ]
    let crates = if $crate == null { $workspace_crates } else { [$crate] }
    let count = if $schedules == 1 { "1 schedule" } else { $"($schedules) schedules" }
    mut failed = []
    for name in $crates {
        print $"Fuzzing ($name) with ($count), seed ($seed)"
        let runner = if $crate == null { $suite | path join $name } else { $suite }
        let result = (
            ^$rewind check ...$options --name $name -- $runner
            | tee --stderr { lines | each {|line| print -e $line } | ignore }
            | complete
        )
        if $result.exit_code != 0 and ($result.stdout | is-empty) { return $result.exit_code }

        let report = $result.stdout | from json
        for id in $report.sometimes_never {
            print -e $"warning: ($name): no schedule satisfied sometimes '($id)'"
        }
        if $result.exit_code == 0 { continue }

        let failure = $report.schedules | where { $in.violations | is-not-empty } | first
        nix-store --add-root ($failure.dir | path join baseline-rewind) --realise $package | ignore
        ^$rewind log $failure.id | print --raw --no-newline
        for violation in $failure.violations {
            let step = if $violation.step == null { "" } else { $", step ($violation.step)" }
            print -e $"($name), schedule ($failure.schedule)($step): ($violation.property): ($violation.why)"
        }
        print -e $"Replay ($name): ($rewind) replay ($failure.id)"
        $failed = ($failed | append $name)
    }
    if ($failed | is-not-empty) {
        print -e $"Failed: ($failed | str join ', ')"
        return 1
    }
    0
}
