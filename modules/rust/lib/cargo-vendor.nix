{
  lib,
  pkgs,
  cargoLock,
  gitCrates,
  registrySource,
  planner,
}: let
  registryCrates = builtins.filter (package: package ? source && !lib.hasPrefix "git+" package.source) cargoLock.package;

  # Cargo builds a git dependency inside a checkout of its whole repository, and some crates read
  # files outside their own directory. Each git crate becomes a link into a copy of its checkout,
  # so relative paths resolve like they do under cargo.
  repository = source: crates: let
    inherit (builtins.head crates) checkout;
    args = [(toString (cargoLock.version or 2)) source] ++ map (crate: "${crate.name}@${crate.version}") crates;
  in
    pkgs.runCommand "cargo-git-checkout" {nativeBuildInputs = [pkgs.cargo];} ''
      mkdir -p "$out/crates"
      cp -r ${checkout} "$out/checkout"
      chmod -R u+w "$out/checkout"
      ${lib.getExe planner} --vendor-git "$out" ${lib.escapeShellArgs args}
    '';
  repositories = lib.mapAttrsToList repository (lib.groupBy (crate: crate.source) gitCrates);
in
  pkgs.runCommand "cargo-vendor-dir" {} ''
    mkdir -p "$out/.cargo"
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
