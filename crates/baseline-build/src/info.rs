use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::invalid;
use crate::unit::Unit;

const INFO: &str = "nix-support/baseline-unit.json";
const LOG: &str = "nix-support/baseline-log";

/// The output of a unit another unit depends on, and what the builder recorded about it.
pub struct Dep {
    pub key: String,
    pub out: String,
    pub info: Value,
}

pub fn read(out: &Path) -> io::Result<Value> {
    let path = out.join(INFO);
    let text = fs::read_to_string(&path)
        .map_err(|error| invalid(format!("{}: {error}", path.display())))?;
    serde_json::from_str(&text).map_err(|error| invalid(format!("{}: {error}", path.display())))
}

impl Dep {
    pub fn read(deps: &[(String, PathBuf)]) -> io::Result<Vec<Self>> {
        deps.iter()
            .map(|(key, out)| {
                let info = read(out)?;
                Ok(Dep {
                    key: key.clone(),
                    out: out.to_string_lossy().into_owned(),
                    info,
                })
            })
            .collect()
    }

    pub fn is_run(&self) -> bool {
        self.info["kind"] == "run"
    }

    pub fn kind(&self) -> &str {
        self.info["kind"].as_str().unwrap_or_default()
    }

    pub fn package(&self) -> &str {
        self.info["package"].as_str().unwrap_or_default()
    }

    pub fn strings(&self, field: &str) -> impl Iterator<Item = &str> {
        self.info[field]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
    }

    pub fn pairs(&self, field: &str) -> impl Iterator<Item = (&str, &str)> {
        self.info[field]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|pair| Some((pair[0].as_str()?, pair[1].as_str()?)))
    }
}

/// Records what dependents need to know about a unit, and the line `cargo -vv` would print for
/// the process that built it.
pub fn write(unit: &Unit, out: &Path, info: &Value, line: &str) -> io::Result<()> {
    fs::create_dir_all(out.join("nix-support"))?;
    fs::write(out.join(INFO), info.to_string())?;
    let log = unit.compile_log.clone().unwrap_or_else(|| out.join(LOG));
    fs::write(log, format!("{line}\n"))
}

/// A hash that's different for every output, for the names of the files a unit writes.
pub fn hash(out: &Path) -> String {
    let name = out
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_default();
    name.chars().take(16).collect()
}
