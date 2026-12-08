use std::io;

use semver::{BuildMetadata, Prerelease, Version, VersionReq};
use serde_json::{Map, Value};
use toml::Table;

use super::invalid;

#[derive(Debug, PartialEq, Eq)]
pub struct Locked {
    pub name: String,
    pub version: String,
    pub source: Option<String>,
    pub dependencies: Vec<String>,
}

pub fn read(text: &str) -> io::Result<Vec<Locked>> {
    let lock: Table = text
        .parse()
        .map_err(|error| invalid(format!("Cargo.lock: {error}")))?;
    fn field<'a>(package: &'a Table, key: &str) -> Option<&'a str> {
        package.get(key).and_then(|value| value.as_str())
    }
    lock.get("package")
        .and_then(|packages| packages.as_array())
        .into_iter()
        .flatten()
        .map(|package| {
            let package = package
                .as_table()
                .ok_or_else(|| invalid("Cargo.lock: a package isn't a table".to_owned()))?;
            let (Some(name), Some(version)) = (field(package, "name"), field(package, "version"))
            else {
                return Err(invalid(
                    "Cargo.lock: a package has no name or version".to_owned(),
                ));
            };
            Ok(Locked {
                name: name.to_owned(),
                version: version.to_owned(),
                source: field(package, "source").map(str::to_owned),
                dependencies: package
                    .get("dependencies")
                    .and_then(|dependencies| dependencies.as_array())
                    .into_iter()
                    .flatten()
                    .filter_map(|dependency| dependency.as_str())
                    .map(str::to_owned)
                    .collect(),
            })
        })
        .collect()
}

/// The packages a Cargo.lock entry depends on. Each dependency is the name of a package, adding its
/// version and then its source in parentheses when the name alone is ambiguous.
fn dependencies<'a>(locked: &'a [Locked], package: &Locked) -> io::Result<Vec<&'a Locked>> {
    package
        .dependencies
        .iter()
        .map(|dependency| {
            let mut parts = dependency.splitn(3, ' ');
            let name = parts.next().unwrap_or_default();
            let version = parts.next();
            let source = parts
                .next()
                .map(|source| source.trim_start_matches('(').trim_end_matches(')'));
            let mut found = locked.iter().filter(|candidate| {
                candidate.name == name
                    && version.is_none_or(|version| candidate.version == version)
                    && source.is_none_or(|source| candidate.source.as_deref() == Some(source))
            });
            match (found.next(), found.next()) {
                (Some(found), None) => Ok(found),
                _ => Err(invalid(format!(
                    "Cargo.lock: {} {} depends on {dependency}, which doesn't name one package",
                    package.name, package.version
                ))),
            }
        })
        .collect()
}

fn normalized(name: &str) -> String {
    name.replace('-', "_")
}

/// Whether a dependency's source names the package's source: the same location, and every query
/// parameter of the dependency with the same value.
fn sources_match(dependency: Option<&str>, package: Option<&str>) -> bool {
    let (Some(dependency), Some(package)) = (dependency, package) else {
        return dependency.is_none() && package.is_none();
    };
    let split = |source: &str| -> (String, Vec<String>) {
        let source = source.split('#').next().unwrap_or_default();
        let (location, query) = source.split_once('?').unwrap_or((source, ""));
        let pairs = query
            .split('&')
            .filter(|pair| !pair.is_empty())
            .map(str::to_owned)
            .collect();
        (location.to_owned(), pairs)
    };
    let (dependency_location, dependency_query) = split(dependency);
    let (package_location, package_query) = split(package);
    dependency_location == package_location
        && dependency_query
            .iter()
            .all(|pair| package_query.contains(pair))
}

/// The packages from Cargo.lock that the dependencies in cargo metadata's manifest of `package`
/// resolve to, as crate2nix resolves them. Dependencies that resolve to no locked package, like the
/// dev-dependencies of a package outside the workspace, are left out.
pub fn resolve(locked: &[Locked], package: &Locked, manifest: &Value) -> io::Result<Vec<Value>> {
    let candidates = dependencies(locked, package)?;
    let mut resolved = Vec::new();
    for dependency in manifest["dependencies"].as_array().into_iter().flatten() {
        let name = dependency["name"].as_str().unwrap_or_default();
        let req = VersionReq::parse(dependency["req"].as_str().unwrap_or("*"))
            .map_err(|error| invalid(format!("{name}: {error}")))?;
        let named: Vec<(&Locked, Version)> = candidates
            .iter()
            .filter(|candidate| normalized(&candidate.name) == normalized(name))
            .filter_map(|candidate| Some((*candidate, Version::parse(&candidate.version).ok()?)))
            .collect();
        let mut matches: Vec<&(&Locked, Version)> = named
            .iter()
            .filter(|(_, version)| req.matches(version))
            .collect();
        if matches.is_empty() {
            matches = named
                .iter()
                .filter(|(_, version)| {
                    let mut version = version.clone();
                    version.pre = Prerelease::EMPTY;
                    version.build = BuildMetadata::EMPTY;
                    req.matches(&version)
                })
                .collect();
        }
        if matches.len() > 1 {
            matches.retain(|(candidate, _)| {
                sources_match(dependency["source"].as_str(), candidate.source.as_deref())
            });
        }
        let found = match matches.as_slice() {
            [] => continue,
            [(found, _)] => *found,
            _ => {
                return Err(invalid(format!(
                    "{} {}: {name} matches more than one locked package",
                    package.name, package.version
                )));
            }
        };
        resolved.push(entry(locked, dependency, found));
    }
    Ok(resolved)
}

fn entry(locked: &[Locked], dependency: &Value, found: &Locked) -> Value {
    let mut entry = Map::new();
    entry.insert("name".to_owned(), dependency["name"].clone());
    if let Some(rename) = dependency["rename"].as_str() {
        entry.insert("rename".to_owned(), rename.into());
    }
    if let Some(kind) = dependency["kind"].as_str() {
        entry.insert("kind".to_owned(), kind.into());
    }
    if let Some(target) = dependency["target"].as_str() {
        entry.insert("target".to_owned(), target.into());
    }
    if dependency["optional"] == true {
        entry.insert("optional".to_owned(), true.into());
    }
    if dependency["uses_default_features"] == false {
        entry.insert("defaultFeatures".to_owned(), false.into());
    }
    if dependency["features"]
        .as_array()
        .is_some_and(|features| !features.is_empty())
    {
        entry.insert("features".to_owned(), dependency["features"].clone());
    }
    entry.insert("version".to_owned(), found.version.as_str().into());
    let same_version = locked
        .iter()
        .filter(|other| other.name == found.name && other.version == found.version)
        .count();
    if same_version > 1
        && let Some(source) = &found.source
    {
        entry.insert("source".to_owned(), source.as_str().into());
    }
    Value::Object(entry)
}

/// The URL and revision crate2nix fetches a git source from: the `rev` query parameter if there is
/// one, else the commit after `#`.
pub fn git_checkout(source: &str) -> Option<(String, String)> {
    let source = source.strip_prefix("git+")?;
    let (source, commit) = source.split_once('#').unwrap_or((source, ""));
    let (url, query) = source.split_once('?').unwrap_or((source, ""));
    let rev = query
        .split('&')
        .find_map(|pair| pair.strip_prefix("rev="))
        .unwrap_or(commit);
    (!rev.is_empty()).then(|| (url.to_owned(), rev.to_owned()))
}
