{
  lib,
  pkgs,
  root,
  src,
  localPaths,
  manifests,
  rustToolchain,
  lockSources,
  planner,
}: let
  files = lib.fileset.toList (lib.fileset.unions (map (path: root + "/${path}") localPaths));
  layout = map (file: lib.path.removePrefix root file) files;
  needSource = lib.any (file: builtins.readFileType file == "symlink") files || lib.any (lib.hasInfix "\n") layout;
in
  pkgs.runCommand "baseline-plan.json" {
    nativeBuildInputs = [rustToolchain];
    BASELINE_LOCK_SOURCES = lockSources;
    layout = lib.concatLines layout;
    passAsFile = ["layout"];
  } ''
    export HOME=$TMPDIR
    ${
      if needSource
      then ''
        cd ${src}
      ''
      else ''
        cp -r ${manifests} workspace
        chmod -R u+w workspace
        cd workspace
        while IFS= read -r file; do
          dir="''${file%/*}"
          if [ ! -d "$dir" ]; then mkdir -p "$dir"; fi
          if [ ! -e "$file" ]; then : > "$file"; fi
        done < "$layoutPath"
      ''
    }
    ${lib.getExe planner} --plan > "$out"
  ''
