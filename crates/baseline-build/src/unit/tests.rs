use std::fs;
use std::path::Path;

use serde_json::{Value, json};

use super::{Kind, Mode, Target, Unit};

fn package(dir: &Path) {
    fs::write(
        dir.join("Cargo.toml"),
        "[package]\nname = \"my-app\"\nedition = \"2021\"\n",
    )
    .expect("written");
}

fn unit(dir: &Path, key: &str, entry: Value) -> Unit {
    Unit::from_json(&json!({
        "key": key,
        "entry": entry,
        "profile": {"opt_level": "3"},
        "dir": dir,
        "root": dir,
        "primary": true,
        "config": "/nix/store/cargo-config.toml",
        "deps": {"dep@1.0.0 lib": "/nix/store/dep"},
    }))
    .expect("a unit")
}

#[test]
fn keys_name_the_target_and_mode() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    package(dir.path());
    let run = unit(
        dir.path(),
        "my-app build-script run",
        json!({"profile": "release-1"}),
    );
    assert_eq!(run.mode, Mode::Run);
    assert_eq!(run.package, "my-app");
    assert_eq!(run.profile_name, "release");
    assert_eq!(
        run.deps,
        [("dep@1.0.0 lib".to_owned(), "/nix/store/dep".into())]
    );

    let test = unit(
        dir.path(),
        "my-app test:it test",
        json!({"profile": "test-1"}),
    );
    assert_eq!(test.mode, Mode::Test);
    assert_eq!(
        test.target().expect("a target"),
        Target {
            kind: Kind::Test,
            name: "it".to_owned(),
            crate_types: vec!["bin".to_owned()],
            path: "tests/it.rs".to_owned(),
            edition: "2021".to_owned(),
        }
    );
}

#[test]
fn targets_fill_in_what_the_lock_leaves_out() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    package(dir.path());
    let lib = unit(
        dir.path(),
        "my-app lib host",
        json!({"profile": "release-1"}),
    );
    let target = lib.target().expect("a target");
    assert_eq!(
        (target.name.as_str(), target.path.as_str()),
        ("my_app", "src/lib.rs")
    );
    assert!(target.is_linkable());

    let bin = unit(
        dir.path(),
        "my-app bin:my-app",
        json!({"profile": "release-1"}),
    );
    assert_eq!(bin.target().expect("a target").path, "src/main.rs");

    let renamed = unit(
        dir.path(),
        "my-app lib",
        json!({"profile": "release-1", "name": "core", "crateTypes": ["proc-macro"],
               "path": "lib.rs", "edition": "2018"}),
    );
    let target = renamed.target().expect("a target");
    assert_eq!(target.crate_name(), "core");
    assert_eq!(target.path, "lib.rs");
    assert_eq!(target.edition, "2018");
    assert!(target.for_host());
}

#[test]
fn malformed_keys_are_an_error() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    package(dir.path());
    for key in ["my-app", "my-app lib later"] {
        let spec = json!({"key": key, "entry": {"profile": "release-1"}, "dir": dir.path()});
        assert!(Unit::from_json(&spec).is_err());
    }
}

#[test]
fn only_binaries_and_binary_examples_are_executables() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    package(dir.path());
    let executable = |key: &str| {
        unit(dir.path(), key, json!({"profile": "release-1"}))
            .target()
            .expect("a target")
            .is_executable()
    };
    assert!(executable("my-app bin:my-app"));
    assert!(executable("my-app example:demo"));
    assert!(!executable("my-app test:it test"));
    assert!(!executable("my-app bench:speed test"));
    assert!(!executable("my-app lib"));
}
