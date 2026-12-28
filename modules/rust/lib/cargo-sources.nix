{
  lib,
  runCommand,
  root,
  manifest,
  localPaths,
  workspaceManifest,
  denySettings,
}: let
  toToml = import ./to-toml.nix {inherit lib;};
  memberPaths = manifest.workspace.members;
  otherPaths = lib.subtractLists memberPaths localPaths;
  packages = lib.genAttrs localPaths (path: lib.importTOML (root + "/${path}/Cargo.toml"));

  optional = lib.fileset.maybeMissing;
  toSource = files:
    lib.fileset.toSource {
      inherit root;
      fileset = lib.fileset.unions files;
    };
  config = optional (root + "/.cargo");
  lockFile = root + "/Cargo.lock";
  packageFile = path: field: let
    setting = packages.${path}.package.${field} or null;
    inherited = setting.workspace or false;
    file =
      if inherited
      then manifest.workspace.package.${field} or null
      else setting;
    base =
      if inherited
      then root
      else root + "/${path}";
  in
    lib.optional (lib.isString file) (base + "/${file}");
  memberFiles = path:
    lib.fileset.unions (
      [(root + "/${path}")]
      ++ map optional (packageFile path "readme" ++ packageFile path "license-file")
    );
  code =
    [
      config
      lockFile
      (root + "/Cargo.toml")
    ]
    ++ map memberFiles localPaths;

  writeFiles = name: source: files:
    runCommand name {} ''
      cp -r ${source} "$out"
      chmod -R u+w "$out"
      cd "$out"
      ${lib.concatStrings (lib.mapAttrsToList (file: text: ''
          mkdir -p ${lib.escapeShellArg (dirOf file)}
          printf %s ${lib.escapeShellArg text} > ${lib.escapeShellArg file}
        '')
        files)}
    '';
  inPackage = path:
    lib.mapAttrs' (file:
      lib.nameValuePair (
        if path == "."
        then file
        else "${path}/${file}"
      ));
  forPackages = paths: files: lib.mergeAttrsList (map (path: inPackage path (files path)) paths);

  # Cargo passes these to a package's own rustc commands, so neither the build plan nor a dependency depends on them.
  withoutDescription = package:
    removeAttrs package [
      "authors"
      "categories"
      "description"
      "documentation"
      "exclude"
      "homepage"
      "include"
      "keywords"
      "license"
      "license-file"
      "metadata"
      "publish"
      "readme"
      "repository"
    ];
  plannedManifest = cargo:
    removeAttrs cargo ["badges" "lints"]
    // lib.optionalAttrs (cargo ? package) {package = withoutDescription cargo.package;};
  workspace = workspaceManifest {
    members = memberPaths;
    packages = builtins.attrValues packages;
  };
  plannedWorkspace =
    plannedManifest workspace
    // {
      workspace =
        removeAttrs workspace.workspace ["lints" "metadata"]
        // lib.optionalAttrs (workspace.workspace ? package) {package = withoutDescription workspace.workspace.package;};
    };

  # Path dependencies outside the workspace are built from their own manifests, which can inherit anything.
  dependencyWorkspace =
    if otherPaths == []
    then plannedWorkspace
    else workspace;

  targets = path: let
    exists = file: builtins.pathExists (root + "/${path}/${file}");
    discover = dir:
      lib.optionals (exists dir) (lib.concatLists (lib.mapAttrsToList (
        name: type:
          if type != "directory" && lib.hasSuffix ".rs" name
          then ["${dir}/${name}"]
          else lib.optional (type != "regular" && exists "${dir}/${name}/main.rs") "${dir}/${name}/main.rs"
      ) (builtins.readDir (root + "/${path}/${dir}"))));
    cargo = packages.${path};
    build = cargo.package.build or [];
    listed = [(cargo.lib or {})] ++ lib.concatMap (kind: cargo.${kind} or []) ["bench" "bin" "example" "test"];
    named =
      ["build.rs" "src/lib.rs" "src/main.rs"]
      ++ map (bin: "src/${bin.name}.rs") (cargo.bin or [])
      ++ lib.catAttrs "path" listed
      ++ lib.optionals (!lib.isBool build) (lib.toList build);
  in
    lib.genAttrs (lib.filter exists named ++ lib.concatMap discover ["benches" "examples" "src/bin" "tests"]) (_: "");

  planManifests =
    forPackages localPaths (path: {"Cargo.toml" = plannedManifest packages.${path};})
    // {"Cargo.toml" = plannedWorkspace;};
  planTargets = forPackages localPaths targets;

  libName = path: packages.${path}.lib.name or (lib.replaceStrings ["-"] ["_"] packages.${path}.package.name);
  hasBuildScript = path: (packages.${path}.package.build or (builtins.pathExists (root + "/${path}/build.rs"))) != false;
  hasDoctests = path: let
    cargo = packages.${path};
  in
    cargo.lib.doctest or true
    && lib.any (kind: builtins.elem kind ["lib" "rlib" "proc-macro"]) (cargo.lib.crate-type or cargo.lib.crate_type or ["lib"])
    && (cargo ? lib || (cargo.package.autolib or true && builtins.pathExists (root + "/${path}/src/lib.rs")));

  # A library and a build script are enough for Cargo to build everything a member's targets depend on.
  stub = path: let
    cargo =
      if path == "."
      then dependencyWorkspace
      else plannedManifest packages.${path};
  in
    {
      "Cargo.toml" = toToml (removeAttrs cargo ["bench" "bin" "example" "test"]
        // {
          package =
            removeAttrs cargo.package ["default-run"]
            // {
              autobenches = false;
              autobins = false;
              autoexamples = false;
              autotests = false;
              build =
                if hasBuildScript path
                then "build.rs"
                else false;
            };
          lib = {
            name = libName path;
            path = "src/lib.rs";
            proc-macro = cargo.lib.proc-macro or cargo.lib.proc_macro or false;
          };
        });
      "src/lib.rs" = "";
    }
    // lib.optionalAttrs (hasBuildScript path) {"build.rs" = "fn main() {}";};

  licenses = path: let
    clarified = lib.concatMap (crate: map (license: license.path) crate.license-files) (denySettings.licenses.clarify or []);
  in
    map (name: root + "/${path}/${name}") (
      builtins.attrNames (lib.filterAttrs (name: type: type != "directory" && (lib.hasPrefix "LICENSE" name || lib.hasPrefix "COPYING" name)) (builtins.readDir (root + "/${path}")))
      ++ clarified
    )
    ++ packageFile path "license-file";
  metadata =
    [
      config
      lockFile
      (root + "/Cargo.toml")
      (optional (root + "/.config/deny.exceptions.toml"))
      (optional (root + "/.deny.exceptions.toml"))
      (optional (root + "/deny.exceptions.toml"))
    ]
    ++ map (path: root + "/${path}/Cargo.toml") localPaths
    ++ map optional (lib.concatMap licenses (lib.unique (["."] ++ localPaths)));
in {
  inherit libName memberFiles hasDoctests;
  doctestScripts =
    lib.optionals (lib.count hasDoctests memberPaths > 1)
    (map (path: packages.${path}.package.name) (builtins.filter hasBuildScript localPaths));
  packageName = path: packages.${path}.package.name;
  code = toSource code;
  clippy = toSource (code ++ map (file: optional (root + "/${file}")) [".clippy.toml" "clippy.toml"]);

  deny =
    if denySettings ? bans.build
    then toSource (code ++ metadata)
    else writeFiles "deny-source" (toSource metadata) planTargets;

  inherit planManifests planTargets;
  plan = writeFiles "plan-source" (toSource [config lockFile]) (planTargets // lib.mapAttrs (_: toToml) planManifests);

  dependencies = writeFiles "dependencies-source" (toSource ([config lockFile] ++ map memberFiles otherPaths)) (
    {"Cargo.toml" = toToml dependencyWorkspace;}
    // forPackages memberPaths stub
  );
}
