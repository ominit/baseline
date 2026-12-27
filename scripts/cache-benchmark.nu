use build-stats.nu
use perf.nu

def edit [target: string, file: path, text: string] {
    let original = open --raw $file
    try {
        $text | save -a $file
        (build-stats measure [$target]).stats
    } finally {
        $original | save -f $file
    }
}

export def main [runs: int] {
    let system = nix eval --raw --impure --expr builtins.currentSystem
    let manifest = open --raw Cargo.toml
    let targets = open Cargo.toml | get workspace.members | each { $".#($in | path basename)" }
    let consumer = '.#crate-0001'
    let leaf = '.#crate-0009'
    nix build --option allow-import-from-derivation false --no-link ...$targets
    let samples = try {
        1..$runs | each {
            let id = random uuid
            $manifest + $"\n[workspace.metadata]\nprobe = \"($id)\"\n" | save -f Cargo.toml
            let api = $"\npub const PROBE: &str = \"($id)\";\n"
            let unused = $"\nconst _: &str = \"($id)\";\n"
            {
                eval: (perf eval-stats $env.PWD $system)
                clean: (build-stats measure $targets).stats
                unchanged: (build-stats measure $targets).stats
                "test only": (edit $consumer crates/crate-0000/src/tests.rs $unused)
                "shared API": (edit $consumer crates/crate-0000/src/lib.rs $api)
                "leaf API": (edit $leaf crates/crate-0009/src/lib.rs $api)
                "leaf binary": (edit $leaf crates/crate-0009/src/bin/crate-0009-b0.rs $unused)
            }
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
