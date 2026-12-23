{
  lib,
  pkgs,
  source,
  rustToolchain,
  lockSources,
  planner,
}:
pkgs.runCommand "baseline-plan.json" {
  nativeBuildInputs = [rustToolchain];
  BASELINE_LOCK_SOURCES = lockSources;
} ''
  export HOME=$TMPDIR
  cd ${source}
  ${lib.getExe planner} --plan > "$out"
''
