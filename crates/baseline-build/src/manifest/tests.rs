use std::fs;
use std::path::Path;

use super::{Manifest, relative_to};

fn write(path: &Path, text: &str) {
    fs::create_dir_all(path.parent().expect("a parent")).expect("created");
    fs::write(path, text).expect("written");
}

#[test]
fn packages_inherit_from_their_workspace() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let root = dir.path();
    write(
        &root.join("Cargo.toml"),
        "[workspace]\n\
         [workspace.package]\n\
         version = \"1.2.3-beta.1\"\n\
         edition = \"2024\"\n\
         authors = [\"A\", \"B\"]\n\
         readme = \"docs/README.md\"\n\
         [workspace.lints.clippy]\n\
         all = { level = \"deny\", priority = -1 }\n\
         pedantic = \"warn\"\n\
         [workspace.lints.rust]\n\
         unexpected_cfgs = { level = \"warn\", check-cfg = [\"cfg(nightly)\"] }\n\
         [workspace.lints.cargo]\n\
         unused_dependencies = \"deny\"\n",
    );
    write(
        &root.join("crates/app/Cargo.toml"),
        "[package]\n\
         name = \"app\"\n\
         version.workspace = true\n\
         edition.workspace = true\n\
         authors.workspace = true\n\
         readme.workspace = true\n\
         description = \"An app\"\n\
         [lints]\n\
         workspace = true\n",
    );
    let manifest = Manifest::read(&root.join("crates/app")).expect("a manifest");
    assert_eq!(manifest.version.to_string(), "1.2.3-beta.1");
    assert_eq!(manifest.edition, "2024");
    assert_eq!(manifest.unused_level, "deny");
    let env = |name: &str| {
        manifest
            .metadata_env
            .iter()
            .find(|(key, _)| *key == name)
            .map(|(_, value)| value.as_str())
    };
    assert_eq!(env("CARGO_PKG_AUTHORS"), Some("A:B"));
    assert_eq!(env("CARGO_PKG_README"), Some("../../docs/README.md"));
    assert_eq!(env("CARGO_PKG_DESCRIPTION"), Some("An app"));
    assert_eq!(env("CARGO_PKG_LICENSE"), Some(""));
    assert_eq!(
        manifest.lint_flags,
        [
            "--deny=clippy::all",
            "--warn=unexpected_cfgs",
            "--warn=clippy::pedantic",
            "--check-cfg",
            "cfg(nightly)",
        ]
    );
}

#[test]
fn optional_dependencies_are_features_unless_a_feature_names_them_with_dep() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    write(
        &dir.path().join("Cargo.toml"),
        "[package]\n\
         name = \"lib\"\n\
         [features]\n\
         default = [\"std\"]\n\
         std = [\"dep:hidden\"]\n\
         [dependencies]\n\
         hidden = { version = \"1\", optional = true }\n\
         shown = { version = \"1\", optional = true }\n\
         required = \"1\"\n\
         [target.'cfg(unix)'.build-dependencies]\n\
         native = { version = \"1\", optional = true }\n",
    );
    let manifest = Manifest::read(dir.path()).expect("a manifest");
    assert_eq!(
        manifest.features.iter().collect::<Vec<_>>(),
        ["default", "native", "shown", "std"]
    );
    assert_eq!(manifest.version.to_string(), "0.0.0");
    assert_eq!(manifest.edition, "2015");
    assert!(!manifest.has_lib);
}

#[test]
fn a_readme_is_found_when_the_manifest_names_none() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    write(
        &dir.path().join("Cargo.toml"),
        "[package]\nname = \"lib\"\n",
    );
    write(&dir.path().join("README.txt"), "");
    write(&dir.path().join("src/lib.rs"), "");
    let manifest = Manifest::read(dir.path()).expect("a manifest");
    assert!(
        manifest
            .metadata_env
            .contains(&("CARGO_PKG_README", "README.txt".to_owned()))
    );
    assert!(manifest.has_lib);

    write(
        &dir.path().join("Cargo.toml"),
        "[package]\nname = \"lib\"\nreadme = false\n",
    );
    let manifest = Manifest::read(dir.path()).expect("a manifest");
    assert!(
        manifest
            .metadata_env
            .contains(&("CARGO_PKG_README", String::new()))
    );
}

#[test]
fn targets_use_the_harness_unless_they_turn_it_off() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    write(
        &dir.path().join("Cargo.toml"),
        "[package]\nname = \"lib\"\n[[test]]\nname = \"plain\"\nharness = false\n",
    );
    let manifest = Manifest::read(dir.path()).expect("a manifest");
    assert!(!manifest.harness("test", "plain"));
    assert!(manifest.harness("test", "other"));
    assert!(manifest.harness("lib", "lib"));
}

#[test]
fn paths_are_made_relative() {
    assert_eq!(
        relative_to(
            Path::new("/ws/./docs/../README.md"),
            Path::new("/ws/crates/app")
        ),
        Path::new("../../README.md")
    );
    assert_eq!(
        relative_to(
            Path::new("/ws/crates/app/README.md"),
            Path::new("/ws/crates/app")
        ),
        Path::new("README.md")
    );
}

#[test]
fn declared_binaries_are_listed_also_when_their_features_are_off() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    write(
        &dir.path().join("Cargo.toml"),
        "[package]\n\
         name = \"app\"\n\
         version = \"0.1.0\"\n\
         [[bin]]\n\
         name = \"tool\"\n\
         path = \"src/bin/tool.rs\"\n\
         required-features = [\"extra\"]\n\
         [features]\n\
         extra = []\n",
    );
    let manifest = Manifest::read(dir.path()).expect("a manifest");
    assert_eq!(manifest.declared_bins(), ["tool"]);
}

#[test]
fn the_unused_lint_uses_manifest_names_and_separates_build_and_dev_dependencies() {
    let dir = tempfile::tempdir().expect("temporary directory");
    write(
        &dir.path().join("Cargo.toml"),
        r#"[package]
name = "app"
[target.'cfg(unix)'.dependencies]
short-name = { package = "original", version = "1" }
[build-dependencies]
builder = "1"
[dev-dependencies]
helper = "1"
[lints.cargo]
style = { level = "allow", priority = -1 }
unused_dependencies = { level = "warn" }
"#,
    );
    let manifest = Manifest::read(dir.path()).expect("manifest");
    assert_eq!(manifest.unused_level, "warn");
    assert_eq!(
        manifest
            .dependency_name(false, "original", "short_name")
            .as_deref(),
        Some("short-name")
    );
    assert_eq!(
        manifest
            .dependency_name(true, "builder", "custom_lib")
            .as_deref(),
        Some("builder")
    );
    assert_eq!(manifest.dependency_name(false, "builder", "builder"), None);
    assert_eq!(manifest.dependency_name(false, "helper", "helper"), None);
}
