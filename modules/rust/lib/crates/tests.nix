{lib}: let
  semver = import ./semver.nix {inherit lib;};
  matching = req: versions: builtins.filter (semver.matches req) versions;
  versions = ["0.0.3" "0.0.4" "0.1.0" "0.1.5" "0.2.0" "1.0.0-rc.1" "1.0.0" "1.2.3" "1.3.0" "2.0.0"];
in
  lib.runTests {
    testCaret = {
      expr = map (req: matching req versions) ["1.2" "^0.1.2" "0.0.3" "^0" "1"];
      expected = [
        ["1.2.3" "1.3.0"]
        ["0.1.5"]
        ["0.0.3"]
        ["0.0.3" "0.0.4" "0.1.0" "0.1.5" "0.2.0"]
        ["1.0.0" "1.2.3" "1.3.0"]
      ];
    };
    testTildeAndWildcard = {
      expr = map (req: matching req versions) ["~1.2" "~1" "1.*" "*" "0.1.*"];
      expected = [
        ["1.2.3"]
        ["1.0.0" "1.2.3" "1.3.0"]
        ["1.0.0" "1.2.3" "1.3.0"]
        ["0.0.3" "0.0.4" "0.1.0" "0.1.5" "0.2.0" "1.0.0" "1.2.3" "1.3.0" "2.0.0"]
        ["0.1.0" "0.1.5"]
      ];
    };
    testComparisons = {
      expr = map (req: matching req versions) [">=1.2, <2" ">1.2" "<=0.1" "=1.2.3" "<0.1.0"];
      expected = [
        ["1.2.3" "1.3.0"]
        ["1.3.0" "2.0.0"]
        ["0.0.3" "0.0.4" "0.1.0" "0.1.5"]
        ["1.2.3"]
        ["0.0.3" "0.0.4"]
      ];
    };
    testPreRelease = {
      expr = map (req: matching req versions) ["^1.0.0-rc.1" "^1.0.0-rc.0"];
      expected = [
        ["1.0.0-rc.1" "1.0.0" "1.2.3" "1.3.0"]
        ["1.0.0-rc.1" "1.0.0" "1.2.3" "1.3.0"]
      ];
    };
    testRelease = {
      expr = semver.release "1.0.0-rc.1+build";
      expected = "1.0.0";
    };
  }
