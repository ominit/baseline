use semver::Version;

use super::{DYLIB_PATH, library_tests_allow_unused_pub, set_dylib_path, target_cfgs};
use crate::config::Config;
use crate::process::Process;

#[test]
fn build_scripts_search_rust_libraries_before_inherited_paths_then_native_libraries() {
    let mut process = Process::new("build", ".".into());
    process.env(DYLIB_PATH, "first:second");
    set_dylib_path(&mut process, ["rust", "std"], ["out/lib"]).unwrap();
    assert_eq!(process.env[DYLIB_PATH], "rust:std:first:second:out/lib");
    assert!(set_dylib_path(&mut process, ["std"], ["out/lib:/shared"]).is_err());
    process.env(DYLIB_PATH, "");
    set_dylib_path(&mut process, ["std"], []).unwrap();
    assert_eq!(process.env[DYLIB_PATH], "std");
}

#[test]
fn target_cfgs_see_triple_rustflags_before_matching_conditional_flags() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let path = dir.path().join("config.toml");
    std::fs::write(
        &path,
        r#"
        target.example.rustflags = ["--cfg=probe"]
        target.'cfg(probe)'.rustflags = ["--cfg=matched"]
        target.'cfg(not(probe))'.rustflags = ["--cfg=other"]
        "#,
    )
    .expect("written");
    let config = Config::read(&path).expect("a config");
    let (flags, cfgs) = target_cfgs(&config, "example", |flags| {
        if flags == ["--cfg=probe"] {
            Ok("probe".to_owned())
        } else {
            assert_eq!(flags, ["--cfg=probe", "--cfg=matched"]);
            Ok("probe\nmatched".to_owned())
        }
    })
    .expect("target cfgs");
    assert_eq!(flags, ["--cfg=probe", "--cfg=matched"]);
    assert_eq!(cfgs, "probe\nmatched");
}

#[test]
fn library_tests_allow_unused_public_items_since_the_cargo_that_does() {
    let allows = |release: &str| {
        library_tests_allow_unused_pub(&Version::parse(release).expect("a version"))
    };
    assert!(allows("1.101.0"));
    assert!(allows("1.102.0-nightly"));
    assert!(!allows("1.100.0"));
    assert!(!allows("1.101.0-nightly"));
}
