mod cargo;
mod package;

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs;
use std::io;
use std::path::Path;
use std::process::{Command, Stdio};

use serde_json::{Map, Value, json};

use self::cargo::Locked;

pub const FILE: &str = "baseline.lock";
const FORMAT: u64 = 1;

#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    Current,
    Written,
    Removed,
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

fn is_current(existing: &Value, external: &[&Locked]) -> bool {
    let (Some(packages), Some(git)) = (
        existing["packages"].as_object(),
        existing["git"].as_object(),
    ) else {
        return false;
    };
    let keys = keys(external);
    existing["format"] == FORMAT
        && packages.len() == keys.len()
        && keys.iter().all(|(key, &index)| {
            packages.get(key).is_some_and(|entry| {
                let source = external[index].source.as_deref();
                entry["source"].as_str() == source
                    && (!source.is_some_and(|source| source.starts_with("git+"))
                        || entry["dir"].is_string())
            })
        })
        && git_sources(external)
            .iter()
            .all(|source| git.contains_key(*source))
}

fn run(command: &mut Command) -> io::Result<Vec<u8>> {
    let output = command.stderr(Stdio::inherit()).output()?;
    if !output.status.success() {
        return Err(io::Error::other(format!("{command:?} failed")));
    }
    Ok(output.stdout)
}

fn cargo_metadata(root: &Path) -> io::Result<Value> {
    let stdout = run(Command::new("cargo")
        .args([
            "metadata",
            "--format-version",
            "1",
            "--locked",
            "--all-features",
        ])
        .arg("--manifest-path")
        .arg(root.join("Cargo.toml")))?;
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
        packages.insert(key, package::entry(package, source, dependencies)?);
    }

    let mut git = Map::new();
    for source in git_sources(external) {
        let hash = match previous_git.get(source).and_then(Value::as_str) {
            Some(hash) => hash.to_owned(),
            None => prefetch_git(source)?,
        };
        git.insert(source.to_owned(), Value::String(hash));
    }

    Ok(json!({"format": FORMAT, "git": git, "packages": packages}))
}

/// Writes baseline.lock next to Cargo.lock, with what evaluation needs to know about every
/// package that doesn't come from the workspace. Does nothing when the file already lists the
/// packages in Cargo.lock, so it only needs cargo and the network when they change.
pub fn update(root: &Path) -> io::Result<Outcome> {
    let locked = cargo::read(&fs::read_to_string(root.join("Cargo.lock"))?)?;
    let external: Vec<&Locked> = locked
        .iter()
        .filter(|package| package.source.is_some())
        .collect();
    let path = root.join(FILE);
    let existing: Option<Value> = match fs::read_to_string(&path) {
        Ok(text) => serde_json::from_str(&text).ok(),
        Err(error) if error.kind() == io::ErrorKind::NotFound => None,
        Err(error) => return Err(error),
    };

    if external.is_empty() {
        if path.exists() {
            fs::remove_file(&path)?;
            return Ok(Outcome::Removed);
        }
        return Ok(Outcome::Current);
    }
    if existing
        .as_ref()
        .is_some_and(|existing| is_current(existing, &external))
    {
        return Ok(Outcome::Current);
    }

    let metadata = cargo_metadata(root)?;
    let empty = Map::new();
    let previous_git = existing
        .as_ref()
        .and_then(|existing| existing["git"].as_object())
        .unwrap_or(&empty);
    let data = build(&locked, &external, &metadata, previous_git)?;
    fs::write(&path, render(&data))?;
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
    format!(
        "{{\n  \"format\": {},\n{},\n{}\n}}\n",
        data["format"],
        section("git"),
        section("packages")
    )
}

#[cfg(test)]
mod tests;
