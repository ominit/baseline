use std::collections::BTreeSet;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use baseline_lock::lock;
use clap::Parser;

/// Writes baseline.lock next to each Cargo.lock, with what evaluation needs to know about the
/// packages and units that cargo builds.
#[derive(Parser)]
struct Args {
    /// Files of workspaces, each of which updates the baseline.lock of the nearest Cargo.lock that
    /// it's next to or under.
    #[arg(required_unless_present_any = ["plan", "find_packages"])]
    files: Vec<PathBuf>,

    /// A directory of crate sources from Nix, to run without the network.
    #[arg(long, env = "BASELINE_LOCK_SOURCES")]
    sources: Option<PathBuf>,

    #[arg(long, requires = "sources", conflicts_with = "files")]
    plan: bool,

    #[arg(long, requires = "inputs", conflicts_with_all = ["plan", "find_packages"])]
    workspace: Option<PathBuf>,

    #[arg(long, requires = "workspace")]
    inputs: Option<PathBuf>,

    /// A workspace member whose tests are built with the release profile, planned as `perf`.
    #[arg(long, value_name = "CRATE")]
    perf: Vec<String>,

    #[arg(long, value_name = "CRATE:FEATURE,...")]
    feature_set: Vec<String>,

    #[arg(long, requires_all = ["plan", "feature_set"], conflicts_with = "perf")]
    features_only: bool,

    /// Prints the package directories in a git checkout, in request order, separated by NULs.
    #[arg(long, num_args = 2.., value_names = ["CHECKOUT", "NAME"], conflicts_with_all = ["files", "plan"])]
    find_packages: Option<Vec<String>>,
}

fn main() -> io::Result<()> {
    let args = Args::parse();
    if let Some([root, names @ ..]) = args.find_packages.as_deref() {
        let checkout = lock::dirs::Checkout::read(Path::new(root))?;
        let mut stdout = io::stdout().lock();
        for name in names {
            write!(stdout, "{}\0", checkout.find(name)?)?;
        }
        return Ok(());
    }
    let sources = args
        .sources
        .as_deref()
        .map(lock::Sources::read)
        .transpose()?;
    if args.plan {
        let graphs = if args.features_only {
            lock::Graphs::Features(&args.feature_set)
        } else {
            lock::Graphs::Workspace {
                perf: &args.perf,
                features: &args.feature_set,
            }
        };
        println!(
            "{}",
            lock::plan(&std::env::current_dir()?, sources.as_ref(), graphs)?
        );
        return Ok(());
    }
    let roots: BTreeSet<&Path> = args
        .files
        .iter()
        .filter_map(|file| {
            file.ancestors()
                .skip(1)
                .map(|dir| {
                    if dir.as_os_str().is_empty() {
                        Path::new(".")
                    } else {
                        dir
                    }
                })
                .find(|dir| dir.join("Cargo.lock").is_file())
        })
        .collect();
    let cwd = std::env::current_dir()?;
    for root in roots {
        let root = root.canonicalize()?;
        let snapshot = args
            .workspace
            .as_deref()
            .zip(args.inputs.as_deref())
            .filter(|_| root == cwd);
        match lock::update(
            &root,
            sources.as_ref(),
            &args.perf,
            &args.feature_set,
            snapshot,
        )? {
            lock::Outcome::Unchanged => {}
            lock::Outcome::Written => println!("wrote {}", root.join(lock::FILE).display()),
        }
    }
    Ok(())
}
