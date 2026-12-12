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

## Testing changes

```sh
nix develop -c nu scripts/test-project.nu [project]
nix develop -c nu scripts/test-generated.nu
```

`test-project.nu` builds a project's packages and checks under its locked baseline and under this checkout, then reports what newly fails. It also checks that the commands baseline's builder runs match what cargo runs. Without a project, it tests the ones in `scripts/projects.nuon` and `scripts/projects.local.nuon`. `test-generated.nu` builds random workspaces from `baseline-gen` and checks that they match what cargo builds.
