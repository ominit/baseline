#[cfg(test)]
mod tests;

use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::Stdio;

use semver::Version;
use serde_json::{Value, json};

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
    pub library_tests_allow_unused_pub: bool,
    pub cfgs: Vec<Cfg>,
    pub rustflags: Vec<String>,
    /// The directory of the standard library that dynamically linked executables load.
    pub target_libdir: String,
    /// The variables of `[env]` in the cargo config that processes get.
    pub env: BTreeMap<String, String>,
}

fn rustc(args: &[&str], config_env: &BTreeMap<String, String>) -> io::Result<String> {
    let mut process = Process::new("rustc", env::current_dir()?);
    process.args(args.iter().copied()).env_defaults(config_env);
    let output = process.output(Stdio::piped())?;
    String::from_utf8(output.stdout).map_err(|error| invalid(format!("rustc printed {error}")))
}

fn target_cfgs(
    config: &Config,
    triple: &str,
    print_cfgs: impl Fn(&[String]) -> io::Result<String>,
) -> io::Result<(Vec<String>, String)> {
    let initial = config.rustflags(triple, None)?;
    let mut cfgs = print_cfgs(&initial)?;
    let rustflags = config.rustflags(triple, Some(&parse_cfgs(&cfgs)?))?;
    if rustflags != initial {
        cfgs = print_cfgs(&rustflags)?;
    }
    Ok((rustflags, cfgs))
}

fn parse_cfgs(printed: &str) -> io::Result<Vec<Cfg>> {
    printed.lines().map(Cfg::parse_line).collect()
}

fn config_env(config: &Config) -> BTreeMap<String, String> {
    config.env(|name| env::var_os(name).is_some())
}

fn library_tests_allow_unused_pub(release: &Version) -> bool {
    *release >= Version::new(1, 101, 0)
}

/// Asks rustc about the platform once, for every unit that's built in the same environment.
pub fn describe(config: &Config) -> io::Result<Value> {
    let env = config_env(config);
    let version = rustc(&["-vV"], &env)?;
    let release = version
        .lines()
        .find_map(|line| line.strip_prefix("release: "))
        .ok_or_else(|| invalid("rustc -vV printed no release".to_owned()))?;
    let release = Version::parse(release)
        .map_err(|error| invalid(format!("rustc has release {release}: {error}")))?;
    let nightly = matches!(release.pre.as_str(), "nightly" | "dev");
    let triple = version
        .lines()
        .find_map(|line| line.strip_prefix("host: "))
        .ok_or_else(|| invalid("rustc -vV printed no host".to_owned()))?;
    let (rustflags, cfgs) = target_cfgs(config, triple, |flags| {
        let mut args = vec!["--print", "cfg"];
        args.extend(flags.iter().map(String::as_str));
        rustc(&args, &env)
    })?;
    let target_libdir = rustc(&["--print", "target-libdir"], &env)?;
    Ok(json!({
        "triple": triple,
        "nightly": nightly,
        "libraryTestsAllowUnusedPub": library_tests_allow_unused_pub(&release),
        "cfgs": cfgs,
        "rustflags": rustflags,
        "targetLibdir": target_libdir.trim_end(),
    }))
}

impl Host {
    /// Reads what `describe` found out.
    pub fn read(path: &Path, config: &Config) -> io::Result<Self> {
        let error = |message: String| invalid(format!("{}: {message}", path.display()));
        let host: Value = serde_json::from_str(&fs::read_to_string(path)?)
            .map_err(|parse| error(parse.to_string()))?;
        let string = |field: &str| {
            host[field]
                .as_str()
                .map(str::to_owned)
                .ok_or_else(|| error(format!("no {field}")))
        };
        Ok(Host {
            triple: string("triple")?,
            nightly: host["nightly"] == true,
            library_tests_allow_unused_pub: host["libraryTestsAllowUnusedPub"] == true,
            cfgs: parse_cfgs(&string("cfgs")?)?,
            rustflags: serde_json::from_value(host["rustflags"].clone())
                .map_err(|parse| error(parse.to_string()))?,
            target_libdir: string("targetLibdir")?,
            env: config_env(config),
        })
    }
}

/// The variable the dynamic linker searches for libraries in.
pub const DYLIB_PATH: &str = if cfg!(target_os = "macos") {
    "DYLD_FALLBACK_LIBRARY_PATH"
} else {
    "LD_LIBRARY_PATH"
};

pub fn set_dylib_path<'a>(
    process: &mut Process,
    rust_dirs: impl IntoIterator<Item = &'a str>,
    native_dirs: impl IntoIterator<Item = &'a str>,
) -> io::Result<()> {
    let inherited = process
        .env
        .get(DYLIB_PATH)
        .cloned()
        .or_else(|| env::var(DYLIB_PATH).ok());
    let inherited = inherited
        .as_deref()
        .filter(|s| !s.is_empty())
        .into_iter()
        .flat_map(env::split_paths);
    let paths = rust_dirs
        .into_iter()
        .map(PathBuf::from)
        .chain(inherited)
        .chain(native_dirs.into_iter().map(PathBuf::from));
    let value =
        env::join_paths(paths).map_err(|error| invalid(format!("{DYLIB_PATH}: {error}")))?;
    process.env(DYLIB_PATH, value.to_string_lossy());
    Ok(())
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
