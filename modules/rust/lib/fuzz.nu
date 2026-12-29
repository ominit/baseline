# Runs the workspace's tests in a VM under different thread schedules, to find
# bugs that depend on timing, such as races and deadlocks.
#
#   baseline fuzz --schedules COUNT [--crate NAME]
#   baseline fuzz --schedules 10 --crate cli
#
# Without --crate, run each crate with fuzzing enabled. Use --crate to select
# a single member, even if excluded. Requires x86_64 Linux and KVM.
#
# A schedule is one run of all of a crate's tests. The first schedule is an
# ordinary run. In the others the VM switches between threads at different
# points, picked from a seed that is new each time the command runs. The seed is
# printed. Rewind stops early when a result changes and tries to narrow
# the difference. The report includes replay commands for the recorded runs.
#
# A schedule fails if:
#   exit-zero   a test fails, or the tests run for over 30 minutes
#   no-crash    a process dies from a signal such as SIGSEGV, even if the tests
#               pass
#   no-orphans  a child process is still running when the tests end
#   sdk         an always! or unreachable! from the Rewind SDK fails
#
# For each failing crate it prints the test log, the step and property that
# failed, and a replay command that repeats that schedule exactly. The other
# crates still run. A sometimes! from the Rewind SDK that was never true prints a
# warning and doesn't fail.
#
# The tests get the same programs and environment variables as in `nix flake
# check`. It needs KVM, and the first run builds the VM's kernel.
#
# Exit status: 0 if every schedule passed, 1 if one failed, 2 for invalid
# arguments.
def "main fuzz" [
    --crate: string # Only this crate, instead of every crate with fuzzing enabled.
    --schedules: int # Required. Thread schedules to run per crate.
] {
    if $schedules == null {
        print -e "Pass --schedules <count>, the number of thread schedules to run per crate. More schedules catch rarer bugs but take longer."
        exit 2
    }
    if $schedules < 1 {
        print -e "--schedules must be positive"
        exit 2
    }
    if $system != "x86_64-linux" {
        print -e "Thread fuzzing requires x86_64-linux with KVM."
        exit 2
    }
    with-project fuzz {|tmp config| fuzz $tmp $config $schedules $crate }
}

def fuzz [tmp: path, config: record, schedules: int, crate: oneof<string, nothing>]: nothing -> int {
    let runners = $config.runners
    let vm = $config.vm
    if $crate != null and $crate not-in $runners {
        print -e $"Unknown crate '($crate)'. Choose from: ($runners | columns | str join ', ')"
        return 2
    }
    let crates = if $crate == null { $config.enabled } else { [$crate] }
    if ($crates | is-empty) {
        print "No crates selected for fuzzing."
        return 0
    }
    let recipe = if $crate == null { $config.workspace } else { $runners | get $crate }
    let suite = (nix build --no-print-missing --out-link ($tmp | path join suite) --print-out-paths $"($recipe)^out" | str trim)
    let package = (nix build --out-link ($tmp | path join rewind) --print-out-paths -f $config.engine | str trim)
    let rewind = $package | path join bin rewind
    let seed = random int 0..2147483647
    let perturbed = $schedules - 1
    let options = [
        --json --seed $seed --schedules $perturbed
        --property exit-zero --property no-crash --property no-orphans --property sdk
        --cores $vm.cores --mem $vm.memSize --cwd /build --store-path $suite
    ]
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
        add-root $name $failure.dir $package
        try {
            ^$rewind log $failure.id | print --raw --no-newline
        } catch {
            print -e $"warning: ($name): could not read log for ($failure.id)"
        }
        for violation in $failure.violations {
            print-violation $"($name), schedule ($failure.schedule)" $violation
        }
        print -e $"Replay ($name): ($rewind) replay ($failure.id)"
        if $report.narrowed != null {
            print-narrowed $name $failure $report.narrowed $package $rewind
        }
        $failed = ($failed | append $name)
    }
    if ($failed | is-not-empty) {
        print -e $"Failed: ($failed | str join ', ')"
        return 1
    }
    0
}

def add-root [name: string, dir: path, package: path] {
    let root = $dir | path join baseline-rewind
    try {
        nix-store --add-root $root --realise $package out> /dev/null
    } catch {
        print -e $"warning: ($name): could not create GC root ($root). Replay before Nix garbage collection removes ($package)."
    }
}

def print-violation [subject: string, violation: record] {
    let step = if $violation.step == null { "" } else { $", step ($violation.step)" }
    print -e $"($subject)($step): ($violation.property): ($violation.why)"
}

def print-narrowed [name: string, failure: record, narrowed: record, package: path, rewind: path] {
    let schedule_0_failed = $failure.schedule == 0
    let recording = if $schedule_0_failed { $narrowed.passing } else { $narrowed.failing }
    let verb = if $schedule_0_failed { "passes" } else { "fails" }
    let last = $narrowed.until - 1
    let steps = if $narrowed.from == $last { $"step ($last) is" } else { $"steps ($narrowed.from)-($last) are" }
    print -e $"($name), schedule ($narrowed.schedule) ($verb) when only ($steps) perturbed. Step ($narrowed.deciding_step) decides it."
    if $recording.id == $failure.id { return }
    add-root $name $recording.dir $package
    if $schedule_0_failed {
        print -e $"Replay ($name), narrowed passing run: ($rewind) replay ($recording.id)"
        return
    }
    for violation in $narrowed.violations {
        print-violation $"($name), schedule ($narrowed.schedule) narrowed" $violation
    }
    print -e $"Replay ($name), narrowed failing run: ($rewind) replay ($recording.id)"
}
