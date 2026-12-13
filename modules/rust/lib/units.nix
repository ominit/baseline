{
  lib,
  pkgs,
  root,
  templates,
  builder,
  data,
  locked,
  git,
  stale,
  patches,
  cached ? {},
}: let
  byVersion = lib.groupBy (package: "${package.name}@${package.version}") locked;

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
  externalPackage = package: lib.hasInfix "@" package && !lib.hasPrefix "path#" package;
  # The name in a package key: `name`, `name@version` or `source#name@version`.
  nameOf = package: builtins.elemAt (builtins.match "(.*#)?([^@#]*)(@.*)?" package) 1;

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
    store = "${src}";
  };

  fetch = key: let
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
    if !externalPackage key
    then pathSource dir
    else if package.source == "registry+https://github.com/rust-lang/crates.io-index"
    then rec {
      dir = "${registrySource package}";
      root = null;
      store = dir;
    }
    else if lib.hasPrefix "git+" package.source
    then let
      checkout = git.checkouts.${package.source} or (stale "no hash for ${package.source}");
    in {
      dir =
        if dir == "."
        then "${checkout}"
        else "${checkout}/${dir}";
      root = null;
      store = "${checkout}";
    }
    else throw "baseline: ${key} comes from ${package.source}, which baseline can't fetch";

  source = key: let
    fetched = fetch key;
    patch = patches.${nameOf key} or "";
    relative = lib.removePrefix fetched.store fetched.dir;
    patched = pkgs.runCommand "${lib.strings.sanitizeDerivationName key}-source" {} ''
      cp -r ${fetched.store} "$out"
      chmod -R u+w "$out"
      cd "$out${relative}"
      ${patch}
    '';
  in
    if patch == ""
    then fetched
    else if fetched.root != null
    then throw "baseline: ${key} is in the workspace, so change its source instead of patching it"
    else {
      dir = "${patched}${relative}";
      root = null;
      store = "${patched}";
    };

  sources = lib.genAttrs (lib.unique (map packageOf (lib.concatMap (graph: builtins.attrNames data.${graph}.units) ["release" "test"]))) source;
  stores = (lib.mapAttrs (_: value: value.store) sources) // cached.stores or {};

  reachable = deps: roots:
    map (item: item.key) (builtins.genericClosure {
      startSet = map (key: {inherit key;}) roots;
      operator = item: map (key: {inherit key;}) (deps item.key);
    });
  dependencies = name: key: data.${name}.units.${key}.deps or [];
  closure = name: reachable (dependencies name);

  graph = name: let
    primary = lib.genAttrs (map packageOf data.${name}.roots) (_: true);
    doctests = builtins.filter (lib.hasSuffix " doctest") (builtins.attrNames data.${name}.units);
    runs = builtins.filter (key: builtins.elem "run" (lib.splitString " " key)) (closure name doctests);
    independent = lib.mapAttrs (key: entry:
      externalPackage (packageOf key) && !lib.hasSuffix " doctest" key && lib.all (dep: independent.${dep}) (entry.deps or []))
    data.${name}.units;
    makeUnit = key: entry: let
      package = packageOf key;
      template = templates.crates.${nameOf package} or templates.default;
    in
      derivation (template
        // {
          name = lib.strings.sanitizeDerivationName key;
          unit = builtins.toJSON (
            {
              inherit key entry config;
              profile = data.profiles.${entry.profile};
              inherit (sources.${package}) dir root;
              primary = primary ? ${package};
              deps = lib.genAttrs (entry.deps or []) (dep: "${units.${dep}}");
            }
            // lib.optionalAttrs (lib.hasSuffix " doctest" key) {
              scripts = map (run: "${units.${run}}") runs;
            }
          );
        });
    units = (lib.mapAttrs makeUnit data.${name}.units) // cached.${name} or {};
  in {
    inherit units;
    dependencies = lib.filterAttrs (key: _: independent.${key}) units;
    reports = package: roots: let
      deps = dependencies name;
      own = key: packageOf key == package;
      targets = reachable (key: builtins.filter own (deps key)) roots;
      matching = pattern: builtins.filter (key: builtins.match pattern (lib.removePrefix "${package} " key) != null);
      normal = matching "(lib( host)?|bin:.*)" targets;
      expected = matching "(lib( host| doctest)?|bin:.*)" roots;
      missingLib = matching "lib( test| doctest)?" roots != [] && matching "lib( host)?" normal == [];
      complete = !missingLib && builtins.length normal == builtins.length expected;
      group = selected: let
        direct = builtins.filter (key: !own key) (lib.unique (lib.concatMap deps selected));
      in {
        units = map (key: toString units.${key}) selected;
        transitive = lib.intersectLists direct (closure name (lib.unique (lib.concatMap deps direct)));
      };
    in
      builtins.toJSON {
        inherit (sources.${package}) dir;
        dependencies = group (lib.optionals complete normal);
        build-dependencies = group (matching "build-script( host)?" targets);
      };
    log =
      pkgs.runCommand "baseline-${name}.log" {
        passthru.byKey = units;
        units = lib.concatLines (map toString (builtins.attrValues units));
        passAsFile = ["units"];
      } ''
        while read -r unit; do
          cat "$unit/nix-support/baseline-log"
        done < "$unitsPath" > "$out"
      '';
  };
  release = graph "release";
  test = graph "test";

  rootsOf = graph: package: builtins.filter (key: packageOf key == package) data.${graph}.roots;
  memberPackages = lib.unique (map packageOf (data.release.roots ++ data.test.roots));
  versionOf = package: let
    nameVersion = builtins.match "(.*#)?[^@#]*@(.*)" package;
    found = builtins.filter (locked: locked.name == package && !(locked ? source)) locked;
  in
    if nameVersion != null
    then builtins.elemAt nameVersion 1
    else if builtins.length found == 1
    then (builtins.head found).version
    else stale "no single locked package ${package}";

  member = package: let
    name = nameOf package;
    releaseRoots = rootsOf "release" package;
    testRoots = rootsOf "test" package;
    releaseSources = map (key: stores.${packageOf key}) (closure "release" releaseRoots);
    unitList = graph: keys: lib.concatLines (map (key: "${graph.units.${key}}") keys);
  in {
    build =
      pkgs.runCommand "${name}-${versionOf package}" {
        version = versionOf package;
        nativeBuildInputs = [pkgs.jq pkgs.perl];
        units = unitList release releaseRoots;
        sources = lib.concatLines (lib.unique releaseSources);
        reports = release.reports package releaseRoots;
        passAsFile = ["units" "sources" "reports"];
      } ''
        ${builder} --check-dependencies "$reportsPath"
        mkdir "$out"
        while read -r unit; do
          jq -r '. as $unit | .files[] |
            if .[0] == "bin" then "\(.[1])\tbin/\($unit.name)"
            elif .[0] == "cdylib" or .[0] == "dylib" then "\(.[1])\tlib/lib\($unit.crateName).so"
            elif .[0] == "staticlib" then "\(.[1])\tlib/lib\($unit.crateName).a"
            else empty end' "$unit/nix-support/baseline-unit.json"
        done < "$unitsPath" | while IFS=$'\t' read -r file target; do
          install -D "$file" "$out/$target"
        done
        find "$out" -type f | while read -r file; do
          if isELF "$file"; then
            patchelf --shrink-rpath "$file"
          fi
        done
        find "$out" -type f -exec perl -0777 -pi -e '
          BEGIN {
            open my $sources, "<", $ENV{sourcesPath} or die;
            %source = map { $_ => 1 } <$sources> =~ m{/nix/store/([a-z0-9]{32})}g;
          }
          s{/nix/store/([a-z0-9]{32})}{exists $source{$1} ? "/nix/store/" . ("e" x 32) : $&}ge
        ' {} +
      '';

    testBinaries =
      pkgs.runCommand "${name}-tests-${versionOf package}" {
        nativeBuildInputs = [pkgs.jq];
        units = unitList test (builtins.filter (lib.hasSuffix " test") testRoots);
        doctests = unitList test (builtins.filter (lib.hasSuffix " doctest") testRoots);
        reports = test.reports package testRoots;
        passAsFile = ["units" "doctests" "reports"];
      } ''
        ${builder} --check-dependencies "$reportsPath"
        mkdir -p "$out/tests"
        ln -s ${sources.${package}.dir} "$out/src"
        cp "$doctestsPath" "$out/doctests"
        while read -r unit; do
          info="$unit/nix-support/baseline-unit.json"
          file=$(jq -r '.bin | split("/") | last' "$info")
          install -D "$(jq -r .bin "$info")" "$out/tests/$file"
          jq --arg file "$file" '{($file): {name, kind, env: .testEnv}}' "$info"
        done < "$unitsPath" | jq -s 'add // {}' > "$out/tests.json"
      '';
  };
in {
  inherit release test;
  dependencies = {
    release = release.dependencies;
    test = test.dependencies;
    stores = lib.filterAttrs (key: _: externalPackage key) stores;
  };
  members = lib.listToAttrs (map (package: lib.nameValuePair (nameOf package) (member package)) memberPackages);
}
