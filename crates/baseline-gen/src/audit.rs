mod config;
mod manifest;

use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::path::Path;

use toml::{Table, Value};

use crate::construct::Construct;

pub struct Report {
    pub constructs: BTreeSet<Construct>,
    pub unsupported: Vec<String>,
}

struct Audit {
    constructs: BTreeSet<Construct>,
    unsupported: Vec<String>,
}

impl Audit {
    fn found(&mut self, construct: Construct) {
        self.constructs.insert(construct);
    }

    fn unsupported(&mut self, file: &str, key: &str) {
        self.unsupported.push(format!("{file}: {key}"));
    }
}

fn read_table(path: &Path) -> io::Result<Table> {
    let text = fs::read_to_string(path)?;
    text.parse::<Table>()
        .map_err(|error| io::Error::other(format!("{}: {error}", path.display())))
}

fn is_true(value: &Value) -> bool {
    value.as_bool() == Some(true)
}

pub fn audit(root: &Path) -> io::Result<Report> {
    let mut audit = Audit {
        constructs: BTreeSet::new(),
        unsupported: Vec::new(),
    };
    let members = manifest::root(&mut audit, &read_table(&root.join("Cargo.toml"))?);
    for member in members {
        let dir = root.join(&member);
        manifest::member(
            &mut audit,
            &member,
            &dir,
            &read_table(&dir.join("Cargo.toml"))?,
        )?;
    }
    let config_dir = root.join(".cargo");
    let config = ["config", "config.toml"]
        .into_iter()
        .map(|name| config_dir.join(name))
        .find(|path| path.is_file());
    match config {
        Some(path) => config::config(&mut audit, &read_table(&path)?),
        None => audit.unsupported(
            ".cargo/config.toml",
            "resolver.feature-unification is not \"workspace\"",
        ),
    }
    Ok(Report {
        constructs: audit.constructs,
        unsupported: audit.unsupported,
    })
}

const PROFILE_KEYS: [&str; 7] = [
    "codegen-units",
    "debug",
    "debug-assertions",
    "lto",
    "opt-level",
    "overflow-checks",
    "strip",
];

const PACKAGE_PROFILE_KEYS: [&str; 4] =
    ["debug", "debug-assertions", "opt-level", "overflow-checks"];

fn profiles(
    audit: &mut Audit,
    file: &str,
    profiles: &Table,
    extra_keys: &[&str],
    profile: Construct,
) {
    for (name, settings) in profiles {
        let Some(settings) = settings.as_table() else {
            audit.unsupported(file, &format!("profile.{name}"));
            continue;
        };
        audit.found(profile);
        for (key, value) in settings {
            if key == "package" && profile == Construct::Profile {
                let Some(packages) = value.as_table() else {
                    audit.unsupported(file, &format!("profile.{name}.package"));
                    continue;
                };
                for (package, settings) in packages {
                    audit.found(Construct::ProfilePackage);
                    for key in settings.as_table().into_iter().flat_map(Table::keys) {
                        if !PACKAGE_PROFILE_KEYS.contains(&key.as_str()) {
                            audit.unsupported(
                                file,
                                &format!("profile.{name}.package.{package}.{key}"),
                            );
                        }
                    }
                }
            } else if !PROFILE_KEYS.contains(&key.as_str()) && !extra_keys.contains(&key.as_str()) {
                audit.unsupported(file, &format!("profile.{name}.{key}"));
            }
        }
    }
}

#[cfg(test)]
mod tests;
