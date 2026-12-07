{
  lib,
  stdenv,
  cargoNix,
  crateOverrides,
}: let
  inherit (cargoNix) internal;
  buildRustCrateForPkgsFunc = internal.buildRustCrateForPkgsWithOverrides crateOverrides;

  mergedFeatures = runTests: let
    target = internal.makeDefaultTarget stdenv.hostPlatform // {test = runTests;};
    hostTarget = internal.makeDefaultTarget stdenv.buildPlatform;
    splitHost = internal.splitHostFeatures;
    mergeRoot = featuresByPackageId: packageId:
      internal.mergePackageFeaturesImpl {
        inherit featuresByPackageId packageId target hostTarget splitHost runTests;
        features = ["default"] ++ builtins.attrNames (featuresByPackageId.target.${packageId} or {});
      };
    resolve = featuresByPackageId: let
      next = lib.foldl' mergeRoot featuresByPackageId internal.workspaceMemberIds;
    in
      if next == featuresByPackageId
      then next
      else resolve next;
  in
    internal.featuresByKind splitHost (resolve {
      target = {};
      host = {};
    });

  graph = runTests:
    internal.builtRustCratesGraph {
      mergedFeatures = mergedFeatures runTests;
      crateConfigs = internal.crates;
      inherit buildRustCrateForPkgsFunc;
      makeTarget = internal.makeDefaultTarget;
      withDevDependencies = _: false;
      profile = internal.graphCargoProfile {
        name = internal.defaultCargoProfile;
        inherit runTests;
      };
    };
  buildGraph = graph false;
  testGraph = graph true;

  exportCargoConfigEnv = name: {
    value,
    force,
  }:
    if force
    then "export ${name}=${lib.escapeShellArg value}"
    else ''if [ -z "''${${name}+x}" ]; then export ${name}=${lib.escapeShellArg value}; fi'';
in {
  cargoConfigEnv = lib.concatLines (lib.mapAttrsToList exportCargoConfigEnv internal.dotCargoConfigResolved.env.vars);

  members =
    lib.mapAttrs (_: {packageId, ...}: let
      crateConfig = internal.crates.${packageId};
      testCrate = internal.buildCrateInGraph {
        graph = testGraph;
        inherit packageId buildRustCrateForPkgsFunc;
        withDevDependencies = true;
      };
    in {
      build = buildGraph.crates.${packageId};
      buildTests = internal.crateTestBuild {inherit testCrate crateConfig;};
      runTests = {
        inputs,
        preRun,
      }:
        internal.crateWithTest {
          crate = buildGraph.crates.${packageId};
          inherit testCrate crateConfig;
          testCrateFlags = [];
          testInputs = inputs;
          testPreRun = preRun;
          testPostRun = "";
        };
    })
    cargoNix.workspaceMembers;
}
