use serde_json::json;

use super::cargo::git_checkout;
use super::{package_keys, passes_to_cargo};

const CRATES_IO: &str = "registry+https://github.com/rust-lang/crates.io-index";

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
fn cargo_settings_from_the_environment_stay_out_of_the_lock() {
    for name in [
        "RUSTFLAGS",
        "CARGO_ENCODED_RUSTFLAGS",
        "CARGO_INCREMENTAL",
        "CARGO_PROFILE_DEV_DEBUG",
        "CARGO_BUILD_TARGET",
        "CARGO_UNSTABLE_BUILD_STD",
    ] {
        assert!(!passes_to_cargo(name), "{name}");
    }
    for name in [
        "PATH",
        "CARGO_HOME",
        "CARGO_HTTP_CAINFO",
        "CARGO_NET_OFFLINE",
        "CARGO_REGISTRIES_CRATES_IO_PROTOCOL",
    ] {
        assert!(passes_to_cargo(name), "{name}");
    }
}

#[test]
fn each_entry_of_a_section_is_on_its_own_line() {
    let data = json!({"dirs": {"a": ".", "b": "crates/b"}, "git": {}});
    let text = super::render(&data);
    assert_eq!(
        text,
        "{\n  \"dirs\": {\n    \"a\": \".\",\n    \"b\": \"crates/b\"\n  },\n  \"git\": {}\n}\n"
    );
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&text).expect("JSON"),
        data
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
