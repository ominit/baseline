# baseline

baseline is an opinionated Nix flake module.

It aims for correct, fast and granular builds that cache well, with as little setup in each project as possible.

## Languages

| Language | Build | Format |
| -------- | :---: | :----: |
| Rust     |   ✓   |   ✓    |
| Nix      |       |   ✓    |
| TOML     |       |   ✓    |
| JSON     |       |   ✓    |
| YAML     |       |   ✓    |
| just     |       |   ✓    |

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
nu scripts/test-project.nu <project>
nix develop -c nu scripts/test-generated.nu
```

`test-project.nu` builds a project's packages and checks under its locked baseline and under this checkout, then reports what newly fails. `test-generated.nu` builds random workspaces from `baseline-gen` and checks that they match what cargo builds.
