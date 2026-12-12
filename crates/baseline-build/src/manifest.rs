#[cfg(test)]
mod tests;

use std::cmp::Reverse;
use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::path::{Component, Path, PathBuf};

use toml::{Table, Value};

use crate::invalid;

const README_FILES: [&str; 3] = ["README.md", "README.txt", "README"];

const DEPENDENCY_TABLES: [&str; 3] = ["dependencies", "build-dependencies", "build_dependencies"];

fn read_table(path: &Path) -> io::Result<Table> {
    fs::read_to_string(path)?
        .parse()
        .map_err(|error| invalid(format!("{}: {error}", path.display())))
}

fn normalize(path: &Path) -> Vec<Component<'_>> {
    let mut parts = Vec::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                parts.pop();
            }
            other => parts.push(other),
        }
    }
    parts
}

/// `path` relative to `base`, both absolute.
fn relative_to(path: &Path, base: &Path) -> PathBuf {
    let (path, base) = (normalize(path), normalize(base));
    let common = path.iter().zip(&base).take_while(|(a, b)| a == b).count();
    let mut relative = PathBuf::new();
    for _ in common..base.len() {
        relative.push("..");
    }
    for component in &path[common..] {
        relative.push(component);
    }
    relative
}

struct Workspace {
    dir: PathBuf,
    table: Table,
}

impl Workspace {
    /// The workspace a package belongs to: the one its `package.workspace` names, or the nearest
    /// manifest with a `[workspace]` in the package's directory or above it.
    fn find(dir: &Path, package: &Table) -> io::Result<Option<Self>> {
        let candidates: Vec<PathBuf> = match package.get("workspace").and_then(Value::as_str) {
            Some(path) => vec![dir.join(path)],
            None => dir.ancestors().map(Path::to_path_buf).collect(),
        };
        for candidate in candidates {
            let manifest = candidate.join("Cargo.toml");
            if manifest.is_file()
                && let Some(Value::Table(table)) = read_table(&manifest)?.remove("workspace")
            {
                return Ok(Some(Workspace {
                    dir: candidate,
                    table,
                }));
            }
        }
        Ok(None)
    }
}

