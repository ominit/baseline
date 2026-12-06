{
  localInputs,
  cfg,
  root,
}: {
  lib,
  pkgs,
  system,
  ...
}: let
  rustToolchain = (localInputs.rust-overlay.lib.mkRustBin {} pkgs).fromRustupToolchainFile (root + "/rust-toolchain.toml");
  crate2nix = localInputs.crate2nix.packages.${system}.default;
  withMold = pkgs.stdenvAdapters.useMoldLinker;

  manifest = lib.importTOML (root + "/Cargo.toml");
  cargoConfig =
    if builtins.pathExists (root + "/.cargo/config.toml")
    then lib.importTOML (root + "/.cargo/config.toml")
    else {};
  memberPaths = manifest.workspace.members;
  memberNames = map (path: (lib.importTOML (root + "/${path}/Cargo.toml")).package.name) memberPaths;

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

  cargoProfiles = import ./lib/cargo-profiles.nix {
    inherit lib memberNames manifest;
    config = cargoConfig;
  };

  mkBuildRustCrate = cratePkgs: let
    buildRustCrate = cratePkgs.buildRustCrate.override {
      stdenv = withMold cratePkgs.stdenv;
      cargo = rustToolchain;
      rustc = rustToolchain;
    };
  in
    crate: let
      procMacro = crate.procMacro or false;
      rustcOpts = args:
        cargoProfiles.rustcOpts ({
            profile =
              if crate.release or true
              then "release"
              else "test";
            inherit (crate) crateName;
          }
          // args);
      buildUnitOpts = rustcOpts {
        buildUnit = true;
        withLto = false;
      };
    in
      buildRustCrate (crate
        // {
          extraRustcOpts =
            (crate.extraRustcOpts or [])
            ++ rustcOpts {
              withLto = !procMacro && lib.all (type: type == "lib" || type == "rlib") (crate.type or ["lib"]);
            };
          extraRustcOptsForBuildRs = (crate.extraRustcOptsForBuildRs or []) ++ buildUnitOpts;
        }
        // lib.optionalAttrs procMacro {
          extraRustcOptsForProcMacro = (crate.extraRustcOptsForProcMacro or crate.extraRustcOpts or []) ++ buildUnitOpts;
        });
  # Cargo.nix calls this once per crate. Rebuilding the mold stdenv and the buildRustCrate
  # override on every call dominated evaluation time.
  hostBuildRustCrate = mkBuildRustCrate pkgs;
  buildRustCrateForPkgs = cratePkgs:
    if cratePkgs.stdenv.hostPlatform.config == pkgs.stdenv.hostPlatform.config
    then hostBuildRustCrate
    else mkBuildRustCrate cratePkgs;
  mkCargoNix = release:
    pkgs.callPackage (root + "/Cargo.nix") {
      inherit release buildRustCrateForPkgs;
    };

  unifiedCrates = import ./lib/unified-crates.nix {
    inherit lib;
    inherit (pkgs) stdenv;
  };
  releaseCrates = unifiedCrates {
    cargoNix = mkCargoNix true;
    inherit buildRustCrateForPkgs;
    withDevDependencies = false;
  };
  debugCrates = unifiedCrates {
    cargoNix = mkCargoNix false;
    inherit buildRustCrateForPkgs;
    withDevDependencies = true;
  };

  cargoArtifacts = import ./lib/cargo-artifacts.nix {
    inherit lib manifest root;
    inherit (pkgs) formats runCommand;
  };

  # dependenciesCommand must resolve the same features and profile as command, or cargo
  # rebuilds the dependencies anyway.
  mkCargoCheck = {
    name,
    command,
    dependenciesCommand ? null,
    nativeBuildInputs ? [],
    env ? {},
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
              pkgs.pkg-config
            ]
            ++ nativeBuildInputs;
          buildInputs = [pkgs.aws-lc];
          cargoDeps = pkgs.rustPlatform.importCargoLock {
            lockFile = root + "/Cargo.lock";
          };
          buildPhase = ''
            export HOME="$TMPDIR/home"
            mkdir -p "$HOME"
            export CARGO_TARGET_DIR="$TMPDIR/target"
            export CARGO_TERM_COLOR=always
            export CARGO_BUILD_JOBS="$NIX_BUILD_CORES"
            export NEXTEST_TEST_THREADS="$NIX_BUILD_CORES"

            ${lib.concatLines (lib.mapAttrsToList (name: value: "export ${name}=${lib.escapeShellArg value}") env)}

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
      # Stripping or patching would change the artifacts cargo already fingerprinted.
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

  testChecks = lib.genAttrs' memberNames (name:
    lib.nameValuePair "test-${name}" (debugCrates.withTests name {
      testPreRun = ''
        export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
      '';
    }));
in {
  baseline.crates = releaseCrates.crates;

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
    testChecks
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
          ln -s ${localInputs.advisory-db}/* "$db"
          touch -d @${toString localInputs.advisory-db.lastModified} "$db/.git/FETCH_HEAD"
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
