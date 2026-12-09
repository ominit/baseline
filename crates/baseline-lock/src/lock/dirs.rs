#[cfg(test)]
mod tests;

use std::io;
use std::path::Path;

use serde_json::Value;

use super::invalid;
use super::package::checkout_dir;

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
