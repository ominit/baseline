use toml::{Table, Value};

use super::{Audit, profiles};
use crate::construct::Construct;

const UNSTABLE: [&str; 3] = [
    "feature-unification",
    "fine-grain-locking",
    "profile-rustflags",
];

pub fn config(audit: &mut Audit, config: &Table) {
    let file = ".cargo/config.toml";
    let mut unified = false;
    for (key, value) in config {
        let entries = value.as_table().into_iter().flatten();
        match key.as_str() {
            "alias" | "cargo-new" | "http" | "install" | "net" | "registries" | "registry"
            | "term" => {}
            "env" => {
                for (name, var) in entries {
                    audit.found(Construct::ConfigEnv);
                    let supported = match var {
                        Value::String(_) => true,
                        Value::Table(var) => var.keys().all(|key| key == "value" || key == "force"),
                        _ => false,
                    };
                    if !supported {
                        audit.unsupported(file, &format!("env.{name}"));
                    }
                }
            }
            "build" => {
                for (key, _) in entries {
                    if key == "rustflags" {
                        audit.found(Construct::ConfigRustflags);
                    } else {
                        audit.unsupported(file, &format!("build.{key}"));
                    }
                }
            }
            "target" => {
                for (target, settings) in entries {
                    for key in settings.as_table().into_iter().flat_map(Table::keys) {
                        if key == "rustflags" {
                            audit.found(Construct::ConfigRustflags);
                        } else {
                            audit.unsupported(file, &format!("target.{target}.{key}"));
                        }
                    }
                }
            }
            "profile" => {
                if let Some(table) = value.as_table() {
                    profiles(audit, file, table, &["rustflags"], Construct::ConfigProfile);
                }
            }
            "resolver" => {
                for (key, value) in entries {
                    if key == "feature-unification" && value.as_str() == Some("workspace") {
                        audit.found(Construct::FeatureUnification);
                        unified = true;
                    } else {
                        audit.unsupported(file, &format!("resolver.{key}"));
                    }
                }
            }
            "unstable" => {
                for (key, _) in entries {
                    if !UNSTABLE.contains(&key.as_str()) {
                        audit.unsupported(file, &format!("unstable.{key}"));
                    }
                }
            }
            _ => audit.unsupported(file, key),
        }
    }
    if !unified {
        audit.unsupported(file, "resolver.feature-unification is not \"workspace\"");
    }
}
