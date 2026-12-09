#[cfg(test)]
mod tests;

use std::collections::BTreeMap;
use std::io;
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};

use crate::invalid;

/// A process to run, which prints like `cargo -vv` prints the processes it runs.
pub struct Process {
    pub program: String,
    pub args: Vec<String>,
    pub env: BTreeMap<String, String>,
    pub cwd: PathBuf,
}

impl Process {
    pub fn new(program: impl Into<String>, cwd: PathBuf) -> Self {
        Process {
            program: program.into(),
            args: Vec::new(),
            env: BTreeMap::new(),
            cwd,
        }
    }

    pub fn arg(&mut self, arg: impl Into<String>) -> &mut Self {
        self.args.push(arg.into());
        self
    }

    pub fn args<I: IntoIterator<Item = S>, S: Into<String>>(&mut self, args: I) -> &mut Self {
        self.args.extend(args.into_iter().map(Into::into));
        self
    }

    pub fn env(&mut self, name: impl Into<String>, value: impl Into<String>) -> &mut Self {
        self.env.insert(name.into(), value.into());
        self
    }

    /// Sets each variable of `env` that isn't set yet.
    pub fn env_defaults(&mut self, env: &BTreeMap<String, String>) -> &mut Self {
        for (name, value) in env {
            self.env
                .entry(name.clone())
                .or_insert_with(|| value.clone());
        }
        self
    }

    /// The line `cargo -vv` prints for the process, without the control characters that cargo's
    /// output drops.
    pub fn line(&self) -> String {
        let quote = |word: &str| {
            shlex::try_quote(word).map_or_else(|_| word.to_owned(), |word| word.into_owned())
        };
        let words: Vec<String> = self
            .env
            .iter()
            .map(|(name, value)| format!("{name}={}", quote(value)))
            .chain(std::iter::once(quote(&self.program)))
            .chain(self.args.iter().map(|arg| quote(arg)))
            .collect();
        format!("     Running `{}`", words.join(" "))
            .chars()
            .filter(|char| !char.is_ascii_control() || char.is_ascii_whitespace())
            .collect()
    }

    pub fn output(&self, stdout: Stdio) -> io::Result<Output> {
        let output = Command::new(&self.program)
            .args(&self.args)
            .envs(&self.env)
            .current_dir(&self.cwd)
            .stdout(stdout)
            .stderr(Stdio::inherit())
            .output()
            .map_err(|error| invalid(format!("running {}: {error}", self.program)))?;
        if !output.status.success() {
            return Err(invalid(format!(
                "{} failed: {}",
                self.program, output.status
            )));
        }
        Ok(output)
    }
}
