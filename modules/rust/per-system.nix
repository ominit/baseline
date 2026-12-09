{
  inputs,
  cfg,
  root,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  settings = config.baseline.rust;
  rustBin = inputs.rust-overlay.lib.mkRustBin {} pkgs;
  rustToolchain = rustBin.fromRustupToolchainFile (root + "/rust-toolchain.toml");
  crate2nixLib = "${inputs.crate2nix}/crate2nix/templates/nix/crate2nix";
  cargoConfigLib = import "${crate2nixLib}/cargo-config.nix" {inherit lib;};
  withMold = stdenv:
    if stdenv.hostPlatform.isLinux
    then pkgs.stdenvAdapters.useMoldLinker stdenv
    else stdenv;

  manifest = lib.importTOML (root + "/Cargo.toml");
  memberPaths = manifest.workspace.members;
  procMacroMembers = lib.concatMap (path: let
    member = lib.importTOML (root + "/${path}/Cargo.toml");
  in
    lib.optional (member.lib.proc-macro or false) member.package.name)
  memberPaths;

  src = lib.fileset.toSource {
    inherit root;
    fileset = lib.fileset.unions (
      [
        (root + "/Cargo.lock")
        (root + "/Cargo.toml")
        (lib.fileset.maybeMissing (root + "/.cargo"))
        (lib.fileset.maybeMissing (root + "/.config"))
        (lib.fileset.maybeMissing (root + "/baseline.lock"))
        (lib.fileset.maybeMissing (root + "/clippy.toml"))
      ]
      ++ map (path: root + "/${path}") memberPaths
    );
  };

  crateTable = import ./lib/crates {
    inherit lib pkgs root;
    inherit (mkInternal "release") sourceFilter;
    inherit (cargoConfigLib) parseCfg evalCfg;
    configProfiles = cargoConfigLib.tableOf "profile" (mkInternal "release").dotCargoConfigResolved.settings;
  };

  vendored = pkgs.rustPlatform.importCargoLock {
    lockFile = root + "/Cargo.lock";
    inherit (crateTable) outputHashes;
  };

  lockSources = pkgs.runCommand "baseline-lock-sources" {} ''
    mkdir "$out"
    sed "s|^directory = .*|directory = \"${vendored}\"|" ${vendored}/.cargo/config.toml > "$out/config.toml"
    cp ${pkgs.writeText "git.json" (builtins.toJSON (lib.listToAttrs (map (crate: lib.nameValuePair crate.source "${crate.checkout}") crateTable.gitCrates)))} "$out/git.json"
  '';

  crateOverrides = pkgs.defaultCrateOverrides // settings.crateOverrides;
  withBuildScriptProfile = import ./lib/build-script-profile.nix {inherit lib;};
  mkBuildRustCrate = cratePkgs:
    withBuildScriptProfile ((inputs.crate2nix.lib.buildRustCrateForPkgs cratePkgs).override {
      stdenv = withMold cratePkgs.stdenv;
      rustc = rustToolchain;
      cargo = rustToolchain;
      defaultTargetCfgFromRustc = true;
    });
  hostBuildRustCrate = mkBuildRustCrate pkgs;
  mkInternal = cargoProfile:
    {inherit (crateTable) crates workspaceMemberIds;}
    // import "${crate2nixLib}/default.nix" {
      inherit lib pkgs cargoProfile;
      inherit (pkgs) fetchurl stdenv defaultCrateOverrides;
      inherit (crateTable) crates workspaceMemberIds profilesFromCargoToml resolverVersion;
      buildRustCrate = null;
      buildRustCrateForPkgs = cratePkgs:
        if cratePkgs.stdenv.hostPlatform.config == pkgs.stdenv.hostPlatform.config
        then hostBuildRustCrate
        else mkBuildRustCrate cratePkgs;
      strictDeprecation = false;
      rootFeatures = ["default"];
      featureUnification = "workspace";
      applyCargoProfiles = true;
      cargoProfileDefaults = true;
      dotCargoConfig = true;
      dotCargoConfigDirs = [root];
      dotCargoConfigLib = cargoConfigLib;
    };
  mkWorkspace = cargoProfile:
    import ./lib/workspace.nix {
      inherit lib crateOverrides;
      inherit (pkgs) stdenv;
      inherit (crateTable) workspaceMembers;
      internal = mkInternal cargoProfile;
    };
  releaseWorkspace = mkWorkspace "release";
  devWorkspace = mkWorkspace "dev";

  native = import ./lib/native-inputs.nix {
    inherit lib crateOverrides;
    lockFile = root + "/Cargo.lock";
  };
  mkCargoCheck = import ./lib/cargo-check.nix {
    inherit lib rustToolchain src native;
    stdenv = withMold pkgs.stdenv;
    cargoArtifacts = import ./lib/cargo-artifacts.nix {
      inherit lib manifest root;
      inherit (pkgs) formats runCommand;
    };
    cargoDeps = import ./lib/cargo-vendor.nix {
      inherit lib pkgs vendored;
      inherit (crateTable) gitCrates;
      lockFile = root + "/Cargo.lock";
    };
  };
  vmTest = import ./lib/vm-test.nix {inherit lib pkgs;};

  baselineRoot = /. + builtins.unsafeDiscardStringContext inputs.self.outPath;
  baselineTool = pname:
    pkgs.rustPlatform.buildRustPackage {
      inherit pname;
      version = "0.1.0";
      src = lib.fileset.toSource {
        root = baselineRoot;
        fileset = lib.fileset.unions [
          (baselineRoot + "/Cargo.lock")
          (baselineRoot + "/Cargo.toml")
          (baselineRoot + "/crates")
        ];
      };
      cargoLock.lockFile = baselineRoot + "/Cargo.lock";
      cargoBuildFlags = ["--package" pname];
      doCheck = false;
      meta.mainProgram = pname;
    };
  baselineLock =
    pkgs.runCommand "baseline-lock" {
      nativeBuildInputs = [pkgs.makeBinaryWrapper];
      meta.mainProgram = "baseline-lock";
    } ''
      makeBinaryWrapper ${lib.getExe (baselineTool "baseline-lock")} "$out/bin/baseline-lock" \
        --prefix PATH : ${lib.makeBinPath [rustToolchain pkgs.nix-prefetch-git]}
    '';

  units = import ./lib/units.nix {
    inherit lib pkgs root rustToolchain native;
    stdenv = withMold pkgs.stdenv;
    builder = baselineTool "baseline-build";
    gitCheckouts = lib.listToAttrs (map (crate: lib.nameValuePair crate.source crate.checkout) crateTable.gitCrates);
  };

  cargoCommands = mkCargoCheck {
    name = "cargo-commands";
    command = ''
      export CARGO_TERM_COLOR=never
      mkdir -p "$out"
      cargo build --release --workspace -vv > "$out/release.log" 2>&1 || (cat "$out/release.log"; exit 1)
      cargo test --workspace --no-run -vv > "$out/test.log" 2>&1 || (cat "$out/test.log"; exit 1)
    '';
  };

  testSettings = name: let
    test = settings.tests.${name} or {};
  in {
    inputs = test.inputs or [];
    env = {SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";} // test.env or {};
    vm = test.vm or false;
  };
  testBinaries = lib.mapAttrs (_: member: member.buildTests) devWorkspace.members;

  mkTestCheck = name: member: let
    test = testSettings name;
    preRun = lib.concatLines (lib.mapAttrsToList (name: value: "export ${name}=${lib.escapeShellArg value}") test.env) + devWorkspace.cargoConfigEnv;
  in
    if test.vm
    then
      vmTest {
        name = "test-${name}";
        binaries = testBinaries.${name};
        inherit (test) inputs;
        inherit preRun;
      }
    else if lib.elem name procMacroMembers
    then
      mkCargoCheck {
        name = "test-${name}";
        nativeBuildInputs = [pkgs.cargo-nextest] ++ test.inputs;
        inherit (test) env;
        command = ''
          cargo nextest run -p ${lib.escapeShellArg name} --no-tests=pass
        '';
      }
    else
      member.runTests {
        inherit (test) inputs;
        inherit preRun;
      };

  denyConfig = (pkgs.formats.toml {}).generate "deny.toml" cfg.deny.settings;
in {
  baseline = {
    crates = lib.mapAttrs (_: member: member.build) releaseWorkspace.members;
    inherit testBinaries cargoCommands;
    rust = {
      toolchain = rustToolchain;
      inherit rustBin;
    };
    devShell = {
      stdenv = lib.mkDefault (withMold pkgs.clangStdenv);
      packages = [
        pkgs.cargo-autoinherit
        pkgs.cargo-nextest
        pkgs.just
        pkgs.pkg-config
        pkgs.rust-analyzer
        rustToolchain
      ];
    };
  };

  treefmt.settings.formatter.baseline-lock = {
    command = lib.getExe baselineLock;
    includes = ["*.rs" ".cargo/config" ".cargo/config.toml" "Cargo.lock" "Cargo.toml" "baseline.lock" "rust-toolchain" "rust-toolchain.toml"];
  };
  treefmt.flakeCheck = false;

  checks =
    lib.mapAttrs' (name: member: lib.nameValuePair "test-${name}" (mkTestCheck name member)) devWorkspace.members
    // {
      treefmt = (config.treefmt.build.check config.treefmt.projectRoot).overrideAttrs {
        BASELINE_LOCK_SOURCES = lockSources;
      };

      units = pkgs.runCommand "baseline-units" {} ''
        ${lib.getExe (baselineTool "baseline-compare")} ${cargoCommands}/release.log ${units.release.log}
        ${lib.getExe (baselineTool "baseline-compare")} ${cargoCommands}/test.log ${units.test.log}
        touch "$out"
      '';

      clippy = mkCargoCheck {
        name = "clippy";
        dependenciesCommand = ''
          cargo clippy --workspace --all-targets --all-features
        '';
        command = ''
          cargo clippy --workspace --all-targets --all-features -- -D warnings
        '';
      };

      deny = mkCargoCheck {
        name = "deny";
        nativeBuildInputs = [pkgs.cargo-deny];
        command = ''
          db="$HOME/.cargo/advisory-dbs/advisory-db-3157b0e258782691"
          mkdir -p "$db/.git"
          ln -s ${inputs.advisory-db}/* "$db"
          touch -d @${toString inputs.advisory-db.lastModified} "$db/.git/FETCH_HEAD"
          cargo deny --offline --config ${denyConfig} check --allow index-failure
        '';
      };

      doc = mkCargoCheck {
        name = "doc";
        env.RUSTDOCFLAGS = "--deny warnings";
        dependenciesCommand = ''
          cargo doc --workspace --no-deps
        '';
        command = ''
          cargo doc --workspace --no-deps
        '';
      };
    };
}
