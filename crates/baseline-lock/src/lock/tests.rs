use std::fs;

use serde_json::json;

use super::cargo::{git_checkout, read, resolve};
use super::{FILE, Outcome, is_current, keys, package, update};

const CRATES_IO: &str = "registry+https://github.com/rust-lang/crates.io-index";

const LOCK: &str = r#"
version = 4

[[package]]
name = "app"
version = "0.1.0"
dependencies = ["rand 0.7.3", "rand 0.8.5", "serde"]

[[package]]
name = "rand"
version = "0.7.3"
source = "registry+https://github.com/rust-lang/crates.io-index"

[[package]]
name = "rand"
version = "0.8.5"
source = "registry+https://github.com/rust-lang/crates.io-index"
dependencies = ["serde"]

[[package]]
name = "serde"
version = "1.0.200"
source = "registry+https://github.com/rust-lang/crates.io-index"
"#;

#[test]
fn dependencies_resolve_to_the_locked_version_their_requirement_matches() {
    let locked = read(LOCK).expect("parsed");
    let manifest = json!({"dependencies": [
        {"name": "rand", "req": "^0.7", "rename": "rand07", "kind": null, "optional": false,
         "uses_default_features": true, "features": [], "target": null, "source": CRATES_IO},
        {"name": "rand", "req": "^0.8", "kind": null, "optional": true,
         "uses_default_features": false, "features": ["std"], "target": "cfg(unix)",
         "source": CRATES_IO},
        {"name": "tempfile", "req": "^3", "kind": "dev", "optional": false,
         "uses_default_features": true, "features": [], "target": null, "source": CRATES_IO},
    ]});
    let resolved = resolve(&locked, &locked[0], &manifest).expect("resolved");
    assert_eq!(
        resolved,
        vec![
            json!({"name": "rand", "rename": "rand07", "version": "0.7.3"}),
            json!({"name": "rand", "target": "cfg(unix)", "optional": true,
                   "defaultFeatures": false, "features": ["std"], "version": "0.8.5"}),
        ]
    );
}

#[test]
fn packages_are_keyed_by_name_and_version_and_by_source_only_when_ambiguous() {
    let mut locked = read(LOCK).expect("parsed");
    locked[3].source = Some("git+https://example.com/serde#abc".to_owned());
    locked.push(super::cargo::Locked {
        name: "serde".to_owned(),
        version: "1.0.200".to_owned(),
        source: Some(CRATES_IO.to_owned()),
        dependencies: Vec::new(),
    });
    let external: Vec<_> = locked.iter().filter(|p| p.source.is_some()).collect();
    assert_eq!(
        keys(&external).into_keys().collect::<Vec<_>>(),
        vec![
            "rand 0.7.3".to_owned(),
            "rand 0.8.5".to_owned(),
            "serde 1.0.200 (git+https://example.com/serde#abc)".to_owned(),
            format!("serde 1.0.200 ({CRATES_IO})"),
        ]
    );
}

#[test]
fn git_sources_are_fetched_at_their_rev_parameter_or_commit() {
    assert_eq!(
        git_checkout("git+https://example.com/a?rev=12ab#12abcdef"),
        Some(("https://example.com/a".to_owned(), "12ab".to_owned()))
    );
    assert_eq!(
        git_checkout("git+https://example.com/a?branch=main#12abcdef"),
        Some(("https://example.com/a".to_owned(), "12abcdef".to_owned()))
    );
    assert_eq!(git_checkout(CRATES_IO), None);
}

#[test]
fn a_current_file_is_left_alone_without_running_cargo() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    fs::write(dir.path().join("Cargo.lock"), LOCK).expect("written");
    let current = json!({"format": 1, "git": {}, "packages": {
        "rand 0.7.3": {"source": CRATES_IO},
        "rand 0.8.5": {"source": CRATES_IO},
        "serde 1.0.200": {"source": CRATES_IO},
    }});
    fs::write(dir.path().join(FILE), current.to_string()).expect("written");
    assert_eq!(update(dir.path()).expect("updated"), Outcome::Current);
    assert_eq!(
        fs::read_to_string(dir.path().join(FILE)).expect("read"),
        current.to_string()
    );
}

