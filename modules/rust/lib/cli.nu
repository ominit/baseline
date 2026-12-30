# Build, test and diagnose this Rust workspace from its Nix development shell.
#
#   baseline perf --against HEAD [filter]         Compare release tests with a Git revision.
#   baseline perf list                           List performance tests in the working copy.
#   baseline perf run TEST [--runs N]            Measure one working-copy test.
#   baseline perf profile TEST [--runs N]        Sample CPU hotspots in one release test.
#     --against REV compares hotspots. --callers rebuilds with frame pointers.
#   baseline perf allocs TEST                  Find functions that request the most heap bytes.
#   baseline fuzz --schedules 10 [--crate NAME]   Look for races and deadlocks in a VM.
#   baseline help perf                            Show measurement rules and examples.
#   baseline help fuzz                            Show VM requirements and replay details.
#
# Project checks:
#   nix fmt                 Format files and refresh baseline.lock when used.
#   nix flake check         Build packages and run tests, Clippy, docs, deny and formatting.
#   nix build .#checks.x86_64-linux.test-NAME -L   Run one crate's test check.
#
# Run from the project directory. Outside the shell use `nix develop -c baseline help`.
# In a Git checkout, Nix ignores untracked files. Stage new files before testing.
def main [command?: string] {
    if $command != null {
        print -e $"Unknown command '($command)'. Run baseline help."
        exit 2
    }
    usage
}

def usage [topic?: string] {
    let name = match $topic {
        null => "main"
        "perf" => "main perf"
        "fuzz" => "main fuzz"
        _ => {
            print -e $"Unknown command '($topic)'. Run baseline help."
            exit 2
        }
    }
    let command = scope commands | where name == $name | first
    $"($command.description)\n\n($command.extra_description)"
}

# Show the workspace commands or help for one command.
def "main help" [command?: string] {
    usage $command
}

def with-project [command: string, run: closure] {
    let tmp = mktemp -d
    let status = try {
        let data = nix build --out-link ($tmp | path join config) --print-out-paths $".#devShells.($system).default.baseline.($command)" | str trim
        do $run $tmp (open --raw $data | from json)
    } finally {
        rm -rf $tmp
    }
    exit $status
}
