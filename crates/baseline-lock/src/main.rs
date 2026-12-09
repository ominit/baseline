mod lock;

use std::collections::BTreeSet;
use std::io;
use std::path::{Path, PathBuf};

use clap::Parser;

/// Writes baseline.lock next to each Cargo.lock, with what evaluation needs to know about the
/// packages that don't come from the workspace.
#[derive(Parser)]
struct Args {
    /// Paths of Cargo.lock or baseline.lock files.
    #[arg(required = true)]
    lockfiles: Vec<PathBuf>,

    /// A directory of crate sources from Nix, to run without the network.
    #[arg(long, env = "BASELINE_LOCK_SOURCES")]
    sources: Option<PathBuf>,
}

fn main() -> io::Result<()> {
    let args = Args::parse();
    let sources = args
        .sources
        .as_deref()
        .map(lock::Sources::read)
        .transpose()?;
    let roots: BTreeSet<&Path> = args
        .lockfiles
        .iter()
        .map(|lockfile| {
            lockfile
                .parent()
                .filter(|dir| !dir.as_os_str().is_empty())
                .unwrap_or(Path::new("."))
        })
        .collect();
    for root in roots {
        match lock::update(root, sources.as_ref())? {
            lock::Outcome::Unchanged => {}
            lock::Outcome::Written => println!("wrote {}", root.join(lock::FILE).display()),
            lock::Outcome::Removed => println!("removed {}", root.join(lock::FILE).display()),
        }
    }
    Ok(())
}
