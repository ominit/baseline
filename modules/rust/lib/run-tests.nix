{
  lib,
  pkgs,
}: let
  jq = lib.getExe pkgs.jq;
  prepare = ''
    set -euo pipefail
    binaries=$1
    export RUST_BACKTRACE=1

    work=$(mktemp -d)
    cp -r "$binaries/src/." "$work"
    chmod -R u+w "$work"
    cd "$work"

    outer=''${LD_LIBRARY_PATH-}
    load_env() {
      eval "$(${jq} -r --arg file "$1" '.[$file].env | to_entries[] | "export \(.key)=\(.value | @sh)"' "$binaries/tests.json")"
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
    start=$EPOCHREALTIME
    if ! ${lib.getExe pkgs.time} --format %M --output "$results/memory" "$test" --exact "$3" > "$results/log" 2>&1; then
      cat "$results/log" >&2
      exit 1
    fi
    end=$EPOCHREALTIME
    echo "$((''${end/./} - ''${start/./})) $(< "$results/memory")"
  '';
}
