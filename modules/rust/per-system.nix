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
  dynamic = cfg.dynamicDerivations.enable;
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
  localPaths = import ./lib/local-paths.nix {inherit lib root manifest locked;};

  data =
    if dynamic
    then null
    else lib.importJSON (root + "/baseline.lock");
  cargoLock = lib.importTOML (root + "/Cargo.lock");
  locked = cargoLock.package;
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

  workspaceManifest = import ./lib/workspace-manifest.nix {inherit lib manifest;};
  cargoSources = import ./lib/cargo-sources.nix {
    inherit lib manifest root localPaths workspaceManifest;
    inherit (pkgs) runCommand;
    denySettings = cfg.deny.settings;
  };
  plan = import ./lib/plan.nix {
    inherit lib pkgs rustToolchain lockSources planner;
    source = cargoSources.plan;
  };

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
    inherit lib rustToolchain stdenv cargoSources;
    cargoArtifacts = import ./lib/cargo-artifacts.nix {
      inherit lib cargoSources;
      members = memberPaths;
    };
    cargoDeps = import ./lib/cargo-vendor.nix {
      inherit lib pkgs vendored planner;
      gitCrates = git.crates;
      lockVersion = cargoLock.version or 2;
      lockFile = root + "/Cargo.lock";
    };
  };
  runTests = import ./lib/run-tests.nix {inherit lib pkgs;};
  vm = {
    cores = 2;
    memSize = 2048;
  };
  vmTest = import ./lib/vm-test.nix {inherit pkgs runTests vm;};

  bootstrap = import ./lib/bootstrap.nix {
    inherit lib pkgs;
    root = /. + builtins.unsafeDiscardStringContext inputs.self.outPath;
  };
  builder = bootstrap "baseline-build";
  planner = bootstrap "baseline-lock";
  baselineLock =
    pkgs.runCommand "baseline-lock" {
      nativeBuildInputs = [pkgs.makeBinaryWrapper];
      meta.mainProgram = "baseline-lock";
    } ''
      makeBinaryWrapper ${lib.getExe planner} "$out/bin/baseline-lock" \
        --prefix PATH : ${lib.makeBinPath [rustToolchain pkgs.nix-prefetch-git]}
    '';

  cargoConfig = import ./lib/cargo-config.nix {inherit lib root;};
  template = import ./lib/unit-template.nix {
    inherit lib stdenv rustToolchain builder;
    config = cargoConfig;
  };
  unitInputs = {
    localSource = import ./lib/local-source.nix {inherit lib pkgs root workspaceManifest;};
    templates = {
      default = template settings;
      bundle = (pkgs.runCommand "baseline-bundle" {nativeBuildInputs = [pkgs.jq pkgs.perl];} "").drvAttrs;
      crates = lib.mapAttrs (name: _: template (inputsOf name)) settings.crates;
    };
    builder = lib.getExe builder;
    config = cargoConfig;
    patches = lib.mapAttrs (_: crate: crate.patch) settings.crates;
  };
  units =
    if dynamic
    then
      import ./lib/dynamic.nix {
        inherit lib pkgs root memberPaths localPaths locked plan unitInputs;
        inherit (inputs) nixpkgs;
        inherit (git) checkouts;
      }
    else
      import ./lib/units.nix (unitInputs
        // {
          inherit lib pkgs data locked git stale;
        });

  cargoCommands = mkCargoCheck {
    name = "cargo-commands";
    native = allInputs;
    command = ''
      export CARGO_TERM_COLOR=never
      mkdir -p "$out"
      run_doctests() {
        cargo test --workspace --doc -vv -- --list >> "$out/test.log" 2>&1 || (cat "$out/test.log"; exit 1)
      }
      cargo build --release --workspace -vv > "$out/release.log" 2>&1 || (cat "$out/release.log"; exit 1)
      cargo test --workspace --no-run -vv > "$out/test.log" 2>&1 || (cat "$out/test.log"; exit 1)
      ${
        if dynamic
        then ''
          if ${lib.getExe pkgs.jq} -e '.test.units | keys | any(endswith(" doctest"))' ${plan} > /dev/null; then
            run_doctests
          fi
        ''
        else lib.optionalString (lib.any (lib.hasSuffix " doctest") (builtins.attrNames data.test.units)) "run_doctests"
      }
    '';
  };

  testSettings = name: let
    test = settings.tests.${name} or {};
  in {
    inputs = test.inputs or [];
    env = {SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";} // test.env or {};
    fuzz = test.fuzz or true;
    vm = test.vm or false;
  };
  testBinaries = lib.mapAttrs (_: member: member.testBinaries) units.members;

  guests =
    lib.mapAttrs (name: binaries:
      vmTest {
        name = "test-${name}";
        inherit binaries;
        inherit (testSettings name) inputs env;
      })
    testBinaries;

  mkTestCheck = name: binaries: let
    test = testSettings name;
  in
    if test.vm
    then guests.${name}.check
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
  apps = lib.optionalAttrs (system == "x86_64-linux") {
    fuzz = import ./lib/fuzz.nix {
      inherit pkgs guests vm;
      inherit (inputs) rewind;
      crates = lib.filter (name: (testSettings name).fuzz) (builtins.attrNames guests);
    };
  };

  baseline = {
    crates = lib.mapAttrs (_: member: member.build) units.members;
    inherit testBinaries;
    unitLogs = {
      cargo = cargoCommands;
      release = units.release.log;
      test = units.test.log;
    };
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

  treefmt.settings =
    if dynamic
    then
      {...}: {
        options.formatter = lib.mkOption {
          apply = formatters: removeAttrs formatters ["baseline-lock"];
        };
      }
    else {
      formatter.baseline-lock = {
        command = lib.getExe baselineLock;
        includes = ["*.rs" ".cargo/config" ".cargo/config.toml" "Cargo.lock" "Cargo.toml" "baseline.lock" "flake.lock" "rust-toolchain" "rust-toolchain.toml"];
      };
    };
  treefmt.flakeCheck = false;

  checks =
    lib.mapAttrs' (name: binaries: lib.nameValuePair "test-${name}" (mkTestCheck name binaries)) testBinaries
    // {
      treefmt = (config.treefmt.build.check config.treefmt.projectRoot).overrideAttrs (lib.optionalAttrs (!dynamic) {
        BASELINE_LOCK_SOURCES = lockSources;
      });

      clippy = mkCargoCheck {
        name = "clippy";
        native = allInputs;
        source = cargoSources.clippy;
        dependenciesCommand = ''
          cargo clippy --workspace --all-targets --all-features
        '';
        command = ''
          cargo clippy --workspace --all-targets --all-features -- -D warnings
        '';
      };

      deny = mkCargoCheck {
        name = "deny";
        source = cargoSources.deny;
        nativeBuildInputs = [pkgs.cargo-deny];
        command = ''
          db="$HOME/.cargo/advisory-dbs/advisory-db-3157b0e258782691"
          mkdir -p "$db/.git"
          ln -s ${inputs.advisory-db}/* "$db"
          touch -d @${toString inputs.advisory-db.lastModified} "$db/.git/FETCH_HEAD"
          cargo deny --workspace --offline --config ${denyConfig} check --allow index-failure
        '';
      };

      doc = mkCargoCheck {
        name = "doc";
        native = allInputs;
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
