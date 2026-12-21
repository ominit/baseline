use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::path::Path;

use toml::{Table, Value};

use super::{Audit, is_true, profiles};
use crate::construct::Construct;

const PACKAGE_KEYS: [&str; 18] = [
    "authors",
    "categories",
    "description",
    "documentation",
    "edition",
    "exclude",
    "homepage",
    "include",
    "keywords",
    "license",
    "license-file",
    "metadata",
    "name",
    "publish",
    "readme",
    "repository",
    "rust-version",
    "version",
];

const DEPENDENCY_KINDS: [(&str, Option<Construct>); 3] = [
    ("dependencies", None),
    ("dev-dependencies", Some(Construct::DevDependency)),
    ("build-dependencies", Some(Construct::BuildDependency)),
];

pub fn root(audit: &mut Audit, manifest: &Table) -> Vec<String> {
    let file = "Cargo.toml";
    let mut members = Vec::new();
    for (key, value) in manifest {
        match (key.as_str(), value) {
            ("workspace", Value::Table(workspace)) => {
                for (key, value) in workspace {
                    match key.as_str() {
                        "members" => {
                            for member in value.as_array().into_iter().flatten() {
                                match member.as_str() {
                                    Some(member) if !member.contains(['*', '?', '[']) => {
                                        members.push(member.to_owned());
                                    }
                                    _ => audit
                                        .unsupported(file, &format!("workspace.members {member}")),
                                }
                            }
                        }
                        "lints" | "metadata" | "package" | "resolver" => {}
                        "dependencies" => {
                            for (name, dep) in value.as_table().into_iter().flatten() {
                                dependency(
                                    audit,
                                    file,
                                    &format!("workspace.dependencies.{name}"),
                                    dep,
                                );
                            }
                        }
                        _ => audit.unsupported(file, &format!("workspace.{key}")),
                    }
                }
            }
            ("patch", Value::Table(sources)) => {
                for (source, patches) in sources {
                    for (name, patch) in patches.as_table().into_iter().flatten() {
                        let at = format!("patch.{source}.{name}");
                        let git = patch.as_table().filter(|patch| {
                            patch.contains_key("git")
                                && patch.keys().all(|key| {
                                    ["branch", "git", "rev", "tag"].contains(&key.as_str())
                                })
                        });
                        if source == "crates-io" && git.is_some() {
                            audit.found(Construct::GitPatch);
                        } else {
                            audit.unsupported(file, &at);
                        }
                    }
                }
            }
            ("profile", Value::Table(table)) => {
                profiles(audit, file, table, &["inherits"], Construct::Profile);
            }
            _ => audit.unsupported(file, key),
        }
    }
    members
}

fn dependency(audit: &mut Audit, file: &str, at: &str, dep: &Value) {
    let Some(dep) = dep.as_table() else {
        audit.found(Construct::RegistryDependency);
        return;
    };
    for (key, value) in dep {
        match key.as_str() {
            "version" => {
                if !dep.contains_key("path") {
                    audit.found(Construct::RegistryDependency);
                }
            }
            "path" => audit.found(Construct::PathDependency),
            "git" => audit.found(Construct::GitDependency),
            "branch" | "rev" | "tag" if dep.contains_key("git") => {}
            "workspace" if is_true(value) => audit.found(Construct::WorkspaceDependency),
            "features" => {
                if value
                    .as_array()
                    .is_some_and(|features| !features.is_empty())
                {
                    audit.found(Construct::DependencyFeatures);
                }
            }
            "default-features" => {
                if value.as_bool() == Some(false) {
                    audit.found(Construct::NoDefaultFeatures);
                }
            }
            "optional" => {
                if is_true(value) {
                    audit.found(Construct::OptionalDependency);
                }
            }
            _ => audit.unsupported(file, &format!("{at}.{key}")),
        }
    }
}

fn dependencies(
    audit: &mut Audit,
    file: &str,
    at: &str,
    kind: Option<Construct>,
    deps: &Value,
    names: &mut BTreeSet<String>,
) {
    for (name, dep) in deps.as_table().into_iter().flatten() {
        if let Some(kind) = kind {
            audit.found(kind);
        }
        dependency(audit, file, &format!("{at}.{name}"), dep);
        names.insert(name.clone());
    }
}

fn features(
    audit: &mut Audit,
    file: &str,
    features: &Value,
    normal: &BTreeSet<String>,
    dev: &BTreeSet<String>,
    build: &BTreeSet<String>,
) {
    for (name, enables) in features.as_table().into_iter().flatten() {
        if name == "default" {
            audit.found(Construct::DefaultFeatures);
        }
        for enable in enables.as_array().into_iter().flatten() {
            let Some(enable) = enable.as_str() else {
                audit.unsupported(file, &format!("features.{name}"));
                continue;
            };
            let construct = if enable.starts_with("dep:") {
                Construct::OptionalDependency
            } else if enable.contains("?/") {
                Construct::WeakForward
            } else if let Some((dep, _)) = enable.split_once('/') {
                if dev.contains(dep) && !normal.contains(dep) {
                    Construct::DevForward
                } else if build.contains(dep) && !normal.contains(dep) {
                    Construct::BuildForward
                } else {
                    Construct::Forward
                }
            } else {
                Construct::FeatureImplies
            };
            audit.found(construct);
        }
    }
}

