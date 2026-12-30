mod config;
mod flake;
mod manifest;
mod source;

use std::fs;
use std::io;
use std::path::Path;

use crate::resolve::{Mode, Resolver};
use crate::workspace::Workspace;

pub fn name(index: usize) -> String {
    format!("crate-{index:04}")
}

pub fn ident(index: usize) -> String {
    name(index).replace('-', "_")
}

pub fn bin_name(index: usize, bin: usize) -> String {
    format!("{}-b{bin}", name(index))
}

fn quoted(items: impl IntoIterator<Item = String>) -> String {
    let items: Vec<String> = items
        .into_iter()
        .map(|item| format!("\"{item}\""))
        .collect();
    format!("[{}]", items.join(", "))
}

fn write_file(path: &Path, contents: &str) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(path, contents)
}

pub fn write(out: &Path, workspace: &Workspace, baseline: &str) -> io::Result<()> {
    let resolver = Resolver::new(&workspace.members);
    let test = resolver.resolve(Mode::Test);
    let release = resolver.resolve(Mode::Release);

    write_file(&out.join("Cargo.toml"), &manifest::root(workspace))?;
    write_file(
        &out.join("rust-toolchain.toml"),
        "[toolchain]\nchannel = \"nightly-2026-10-18\"\ncomponents = [\"clippy\", \"rustfmt\"]\nprofile = \"minimal\"\n",
    )?;
    write_file(
        &out.join("flake.nix"),
        &flake::flake(workspace, &release, baseline),
    )?;
    write_file(&out.join(".gitignore"), "target/\n/result\n/result-*\n")?;
    write_file(
        &out.join(".cargo/config.toml"),
        &config::cargo_config(&workspace.config),
    )?;
    let workspace_features: Vec<Vec<usize>> = (0..workspace.members.len())
        .map(|target| {
            workspace
                .workspace_deps
                .get(&target)
                .map(|dep| dep.features.clone())
                .unwrap_or_default()
        })
        .collect();
    for (index, member) in workspace.members.iter().enumerate() {
        let dir = out.join("crates").join(name(index));
        write_file(
            &dir.join("Cargo.toml"),
            &manifest::member(index, member, &workspace_features),
        )?;
        write_file(
            &dir.join("src/lib.rs"),
            &source::lib(index, member, &workspace.members),
        )?;
        if let Some(tests) = source::tests(workspace, &test, index) {
            write_file(&dir.join("src/tests.rs"), &tests)?;
        }
        if member.build_script {
            write_file(
                &dir.join("build.rs"),
                &source::build_script(member, &workspace.config.env),
            )?;
        }
        for bin in 0..member.bins.len() {
            write_file(
                &dir.join(format!("src/bin/{}.rs", bin_name(index, bin))),
                &source::bin(index),
            )?;
        }
        if member.integration_test {
            write_file(
                &dir.join("tests/report.rs"),
                &source::integration_test(workspace, &test, index),
            )?;
        }
    }
    Ok(())
}
