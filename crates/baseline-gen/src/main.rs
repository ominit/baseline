mod render;
mod resolve;
mod rng;
mod workspace;

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use clap::Parser;

/// Writes a seeded, randomly shaped Cargo workspace that builds with baseline.
/// Its tests check that every crate gets the features `cargo test --workspace`
/// gives it and the `[env]` of `.cargo/config.toml`.
#[derive(Parser)]
struct Args {
    /// Seed for every random choice. The same seed writes the same workspace.
    #[arg(long, default_value_t = 0)]
    seed: u64,

    /// Number of workspace members.
    #[arg(long, default_value_t = 10)]
    crates: usize,

    /// Flake reference the workspace takes baseline from.
    #[arg(long, default_value = "github:ominit/baseline")]
    baseline: String,

    /// Directory to write the workspace to.
    out: PathBuf,
}

fn write(path: &Path, contents: &str) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(path, contents)
}

fn main() -> io::Result<()> {
    let args = Args::parse();
    let workspace = workspace::generate(&mut rng::Rng(args.seed), args.crates);
    let resolved = resolve::resolve(&workspace.members);

    write(
        &args.out.join("Cargo.toml"),
        &render::root_manifest(args.crates),
    )?;
    write(
        &args.out.join("rust-toolchain.toml"),
        "[toolchain]\nchannel = \"stable\"\ncomponents = [\"clippy\", \"rustfmt\"]\nprofile = \"minimal\"\n",
    )?;
    write(&args.out.join("flake.nix"), &render::flake(&args.baseline))?;
    write(
        &args.out.join(".gitignore"),
        "target/\n/result\n/result-*\n",
    )?;
    if !workspace.env.is_empty() {
        write(
            &args.out.join(".cargo/config.toml"),
            &render::cargo_config(&workspace.env),
        )?;
    }
    for (index, member) in workspace.members.iter().enumerate() {
        let dir = args.out.join("crates").join(render::name(index));
        write(&dir.join("Cargo.toml"), &render::manifest(index, member))?;
        write(&dir.join("src/lib.rs"), &render::source(index, member))?;
        write(
            &dir.join("src/tests.rs"),
            &render::tests(
                index,
                &resolved.features,
                &resolved.linked[index],
                &workspace.env,
            ),
        )?;
    }
    Ok(())
}
