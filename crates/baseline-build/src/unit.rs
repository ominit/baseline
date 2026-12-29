#[cfg(test)]
mod tests;

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::invalid;
use crate::manifest::Manifest;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Lib,
    BuildScript,
    Bin,
    Test,
    Bench,
    Example,
}

impl Kind {
    pub fn name(self) -> &'static str {
        match self {
            Kind::Lib => "lib",
            Kind::BuildScript => "build-script",
            Kind::Bin => "bin",
            Kind::Test => "test",
            Kind::Bench => "bench",
            Kind::Example => "example",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Build,
    Run,
    Test,
    Doctest,
}

/// What a unit compiles, with what cargo assumes when the lock leaves it out.
#[derive(Debug, PartialEq, Eq)]
pub struct Target {
    pub kind: Kind,
    pub name: String,
    pub crate_types: Vec<String>,
    pub path: String,
    pub edition: String,
}

impl Target {
    pub fn crate_name(&self) -> String {
        self.name.replace('-', "_")
    }

    pub fn for_host(&self) -> bool {
        self.kind == Kind::BuildScript || self.crate_types.iter().any(|kind| kind == "proc-macro")
    }

    pub fn is_executable(&self) -> bool {
        match self.kind {
            Kind::Bin => true,
            Kind::Example => self.crate_types == ["bin"],
            Kind::Lib | Kind::BuildScript | Kind::Test | Kind::Bench => false,
        }
    }

    pub fn is_linkable(&self) -> bool {
        self.kind == Kind::Lib
            && self
                .crate_types
                .iter()
                .any(|kind| matches!(kind.as_str(), "lib" | "rlib" | "dylib" | "proc-macro"))
    }
}

fn strings(value: &Value) -> Vec<String> {
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::to_owned)
        .collect()
}

fn path(value: &Value) -> Option<PathBuf> {
    value.as_str().map(PathBuf::from)
}

/// A unit of baseline.lock, as Nix describes it to the builder: the unit's entry, its profile, the
/// package it's from, and the outputs of the units it depends on.
pub struct Unit {
    pub key: String,
    pub package: String,
    pub mode: Mode,
    pub entry: Value,
    pub metadata: Option<String>,
    pub compile_log: Option<PathBuf>,
    pub profile_name: String,
    pub profile: Value,
    /// The package's directory.
    pub dir: PathBuf,
    /// The workspace's directory, for a package from a path.
    pub root: Option<PathBuf>,
    pub primary: bool,
    pub config: PathBuf,
    pub deps: Vec<(String, PathBuf)>,
    /// For a doctest, the build script runs of the whole build, whose library paths rustdoc gets.
    pub scripts: Vec<PathBuf>,
    pub manifest: Manifest,
    target: String,
}

impl Unit {
    pub fn read(path: &Path) -> io::Result<Self> {
        let text = fs::read_to_string(path)?;
        let spec: Value = serde_json::from_str(&text)
            .map_err(|error| invalid(format!("{}: {error}", path.display())))?;
        Self::from_json(&spec)
    }

    pub fn from_json(spec: &Value) -> io::Result<Self> {
        let key = spec["key"]
            .as_str()
            .ok_or_else(|| invalid(format!("a unit has no key: {spec}")))?
            .to_owned();
        let mut words = key.split(' ');
        let (Some(package), Some(target)) = (words.next(), words.next()) else {
            return Err(invalid(format!("{key} isn't the key of a unit")));
        };
        let (package, target) = (package.to_owned(), target.to_owned());
        let mut mode = Mode::Build;
        for word in words {
            match word {
                "run" => mode = Mode::Run,
                "test" => mode = Mode::Test,
                "doctest" => mode = Mode::Doctest,
                "host" | "abort" => {}
                _ => return Err(invalid(format!("{key} isn't the key of a unit"))),
            }
        }
        let entry = spec["entry"].clone();
        let profile_name = entry["profile"]
            .as_str()
            .and_then(|profile| profile.rsplit_once('-'))
            .map(|(name, _)| name.to_owned())
            .ok_or_else(|| invalid(format!("{key} has no profile")))?;
        let dir = path(&spec["dir"]).ok_or_else(|| invalid(format!("{key} has no dir")))?;
        let deps = spec["deps"]
            .as_object()
            .into_iter()
            .flatten()
            .map(|(key, out)| {
                path(out)
                    .map(|out| (key.clone(), out))
                    .ok_or_else(|| invalid(format!("{key} has no output")))
            })
            .collect::<io::Result<_>>()?;
        Ok(Unit {
            manifest: Manifest::read(&dir)?,
            package,
            mode,
            metadata: spec["metadata"].as_str().map(str::to_owned),
            compile_log: path(&spec["compileLog"]),
            profile_name,
            profile: spec["profile"].clone(),
            dir,
            root: path(&spec["root"]),
            primary: spec["primary"] == true,
            config: path(&spec["config"]).ok_or_else(|| invalid(format!("{key} has no config")))?,
            scripts: spec["scripts"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(path)
                .collect(),
            deps,
            entry,
            key,
            target,
        })
    }

    pub fn features(&self) -> Vec<String> {
        strings(&self.entry["features"])
    }

    pub fn target(&self) -> io::Result<Target> {
        let (kind, name) = match self.target.as_str() {
            "lib" => (Kind::Lib, self.manifest.name.replace('-', "_")),
            "build-script" => (Kind::BuildScript, "build-script-build".to_owned()),
            other => {
                let (kind, name) = other
                    .split_once(':')
                    .ok_or_else(|| invalid(format!("{} has no target kind", self.key)))?;
                let kind = match kind {
                    "bin" => Kind::Bin,
                    "test" => Kind::Test,
                    "bench" => Kind::Bench,
                    "example" => Kind::Example,
                    other => return Err(invalid(format!("{} has target kind {other}", self.key))),
                };
                (kind, name.to_owned())
            }
        };
        let path = match kind {
            Kind::Lib => "src/lib.rs".to_owned(),
            Kind::BuildScript => "build.rs".to_owned(),
            Kind::Bin if name == self.manifest.name => "src/main.rs".to_owned(),
            Kind::Bin => format!("src/bin/{name}.rs"),
            Kind::Test => format!("tests/{name}.rs"),
            Kind::Bench => format!("benches/{name}.rs"),
            Kind::Example => format!("examples/{name}.rs"),
        };
        let crate_types = match strings(&self.entry["crateTypes"]) {
            types if !types.is_empty() => types,
            _ if kind == Kind::Lib => vec!["lib".to_owned()],
            _ => vec!["bin".to_owned()],
        };
        let string = |field: &str, default: String| {
            self.entry[field].as_str().map_or(default, str::to_owned)
        };
        Ok(Target {
            kind,
            name: string("name", name),
            crate_types,
            path: string("path", path),
            edition: string("edition", self.manifest.edition.clone()),
        })
    }
}
