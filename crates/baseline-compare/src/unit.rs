mod generated;
pub(super) use generated::check_generated_paths;

#[cfg(test)]
mod tests;
mod variants;

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::Path;

use crate::log::Command;

/// A command reduced to what decides its output. Paths name the package or unit they point into,
/// and what only differs between two builds of the same thing is left out.
#[derive(Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Unit {
    pub key: String,
    pub args: BTreeSet<String>,
    pub ordered: BTreeMap<Sequence, Vec<String>>,
    pub env: BTreeMap<String, String>,
}

const VALUE_FLAGS: &[&str] = &[
    "--allow",
    "--cap-lints",
    "--cfg",
    "--check-cfg",
    "--codegen",
    "--color",
    "--crate-name",
    "--crate-type",
    "--deny",
    "--diagnostic-width",
    "--edition",
    "--emit",
    "--error-format",
    "--explain",
    "--extern",
    "--forbid",
    "--force-warn",
    "--json",
    "--out-dir",
    "--print",
    "--remap-path-prefix",
    "--sysroot",
    "--target",
    "--test-args",
    "--test-run-directory",
    "--warn",
    "-A",
    "-C",
    "-D",
    "-F",
    "-L",
    "-W",
    "-Z",
    "-l",
    "-o",
];

const IGNORED_OPTIONS: &[&str] = &[
    "--color",
    "--diagnostic-width",
    "--error-format",
    "--json",
    "--out-dir",
    "--test-args",
];

const IGNORED_CODEGEN: &[&str] = &["metadata=", "extra-filename=", "incremental="];

const IGNORED_ENV: &[&str] = &[
    "CARGO",
    "CARGO_MAKEFLAGS",
    "LD_LIBRARY_PATH",
    "NUM_JOBS",
    "RUSTC",
    "RUSTC_WORKSPACE_WRAPPER",
    "RUSTC_WRAPPER",
    "RUSTDOC",
];

#[derive(Debug, PartialEq, Eq)]
enum Arg {
    Flag(String),
    Option(String, String),
    Input(String),
}

#[derive(Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Sequence {
    Script,
    Libraries,
    SearchPaths,
    Lints,
    CapLints,
    Remaps,
    Codegen(String),
    Unstable(String),
}

impl Arg {
    fn dylib_stem(&self, paths: &Paths) -> Option<&str> {
        let Self::Option(name, value) = self else {
            return None;
        };
        if name != "--extern" {
            return None;
        }
        let stem = value
            .strip_suffix(".so")
            .or_else(|| value.strip_suffix(".dylib"))?;
        let (_, path) = value.split_once('=')?;
        paths.files.contains_key(path).then_some(stem)
    }

    fn sequence(&self) -> Option<Sequence> {
        let (name, value) = match self {
            Self::Flag(name) if name == "-O" => return Some(Sequence::Codegen("opt-level".into())),
            Self::Flag(name) if name == "-g" => return Some(Sequence::Codegen("debuginfo".into())),
            Self::Option(name, value) => (name.as_str(), value),
            _ => return None,
        };
        let key = value.split_once('=').map_or(value.as_str(), |(key, _)| key);
        match name {
            "-l" => Some(Sequence::Libraries),
            "-L" => Some(Sequence::SearchPaths),
            "-A" | "-D" | "-F" | "-W" | "--force-warn" => Some(Sequence::Lints),
            "--cap-lints" => Some(Sequence::CapLints),
            "--remap-path-prefix" => Some(Sequence::Remaps),
            "-C" => Some(Sequence::Codegen(match key {
                "link-args" | "link_args" => "link-arg".into(),
                _ => key.replace('_', "-"),
            })),
            "-Z" => Some(Sequence::Unstable(key.replace('_', "-"))),
            _ => None,
        }
    }
}

fn parse_args(args: &[String]) -> Vec<Arg> {
    let mut parsed = Vec::new();
    let mut args = args.iter().peekable();
    while let Some(arg) = args.next() {
        if arg == "--remap-path-prefix=/workspace=/workspace" {
            while args
                .next_if(|arg| {
                    arg.strip_prefix("--remap-path-prefix=/workspace/")
                        .and_then(|paths| paths.split_once("=/workspace/"))
                        .is_some_and(|(from, to)| from == to && !from.contains('/'))
                })
                .is_some()
            {}
            continue;
        }
        let canonical = |name: &str| {
            match name {
                "--codegen" => "-C",
                "--allow" => "-A",
                "--deny" => "-D",
                "--forbid" => "-F",
                "--warn" => "-W",
                other => other,
            }
            .to_owned()
        };
        if VALUE_FLAGS.contains(&arg.as_str()) {
            match args.next() {
                Some(value) => parsed.push(Arg::Option(canonical(arg), value.clone())),
                None => parsed.push(Arg::Flag(arg.clone())),
            }
        } else if let Some((name, value)) = arg
            .split_once('=')
            .filter(|(name, _)| name.starts_with("--") && VALUE_FLAGS.contains(name))
        {
            parsed.push(Arg::Option(canonical(name), value.to_owned()));
        } else if let Some(name) = arg
            .get(..2)
            .filter(|name| arg.len() > 2 && VALUE_FLAGS.contains(name))
        {
            parsed.push(Arg::Option(name.to_owned(), arg[2..].to_owned()));
        } else if arg.starts_with('-') {
            parsed.push(Arg::Flag(arg.clone()));
        } else {
            parsed.push(Arg::Input(arg.clone()));
        }
    }
    parsed
}

