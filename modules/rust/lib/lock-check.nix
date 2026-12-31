{
  lib,
  pkgs,
  root,
  lockSources,
  treefmt,
  source,
}: let
  inherit (treefmt.settings.formatter.baseline-lock) command options;
  lock = root + "/baseline.lock";
  lockCheck =
    pkgs.runCommand "baseline-lock-check" {
      BASELINE_LOCK_SOURCES = lockSources;
    } ''
      export HOME="$TMPDIR"
      cp ${source}/Cargo.lock Cargo.lock
      cp ${lock} baseline.lock
      chmod u+w baseline.lock
      ${lib.escapeShellArgs ([command] ++ options)} Cargo.lock
      if ! diff -u ${lock} baseline.lock; then
        echo 'baseline: baseline.lock is out of date. Run `nix fmt` to update it.' >&2
        exit 1
      fi
      touch "$out"
    '';
  others = builtins.attrNames (removeAttrs treefmt.settings.formatter ["baseline-lock"]);
in
  if others == []
  then lockCheck
  else
    (treefmt.build.check treefmt.projectRoot).overrideAttrs {
      inherit lockCheck;
      TREEFMT_FORMATTERS = lib.concatStringsSep "," others;
    }
