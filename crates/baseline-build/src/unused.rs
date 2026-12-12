#[cfg(test)]
mod tests;

use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::path::Path;

use serde_json::Value;

use crate::manifest::Manifest;
use crate::{info, invalid};

fn common_unused(reports: &[Value], transitive: &BTreeSet<String>) -> Vec<String> {
    let Some(first) = reports
        .first()
        .and_then(|report| report["unused"].as_object())
    else {
        return Vec::new();
    };
    first
        .iter()
        .filter(|(alias, key)| {
            key.as_str().is_some_and(|key| !transitive.contains(key))
                && reports
                    .iter()
                    .all(|report| report["unused"].get(*alias) == Some(*key))
        })
        .map(|(name, _)| name.clone())
        .collect()
}

pub fn check(path: &Path) -> io::Result<()> {
    let spec: Value = serde_json::from_slice(&fs::read(path)?)?;
    let dir = spec["dir"]
        .as_str()
        .ok_or_else(|| invalid("missing package directory".into()))?;
    let manifest = Manifest::read(Path::new(dir))?;
    let level = manifest.unused_level.as_str();
    if level == "allow" {
        return Ok(());
    }
    let deny = matches!(level, "deny" | "forbid");
    let severity = if deny { "error" } else { "warning" };
    let mut failed = false;
    for kind in ["dependencies", "build-dependencies"] {
        let group = &spec[kind];
        let paths: Vec<String> = serde_json::from_value(group["units"].clone())?;
        let reports = paths
            .iter()
            .map(|path| info::read(Path::new(path)))
            .collect::<io::Result<Vec<_>>>()?;
        let transitive = serde_json::from_value(group["transitive"].clone())?;
        for name in common_unused(&reports, &transitive) {
            eprintln!(
                "{severity}: unused dependency `{name}` in {} [{kind}] (cargo::unused_dependencies = {level})",
                manifest.name
            );
            failed |= deny;
        }
    }
    if failed {
        return Err(invalid(format!("unused dependencies in {}", manifest.name)));
    }
    Ok(())
}
