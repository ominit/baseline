use semver::Version;

use super::{library_tests_allow_unused_pub, target_cfgs};
use crate::config::Config;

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
