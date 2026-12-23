{
  lib,
  pkgs,
  lockFile,
  vendored,
  gitCrates,
  planner,
}: let
  link = crate: let
    copy = ".git-checkouts/${crate.rev}";
    entry = lib.escapeShellArg "${crate.name}-${crate.version}";
  in ''
    dir=$(${lib.getExe planner} --find-package ${lib.escapeShellArg crate.name} ${crate.checkout})
    if [ ! -e ${copy} ]; then
      cp -r ${crate.checkout} ${copy}
      chmod -R u+w ${copy}
    fi
    if [ "$dir" = . ]; then dir=${copy}; else dir=${copy}/"$dir"; fi
    rm -r "$dir"
    cp -rH ${entry} "$dir"
    rm ${entry}
    ln -s "$dir" ${entry}
  '';
in
  # Cargo builds a git dependency inside a checkout of its whole repository, and some crates read
  # files outside their own directory. Each git crate becomes a link into a copy of its checkout,
  # so relative paths resolve like they do under cargo.
  if gitCrates == []
  then vendored
  else
    pkgs.runCommand "cargo-vendor-dir" {passthru = {inherit lockFile;};} ''
      cp -r ${vendored} "$out"
      chmod u+w "$out"
      cd "$out"
      mkdir .git-checkouts
      ${lib.concatMapStrings link gitCrates}
    ''
