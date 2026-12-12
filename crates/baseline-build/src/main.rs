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
use std::path::PathBuf;
use std::process::ExitCode;

use clap::Parser;

use crate::unit::{Mode, Unit};

/// Compiles one unit of a cargo build, or runs one build script, the way cargo does, from the
/// description of the unit that Nix writes. It prints the process like `cargo -vv` does.
#[derive(Parser)]
struct Args {
    /// The description of the unit.
    unit: PathBuf,

    #[arg(long)]
    check_dependencies: bool,

    /// The directory the unit's files go in.
    #[arg(long, env = "out")]
    out: PathBuf,
}

fn invalid(message: String) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn main() -> ExitCode {
    let args = Args::parse();
    let result = if args.check_dependencies {
        unused::check(&args.unit)
    } else {
        Unit::read(&args.unit).and_then(|unit| match unit.mode {
            Mode::Run => run::run(&unit, &args.out),
            Mode::Build | Mode::Test => compile::compile(&unit, &args.out),
            Mode::Doctest => compile::doctest(&unit, &args.out),
        })
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("baseline-build: {error}");
            ExitCode::FAILURE
        }
    }
}
