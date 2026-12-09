mod cargo;
mod package;

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use serde_json::{Map, Value, json};

use self::cargo::Locked;

pub const FILE: &str = "baseline.lock";

#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    Unchanged,
    Written,
    Removed,
}

/// Crate sources that Nix fetched, for running without the network: a cargo config that points
/// at vendored crates, and the checkout of each git source.
pub struct Sources {
    config: PathBuf,
    checkouts: BTreeMap<String, PathBuf>,
}

impl Sources {
    pub fn read(dir: &Path) -> io::Result<Self> {
        let checkouts = serde_json::from_str(&fs::read_to_string(dir.join("git.json"))?)
            .map_err(|error| invalid(format!("{}: {error}", dir.join("git.json").display())))?;
        Ok(Self {
            config: dir.join("config.toml"),
            checkouts,
        })
    }

    fn checkout(&self, source: &str) -> io::Result<&Path> {
        self.checkouts
            .get(source)
            .map(PathBuf::as_path)
            .ok_or_else(|| invalid(format!("no checkout of {source}")))
    }
}

fn invalid(message: String) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

/// The key of each package that doesn't come from the workspace: its name and version, and also
/// its source when another package has the same name and version.
fn keys(external: &[&Locked]) -> BTreeMap<String, usize> {
    let mut counts: HashMap<(&str, &str), usize> = HashMap::new();
    for package in external {
        *counts.entry((&package.name, &package.version)).or_default() += 1;
    }
    external
        .iter()
        .enumerate()
        .map(|(index, package)| {
            let key = if counts[&(package.name.as_str(), package.version.as_str())] > 1 {
                format!(
                    "{} {} ({})",
                    package.name,
                    package.version,
                    package.source.as_deref().unwrap_or_default()
                )
            } else {
                format!("{} {}", package.name, package.version)
            };
            (key, index)
        })
        .collect()
}

fn git_sources<'a>(external: &[&'a Locked]) -> BTreeSet<&'a str> {
    external
        .iter()
        .filter_map(|package| package.source.as_deref())
        .filter(|source| source.starts_with("git+"))
        .collect()
}

fn run(command: &mut Command) -> io::Result<Vec<u8>> {
    let output = command.stderr(Stdio::inherit()).output()?;
    if !output.status.success() {
        return Err(io::Error::other(format!("{command:?} failed")));
    }
    Ok(output.stdout)
}

fn cargo_metadata(root: &Path, sources: Option<&Sources>) -> io::Result<Value> {
    let mut command = Command::new("cargo");
    command
        .args([
            "metadata",
            "--format-version",
            "1",
            "--locked",
            "--all-features",
        ])
        .arg("--manifest-path")
        .arg(root.join("Cargo.toml"));
    if let Some(sources) = sources {
        command
            .arg("--offline")
            .arg("--config")
            .arg(&sources.config);
    }
    let stdout = run(&mut command)?;
    serde_json::from_slice(&stdout).map_err(|error| invalid(format!("cargo metadata: {error}")))
}

fn prefetch_git(source: &str) -> io::Result<String> {
    let (url, rev) = cargo::git_checkout(source)
        .ok_or_else(|| invalid(format!("no revision in git source {source}")))?;
    let stdout = run(Command::new("nix-prefetch-git").args([
        "--url",
        &url,
        "--fetch-submodules",
        "--rev",
        &rev,
        "--quiet",
    ]))?;
    let info: Value = serde_json::from_slice(&stdout)
        .map_err(|error| invalid(format!("nix-prefetch-git: {error}")))?;
    info["sha256"]
        .as_str()
        .map(str::to_owned)
        .ok_or_else(|| invalid(format!("nix-prefetch-git printed no sha256 for {source}")))
}

fn build(
    locked: &[Locked],
    external: &[&Locked],
    metadata: &Value,
    previous_git: &Map<String, Value>,
    sources: Option<&Sources>,
) -> io::Result<Value> {
    let mut by_identity = HashMap::new();
    for package in metadata["packages"].as_array().into_iter().flatten() {
        if let (Some(name), Some(version), Some(source)) = (
            package["name"].as_str(),
            package["version"].as_str(),
            package["source"].as_str(),
        ) {
            by_identity.insert((name, version, source), package);
        }
    }

    let mut packages = Map::new();
    for (key, index) in keys(external) {
        let entry = external[index];
        let source = entry.source.as_deref().unwrap_or_default();
        let package = by_identity
            .get(&(entry.name.as_str(), entry.version.as_str(), source))
            .ok_or_else(|| invalid(format!("cargo metadata has no package {key}")))?;
        let dependencies = cargo::resolve(locked, entry, package)?;
        let checkout = match sources {
            Some(sources) if source.starts_with("git+") => Some(sources.checkout(source)?),
            _ => None,
        };
        packages.insert(
            key,
            package::entry(package, source, dependencies, checkout)?,
        );
    }

    let mut git = Map::new();
    for source in git_sources(external) {
        let hash = match previous_git.get(source).and_then(Value::as_str) {
            Some(hash) => hash.to_owned(),
            None => prefetch_git(source)?,
        };
        git.insert(source.to_owned(), Value::String(hash));
    }

    Ok(json!({"git": git, "packages": packages}))
}

/// Writes baseline.lock next to Cargo.lock, with what evaluation needs to know about every
/// package that doesn't come from the workspace. The hash of a git source already in the file is
/// kept, so only a new git source is fetched.
pub fn update(root: &Path, sources: Option<&Sources>) -> io::Result<Outcome> {
    let locked = cargo::read(&fs::read_to_string(root.join("Cargo.lock"))?)?;
    let external: Vec<&Locked> = locked
        .iter()
        .filter(|package| package.source.is_some())
        .collect();
    let path = root.join(FILE);
    let existing = match fs::read_to_string(&path) {
        Ok(text) => Some(text),
        Err(error) if error.kind() == io::ErrorKind::NotFound => None,
        Err(error) => return Err(error),
    };

    if external.is_empty() {
        if existing.is_some() {
            fs::remove_file(&path)?;
            return Ok(Outcome::Removed);
        }
        return Ok(Outcome::Unchanged);
    }

    let metadata = cargo_metadata(root, sources)?;
    let previous_git = existing
        .as_deref()
        .and_then(|text| serde_json::from_str::<Value>(text).ok())
        .and_then(|existing| existing["git"].as_object().cloned())
        .unwrap_or_default();
    let text = render(&build(
        &locked,
        &external,
        &metadata,
        &previous_git,
        sources,
    )?);
    if existing.as_deref() == Some(text.as_str()) {
        return Ok(Outcome::Unchanged);
    }
    fs::write(&path, text)?;
    Ok(Outcome::Written)
}

/// The data as JSON with one line for each git source and package, so a change to one package is
/// a change to one line.
fn render(data: &Value) -> String {
    let section = |name: &str| {
        let entries: Vec<String> = data[name]
            .as_object()
            .into_iter()
            .flatten()
            .map(|(key, value)| format!("    {}: {value}", Value::String(key.clone())))
            .collect();
        if entries.is_empty() {
            format!("  \"{name}\": {{}}")
        } else {
            format!("  \"{name}\": {{\n{}\n  }}", entries.join(",\n"))
        }
    };
    format!("{{\n{},\n{}\n}}\n", section("git"), section("packages"))
}

#[cfg(test)]
mod tests;
