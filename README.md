# baseline

baseline is an opinionated Nix flake module.

It aims for correct, fast and granular builds that cache well, with as little setup in each project as possible.

| Language | Build | Format |
| -------- | :---: | :----: |
| Rust     |   ✓   |   ✓    |
| Nix      |  n/a  |   ✓    |
| TOML     |  n/a  |   ✓    |
| JSON     |  n/a  |   ✓    |
| YAML     |  n/a  |   ✓    |
| just     |  n/a  |   ✓    |

## Usage

```nix
{
  outputs = inputs:
    inputs.baseline.lib.mkFlake {inherit inputs;} {
      systems = ["x86_64-linux"];
      baseline.rust.enable = true;
      perSystem = {baseline, ...}: {
        packages = baseline.crates;
      };
    };

  inputs = {
    baseline.url = "github:ominit/baseline";
    nixpkgs.follows = "baseline/nixpkgs";
  };
}
```

## How Rust builds work

baseline builds a Rust workspace with the same commands cargo runs, but as one Nix derivation per unit. A unit is one step of a cargo build: compiling a library, binary, test or build script, running a build script, or running a library's doctests.

### The lock

`baseline-lock` asks cargo for the unit graphs of `cargo build --release --workspace` and `cargo test --workspace --no-run` and writes them to `baseline.lock`. Each unit has a key made of its package, target and mode, such as `serde@1.0.219 lib` or `app build-script run`. Its entry holds the profile, the features and the units it depends on. Anything cargo would work out from the manifest, such as the crate name or edition, stays out of the lock. `nix fmt` rewrites the lock, and evaluation stops with an error when it names a package that Cargo.lock doesn't have.

### The builder

Nix turns each unit into a derivation that runs `baseline-build`. The derivation gets the unit's source, the outputs of the units it depends on and the project's `.cargo/config.toml`. `baseline-build` then runs the rustc, rustdoc or build script command cargo would run, with the same arguments and environment. That covers what cargo only knows at build time: features as `--cfg` flags, `--extern` flags, `CARGO_*` variables, and what build scripts print, such as `cargo::rustc-cfg`, `cargo::rustc-link-lib` and `cargo::rustc-env`. It prints each command the way `cargo -vv` does.

Registry crates come from crates.io and are checked against the checksum in Cargo.lock. Git crates come from checkouts that the lock pins by hash. A workspace member's source is its own directory plus the root Cargo.toml, so editing one member rebuilds that member's units and the units that depend on them, and nothing else.

### Checking against cargo

`baseline-compare` reads two `cargo -vv` logs and compares every rustc, rustdoc and build script command in them. The test scripts below build each project twice: with cargo in the Nix sandbox and with `baseline-build`. They fail if any unit's command differs. The comparison rewrites paths to name the package or unit they point into, and ignores:

- `-C metadata`, `-C extra-filename` and `-C incremental`
- options that only change how output looks, such as `--color`, `--error-format` and `--json`
- variables that hold a path to a tool or a job count, such as `CARGO`, `RUSTC`, `NUM_JOBS` and `LD_LIBRARY_PATH`

Every other argument and variable has to match exactly.

### Compared with other tools

crane and naersk run cargo inside the derivation, so their commands are cargo's. They cache in two layers, all dependencies and then the workspace. Changing Cargo.lock rebuilds every dependency, and changing any member rebuilds every member.

crate2nix builds each crate in its own derivation with nixpkgs' `buildRustCrate`, which writes its own rustc commands. Nothing checks those against cargo's.

baseline caches per unit like crate2nix, and its commands are checked against cargo's on every project it tests.

## Testing changes

```sh
nix develop -c nu scripts/test-project.nu [project]
nix develop -c nu scripts/test-generated.nu
```

`test-project.nu` builds a project's packages and checks under its locked baseline and under this checkout, then reports what newly fails. It also checks that the commands baseline's builder runs match what cargo runs. Without a project, it tests the ones in `scripts/projects.nuon` and `scripts/projects.local.nuon`. `test-generated.nu` builds random workspaces from `baseline-gen` and checks that they match what cargo builds.
