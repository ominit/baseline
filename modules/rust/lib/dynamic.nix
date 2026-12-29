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
  memberPaths,
  checkouts,
  plan,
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
    checkouts = lib.mapAttrs (_: serialize) checkouts;
  };
  environment = {
    requiredSystemFeatures = ["recursive-nix"];
    nativeBuildInputs = [pkgs.nix.nix-cli];
    passAsFile = ["parameters"];
    inherit parameters plan;
    lockFile = root + "/Cargo.lock";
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
  }) memberSources scriptSources;
  drvFile = name: args: command:
    pkgs.runCommand "${name}.drv" (args
      // {
        outputHashMode = "text";
        outputHashAlgo = "sha256";
      })
    command;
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
  makeGraph = profile: withPaths: let
    inputs = environment // {inherit profile;};
    generate = name: extra:
      pkgs.runCommand "baseline-${profile}-${name}" (inputs // extra) ''
        export HOME=$TMPDIR
        ${instantiate} --strict --json > "$out"
      '';
    dependencies = generate "dependencies" {};
    pathsDrv = generateDrv "baseline-${profile}-doctest-paths" inputs dependencies (scriptSources doctestScripts) {collectPaths = true;};
    graph = generate "graph" ({
        inherit dependencies;
        localSources = planningInput sources;
      }
      // lib.optionalAttrs (withPaths && doctestScripts != []) {
        doctestPaths = builtins.outputOf pathsDrv.outPath "out";
      });
  in {inherit inputs dependencies graph;};
  graphs = lib.genAttrs (["release" "test"] ++ lib.optional (unitInputs.perf != []) "perf") (profile: makeGraph profile (profile == "test"));
  plainTests = makeGraph "test" false;
  dynamic = group: name: drv: let
    output =
      if builtins ? outputOf
      then builtins.outputOf drv.outPath "out"
      else throw "baseline: enable dynamic-derivations, ca-derivations and recursive-nix in Nix, or set baseline.rust.dynamicDerivations.enable = false and run nix fmt.";
  in
    pkgs.runCommand name {
      passthru = {
        inherit plan;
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
  member = path: let
    pkg = (lib.importTOML (root + "/${path}/Cargo.toml")).package;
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
        testBinaries = select (
          if builtins.elem name unitInputs.perf
          then graphs.perf
          else if hasDoctests path
          then graphs.test
          else plainTests
        ) "${name}-tests-${version}" ["tests" name];
      });
in
  lib.mapAttrs (profile: group: {log = select group "baseline-${profile}.log" ["logs" profile];}) graphs
  // {
    members = lib.listToAttrs (map member memberPaths);
  }
