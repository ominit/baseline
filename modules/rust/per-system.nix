{
  inputs,
  cfg,
  root,
}: {
  lib,
  pkgs,
  system,
  ...
}: let
  rustToolchain = (inputs.rust-overlay.lib.mkRustBin {} pkgs).fromRustupToolchainFile (root + "/rust-toolchain.toml");
  crate2nix = inputs.crate2nix.packages.${system}.default;
  withMold = pkgs.stdenvAdapters.useMoldLinker;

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

  mkBuildRustCrate = cratePkgs:
    (inputs.crate2nix.lib.buildRustCrateForPkgs cratePkgs).override {
      stdenv = withMold cratePkgs.stdenv;
      rustc = rustToolchain;
      cargo = rustToolchain;
    };
  hostBuildRustCrate = mkBuildRustCrate pkgs;
  mkCargoNix = cargoProfile:
    pkgs.callPackage (root + "/Cargo.nix") {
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
  releaseCargoNix = mkCargoNix "release";
  devCargoNix = mkCargoNix "dev";

  cargoArtifacts = import ./lib/cargo-artifacts.nix {
    inherit lib manifest root;
    inherit (pkgs) formats runCommand;
  };

  mkCargoCheck = {
    name,
    command,
    dependenciesCommand ? null,
    nativeBuildInputs ? [],
  }: let
    mkCargoDerivation = {script, ...} @ args:
      (withMold pkgs.stdenv).mkDerivation ((removeAttrs args ["script"])
        // {
          version = "0.0.0";
          strictDeps = true;
          nativeBuildInputs =
            [
              rustToolchain
              pkgs.rustPlatform.cargoSetupHook
            ]
            ++ nativeBuildInputs;
          cargoDeps = pkgs.rustPlatform.importCargoLock {
            lockFile = root + "/Cargo.lock";
          };
          buildPhase = ''
            export HOME="$TMPDIR/home"
            mkdir -p "$HOME"
            export CARGO_TARGET_DIR="$TMPDIR/target"
            export CARGO_TERM_COLOR=always
            export CARGO_BUILD_JOBS="$NIX_BUILD_CORES"

            runHook preBuild
            ${script}
            runHook postBuild
          '';
        });
    dependencies = mkCargoDerivation {
      pname = "${name}-dependencies";
      src = cargoArtifacts.source;
      script = ''
        ${dependenciesCommand}
        ${cargoArtifacts.removeMembers ''"$CARGO_TARGET_DIR"''}
      '';
      installPhase = ''
        cp -r "$CARGO_TARGET_DIR" "$out"
      '';
      dontFixup = true;
    };
  in
    mkCargoDerivation {
      pname = name;
      inherit src;
      script =
        lib.optionalString (dependenciesCommand != null) (cargoArtifacts.restore dependencies ''"$CARGO_TARGET_DIR"'')
        + command;
      installPhase = ''
        mkdir -p "$out"
      '';
      passthru = lib.optionalAttrs (dependenciesCommand != null) {inherit dependencies;};
    };

  denyConfig = (pkgs.formats.toml {}).generate "deny.toml" cfg.deny.settings;
in {
  baseline.crates = lib.mapAttrs (_: member: member.build) releaseCargoNix.workspaceMembers;

  devShells.default = lib.mkDefault ((pkgs.mkShell.override {
      stdenv = withMold pkgs.clangStdenv;
    }) {
      buildInputs = with pkgs; [
        cargo-autoinherit
        cargo-msrv
        cargo-nextest
        crate2nix
        rustToolchain
        rust-analyzer

        just
        pkg-config
      ];
    });

  treefmt.settings.excludes = ["Cargo.nix"];

  checks =
    lib.concatMapAttrs (name: member: {
      "test-${name}" =
        if lib.elem name procMacroMembers
        then
          mkCargoCheck {
            name = "test-${name}";
            nativeBuildInputs = [pkgs.cargo-nextest];
            command = ''
              cargo nextest run -p ${lib.escapeShellArg name} --no-tests=pass
            '';
          }
        else member.build.override {runTests = true;};
    })
    devCargoNix.workspaceMembers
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
        dependenciesCommand = ''
          RUSTDOCFLAGS="--deny warnings" cargo doc --workspace --no-deps
        '';
        command = ''
          RUSTDOCFLAGS="--deny warnings" cargo doc --workspace --no-deps
        '';
      };
    };
}
