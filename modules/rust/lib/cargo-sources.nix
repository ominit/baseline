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
  dir = path: toString (root + "/${path}");
  manifests = paths: lib.genAttrs (map dir paths) (path: lib.importTOML "${path}/Cargo.toml");
  members = manifests memberPaths;
  memberManifests = lib.genAttrs memberPaths (path: members.${dir path});
  otherPaths = builtins.filter (path: !(members ? ${dir path})) localPaths;
  packages = members // manifests otherPaths;

  optional = lib.fileset.maybeMissing;
  toSource = files:
    lib.fileset.toSource {
      inherit root;
      fileset = lib.fileset.unions files;
    };
  config = optional (root + "/.cargo");
  lockFile = root + "/Cargo.lock";
  packageFile = path: field: let
    setting = packages.${dir path}.package.${field} or null;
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

  discover = import ./cargo-targets.nix {inherit lib root manifest;};
  memberTargets = lib.mapAttrs discover memberManifests;
  targets = path: memberTargets.${path} or (discover path packages.${dir path});

  planManifests =
    forPackages localPaths (path: {"Cargo.toml" = plannedManifest packages.${dir path};})
    // {"Cargo.toml" = plannedWorkspace;};
  planTargets = forPackages localPaths (path: (targets path).files);

  libName = path: packages.${dir path}.lib.name or (lib.replaceStrings ["-"] ["_"] packages.${dir path}.package.name);
  hasBuildScript = path: (packages.${dir path}.package.build or (builtins.pathExists (root + "/${path}/build.rs"))) != false;
  hasDoctests = path: (targets path).hasDoctests;

  # A library and a build script are enough for Cargo to build everything a member's targets depend on.
  stub = path: let
    cargo =
      if path == "."
      then dependencyWorkspace
      else plannedManifest packages.${dir path};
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
  inherit libName memberFiles memberManifests hasDoctests;
  hasTests = path: (targets path).hasTests;
  doctestScripts =
    lib.optionals (lib.count hasDoctests memberPaths > 1)
    (map (path: packages.${dir path}.package.name) (builtins.filter hasBuildScript localPaths));
  packageName = path: packages.${dir path}.package.name;
  featureNames = path: let
    cargo = packages.${dir path};
    explicit = cargo.features or {};
    hidden = lib.concatLists (builtins.attrValues explicit);
    implicit = table:
      builtins.attrNames (lib.filterAttrs (name: dep: dep.optional or false && !(builtins.elem "dep:${name}" hidden)) table);
  in
    builtins.attrNames explicit ++ lib.concatMap implicit ((import ./dependency-tables.nix).all cargo);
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
