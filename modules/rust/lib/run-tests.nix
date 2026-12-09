{
  lib,
  pkgs,
}:
pkgs.writeShellScript "baseline-run-tests" ''
  set -euo pipefail
  binaries=$1
  export RUST_BACKTRACE=1

  work=$(mktemp -d)
  cp -r "$binaries/src/." "$work"
  chmod -R u+w "$work"
  cd "$work"

  outer=''${LD_LIBRARY_PATH-}
  for file in $(${lib.getExe pkgs.jq} -r 'keys[]' "$binaries/tests.json"); do
    (
      eval "$(${lib.getExe pkgs.jq} -r --arg file "$file" '.[$file].env | to_entries[] | "export \(.key)=\(.value | @sh)"' "$binaries/tests.json")"
      export CARGO_MANIFEST_DIR="$work" CARGO_MANIFEST_PATH="$work/Cargo.toml"
      if [ -n "$outer" ]; then
        export LD_LIBRARY_PATH="$LD_LIBRARY_PATH:$outer"
      fi
      "$binaries/tests/$file"
    )
  done
''
