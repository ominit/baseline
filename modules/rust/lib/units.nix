{
  lib,
  pkgs,
  localSource,
  registrySource,
  templates,
  unitTemplate,
  shell,
  builder,
  config,
  data,
  locked,
  git,
  stale,
  patches,
  perf,
  dynamic ? false,
  framePointers ? false,
  doctestPaths ? null,
  cached ? {},
}: let
  byVersion = lib.groupBy (package: "${package.name}@${package.version}") (builtins.filter (package: package ? source) locked);
  template = import unitTemplate {inherit shell builder config;};
  defaultTemplate = template templates.default;
  crateTemplates = lib.mapAttrs (_: template) templates.crates;

  bundle = name: attrs: buildCommand:
    derivation (templates.bundle
      // attrs
      // {
        inherit name buildCommand;
        passAsFile = ["buildCommand"] ++ attrs.passAsFile;
      });

  packageOf = key: builtins.head (lib.splitString " " key);
  externalPackage = package: lib.hasInfix "@" package && !lib.hasPrefix "path#" package;
  # The name in a package key: `name`, `name@version` or `source#name@version`.
  nameOf = package: builtins.elemAt (builtins.match "(.*#)?([^@#]*)(@.*)?" package) 1;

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
    found = builtins.filter (package: sourceId == null || package.source == sourceId) (
      byVersion."${builtins.elemAt nameVersion 0}@${builtins.elemAt nameVersion 1}" or []
    );
    package =
      if builtins.length found == 1
      then builtins.head found
      else stale "no single locked package ${key}";
    dir = data.dirs.${key} or (stale "no directory for ${key}");
  in
    if !externalPackage key
    then let
      src = localSource dir;
    in {
      dir =
        if dir == "."
        then src
        else "${src}/${dir}";
      root = src;
      store = src;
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
    else rec {
      dir = "${registrySource package}";
      root = null;
      store = dir;
    };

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
    else {
      dir = "${patched}${relative}";
      root = null;
      store = "${patched}";
    };

  packageKeys = profile: map packageOf (builtins.attrNames data.${profile}.units);
  featureProfiles = builtins.filter (lib.hasInfix ":") (builtins.attrNames data);
  profiles = (builtins.filter (name: data ? ${name}) ["release" "test" "perf"]) ++ featureProfiles;
  sources = lib.genAttrs (lib.concatMap packageKeys profiles) source;
  stores = (lib.mapAttrs (_: value: value.store) sources) // cached.stores or {};

  reachable = deps: roots:
    map (item: item.key) (builtins.genericClosure {
      startSet = map (key: {inherit key;}) roots;
      operator = item: map (key: {inherit key;}) (deps item.key);
    });
  dependencies = name: key: data.${name}.units.${key}.deps or [];
  closure = name: reachable (dependencies name);

  graph = name: let
    rootsByPackage = lib.groupBy packageOf data.${name}.roots;
    crossPackageDeps = key: let
      package = packageOf key;
    in
      builtins.filter (dep: packageOf dep != package) (dependencies name key);
    consumed = lib.genAttrs (lib.concatMap crossPackageDeps (builtins.attrNames data.${name}.units)) (_: true);
    doctests = builtins.filter (lib.hasSuffix " doctest") (builtins.attrNames data.${name}.units);
    runs = builtins.filter (key: builtins.elem "run" (lib.splitString " " key)) (closure name doctests);
    localRuns = lib.optionals (builtins.length doctests > 1) (builtins.filter (key: !externalPackage (packageOf key)) runs);
    scripts =
      map (key:
        if doctestPaths != null && builtins.elem key localRuns
        then "${doctestPaths}/${key}"
        else "${units.${key}}")
      runs;
    pathInputs =
      bundle "baseline-${name}-doctest-paths" {
        __contentAddressed = true;
        scripts = lib.concatMapStrings (key: "${units.${key}} ${key}\n") localRuns;
        passAsFile = ["scripts"];
      } ''
        mkdir -p "$out"
        while read -r run key; do
          mkdir -p "$out/$key/nix-support"
          jq -c --arg store "''${run##*/}" '
            {libraryPaths} + (if any(.libraryPaths[]; contains($store)) then {outDir, packageName} else {} end)
          ' "$run/nix-support/baseline-unit.json" > "$out/$key/nix-support/baseline-unit.json"
        done < "$scriptsPath"
      '';
    independent =
      lib.mapAttrs (key: entry:
        externalPackage (packageOf key) && !lib.hasSuffix " doctest" key && lib.all (dep: independent.${dep}) (entry.deps or []))
      data.${name}.units;
    makeUnit = key: entry: let
      package = packageOf key;
      attrs = crateTemplates.${nameOf package} or defaultTemplate;
      profile = data.profiles.${entry.profile};
      keepSymbols = name == "perf" && lib.hasSuffix " test" key && profile.strip.resolved.Named or null == "symbols";
      instrument = framePointers && name == "perf" && !lib.hasSuffix " host" key && !lib.hasSuffix " build-script run" key && !lib.hasSuffix " doctest" key;
      contentAddressed =
        dynamic
        && name == "release"
        && rootsByPackage ? ${package}
        && key == "${package} lib"
        && consumed ? ${key}
        && lib.all (kind: builtins.elem kind ["lib" "rlib"]) (entry.crateTypes or ["lib"]);
    in
      derivation (attrs
        // lib.optionalAttrs contentAddressed {
          __contentAddressed = true;
          outputs = ["out" "compileLog"];
        }
        // {
          name = lib.strings.sanitizeDerivationName key;
          unit = builtins.toJSON (
            {
              inherit key config;
              entry = entry // lib.optionalAttrs instrument {framePointers = true;};
              profile =
                if keepSymbols
                then profile // {strip.resolved.Named = "debuginfo";}
                else profile;
              inherit (sources.${package}) dir root;
              primary = rootsByPackage ? ${package};
              deps = lib.genAttrs (entry.deps or []) (dep: "${units.${dep}}");
            }
            // lib.optionalAttrs contentAddressed {
              metadata = builtins.substring 0 16 (builtins.hashString "sha256" (builtins.toJSON {inherit key entry;}));
              compileLog = builtins.placeholder "compileLog";
            }
            // lib.optionalAttrs (lib.hasSuffix " doctest" key) {
              inherit scripts;
            }
          );
        });
    units = (lib.mapAttrs makeUnit data.${name}.units) // cached.${name} or {};
  in {
    inherit units pathInputs rootsByPackage;
    dependencies = lib.filterAttrs (key: _: independent.${key}) units;
    reports = package: roots: let
      deps = dependencies name;
      own = key: packageOf key == package;
      targets = reachable (key: builtins.filter own (deps key)) roots;
      matching = pattern: builtins.filter (key: builtins.match pattern (lib.removePrefix "${package} " key) != null);
      library = "lib( host| abort)?";
      normal = matching "(${library}|bin:.*)" targets;
      expected = matching "(${library}|lib doctest|bin:.*)" roots;
      missingLib = matching "lib( test| doctest)?" roots != [] && matching library normal == [];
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
      bundle (lib.strings.sanitizeDerivationName "baseline-${name}.log") {
        logs = lib.concatLines (map (unit: toString (unit.compileLog or "${unit}/nix-support/baseline-log")) (builtins.attrValues units));
        passAsFile = ["logs"];
      } ''
        xargs -r -d '\n' cat -- < "$logsPath" > "$out"
      ''
      // {byKey = units;};
  };
  graphs = lib.genAttrs profiles graph;
  inherit (graphs) release;

  memberPackages = builtins.attrNames (release.rootsByPackage // graphs.test.rootsByPackage);
  versionOf = package: let
    nameVersion = builtins.match "(.*#)?[^@#]*@(.*)" package;
    found = builtins.filter (locked: locked.name == package && !(locked ? source)) locked;
  in
    if nameVersion != null
    then builtins.elemAt nameVersion 1
    else if builtins.length found == 1
    then (builtins.head found).version
    else stale "no single locked package ${package}";

  member = package: testProfile: let
    name = nameOf package;
    releaseRoots = release.rootsByPackage.${package} or [];
    test = graphs.${testProfile};
    testRoots = test.rootsByPackage.${package} or [];
    releaseSources = map (key: stores.${packageOf key}) (closure "release" releaseRoots);
    unitList = graph: keys: lib.concatLines (map (key: "${graph.units.${key}}") keys);
  in
    {
      build =
        bundle "${name}-${versionOf package}" {
          version = versionOf package;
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
    }
    // lib.optionalAttrs (testRoots != []) {
      inherit testProfile;
      testBinaries = let
        binaries = builtins.filter (lib.hasSuffix " test") testRoots;
        buildOnly = builtins.filter (key: !lib.hasSuffix " test" key && !lib.hasSuffix " doctest" key) testRoots;
      in
        bundle "${name}-tests-${versionOf package}" ({
            units = lib.concatMapStrings (key: "${test.units.${key}}/nix-support/baseline-unit.json\n") binaries;
            doctests = unitList test (builtins.filter (lib.hasSuffix " doctest") testRoots);
            reports = test.reports package testRoots;
            passAsFile = ["units" "doctests" "reports"] ++ lib.optional (buildOnly != []) "buildOnly";
          }
          // lib.optionalAttrs (buildOnly != []) {buildOnly = unitList test buildOnly;}) ''
          ${builder} --check-dependencies "$reportsPath"
          mkdir -p "$out/tests"
          ln -s ${sources.${package}.dir} "$out/src"
          cp "$doctestsPath" "$out/doctests"
          xargs -r -d '\n' cat -- < "$unitsPath" > units.json
          jq --raw-output0 '.bin' units.json | xargs -0r install -t "$out/tests" --
          jq -s '
            if length != ${toString (builtins.length binaries)} then error("wrong number of test units") end
            | map({
                key: (.bin | split("/") | last),
                value: {name, kind, env: .testEnv, defaults: .testEnvDefaults}
              }) | from_entries
          ' units.json > "$out/tests.json"
        '';
    };
in
  graphs
  // {
    externalStores = lib.genAttrs (builtins.filter externalPackage (packageKeys "release")) (key: stores.${key});
    members = lib.listToAttrs (map (package: let
        name = nameOf package;
      in
        lib.nameValuePair name (member package (
          if builtins.elem name perf
          then "perf"
          else "test"
        )))
      memberPackages);
    featureBinaries = lib.genAttrs featureProfiles (profile: let
      roots = builtins.attrNames graphs.${profile}.rootsByPackage;
    in
      if builtins.length roots != 1
      then throw "baseline: expected tests for one member with ${profile}"
      else (member (builtins.head roots) profile).testBinaries);
  }
