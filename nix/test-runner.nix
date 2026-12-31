{pkgs}: let
  inherit (pkgs) lib;
  inherit (import ../modules/rust/lib/run-tests.nix {inherit lib pkgs;}) runTests;
  src = pkgs.writeTextDir "member/Cargo.toml" "";
  probe = pkgs.writeShellScript "probe" ''
    set -eu
    test "$CARGO_MANIFEST_DIR" = "$PWD"
    test "$CARGO_MANIFEST_PATH" = "$PWD/Cargo.toml"
    test -f "$CARGO_MANIFEST_PATH"
    test "$entries" = original
    test "$offset" = start
    test "$EMPTY" = ""
    test "$FORCED" = forced
    test "$LD_LIBRARY_PATH" = inner:outer
    printf '%s\n' "$ID"
    printenv CARGO_BIN_EXE_my-app
  '';
  metadata = id:
    builtins.toJSON {
      defaults = {
        EMPTY = "default";
        "CARGO_BIN_EXE_my-app" = "a b\nc=d";
      };
      env = {
        ID = id;
        FORCED = "forced";
        LD_LIBRARY_PATH = "inner";
        CARGO_MANIFEST_DIR = "original";
      };
    };
  extra = pkgs.runCommand "extra-tests" {} ''
    mkdir -p "$out/tests"
    ln -s ${src}/member "$out/src"
    ln -s ${probe} "$out/tests/b"
    ln -s ${probe} "$out/tests/c"
    echo '{"b":{"env":{}},"c":${metadata "third"}}' > "$out/tests.json"
  '';
in
  pkgs.runCommand "test-runner" {} ''
    mkdir tests
    ln -s ${src}/member src
    export EMPTY= FORCED=outer LD_LIBRARY_PATH=outer entries=original offset=start
    runner=${runTests {}}
    echo '{}' > tests.json
    "$runner" "$PWD"

    reject() {
      if "$runner" "$PWD" > log 2> error; then exit 1; fi
      test ! -s log
      grep -qF "$1" error
    }
    rm tests.json
    reject tests.json
    : > tests.json
    reject 'invalid tests.json'
    echo '{"a":${metadata "first"}}' > tests.json
    reject 'tests.json does not match'

    ln -s ${probe} tests/b
    ln -s ${probe} tests/a
    reject 'tests.json does not match'
    echo '{"a":${metadata "first"},"b":{"env":{"bad":1}}}' > tests.json
    reject 'jq: error'

    echo '{"b":${metadata "second"},"a":${metadata "first"}}' > tests.json
    ${runTests {features = extra;}} "$PWD" > log
    printf 'first\na b\nc=d\nsecond\na b\nc=d\nTesting features\nthird\na b\nc=d\n' | diff -u - log
    touch "$out"
  ''
