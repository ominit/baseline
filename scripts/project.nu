const units = path self units.nix

def uses-lock [] {
    nix eval --json --impure --file $units --argstr project $"path:($env.PWD)" usesLock | from json
}

export def snapshot [flake: string]: nothing -> string {
    let path = nix flake prefetch --json $flake | from json | get storePath
    let root = mktemp --directory --tmpdir baseline-snapshot.XXXXXX | path join source
    nix-store --realise $path --add-root $root | ignore
    $path
}

export def write-lock [] {
    let formatter = '(builtins.getFlake ("path:" + builtins.getEnv "PWD")).formatter'
    nix run --impure --expr $formatter x86_64-linux -- --no-cache --formatters baseline-lock --quiet Cargo.lock
}

export def relock [] {
    with-env {RUSTC_BOOTSTRAP: '1'} { cargo generate-lockfile --offline --quiet }
    if (uses-lock) { write-lock }
}

export def enable-dynamic [] {
    open --raw flake.nix | str replace 'baseline.rust.enable = true;' 'baseline.rust.enable = true;
          baseline.rust.dynamicDerivations.enable = true;' | save -f flake.nix
}

export def generate [bin: path, baseline: string, dir: path, seed: int, crates: int, --dynamic] {
    let generator = $bin | path join baseline-gen
    ^$generator generate --seed $seed --crates $crates --baseline $"path:($baseline)" $dir
    cd $dir
    if $dynamic { enable-dynamic }
    nix flake lock $"path:($env.PWD)" --output-lock-file flake.lock
    relock
}

export def prepare [project: string, baseline: string, dir: path]: nothing -> string {
    ^cp -r $project $dir
    chmod -R u+w $dir
    cd $dir
    nix flake lock --override-input baseline $"path:($baseline)" --output-lock-file flake.lock
    if (uses-lock) { write-lock }
    $dir
}
