{
  shell,
  builder,
  config,
}: attrs: let
  # setup puts the output path in the rpath and part of its hash in -frandom-seed, so each unit fills in its own.
  environment = derivation (attrs
    // {
      buildPhase = ''
        runHook preBuild
        mkdir "$out"
        ${builder} --describe-host ${config} > "$out/host.json"
        unset name buildPhase NIX_BUILD_CORES NIX_BUILD_TOP NIX_LOG_FD OLDPWD PWD SHLVL TEMP TEMPDIR TMP TMPDIR
        environment=$(export -p)
        environment=''${environment//"$out"/@out@}
        hash=''${out##*/}
        echo "''${environment//"''${hash:0:10}"/@seed@}" > "$out/environment"
      '';
    });
in {
  inherit (attrs) system;
  builder = shell;
  args = [
    "-ec"
    ''
      environment=$(< ${environment}/environment)
      environment=''${environment//@out@/"$out"}
      hash=''${out##*/}
      eval "''${environment//@seed@/"''${hash:0:10}"}"
      exec ${builder} --host ${environment}/host.json "$unitPath"
    ''
  ];
  passAsFile = ["unit"];
}
