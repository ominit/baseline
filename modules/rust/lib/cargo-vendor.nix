{
  lib,
  pkgs,
  lockFile,
  vendored,
  gitCrates,
}: let
  link = crate: let
    copy = ".git-checkouts/${crate.rev}";
    dir = lib.escapeShellArg (
      if crate.dir == "."
      then copy
      else "${copy}/${crate.dir}"
    );
    entry = lib.escapeShellArg "${crate.name}-${crate.version}";
  in ''
    if [ ! -e ${copy} ]; then
      cp -r ${crate.checkout} ${copy}
      chmod -R u+w ${copy}
    fi
    rm -r ${dir}
    cp -rH ${entry} ${dir}
    rm ${entry}
    ln -s ${dir} ${entry}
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
