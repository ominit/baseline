{
  lib,
  pkgs,
  root,
  workspaceManifest,
  memberFiles,
}: dir: let
  toToml = import ./to-toml.nix {inherit lib;};
  source = lib.fileset.toSource {
    inherit root;
    fileset = memberFiles dir;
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
      manifest = toToml (workspaceManifest {
        members = [dir];
        packages = [(lib.importTOML (root + "/${dir}/Cargo.toml"))];
      });
      passAsFile = ["manifest"];
      preferLocalBuild = true;
      allowSubstitutes = false;
    })
