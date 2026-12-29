#[cfg(test)]
mod tests;

use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::Path;

use toml::{Table, Value};

use crate::cfg::{self, Cfg};
use crate::invalid;

const UNSUPPORTED: [&str; 4] = [
    "build.target",
    "build.rustc-wrapper",
    "build.rustc",
    "build.rustdocflags",
];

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
    env: Vec<(String, String, bool)>,
}

impl Config {
    pub fn read(path: &Path) -> io::Result<Self> {
        let table: Table = fs::read_to_string(path)?
            .parse()
            .map_err(|error| invalid(format!("{}: {error}", path.display())))?;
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
        let env = Self::read_env(&table)?;
        Ok(Config { table, env })
    }

    fn read_env(table: &Table) -> io::Result<Vec<(String, String, bool)>> {
        let Some(env) = table.get("env") else {
            return Ok(Vec::new());
        };
        let env = env
            .as_table()
            .ok_or_else(|| invalid(format!("env in .cargo/config.toml is {env}")))?;
        env.iter()
            .map(|(name, value)| {
                if matches!(
                    name.as_str(),
                    "CARGO_HOME" | "RUSTUP_HOME" | "RUSTUP_TOOLCHAIN"
                ) {
                    return Err(invalid(format!(
                        "setting {name} in the env of .cargo/config.toml isn't supported"
                    )));
                }
                let (value, force) = match value {
                    Value::String(value) => (value.as_str(), false),
                    Value::Table(options) => {
                        if options.get("relative").and_then(Value::as_bool) == Some(true) {
                            return Err(invalid(format!(
                                "baseline doesn't support env.{name}.relative in .cargo/config.toml"
                            )));
                        }
                        let value =
                            options
                                .get("value")
                                .and_then(Value::as_str)
                                .ok_or_else(|| {
                                    invalid(format!(
                                        "env.{name} in .cargo/config.toml has no value"
                                    ))
                                })?;
                        let force = options
                            .get("force")
                            .and_then(Value::as_bool)
                            .unwrap_or(false);
                        (value, force)
                    }
                    other => {
                        return Err(invalid(format!(
                            "env.{name} in .cargo/config.toml is {other}"
                        )));
                    }
                };
                Ok((name.clone(), value.to_owned(), force))
            })
            .collect()
    }

    pub fn variables(&self) -> &[(String, String, bool)] {
        &self.env
    }

    /// The variables of `[env]` that cargo gives the processes it runs, when `is_set` says which
    /// variables cargo itself runs with. A variable that's set wins unless the config forces it.
    pub fn env(&self, is_set: impl Fn(&str) -> bool) -> BTreeMap<String, String> {
        self.env
            .iter()
            .filter(|(name, _, force)| *force || !is_set(name))
            .map(|(name, value, _)| (name.clone(), value.clone()))
            .collect()
    }

    /// Whether `[unstable] embed-metadata` says if rustc embeds metadata in libraries.
    pub fn embed_metadata(&self) -> Option<bool> {
        get(&self.table, "unstable.embed-metadata").and_then(Value::as_bool)
    }

    /// The flags cargo adds to every rustc command for `triple`, whose cfgs are `cfgs`: those
    /// of the `[target]` tables that apply, or else `build.rustflags`.
    pub fn rustflags(&self, triple: &str, cfgs: Option<&[Cfg]>) -> io::Result<Vec<String>> {
        let mut found = None;
        if let Some(targets) = self.table.get("target").and_then(Value::as_table) {
            if let Some(value) = targets
                .get(triple)
                .and_then(|target| target.get("rustflags"))
            {
                found.get_or_insert_with(Vec::new).extend(flags(value)?);
            }
            for (key, target) in targets {
                if let Some(cfgs) = cfgs
                    && key.starts_with("cfg(")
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
