#[cfg(test)]
mod tests;

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde_json::Value;

use super::invalid;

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

fn relative(dir: &Path, root: &Path) -> String {
    let relative = dir.strip_prefix(root).unwrap_or(dir);
    if relative.as_os_str().is_empty() {
        ".".to_owned()
    } else {
        relative.to_string_lossy().into_owned()
    }
}

/// The directory of the package `name` relative to the root of `checkout`.
pub fn find(checkout: &Path, name: &str) -> io::Result<String> {
    Ok(relative(&find_package(checkout, name)?, checkout))
}

/// The directory of a git package relative to the root of its checkout. Cargo marks the root of
/// its own checkouts with a `.cargo-ok` file. A checkout from elsewhere is searched for the package.
fn checkout_dir(dir: &Path, name: &str, checkout: Option<&Path>) -> io::Result<String> {
    match checkout {
        Some(checkout) => find(checkout, name),
        None => {
            let root = dir
                .ancestors()
                .find(|ancestor| ancestor.join(".cargo-ok").is_file())
                .ok_or_else(|| {
                    invalid(format!("{} is not in a cargo git checkout", dir.display()))
                })?;
            Ok(relative(dir, root))
        }
    }
}

/// Where evaluation finds the source of a package that isn't from a registry: the directory of a
/// path package relative to `root`, or of a git package relative to its checkout.
pub fn dir(
    package: &Value,
    dir: &Path,
    root: &Path,
    checkout: Option<&Path>,
) -> io::Result<Option<String>> {
    match package["source"].as_str() {
        Some(source) if source.starts_with("git+") => {
            let name = package["name"].as_str().unwrap_or_default();
            checkout_dir(dir, name, checkout).map(Some)
        }
        Some(_) => Ok(None),
        None => {
            let relative = dir.strip_prefix(root).map_err(|_| {
                invalid(format!(
                    "{} is outside of {}",
                    dir.display(),
                    root.display()
                ))
            })?;
            let relative = relative.to_string_lossy();
            Ok(Some(
                if relative.is_empty() { "." } else { &relative }.to_owned(),
            ))
        }
    }
}
