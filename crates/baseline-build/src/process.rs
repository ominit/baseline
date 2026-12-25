#[cfg(test)]
mod tests;

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::io::{self, BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};

use serde_json::Value;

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
        fn quote(word: &str) -> Cow<'_, str> {
            shlex::try_quote(word).unwrap_or(Cow::Borrowed(word))
        }

        let mut line = String::from("     Running `");
        for (name, value) in &self.env {
            line.push_str(name);
            line.push('=');
            line.push_str(&quote(value));
            line.push(' ');
        }
        line.push_str(&quote(&self.program));
        for arg in &self.args {
            line.push(' ');
            line.push_str(&quote(arg));
        }
        line.push('`');
        line.retain(|c| !c.is_ascii_control() || c.is_ascii_whitespace());
        line
    }

    fn command(&self) -> Command {
        let mut command = Command::new(&self.program);
        command
            .args(&self.args)
            .envs(&self.env)
            .current_dir(&self.cwd);
        command
    }

    pub fn compile(&self) -> io::Result<Vec<String>> {
        let mut child = self.command().stderr(Stdio::piped()).spawn()?;
        let stderr = child.stderr.take().expect("piped stderr");
        let unused = diagnostics(BufReader::new(stderr), io::stderr().lock());
        let status = child.wait()?;
        if !status.success() {
            return Err(invalid(format!("{} failed: {status}", self.program)));
        }
        unused
    }

    pub fn output(&self, stdout: Stdio) -> io::Result<Output> {
        let output = self
            .command()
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

fn diagnostics(input: impl BufRead, mut output: impl Write) -> io::Result<Vec<String>> {
    let mut unused = Vec::new();
    for line in input.split(b'\n') {
        let line = line?;
        if let Ok(message) = serde_json::from_slice::<Value>(&line) {
            match message["$message_type"].as_str() {
                Some("unused_extern") => {
                    unused = serde_json::from_value(message["unused_extern_names"].clone())?;
                    continue;
                }
                Some("diagnostic") => {
                    if let Some(text) = message["rendered"].as_str() {
                        output.write_all(text.as_bytes())?;
                        continue;
                    }
                }
                _ => {}
            }
        }
        output.write_all(&line)?;
        output.write_all(b"\n")?;
    }
    Ok(unused)
}
