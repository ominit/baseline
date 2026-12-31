use std::collections::BTreeSet;
use std::io;
use std::path::{Path, PathBuf};

use baseline_lock::lock;
use clap::Parser;

/// Writes baseline.lock next to each Cargo.lock, with what evaluation needs to know about the
/// packages and units that cargo builds.
#[derive(Parser)]
struct Args {
    /// Files of workspaces, each of which updates the baseline.lock of the nearest Cargo.lock that
    /// it's next to or under.
    #[arg(required_unless_present_any = ["plan", "vendor_git"])]
    files: Vec<PathBuf>,

    /// A directory of crate sources from Nix, to run without the network.
    #[arg(long, env = "BASELINE_LOCK_SOURCES")]
    sources: Option<PathBuf>,

    #[arg(long, requires = "sources", conflicts_with = "files")]
    plan: bool,

    #[arg(long, requires = "inputs", conflicts_with_all = ["plan", "vendor_git"])]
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

    #[arg(long, num_args = 4.., value_names = ["OUT", "LOCK_VERSION", "SOURCE", "NAME@VERSION"], conflicts_with_all = ["files", "plan"])]
    vendor_git: Option<Vec<String>>,
}

fn main() -> io::Result<()> {
    let args = Args::parse();
    if let Some([out, version, source, crates @ ..]) = args.vendor_git.as_deref() {
        let version = version.parse().map_err(io::Error::other)?;
        return lock::vendor_git(Path::new(out), version, source, crates);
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
    let cwd = std::env::current_dir()?;
    let snapshot = args.workspace.as_deref().zip(args.inputs.as_deref());
    let roots = if snapshot.is_some() {
        BTreeSet::from([cwd.as_path()])
    } else {
        args.files
            .iter()
            .filter_map(|file| {
                file.ancestors()
                    .skip(1)
                    .find(|dir| dir.join("Cargo.lock").is_file())
            })
            .collect()
    };
    for root in roots {
        let root = cwd.join(root).canonicalize()?;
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
