use std::collections::BTreeMap;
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
    /// The variables of `[env]` in the cargo config that processes get.
    pub env: BTreeMap<String, String>,
}

fn rustc(args: &[&str], config_env: &BTreeMap<String, String>) -> io::Result<String> {
    let mut process = Process::new("rustc", env::current_dir()?);
    process.args(args.iter().copied()).env_defaults(config_env);
    let output = process.output(Stdio::piped())?;
    String::from_utf8(output.stdout).map_err(|error| invalid(format!("rustc printed {error}")))
}

fn cfgs(rustflags: &[String], config_env: &BTreeMap<String, String>) -> io::Result<Vec<Cfg>> {
    let mut args = vec!["--print", "cfg"];
    args.extend(rustflags.iter().map(String::as_str));
    rustc(&args, config_env)?
        .lines()
        .map(Cfg::parse_line)
        .collect()
}

impl Host {
    pub fn read(config: &Config) -> io::Result<Self> {
        let env = config.env(|name| env::var_os(name).is_some());
        let version = rustc(&["-vV"], &env)?;
        let nightly = version.lines().any(|line| {
            line.strip_prefix("release: ")
                .is_some_and(|release| release.ends_with("-nightly") || release.ends_with("-dev"))
        });
        let triple = version
            .lines()
            .find_map(|line| line.strip_prefix("host: "))
            .map(str::to_owned)
            .ok_or_else(|| invalid("rustc -vV printed no host".to_owned()))?;
        let base = cfgs(&[], &env)?;
        let rustflags = config.rustflags(&triple, &base)?;
        let cfgs = if rustflags.is_empty() {
            base
        } else {
            cfgs(&rustflags, &env)?
        };
        Ok(Host {
            triple,
            nightly,
            cfgs,
            rustflags,
            env,
        })
    }

    /// The directory of the standard library that dynamically linked executables load.
    pub fn target_libdir(&self) -> io::Result<String> {
        Ok(rustc(&["--print", "target-libdir"], &self.env)?
            .trim_end()
            .to_owned())
    }
}

/// The variable the dynamic linker searches for libraries in.
pub const DYLIB_PATH: &str = if cfg!(target_os = "macos") {
    "DYLD_FALLBACK_LIBRARY_PATH"
} else {
    "LD_LIBRARY_PATH"
};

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
