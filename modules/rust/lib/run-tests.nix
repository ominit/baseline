{
  lib,
  pkgs,
}: let
  jq = lib.getExe pkgs.jq;
  wholeTest = pkgs.runCommandCC "baseline-time-whole-test" {} ''
    $CC -O2 -Wall -Werror ${./time-test.c} -o "$out"
  '';
  prepare = ''
    set -euo pipefail
    binaries=$1
    export RUST_BACKTRACE="''${RUST_BACKTRACE-1}"

    work=$(mktemp -d)
    member=$(readlink -f "$binaries/src")
    relative=''${member#${builtins.storeDir}/}
    root=${builtins.storeDir}/''${relative%%/*}
    cp -r "$root/." "$work"
    chmod -R u+w "$work"
    work+=''${member#"$root"}
    cd "$work"

    read_envs() {
      local mode=$1
      shift
      mapfile -d "" -t __baseline_entries < <(${jq} --raw-output0 -s --arg mode "$mode" --args '
        if length != 1 or (.[0] | type) != "object" then error("invalid tests.json") else .[0] end
        | if $mode == "bundle" and keys != ($ARGS.positional | sort)
          then error("tests.json does not match the test binaries") else . end
        | env as $outer | $ARGS.positional[] as $file | .[$file]
        | ((.defaults // {} | with_entries(select(.key as $key | $outer | has($key) | not))) + .env)
        | if ($outer.LD_LIBRARY_PATH // "") != "" then .LD_LIBRARY_PATH += (":" + $outer.LD_LIBRARY_PATH) else . end
        | to_entries | (length | tostring), (.[] | .key + "=" + .value)
      ' -- "$@" < "$binaries/tests.json")
      wait "$!"
      __baseline_offset=0
    }

    next_env() {
      local count=''${__baseline_entries[__baseline_offset++]}
      test_env=(${pkgs.coreutils}/bin/env -- "''${__baseline_entries[@]:__baseline_offset:count}"
        CARGO_MANIFEST_DIR="$work" CARGO_MANIFEST_PATH="$work/Cargo.toml")
      ((__baseline_offset += count))
    }
  '';
  prepareTest = ''
    ${prepare}
    read_envs single "$2"
    next_env
    test="$binaries/tests/$2"
    if [ $# = 2 ]; then
      tests=$("''${test_env[@]}" "$test" --list --format terse)
      ignored=$("''${test_env[@]}" "$test" --list --ignored --format terse)
      grep ': test$' <<< "$tests" | grep -vxF -f <(echo "''${ignored:-:}") || true
      exit
    fi

    results=$(mktemp -d)
  '';
  skipSeen = ''
    if [[ -v seen[''${test##*/}] ]]; then continue; fi
    seen[''${test##*/}]=1
  '';
  runBundle = skip: ''
    ${prepare}
    shopt -s nullglob
    tests=("$binaries"/tests/*)
    read_envs bundle "''${tests[@]##*/}"
    for test in "''${tests[@]}"; do
      next_env
      ${skip}"''${test_env[@]}" "$test"
    done
  '';
in {
  runTests = extra:
    pkgs.writeShellScript "baseline-run-tests" (
      if extra == {}
      then runBundle ""
      else ''
        set -euo pipefail
        declare -A seen
        run_bundle() {
          ${runBundle skipSeen}
        }
        run_bundle "$1"
        ${lib.concatStrings (lib.mapAttrsToList (profile: bundle: ''
            echo ${lib.escapeShellArg "Testing ${profile}"}
            run_bundle ${bundle}
          '')
          extra)}
      ''
    );

  allocTest = let
    allocs = import ./allocs {inherit pkgs;};
  in
    pkgs.writeShellScript "baseline-alloc-test" ''
      ${prepareTest}
      if ! "''${test_env[@]}" ${allocs}/run ${allocs}/record.so "$results" "$test" "$3" \
        > "$results/sites" 2> "$results/log"; then
        cat "$results/log" >&2
        exit 1
      fi
      ${pkgs.binutils-unwrapped}/bin/c++filt -s rust -i < "$results/sites"
    '';

  timeTest = pkgs.writeShellScript "baseline-time-test" ''
    stat=(${lib.getExe pkgs.perf} stat --no-big-num --hybrid-merge)
    if [ $# = 1 ]; then
      exec "''${stat[@]}" -e "$1" -o /dev/stdout -- ${pkgs.coreutils}/bin/true
    fi

    ${prepareTest}
    if [ "$5" = whole ] && [ "$4" != profile ]; then
      "''${test_env[@]}" ${wholeTest} "$4" "$test" "$3" 2>"$results/log" || {
        status=$?
        cat "$results/log" >&2
        exit "$status"
      }
      exit 0
    fi
    control=()
    if [ "$5" = sections ]; then
      mkfifo "$results/control" "$results/ack"
      test_env+=(BASELINE_PERF_PROTOCOL=1 BASELINE_PERF_CONTROL="$results/control" BASELINE_PERF_ACK="$results/ack")
      control=(-D -1 --control "fifo:$results/control,$results/ack")
    fi
    if [ "$4" = profile ]; then
      stacks=()
      if [ "''${6-}" = callers ]; then
        stacks=(--user-callchains --call-graph fp)
      fi
      if ! "''${test_env[@]}" ${lib.getExe pkgs.perf} record -N -e cpu-clock:u -F 997 "''${stacks[@]}" \
        "''${control[@]}" -o "$results/perf.data" -- "$test" --exact "$3" > "$results/log" 2>&1; then
        cat "$results/log" >&2
        exit 1
      fi
      if [ "$5" = sections ] && ! grep -qx "Events enabled" "$results/log"; then
        echo "No section was measured during recording." >&2
        exit 1
      fi
      ${lib.getExe pkgs.perf} report -i "$results/perf.data" --stdio \
        --no-inline --no-children -g none -F sample,period,dso,symbol -t '|' --percent-limit 0
      if [ "''${6-}" = callers ]; then
        echo '# Callers'
        ${lib.getExe pkgs.perf} script -i "$results/perf.data" --no-inline --max-stack 5 -F period,ip,sym,dso
      fi
      exit 0
    fi
    stat+=("''${control[@]}")
    if ! "''${test_env[@]}" "''${stat[@]}" -e "$4" -o "$results/stats" -- \
      ${lib.getExe pkgs.time} --quiet --format '%M KiB' --output "$results/memory" \
      "$test" --exact "$3" > "$results/log" 2>&1; then
      grep -vxE 'Events (enabled|disabled)' "$results/log" >&2 || true
      if [ ! -s "$results/memory" ]; then exit 2; fi
      exit 1
    fi
    cat "$results/stats" "$results/memory"
  '';
}