#[test]
fn the_file_is_removed_when_every_package_is_in_the_workspace() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    fs::write(
        dir.path().join("Cargo.lock"),
        "version = 4\n[[package]]\nname = \"app\"\nversion = \"0.1.0\"\n",
    )
    .expect("written");
    fs::write(dir.path().join(FILE), "{}").expect("written");
    assert_eq!(update(dir.path()).expect("updated"), Outcome::Removed);
    assert!(!dir.path().join(FILE).exists());
}

#[test]
fn package_targets_are_relative_to_the_package() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let root = dir.path().canonicalize().expect("canonical");
    fs::create_dir_all(root.join("src/bin")).expect("created");
    for file in ["src/lib.rs", "src/bin/b.rs", "src/main.rs", "build.rs"] {
        fs::write(root.join(file), "").expect("written");
    }
    let target = |kind: &str, name: &str, file: &str| {
        json!({"kind": [kind], "crate_types": [kind], "name": name,
               "src_path": root.join(file), "doctest": false})
    };
    let package = json!({
        "manifest_path": root.join("Cargo.toml"),
        "edition": "2021",
        "authors": [],
        "links": "z",
        "readme": null,
        "features": {"default": []},
        "targets": [
            target("lib", "pkg", "src/lib.rs"),
            target("bin", "pkg", "src/main.rs"),
            target("bin", "b", "src/bin/b.rs"),
            target("custom-build", "build-script-build", "build.rs"),
        ],
    });
    assert_eq!(
        package::entry(&package, CRATES_IO, Vec::new()).expect("an entry"),
        json!({
            "source": CRATES_IO,
            "edition": "2021",
            "links": "z",
            "build": "build.rs",
            "lib": {"name": "pkg", "path": "src/lib.rs", "doctest": false, "crateTypes": ["lib"]},
            "bins": [{"name": "b", "path": "src/bin/b.rs"}, {"name": "pkg", "path": "src/main.rs"}],
            "features": {"default": []},
        })
    );
}

#[test]
fn each_package_is_on_its_own_line() {
    let data = json!({"format": 1, "git": {}, "packages": {
        "a 1.0.0": {"source": CRATES_IO, "edition": "2021"},
        "b 2.0.0": {"source": CRATES_IO, "edition": "2018"},
    }});
    let text = super::render(&data);
    assert_eq!(
        text,
        format!(
            "{{\n  \"format\": 1,\n  \"git\": {{}},\n  \"packages\": {{\n    \"a 1.0.0\": {{\"edition\":\"2021\",\"source\":\"{CRATES_IO}\"}},\n    \"b 2.0.0\": {{\"edition\":\"2018\",\"source\":\"{CRATES_IO}\"}}\n  }}\n}}\n"
        )
    );
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&text).expect("JSON"),
        data
    );
}

#[test]
fn git_packages_record_their_directory_in_the_checkout() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let root = dir.path().canonicalize().expect("canonical");
    fs::write(root.join(".cargo-ok"), "").expect("written");
    fs::create_dir_all(root.join("crates/pkg/src")).expect("created");
    fs::write(root.join("crates/pkg/src/lib.rs"), "").expect("written");
    let source = "git+https://example.com/repo#abc";
    let package = |manifest: &str| {
        json!({
            "manifest_path": root.join(manifest),
            "edition": "2021",
            "targets": [],
        })
    };
    assert_eq!(
        package::entry(&package("crates/pkg/Cargo.toml"), source, Vec::new()).expect("an entry")["dir"],
        "crates/pkg"
    );
    assert_eq!(
        package::entry(&package("Cargo.toml"), source, Vec::new()).expect("an entry")["dir"],
        "."
    );
    assert!(
        package::entry(&package("crates/pkg/Cargo.toml"), CRATES_IO, Vec::new())
            .expect("an entry")
            .get("dir")
            .is_none()
    );
}

#[test]
fn a_file_without_the_directory_of_a_git_package_is_not_current() {
    let mut locked = read(LOCK).expect("parsed");
    let source = "git+https://example.com/serde#abc";
    locked[3].source = Some(source.to_owned());
    let external: Vec<_> = locked.iter().filter(|p| p.source.is_some()).collect();
    let file = |serde: serde_json::Value| {
        json!({"format": 1, "git": {source: "hash"}, "packages": {
            "rand 0.7.3": {"source": CRATES_IO},
            "rand 0.8.5": {"source": CRATES_IO},
            "serde 1.0.200": serde,
        }})
    };
    assert!(!is_current(&file(json!({"source": source})), &external));
    assert!(is_current(
        &file(json!({"source": source, "dir": "serde"})),
        &external
    ));
}