/// A package's manifest, with what it inherits from its workspace filled in.
pub struct Manifest {
    pub name: String,
    pub version: semver::Version,
    pub edition: String,
    pub links: Option<String>,
    pub has_lib: bool,
    /// The `CARGO_PKG_*` variables that come from the package's metadata.
    pub metadata_env: Vec<(&'static str, String)>,
    /// The features the package declares, including those of optional dependencies.
    pub features: BTreeSet<String>,
    /// The rustc flags of the package's `[lints]`.
    pub lint_flags: Vec<String>,
    pub unused_level: String,
    table: Table,
}

fn inherits(value: &Value) -> bool {
    value.get("workspace").and_then(Value::as_bool) == Some(true)
}

impl Manifest {
    pub fn read(dir: &Path) -> io::Result<Self> {
        let path = dir.join("Cargo.toml");
        let table = read_table(&path)?;
        let package = table
            .get("package")
            .and_then(Value::as_table)
            .ok_or_else(|| invalid(format!("{} has no [package]", path.display())))?;
        let workspace = Workspace::find(dir, package)?;

        let field = |name: &str| -> io::Result<Option<(Value, bool)>> {
            match package.get(name) {
                Some(value) if inherits(value) => workspace
                    .as_ref()
                    .and_then(|workspace| workspace.table.get("package"))
                    .and_then(|package| package.get(name))
                    .map(|value| Some((value.clone(), true)))
                    .ok_or_else(|| {
                        invalid(format!(
                            "{} inherits {name}, but its workspace doesn't set it",
                            path.display()
                        ))
                    }),
                Some(value) => Ok(Some((value.clone(), false))),
                None => Ok(None),
            }
        };
        let string = |name: &str| -> io::Result<Option<String>> {
            Ok(field(name)?.and_then(|(value, _)| value.as_str().map(str::to_owned)))
        };
        let file = |name: &str| -> io::Result<Option<String>> {
            Ok(match field(name)? {
                Some((Value::String(file), true)) => {
                    let root = &workspace.as_ref().expect("inherited from a workspace").dir;
                    Some(
                        relative_to(&root.join(file), dir)
                            .to_string_lossy()
                            .into_owned(),
                    )
                }
                Some((Value::String(file), false)) => Some(file),
                _ => None,
            })
        };

        let name = package
            .get("name")
            .and_then(Value::as_str)
            .ok_or_else(|| invalid(format!("{} has no package name", path.display())))?
            .to_owned();
        let version = string("version")?.unwrap_or_else(|| "0.0.0".to_owned());
        let version = semver::Version::parse(&version)
            .map_err(|error| invalid(format!("{}: version {version}: {error}", path.display())))?;
        let readme = match field("readme")? {
            Some((Value::Boolean(false), _)) => None,
            Some((Value::Boolean(true), _)) => Some("README.md".to_owned()),
            Some(_) => file("readme")?,
            None => README_FILES
                .iter()
                .find(|file| dir.join(file).is_file())
                .map(|file| (*file).to_owned()),
        };
        let authors = match field("authors")? {
            Some((Value::Array(authors), _)) => authors
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join(":"),
            _ => String::new(),
        };
        let metadata_env = vec![
            (
                "CARGO_PKG_DESCRIPTION",
                string("description")?.unwrap_or_default(),
            ),
            (
                "CARGO_PKG_HOMEPAGE",
                string("homepage")?.unwrap_or_default(),
            ),
            (
                "CARGO_PKG_REPOSITORY",
                string("repository")?.unwrap_or_default(),
            ),
            ("CARGO_PKG_LICENSE", string("license")?.unwrap_or_default()),
            (
                "CARGO_PKG_LICENSE_FILE",
                file("license-file")?.unwrap_or_default(),
            ),
            ("CARGO_PKG_AUTHORS", authors),
            (
                "CARGO_PKG_RUST_VERSION",
                string("rust-version")?.unwrap_or_default(),
            ),
            ("CARGO_PKG_README", readme.unwrap_or_default()),
        ];

        let lints = match table.get("lints") {
            Some(lints) if inherits(lints) => Some(
                workspace
                    .as_ref()
                    .and_then(|workspace| workspace.table.get("lints"))
                    .ok_or_else(|| {
                        invalid(format!(
                            "{} inherits lints, but its workspace has none",
                            path.display()
                        ))
                    })?
                    .clone(),
            ),
            lints => lints.cloned(),
        };
        let has_lib = table.contains_key("lib")
            || (package.get("autolib").and_then(Value::as_bool) != Some(false)
                && dir.join("src/lib.rs").is_file());

        Ok(Manifest {
            edition: string("edition")?.unwrap_or_else(|| "2015".to_owned()),
            links: package
                .get("links")
                .and_then(Value::as_str)
                .map(str::to_owned),
            has_lib,
            unused_level: unused_level(lints.as_ref(), string("rust-version")?.as_deref()),
            metadata_env,
            features: features(&table),
            lint_flags: lints
                .as_ref()
                .map(lint_flags)
                .transpose()?
                .unwrap_or_default(),
            name,
            version,
            table,
        })
    }

    pub fn dependency_name(&self, build: bool, package: &str, external: &str) -> Option<String> {
        let names = if build {
            &DEPENDENCY_TABLES[1..]
        } else {
            &DEPENDENCY_TABLES[..1]
        };
        dependency_tables(&self.table)
            .flat_map(|table| {
                names
                    .iter()
                    .filter_map(move |name| table.get(*name)?.as_table())
            })
            .flat_map(|deps| deps.keys())
            .filter(|name| *name == package || name.replace('-', "_") == external)
            .max_by_key(|name| name.replace('-', "_") == external)
            .cloned()
    }

    /// Whether the target of `kind` named `name` is built with the test harness.
    pub fn harness(&self, kind: &str, name: &str) -> bool {
        let target = if kind == "lib" {
            self.table.get("lib")
        } else {
            self.table
                .get(kind)
                .and_then(Value::as_array)
                .and_then(|targets| {
                    targets
                        .iter()
                        .find(|target| target.get("name").and_then(Value::as_str) == Some(name))
                })
        };
        target
            .and_then(|target| target.get("harness"))
            .and_then(Value::as_bool)
            != Some(false)
    }

    /// The names of the binaries the manifest declares with `[[bin]]`.
    pub fn declared_bins(&self) -> Vec<&str> {
        self.table
            .get("bin")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|bin| bin.get("name").and_then(Value::as_str))
            .collect()
    }
}

