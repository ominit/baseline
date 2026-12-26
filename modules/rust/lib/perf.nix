{
  lib,
  pkgs,
  system,
  timeTest,
  crates,
}: let
  settings =
    lib.mapAttrs (_: {
      binaries,
      inputs,
      env,
    }: {
      binaries = builtins.unsafeDiscardOutputDependency binaries.drvPath;
      env = lib.mapAttrsToList (key: value: "${key}=${value}") ({PATH = lib.makeBinPath (inputs ++ pkgs.stdenvNoCC.initialPath);} // env);
    })
    crates;
  perf = pkgs.writers.writeNuBin "perf" ''
    const crates = ${builtins.toJSON settings}
    const time_test = "${timeTest}"
    const git = "${lib.getExe pkgs.gitMinimal}"
    const system = "${system}"
    use ${./perf-report.nu} report
    ${builtins.readFile ./perf.nu}
  '';
in {
  type = "app";
  meta.description = "Time performance tests against another revision";
  program = "${perf}/bin/perf";
}
