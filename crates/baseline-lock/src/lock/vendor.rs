use std::collections::HashMap;
use std::fs;
use std::io;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};

use serde_json::Value;
use toml::Table;

use super::{cargo, cargo_command, dirs::Checkout, invalid, run};

fn query_value(value: &str, version: u32) -> io::Result<String> {
    if version < 4 {
        return Ok(value.to_owned());
    }
    let mut bytes = Vec::new();
    let mut parts = value.split('%');
    bytes.extend_from_slice(parts.next().unwrap_or_default().as_bytes());
    for part in parts {
        let byte = part
            .get(..2)
            .and_then(|hex| u8::from_str_radix(hex, 16).ok())
            .ok_or_else(|| invalid(format!("invalid escape in {value}")))?;
        bytes.push(byte);
        bytes.extend_from_slice(&part.as_bytes()[2..]);
    }
    String::from_utf8(bytes).map_err(io::Error::other)
}

fn config(out: &Path, version: u32, source: &str) -> io::Result<String> {
    let git = cargo::git_checkout(source)
        .ok_or_else(|| invalid(format!("invalid git source {source}")))?;
    let target = out.to_string_lossy();
    let mut git_source = serde_json::json!({"git": git.url, "replace-with": target});
    if let Some((kind, value)) = git.query {
        if !matches!(kind, "rev" | "tag" | "branch") {
            return Err(invalid(format!("invalid git source {source}")));
        }
        git_source[kind] = query_value(value, version)?.into();
    }
    toml::to_string(&serde_json::json!({"source": {
        source: git_source,
        (target.as_ref()): {"directory": out.join("crates")},
    }}))
    .map_err(io::Error::other)
}

fn workspace_files(root: &Path, files: &mut HashMap<PathBuf, Value>) -> io::Result<()> {
    let output = run(cargo_command()
        .args([
            "metadata",
            "--offline",
            "--no-deps",
            "--format-version=1",
            "--manifest-path",
        ])
        .arg(root.join("Cargo.toml")))?;
    let mut metadata: Value = serde_json::from_slice(&output)?;
    for package in metadata["packages"].as_array_mut().into_iter().flatten() {
        if let Some(path) = package["manifest_path"].as_str() {
            files.insert(fs::canonicalize(path)?, package.take());
        }
    }
    Ok(())
}

fn bind_workspace(
    checkout: &Checkout,
    dir: &Path,
    files: &mut HashMap<PathBuf, Value>,
) -> io::Result<()> {
    let path = dir.join("Cargo.toml");
    let mut manifest = fs::read_to_string(&path)?
        .parse::<Table>()
        .map_err(io::Error::other)?;
    let package = manifest
        .get_mut("package")
        .and_then(toml::Value::as_table_mut)
        .ok_or_else(|| invalid(format!("{} has no package", path.display())))?;
    let Some(root) = checkout.workspace(dir, package)? else {
        return Ok(());
    };
    if root == dir {
        return Ok(());
    }
    package.insert("workspace".into(), root.to_string_lossy().as_ref().into());
    for (key, field) in [("readme", "readme"), ("license-file", "license_file")] {
        if package
            .get(key)
            .and_then(|v| v.get("workspace"))
            .and_then(toml::Value::as_bool)
            == Some(true)
        {
            let canonical = path.canonicalize()?;
            if !files.contains_key(&canonical) {
                workspace_files(&root, files)?;
            }
            let file = files
                .get(&canonical)
                .and_then(|pkg| pkg[field].as_str())
                .ok_or_else(|| invalid(format!("no inherited {key} for {}", path.display())))?;
            package[key] = file.into();
        }
    }
    fs::remove_file(&path)?;
    fs::write(path, toml::to_string(&manifest).map_err(io::Error::other)?)
}

pub fn vendor_git(out: &Path, version: u32, source: &str, crates: &[String]) -> io::Result<()> {
    let root = out.join("checkout");
    let checkout = Checkout::read(&root)?;
    let mut files = HashMap::new();
    for entry in crates {
        let (name, version) = entry
            .split_once('@')
            .filter(|_| !entry.contains('/'))
            .ok_or_else(|| invalid(format!("invalid crate {entry}")))?;
        let dir = root.join(checkout.find(name)?);
        bind_workspace(&checkout, &dir, &mut files)?;
        let checksum = dir.join(".cargo-checksum.json");
        if checksum.is_symlink() || checksum.try_exists()? {
            fs::remove_file(&checksum)?;
        }
        fs::write(checksum, r#"{"files":{},"package":null}"#)?;
        symlink(dir, out.join("crates").join(format!("{name}-{version}")))?;
    }
    fs::write(out.join("config.toml"), config(out, version, source)?)
}