/// A command of rustc, or of rustdoc running doctests.
struct Rustc {
    args: Vec<Arg>,
    doctest: bool,
}

impl Rustc {
    fn option(&self, name: &str) -> Option<&str> {
        self.args.iter().rev().find_map(|arg| match arg {
            Arg::Option(flag, value) if flag == name => Some(value.as_str()),
            _ => None,
        })
    }

    fn codegen(&self, name: &str) -> Option<&str> {
        self.args.iter().rev().find_map(|arg| match arg {
            Arg::Option(flag, value) if flag == "-C" => value
                .strip_prefix(name)
                .and_then(|value| value.strip_prefix('=')),
            _ => None,
        })
    }

    fn kind(&self) -> String {
        if self.doctest {
            return "doctest".to_owned();
        }
        if self.args.contains(&Arg::Flag("--test".to_owned())) {
            return "test".to_owned();
        }
        let types: Vec<&str> = self
            .args
            .iter()
            .filter_map(|arg| match arg {
                Arg::Option(flag, value) if flag == "--crate-type" => Some(value.as_str()),
                _ => None,
            })
            .collect();
        if types.is_empty() {
            "bin".to_owned()
        } else {
            types.join(",")
        }
    }

    fn inputs(&self) -> Vec<&str> {
        self.args
            .iter()
            .filter_map(|arg| match arg {
                Arg::Input(value) => Some(value.as_str()),
                _ => None,
            })
            .collect()
    }

    fn args_without_sidecars(&self, paths: &Paths) -> impl Iterator<Item = &Arg> {
        let dylibs: HashSet<_> = self
            .args
            .iter()
            .filter_map(|arg| arg.dylib_stem(paths))
            .collect();
        self.args.iter().filter(move |arg| match arg {
            Arg::Option(name, value) if name == "--extern" => !value
                .strip_suffix(".rmeta")
                .is_some_and(|stem| dylibs.contains(stem)),
            _ => true,
        })
    }

    fn features(&self) -> BTreeSet<&str> {
        self.args
            .iter()
            .filter_map(|arg| match arg {
                Arg::Option(name, value) if name == "--cfg" => value.strip_prefix("feature="),
                _ => None,
            })
            .collect()
    }

    /// Every file this command can write, whatever its crate type.
    fn outputs(&self) -> Vec<String> {
        let (Some(dir), Some(name)) = (self.option("--out-dir"), self.option("--crate-name"))
        else {
            return Vec::new();
        };
        let stem = format!(
            "{name}{}",
            self.codegen("extra-filename").unwrap_or_default()
        );
        let mut outputs = vec![
            format!("{dir}/{stem}"),
            format!("{dir}/{}", name.replace('_', "-")),
        ];
        for extension in ["rlib", "rmeta", "so", "a", "dylib"] {
            outputs.push(format!("{dir}/lib{stem}.{extension}"));
        }
        outputs
    }
}

fn package(command: &Command) -> Result<String, String> {
    match (
        command.env.get("CARGO_PKG_NAME"),
        command.env.get("CARGO_PKG_VERSION"),
    ) {
        (Some(name), Some(version)) => Ok(format!("{name}@{version}")),
        _ => Err(format!(
            "`{}` has no CARGO_PKG_NAME or CARGO_PKG_VERSION",
            command.program
        )),
    }
}

fn program(command: &Command) -> Option<&str> {
    Path::new(&command.program)
        .file_name()
        .and_then(|name| name.to_str())
}

enum Directory {
    Package(String),
    Output(usize),
}

struct Paths {
    files: HashMap<String, usize>,
    dirs: Vec<(String, Directory)>,
    outputs: Vec<String>,
}

impl Paths {
    fn normalize(&self, value: &str) -> String {
        if let Some(&i) = self.files.get(value) {
            return self.outputs[i].clone();
        }
        let start = self
            .dirs
            .partition_point(|(dir, _)| dir.len() > value.len());
        let mut value = value.to_owned();
        for (dir, name) in &self.dirs[start..] {
            if value.contains(dir.as_str()) {
                let name = match name {
                    Directory::Package(package) => package,
                    Directory::Output(i) => &self.outputs[*i],
                };
                value = value.replace(dir.as_str(), name);
            }
        }
        value
    }
}

