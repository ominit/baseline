use serde_json::json;

use super::{Locked, locked_source_ids, package_keys, passes_to_cargo, render, update_git};

const CRATES_IO: &str = "registry+https://github.com/rust-lang/crates.io-index";

#[test]
fn only_ambiguous_rev_hashes_are_refetched_once() {
    let moving = "git+https://example.com/a?rev=release#12abcdef";
    let exact = "git+https://example.com/b?rev=abcdef12#abcdef12";
    let branch = "git+https://example.com/c?branch=main#abcdef12";
    let locked = [("a", moving), ("b", exact), ("c", branch)].map(|(name, source)| Locked {
        name: name.to_owned(),
        version: "1.0.0".to_owned(),
        source: Some(source.to_owned()),
    });
    let previous = json!({"git": {moving: "wrong", exact: "b", branch: "c"}});
    let mut data = json!({});
    update_git(
        &mut data,
        &locked,
        Some(&render(&previous)),
        |url, commit| {
            assert_eq!(url, "https://example.com/a");
            assert_eq!(commit, "12abcdef");
            Ok("pinned".to_owned())
        },
    )
    .expect("updated hashes");
    assert_eq!(
        data["git"],
        json!({moving: "pinned", exact: "b", branch: "c"})
    );

    let mut next = json!({});
    update_git(&mut next, &locked, Some(&render(&data)), |_, _| {
        panic!("already pinned")
    })
    .expect("cached hashes");
    assert_eq!(next, data);
}

#[test]
fn cargo_settings_from_the_environment_stay_out_of_the_lock() {
    for name in [
        "RUSTFLAGS",
        "RUSTC",
        "RUSTC_WRAPPER",
        "RUSTC_WORKSPACE_WRAPPER",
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
    let text = render(&data);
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

#[test]
fn duplicate_git_packages_use_the_lockfiles_query_encoding() {
    let url = "git+https://example.com/repo";
    let encoded = format!("{url}?branch=work%2Fdev#abc");
    let raw = format!("{url}?branch=work/dev#abc");
    let tag = format!("{url}?tag=dev#abc");
    let make = |source: &str, query: &str| {
        json!({
            "name": "dep", "version": "1.0.0", "source": source, "id": format!("{url}?{query}#dep@1.0.0")
        })
    };
    for source in [&raw, &encoded] {
        let mut metadata =
            json!({"packages": [make(&raw, "branch=work%2Fdev"), make(&tag, "tag=dev")]});
        locked_source_ids(&mut metadata, &[source.as_str(), &tag].into());
        assert_eq!(
            package_keys(metadata["packages"].as_array().unwrap()),
            [format!("{source}#dep@1.0.0"), format!("{tag}#dep@1.0.0")]
        );
    }
}
