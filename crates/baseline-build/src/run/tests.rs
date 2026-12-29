use serde_json::json;

use super::{cfg_env, dylib_path, profile_root};
use crate::cfg::Cfg;
use crate::info::Dep;

#[test]
fn build_scripts_search_rust_libraries_before_inherited_paths_then_native_libraries() {
    let mut script = Dep {
        key: "build".into(),
        out: "build".into(),
        info: json!({"dylibDirs": ["rust"], "nativeDirs": ["out/lib"]}),
    };
    assert_eq!(
        dylib_path(&script, "std", Some("first:second")).unwrap(),
        "rust:std:first:second:out/lib"
    );
    script.info["nativeDirs"] = json!(["out/lib:/shared"]);
    assert!(dylib_path(&script, "std", None).is_err());
    script.info = json!({});
    assert_eq!(dylib_path(&script, "std", Some("")).unwrap(), "std");
}

#[test]
fn build_scripts_see_the_target_cfgs_features_and_assertions() {
    let cfgs: Vec<Cfg> = [
        "unix",
        "debug_assertions",
        "target_feature=\"sse\"",
        "target_feature=\"sse2\"",
    ]
    .into_iter()
    .map(|line| Cfg::parse_line(line).expect("a cfg"))
    .collect();
    let env = cfg_env(
        &cfgs,
        &["default".to_owned(), "proc-macro".to_owned()],
        false,
    );
    assert_eq!(
        env.into_iter().collect::<Vec<_>>(),
        [
            (
                "CARGO_CFG_FEATURE".to_owned(),
                "default,proc-macro".to_owned()
            ),
            ("CARGO_CFG_TARGET_FEATURE".to_owned(), "sse,sse2".to_owned()),
            ("CARGO_CFG_UNIX".to_owned(), String::new()),
        ]
    );
    assert!(cfg_env(&cfgs, &[], true).contains_key("CARGO_CFG_DEBUG_ASSERTIONS"));
}

#[test]
fn profiles_are_named_after_their_root() {
    assert_eq!(profile_root("bench").expect("a root"), "release");
    assert_eq!(profile_root("test").expect("a root"), "debug");
    assert!(profile_root("ci").is_err());
}
