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

    load_env() {
      local -a vars
      mapfile -d "" -t vars < <(${jq} --raw-output0 --arg file "$1" '
        env as $outer | .[$file]
        | ((.defaults // {} | with_entries(select(.key as $key | $outer | has($key) | not))) + .env)
        | if ($outer.LD_LIBRARY_PATH // "") != "" then .LD_LIBRARY_PATH += (":" + $outer.LD_LIBRARY_PATH) else . end
        | to_entries[] | .key + "=" + .value
      ' "$binaries/tests.json")
      wait "$!"
      test_env=(${pkgs.coreutils}/bin/env -- "''${vars[@]}"
        CARGO_MANIFEST_DIR="$work" CARGO_MANIFEST_PATH="$work/Cargo.toml")
    }
  '';
  skipSeen = ''
    if [[ -v seen[''${test##*/}] ]]; then continue; fi
    seen[''${test##*/}]=1
  '';
  runBundle = skip: ''
    ${prepare}
    shopt -s nullglob
    tests=("$binaries"/tests/*)
    ${jq} -e --args 'keys == ($ARGS.positional | sort) or error("tests.json does not match the test binaries")' \
      -- "''${tests[@]##*/}" < "$binaries/tests.json" > /dev/null
    for test in "''${tests[@]}"; do
      ${skip}load_env "''${test##*/}"
      "''${test_env[@]}" "$test"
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

  timeTest = pkgs.writeShellScript "baseline-time-test" ''
    stat=(${lib.getExe pkgs.perf} stat --no-big-num --hybrid-merge)
    if [ $# = 1 ]; then
      exec "''${stat[@]}" -e "$1" -o /dev/stdout -- ${pkgs.coreutils}/bin/true
    fi

    ${prepare}
    load_env "$2"
    test="$binaries/tests/$2"
    if [ $# = 2 ]; then
      tests=$("''${test_env[@]}" "$test" --list --format terse)
      ignored=$("''${test_env[@]}" "$test" --list --ignored --format terse)
      grep ': test$' <<< "$tests" | grep -vxF -f <(echo "''${ignored:-:}") || true
      exit
    fi

    results=$(mktemp -d)
    if [ "$5" = whole ]; then
      "''${test_env[@]}" ${wholeTest} "$4" "$test" "$3" 2>"$results/log" || {
        status=$?
        cat "$results/log" >&2
        exit "$status"
      }
      exit 0
    fi
    control="$results/control"
    ack="$results/ack"
    mkfifo "$control" "$ack"
    test_env+=(BASELINE_PERF_PROTOCOL=1 BASELINE_PERF_CONTROL="$control" BASELINE_PERF_ACK="$ack")
    stat+=(-D -1 --control "fifo:$control,$ack")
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
