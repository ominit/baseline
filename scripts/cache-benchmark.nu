use build-stats.nu
use perf.nu

export def edits [] {
    let consumer = 'path:.#crate-0001'
    let leaf = 'path:.#crate-0009'
    {
        "test only": {target: $consumer file: crates/crate-0000/src/tests.rs item: 'const _'}
        "shared API": {target: $consumer file: crates/crate-0000/src/lib.rs item: 'pub const PROBE'}
        "leaf API": {target: $leaf file: crates/crate-0009/src/lib.rs item: 'pub const PROBE'}
        "leaf binary": {target: $leaf file: crates/crate-0009/src/bin/crate-0009-b0.rs item: 'const _'}
    }
}

export def measure [case: record] {
    if $case.file? == null { return (build-stats measure [$case.target]) }
    let original = open --raw $case.file
    try {
        $"\n($case.item): &str = \"(random uuid)\";\n" | save -a $case.file
        build-stats measure [$case.target]
    } finally {
        $original | save -f $case.file
    }
}

export def main [runs: int] {
    let system = nix eval --raw --impure --expr builtins.currentSystem
    let manifest = open --raw Cargo.toml
    let targets = open Cargo.toml | get workspace.members | each { $"path:.#($in | path basename)" }
    nix build --option allow-import-from-derivation false --no-link ...$targets
    let samples = try {
        1..$runs | each {
            let id = random uuid
            $manifest + $"\n[workspace.metadata]\nprobe = \"($id)\"\n" | save -f Cargo.toml
            {
                eval: (perf eval-stats $env.PWD $system)
                clean: (build-stats measure $targets).stats
                unchanged: (build-stats measure $targets).stats
            } | merge (edits | items {|name, case| [$name (measure $case).stats] } | into record)
        }
    } finally {
        $manifest | save -f Cargo.toml
    }
    print (perf medians $samples.eval | update cells { perf round $in })
    $samples | columns | skip 1 | each {|case|
        let row = perf medians ($samples | get $case)
        {
            edit: $case
            compiles: $row.compilations
            "wall ms": ($row.wall // 1ms)
            "rust ms": ($row.compiling // 1ms)
            "cache only ms": ($row."cache only" // 1ms)
            "other ms": ($row."other wall" // 1ms)
        }
    }
}
