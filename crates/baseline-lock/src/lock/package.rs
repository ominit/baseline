use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde_json::{Map, Value};

use super::invalid;

pub const LIB_KINDS: [&str; 6] = ["lib", "cdylib", "dylib", "rlib", "staticlib", "proc-macro"];

fn kinds(target: &Value) -> impl Iterator<Item = &str> {
    target["kind"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
}

fn has_kind(target: &Value, kind: &str) -> bool {
    kinds(target).any(|found| found == kind)
}

/// The path of a target's source relative to the directory of its package.
pub fn relative(target: &Value, dir: &Path) -> io::Result<String> {
    let path = Path::new(target["src_path"].as_str().unwrap_or_default()).canonicalize()?;
    path.strip_prefix(dir)
        .map(|path| path.to_string_lossy().into_owned())
        .map_err(|_| {
            invalid(format!(
                "{} is outside of {}",
                path.display(),
                dir.display()
            ))
        })
}

fn insert_if(entry: &mut Map<String, Value>, key: &str, value: &Value, keep: bool) {
    if keep {
        entry.insert(key.to_owned(), value.clone());
    }
}

/// The shallowest directory of a checkout with the manifest of the package `name`.
fn find_package(checkout: &Path, name: &str) -> io::Result<PathBuf> {
    let mut found = Vec::new();
    let mut pending = vec![checkout.to_path_buf()];
    while let Some(dir) = pending.pop() {
        for entry in fs::read_dir(&dir)? {
            let entry = entry?;
            if entry.file_type()?.is_dir() {
                if entry.file_name() != ".git" {
                    pending.push(entry.path());
                }
            } else if entry.file_name() == "Cargo.toml" {
                let manifest = fs::read_to_string(entry.path())?
                    .parse::<toml::Table>()
                    .ok();
                let package = manifest
                    .as_ref()
                    .and_then(|manifest| manifest.get("package"));
                if package
                    .and_then(|package| package.get("name"))
                    .and_then(toml::Value::as_str)
                    == Some(name)
                {
                    found.push(dir.clone());
                }
            }
        }
    }
    found
        .into_iter()
        .min_by_key(|dir| (dir.components().count(), dir.clone()))
        .ok_or_else(|| invalid(format!("no package {name} in {}", checkout.display())))
}

/// The directory of a git package relative to the root of its checkout. Cargo marks the root of
/// its own checkouts with a `.cargo-ok` file. A checkout from elsewhere is searched for the package.
pub fn checkout_dir(dir: &Path, name: &str, checkout: Option<&Path>) -> io::Result<String> {
    let (root, dir) = match checkout {
        Some(checkout) => (checkout.to_path_buf(), find_package(checkout, name)?),
        None => {
            let root = dir
                .ancestors()
                .find(|ancestor| ancestor.join(".cargo-ok").is_file())
                .ok_or_else(|| {
                    invalid(format!("{} is not in a cargo git checkout", dir.display()))
                })?;
            (root.to_path_buf(), dir.to_path_buf())
        }
    };
    let relative = dir.strip_prefix(&root).unwrap_or(&dir);
    Ok(if relative.as_os_str().is_empty() {
        ".".to_owned()
    } else {
        relative.to_string_lossy().into_owned()
    })
}

/// What evaluation needs to know about a package from cargo metadata's normalized manifest.
pub fn entry(
    package: &Value,
    source: &str,
    dependencies: Vec<Value>,
    checkout: Option<&Path>,
) -> io::Result<Value> {
    let manifest = Path::new(package["manifest_path"].as_str().unwrap_or_default());
    let dir = manifest
        .parent()
        .ok_or_else(|| invalid(format!("{} has no directory", manifest.display())))?
        .canonicalize()?;
    let targets = package["targets"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default();

    let mut entry = Map::new();
    entry.insert("source".to_owned(), source.into());
    if source.starts_with("git+") {
        let name = package["name"].as_str().unwrap_or_default();
        entry.insert("dir".to_owned(), checkout_dir(&dir, name, checkout)?.into());
    }
    entry.insert("edition".to_owned(), package["edition"].clone());
    let authors = &package["authors"];
    insert_if(
        &mut entry,
        "authors",
        authors,
        authors
            .as_array()
            .is_some_and(|authors| !authors.is_empty()),
    );
    insert_if(
        &mut entry,
        "links",
        &package["links"],
        package["links"].is_string(),
    );
    insert_if(
        &mut entry,
        "readme",
        &package["readme"],
        package["readme"].is_string(),
    );

    if targets.iter().any(|target| has_kind(target, "proc-macro")) {
        entry.insert("procMacro".to_owned(), true.into());
    }
    if let Some(build) = targets
        .iter()
        .find(|target| has_kind(target, "custom-build"))
    {
        entry.insert("build".to_owned(), relative(build, &dir)?.into());
    }
    if let Some(lib) = targets
        .iter()
        .find(|target| kinds(target).any(|kind| LIB_KINDS.contains(&kind)))
    {
        let mut crate_types: Vec<Value> = Vec::new();
        for target in targets {
            if kinds(target).any(|kind| kind.ends_with("lib")) {
                for crate_type in target["crate_types"].as_array().into_iter().flatten() {
                    if !crate_types.contains(crate_type) {
                        crate_types.push(crate_type.clone());
                    }
                }
            }
        }
        let mut lib_entry = Map::new();
        lib_entry.insert("name".to_owned(), lib["name"].clone());
        lib_entry.insert("path".to_owned(), relative(lib, &dir)?.into());
        if lib["doctest"] == false {
            lib_entry.insert("doctest".to_owned(), false.into());
        }
        lib_entry.insert("crateTypes".to_owned(), crate_types.into());
        entry.insert("lib".to_owned(), lib_entry.into());
    }

    let mut bins = targets
        .iter()
        .filter(|target| has_kind(target, "bin"))
        .map(|target| {
            let mut bin = Map::new();
            bin.insert("name".to_owned(), target["name"].clone());
            bin.insert("path".to_owned(), relative(target, &dir)?.into());
            let required = &target["required-features"];
            insert_if(
                &mut bin,
                "requiredFeatures",
                required,
                required
                    .as_array()
                    .is_some_and(|required| !required.is_empty()),
            );
            Ok(Value::Object(bin))
        })
        .collect::<io::Result<Vec<Value>>>()?;
    bins.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
    insert_if(&mut entry, "bins", &bins.clone().into(), !bins.is_empty());

    let features = &package["features"];
    insert_if(
        &mut entry,
        "features",
        features,
        features
            .as_object()
            .is_some_and(|features| !features.is_empty()),
    );
    if !dependencies.is_empty() {
        entry.insert("dependencies".to_owned(), dependencies.into());
    }
    Ok(Value::Object(entry))
}
