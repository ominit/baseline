mod cargo;
mod dirs;
mod home;
mod units;
mod vendor;

pub use vendor::vendor_git;

use std::collections::hash_map::Entry;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;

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

const PERF: &str = "perf";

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

fn git_sources(locked: &[Locked]) -> BTreeSet<&str> {
    locked
        .iter()
        .filter_map(|package| package.source.as_deref())
        .filter(|source| source.starts_with("git+"))
        .collect()
}

fn locked_source_ids(metadata: &mut Value, locked: &BTreeSet<&str>) {
    if locked.is_empty() {
        return;
    }
    for package in metadata["packages"].as_array_mut().into_iter().flatten() {
        let Some((source, commit)) = package["source"]
            .as_str()
            .filter(|s| s.starts_with("git+"))
            .and_then(|s| s.rsplit_once('#'))
        else {
            continue;
        };
        let Some((id, _)) = package["id"].as_str().and_then(|s| s.rsplit_once('#')) else {
            continue;
        };
        if source != id {
            let encoded = format!("{id}#{commit}");
            if locked.contains(encoded.as_str()) {
                package["source"] = Value::String(encoded);
            }
        }
    }
}

fn run(command: &mut Command) -> io::Result<Vec<u8>> {
    let output = command.stderr(Stdio::inherit()).output()?;
    if !output.status.success() {
        return Err(io::Error::other(format!("{command:?} failed")));
    }
    Ok(output.stdout)
}

/// Whether cargo may see the environment variable `name`. Cargo reads its settings from `CARGO_*`
/// variables too, and those would change the lock, so only the ones that say where crates come from
/// get through.
fn passes_to_cargo(name: &str) -> bool {
    if matches!(
        name,
        "RUSTFLAGS" | "RUSTC" | "RUSTC_WRAPPER" | "RUSTC_WORKSPACE_WRAPPER"
    ) {
        return false;
    }
    !name.starts_with("CARGO_")
        || name == "CARGO_HOME"
        || [
            "CARGO_HTTP_",
            "CARGO_NET_",
            "CARGO_REGISTRIES_",
            "CARGO_REGISTRY_",
        ]
        .iter()
        .any(|prefix| name.starts_with(prefix))
}

fn cargo_command() -> Command {
    let mut command = Command::new("cargo");
    for (name, _) in std::env::vars_os() {
        if !name.to_str().is_some_and(passes_to_cargo) {
            command.env_remove(name);
        }
    }
    command
}

struct Cargo<'a> {
    root: &'a Path,
    source: CargoSource<'a>,
}

enum CargoSource<'a> {
    Cached(Option<&'a Path>),
    Vendored {
        config: &'a Path,
        scratch: tempfile::TempDir,
    },
}

impl Cargo<'_> {
    fn json(&self, args: &[&str], env: &[(&str, &str)]) -> io::Result<Value> {
        let mut command = cargo_command();
        command
            .current_dir(self.root)
            .envs(env.iter().copied())
            .args(args)
            .arg("--locked");
        match &self.source {
            CargoSource::Cached(None) => {}
            CargoSource::Cached(Some(home)) => {
                command.env("CARGO_HOME", home);
            }
            CargoSource::Vendored { config, scratch } => {
                command
                    .env("CARGO_HOME", scratch.path())
                    .env("CARGO_TARGET_DIR", scratch.path())
                    .arg("--offline")
                    .arg("--config")
                    .arg(config);
            }
        }
        let stdout = run(&mut command)?;
        serde_json::from_slice(&stdout).map_err(|error| invalid(format!("{command:?}: {error}")))
    }
}

fn host(root: &Path) -> io::Result<String> {
    let stdout = run(cargo_command().current_dir(root).arg("-vV"))?;
    String::from_utf8_lossy(&stdout)
        .lines()
        .find_map(|line| line.strip_prefix("host: "))
        .map(str::to_owned)
        .ok_or_else(|| invalid("cargo -vV printed no host".to_owned()))
}

