use semver::Version;

use super::library_tests_allow_unused_pub;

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
