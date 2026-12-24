{
  lib,
  pkgs,
  lockFile,
  lockVersion,
  vendored,
  gitCrates,
  planner,
}: let
  toml = builtins.toJSON;

  repository = source: crates: let
    inherit (builtins.head crates) checkout;
    crateSources = pkgs.rustPlatform.importCargoLock {
      lockFileContents =
        "version = ${toString lockVersion}\n"
        + lib.concatMapStrings (crate: ''
          [[package]]
          name = ${toml crate.name}
          version = ${toml crate.version}
          source = ${toml source}
        '')
        crates;
      outputHashes = lib.listToAttrs (map (crate: lib.nameValuePair "${crate.name}-${crate.version}" crate.hash) crates);
    };
    place = crate: let
      entry = lib.escapeShellArg "${crate.name}-${crate.version}";
    in ''
      dir=$(${lib.getExe planner} --find-package ${lib.escapeShellArg crate.name} ${checkout})
      cp --remove-destination ${crateSources}/${entry}/{Cargo.toml,.cargo-checksum.json} "$out/checkout/$dir"
      ln -s "$out/checkout/$dir" "$out/crates/"${entry}
    '';
  in
    pkgs.runCommand "cargo-git-checkout" {} ''
      mkdir -p "$out/crates"
      cp -r ${checkout} "$out/checkout"
      chmod -R u+w "$out/checkout"
      ${lib.concatMapStrings place crates}
    '';
  repositories = lib.mapAttrsToList repository (lib.groupBy (crate: crate.source) gitCrates);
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
      for repository in ${toString repositories}; do
        for crate in "$repository"/crates/*; do
          ln -sfn "$(readlink "$crate")" "$out/$(basename "$crate")"
        done
      done
    ''
