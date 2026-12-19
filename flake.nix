{
  description = "baseline";

  outputs = inputs: let
    flakeModule = inputs.flake-parts.lib.importApply ./modules {inherit inputs;};
    mkFlake = args: module:
      inputs.flake-parts.lib.mkFlake args {
        imports = [flakeModule module];
      };
  in
    mkFlake {inherit inputs;} {
      systems = ["x86_64-linux"];
      imports = [./nix/baseline.nix];
      flake = {
        inherit flakeModule;
        lib = {inherit mkFlake;};
      };
    };

  inputs = {
    advisory-db = {
      url = "github:rustsec/advisory-db";
      flake = false;
    };
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    rewind = {
      url = "github:fzakaria/rewindvm";
      flake = false;
    };
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };
}
