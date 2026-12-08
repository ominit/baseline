mod audit;
mod construct;
mod generate;
mod render;
mod resolve;
mod rng;
mod workspace;

use std::io;
use std::path::PathBuf;
use std::process::ExitCode;

use clap::{Parser, Subcommand};

use crate::construct::Construct;

#[derive(Parser)]
struct Args {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Writes a seeded, randomly shaped Cargo workspace that builds with baseline.
    /// Its checks compare what `cargo test` and `cargo build --release` produce,
    /// and what baseline builds, with what cargo should produce.
    Generate {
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
    },

    /// Lists the Cargo constructs a workspace uses, and the ones that
    /// baseline-gen doesn't generate. Exits with 1 if there are any of those.
    Audit {
        /// Root of the workspace.
        root: PathBuf,
    },

    /// Lists the constructs that baseline-gen knows.
    Constructs,
}

fn main() -> io::Result<ExitCode> {
    match Args::parse().command {
        Command::Generate {
            seed,
            crates,
            baseline,
            out,
        } => {
            let workspace = generate::generate(&mut rng::Rng(seed), crates);
            render::write(&out, &workspace, &baseline)?;
        }
        Command::Audit { root } => {
            let report = audit::audit(&root)?;
            for construct in &report.constructs {
                println!("uses {construct:?}: {}", construct.describe());
            }
            for item in &report.unsupported {
                println!("unsupported {item}");
            }
            if !report.unsupported.is_empty() {
                return Ok(ExitCode::FAILURE);
            }
        }
        Command::Constructs => {
            for construct in Construct::ALL {
                let generated = if construct.generated() {
                    ""
                } else {
                    " (audited, not generated)"
                };
                println!("{construct:?}: {}{generated}", construct.describe());
            }
        }
    }
    Ok(ExitCode::SUCCESS)
}
