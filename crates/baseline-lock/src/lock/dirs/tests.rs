use std::fs;
use std::path::Path;

use serde_json::json;

use super::{Checkout, dir};

const CRATES_IO: &str = "registry+https://github.com/rust-lang/crates.io-index";

#[test]
fn path_packages_are_found_relative_to_the_root() {
    let root = Path::new("/ws");
    let package = json!({"name": "app", "source": null});
    assert_eq!(
        dir(&package, &root.join("crates/app"), root, None).expect("a dir"),
        Some("crates/app".to_owned())
    );
    assert_eq!(
        dir(&package, root, root, None).expect("a dir"),
        Some(".".to_owned())
    );
    assert!(dir(&package, Path::new("/elsewhere/app"), root, None).is_err());
}

#[test]
fn registry_packages_need_no_dir() {
    let package = json!({"name": "app", "source": CRATES_IO});
    assert_eq!(
        dir(
            &package,
            Path::new("/registry/app-1.0.0"),
            Path::new("/ws"),
            None
        )
        .expect("a dir"),
        None
    );
}

#[test]
fn git_packages_are_found_relative_to_their_checkout() {
    let temp = tempfile::tempdir().expect("a temporary directory");
    let root = temp.path().canonicalize().expect("canonical");
    fs::write(root.join(".cargo-ok"), "").expect("written");
    fs::create_dir_all(root.join("crates/pkg")).expect("created");
    let package = json!({"name": "pkg", "source": "git+https://example.com/repo#abc"});
    assert_eq!(
        dir(&package, &root.join("crates/pkg"), Path::new("/ws"), None).expect("a dir"),
        Some("crates/pkg".to_owned())
    );
    assert_eq!(
        dir(&package, &root, Path::new("/ws"), None).expect("a dir"),
        Some(".".to_owned())
    );
}

#[test]
fn git_packages_are_found_in_a_checkout_from_nix() {
    let temp = tempfile::tempdir().expect("a temporary directory");
    let checkout = temp.path().join("checkout");
    let vendored = temp.path().join("vendor/pkg-1.0.0");
    let manifest = |dir: &Path, name: &str| {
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
    let package = json!({"name": "pkg", "source": "git+https://example.com/repo#abc"});
    assert_eq!(
        dir(
            &package,
            &vendored,
            Path::new("/ws"),
            Some(&Checkout::read(&checkout).expect("a checkout"))
        )
        .expect("a dir"),
        Some("crates/pkg".to_owned())
    );
}