fn targets(
    audit: &mut Audit,
    file: &str,
    key: &str,
    value: &Value,
    explicit: &mut BTreeSet<String>,
) {
    match (key, value) {
        ("lib", Value::Table(lib)) => {
            for (key, value) in lib {
                match key.as_str() {
                    "crate-type" => {
                        for kind in value.as_array().into_iter().flatten() {
                            match kind.as_str() {
                                Some("lib" | "rlib") => {}
                                Some("cdylib") => audit.found(Construct::Cdylib),
                                _ => audit.unsupported(file, &format!("lib.crate-type {kind}")),
                            }
                        }
                    }
                    "proc-macro" if is_true(value) => audit.found(Construct::ProcMacro),
                    _ => audit.unsupported(file, &format!("lib.{key}")),
                }
            }
        }
        ("bin", Value::Array(bins)) => {
            for bin in bins {
                let Some(bin) = bin.as_table() else {
                    audit.unsupported(file, "bin");
                    continue;
                };
                audit.found(Construct::Bin);
                for (key, value) in bin {
                    match key.as_str() {
                        "name" => {}
                        "path" => {
                            if let Some(path) = value.as_str() {
                                explicit.insert(path.trim_start_matches("./").to_owned());
                            }
                        }
                        "required-features" => audit.found(Construct::RequiredFeatures),
                        _ => audit.unsupported(file, &format!("bin.{key}")),
                    }
                }
                if !bin.contains_key("path")
                    && let Some(name) = bin.get("name").and_then(Value::as_str)
                {
                    explicit.insert(format!("src/bin/{name}.rs"));
                }
            }
        }
        _ => audit.unsupported(file, key),
    }
}

fn files(audit: &mut Audit, file: &str, dir: &Path, explicit: &BTreeSet<String>) -> io::Result<()> {
    if dir.join("build.rs").is_file() {
        audit.found(Construct::BuildScript);
    }
    let mut bins = Vec::new();
    if dir.join("src/main.rs").is_file() {
        bins.push("src/main.rs".to_owned());
    }
    let bin_dir = dir.join("src/bin");
    if bin_dir.is_dir() {
        for entry in fs::read_dir(&bin_dir)? {
            let entry = entry?;
            let name = entry.file_name().to_string_lossy().into_owned();
            if entry.path().is_dir() {
                bins.push(format!("src/bin/{name}/main.rs"));
            } else if name.ends_with(".rs") {
                bins.push(format!("src/bin/{name}"));
            }
        }
    }
    for bin in bins {
        if !explicit.contains(&bin) {
            audit.found(Construct::AutoBin);
        }
    }
    if dir.join("tests").is_dir() {
        audit.found(Construct::IntegrationTest);
    }
    for unsupported in ["benches", "examples"] {
        if dir.join(unsupported).is_dir() {
            audit.unsupported(file, &format!("{unsupported}/"));
        }
    }
    Ok(())
}

pub fn member(audit: &mut Audit, member: &str, dir: &Path, manifest: &Table) -> io::Result<()> {
    let file = format!("{member}/Cargo.toml");
    let file = file.as_str();
    let mut normal = BTreeSet::new();
    let mut dev = BTreeSet::new();
    let mut build = BTreeSet::new();
    let mut explicit = BTreeSet::new();
    for (key, value) in manifest {
        match key.as_str() {
            "package" => {
                for (key, value) in value.as_table().into_iter().flatten() {
                    let neutral = PACKAGE_KEYS.contains(&key.as_str())
                        || (key == "build" && value.as_str() == Some("build.rs"));
                    if !neutral {
                        audit.unsupported(file, &format!("package.{key}"));
                    }
                }
            }
            "badges" | "features" | "lints" => {}
            "target" => {
                for (platform, tables) in value.as_table().into_iter().flatten() {
                    if !platform.starts_with("cfg(") {
                        audit.unsupported(file, &format!("target.{platform}"));
                        continue;
                    }
                    for (kind, deps) in tables.as_table().into_iter().flatten() {
                        let at = format!("target.{platform}.{kind}");
                        match DEPENDENCY_KINDS.iter().find(|(name, _)| name == kind) {
                            Some((name, construct)) => {
                                audit.found(Construct::PlatformDependency);
                                let names = match *name {
                                    "dependencies" => &mut normal,
                                    "dev-dependencies" => &mut dev,
                                    _ => &mut build,
                                };
                                dependencies(audit, file, &at, *construct, deps, names);
                            }
                            None => audit.unsupported(file, &at),
                        }
                    }
                }
            }
            "dependencies" => dependencies(audit, file, key, None, value, &mut normal),
            "dev-dependencies" => dependencies(
                audit,
                file,
                key,
                Some(Construct::DevDependency),
                value,
                &mut dev,
            ),
            "build-dependencies" => dependencies(
                audit,
                file,
                key,
                Some(Construct::BuildDependency),
                value,
                &mut build,
            ),
            _ => targets(audit, file, key, value, &mut explicit),
        }
    }
    if let Some(features_table) = manifest.get("features") {
        features(audit, file, features_table, &normal, &dev, &build);
    }
    if normal.intersection(&dev).next().is_some() {
        audit.found(Construct::DevDependencyOverlap);
    }
    files(audit, file, dir, &explicit)
}
