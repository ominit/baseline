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
  settings = import ./lib/settings.nix {
    inherit lib locked;
    rust = config.baseline.rust;
    members = builtins.attrNames testMembers;
    candidates = lib.listToAttrs (map (path: lib.nameValuePair (cargoSources.packageName path) (cargoSources.featureNames path)) testPaths);
  };
  testPaths = builtins.filter cargoSources.hasTests (
    if dynamic
    then memberPaths
    else localPaths
  );
  inherit (settings) tests perf featureSets;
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

  lockedPlan = import ./lib/locked-plan.nix {
    inherit lib root cargoSources cargoConfig rustToolchain perf featureSets;
  };
  inherit (lockedPlan) stale;
  data =
    if dynamic
    then null
    else lockedPlan.data;
  cargoLock = lib.importTOML (root + "/Cargo.lock");
  locked = cargoLock.package;
  git = import ./lib/git.nix {inherit lib pkgs data locked stale;};

  registrySource = import ./lib/registry-source.nix {inherit lib pkgs;};
  cargoDeps = import ./lib/cargo-vendor.nix {
    inherit lib pkgs cargoLock registrySource planner;
    gitCrates = git.crates;
    lockFile = root + "/Cargo.lock";
  };

  lockSources = pkgs.runCommand "baseline-lock-sources" {} ''
    mkdir "$out"
    ln -s ${cargoDeps}/.cargo/config.toml "$out/config.toml"
    cp ${pkgs.writeText "git.json" (builtins.toJSON (lib.mapAttrs (_: toString) git.checkouts))} "$out/git.json"
  '';

  workspaceManifest = import ./lib/workspace-manifest.nix {inherit lib manifest;};
  cargoSources = import ./lib/cargo-sources.nix {
    inherit lib manifest root localPaths workspaceManifest;
    inherit (pkgs) runCommand;
    denySettings = cfg.deny.settings;
  };
  makePlan = args:
    import ./lib/plan.nix ({
        inherit lib pkgs rustToolchain lockSources planner;
        source = cargoSources.plan;
      }
      // args);
  plan = makePlan {inherit perf;};
  featurePlans =
    lib.mapAttrs (profile: set: {
      inherit (set) name;
      plan = makePlan {featureSets = [profile];};
    })
    featureSets;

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
    inherit lib rustToolchain stdenv cargoSources cargoDeps;
    cargoArtifacts = import ./lib/cargo-artifacts.nix {
      inherit lib cargoSources;
      members = memberPaths;
    };
  };
  inherit (import ./lib/run-tests.nix {inherit lib pkgs;}) runTests timeTest;
  vm = {
    cores = 2;
    memSize = 2048;
  };
  vmTest = import ./lib/vm-test.nix {inherit pkgs vm;};

  bootstrap = import ./lib/bootstrap.nix {
    inherit lib pkgs dynamic;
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
  environment = inputs:
    (stdenv.mkDerivation {
      name = "baseline-unit-environment";
      dontUnpack = true;
      dontConfigure = true;
      dontInstall = true;
      dontFixup = true;
      strictDeps = true;
      nativeBuildInputs = [rustToolchain] ++ inputs.nativeBuildInputs;
      inherit (inputs) buildInputs;
      env = {CARGO_NET_OFFLINE = "true";} // inputs.env;
    }).drvAttrs;
  unitInputs = {
    unitTemplate = ./lib/unit-template.nix;
    inherit (stdenv) shell;
    localSource = import ./lib/local-source.nix {
      inherit lib pkgs root workspaceManifest;
      inherit (cargoSources) memberFiles;
    };
    templates = {
      default = environment settings;
      bundle = (pkgs.runCommand "baseline-bundle" {nativeBuildInputs = [pkgs.jq pkgs.perl];} "").drvAttrs;
      crates = lib.mapAttrs (name: _: environment (inputsOf name)) settings.crates;
    };
    builder = lib.getExe builder;
    config = cargoConfig.build;
    patches = lib.mapAttrs (_: crate: crate.patch) settings.crates;
    inherit perf;
  };
  units =
    if dynamic
    then
      import ./lib/dynamic.nix {
        inherit lib pkgs root localPaths locked plan featurePlans unitInputs;
        inherit (inputs) nixpkgs;
        inherit (cargoSources) memberManifests doctestScripts hasDoctests hasTests;
        inherit (git) checkouts;
      }
    else
      import ./lib/units.nix (unitInputs
        // {
          inherit lib pkgs registrySource data locked git stale;
        });

  hasDoctests = profile:
    if dynamic
    then ''${lib.getExe pkgs.jq} -e --arg profile ${lib.escapeShellArg profile} '.[$profile].units | keys | any(endswith(" doctest"))' ${featurePlans.${profile}.plan or plan} > /dev/null''
    else lib.boolToString (lib.any (lib.hasSuffix " doctest") (builtins.attrNames data.${profile}.units));
  cargoTests = profile: args: let
    command = "run_cargo ${lib.escapeShellArg profile} test ${lib.escapeShellArgs args}";
  in ''
    ${lib.optionalString (profile != "test") ''rm -rf "$CARGO_TARGET_DIR"''}
    ${command} --no-run -vv
    if ${hasDoctests profile}; then
      ${command} --doc -vv -- --list
    fi
  '';
  cargoCommands = mkCargoCheck {
    name = "cargo-commands";
    native = allInputs;
    command = ''
      export CARGO_TERM_COLOR=never
      mkdir -p "$out"
      run_cargo() {
        log="$out/$1.log"
        shift
        cargo "$@" >> "$log" 2>&1 || (cat "$log"; exit 1)
      }
      run_cargo release build --release --workspace -vv
      ${cargoTests "test" ["--workspace"]}
      ${lib.optionalString (perf != []) (cargoTests "perf" (["--release"] ++ lib.concatMap (name: ["--package" name]) perf))}
      ${lib.concatStrings (lib.mapAttrsToList (profile: set: cargoTests profile ["--package" set.name "--features" set.flags]) featureSets)}
    '';
  };

  testSettings = name: let
    test = tests.${name} or {};
  in {
    inputs = test.inputs or [];
    env = {SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";} // test.env or {};
    fuzz = test.fuzz or true;
    perf = test.perf or false;
    vm = test.vm or false;
  };
  testMembers = lib.filterAttrs (_: member: member ? testBinaries) units.members;
  testBinaries = builtins.seq tests (lib.mapAttrs (_: member: member.testBinaries) testMembers);

  guest = name: runner:
    vmTest {
      name = "test-${name}";
      binaries = testBinaries.${name};
      runTests = runner;
      inherit (testSettings name) inputs env;
    };
  guests = lib.mapAttrs (name: _: guest name (runTests {})) testBinaries;

  mkTestCheck = name: binaries: let
    test = testSettings name;
    extra = lib.filterAttrs (profile: _: featureSets.${profile}.name == name) units.featureBinaries;
    runner = runTests extra;
    check =
      if test.vm
      then (guest name runner).check
      else
        pkgs.runCommand "test-${name}" {
          nativeBuildInputs = test.inputs;
          inherit (test) env;
        } ''
          ${runner} ${binaries}
          touch "$out"
        '';
  in
    check // lib.optionalAttrs test.perf {perf = binaries;};

  denyConfig = (pkgs.formats.toml {}).generate "deny.toml" cfg.deny.settings;
in {
  apps =
    lib.optionalAttrs (system == "x86_64-linux") {
      fuzz = import ./lib/fuzz.nix {
        inherit pkgs guests vm;
        inherit (inputs) rewind;
        crates = lib.filter (name: (testSettings name).fuzz) (builtins.attrNames guests);
      };
    }
    // lib.optionalAttrs (perf != []) {
      perf = import ./lib/perf.nix {
        inherit lib pkgs system timeTest;
        crates = lib.genAttrs perf (name: {
          binaries = testBinaries.${name};
          inherit (testSettings name) inputs env;
        });
      };
    };

  baseline = {
    crates = lib.mapAttrs (_: member: member.build) units.members;
    inherit testBinaries;
    unitLogs =
      {
        cargo = cargoCommands;
        release = units.release.log;
        test = units.test.log;
      }
      // lib.optionalAttrs (perf != []) {perf = units.perf.log;}
      // lib.mapAttrs (profile: set:
        units.${profile}.log
        // {
          member = set.name;
          bundle = units.featureBinaries.${profile};
        })
      featureSets;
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

  treefmt.programs.rustfmt = let
    rustfmt = rustToolchain.availableComponents.rustfmt or null;
    memberEditions = lib.unique (map (member: member.package.edition or "2015") (builtins.attrValues cargoSources.memberManifests));
    edition =
      manifest.workspace.package.edition or manifest.package.edition or (
        if builtins.length memberEditions == 1
        then builtins.head memberEditions
        else null
      );
  in
    lib.mkIf config.treefmt.programs.rustfmt.enable {
      edition = lib.mkIf (edition != null) (lib.mkDefault edition);
      package = lib.mkDefault (
        if rustfmt != null && builtins.elem rustfmt.outPath rustToolchain.paths
        then rustfmt
        else throw "baseline: add rustfmt to the components in rust-toolchain.toml or set baseline.formatters.rust.enable = false"
      );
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
        options =
          [
            "--workspace=${cargoSources.plan}"
            "--inputs=${builtins.toFile "plan-inputs.json" (builtins.toJSON lockedPlan.inputs)}"
          ]
          ++ map (name: "--perf=${name}") perf
          ++ map (profile: "--feature-set=${profile}") (builtins.attrNames featureSets);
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
