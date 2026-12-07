{
  inputs,
  cfg,
  root,
}: {
  config,
  lib,
  pkgs,
  system,
  ...
}: let
  settings = config.baseline.rust;
  rustBin = inputs.rust-overlay.lib.mkRustBin {} pkgs;
  rustToolchain = rustBin.fromRustupToolchainFile (root + "/rust-toolchain.toml");
  crate2nix = inputs.crate2nix.packages.${system}.default;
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
        (root + "/Cargo.nix")
        (root + "/Cargo.toml")
        (lib.fileset.maybeMissing (root + "/.cargo"))
        (lib.fileset.maybeMissing (root + "/.config"))
        (lib.fileset.maybeMissing (root + "/clippy.toml"))
        (lib.fileset.maybeMissing (root + "/crate-hashes.json"))
      ]
      ++ map (path: root + "/${path}") memberPaths
    );
  };

  crateHashes = root + "/crate-hashes.json";
  gitPackageName = id: let
    parts = builtins.match "git\\+([^?#]*)[^#]*#(.*)" id;
    url = builtins.elemAt parts 0;
    fragment = builtins.elemAt parts 1;
    nameVersion = builtins.match "(.*)@(.*)" fragment;
  in
    if nameVersion != null
    then lib.concatStringsSep "-" nameVersion
    else "${lib.removeSuffix ".git" (baseNameOf url)}-${fragment}";
  outputHashes = lib.optionalAttrs (builtins.pathExists crateHashes) (
    lib.mapAttrs' (id: lib.nameValuePair (gitPackageName id))
    (lib.filterAttrs (id: _: lib.hasPrefix "git+" id) (lib.importJSON crateHashes))
  );

  crateOverrides = pkgs.defaultCrateOverrides // settings.crateOverrides;
  mkBuildRustCrate = cratePkgs:
    (inputs.crate2nix.lib.buildRustCrateForPkgs cratePkgs).override {
      stdenv = withMold cratePkgs.stdenv;
      rustc = rustToolchain;
      cargo = rustToolchain;
      defaultTargetCfgFromRustc = true;
    };
  hostBuildRustCrate = mkBuildRustCrate pkgs;
  mkWorkspace = cargoProfile:
    import ./lib/workspace.nix {
      inherit lib crateOverrides;
      inherit (pkgs) stdenv;
      cargoNix = pkgs.callPackage (root + "/Cargo.nix") {
        inherit cargoProfile;
        buildRustCrateForPkgs = cratePkgs:
          if cratePkgs.stdenv.hostPlatform.config == pkgs.stdenv.hostPlatform.config
          then hostBuildRustCrate
          else mkBuildRustCrate cratePkgs;
        featureUnification = "workspace";
        applyCargoProfiles = true;
        cargoProfileDefaults = true;
        dotCargoConfig = true;
      };
    };
  releaseWorkspace = mkWorkspace "release";
  devWorkspace = mkWorkspace "dev";

  mkCargoCheck = import ./lib/cargo-check.nix {
    inherit lib rustToolchain src;
    stdenv = withMold pkgs.stdenv;
    cargoArtifacts = import ./lib/cargo-artifacts.nix {
      inherit lib manifest root;
      inherit (pkgs) formats runCommand;
    };
    cargoDeps = import ./lib/cargo-vendor.nix {
      inherit lib pkgs outputHashes;
      lockFile = root + "/Cargo.lock";
    };
    native = import ./lib/native-inputs.nix {
      inherit lib crateOverrides;
      lockFile = root + "/Cargo.lock";
    };
  };
  vmTest = import ./lib/vm-test.nix {inherit lib pkgs;};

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
    inherit testBinaries;
    rust = {
      toolchain = rustToolchain;
      inherit rustBin;
    };
    devShell = {
      stdenv = lib.mkDefault (withMold pkgs.clangStdenv);
      packages = [
        crate2nix
        pkgs.cargo-autoinherit
        pkgs.cargo-nextest
        pkgs.just
        pkgs.pkg-config
        pkgs.rust-analyzer
        rustToolchain
      ];
    };
  };

  treefmt.settings.excludes = ["Cargo.nix"];

  checks =
    lib.mapAttrs' (name: member: lib.nameValuePair "test-${name}" (mkTestCheck name member)) devWorkspace.members
    // {
      cargo-nix = mkCargoCheck {
        name = "cargo-nix";
        nativeBuildInputs = [crate2nix];
        command = ''
          cp Cargo.nix "$TMPDIR/Cargo.nix.committed"
          crate2nix generate
          diff -u "$TMPDIR/Cargo.nix.committed" Cargo.nix
        '';
      };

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
