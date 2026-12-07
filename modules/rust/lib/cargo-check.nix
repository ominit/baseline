{
  lib,
  stdenv,
  rustToolchain,
  src,
  cargoArtifacts,
  cargoDeps,
  native,
}: {
  name,
  command,
  dependenciesCommand ? null,
  nativeBuildInputs ? [],
  env ? {},
}: let
  mkCargoDerivation = {script, ...} @ args:
    stdenv.mkDerivation ((removeAttrs args ["script"])
      // {
        version = "0.0.0";
        strictDeps = true;
        nativeBuildInputs = [rustToolchain] ++ native.nativeBuildInputs ++ nativeBuildInputs;
        inherit (native) buildInputs;
        postPatch = ''
          diff -u ${cargoDeps}/Cargo.lock Cargo.lock
          mkdir -p .cargo
          sed "s|^directory = .*|directory = \"${cargoDeps}\"|" ${cargoDeps}/.cargo/config.toml >> .cargo/config.toml
        '';
        env = native.env // env;
        buildPhase = ''
          export HOME="$TMPDIR/home"
          mkdir -p "$HOME"
          export CARGO_TARGET_DIR="$TMPDIR/target"
          export CARGO_TERM_COLOR=always
          export CARGO_BUILD_JOBS="$NIX_BUILD_CORES"
          export NEXTEST_TEST_THREADS="$NIX_BUILD_CORES"

          runHook preBuild
          ${script}
          runHook postBuild
        '';
      });
  dependencies = mkCargoDerivation {
    pname = "${name}-dependencies";
    src = cargoArtifacts.source;
    script = ''
      ${dependenciesCommand}
      ${cargoArtifacts.removeMembers ''"$CARGO_TARGET_DIR"''}
    '';
    installPhase = ''
      cp -r "$CARGO_TARGET_DIR" "$out"
    '';
    dontFixup = true;
  };
in
  mkCargoDerivation {
    pname = name;
    inherit src;
    script =
      lib.optionalString (dependenciesCommand != null) (cargoArtifacts.restore dependencies ''"$CARGO_TARGET_DIR"'')
      + command;
    installPhase = ''
      mkdir -p "$out"
    '';
    passthru = lib.optionalAttrs (dependenciesCommand != null) {inherit dependencies;};
  }
