{inputs}: {
  config,
  flake-parts-lib,
  lib,
  self,
  ...
}: let
  cfg = config.baseline.rust;
  envOption = import ../env-option.nix {inherit lib;};
  root = /. + builtins.unsafeDiscardStringContext self.outPath;
  tomlValue = with lib.types;
    nullOr (oneOf [bool int float str path (attrsOf tomlValue) (listOf tomlValue)])
    // {description = "TOML value";};
in {
  options = {
    baseline.rust = {
      enable = lib.mkEnableOption "Rust workspace support";
      dynamicDerivations.enable = lib.mkEnableOption "build-time Cargo planning with dynamic derivations";

      deny.settings = lib.mkOption {
        type = lib.types.attrsOf tomlValue;
        default = {};
        description = "cargo-deny configuration, written to the deny.toml the deny check uses.";
      };
    };

    perSystem = flake-parts-lib.mkPerSystemOption {
      options.baseline = {
        crates = lib.mkOption {
          type = lib.types.lazyAttrsOf lib.types.package;
          default = {};
          description = "Release builds of the workspace members, by crate name.";
        };

        testBinaries = lib.mkOption {
          type = lib.types.lazyAttrsOf lib.types.package;
          default = {};
          description = "Test executables of the workspace members, built without running them, by crate name.";
        };

        unitLogs = lib.mkOption {
          type = lib.types.lazyAttrsOf lib.types.package;
          readOnly = true;
          internal = true;
          description = "The commands of the release and test builds of the workspace, as cargo runs them in cargo/release.log and cargo/test.log, and as baseline runs them in release and test. With performance tests, also cargo/perf.log and perf.";
        };

        rust = {
          toolchain = lib.mkOption {
            type = lib.types.package;
            description = "The toolchain from rust-toolchain.toml.";
          };

          rustBin = lib.mkOption {
            type = lib.types.raw;
            description = "rust-overlay's toolchains, for toolchains other than the workspace's.";
          };

          buildInputs = lib.mkOption {
            type = lib.types.listOf lib.types.package;
            default = [];
            description = "Libraries the build of every crate gets.";
          };

          nativeBuildInputs = lib.mkOption {
            type = lib.types.listOf lib.types.package;
            default = [];
            description = "Programs on the PATH of the build of every crate.";
          };

          env = envOption {
            path = "baseline.rust.env";
            description = "Environment variables of the build of every crate.";
          };

          crates = lib.mkOption {
            type = lib.types.attrsOf (lib.types.submodule ({name, ...}: {
              options = {
                buildInputs = lib.mkOption {
                  type = lib.types.listOf lib.types.package;
                  default = [];
                  description = "Libraries the crate's build gets.";
                };
                nativeBuildInputs = lib.mkOption {
                  type = lib.types.listOf lib.types.package;
                  default = [];
                  description = "Programs on the PATH of the crate's build.";
                };
                env = envOption {
                  path = "baseline.rust.crates.${name}.env";
                  description = "Environment variables of the crate's build.";
                };
                patch = lib.mkOption {
                  type = lib.types.lines;
                  default = "";
                  description = "Commands that change the crate's source before it builds, run in its directory.";
                };
              };
            }));
            default = {};
            description = "Build settings by crate name, which only that crate's builds get. The dev shell and cargo's checks get the inputs and env of every crate.";
          };

          tests = lib.mkOption {
            type = lib.types.attrsOf (lib.types.submodule ({
              config,
              name,
              ...
            }: {
              options = {
                inputs = lib.mkOption {
                  type = lib.types.listOf lib.types.package;
                  default = [];
                  description = "Packages on the PATH of the tests.";
                };
                env = envOption {
                  path = "baseline.rust.tests.${name}.env";
                  reserved = ["CARGO_MANIFEST_DIR" "CARGO_MANIFEST_PATH"];
                  description = "Environment variables of the tests.";
                };
                fuzz = lib.mkOption {
                  type = lib.types.bool;
                  default = !config.perf;
                  defaultText = lib.literalExpression "!config.perf";
                  description = "Whether `nix run .#fuzz` includes the crate when run without --crate.";
                };
                extraFeatureSets = lib.mkOption {
                  type = lib.types.listOf (lib.types.nonEmptyListOf lib.types.nonEmptyStr);
                  default = [];
                  description = "Additional sets of features to test on this crate with its defaults enabled.";
                };
                perf = lib.mkOption {
                  type = lib.types.bool;
                  default = false;
                  description = "Whether the crate holds performance tests, which are built with the release profile and timed by `nix run .#perf`.";
                };
                vm = lib.mkEnableOption "running the tests as an unprivileged user in a NixOS VM, for tests the build sandbox can't run";
              };
            }));
            default = {};
            description = "Test settings by crate name.";
          };
        };
      };
    };
  };

  config = lib.mkIf cfg.enable {
    baseline.formatters = {
      rust.enable = lib.mkDefault true;
      toml.enable = lib.mkDefault true;
    };

    baseline.rust.deny.settings = {
      advisories = {
        unmaintained = lib.mkDefault "workspace";
        unused-ignored-advisory = lib.mkDefault "deny";
      };
      licenses = {
        unused-allowed-license = lib.mkDefault "deny";
        private.ignore = lib.mkDefault true;
      };
      sources = {
        unknown-git = lib.mkDefault "deny";
        unknown-registry = lib.mkDefault "deny";
        unused-allowed-source = lib.mkDefault "deny";
      };
    };

    perSystem = import ./per-system.nix {inherit inputs cfg root;};
  };
}
