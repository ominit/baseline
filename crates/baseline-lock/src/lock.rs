mod cargo;
mod dirs;
mod package;
mod units;

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use serde_json::{Map, Value};

use self::cargo::Locked;

pub const FILE: &str = "baseline.lock";

#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    Unchanged,
    Written,
}

const HOST: &str = "x86_64-unknown-linux-gnu";

/// The cargo commands whose unit graphs the file records, by the name of their section.
const GRAPHS: [(&str, &[&str]); 2] = [
    ("release", &["build", "--release", "--workspace"]),
    ("test", &["test", "--workspace", "--no-run"]),
];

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
            config: dir.canonicalize()?.join("config.toml"),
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

/// A 32-bit FNV-1a hash.
fn hash(text: &str) -> u32 {
    text.bytes().fold(0x811c_9dc5, |hash, byte| {
        (hash ^ u32::from(byte)).wrapping_mul(0x0100_0193)
    })
}

/// The key of `value` in `section`, adding it if it's new. The key is `prefix` and a hash of the
/// value, so it stays the same while the value does.
fn intern(section: &mut Map<String, Value>, prefix: &str, value: Value) -> io::Result<String> {
    let key = format!("{prefix}-{:08x}", hash(&value.to_string()));
    match section.get(&key) {
        Some(existing) if *existing != value => {
            Err(invalid(format!("two values have the key {key}")))
        }
        Some(_) => Ok(key),
        None => {
            section.insert(key.clone(), value);
            Ok(key)
        }
    }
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

/// Runs cargo in `root` and parses what it prints as JSON. With `sources`, cargo runs without the
/// network.
fn cargo_json(
    root: &Path,
    sources: Option<&Sources>,
    args: &[&str],
    env: &[(&str, &str)],
) -> io::Result<Value> {
    let mut command = Command::new("cargo");
    command
        .current_dir(root)
        .envs(env.iter().copied())
        .args(args)
        .arg("--locked");
    if let Some(sources) = sources {
        command
            .arg("--offline")
            .arg("--config")
            .arg(&sources.config);
    }
    let stdout = run(&mut command)?;
    serde_json::from_slice(&stdout).map_err(|error| invalid(format!("{command:?}: {error}")))
}

fn host(root: &Path) -> io::Result<String> {
    let stdout = run(Command::new("cargo").current_dir(root).arg("-vV"))?;
    String::from_utf8_lossy(&stdout)
        .lines()
        .find_map(|line| line.strip_prefix("host: "))
        .map(str::to_owned)
        .ok_or_else(|| invalid("cargo -vV printed no host".to_owned()))
}

/// The unit graph of a cargo command. The graph is unstable, so it takes `RUSTC_BOOTSTRAP`, which
/// builds that read it would see as a nightly compiler. Nothing is built here.
fn unit_graph(root: &Path, sources: Option<&Sources>, args: &[&str]) -> io::Result<Value> {
    let args: Vec<&str> = args
        .iter()
        .copied()
        .chain(["--unit-graph", "-Z", "unstable-options"])
        .collect();
    cargo_json(root, sources, &args, &[("RUSTC_BOOTSTRAP", "1")])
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

/// The key of each of cargo metadata's packages: the name of a path package, and the name and
/// version of any other. When another package has the same key, it's the name and version after
/// the source, or after `path` for a path package.
fn package_keys(packages: &[Value]) -> Vec<String> {
    let name = |package: &Value| package["name"].as_str().unwrap_or_default().to_owned();
    let version = |package: &Value| {
        format!(
            "{}@{}",
            name(package),
            package["version"].as_str().unwrap_or_default()
        )
    };
    let short = |package: &Value| {
        if package["source"].is_string() {
            version(package)
        } else {
            name(package)
        }
    };
    let mut counts: HashMap<String, usize> = HashMap::new();
    for package in packages {
        *counts.entry(short(package)).or_default() += 1;
    }
    packages
        .iter()
        .map(|package| {
            let key = short(package);
            if counts[&key] > 1 {
                let source = package["source"].as_str().unwrap_or("path");
                format!("{source}#{}", version(package))
            } else {
                key
            }
        })
        .collect()
}

/// The packages that units of `graphs` are compiled from, by their id: their key in the file, and
/// cargo metadata's entry for them.
fn unit_packages<'a>(
    metadata: &'a Value,
    graphs: &[(&str, Value)],
) -> io::Result<BTreeMap<String, (units::Package, &'a Value)>> {
    let used: BTreeSet<&str> = graphs
        .iter()
        .flat_map(|(_, graph)| graph["units"].as_array().into_iter().flatten())
        .filter_map(|unit| unit["pkg_id"].as_str())
        .collect();
    let packages = metadata["packages"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default();
    packages
        .iter()
        .zip(package_keys(packages))
        .filter(|(package, _)| package["id"].as_str().is_some_and(|id| used.contains(id)))
        .map(|(package, key)| {
            let manifest = Path::new(package["manifest_path"].as_str().unwrap_or_default());
            let dir = manifest
                .parent()
                .ok_or_else(|| invalid(format!("{} has no directory", manifest.display())))?
                .canonicalize()?;
            let id = package["id"].as_str().unwrap_or_default().to_owned();
            let unit_package = units::Package {
                key,
                name: package["name"].as_str().unwrap_or_default().to_owned(),
                edition: package["edition"].as_str().unwrap_or_default().to_owned(),
                dir,
            };
            Ok((id, (unit_package, package)))
        })
        .collect()
}

fn build(
    root: &Path,
    locked: &[Locked],
    external: &[&Locked],
    metadata: &Value,
    graphs: &[(&str, Value)],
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

    let unit_packages = unit_packages(metadata, graphs)?;
    let mut dirs = Map::new();
    for (unit_package, package) in unit_packages.values() {
        let checkout = match (sources, package["source"].as_str()) {
            (Some(sources), Some(source)) if source.starts_with("git+") => {
                Some(sources.checkout(source)?)
            }
            _ => None,
        };
        if let Some(dir) = dirs::dir(package, &unit_package.dir, root, checkout)? {
            dirs.insert(unit_package.key.clone(), dir.into());
        }
    }

    let unit_packages: HashMap<String, units::Package> = unit_packages
        .into_iter()
        .map(|(id, (unit_package, _))| (id, unit_package))
        .collect();
    let mut profiles = Map::new();
    let mut data = Map::new();
    for (name, graph) in graphs {
        data.insert(
            (*name).to_owned(),
            units::graph(graph, &unit_packages, &mut profiles)?,
        );
    }
    data.insert("git".to_owned(), git.into());
    data.insert("packages".to_owned(), packages.into());
    data.insert("dirs".to_owned(), dirs.into());
    data.insert("profiles".to_owned(), profiles.into());
    Ok(data.into())
}

/// Writes baseline.lock next to Cargo.lock, with what evaluation needs to know about every
/// package and about the units of each of `GRAPHS`. The hash of a git source already in the file
/// is kept, so only a new git source is fetched.
pub fn update(root: &Path, sources: Option<&Sources>) -> io::Result<Outcome> {
    let root = root.canonicalize()?;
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

    let host = host(&root)?;
    if host != HOST {
        return Err(invalid(format!(
            "baseline.lock records the builds of {HOST}, which can't be worked out on {host}"
        )));
    }
    let metadata = cargo_json(
        &root,
        sources,
        &["metadata", "--format-version", "1", "--all-features"],
        &[],
    )?;
    let graphs = GRAPHS
        .iter()
        .map(|(name, args)| Ok((*name, unit_graph(&root, sources, args)?)))
        .collect::<io::Result<Vec<_>>>()?;
    let previous_git = existing
        .as_deref()
        .and_then(|text| serde_json::from_str::<Value>(text).ok())
        .and_then(|existing| existing["git"].as_object().cloned())
        .unwrap_or_default();
    let text = render(&build(
        &root,
        &locked,
        &external,
        &metadata,
        &graphs,
        &previous_git,
        sources,
    )?);
    if existing.as_deref() == Some(text.as_str()) {
        return Ok(Outcome::Unchanged);
    }
    fs::write(&path, text)?;
    Ok(Outcome::Written)
}

/// JSON with an object expanded to one line for each entry as deep as `levels`, and everything
/// deeper on the line of its entry.
fn expand(value: &Value, levels: usize, indent: usize) -> String {
    match value.as_object() {
        Some(map) if levels > 0 && !map.is_empty() => {
            let pad = "  ".repeat(indent + 1);
            let entries: Vec<String> = map
                .iter()
                .map(|(key, value)| {
                    format!(
                        "{pad}{}: {}",
                        Value::String(key.clone()),
                        expand(value, levels - 1, indent + 1)
                    )
                })
                .collect();
            format!("{{\n{}\n{}}}", entries.join(",\n"), "  ".repeat(indent))
        }
        _ => value.to_string(),
    }
}

/// The data as JSON with one line for each git source, package, profile and unit, so a change to
/// one of them is a change to one line.
fn render(data: &Value) -> String {
    let sections: Vec<String> = data
        .as_object()
        .into_iter()
        .flatten()
        .map(|(name, value)| {
            let levels = if GRAPHS.iter().any(|(graph, _)| graph == name) {
                2
            } else {
                1
            };
            format!(
                "  {}: {}",
                Value::String(name.clone()),
                expand(value, levels, 1)
            )
        })
        .collect();
    format!("{{\n{}\n}}\n", sections.join(",\n"))
}

#[cfg(test)]
mod tests;
