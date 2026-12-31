#[cfg(test)]
mod tests;

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde_json::Value;

use super::invalid;

/// The packages of a git checkout from Nix, with the shallowest directory that has each.
pub struct Checkout {
    root: PathBuf,
    packages: HashMap<String, PathBuf>,
    workspaces: HashSet<PathBuf>,
}

impl Checkout {
    pub fn read(root: &Path) -> io::Result<Self> {
        let mut packages = HashMap::new();
        let mut workspaces = HashSet::new();
        let mut pending = vec![root.to_path_buf()];
        while let Some(dir) = pending.pop() {
            for entry in fs::read_dir(&dir)? {
                let entry = entry?;
                if entry.file_type()?.is_dir() {
                    if entry.file_name() != ".git" {
                        pending.push(entry.path());
                    }
                } else if entry.file_name() == "Cargo.toml" {
                    let Ok(manifest) = fs::read_to_string(entry.path())?.parse::<toml::Table>()
                    else {
                        continue;
                    };
                    if manifest.contains_key("workspace") {
                        workspaces.insert(dir.clone());
                    }
                    if let Some(name) = manifest
                        .get("package")
                        .and_then(|package| package.get("name"))
                        .and_then(toml::Value::as_str)
                    {
                        let depth = |dir: &Path| (dir.components().count(), dir.to_path_buf());
                        let found = packages
                            .entry(name.to_owned())
                            .or_insert_with(|| dir.clone());
                        if depth(&dir) < depth(found) {
                            found.clone_from(&dir);
                        }
                    }
                }
            }
        }
        Ok(Self {
            root: root.to_path_buf(),
            packages,
            workspaces,
        })
    }

    pub fn workspace(&self, dir: &Path, package: &toml::Table) -> io::Result<Option<PathBuf>> {
        if let Some(path) = package.get("workspace").and_then(toml::Value::as_str) {
            let path = dir.join(path).canonicalize()?;
            if !self.workspaces.contains(&path) {
                return Err(invalid(format!("no workspace at {}", path.display())));
            }
            return Ok(Some(path));
        }
        Ok(dir
            .ancestors()
            .find(|dir| self.workspaces.contains(*dir))
            .map(Path::to_owned))
    }

    /// The directory of the package `name` relative to the root of the checkout.
    pub fn find(&self, name: &str) -> io::Result<String> {
        self.packages
            .get(name)
            .map(|dir| relative(dir, &self.root))
            .ok_or_else(|| invalid(format!("no package {name} in {}", self.root.display())))
    }
}

fn relative(dir: &Path, root: &Path) -> String {
    let relative = dir.strip_prefix(root).unwrap_or(dir);
    if relative.as_os_str().is_empty() {
        ".".to_owned()
    } else {
        relative.to_string_lossy().into_owned()
    }
}

/// The directory of a git package relative to the root of its checkout. Cargo marks the root of
/// its own checkouts with a `.cargo-ok` file. A checkout from elsewhere is searched for the package.
fn checkout_dir(dir: &Path, name: &str, checkout: Option<&Checkout>) -> io::Result<String> {
    match checkout {
        Some(checkout) => checkout.find(name),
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
    checkout: Option<&Checkout>,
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
