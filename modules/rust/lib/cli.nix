{
  lib,
  pkgs,
  system,
  timeTest,
  allocTest,
  perf,
  testBinaries,
  callerBinaries,
  testSettings,
  guests,
  vm,
  rewind,
}: let
  recipe = drv: builtins.unsafeDiscardOutputDependency drv.drvPath;
  runners = lib.mapAttrs (_: guest: guest.runner) guests;
  enabled = lib.filter (name: (testSettings name).fuzz) (builtins.attrNames runners);
  engine = pkgs.writeText "rewind.nix" ''
    let
      upstream = builtins.getFlake "path:${rewind}${lib.optionalString (rewind ? rev) "?rev=${rewind.rev}"}";
    in
      upstream.packages.x86_64-linux.rewind.withKernelConfig "CONFIG_SECURITY_LANDLOCK=y"
  '';
  config = name: data: pkgs.writeText "baseline-${name}.json" (builtins.toJSON data);
  performance = timer: bundles:
    config "perf" {
      git = lib.getExe pkgs.gitMinimal;
      timer =
        if perf == []
        then null
        else toString timer;
      crates = lib.genAttrs perf (name: let
        inherit (testSettings name) inputs env;
      in {
        binaries = recipe bundles.${name};
        env = lib.mapAttrsToList (key: value: "${key}=${value}") ({PATH = lib.makeBinPath (inputs ++ pkgs.stdenvNoCC.initialPath);} // env);
      });
    };
in {
  package = pkgs.writers.writeNuBin "baseline" ''
    const system = "${system}"
    use ${./perf-report.nu} [report medians]
    use ${./perf-profile.nu} [parse-profile hotspots labels]
    ${builtins.readFile ./cli.nu}
    ${builtins.readFile ./perf.nu}
    ${builtins.readFile ./perf-local.nu}
    ${builtins.readFile ./perf-allocs.nu}
    ${builtins.readFile ./fuzz.nu}
  '';
  commandData = {
    perf = performance timeTest testBinaries;
    perf-callers = performance timeTest callerBinaries;
    perf-allocs = performance allocTest callerBinaries;
    fuzz = config "fuzz" {
      inherit vm enabled;
      engine = toString engine;
      runners = lib.mapAttrs (_: recipe) runners;
      workspace = recipe (pkgs.linkFarm "fuzz-workspace" (lib.getAttrs enabled runners));
    };
  };
}
