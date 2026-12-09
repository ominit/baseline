# The crates of the workspace and everything Cargo.lock locks for it, in the shape of crate2nix's
# crate table. Packages from the workspace come from their Cargo.toml;
# every other package comes from baseline.lock.
{
  lib,
  pkgs,
  root,
  sourceFilter,
  configProfiles,
  parseCfg,
  evalCfg,
}: let
  semver = import ./semver.nix {inherit lib;};
  manifest = lib.importTOML (root + "/Cargo.toml");
  workspace = manifest.workspace or {};
  locked = (lib.importTOML (root + "/Cargo.lock")).package;
  dataFile = root + "/baseline.lock";
  data =
    if builtins.pathExists dataFile
    then lib.importJSON dataFile
    else {
      packages = {};
      git = {};
    };
  stale = message: throw "baseline: baseline.lock doesn't match Cargo.lock (${message}). Run `nix fmt` to update it.";

  byName = lib.groupBy (package: package.name) locked;
  sameVersion = package: builtins.filter (other: other.version == package.version) byName.${package.name};
  packageId = package:
    if builtins.length byName.${package.name} == 1
    then package.name
    else if builtins.length (sameVersion package) == 1
    then "${package.name} ${package.version}"
    else throw "baseline: Cargo.lock has ${package.name} ${package.version} from more than one source";

  findLocked = name: version: source: let
    found = builtins.filter (package: package.version == version && (source == null || package.source or null == source)) byName.${name} or [];
  in
    if builtins.length found == 1
    then builtins.head found
    else stale "no single locked package ${name} ${version}";

  normalizePath = path:
    lib.concatStringsSep "/" (lib.foldl' (parts: part:
      if part == "." || part == ""
      then parts
      else if part == ".."
      then lib.init parts
      else parts ++ [part]) [] (lib.splitString "/" path));

  localManifest = import ./manifest.nix {inherit lib root workspace;};
  local = builtins.genericClosure {
    startSet = map (dir: {key = normalizePath dir;}) workspace.members;
    operator = {key}:
      map (dependency: {key = normalizePath "${key}/${dependency.path}";})
      (builtins.filter (dependency: dependency ? path) (localManifest key).dependencies);
  };
  localByName = lib.listToAttrs (map ({key}: let
    normalized = localManifest key;
  in
    lib.nameValuePair "${normalized.name} ${normalized.version}" normalized)
  local);

  lockDependencies = package:
    map (text: let
      parts = lib.splitString " " text;
      name = builtins.elemAt parts 0;
    in
      if builtins.length parts == 1
      then builtins.head byName.${name}
      else
        findLocked name (builtins.elemAt parts 1) (
          if builtins.length parts > 2
          then lib.removeSuffix ")" (lib.removePrefix "(" (lib.concatStringsSep " " (lib.drop 2 parts)))
          else null
        ))
    package.dependencies or [];

  normalized = name: lib.replaceStrings ["-"] ["_"] name;

  # The locked package a dependency of a package in the workspace resolves to, like crate2nix's
  # resolution of cargo metadata: by name among the package's locked dependencies, then by version
  # requirement and source when the name is ambiguous.
  resolveLocal = candidates: dependency: let
    named = builtins.filter (candidate: normalized candidate.name == normalized dependency.name) candidates;
    matching = builtins.filter (candidate: semver.matches dependency.req candidate.version) named;
    releases = builtins.filter (candidate: semver.matches dependency.req (semver.release candidate.version)) named;
    byRequirement =
      if matching != []
      then matching
      else releases;
    bySource = builtins.filter (candidate:
      if dependency ? path
      then !(candidate ? source)
      else if dependency ? git
      then lib.hasPrefix "git+${dependency.git}" (candidate.source or "")
      else lib.hasPrefix "registry+" (candidate.source or ""))
    byRequirement;
    found =
      if builtins.length named == 1
      then named
      else if builtins.length byRequirement > 1
      then bySource
      else byRequirement;
  in
    if builtins.length found > 1
    then throw "baseline: ${dependency.name} matches more than one locked package"
    else found;

  description = package:
    if package ? source
    then let
      key = "${package.name} ${package.version}";
      entry = data.packages.${key} or data.packages."${key} (${package.source})" or (stale "no entry for ${key}");
    in
      if entry.source != package.source
      then stale "${key} comes from ${package.source}"
      else
        entry
        // {
          dependencies = map (dependency: dependency // {locked = findLocked dependency.name dependency.version (dependency.source or null);}) entry.dependencies or [];
        }
    else let
      normalized = localByName."${package.name} ${package.version}" or (throw "baseline: no crate in the workspace is ${package.name} ${package.version}");
      candidates = lockDependencies package;
    in
      normalized
      // {
        dependencies = lib.concatMap (dependency: map (found: dependency // {locked = found;}) (resolveLocal candidates dependency)) normalized.dependencies;
      };

  target = text:
    if lib.hasPrefix "cfg(" text
    then let
      parsed = parseCfg text;
    in
      {
        target,
        features,
      }:
        evalCfg {
          inherit target features;
        }
        parsed
    else {target, ...}: target.name == text;

  crateDependency = dependency:
    {
      inherit (dependency) name;
      packageId = packageId dependency.locked;
    }
    // lib.optionalAttrs (dependency ? rename) {inherit (dependency) rename;}
    // lib.optionalAttrs (dependency.optional or false) {optional = true;}
    // lib.optionalAttrs (!(dependency.defaultFeatures or true)) {usesDefaultFeatures = false;}
    // lib.optionalAttrs (dependency ? target) {target = target dependency.target;}
    // lib.optionalAttrs (dependency ? features) {inherit (dependency) features;};

  dependenciesOfKind = kind: attr: dependencies: let
    ofKind = lib.sort (a: b: a.packageId < b.packageId) (map crateDependency (builtins.filter (dependency: dependency.kind or null == kind) dependencies));
  in
    lib.optionalAttrs (ofKind != []) {${attr} = ofKind;};

  gitCheckout = source: let
    withoutFragment = builtins.head (lib.splitString "#" (lib.removePrefix "git+" source));
    fragment = lib.last (lib.splitString "#" source);
    parts = lib.splitString "?" withoutFragment;
    query = lib.concatStringsSep "?" (builtins.tail parts);
    revParameter = lib.findFirst (lib.hasPrefix "rev=") null (lib.splitString "&" query);
  in
    pkgs.fetchgit {
      url = builtins.head parts;
      rev =
        if revParameter == null
        then fragment
        else lib.removePrefix "rev=" revParameter;
      sha256 = data.git.${source} or (stale "no hash for ${source}");
    };

  source = package: description:
    if !(package ? source)
    then let
      relativePath = "/${description.dir}";
    in {
      localCrate = {
        inherit relativePath;
        src = root + relativePath;
      };
      src = lib.cleanSourceWith {
        filter = sourceFilter;
        src = root + relativePath;
      };
    }
    else if package.source == "registry+https://github.com/rust-lang/crates.io-index"
    then {
      sha256 = builtins.convertHash {
        hash = package.checksum;
        hashAlgo = "sha256";
        toHashFormat = "nix32";
      };
    }
    else if lib.hasPrefix "git+" package.source
    then {
      workspace_member = description.dir or (stale "no directory for ${package.name} ${package.version}");
      src = gitCheckout package.source;
    }
    else throw "baseline: ${package.name} comes from ${package.source}, which baseline can't fetch";

  crate = package: let
    description' = description package;
    libTarget = description'.lib or null;
    procMacro = description'.procMacro or false;
    features = lib.filterAttrs (name: enables: enables != [] || name == "default") (description'.features or {});
  in
    {
      crateName = package.name;
      inherit (package) version;
      inherit (description') edition;
    }
    // lib.optionalAttrs (description' ? links) {inherit (description') links;}
    // lib.optionalAttrs (description' ? readme) {inherit (description') readme;}
    // lib.optionalAttrs (description' ? bins) {
      crateBin =
        if package ? source
        then []
        else
          map (bin: {
            inherit (bin) name path;
            requiredFeatures = bin.requiredFeatures or [];
          })
          description'.bins;
    }
    // source package description'
    // lib.optionalAttrs procMacro {procMacro = true;}
    // lib.optionalAttrs (description' ? build && description'.build != "build.rs") {inherit (description') build;}
    // lib.optionalAttrs (libTarget != null && libTarget.name != package.name) {libName = libTarget.name;}
    // lib.optionalAttrs (libTarget != null && libTarget.path != "src/lib.rs") {libPath = libTarget.path;}
    // lib.optionalAttrs (libTarget != null && !(libTarget.doctest or true)) {libDoctest = false;}
    // lib.optionalAttrs (libTarget != null && !procMacro && libTarget.crateTypes != [] && libTarget.crateTypes != ["lib"]) {type = libTarget.crateTypes;}
    // lib.optionalAttrs (description' ? authors) {inherit (description') authors;}
    // dependenciesOfKind null "dependencies" description'.dependencies
    // dependenciesOfKind "build" "buildDependencies" description'.dependencies
    // dependenciesOfKind "dev" "devDependencies" description'.dependencies
    // lib.optionalAttrs ((description'.features or {}) != {}) {inherit features;};

  gitLocked = builtins.filter (package: lib.hasPrefix "git+" (package.source or "")) locked;
  members = map (dir: localManifest (normalizePath dir)) workspace.members;
  memberIds = map (member: packageId (findLocked member.name member.version null)) members;
in {
  outputHashes =
    lib.listToAttrs (map (package: lib.nameValuePair "${package.name}-${package.version}" (data.git.${package.source} or (stale "no hash for ${package.source}")))
      gitLocked);
  gitCrates =
    map (package: {
      inherit (package) name version source;
      checkout = gitCheckout package.source;
      rev = lib.last (lib.splitString "#" package.source);
      dir = (description package).dir or (stale "no directory for ${package.name} ${package.version}");
    })
    gitLocked;
  crates = lib.listToAttrs (map (package: lib.nameValuePair (packageId package) (crate package)) locked);
  workspaceMembers = lib.listToAttrs (lib.zipListsWith (member: packageId: lib.nameValuePair member.name {inherit packageId;}) members memberIds);
  workspaceMemberIds = lib.sort (a: b: a < b) memberIds;
  profilesFromCargoToml = import ./profiles.nix {inherit lib;} manifest configProfiles;
  resolverVersion = let
    edition = let
      value = manifest.package.edition or null;
    in
      if builtins.isAttrs value
      then workspace.package.edition or null
      else value;
    year = lib.toIntBase10 edition;
  in
    workspace.resolver or manifest.package.resolver or (
      if edition == null
      then "1"
      else if year >= 2024
      then "3"
      else if year >= 2021
      then "2"
      else "1"
    );
}
