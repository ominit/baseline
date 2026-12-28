use std assert
use units.nu

export def stale [reason: string] {
    let result = nix eval --option allow-import-from-derivation false --raw .#crate-0000.drvPath | complete
    assert ($result.exit_code != 0) $"accepted a stale plan after changing ($reason)"
    assert ($result.stderr | str contains 'baseline.lock is out of date') $result.stderr
    assert ($result.stderr | str contains $reason) $result.stderr
    assert ($result.stderr | str contains 'nix fmt') $result.stderr
}

export def snapshot [] {
    {graph: (open --raw baseline.lock | from json) paths: (units paths $env.PWD)}
}

def build-inputs [paths: record, --dynamic] {
    let groups = $paths | reject checks
    let drvs = nix derivation show ...($groups | values | each { values } | flatten | uniq) | from json | get derivations
    let specs = $groups | items {|group, members|
        $members | items {|name, path|
            let drv = $drvs | get ($path | path basename)
            if not $dynamic or $group in [test tests] {
                assert ('path' in $drv.outputs.out) $"($name) has no input-addressed output"
            }
            let attrs = $drv.env | reject out
            let ca = 'hashAlgo' in $drv.outputs.out
            let expected = $dynamic and $group == 'release' and $name in ['crate-0000 lib' 'crate-0002 lib' 'crate-0004 lib']
            assert ($ca == $expected) $"expected CA=($expected) for ($group) ($name)"
            let inputs = if $ca {
                $attrs | reject outputs compileLog | update unit {|row| $row.unit | from json | reject metadata compileLog | to json -r }
            } else { $attrs }
            {key: $"($group) ($name)" path: $path env: $inputs}
        }
    } | flatten | sort-by key
    let expr = '{ paths }: { outputs = builtins.map (path: builtins.outputOf (builtins.storePath path) "out") (builtins.fromJSON paths); }'
    let outputs = nix eval --impure --json --expr $expr --argstr paths ($specs.path | to json -r) outputs | from json
    let json = $specs | reject path | to json -r | str replace -ar '/[a-z0-9]{32}-baseline-build-' '/baseline-build-'
    $outputs | zip $specs.key | reduce -f $json {|pair, text| $text | str replace -a $pair.0 $pair.1 }
    | str replace -ar `/nix/store/[a-z0-9]{32}-baseline-test-doctest-paths/` "test "
}

export def same-plan [locked: record, generated: record] {
    assert ($generated.graph == ($locked.graph | reject git inputs)) 'dynamic plan differs from the lock'
    assert (($generated.paths.checks | reject treefmt) == ($locked.paths.checks | reject treefmt)) 'dynamic checks differ from locked ones'
    assert ((build-inputs $generated.paths --dynamic) == (build-inputs $locked.paths)) 'dynamic unit or bundle inputs differ from locked ones'
}

def package [key: string] {
    $key | split row ' ' | first | split row '@' | first
}

def affected [graph: record, seeds: list<string>] {
    mut keys = $seeds
    loop {
        let previous = $keys
        let scripts = $previous | any { $in =~ ' build-script run( host)?$' }
        $keys = $graph.units | columns | where {|key|
            $key in $previous or ($scripts and ($key ends-with ' doctest')) or (
                ($graph.units | get $key).deps? | default [] | any { $in in $previous }
            )
        }
        if $keys == $previous { return $keys }
    }
}

def expected [before: record, after: record, sources: list<string>] {
    let roots = $before.roots | append $after.roots | uniq
    let all = $before.units | merge $after.units
    let seeds = $all | columns | where {|key|
        $key in $sources or (package $key) in $sources or ($before.units | get -o $key) != ($after.units | get -o $key)
    }
    let keys = [$before $after] | each {|graph| affected $graph ($seeds | where { $in in $graph.units }) } | flatten | uniq
    let packages = $roots | where { $in in $keys } | each { package $in } | uniq
    {keys: $keys packages: $packages}
}

def changes [before: record, after: record, sources: list<string>] {
    let release = expected $before.release $after.release $sources
    let test = expected $before.test $after.test $sources
    {release: $release.keys test: $test.keys packages: $release.packages tests: $test.packages}
}

export def check [label: string, before: record, after: record, ...sources: string, --also-allowed: list<string> = [], --checks: list<string> = []] {
    let rerun = $before.paths.checks | columns | where {|name| ($before.paths.checks | get $name) != ($after.paths.checks | get $name) }
    assert (($rerun | sort) == ($checks | sort)) $"($label) reran ($rerun | sort | to nuon) instead of ($checks | sort | to nuon)"
    let required = changes $before.graph $after.graph $sources
    let allowed = if ($also_allowed | is-empty) { $required } else {
        changes $before.graph $after.graph ($sources | append $also_allowed)
    }
    let counts = [release test packages tests] | each {|group|
        let old = $before.paths | get $group
        let new = $after.paths | get $group
        let changed = $old | columns | append ($new | columns) | uniq | where {|key|
            ($old | get -o $key) != ($new | get -o $key)
        }
        let missing = $required | get $group | where { $in not-in $changed }
        let extra = $changed | where { $in not-in ($allowed | get $group) }
        assert ($missing | is-empty) $"($label) ($group) incorrectly cached: ($missing | to nuon)"
        assert ($extra | is-empty) $"($label) ($group) unexpectedly rebuilt: ($extra | to nuon)"
        $changed | length
    }
    print $"($label) passed. Changed units: release ($counts.0), test ($counts.1). Packages: ($counts.2). Test bundles: ($counts.3)."
}

export def add-text [file: path, text: string] {
    let src = if ($file | path exists) { open --raw $file }
    try {
        mkdir ($file | path dirname)
        $text | save --append $file
        snapshot
    } finally {
        if $src == null { rm $file } else { $src | save -f $file }
    }
}

export def edit [file: path] {
    add-text $file "\npub const CACHE_PROBE: usize = 1;\n"
}
