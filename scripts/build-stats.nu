def busy [spans: list] {
    mut elapsed = 0sec
    mut last = 0sec
    for span in ($spans | sort-by start) {
        if $span.stop > $last {
            $elapsed += $span.stop - ([$last $span.start] | math max)
            $last = $span.stop
        }
    }
    $elapsed
}

def compilations [builds: list] {
    if ($builds | is-empty) { return [] }
    let drvs = nix derivation show ...($builds.drv | uniq) | from json | get derivations
    $builds | where {|build|
        let attrs = ($drvs | get ($build.drv | path basename)).env
        if $attrs.passAsFile? != "unit" { return false }
        let key = ($attrs.unit | from json).key
        $key !~ ' (run|doctest)( host)?$'
    }
}

export def critical-path [graph: table, times: record]: nothing -> duration {
    if ($graph | is-empty) { return 0sec }
    let nodes = $graph | each {|node| [$node.drv $node] } | into record
    let order = $graph | each {|node|
        $node.inputs | append $node.drv | each {|input| $"($input) ($node.drv)" }
    } | flatten | str join "\n" | ^tsort | lines
    let finish = $order | reduce --fold {} {|drv, finish|
        let node = $nodes | get -o $drv
        if $node == null { return $finish }
        let start = $node.inputs | each {|input| $finish | get -o $input } | append 0sec | math max
        let time = if $node.rebuild == null { 0sec } else { $times | get $node.rebuild }
        $finish | insert $drv ($start + $time)
    }
    $finish | values | math max
}

export def summarize [elapsed: duration, events: list] {
    let starts = $events | where action == start | where type in [100 101 105 108 109]
    let stops = $events | where action == stop
    let spans = if ($starts | is-empty) { [] } else {
        let end = $stops | select id at | rename id stop
        $starts | select id type at fields | rename id type start fields | join $end id
    }
    let builds = $spans | where type == 105 | each {|span| $span | insert drv $span.fields.0 }
    let rust = compilations $builds
    let compile = busy $rust
    let active = busy ($rust | append ($spans | where type != 105))
    let times = $builds | reduce -f {} {|build, times|
        let previous = $times | get -o $build.drv | default 0sec
        $times | upsert $build.drv ($previous + ($build.stop - $build.start))
    }
    {
        times: $times
        stats: {
            wall: $elapsed
            compilations: ($rust | length)
            compiling: $compile
            "cache only": ($active - $compile)
            "other wall": ($elapsed - $active)
        }
    }
}

export def measure [targets: list<string>, --rebuild] {
    if ($targets | is-empty) { return (summarize 0sec []) }
    let flags = if $rebuild { [--rebuild] } else { [] }
    let start = date now
    let lines = ^nix build --option allow-import-from-derivation false --no-link --json --log-format internal-json ...$flags ...$targets o+e>| lines
        | where { $in !~ '^@nix \{"action":"result"' }
        | each {|line| {at: ((date now) - $start) line: $line} }
    let elapsed = (date now) - $start
    let events = $lines | where { $in.line starts-with "@nix " }
        | each {|event| $event.line | str substring 5.. | from json | insert at $event.at }
    let results = $lines | where { $in.line starts-with '[' }
    if ($results | is-empty) or (($results.0.line | from json | length) != ($targets | length)) {
        let errors = $events | where action == msg | get msg | last 10 | str join "\n"
        error make {msg: $"Nix did not build all benchmark targets:\n($errors)"}
    }
    summarize $elapsed $events
}
