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
  withMold = stdenv:
    if stdenv.hostPlatform.isLinux
    then pkgs.stdenvAdapters.useMoldLinker stdenv
    else stdenv;
  inherit (config.baseline.devShell) stdenv;

  manifest = lib.importTOML (root + "/Cargo.toml");
  memberPaths = manifest.workspace.members;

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

  data = lib.importJSON (root + "/baseline.lock");
  locked = (lib.importTOML (root + "/Cargo.lock")).package;
  stale = message: throw "baseline: baseline.lock doesn't match Cargo.lock (${message}). Run `nix fmt` to update it.";
  git = import ./lib/git.nix {inherit lib pkgs data locked stale;};

  vendored = pkgs.rustPlatform.importCargoLock {
    lockFile = root + "/Cargo.lock";
    inherit (git) outputHashes;
  };

  lockSources = pkgs.runCommand "baseline-lock-sources" {} ''
    mkdir "$out"
    sed "s|^directory = .*|directory = \"${vendored}\"|" ${vendored}/.cargo/config.toml > "$out/config.toml"
    cp ${pkgs.writeText "git.json" (builtins.toJSON (lib.mapAttrs (_: toString) git.checkouts))} "$out/git.json"
  '';

  inputsOf = name: let
    crate = settings.crates.${name} or {};
  in {
    buildInputs = settings.buildInputs ++ crate.buildInputs or [];
    nativeBuildInputs = settings.nativeBuildInputs ++ crate.nativeBuildInputs or [];
    env = settings.env // crate.env or {};
  };
  allInputs = let
    crates = builtins.attrValues settings.crates;
  in {
    buildInputs = lib.unique (settings.buildInputs ++ lib.concatMap (crate: crate.buildInputs) crates);
    nativeBuildInputs = lib.unique (settings.nativeBuildInputs ++ lib.concatMap (crate: crate.nativeBuildInputs) crates);
    env = lib.foldl' (env: crate: env // crate.env) settings.env crates;
  };

  mkCargoCheck = import ./lib/cargo-check.nix {
    inherit lib rustToolchain src stdenv;
    native = allInputs;
    cargoArtifacts = import ./lib/cargo-artifacts.nix {
      inherit lib manifest root;
      inherit (pkgs) formats runCommand;
    };
    cargoDeps = import ./lib/cargo-vendor.nix {
      inherit lib pkgs vendored;
      gitCrates = git.crates;
      lockFile = root + "/Cargo.lock";
    };
  };
  runTests = import ./lib/run-tests.nix {inherit lib pkgs;};
  vmTest = import ./lib/vm-test.nix {inherit pkgs runTests;};

  baselineRoot = /. + builtins.unsafeDiscardStringContext inputs.self.outPath;
  baselineMembers = (lib.importTOML (baselineRoot + "/Cargo.toml")).workspace.members;
  baselineTool = pname:
    pkgs.rustPlatform.buildRustPackage {
      inherit pname;
      version = "0.1.0";
      src = lib.fileset.toSource {
        root = baselineRoot;
        fileset = lib.fileset.unions (
          [
            (baselineRoot + "/Cargo.lock")
            (baselineRoot + "/Cargo.toml")
            (baselineRoot + "/crates/${pname}")
          ]
          ++ map (member: baselineRoot + "/${member}/Cargo.toml") baselineMembers
        );
      };
      # Cargo loads every member of the workspace, so the others get an empty target.
      postPatch = ''
        for member in ${lib.escapeShellArgs baselineMembers}; do
          if [ ! -e "$member/src" ]; then
            mkdir "$member/src"
            touch "$member/src/main.rs"
          fi
        done
      '';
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
    inherit lib pkgs stdenv root rustToolchain data locked git stale inputsOf;
    inherit (settings) crates;
    builder = baselineTool "baseline-build";
  };

  cargoCommands = mkCargoCheck {
    name = "cargo-commands";
    command = ''
      export CARGO_TERM_COLOR=never
      mkdir -p "$out"
      cargo build --release --workspace -vv > "$out/release.log" 2>&1 || (cat "$out/release.log"; exit 1)
      cargo test --workspace --no-run -vv > "$out/test.log" 2>&1 || (cat "$out/test.log"; exit 1)
      ${lib.optionalString (lib.any (lib.hasSuffix " doctest") (builtins.attrNames data.test.units)) ''
        cargo test --workspace --doc -vv -- --list >> "$out/test.log" 2>&1 || (cat "$out/test.log"; exit 1)
      ''}
    '';
  };

  testSettings = name: let
    test = settings.tests.${name} or {};
  in {
    inputs = test.inputs or [];
    env = {SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";} // test.env or {};
    vm = test.vm or false;
  };
  testBinaries = lib.mapAttrs (_: member: member.testBinaries) units.members;

  mkTestCheck = name: binaries: let
    test = testSettings name;
  in
    if test.vm
    then
      vmTest {
        name = "test-${name}";
        inherit binaries;
        inherit (test) inputs env;
      }
    else
      pkgs.runCommand "test-${name}" {
        nativeBuildInputs = test.inputs;
        inherit (test) env;
      } ''
        ${runTests} ${binaries}
        touch "$out"
      '';

  denyConfig = (pkgs.formats.toml {}).generate "deny.toml" cfg.deny.settings;
in {
  baseline = {
    crates = lib.mapAttrs (_: member: member.build) units.members;
    inherit testBinaries cargoCommands;
    rust = {
      toolchain = rustToolchain;
      inherit rustBin;
      nativeBuildInputs = [pkgs.pkg-config];
    };
    devShell = {
      stdenv = lib.mkDefault (withMold pkgs.clangStdenv);
      packages =
        [
          pkgs.cargo-autoinherit
          pkgs.cargo-nextest
          pkgs.just
          pkgs.rust-analyzer
          rustToolchain
        ]
        ++ allInputs.nativeBuildInputs;
      inherit (allInputs) buildInputs env;
    };
  };

  treefmt.settings.formatter.baseline-lock = {
    command = lib.getExe baselineLock;
    includes = ["*.rs" ".cargo/config" ".cargo/config.toml" "Cargo.lock" "Cargo.toml" "baseline.lock" "rust-toolchain" "rust-toolchain.toml"];
  };
  treefmt.flakeCheck = false;

  checks =
    lib.mapAttrs' (name: binaries: lib.nameValuePair "test-${name}" (mkTestCheck name binaries)) testBinaries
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
