{
  lib,
  pkgs,
  stdenv,
  root,
  rustToolchain,
  builder,
  native,
  gitCheckouts,
}: let
  data = lib.importJSON (root + "/baseline.lock");
  byVersion = lib.groupBy (package: "${package.name}@${package.version}") (lib.importTOML (root + "/Cargo.lock")).package;
  stale = message: throw "baseline: baseline.lock doesn't match Cargo.lock (${message}). Run `nix fmt` to update it.";

  cargoConfig = lib.findFirst builtins.pathExists null [
    (root + "/.cargo/config.toml")
    (root + "/.cargo/config")
  ];
  config =
    if cargoConfig == null
    then null
    else
      builtins.path {
        path = cargoConfig;
        name = "cargo-config.toml";
      };

  packageOf = key: builtins.head (lib.splitString " " key);

  registrySource = package: let
    tarball = pkgs.fetchurl {
      name = "${package.name}-${package.version}.tar.gz";
      url = "https://static.crates.io/crates/${package.name}/${package.name}-${package.version}.crate";
      sha256 = package.checksum;
    };
  in
    pkgs.runCommand "${package.name}-${package.version}" {} ''
      mkdir "$out"
      tar xf ${tarball} -C "$out" --strip-components=1
    '';

  pathSource = dir: let
    src = lib.fileset.toSource {
      inherit root;
      fileset = lib.fileset.unions [
        (root + "/Cargo.toml")
        (root + "/${dir}")
      ];
    };
  in {
    dir =
      if dir == "."
      then "${src}"
      else "${src}/${dir}";
    root = "${src}";
  };

  # The source of the package a unit key starts with: `name` for a package from a path, else
  # `name@version`, after `source#` when that alone isn't unique.
  source = key: let
    prefixed = builtins.match "(.*)#([^#]*)" key;
    sourceId =
      if prefixed == null
      then null
      else builtins.elemAt prefixed 0;
    nameVersion = builtins.match "(.*)@(.*)" (
      if prefixed == null
      then key
      else builtins.elemAt prefixed 1
    );
    found = builtins.filter (package: sourceId == null || package.source or null == sourceId) (
      byVersion."${builtins.elemAt nameVersion 0}@${builtins.elemAt nameVersion 1}" or []
    );
    package =
      if builtins.length found == 1
      then builtins.head found
      else stale "no single locked package ${key}";
    dir = data.dirs.${key} or (stale "no directory for ${key}");
  in
    if nameVersion == null || sourceId == "path"
    then pathSource dir
    else if package.source == "registry+https://github.com/rust-lang/crates.io-index"
    then {
      dir = "${registrySource package}";
      root = null;
    }
    else if lib.hasPrefix "git+" package.source
    then {
      dir =
        if dir == "."
        then "${gitCheckouts.${package.source}}"
        else "${gitCheckouts.${package.source}}/${dir}";
      root = null;
    }
    else throw "baseline: ${key} comes from ${package.source}, which baseline can't fetch";

  sources = lib.genAttrs (lib.unique (map packageOf (lib.concatMap (graph: builtins.attrNames data.${graph}.units) ["release" "test"]))) source;

  graph = name: let
    primary = lib.genAttrs (map packageOf data.${name}.roots) (_: true);
    units = lib.mapAttrs (key: entry: let
      package = packageOf key;
    in
      stdenv.mkDerivation {
        name = lib.strings.sanitizeDerivationName key;
        dontUnpack = true;
        dontConfigure = true;
        dontInstall = true;
        dontFixup = true;
        strictDeps = true;
        nativeBuildInputs = [rustToolchain] ++ native.nativeBuildInputs;
        inherit (native) buildInputs env;
        unit = builtins.toJSON {
          inherit key entry config;
          profile = data.profiles.${entry.profile};
          inherit (sources.${package}) dir root;
          primary = primary ? ${package};
          deps = lib.genAttrs (entry.deps or []) (dep: "${units.${dep}}");
        };
        passAsFile = ["unit"];
        buildPhase = ''
          runHook preBuild
          ${lib.getExe builder} "$unitPath"
          runHook postBuild
        '';
      })
    data.${name}.units;
  in {
    inherit units;
    log =
      pkgs.runCommand "baseline-${name}.log" {
        units = lib.concatLines (map toString (builtins.attrValues units));
        passAsFile = ["units"];
      } ''
        while read -r unit; do
          cat "$unit/nix-support/baseline-log"
        done < "$unitsPath" > "$out"
      '';
  };
in {
  release = graph "release";
  test = graph "test";
}
