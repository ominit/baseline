# Normalizes the Cargo.toml of a crate in the workspace into the shape baseline.lock gives every other
# package, like cargo metadata normalizes it: workspace inheritance, inferred targets and the implicit
# features of optional dependencies. Dependencies keep their requirement for resolving them later.
{
  lib,
  root,
  workspace,
}: dir: let
  path = root + "/${dir}";
  manifest = lib.importTOML (path + "/Cargo.toml");
  package = manifest.package;
  exists = file: builtins.pathExists (path + "/${file}");

  inherited = field: default: let
    value = package.${field} or null;
  in
    if value == null
    then default
    else if builtins.isAttrs value && value.workspace or false
    then workspace.package.${field} or (throw "baseline: ${dir}/Cargo.toml inherits package.${field}, which the workspace doesn't set")
    else value;

  name = package.name;
  relativePath = file: lib.removePrefix "./" file;

  readme = let
    value = package.readme or null;
    found = lib.findFirst exists null ["README.md" "README.txt" "README"];
  in
    if value == null
    then found
    else if value == false
    then null
    else if value == true
    then "README.md"
    else if builtins.isAttrs value
    then lib.concatStrings (map (_: "../") (lib.splitString "/" dir)) + workspace.package.readme
    else value;

  build = let
    value = package.build or null;
  in
    if builtins.isString value
    then relativePath value
    else if value == false
    then null
    else if value == true || exists "build.rs"
    then "build.rs"
    else null;

  libTable = manifest.lib or {};
  procMacro = libTable.proc-macro or libTable.proc_macro or false;
  libTarget = lib.optionalAttrs (manifest ? lib || exists "src/lib.rs") {
    lib =
      {
        name = libTable.name or (lib.replaceStrings ["-"] ["_"] name);
        path = relativePath (libTable.path or "src/lib.rs");
        crateTypes =
          if procMacro
          then []
          else libTable.crate-type or libTable.crate_type or ["lib"];
      }
      // lib.optionalAttrs (!(libTable.doctest or true)) {doctest = false;};
  };

  binDir = path + "/src/bin";
  inferredBins =
    lib.optional (exists "src/main.rs") {
      inherit name;
      path = "src/main.rs";
    }
    ++ lib.optionals (builtins.pathExists binDir) (lib.concatLists (lib.mapAttrsToList (file: type:
      if type == "directory" && exists "src/bin/${file}/main.rs"
      then [
        {
          name = file;
          path = "src/bin/${file}/main.rs";
        }
      ]
      else if type == "regular" && lib.hasSuffix ".rs" file
      then [
        {
          name = lib.removeSuffix ".rs" file;
          path = "src/bin/${file}";
        }
      ]
      else []) (builtins.readDir binDir)));
  inferredPath = binName:
    (lib.findFirst (bin: bin.name == binName) {path = "src/bin/${binName}.rs";} inferredBins).path;
  explicitBins = map (bin:
    {
      inherit (bin) name;
      path = relativePath (bin.path or (inferredPath bin.name));
    }
    // lib.optionalAttrs ((bin.required-features or []) != []) {requiredFeatures = bin.required-features;})
  (manifest.bin or []);
  bins = lib.sort (a: b: a.name < b.name) (explicitBins
    ++ lib.optionals (package.autobins or true) (builtins.filter (bin:
      !(builtins.any (explicit: explicit.name == bin.name || explicit.path == bin.path) explicitBins))
    inferredBins));

  kinds = [
    {
      kind = null;
      table = "dependencies";
    }
    {
      kind = "dev";
      table = "dev-dependencies";
    }
    {
      kind = "build";
      table = "build-dependencies";
    }
  ];
  dependency = target: kind: key: spec: let
    own =
      if builtins.isString spec
      then {version = spec;}
      else spec;
    fromWorkspace = let
      base = workspace.dependencies.${key} or (throw "baseline: ${dir}/Cargo.toml inherits the dependency ${key}, which the workspace doesn't declare");
    in
      if builtins.isString base
      then {version = base;}
      else base // lib.optionalAttrs (base ? path) {path = "${lib.concatStrings (map (_: "../") (lib.splitString "/" dir))}${base.path}";};
    merged =
      if own.workspace or false
      then
        fromWorkspace
        // removeAttrs own ["workspace" "features"]
        // {features = (fromWorkspace.features or []) ++ (own.features or []);}
      else own;
    features = merged.features or [];
  in
    {
      name = merged.package or key;
      req = merged.version or "*";
    }
    // lib.optionalAttrs (merged ? package) {rename = key;}
    // lib.optionalAttrs (kind != null) {inherit kind;}
    // lib.optionalAttrs (target != null) {inherit target;}
    // lib.optionalAttrs (merged.optional or false) {optional = true;}
    // lib.optionalAttrs (!(merged.default-features or merged.default_features or true)) {defaultFeatures = false;}
    // lib.optionalAttrs (features != []) {inherit features;}
    // lib.optionalAttrs (merged ? path) {path = merged.path;}
    // lib.optionalAttrs (merged ? git) {inherit (merged) git;};
  dependenciesOf = target: tables:
    lib.concatMap ({
      kind,
      table,
    }: let
      specs = tables.${table} or tables.${lib.replaceStrings ["-"] ["_"] table} or {};
    in
      lib.mapAttrsToList (dependency target kind) specs)
    kinds;
  dependencies =
    dependenciesOf null manifest
    ++ lib.concatLists (lib.mapAttrsToList dependenciesOf (manifest.target or {}));

  declaredFeatures = manifest.features or {};
  explicitDeps = lib.concatMap (lib.concatMap (feature: lib.optional (lib.hasPrefix "dep:" feature) (lib.removePrefix "dep:" feature))) (builtins.attrValues declaredFeatures);
  implicitFeatures = lib.listToAttrs (map (dependency: let
    key = dependency.rename or dependency.name;
  in
    lib.nameValuePair key ["dep:${key}"])
  (builtins.filter (dependency: dependency.optional or false && !(builtins.elem (dependency.rename or dependency.name) explicitDeps)) dependencies));
  features = implicitFeatures // declaredFeatures;
in
  {
    inherit name dir dependencies;
    version = inherited "version" "0.0.0";
    edition = inherited "edition" "2015";
  }
  // lib.optionalAttrs (inherited "authors" [] != []) {authors = inherited "authors" [];}
  // lib.optionalAttrs (package ? links) {inherit (package) links;}
  // lib.optionalAttrs (readme != null) {inherit readme;}
  // lib.optionalAttrs procMacro {procMacro = true;}
  // lib.optionalAttrs (build != null) {inherit build;}
  // libTarget
  // lib.optionalAttrs (bins != []) {inherit bins;}
  // lib.optionalAttrs (features != {}) {inherit features;}
