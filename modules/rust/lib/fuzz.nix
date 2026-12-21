{
  pkgs,
  crates,
  guests,
  rewind,
  vm,
}: let
  runners = pkgs.lib.mapAttrs (_: guest: guest.runner) guests;
  recipe = drv: builtins.unsafeDiscardOutputDependency drv.drvPath;
  workspace = pkgs.linkFarm "fuzz-workspace" (pkgs.lib.getAttrs crates runners);
  engine = pkgs.writeText "rewind.nix" ''
    let
      upstream = builtins.getFlake "path:${rewind}${pkgs.lib.optionalString (rewind ? rev) "?rev=${rewind.rev}"}";
    in
      upstream.packages.x86_64-linux.rewind.withKernelConfig "CONFIG_SECURITY_LANDLOCK=y"
  '';
  fuzz = pkgs.writers.writeNuBin "fuzz" ''
    const runners = ${builtins.toJSON (pkgs.lib.mapAttrs (_: recipe) runners)}
    const workspace = "${recipe workspace}"
    const workspace_crates = ${builtins.toJSON crates}
    const vm = ${builtins.toJSON vm}
    const engine = "${engine}"
    ${builtins.readFile ./fuzz.nu}
  '';
in {
  type = "app";
  meta.description = "Run workspace tests under different thread schedules in Rewind";
  program = "${fuzz}/bin/fuzz";
}
