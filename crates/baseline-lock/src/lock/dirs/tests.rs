use std::path::Path;

use serde_json::json;

use super::dir;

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
