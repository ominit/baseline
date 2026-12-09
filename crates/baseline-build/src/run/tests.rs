use super::{cfg_env, profile_root};
use crate::cfg::Cfg;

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
