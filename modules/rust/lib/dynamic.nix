{
  lib,
  pkgs,
  nixpkgs,
  localPaths,
  doctestScripts,
  hasDoctests,
  hasTests,
  root,
  locked,
  memberManifests,
  checkouts,
  plan,
  featurePlans,
  unitInputs,
}: let
  serialize = value: let
    json = builtins.toJSON value;
  in {
    inherit json;
    context = builtins.getContext json;
  };
  # The planner needs the .drv files, not their outputs. Restore each input's output dependencies inside nix-instantiate.
  planningInput = value: let
    json = builtins.toJSON value;
  in
    builtins.appendContext (builtins.unsafeDiscardStringContext json)
    (lib.mapAttrs (_: _: {path = true;}) (builtins.getContext json));
  parameters = planningInput {
    templates = {
      default = serialize unitInputs.templates.default;
      bundle = serialize unitInputs.templates.bundle;
      crates = lib.mapAttrs (_: serialize) unitInputs.templates.crates;
    };
    shell = serialize unitInputs.shell;
    config = serialize unitInputs.config;
    patches = lib.mapAttrs (_: serialize) unitInputs.patches;
    inherit (unitInputs) perf;
    framePointers = unitInputs.framePointers or false;
    checkouts = lib.mapAttrs (_: serialize) checkouts;
  };
  environment = {
    requiredSystemFeatures = ["recursive-nix"];
    nativeBuildInputs = [pkgs.nix.nix-cli];
    passAsFile = ["parameters"];
    inherit parameters plan;
    lockedPackages = builtins.toFile "baseline-packages.json" (builtins.toJSON (map (pkg: removeAttrs pkg ["dependencies"]) locked));
    nixpkgsSrc = nixpkgs.outPath;
    unitsFile = ./units.nix;
    inherit (unitInputs) unitTemplate;
    baselineBuilder = unitInputs.builder;
    registrySourceFile = ./registry-source.nix;
  };
  instantiate = "nix-instantiate --extra-experimental-features ca-derivations --option allow-import-from-derivation false --eval --read-write-mode ${./instantiate.nix}";
  paths = map (path: lib.removePrefix "./" (lib.path.removePrefix root (root + "/${path}"))) localPaths;
  sources = lib.genAttrs paths (path: serialize (unitInputs.localSource path));
  inherit (import ./member-source.nix {
    inherit lib root locked;
    localPaths = paths;
  }) memberSources testSources scriptSources;
  drvFile = name: args: command:
    derivation (removeAttrs args ["nativeBuildInputs"]
      // {
        name = "${name}.drv";
        inherit (pkgs.stdenv.buildPlatform) system;
        builder = pkgs.runtimeShell;
        args = ["-ec" command];
        PATH = lib.makeBinPath ([pkgs.coreutils] ++ args.nativeBuildInputs or []);
        outputHashMode = "text";
        outputHashAlgo = "sha256";
      });
  generateDrv = name: inputs: dependencies: dirs: extra:
    drvFile name (inputs
      // extra
      // {
        inherit dependencies;
        localSources = planningInput (lib.getAttrs dirs sources);
      }) ''
      export HOME=$TMPDIR
      path=$(${instantiate} --raw)
      cp "$path" "$out"
    '';
  makeGraph = profile: let
    inputs =
      environment
      // {
        inherit profile;
        plan = featurePlans.${profile}.plan or plan;
      };
    generate = name: extra:
      pkgs.runCommand (lib.strings.sanitizeDerivationName "baseline-${profile}-${name}") (inputs // extra) ''
        export HOME=$TMPDIR
        ${instantiate} --strict --json > "$out"
      '';
    dependencies = generate "dependencies" {};
    pathsDrv = generateDrv "baseline-${profile}-doctest-paths" inputs dependencies (scriptSources doctestScripts) {collectPaths = true;};
    doctestInputs = lib.optionalAttrs (profile == "test" && doctestScripts != []) {
      doctestPaths = builtins.outputOf pathsDrv.outPath "out";
    };
    graph = generate "graph" (doctestInputs
      // {
        inherit dependencies;
        localSources = planningInput (
          if featurePlans ? ${profile}
          then lib.getAttrs (testSources [featurePlans.${profile}.name]) sources
          else if profile == "perf"
          then lib.getAttrs (testSources unitInputs.perf) sources
          else sources
        );
      });
  in {inherit inputs dependencies graph doctestInputs;};
  graphs = lib.genAttrs (["release" "test"] ++ lib.optional (unitInputs.perf != []) "perf" ++ builtins.attrNames featurePlans) makeGraph;
  dynamic = group: name: drv: let
    output =
      if builtins ? outputOf
      then builtins.outputOf drv.outPath "out"
      else throw "baseline: enable dynamic-derivations, ca-derivations and recursive-nix in Nix, or set baseline.rust.dynamicDerivations.enable = false and run nix fmt.";
  in
    pkgs.runCommand name {
      passthru = {
        inherit (group.inputs) plan;
        inherit (group) graph dependencies;
      };
    } ''
      ln -s ${output} "$out"
    '';
  select = group: name: path:
    dynamic group name (drvFile name {} ''
      selected=$(${lib.getExe pkgs.jq} -er --argjson path ${lib.escapeShellArg (builtins.toJSON path)} \
        'getpath($path) // error("baseline: no Cargo \($path[0]) for \($path[1])")' ${group.graph})
      cp "$selected" "$out"
    '');
  package = member: version: let
    name = "${member}-${version}";
  in
    dynamic graphs.release name (generateDrv name graphs.release.inputs graphs.release.dependencies (memberSources member) {inherit member;});
  members = lib.mapAttrs' member memberManifests;
  member = path: cargo: let
    pkg = cargo.package;
    inherit (pkg) name;
    version =
      if pkg.version.workspace or false
      then (lib.importTOML (root + "/Cargo.toml")).workspace.package.version
      else pkg.version or "0.0.0";
  in
    lib.nameValuePair name ({
        build = (package name version) // {inherit version;};
      }
      // lib.optionalAttrs (hasTests path) {
        testBinaries = let
          bundle = "${name}-tests-${version}";
          doctests = hasDoctests path;
          dirs = testSources [name] ++ lib.optionals doctests (scriptSources []);
          extra = {member = name;} // lib.optionalAttrs doctests graphs.test.doctestInputs;
        in
          if builtins.elem name unitInputs.perf
          then select graphs.perf bundle ["tests" name]
          else dynamic graphs.test bundle (generateDrv bundle graphs.test.inputs graphs.test.dependencies dirs extra);
      });
in
  lib.mapAttrs (profile: group: {log = select group (lib.strings.sanitizeDerivationName "baseline-${profile}.log") ["logs" profile];}) graphs
  // {
    featureBinaries = lib.mapAttrs (profile: {name, ...}: select graphs.${profile} "${name}-tests-${members.${name}.build.version}" ["tests" profile]) featurePlans;
    inherit members;
  }
