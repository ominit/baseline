#[cfg(test)]
mod tests;

use std::fs;
use std::io;
use std::path::Path;

use toml::{Table, Value};

use crate::cfg::{self, Cfg};
use crate::invalid;

const UNSUPPORTED: [&str; 4] = ["env", "build.target", "build.rustc-wrapper", "build.rustc"];

fn flags(value: &Value) -> io::Result<Vec<String>> {
    match value {
        Value::String(flags) => Ok(flags.split_whitespace().map(str::to_owned).collect()),
        Value::Array(flags) => flags
            .iter()
            .map(|flag| {
                flag.as_str()
                    .map(str::to_owned)
                    .ok_or_else(|| invalid(format!("rustflags has {flag}, which isn't a string")))
            })
            .collect(),
        other => Err(invalid(format!("rustflags is {other}"))),
    }
}

fn get<'a>(table: &'a Table, path: &str) -> Option<&'a Value> {
    let mut parts = path.split('.');
    let first = table.get(parts.next()?)?;
    parts.try_fold(first, |value, part| value.get(part))
}

/// The settings of a workspace's `.cargo/config.toml` that reach rustc.
pub struct Config {
    table: Table,
}

impl Config {
    pub fn read(path: Option<&Path>) -> io::Result<Self> {
        let table: Table = match path {
            Some(path) => fs::read_to_string(path)?
                .parse()
                .map_err(|error| invalid(format!("{}: {error}", path.display())))?,
            None => Table::new(),
        };
        for key in UNSUPPORTED {
            if get(&table, key).is_some() {
                return Err(invalid(format!(
                    "baseline doesn't support {key} in .cargo/config.toml"
                )));
            }
        }
        if let Some(targets) = table.get("target").and_then(Value::as_table) {
            for (target, settings) in targets {
                for key in settings
                    .as_table()
                    .into_iter()
                    .flatten()
                    .map(|(key, _)| key)
                {
                    if !matches!(key.as_str(), "rustflags") {
                        return Err(invalid(format!(
                            "baseline doesn't support target.{target}.{key} in .cargo/config.toml"
                        )));
                    }
                }
            }
        }
        Ok(Config { table })
    }

    /// Whether `[unstable] embed-metadata` says if rustc embeds metadata in libraries.
    pub fn embed_metadata(&self) -> Option<bool> {
        get(&self.table, "unstable.embed-metadata").and_then(Value::as_bool)
    }

    /// The flags cargo adds to every rustc command for `triple`, whose cfgs are `cfgs`: those
    /// of the `[target]` tables that apply, or else `build.rustflags`.
    pub fn rustflags(&self, triple: &str, cfgs: &[Cfg]) -> io::Result<Vec<String>> {
        let mut found = None;
        if let Some(targets) = self.table.get("target").and_then(Value::as_table) {
            if let Some(value) = targets
                .get(triple)
                .and_then(|target| target.get("rustflags"))
            {
                found.get_or_insert_with(Vec::new).extend(flags(value)?);
            }
            for (key, target) in targets {
                if key.starts_with("cfg(")
                    && cfg::matches(key, cfgs)?
                    && let Some(value) = target.get("rustflags")
                {
                    found.get_or_insert_with(Vec::new).extend(flags(value)?);
                }
            }
        }
        match found {
            Some(found) => Ok(found),
            None => get(&self.table, "build.rustflags").map_or(Ok(Vec::new()), flags),
        }
    }
}
