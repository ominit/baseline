export def names [keys: list<string>] {
    let rest = if ($keys | length) > 5 { $" and (($keys | length) - 5) more" } else { "" }
    ($keys | first 5 | str join ', ') + $rest
}

export def changed [old: record, new: record]: nothing -> list<string> {
    $old | columns | append ($new | columns) | uniq
    | where {|key| ($old | get -o $key) != ($new | get -o $key) }
}

def difference [old: list<string>, new: list<string>] {
    let added = $new | where { $in not-in $old } | each { "+" + $in }
    let removed = $old | where { $in not-in $new } | each { "-" + $in }
    names ($added | append $removed)
}

def source-input [drv: record, drvs: record] {
    if $drv.env.src? in $drv.sources { return {tree: $drv.env.src manifest: null} }
    let input = $drv.drvs | where { $in =~ '/[a-z0-9]{32}-(deny-|dependencies-)?source\.drv$' } | get -o 0
    let source = if $input == null { $drv } else { $drvs | get $input }
    {
        tree: ($source.sources | where { $in ends-with '-source' } | get -o 0)
        manifest: $source.env.manifest?
    }
}

def sources [old: record, new: record, drvs: record] {
    let a = source-input $old $drvs
    let b = source-input $new $drvs
    {old: $a.tree new: $b.tree manifest: ($a.manifest != $b.manifest)}
}

def files [pair: record] {
    let paths = if $pair.old != $pair.new and $pair.old != null and $pair.new != null {
        let diff = git diff --no-index --no-ext-diff --no-renames --name-status -z -- $pair.old $pair.new | complete
        if $diff.exit_code not-in [0 1] { error make {msg: $diff.stderr} }
        $diff.stdout | split row (char nul) | drop | chunks 2 | each {|file|
            $file.1 | str replace $"($pair.old)/" "" | str replace $"($pair.new)/" ""
        }
    } else { [] }
    let paths = if $pair.manifest { $paths | prepend Cargo.toml } else { $paths }
    if ($paths | is-empty) { return "source changed" }
    $"source: (names $paths)"
}

def environment [old: record, new: record, drvs: record] {
    let path = {|drv| $drv.drvs | where { $in ends-with '-baseline-unit-environment.drv' } | get -o 0 }
    let before = do $path $old
    let after = do $path $new
    if $before == $after { return }
    if $before == null or $after == null { return "build environment changed" }
    let a = $drvs | get $before | get env
    let b = $drvs | get $after | get env
    let keys = changed $a $b | where { $in not-in [out buildPhase] }
    if ($keys | is-empty) { return }
    let toolchain = {|envs| $envs.nativeBuildInputs | split row ' ' | first | path basename | str substring 33.. }
    if (do $toolchain $a) != (do $toolchain $b) {
        return $"toolchain: (do $toolchain $a) -> (do $toolchain $b)"
    }
    $"environment: ($keys | str join ', ')"
}

def unit [old: record, new: record, drvs: record] {
    let a = $old.env.unit | from json
    let b = $new.env.unit | from json
    let features = difference ($a.entry.features? | default []) ($b.entry.features? | default [])
    let profile = changed $a.profile $b.profile
    let deps = difference ($a.deps | columns) ($b.deps | columns)
    let settings = changed $a.entry $b.entry | where { $in not-in [deps profile features] }
    let builder = {|drv| $drv.drvs | append $drv.sources | where { $in =~ '/[a-z0-9]{32}-baseline-build-[0-9]' } }
    let reasons = [
        (if $features != "" { $"features: ($features)" })
        (if ($profile | is-not-empty) { $"profile: ($profile | str join ', ')" })
        (if $deps != "" { $"dependencies: ($deps)" })
        (if $a.config != $b.config { "Cargo configuration" })
        (if $a.primary != $b.primary { "workspace selection" })
        (if ($settings | is-not-empty) { $"unit settings: ($settings | str join ', ')" })
        (if (do $builder $old) != (do $builder $new) { "builder: baseline-build" })
        (environment $old $new $drvs)
    ] | compact
    let src = if $a.dir != $b.dir { sources $old $new $drvs }
    {reasons: $reasons src: $src parents: $new.drvs}
}

def check [old: record, new: record, drvs: record] {
    let src = {|drv| $drv.env.src? | default ($drv.sources | where { $in ends-with '-source' } | get -o 0) }
    let source = if (do $src $old) != (do $src $new) { sources $old $new $drvs }
    let inputs = $new.drvs | where { $in not-in $old.drvs } | each { $in | path basename | str substring 33..-5 }
    let reasons = if ($inputs | is-not-empty) {
        [$"inputs: ($inputs | str join ', ')"]
    } else if $source == null {
        let fields = changed $old.env $new.env | where { $in != out }
        [$"check settings: ($fields | str join ', ')"]
    } else { [] }
    {reasons: $reasons src: $source parents: []}
}

export def test-check [old: oneof<record, nothing>, new: oneof<record, nothing>] {
    if $old == null { return [added] }
    if $new == null { return [removed] }
    if $old.check == $new.check { return [] }
    let keys = changed $old.env $new.env
    let reasons = [
        (if $old.bundle != $new.bundle { "test bundle changed" })
        (if $old.features? != $new.features? { "feature test bundles changed" })
        (if ($keys | is-not-empty) { $"test environment: ($keys | str join ', ')" })
        (if $old.inputs != $new.inputs { "test inputs changed" })
        (if $old.vm != $new.vm { if $new.vm { "test VM enabled" } else { "test VM disabled" } })
    ] | compact
    if ($reasons | is-empty) and $old.wrapper == $new.wrapper { ["test runner changed"] } else { $reasons }
}

def details [row: record, drvs: record] {
    if $row.group == "test checks" { return {reasons: $row.reasons src: null parents: []} }
    if $row.before == null { return {reasons: [added] src: null parents: []} }
    if $row.after == null { return {reasons: [removed] src: null parents: []} }
    let old = $drvs | get $row.before
    let new = $drvs | get $row.after
    if $row.group == checks { check $old $new $drvs } else { unit $old $new $drvs }
}

def dependents [roots: list<string>, rows: table] {
    mut reached = $roots
    loop {
        let paths = $reached
        let next = $rows | where {|row|
            $row.drv not-in $paths and ($row.parents | any { $in in $paths })
        }
        if ($next | is-empty) { break }
        $reached = $reached | append $next.drv
    }
    $rows | where drv in $reached | get key
}

export def causes [changes: table, drvs: record] {
    let paths = $changes.after | compact
    let rows = $changes | each {|row|
        let info = details $row $drvs
        let parents = $info.parents | where { $in in $paths }
        let reasons = if $info.src == null and ($info.reasons | is-empty) and ($parents | is-empty) {
            ["other derivation inputs"]
        } else { $info.reasons }
        {key: $row.key drv: $row.after parents: $parents reasons: $reasons src: $info.src}
    }
    let indirect = $rows | where { $in.src == null and ($in.reasons | is-empty) }
    $rows | where { $in.src != null or ($in.reasons | is-not-empty) }
    | group-by --to-table src | each {|pair|
        let source = if $pair.src != null { files $pair.src }
        $pair.items | each {|item|
            let reason = $item.reasons | prepend [$source] | compact | str join "; "
            {reason: $reason key: $item.key drv: $item.drv}
        }
    } | flatten | group-by --to-table reason | each {|cause|
        let users = dependents ($cause.items.drv | compact) $indirect
        {reason: $cause.reason keys: $cause.items.key users: $users}
    }
}