fn unused_level(lints: Option<&Value>, rust_version: Option<&str>) -> String {
    if let Some(version) = rust_version
        && let Some(minor) = version.strip_prefix("1.").and_then(|v| v.split('.').next())
        && minor.parse::<u64>().is_ok_and(|minor| minor < 79)
    {
        return "allow".to_owned();
    }
    ["unused_dependencies", "style", "default"]
        .into_iter()
        .filter_map(|name| {
            let setting = lints?.get("cargo")?.get(name)?;
            let level = setting
                .as_str()
                .or_else(|| setting.get("level")?.as_str())?;
            let priority = setting
                .get("priority")
                .and_then(Value::as_integer)
                .unwrap_or(0);
            Some((level == "forbid", priority, level))
        })
        .max_by_key(|(forbid, priority, _)| (*forbid, *priority))
        .map_or("warn", |(_, _, level)| level)
        .to_owned()
}

fn dependency_tables(table: &Table) -> impl Iterator<Item = &Table> {
    let targets = table
        .get("target")
        .and_then(Value::as_table)
        .into_iter()
        .flat_map(|targets| targets.values());
    std::iter::once(table).chain(targets.filter_map(Value::as_table))
}

/// The features of a package: those it names, and one for each optional dependency that no
/// feature enables with `dep:`.
fn features(table: &Table) -> BTreeSet<String> {
    let named = table.get("features").and_then(Value::as_table);
    let mut features: BTreeSet<String> = named
        .into_iter()
        .flatten()
        .map(|(name, _)| name.clone())
        .collect();
    let explicit: BTreeSet<&str> = named
        .into_iter()
        .flatten()
        .flat_map(|(_, enables)| enables.as_array().into_iter().flatten())
        .filter_map(|enable| enable.as_str()?.strip_prefix("dep:"))
        .collect();
    for tables in dependency_tables(table) {
        for dependencies in DEPENDENCY_TABLES
            .iter()
            .filter_map(|name| tables.get(*name).and_then(Value::as_table))
        {
            for (name, dependency) in dependencies {
                if dependency.get("optional").and_then(Value::as_bool) == Some(true)
                    && !explicit.contains(name.as_str())
                {
                    features.insert(name.clone());
                }
            }
        }
    }
    features
}

/// The rustc flags for a `[lints]` table, ordered like cargo orders them.
fn lint_flags(lints: &Value) -> io::Result<Vec<String>> {
    let mut flags = Vec::new();
    let mut check_cfgs = Vec::new();
    for (tool, lints) in lints.as_table().into_iter().flatten() {
        if tool == "cargo" {
            continue;
        }
        for (name, config) in lints.as_table().into_iter().flatten() {
            let (level, priority) = match config {
                Value::String(level) => (level.as_str(), 0),
                Value::Table(config) => (
                    config
                        .get("level")
                        .and_then(Value::as_str)
                        .unwrap_or_default(),
                    config
                        .get("priority")
                        .and_then(Value::as_integer)
                        .unwrap_or(0),
                ),
                _ => return Err(invalid(format!("lint {tool}::{name} has no level"))),
            };
            let flag = match level {
                "forbid" => "--forbid",
                "deny" => "--deny",
                "warn" => "--warn",
                "allow" => "--allow",
                other => return Err(invalid(format!("lint {tool}::{name} has level {other}"))),
            };
            let option = if tool == "rust" {
                format!("{flag}={name}")
            } else {
                format!("{flag}={tool}::{name}")
            };
            flags.push((priority, Reverse(name.clone()), option));
            if tool == "rust" && name == "unexpected_cfgs" {
                for check_cfg in config
                    .get("check-cfg")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                {
                    let check_cfg = check_cfg.as_str().ok_or_else(|| {
                        invalid("lints.rust.unexpected_cfgs.check-cfg must be strings".to_owned())
                    })?;
                    check_cfgs.push(check_cfg.to_owned());
                }
            }
        }
    }
    flags.sort();
    let mut flags: Vec<String> = flags.into_iter().map(|(_, _, option)| option).collect();
    for check_cfg in check_cfgs {
        flags.push("--check-cfg".to_owned());
        flags.push(check_cfg);
    }
    Ok(flags)
}