/// The commands of one build, normalized so that they compare equal to the commands of another
/// build of the same units.
pub fn units(commands: &[Command]) -> Result<Vec<Unit>, String> {
    let packages = commands
        .iter()
        .map(package)
        .collect::<Result<Vec<_>, _>>()?;
    let rustc: Vec<Option<Rustc>> = commands
        .iter()
        .map(|command| {
            matches!(program(command), Some("rustc" | "rustdoc")).then(|| Rustc {
                args: parse_args(&command.args),
                doctest: program(command) == Some("rustdoc"),
            })
        })
        .collect();

    let mut dirs = BTreeMap::new();
    for (command, package) in commands.iter().zip(&packages) {
        if let Some(dir) = command.env.get("CARGO_MANIFEST_DIR") {
            dirs.insert(dir.clone(), Directory::Package(format!("<{package}>")));
        }
    }
    let mut outputs = vec![String::new(); commands.len()];
    let mut producers: HashMap<_, Vec<_>> = HashMap::new();
    for (i, command) in commands.iter().enumerate() {
        if rustc[i].is_none()
            && let Some(dir) = command.env.get("OUT_DIR")
        {
            let key = format!("{} OUT_DIR", packages[i]);
            outputs[i] = format!("<{key}>");
            producers.entry(key).or_default().push(i);
            dirs.insert(dir.clone(), Directory::Output(i));
        }
    }
    let mut dirs: Vec<_> = dirs.into_iter().collect();
    dirs.sort_by_key(|(dir, _)| std::cmp::Reverse(dir.len()));
    let mut paths = Paths {
        files: HashMap::new(),
        dirs,
        outputs,
    };

    let mut compiled = Vec::new();
    for (i, (package, rustc)) in packages.iter().zip(&rustc).enumerate() {
        if let Some(rustc) = rustc {
            let input = rustc
                .inputs()
                .iter()
                .map(|input| paths.normalize(input))
                .collect::<Vec<_>>()
                .join(" ");
            let key = format!("{package} {} {input}", rustc.kind());
            for output in rustc.outputs() {
                paths.files.insert(output, i);
            }
            paths.outputs[i] = format!("<{key}>");
            producers.entry(key.clone()).or_default().push(i);
            compiled.push(Some((key, input)));
        } else {
            compiled.push(None);
        }
    }

    let unit = |i: usize, paths: &Paths| {
        let command = &commands[i];
        let package = &packages[i];
        let rustc = &rustc[i];
        let env = command
            .env
            .iter()
            .filter(|(name, _)| !IGNORED_ENV.contains(&name.as_str()))
            .map(|(name, value)| {
                let value = if name.starts_with("CARGO_BIN_EXE_") {
                    value.rsplit('/').next().unwrap_or_default().to_owned()
                } else if name == "CARGO_TARGET_TMPDIR" {
                    format!("<{name}>")
                } else {
                    paths.normalize(value)
                };
                (name.clone(), value)
            })
            .collect();
        let mut args = BTreeSet::new();
        let mut ordered: BTreeMap<Sequence, Vec<String>> = BTreeMap::new();
        let key = if let Some(rustc) = rustc {
            for arg in rustc.args_without_sidecars(paths) {
                let Some(value) = normalize_arg(arg, paths) else {
                    continue;
                };
                if let Some(sequence) = arg.sequence() {
                    ordered.entry(sequence).or_default().push(value);
                } else {
                    args.insert(value);
                }
            }
            let (key, _) = compiled[i].as_ref().expect("rustc unit has a key");
            key.clone()
        } else {
            let argv = command
                .args
                .iter()
                .map(|arg| paths.normalize(arg))
                .collect();
            ordered.insert(Sequence::Script, argv);
            match paths.files.get(&command.program) {
                Some(&producer) => {
                    let (_, input) = compiled[producer].as_ref().expect("compiled input");
                    args.insert(paths.outputs[producer].clone());
                    format!("{package} run {input}")
                }
                None => format!("{package} {}", paths.normalize(&command.program)),
            }
        };
        Unit {
            key,
            args,
            ordered,
            env,
        }
    };
    paths.record_variants(producers, commands, &rustc, unit);
    Ok((0..commands.len()).map(|i| unit(i, &paths)).collect())
}

fn normalize_arg(arg: &Arg, paths: &Paths) -> Option<String> {
    match arg {
        Arg::Flag(name) => Some(name.clone()),
        Arg::Input(value) => Some(paths.normalize(value)),
        Arg::Option(name, _) if IGNORED_OPTIONS.contains(&name.as_str()) => None,
        Arg::Option(name, value)
            if name == "-C"
                && IGNORED_CODEGEN
                    .iter()
                    .any(|prefix| value.starts_with(prefix)) =>
        {
            None
        }
        Arg::Option(name, value) if name == "-L" && value.starts_with("dependency=") => None,
        Arg::Option(name, value) if name == "--emit" => {
            let kinds: Vec<&str> = value
                .split(',')
                .filter(|kind| !matches!(*kind, "dep-info" | "metadata"))
                .collect();
            (!kinds.is_empty()).then(|| format!("--emit {}", kinds.join(",")))
        }
        Arg::Option(name, value) if name == "--extern" => Some(match value.split_once('=') {
            Some((crate_name, path)) => {
                let suffix = if arg.dylib_stem(paths).is_some() {
                    ".dylib"
                } else {
                    ""
                };
                let producer = paths.normalize(path);
                format!("--extern {crate_name}={producer}{suffix}")
            }
            None => format!("--extern {value}"),
        }),
        Arg::Option(name, value) => Some(format!("{name} {}", paths.normalize(value))),
    }
}