/// The unit graph of a cargo command. The graph is unstable, so it takes `RUSTC_BOOTSTRAP`, which
/// builds that read it would see as a nightly compiler. Nothing is built here.
fn unit_graph(cargo: &Cargo, args: &[&str]) -> io::Result<Value> {
    let args: Vec<&str> = args
        .iter()
        .copied()
        .chain(["--unit-graph", "-Z", "unstable-options"])
        .collect();
    cargo.json(&args, &[("RUSTC_BOOTSTRAP", "1")])
}

fn prefetch_git(url: &str, commit: &str) -> io::Result<String> {
    let stdout = run(Command::new("nix-prefetch-git").args([
        "--url",
        url,
        "--fetch-submodules",
        "--rev",
        commit,
        "--quiet",
    ]))?;
    let info: Value = serde_json::from_slice(&stdout)
        .map_err(|error| invalid(format!("nix-prefetch-git: {error}")))?;
    info["sha256"].as_str().map(str::to_owned).ok_or_else(|| {
        invalid(format!(
            "nix-prefetch-git printed no sha256 for {url}#{commit}"
        ))
    })
}

fn update_git(
    data: &mut Value,
    locked: &[Locked],
    existing: Option<&str>,
    mut prefetch: impl FnMut(&str, &str) -> io::Result<String>,
) -> io::Result<()> {
    let sources = git_sources(locked);
    let previous = existing
        .filter(|_| !sources.is_empty())
        .and_then(|text| serde_json::from_str::<Value>(text).ok())
        .unwrap_or_default();
    let mut git = Map::new();
    for source in sources {
        let checkout = cargo::git_checkout(source)
            .ok_or_else(|| invalid(format!("no commit in git source {source}")))?;
        let rev_differs = matches!(checkout.query, Some(("rev", rev)) if rev != checkout.commit);
        if rev_differs {
            data["gitPinned"] = true.into();
        }
        let hash = match previous["git"][source].as_str() {
            Some(hash) if !rev_differs || previous["gitPinned"] == true => hash.to_owned(),
            _ => prefetch(checkout.url, checkout.commit)?,
        };
        git.insert(source.to_owned(), Value::String(hash));
    }
    data["git"] = git.into();
    Ok(())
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

fn perf_graph(cargo: &Cargo, metadata: &Value, perf: &[String]) -> io::Result<Option<Value>> {
    let array = |name: &str| metadata[name].as_array().into_iter().flatten();
    let members: Vec<&str> = array("packages")
        .filter(|package| {
            perf.iter().any(|name| package["name"] == name.as_str())
                && array("workspace_members").any(|member| *member == package["id"])
        })
        .filter_map(|package| package["id"].as_str())
        .collect();
    if members.is_empty() {
        return Ok(None);
    }
    let args: Vec<&str> = ["test", "--release", "--no-run"]
        .into_iter()
        .chain(members.into_iter().flat_map(|member| ["--package", member]))
        .collect();
    unit_graph(cargo, &args).map(Some)
}

fn feature_graph(cargo: &Cargo, metadata: &Value, set: &str) -> io::Result<Value> {
    let (name, features) = set
        .split_once(':')
        .ok_or_else(|| invalid(format!("expected CRATE:FEATURE,..., got {set}")))?;
    let array = |name: &str| metadata[name].as_array().into_iter().flatten();
    let package = array("packages")
        .find(|package| {
            package["name"] == name
                && array("workspace_members").any(|member| *member == package["id"])
        })
        .ok_or_else(|| invalid(format!("no workspace member {name}")))?;
    for feature in features.split(',') {
        if package["features"].get(feature).is_none() {
            return Err(invalid(format!("{name} has no feature {feature:?}")));
        }
    }
    unit_graph(
        cargo,
        &[
            "test",
            "--no-run",
            "--package",
            package["id"].as_str().unwrap_or_default(),
            "--features",
            features,
        ],
    )
}

pub enum Graphs<'a> {
    Workspace {
        perf: &'a [String],
        features: &'a [String],
    },
    Features(&'a [String]),
}

pub fn plan(root: &Path, sources: Option<&Sources>, selection: Graphs<'_>) -> io::Result<Value> {
    let git = sources
        .into_iter()
        .flat_map(|s| s.checkouts.keys().map(String::as_str))
        .collect();
    plan_with_git(root, sources, selection, &git)
}

fn plan_with_git(
    root: &Path,
    sources: Option<&Sources>,
    selection: Graphs<'_>,
    git: &BTreeSet<&str>,
) -> io::Result<Value> {
    let host = host(root)?;
    if host != HOST {
        return Err(invalid(format!(
            "baseline plans builds for {HOST}, which cannot be worked out on {host}"
        )));
    }
    let home = if sources.is_none() {
        home::isolated()?
    } else {
        None
    };
    let worker = || -> io::Result<Cargo<'_>> {
        let source = match sources {
            Some(sources) => CargoSource::Vendored {
                config: &sources.config,
                scratch: tempfile::tempdir()?,
            },
            None => CargoSource::Cached(home.as_ref().map(tempfile::TempDir::path)),
        };
        Ok(Cargo { root, source })
    };
    let cargo = &worker()?;
    let metadata = || {
        cargo.json(
            &["metadata", "--format-version", "1", "--all-features"],
            &[],
        )
    };
    let mut graphs = Vec::new();
    let (mut metadata, features) = match selection {
        Graphs::Workspace { perf, features } => {
            let metadata = thread::scope(|scope| -> io::Result<Value> {
                let jobs = GRAPHS
                    .map(|(name, args)| (name, scope.spawn(move || unit_graph(&worker()?, args))));
                let metadata = metadata()?;
                for (name, job) in jobs {
                    graphs.push((name, job.join().expect("no panic")?));
                }
                Ok(metadata)
            })?;
            if let Some(graph) = perf_graph(cargo, &metadata, perf)? {
                graphs.push((PERF, graph));
            }
            (metadata, features)
        }
        Graphs::Features(features) => (metadata()?, features),
    };
    for set in features {
        graphs.push((set.as_str(), feature_graph(cargo, &metadata, set)?));
    }
    locked_source_ids(&mut metadata, git);
    let unit_packages = unit_packages(&metadata, &graphs)?;
    let mut dirs = Map::new();
    let mut checkouts = HashMap::new();
    for (unit_package, package) in unit_packages.values() {
        let checkout = match (sources, package["source"].as_str()) {
            (Some(sources), Some(source)) if source.starts_with("git+") => {
                Some(&*match checkouts.entry(source) {
                    Entry::Occupied(entry) => entry.into_mut(),
                    Entry::Vacant(entry) => {
                        entry.insert(dirs::Checkout::read(sources.checkout(source)?)?)
                    }
                })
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
    for (name, graph) in &graphs {
        data.insert(
            (*name).to_owned(),
            units::graph(graph, &unit_packages, &mut profiles)?,
        );
    }

    data.insert("dirs".to_owned(), dirs.into());
    data.insert("profiles".to_owned(), profiles.into());
    Ok(data.into())
}

/// Writes baseline.lock next to Cargo.lock, with the git sources, where packages that aren't from
/// a registry live, and the units of each of `GRAPHS`.
pub fn update(
    root: &Path,
    sources: Option<&Sources>,
    perf: &[String],
    feature_sets: &[String],
    snapshot: Option<(&Path, &Path)>,
) -> io::Result<Outcome> {
    let workspace = snapshot.map_or(root, |(workspace, _)| workspace);
    let locked = cargo::read(&fs::read_to_string(workspace.join("Cargo.lock"))?)?;
    let path = root.join(FILE);
    let existing = match fs::read_to_string(&path) {
        Ok(text) => Some(text),
        Err(error) if error.kind() == io::ErrorKind::NotFound => None,
        Err(error) => return Err(error),
    };

    let mut data = plan_with_git(
        workspace,
        sources,
        Graphs::Workspace {
            perf,
            features: feature_sets,
        },
        &git_sources(&locked),
    )?;
    if let Some((_, inputs)) = snapshot {
        data["inputs"] = serde_json::from_slice(&fs::read(inputs)?)?;
    }
    update_git(&mut data, &locked, existing.as_deref(), prefetch_git)?;
    let text = render(&data);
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
            let levels = if value.get("units").is_some() && value.get("roots").is_some() {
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
