{
  lib,
  pkgs,
  root,
  workspaceManifest,
}: dir: let
  source = lib.fileset.toSource {
    inherit root;
    fileset = root + "/${dir}";
  };
in
  if dir == "."
  then toString source
  else
    toString (derivation {
      name = "source";
      inherit (pkgs.stdenv.buildPlatform) system;
      builder = pkgs.runtimeShell;
      PATH = lib.makeBinPath [pkgs.coreutils];
      args = [
        "-ec"
        ''
          cp -r ${source} "$out"
          chmod u+w "$out"
          cp "$manifestPath" "$out/Cargo.toml"
        ''
      ];
      manifest = workspaceManifest {
        inherit dir;
        cargo = lib.importTOML (root + "/${dir}/Cargo.toml");
      };
      passAsFile = ["manifest"];
      preferLocalBuild = true;
      allowSubstitutes = false;
    })
