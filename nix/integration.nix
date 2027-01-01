{
  inputs,
  pkgs,
  baseline,
}: let
  inherit (pkgs) lib;
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../flake.nix
      ../flake.lock
      ../nix
      (lib.fileset.difference ../modules (lib.fileset.fileFilter (file: file.hasExt "nu") ../modules/rust/lib))
      ../Cargo.toml
      ../Cargo.lock
      ../rust-toolchain.toml
      ../crates/baseline-build
      ../crates/baseline-lock
    ];
  };
  scripts = lib.fileset.toSource {
    root = ../scripts;
    fileset = lib.fileset.unions [
      ../scripts/integration.nu
      ../scripts/project.nu
      ../scripts/build.nu
      ../scripts/build-stats.nu
      ../scripts/perf.nu
      ../scripts/units.nu
      ../scripts/units.nix
      ../scripts/test-feature-sets.nu
      ../scripts/test-generated.nu
    ];
  };
  seed = lib.fromHexString (builtins.substring 0 7 (builtins.hashFile "sha256" ../flake.lock));
  integration = mode:
    pkgs.runCommand "integration-${mode}" {
      requiredSystemFeatures = ["recursive-nix"];
      nativeBuildInputs = [pkgs.nix.nix-cli pkgs.nushell baseline.rust.toolchain];
      sources = builtins.attrValues (removeAttrs inputs ["self"]);
      # Recursive Nix can't add a path the host already mounts through sandbox-paths unless it is an input.
      lockTools = pkgs.nix-prefetch-git;
      NIX_CONFIG = ''
        experimental-features = nix-command flakes recursive-nix ca-derivations dynamic-derivations
        allow-import-from-derivation = false
      '';
    } ''
      export HOME="$TMPDIR"
      nu -n ${scripts}/integration.nu ${src} \
        ${baseline.crates.baseline-gen}/bin \
        ${baseline.crates.baseline-compare}/bin/baseline-compare \
        ${toString seed} ${lib.optionalString (mode == "dynamic") "--dynamic"}
      touch "$out"
    '';
in {
  runner = import ./test-runner.nix {inherit pkgs;};
  cli =
    pkgs.runCommand "test-baseline-cli" {
      nativeBuildInputs = [pkgs.nushell] ++ lib.filter (package: lib.getName package == "baseline") baseline.devShell.packages;
      src = lib.fileset.toSource {
        root = ../.;
        fileset = lib.fileset.unions [
          ../modules/rust/lib/cli.nu
          ../modules/rust/lib/fuzz.nu
          ../scripts/test-fuzz-failures.nu
          ../modules/rust/lib/perf-profile.nu
          ../modules/rust/lib/perf-report.nu
          ../scripts/test-perf-profile.nu
        ];
      };
    } ''
      export HOME="$TMPDIR"
      baseline help > help
      grep -F 'baseline perf --against' help
      grep -F 'baseline fuzz --schedules' help
      grep -F 'baseline perf list' help
      grep -F 'baseline perf run' help
      grep -F 'baseline perf profile' help
      grep -F 'baseline perf allocs' help
      baseline help perf | grep -F 'baseline perf --against'
      baseline help fuzz | grep -F 'baseline fuzz --schedules'
      nu -n "$src/scripts/test-fuzz-failures.nu"
      nu -n "$src/scripts/test-perf-profile.nu"
      touch "$out"
    '';
  allocation-capture = let
    profiler = import ../modules/rust/lib/allocs {inherit pkgs;};
    fixture = ../scripts/test-perf/pages.c;
  in
    pkgs.runCommandCC "test-allocation-capture" {} ''
      $CC -Wall -Werror ${fixture} -o pages
      $CC -Wall -Werror -static -L${pkgs.glibc.static}/lib ${fixture} -o parent
      mkdir dynamic static
      ${profiler}/run ${profiler}/record.so "$PWD/dynamic" "$PWD/pages" pages > report
      grep -F $'1\t101\tpages\tmain' report
      grep -F $'1\t203\tpages\tmain' report
      if ${profiler}/run ${profiler}/record.so "$PWD/static" "$PWD/parent" "$PWD/pages" 2> error; then
        exit 1
      fi
      grep -F "profiler did not load" error
      touch "$out"
    '';
  integration-locked = integration "locked";
  integration-dynamic = integration "dynamic";
}
