#[cfg(test)]
mod tests;

use std::io;

use serde_json::{Value, json};

use crate::invalid;

const RESERVED_PREFIXES: [&str; 17] = [
    "rustc-flags=",
    "rustc-link-lib=",
    "rustc-link-search=",
    "rustc-link-arg-cdylib=",
    "rustc-cdylib-link-arg=",
    "rustc-link-arg-bins=",
    "rustc-link-arg-bin=",
    "rustc-link-arg-tests=",
    "rustc-link-arg-benches=",
    "rustc-link-arg-examples=",
    "rustc-link-arg=",
    "rustc-cfg=",
    "rustc-check-cfg=",
    "rustc-env=",
    "warning=",
    "rerun-if-changed=",
    "rerun-if-env-changed=",
];

/// Which targets a `rustc-link-arg` directive applies to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LinkArgTarget {
    All,
    Cdylib,
    Bin,
    SingleBin(String),
    Test,
    Bench,
    Example,
}

impl LinkArgTarget {
    fn to_json(&self) -> Value {
        match self {
            LinkArgTarget::All => "all".into(),
            LinkArgTarget::Cdylib => "cdylib".into(),
            LinkArgTarget::Bin => "bins".into(),
            LinkArgTarget::SingleBin(name) => format!("bin:{name}").into(),
            LinkArgTarget::Test => "tests".into(),
            LinkArgTarget::Bench => "benches".into(),
            LinkArgTarget::Example => "examples".into(),
        }
    }

    pub fn from_json(value: &str) -> io::Result<Self> {
        Ok(match value {
            "all" => LinkArgTarget::All,
            "cdylib" => LinkArgTarget::Cdylib,
            "bins" => LinkArgTarget::Bin,
            "tests" => LinkArgTarget::Test,
            "benches" => LinkArgTarget::Bench,
            "examples" => LinkArgTarget::Example,
            other => match other.strip_prefix("bin:") {
                Some(name) => LinkArgTarget::SingleBin(name.to_owned()),
                None => return Err(invalid(format!("no link argument target {other}"))),
            },
        })
    }
}

/// What a build script tells cargo, from the lines it prints.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Output {
    pub library_paths: Vec<String>,
    pub library_links: Vec<String>,
    pub linker_args: Vec<(LinkArgTarget, String)>,
    pub cfgs: Vec<String>,
    pub check_cfgs: Vec<String>,
    pub env: Vec<(String, String)>,
    pub metadata: Vec<(String, String)>,
    pub warnings: Vec<String>,
    pub errors: Vec<String>,
}

fn pair<'a>(line: &str, data: &'a str) -> io::Result<(&'a str, &'a str)> {
    data.split_once('=')
        .map(|(key, value)| (key, value.trim_end()))
        .ok_or_else(|| invalid(format!("a build script printed `{line}`, which has no `=`")))
}

fn rustc_flags(value: &str) -> io::Result<(Vec<String>, Vec<String>)> {
    let mut words = value.split_whitespace();
    let (mut paths, mut links) = (Vec::new(), Vec::new());
    while let Some(word) = words.next() {
        let (flag, mut value) = word.split_at_checked(2).unwrap_or((word, ""));
        if value.is_empty() {
            value = words
                .next()
                .ok_or_else(|| invalid(format!("`{flag}` in rustc-flags has no value")))?;
        }
        match flag {
            "-l" => links.push(value.to_owned()),
            "-L" => paths.push(value.to_owned()),
            _ => {
                return Err(invalid(format!(
                    "only -l and -L are allowed in rustc-flags, not `{word}`"
                )));
            }
        }
    }
    Ok((paths, links))
}

impl Output {
    pub fn parse(stdout: &str) -> io::Result<Self> {
        let mut output = Output::default();
        for line in stdout.lines() {
            let line = line.trim();
            let (key, value) = if let Some(data) = line.strip_prefix("cargo::") {
                pair(line, data)?
            } else if let Some(data) = line.strip_prefix("cargo:") {
                if RESERVED_PREFIXES
                    .iter()
                    .any(|prefix| data.starts_with(prefix))
                {
                    pair(line, data)?
                } else {
                    ("metadata", data)
                }
            } else {
                continue;
            };
            let value = value.to_owned();
            match key {
                "rustc-flags" => {
                    let (paths, links) = rustc_flags(&value)?;
                    output.library_paths.extend(paths);
                    output.library_links.extend(links);
                }
                "rustc-link-lib" => output.library_links.push(value),
                "rustc-link-search" => output.library_paths.push(value),
                "rustc-link-arg-cdylib" | "rustc-cdylib-link-arg" => {
                    output.linker_args.push((LinkArgTarget::Cdylib, value));
                }
                "rustc-link-arg-bins" => output.linker_args.push((LinkArgTarget::Bin, value)),
                "rustc-link-arg-bin" => {
                    let (bin, arg) = pair(line, &value)?;
                    output
                        .linker_args
                        .push((LinkArgTarget::SingleBin(bin.to_owned()), arg.to_owned()));
                }
                "rustc-link-arg-tests" => output.linker_args.push((LinkArgTarget::Test, value)),
                "rustc-link-arg-benches" => {
                    output.linker_args.push((LinkArgTarget::Bench, value));
                }
                "rustc-link-arg-examples" => {
                    output.linker_args.push((LinkArgTarget::Example, value));
                }
                "rustc-link-arg" => output.linker_args.push((LinkArgTarget::All, value)),
                "rustc-cfg" => output.cfgs.push(value),
                "rustc-check-cfg" => output.check_cfgs.push(value),
                "rustc-env" => {
                    let (name, value) = value
                        .split_once('=')
                        .ok_or_else(|| invalid(format!("rustc-env has no value in `{line}`")))?;
                    output.env.push((name.to_owned(), value.to_owned()));
                }
                "error" => output.errors.push(value),
                "warning" => output.warnings.push(value),
                "rerun-if-changed" | "rerun-if-env-changed" => {}
                "metadata" => {
                    let (name, value) = pair(line, &value)?;
                    output.metadata.push((name.to_owned(), value.to_owned()));
                }
                other => {
                    return Err(invalid(format!(
                        "a build script printed `{line}`, but cargo has no directive {other}"
                    )));
                }
            }
        }
        Ok(output)
    }

    pub fn to_json(&self) -> Value {
        let pairs = |pairs: &[(String, String)]| -> Vec<Value> {
            pairs
                .iter()
                .map(|(name, value)| json!([name, value]))
                .collect()
        };
        json!({
            "libraryPaths": self.library_paths,
            "libraryLinks": self.library_links,
            "linkerArgs": self.linker_args.iter().map(|(target, arg)| json!([target.to_json(), arg])).collect::<Vec<_>>(),
            "cfgs": self.cfgs,
            "checkCfgs": self.check_cfgs,
            "env": pairs(&self.env),
            "metadata": pairs(&self.metadata),
        })
    }
}
