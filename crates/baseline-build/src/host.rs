use std::env;
use std::io;
use std::process::Stdio;

use crate::cfg::Cfg;
use crate::config::Config;
use crate::invalid;
use crate::process::Process;
use crate::unit::Unit;

/// The platform units are built for and run on, as rustc describes it with the workspace's
/// rustflags.
pub struct Host {
    pub triple: String,
    pub nightly: bool,
    pub cfgs: Vec<Cfg>,
    pub rustflags: Vec<String>,
}

fn rustc(args: &[&str]) -> io::Result<String> {
    let mut process = Process::new("rustc", env::current_dir()?);
    process.args(args.iter().copied());
    let output = process.output(Stdio::piped())?;
    String::from_utf8(output.stdout).map_err(|error| invalid(format!("rustc printed {error}")))
}

fn cfgs(rustflags: &[String]) -> io::Result<Vec<Cfg>> {
    let mut args = vec!["--print", "cfg"];
    args.extend(rustflags.iter().map(String::as_str));
    rustc(&args)?.lines().map(Cfg::parse_line).collect()
}

impl Host {
    pub fn read(config: &Config) -> io::Result<Self> {
        let version = rustc(&["-vV"])?;
        let nightly = version.lines().any(|line| {
            line.strip_prefix("release: ")
                .is_some_and(|release| release.ends_with("-nightly") || release.ends_with("-dev"))
        });
        let triple = version
            .lines()
            .find_map(|line| line.strip_prefix("host: "))
            .map(str::to_owned)
            .ok_or_else(|| invalid("rustc -vV printed no host".to_owned()))?;
        let base = cfgs(&[])?;
        let rustflags = config.rustflags(&triple, &base)?;
        let cfgs = if rustflags.is_empty() {
            base
        } else {
            cfgs(&rustflags)?
        };
        Ok(Host {
            triple,
            nightly,
            cfgs,
            rustflags,
        })
    }
}

fn find_in_path(program: &str) -> Option<String> {
    env::split_paths(&env::var_os("PATH")?)
        .map(|dir| dir.join(program))
        .find(|path| path.is_file())
        .map(|path| path.to_string_lossy().into_owned())
}

/// The variables cargo sets for every process it runs for a package.
pub fn package_env(process: &mut Process, unit: &Unit) {
    let manifest = &unit.manifest;
    if let Some(cargo) = find_in_path("cargo") {
        process.env("CARGO", cargo);
    }
    let version = &manifest.version;
    process
        .env("CARGO_MANIFEST_DIR", unit.dir.to_string_lossy())
        .env(
            "CARGO_MANIFEST_PATH",
            unit.dir.join("Cargo.toml").to_string_lossy(),
        )
        .env("CARGO_PKG_VERSION_MAJOR", version.major.to_string())
        .env("CARGO_PKG_VERSION_MINOR", version.minor.to_string())
        .env("CARGO_PKG_VERSION_PATCH", version.patch.to_string())
        .env("CARGO_PKG_VERSION_PRE", version.pre.as_str())
        .env("CARGO_PKG_VERSION", version.to_string())
        .env("CARGO_PKG_NAME", &manifest.name);
    for (name, value) in &manifest.metadata_env {
        process.env(*name, value);
    }
}
