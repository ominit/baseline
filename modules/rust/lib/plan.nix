{
  lib,
  pkgs,
  source,
  rustToolchain,
  lockSources,
  planner,
  perf ? [],
  featureSets ? [],
}:
pkgs.runCommand "baseline-plan.json" {
  __contentAddressed = true;
  nativeBuildInputs = [rustToolchain];
  BASELINE_LOCK_SOURCES = lockSources;
} ''
  export HOME=$TMPDIR
  cd ${source}
  ${lib.getExe planner} --plan ${lib.cli.toCommandLineShellGNU {} {
    inherit perf;
    feature-set = featureSets;
    features-only = featureSets != [];
  }} > "$out"
''
