export def snapshot [flake: string]: nothing -> string {
    nix flake prefetch --json $flake | from json | get storePath
}

export def write-lock [] {
    let formatter = '(builtins.getFlake ("path:" + builtins.getEnv "PWD")).formatter'
    nix run --impure --expr $formatter x86_64-linux -- --no-cache --formatters baseline-lock --quiet Cargo.lock
}

export def relock [] {
    with-env {RUSTC_BOOTSTRAP: '1'} { cargo generate-lockfile --offline --quiet }
    write-lock
}

export def generate [bin: path, baseline: string, dir: path, seed: int, crates: int] {
    let generator = $bin | path join baseline-gen
    ^$generator generate --seed $seed --crates $crates --baseline $"path:($baseline)" $dir
    cd $dir
    nix flake lock $"path:($env.PWD)" --output-lock-file flake.lock
    relock
}

export def prepare [project: string, baseline: string, dir: path]: nothing -> string {
    ^cp -r $project $dir
    chmod -R u+w $dir
    cd $dir
    nix flake lock --override-input baseline $"path:($baseline)" --output-lock-file flake.lock
    write-lock
    $dir
}
