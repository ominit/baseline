mod compare;
mod log;
mod unit;

use std::fs;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use clap::Parser;

/// Compares the rustc commands and build script runs of two builds, as `cargo -vv` prints them.
/// Exits with 1 if any differ in something other than paths and hashes.
#[derive(Parser)]
struct Args {
    /// Log of cargo's build.
    cargo: PathBuf,

    /// Log of baseline's build.
    baseline: PathBuf,
}

fn units(path: &Path) -> Result<Vec<unit::Unit>, String> {
    let text = fs::read_to_string(path).map_err(|error| format!("{}: {error}", path.display()))?;
    log::parse(&text)
        .and_then(|commands| unit::units(&commands))
        .map_err(|error| format!("{}: {error}", path.display()))
}

fn main() -> ExitCode {
    let args = Args::parse();
    let (cargo, baseline) = match (units(&args.cargo), units(&args.baseline)) {
        (Ok(cargo), Ok(baseline)) => (cargo, baseline),
        (Err(error), _) | (_, Err(error)) => {
            eprintln!("{error}");
            return ExitCode::from(2);
        }
    };
    let report = compare::compare(&cargo, &baseline);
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
