use std::fs;

use serde_json::json;

use super::cargo::{git_checkout, read, resolve};
use super::{keys, package, package_keys};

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
        package::entry(&package, CRATES_IO, Vec::new(), None).expect("an entry"),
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
    let data = json!({"git": {}, "packages": {
        "a 1.0.0": {"source": CRATES_IO, "edition": "2021"},
        "b 2.0.0": {"source": CRATES_IO, "edition": "2018"},
    }});
    let text = super::render(&data);
    assert_eq!(
        text,
        format!(
            "{{\n  \"git\": {{}},\n  \"packages\": {{\n    \"a 1.0.0\": {{\"edition\":\"2021\",\"source\":\"{CRATES_IO}\"}},\n    \"b 2.0.0\": {{\"edition\":\"2018\",\"source\":\"{CRATES_IO}\"}}\n  }}\n}}\n"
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
            "name": "pkg",
            "manifest_path": root.join(manifest),
            "edition": "2021",
            "targets": [],
        })
    };
    assert_eq!(
        package::entry(&package("crates/pkg/Cargo.toml"), source, Vec::new(), None)
            .expect("an entry")["dir"],
        "crates/pkg"
    );
    assert_eq!(
        package::entry(&package("Cargo.toml"), source, Vec::new(), None).expect("an entry")["dir"],
        "."
    );
    assert!(
        package::entry(
            &package("crates/pkg/Cargo.toml"),
            CRATES_IO,
            Vec::new(),
            None
        )
        .expect("an entry")
        .get("dir")
        .is_none()
    );
}

#[test]
fn git_packages_are_found_in_a_checkout_from_nix() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let checkout = dir.path().join("checkout");
    let vendored = dir.path().join("vendor/pkg-1.0.0");
    let manifest = |dir: &std::path::Path, name: &str| {
        fs::create_dir_all(dir).expect("created");
        fs::write(
            dir.join("Cargo.toml"),
            format!("[package]\nname = \"{name}\"\n"),
        )
        .expect("written");
    };
    manifest(&checkout, "other");
    manifest(&checkout.join("crates/pkg"), "pkg");
    manifest(&checkout.join("crates/pkg/tests/fixture"), "pkg");
    manifest(&checkout.join(".git/pkg"), "pkg");
    manifest(&vendored, "pkg");
    let package = json!({
        "name": "pkg",
        "manifest_path": vendored.join("Cargo.toml"),
        "edition": "2021",
        "targets": [],
    });
    assert_eq!(
        package::entry(
            &package,
            "git+https://example.com/repo#abc",
            Vec::new(),
            Some(&checkout)
        )
        .expect("an entry")["dir"],
        "crates/pkg"
    );
}

#[test]
fn path_packages_are_keyed_by_name_and_others_by_name_and_version() {
    let package = |name: &str, version: &str, source: Option<&str>| json!({"name": name, "version": version, "source": source});
    let keys = package_keys(&[
        package("app", "0.1.0", None),
        package("app", "1.0.0", Some(CRATES_IO)),
        package("dep", "0.1.0", None),
        package("dep", "0.2.0", None),
        package("rand", "0.8.5", Some(CRATES_IO)),
        package(
            "rand",
            "0.8.5",
            Some("git+https://example.com/rand?rev=1#1"),
        ),
    ]);
    assert_eq!(
        keys,
        [
            "app",
            "app@1.0.0",
            "path#dep@0.1.0",
            "path#dep@0.2.0",
            &format!("{CRATES_IO}#rand@0.8.5"),
            "git+https://example.com/rand?rev=1#1#rand@0.8.5",
        ]
    );
}
