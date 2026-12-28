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

    outer=''${LD_LIBRARY_PATH-}
    load_env() {
      eval "$(${jq} -r --arg file "$1" '
        .[$file] | ((.defaults // {} | with_entries(select(.key as $key | env | has($key) | not))) + .env)
        | to_entries[] | "export " + ((.key + "=" + .value) | @sh)
      ' "$binaries/tests.json")"
      export CARGO_MANIFEST_DIR="$work" CARGO_MANIFEST_PATH="$work/Cargo.toml"
      if [ -n "$outer" ]; then
        export LD_LIBRARY_PATH="$LD_LIBRARY_PATH:$outer"
      fi
    }
  '';
in {
  runTests = pkgs.writeShellScript "baseline-run-tests" ''
    ${prepare}
    for file in $(${jq} -r 'keys[]' "$binaries/tests.json"); do
      (
        load_env "$file"
        "$binaries/tests/$file"
      )
    done
  '';

  timeTest = pkgs.writeShellScript "baseline-time-test" ''
    stat=(${lib.getExe pkgs.perf} stat --no-big-num --hybrid-merge)
    if [ $# = 1 ]; then
      exec "''${stat[@]}" -e "$1" -o /dev/stdout -- ${pkgs.coreutils}/bin/true
    fi

    ${prepare}
    load_env "$2"
    test="$binaries/tests/$2"
    if [ $# = 2 ]; then
      tests=$("$test" --list --format terse)
      ignored=$("$test" --list --ignored --format terse)
      grep ': test$' <<< "$tests" | grep -vxF -f <(echo "''${ignored:-:}") || true
      exit
    fi

    results=$(mktemp -d)
    if [ "$5" = whole ]; then
      ${wholeTest} "$4" "$test" "$3" 2>"$results/log" || {
        status=$?
        cat "$results/log" >&2
        exit "$status"
      }
      exit 0
    fi
    export BASELINE_PERF_PROTOCOL=1
    export BASELINE_PERF_CONTROL="$results/control" BASELINE_PERF_ACK="$results/ack"
    mkfifo "$BASELINE_PERF_CONTROL" "$BASELINE_PERF_ACK"
    stat+=(-D -1 --control "fifo:$BASELINE_PERF_CONTROL,$BASELINE_PERF_ACK")
    if ! "''${stat[@]}" -e "$4" -o "$results/stats" -- \
      ${lib.getExe pkgs.time} --quiet --format '%M KiB' --output "$results/memory" \
      "$test" --exact "$3" > "$results/log" 2>&1; then
      grep -vxE 'Events (enabled|disabled)' "$results/log" >&2 || true
      if [ ! -s "$results/memory" ]; then exit 2; fi
      exit 1
    fi
    cat "$results/stats" "$results/memory"
  '';
}
