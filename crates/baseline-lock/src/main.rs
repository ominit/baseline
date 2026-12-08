mod lock;

use std::io;
use std::path::{Path, PathBuf};

use clap::Parser;

/// Writes baseline.lock next to each Cargo.lock, with what evaluation needs to know about the
/// packages that don't come from the workspace. Runs cargo only when the packages changed.
#[derive(Parser)]
struct Args {
    /// Paths of the Cargo.lock files.
    #[arg(required = true)]
    lockfiles: Vec<PathBuf>,
}

fn main() -> io::Result<()> {
    for lockfile in Args::parse().lockfiles {
        let root = lockfile.parent().filter(|dir| !dir.as_os_str().is_empty());
        let root = root.unwrap_or(Path::new("."));
        match lock::update(root)? {
            lock::Outcome::Current => {}
            lock::Outcome::Written => println!("wrote {}", root.join(lock::FILE).display()),
            lock::Outcome::Removed => println!("removed {}", root.join(lock::FILE).display()),
        }
    }
    Ok(())
}
