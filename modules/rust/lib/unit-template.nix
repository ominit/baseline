{
  lib,
  stdenv,
  rustToolchain,
  builder,
}: inputs: let
  # setup puts the output path in the rpath and part of its hash in -frandom-seed, so each unit fills in its own.
  environment = stdenv.mkDerivation {
    name = "baseline-unit-environment";
    dontUnpack = true;
    dontConfigure = true;
    dontInstall = true;
    dontFixup = true;
    strictDeps = true;
    nativeBuildInputs = [rustToolchain] ++ inputs.nativeBuildInputs;
    inherit (inputs) buildInputs;
    env = {CARGO_NET_OFFLINE = "true";} // inputs.env;
    buildPhase = ''
      runHook preBuild
      unset name buildPhase NIX_BUILD_CORES NIX_BUILD_TOP NIX_LOG_FD OLDPWD PWD SHLVL TEMP TEMPDIR TMP TMPDIR
      environment=$(export -p)
      environment=''${environment//"$out"/@out@}
      hash=''${out##*/}
      echo "''${environment//"''${hash:0:10}"/@seed@}" > "$out"
    '';
  };
in {
  inherit (stdenv.buildPlatform) system;
  builder = stdenv.shell;
  args = [
    "-ec"
    ''
      environment=$(< ${environment})
      environment=''${environment//@out@/"$out"}
      hash=''${out##*/}
      eval "''${environment//@seed@/"''${hash:0:10}"}"
      exec ${lib.getExe builder} "$unitPath"
    ''
  ];
  passAsFile = ["unit"];
}
