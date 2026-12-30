use std::fs;
use std::process::Command;

#[test]
fn find_packages_preserves_request_order_and_directory_names() {
    let checkout = tempfile::tempdir().unwrap();
    for (name, path) in [("app", "."), ("helper", "nested dir/lib\n")] {
        let dir = checkout.path().join(path);
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            dir.join("Cargo.toml"),
            format!("[package]\nname = \"{name}\"\n"),
        )
        .unwrap();
    }
    let mut find = Command::new(env!("CARGO_BIN_EXE_baseline-lock"));
    find.arg("--find-packages").arg(checkout.path());
    let found = find.args(["helper", "app", "helper"]).output().unwrap();
    assert!(found.status.success());
    assert_eq!(found.stdout, b"nested dir/lib\n\0.\0nested dir/lib\n\0");

    let missing = find.arg("absent").output().unwrap();
    assert!(!missing.status.success());
    assert!(String::from_utf8_lossy(&missing.stderr).contains("no package absent"));
}
