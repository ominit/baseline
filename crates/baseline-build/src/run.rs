#[cfg(test)]
mod tests;

use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::io;
use std::path::Path;
use std::process::Stdio;

use crate::cfg::Cfg;
use crate::compile::debuginfo;
use crate::host::{self, Host};
use crate::info::{self, Dep};
use crate::invalid;
use crate::output::Output;
use crate::process::Process;
use crate::unit::Unit;

fn envify(name: &str) -> String {
    name.to_uppercase().replace('-', "_")
}

/// The profile cargo names in `PROFILE`: the built-in profile a profile inherits from.
fn profile_root(name: &str) -> io::Result<&'static str> {
    match name {
        "release" | "bench" => Ok("release"),
        "dev" | "test" => Ok("debug"),
        other => Err(invalid(format!(
            "baseline doesn't support the custom profile {other}"
        ))),
    }
}

/// The `CARGO_CFG_*` variables of a build script: the target's cfgs, the features of the unit
/// and whether debug assertions are on.
fn cfg_env(cfgs: &[Cfg], features: &[String], debug_assertions: bool) -> BTreeMap<String, String> {
    let mut values: BTreeMap<&str, Vec<&str>> = BTreeMap::new();
    values.insert("feature", features.iter().map(String::as_str).collect());
    if debug_assertions {
        values.insert("debug_assertions", Vec::new());
    }
    for cfg in cfgs {
        match cfg {
            Cfg::Name(name) if name == "debug_assertions" => {}
            Cfg::Name(name) => {
                values.insert(name, Vec::new());
            }
            Cfg::KeyPair(key, value) => values.entry(key).or_default().push(value),
        }
    }
    values
        .into_iter()
        .map(|(key, values)| (format!("CARGO_CFG_{}", envify(key)), values.join(",")))
        .collect()
}

fn dylib_path(script: &Dep, libdir: &str, inherited: Option<&str>) -> io::Result<String> {
    let inherited = inherited
        .filter(|s| !s.is_empty())
        .into_iter()
        .flat_map(|s| s.split(':'));
    let paths = script
        .strings("dylibDirs")
        .chain([libdir])
        .chain(inherited)
        .chain(script.strings("nativeDirs"));
    env::join_paths(paths)
        .map(|value| value.to_string_lossy().into_owned())
        .map_err(|error| invalid(format!("{}: {error}", host::DYLIB_PATH)))
}

/// Runs a package's build script, with the environment cargo gives it.
pub fn run(unit: &Unit, host: &Host, out: &Path) -> io::Result<()> {
    let deps = Dep::read(&unit.deps)?;
    let (script, bin) = deps
        .iter()
        .find(|dep| dep.kind() == "build-script" && dep.package() == unit.package)
        .and_then(|dep| Some((dep, dep.info["bin"].as_str()?)))
        .ok_or_else(|| invalid(format!("{} depends on no build script", unit.key)))?;
    let out_dir = out.join("out");
    fs::create_dir_all(&out_dir)?;
    let profile = &unit.profile;
    if !matches!(profile["trim_paths"].as_str(), None | Some("none")) {
        return Err(invalid("baseline doesn't support trim-paths".to_owned()));
    }

    let mut process = Process::new(bin, unit.dir.clone());
    host::package_env(&mut process, unit);
    process
        .env("OUT_DIR", out_dir.to_string_lossy())
        .env(
            "NUM_JOBS",
            env::var("NIX_BUILD_CORES").unwrap_or_else(|_| "1".to_owned()),
        )
        .env("TARGET", &host.triple)
        .env("DEBUG", debuginfo(profile).is_some().to_string())
        .env("OPT_LEVEL", profile["opt_level"].as_str().unwrap_or("0"))
        .env("PROFILE", profile_root(&unit.profile_name)?)
        .env("HOST", &host.triple)
        .env("RUSTC", "rustc")
        .env("RUSTDOC", "rustdoc")
        .env("CARGO_TRIM_PATHS_SCOPE", "none")
        .env("CARGO_TRIM_PATHS_REMAP", "")
        .env("CARGO_ENCODED_RUSTFLAGS", host.rustflags.join("\x1f"));
    if let Some(links) = &unit.manifest.links {
        process.env("CARGO_MANIFEST_LINKS", links);
    }
    let features = unit.features();
    for feature in &features {
        process.env(format!("CARGO_FEATURE_{}", envify(feature)), "1");
    }
    for (name, value) in cfg_env(&host.cfgs, &features, profile["debug_assertions"] == true) {
        process.env(name, value);
    }
    for dep in deps.iter().filter(|dep| dep.is_run()) {
        if let Some(links) = dep.info["links"].as_str() {
            for (key, value) in dep.pairs("metadata") {
                process.env(format!("DEP_{}_{}", envify(links), envify(key)), value);
            }
        }
    }

    process.env_defaults(&host.env);
    let inherited = process
        .env
        .get(host::DYLIB_PATH)
        .cloned()
        .or_else(|| env::var(host::DYLIB_PATH).ok());
    let paths = dylib_path(script, &host.target_libdir, inherited.as_deref())?;
    process.env(host::DYLIB_PATH, paths);
    let line = process.line();
    eprintln!("{line}");
    let stdout = process.output(Stdio::piped())?.stdout;
    fs::write(out.join("output"), &stdout)?;
    let output = Output::parse(&String::from_utf8_lossy(&stdout))?;
    for warning in &output.warnings {
        eprintln!("warning: {}: {warning}", unit.package);
    }
    if !output.errors.is_empty() {
        return Err(invalid(format!(
            "the build script of {} failed: {}",
            unit.package,
            output.errors.join("\n")
        )));
    }
    let mut info = output.to_json();
    info["package"] = unit.package.clone().into();
    info["packageName"] = unit.manifest.name.clone().into();
    info["kind"] = "run".into();
    info["outDir"] = out_dir.to_string_lossy().into_owned().into();
    info["links"] = unit.manifest.links.clone().into();
    info::write(unit, out, &info, &line)
}
