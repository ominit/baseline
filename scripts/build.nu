export def main [installables: list<string>, --logs]: nothing -> record<ok: bool, log: string, failed: table<drv: string, reason: string>> {
    let flags = if $logs { [--print-build-logs] } else { [] }
    let result = nix build --no-link --keep-going ...$flags ...$installables | complete
    let errors = $result.stderr | lines | where { $in =~ '^error: (?!Cannot build |build of )' } | uniq
    if $result.exit_code != 0 and ($errors | is-not-empty) {
        error make {msg: $"nix build stopped early:\n($errors | str join "\n")"}
    }
    let failed = $result.stderr
    | parse --regex `Cannot build '/nix/store/[0-9a-z]+-(?<drv>[^']+)\.drv'\.\s+Reason: (?<reason>[^\n]+)`
    | where reason !~ 'dependenc(y|ies) failed'
    | uniq
    {ok: ($result.exit_code == 0) log: $result.stderr failed: $failed}
}
