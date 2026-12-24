mod cfg;
mod compile;
mod config;
mod host;
mod info;
mod manifest;
mod output;
mod process;
mod run;
mod unit;
mod unused;

use std::io;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use clap::Parser;

use crate::config::Config;
use crate::host::Host;
use crate::unit::{Mode, Unit};

/// Compiles one unit of a cargo build, or runs one build script, the way cargo does, from the
/// description of the unit that Nix writes. It prints the process like `cargo -vv` does.
#[derive(Parser)]
struct Args {
    /// The description of the unit.
    #[arg(required_unless_present = "describe_host")]
    unit: Option<PathBuf>,

    #[arg(long, conflicts_with = "host")]
    check_dependencies: bool,

    /// Prints what rustc says about the host with a cargo config, for `--host`.
    #[arg(long, value_name = "CONFIG", conflicts_with_all = ["unit", "check_dependencies", "host"])]
    describe_host: Option<PathBuf>,

    /// What `--describe-host` printed in the environment the unit is built in.
    #[arg(long, required_unless_present_any = ["describe_host", "check_dependencies"])]
    host: Option<PathBuf>,

    /// The directory the unit's files go in.
    #[arg(long, env = "out")]
    out: PathBuf,
}

fn invalid(message: String) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn build(unit: &Path, host: &Path, out: &Path) -> io::Result<()> {
    let unit = Unit::read(unit)?;
    let config = Config::read(&unit.config)?;
    let host = Host::read(host, &config)?;
    match unit.mode {
        Mode::Run => run::run(&unit, &host, out),
        Mode::Build | Mode::Test => compile::compile(&unit, &config, &host, out),
        Mode::Doctest => compile::doctest(&unit, &host, out),
    }
}

fn run(args: &Args) -> io::Result<()> {
    match (&args.describe_host, &args.unit, &args.host) {
        (Some(config), ..) => {
            println!("{}", host::describe(&Config::read(config)?)?);
            Ok(())
        }
        (None, Some(unit), Some(host)) => build(unit, host, &args.out),
        (None, Some(reports), None) => unused::check(reports),
        (None, None, _) => unreachable!("clap requires a unit"),
    }
}

fn main() -> ExitCode {
    match run(&Args::parse()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("baseline-build: {error}");
            ExitCode::FAILURE
        }
    }
}
