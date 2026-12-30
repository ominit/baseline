{
  lib,
  pkgs,
  cargoLock,
  lockFile,
  gitCrates,
  registrySource,
  planner,
}: let
  toml = builtins.toJSON;
  registryCrates = builtins.filter (package: package ? source && !lib.hasPrefix "git+" package.source) cargoLock.package;

  # Cargo builds a git dependency inside a checkout of its whole repository, and some crates read
  # files outside their own directory. Each git crate becomes a link into a copy of its checkout,
  # so relative paths resolve like they do under cargo.
  repository = source: crates: let
    inherit (builtins.head crates) checkout;
    crateSources = pkgs.rustPlatform.importCargoLock {
      lockFileContents =
        "version = ${toString (cargoLock.version or 2)}\n"
        + lib.concatMapStrings (crate: ''
          [[package]]
          name = ${toml crate.name}
          version = ${toml crate.version}
          source = ${toml source}
        '')
        crates;
      outputHashes = lib.listToAttrs (map (crate: lib.nameValuePair "${crate.name}-${crate.version}" crate.hash) crates);
    };
    entry = crate: lib.escapeShellArg "${crate.name}-${crate.version}";
    place = index: crate: ''
      dir=''${dirs[${toString index}]}
      cp --remove-destination ${crateSources}/${entry crate}/{Cargo.toml,.cargo-checksum.json} "$out/checkout/$dir"
      ln -s "$out/checkout/$dir" "$out/crates/"${entry crate}
    '';
  in
    pkgs.runCommand "cargo-git-checkout" {} ''
      mkdir -p "$out/crates"
      cp -r ${checkout} "$out/checkout"
      chmod -R u+w "$out/checkout"
      ${lib.getExe planner} --find-packages ${checkout} ${lib.escapeShellArgs (map (crate: crate.name) crates)} > dirs
      mapfile -d "" -t dirs < dirs
      ${lib.concatStrings (lib.imap0 place crates)}
      substitute ${crateSources}/${entry (builtins.head crates)}/.cargo-config "$out/config.toml" \
        --replace-fail vendored-sources "$out"
      cat >> "$out/config.toml" <<EOF
      [source."$out"]
      directory = "$out/crates"
      EOF
    '';
  repositories = lib.mapAttrsToList repository (lib.groupBy (crate: crate.source) gitCrates);
in
  pkgs.runCommand "cargo-vendor-dir" {} ''
    mkdir -p "$out/.cargo"
    ln -s ${lockFile} "$out/Cargo.lock"
    cat > "$out/.cargo/config.toml" <<EOF
    [source.crates-io]
    replace-with = "vendored-sources"

    [source.vendored-sources]
    directory = "$out"
    EOF
    for crate in ${toString (map registrySource registryCrates)}; do
      name=''${crate##*/}
      ln -s "$crate" "$out/''${name:33}"
    done
    for repository in ${toString repositories}; do
      cat "$repository/config.toml" >> "$out/.cargo/config.toml"
    done
  ''
