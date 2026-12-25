# baseline

baseline is an opinionated Nix flake module.

It aims for correct, fast and granular builds that cache well, with as little setup in each project as possible.

## Motivation

I started baseline because I couldn't find a way to build Rust projects with Nix that I was completely happy with. It felt like I had to choose between granular caching and build accuracy.

For granular caching, [crate2nix](https://github.com/nix-community/crate2nix) does a decent job. One derivation per crate isn't perfect, but it's good enough. The problem is that crate2nix doesn't fully respect your project's Cargo settings.

For build accuracy, [crane](https://github.com/ipetkov/crane) and [naersk](https://github.com/nix-community/naersk) do it correctly by directly running Cargo. The downside is that Nix caches all the dependencies together, which isn't much use when you update one of them.

baseline is my attempt to get both right. It gives each unit in Cargo's build plan its own derivation and [checks the resulting commands](#testing-changes-to-baseline) against Cargo's.

baseline also comes with a few niceties I wanted in all my projects. It sets up a dev shell, formatting, Clippy, `cargo deny` and documentation checks. It uses separate derivations for each crate's release build, test binaries and test results. That way, Nix can cache each one independently and you can reuse the same test binaries in your own checks through `baseline.testBinaries`, just as baseline does for [VM tests](#tests-that-need-a-vm) and [fuzzing](#fuzzing-thread-schedules).

I also wanted to avoid checking in a large generated file like crate2nix's `Cargo.nix`. baseline keeps `baseline.lock` small by recording a minimal build plan rather than generating Nix code for every crate. With [dynamic derivations](#planning-the-build) enabled, baseline doesn't need `baseline.lock` at all.

---

Below is LLM generated

| Language | Build | Format |
| -------- | :---: | :----: |
| Rust     |   ✓   |   ✓    |
| Nix      |  n/a  |   ✓    |
| TOML     |  n/a  |   ✓    |
| JSON     |  n/a  |   ✓    |
| YAML     |  n/a  |   ✓    |
| just     |  n/a  |   ✓    |

## Nix setup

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

### Formatting

`nix fmt` formats Nix files by default. Enabling Rust adds Rust and TOML formatting. After changing Cargo dependencies, update `Cargo.lock` with Cargo, then run `nix fmt` to refresh `baseline.lock`.

To enable other formatters, add these settings next to `baseline.rust.enable`:

```nix
baseline.formatters = {
  json.enable = true;
  yaml.enable = true;
  just.enable = true;
};
```

### Build and test dependencies

Suppose `openssl-sys` needs OpenSSL at build time and the `cli` tests invoke Git. Set those dependencies separately in `perSystem`:

```nix
perSystem = {baseline, pkgs, ...}: {
  packages = baseline.crates;

  baseline.rust.crates.openssl-sys.buildInputs = [pkgs.openssl];
  baseline.rust.tests.cli.inputs = [pkgs.git];
};
```

Use `buildInputs` for libraries and `nativeBuildInputs` for programs a build runs. Put them under `baseline.rust.crates.<name>` when only one crate needs them, or under `baseline.rust` for the whole workspace. The dev shell includes the build dependencies of every crate.

`baseline.rust.tests.<name>.inputs` puts programs on the test runner's `PATH`. Use `baseline.rust.tests.<name>.env` to set environment variables for those tests.

### Tests that need a VM

Tests normally run in the Nix build sandbox. If they only need a program on `PATH`, `inputs` is enough. If they need to create user namespaces with Bubblewrap, run them in a minimal Linux VM instead:

```nix
baseline.rust.tests.cli = {
  inputs = [pkgs.bubblewrap];
  vm = true;
};
```

The VM requires KVM. It runs the same test binaries as an unprivileged user with a writable home directory.

### Fuzzing thread schedules

On x86_64 Linux with KVM, the `fuzz` app runs each member's tests under different thread schedules using [Rewind VM](https://rewindvm.dev/). It reuses the compiled test binaries and test settings, whether or not `vm` is enabled.

```sh
nix run .#fuzz -- --schedules <count>
nix run .#fuzz -- --schedules <count> --crate cli
```

`--schedules` is required and sets how many schedules each crate gets. More schedules catch rarer bugs but take longer. The count includes the unperturbed run, so `--schedules 2` runs the tests once normally and once with a different schedule. Each invocation picks a fresh seed.

A schedule fails if the test command fails, a process crashes or a child process is still running when the test command exits. The last two checks catch bugs even when the tests report success. baseline prints the test log, the property that failed and a replay command. It finishes the remaining crates before exiting with a nonzero status.

The first run builds Rewind's guest kernel with Landlock enabled. `nix flake check` doesn't run the fuzzer.

#### Checking properties in Rust

For checks that depend on application state, add the [Rewind Rust SDK](https://github.com/fzakaria/rewindvm/tree/main/sdk) as a dev dependency. For example, a test that cancels a writer can record whether it caught the writer with messages still queued, then check the totals after shutdown:

```rust
rewind_sdk::sometimes!(queued_at_cancel > 0, "cancel-with-pending-messages");
rewind_sdk::always!(delivered + discarded == produced, "all-messages-accounted-for");
```

A false `always!` or a call to `rewind_sdk::unreachable!` fails the schedule. If `sometimes!` runs but never sees a true condition across all schedules, baseline warns that the test missed the case you wanted to exercise. The warning doesn't fail the run.

### Performance tests

Put performance tests in a crate of their own and turn on `perf` for it:

```nix
baseline.rust.tests.my-perf.perf = true;
```

They are ordinary `#[test]` functions. baseline builds that crate's tests with the release profile, and `nix flake check` runs them once like any other test. To see whether a change made them faster or slower, compare your working copy with another git revision:

```sh
nix run .#perf -- --against main
nix run .#perf -- --against HEAD resize_long_chat
```

After a warmup, baseline alternates between the two builds for 20 runs each. It compares the medians for wall time, CPU time, user-space instructions and peak memory separately. CPU time includes kernel time and work on other threads and in child processes. A change has to exceed the noise between runs and reach 2% for time or memory, or 0.1% for instructions.

To leave setup out of the comparison, wrap the work you want to measure in `section`. This helper runs the same work under `cargo test` and `nix flake check`, where the variables are unset.

```rust
fn section<T>(work: impl FnOnce() -> T) -> T {
    use std::env::var_os;
    use std::fs::File;
    use std::io::{BufRead, BufReader, Write};

    let (Some(control), Some(ack)) = (var_os("BASELINE_PERF_CONTROL"), var_os("BASELINE_PERF_ACK"))
    else {
        return work();
    };
    let mut control = File::options().write(true).open(control).unwrap();
    let mut ack = BufReader::new(File::open(ack).unwrap());
    let mut send = |command: &[u8]| {
        control.write_all(command).unwrap();
        let mut reply = String::new();
        ack.read_line(&mut reply).unwrap();
        assert!(reply.ends_with("ack\n"));
    };
    send(b"enable\n");
    let result = work();
    send(b"disable\n");
    result
}
```

Both variables name pipes. Write `enable\n` or `disable\n` to the control pipe and wait for `ack\n` on the other pipe before continuing. Linux `perf` can leave a NUL byte at the start of the next reply.

Separate sections in one test add up. Don't overlap them. If either revision has no sections during warmup, baseline measures the whole test on both sides and flags any mismatch. Peak memory always covers the whole test, including setup. It's the largest peak of any one process, not the sum.

`nix run .#perf` uses Linux `perf`. If it can't count CPU time, check `kernel.perf_event_paranoid`. Some virtual machines don't expose an instruction counter. In that case baseline reports the other measurements.

The release profile leaves out `debug_assert!` and overflow checks, so keep other tests out of that crate.

## How Rust builds work

Cargo splits a build into units. For example, compiling a build script and running it are separate units.

baseline gives each unit its own Nix derivation. If `cli` and `server` both depend on `common`, editing `cli` leaves `server` and `common` cached. Editing `common` rebuilds the units in both crates that depend on it.

### Planning the build

`baseline-lock` asks Cargo for the unit graphs of `cargo build --release --workspace` and `cargo test --workspace --no-run`. If there are performance tests, it also asks for the graph of `cargo test --release --no-run` for their crates. By default it writes the graphs to `baseline.lock` so Nix can read them during evaluation. The lock records each unit's profile, features and dependencies, along with hashes for Git checkouts.

Alternatively, let Nix generate the plan at build time:

```nix
baseline.rust.dynamicDerivations.enable = true;
```

This mode still uses `Cargo.lock`, but neither reads nor writes `baseline.lock`. It requires the Nix experimental features `dynamic-derivations`, `ca-derivations` and `recursive-nix`. baseline uses this mode for its own workspace.

### Building a unit

Each derivation gives `baseline-build` the unit's source, its dependencies' outputs and the project's Cargo config. For a workspace member, the source includes its directory and the root `Cargo.toml`, minus the other members and any workspace dependencies it doesn't inherit.

`baseline-build` constructs the `rustc`, `rustdoc` or build script command that Cargo would run. It passes features through `--cfg`, dependencies through `--extern` and handles build script output such as `cargo::rustc-link-lib` and `cargo::rustc-env`. It logs each command in the same format as `cargo -vv`.

## Testing changes to baseline

Run these commands from the baseline checkout:

```sh
nix flake check
nix develop -c nu scripts/test-project.nu
nix develop -c nu scripts/test-generated.nu
nix develop -c nu scripts/test-cache.nu
```

`test-project.nu` compares each project's packages and checks before and after a baseline change. It builds only the outputs that changed. If a build fails, it tries that output against the old baseline to see if the failure is new. Pass a checkout or flake reference to test one project, or leave it out to use [the project list](scripts/projects.nuon) and `scripts/projects.local.nuon` if present.

`test-generated.nu` uses `baseline-gen` to create Rust workspaces. The same seed always generates the same workspace.

Both scripts use `baseline-compare` to compare the commands Cargo runs in the Nix sandbox with those `baseline-build` runs. It normalizes paths and ignores differences such as artifact hashes, diagnostic formatting and job counts. A missing `--extern` or a different feature flag fails the comparison.

`test-cache.nu` edits a generated workspace and checks which derivations change. Add `--dynamic` to test the build-time planner.
