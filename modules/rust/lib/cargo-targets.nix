{
  lib,
  root,
  manifest,
}: path: cargo: let
  exists = file: builtins.pathExists (root + "/${path}/${file}");
  discover = dir:
    lib.optionals (exists dir) (lib.concatLists (lib.mapAttrsToList (
      name: type:
        if type != "directory" && lib.hasSuffix ".rs" name
        then [
          {
            name = lib.removeSuffix ".rs" name;
            path = "${dir}/${name}";
          }
        ]
        else
          lib.optional (type != "regular" && exists "${dir}/${name}/main.rs") {
            inherit name;
            path = "${dir}/${name}/main.rs";
          }
    ) (builtins.readDir (root + "/${path}/${dir}"))));
  bins = discover "src/bin";
  examples = discover "examples";
  tests = discover "tests";
  build = cargo.package.build or [];
  listed = [(cargo.lib or {})] ++ lib.concatMap (kind: cargo.${kind} or []) ["bench" "bin" "example" "test"];
  named =
    ["build.rs" "src/lib.rs" "src/main.rs"]
    ++ map (bin: "src/${bin.name}.rs") (cargo.bin or [])
    ++ lib.catAttrs "path" listed
    ++ lib.optionals (!lib.isBool build) (lib.toList build);

  hasLib = cargo ? lib || (cargo.package.autolib or true && exists "src/lib.rs");
  edition =
    if cargo.package.edition.workspace or false
    then manifest.workspace.package.edition
    else cargo.package.edition or "2015";
  targetPath = file: lib.concatStringsSep "/" (builtins.filter (part: part != "" && part != ".") (lib.splitString "/" file));
  auto = kind: found: let
    declared = cargo.${kind} or [];
    enabled = cargo.package."auto${kind}s" or (declared == [] || edition != "2015");
    covered = target:
      lib.any (entry: entry.name == target.name || targetPath (entry.path or "") == target.path) declared;
  in
    enabled && lib.any (target: !lib.hasPrefix "." target.name && !covered target) found;
  main = lib.optional (exists "src/main.rs") {
    inherit (cargo.package) name;
    path = "src/main.rs";
  };
in rec {
  files = lib.genAttrs (lib.filter exists named ++ map (t: t.path) (bins ++ examples ++ tests ++ discover "benches")) (_: "");
  hasDoctests =
    cargo.lib.doctest or true
    && lib.any (kind: builtins.elem kind ["lib" "rlib" "proc-macro"]) (cargo.lib.crate-type or cargo.lib.crate_type or ["lib"])
    && hasLib;
  hasTests =
    (hasLib && (cargo.lib.test or true || hasDoctests))
    || lib.any (target: target.test or true) ((cargo.bin or []) ++ (cargo.test or []))
    || lib.any (target: target.test or false) (cargo.bench or [])
    || cargo.example or [] != []
    || auto "bin" (main ++ bins)
    || auto "test" tests
    || auto "example" examples;
}
