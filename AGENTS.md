# AGENTS.md

baseline is an opinionated Nix flake shared by a set of Nix and Rust projects. A project builds its flake with `inputs.baseline.lib.mkFlake`, which wraps flake-parts, and turns features on with `baseline.*` options. Goals: no duplicated setup between projects, no drift, and a fix in baseline reaches every project.

Most of the repo was written by agents, so existing code is not proof of a deliberate decision. Don't copy a bad pattern. Point it out and ask before building on it.

## Priorities

1. Correctness. Builds and checks match what cargo does.
2. UX of the module options. A project's config stays small and reads clearly.
3. Performance. Evaluation time, and a change rebuilds only what depends on it.

## Scope

- Build features when a project needs them, not ahead of time. Don't add options the task didn't call for.
- Defaults are only settings that hold for every project. Anything repo-specific is set by the repo.
- No import from derivation.
- Fix clear bugs and perf problems without asking. If a behavior might be intentional, ask before changing it.
- No legacy code. When you replace something, delete the old path in the same change instead of keeping it behind a fallback or compat shim.

## Code

- Break up god files. Shared logic goes in a shared module, not copied into each caller.
- Fix warnings instead of silencing them.
- Delete tests that don't test anything real.
- Unit tests for `foo.rs` go in `foo/tests.rs`, declared as `#[cfg(test)] mod tests;`. Never inline a test module. Split large ones into `foo/tests/*.rs`.
- Comments only for code so unusual that a reader can't infer why it must be written that way. Never comment to explain a change.
- Rust dependencies go in `[workspace.dependencies]` with a full version triple.
- Use `makeBinaryWrapper`, never `makeWrapper`.

## Checks and testing

- `nix flake check` runs baseline on its own Rust project, `baseline-gen`. Run `nix develop -c crate2nix generate` after changing Rust dependencies and `nix fmt` before finishing.
- Nix only sees files the VCS tracks. Run `jj st` to snapshot new files before evaluating.
- `baseline-gen` writes seeded workspaces for testing and performance work. The same seed always writes the same workspace.
- To try a change on a project that uses baseline, run its checks with `--override-input baseline path:<baseline checkout>`. Nothing in the project changes.
- Fix flaky tests, don't rerun them.
