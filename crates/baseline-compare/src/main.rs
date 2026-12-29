use std::fs;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use baseline_compare::Build;
use clap::Parser;

/// Compares the rustc commands and build script runs of two builds, as `cargo -vv` prints them.
/// Exits with 1 if any differ in something other than paths and hashes.
#[derive(Parser)]
struct Args {
    /// Log of cargo's build.
    cargo: PathBuf,

    /// Log of baseline's build.
    baseline: PathBuf,

    #[arg(long)]
    perf: bool,
}

fn build(path: &Path) -> Result<Build, String> {
    fs::read_to_string(path)
        .map_err(|error| error.to_string())
        .and_then(|text| Build::parse(&text))
        .map_err(|error| format!("{}: {error}", path.display()))
}

fn main() -> ExitCode {
    let args = Args::parse();
    let (mut cargo, baseline) = match (build(&args.cargo), build(&args.baseline)) {
        (Ok(cargo), Ok(baseline)) => (cargo, baseline),
        (Err(error), _) | (_, Err(error)) => {
            eprintln!("{error}");
            return ExitCode::from(2);
        }
    };
    if args.perf {
        cargo.expect_perf_symbols();
    }
    let report = cargo.compare(&baseline);
    print!("{}", report.text);
    println!(
        "{} of {} units match",
        report.matching,
        report.matching + report.differences
    );
    if report.differences == 0 {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}
