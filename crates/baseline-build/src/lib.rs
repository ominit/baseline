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
use std::path::Path;

pub use crate::unused::check as check_dependencies;

use crate::config::Config;
use crate::host::Host;
use crate::unit::{Mode, Unit};

fn invalid(message: String) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

pub fn build(unit: &Path, host: &Path, out: &Path) -> io::Result<()> {
    let unit = Unit::read(unit)?;
    let config = Config::read(&unit.config)?;
    let host = Host::read(host, &config)?;
    match unit.mode {
        Mode::Run => run::run(&unit, &host, out),
        Mode::Build | Mode::Test => compile::compile(&unit, &config, &host, out),
        Mode::Doctest => compile::doctest(&unit, &host, out),
    }
}

pub fn describe_host(config: &Path) -> io::Result<String> {
    Ok(host::describe(&Config::read(config)?)?.to_string())
}
