use std::fs;

use super::Config;
use crate::cfg::Cfg;

const TRIPLE: &str = "x86_64-unknown-linux-gnu";

fn config(text: &str) -> std::io::Result<Config> {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let path = dir.path().join("config.toml");
    fs::write(&path, text).expect("written");
    Config::read(&path)
}

fn unix() -> Vec<Cfg> {
    vec![Cfg::Name("unix".to_owned())]
}

#[test]
fn target_rustflags_replace_build_rustflags() {
    let config = config(
        "[build]\n\
         rustflags = \"-C target-cpu=native\"\n\
         [target.'cfg(windows)']\n\
         rustflags = [\"-C\", \"target-feature=+crt-static\"]\n",
    )
    .expect("a config");
    assert_eq!(
        config.rustflags(TRIPLE, Some(&unix())).expect("flags"),
        ["-C", "target-cpu=native"]
    );

    let config = config_with_target();
    assert_eq!(
        config.rustflags(TRIPLE, Some(&unix())).expect("flags"),
        ["--cfg", "triple", "--cfg", "unix"]
    );
}

fn config_with_target() -> Config {
    config(
        "[build]\n\
         rustflags = [\"--cfg\", \"build\"]\n\
         [target.x86_64-unknown-linux-gnu]\n\
         rustflags = [\"--cfg\", \"triple\"]\n\
         [target.'cfg(unix)']\n\
         rustflags = [\"--cfg\", \"unix\"]\n",
    )
    .expect("a config")
}

#[test]
fn settings_baseline_can_not_apply_are_an_error() {
    assert!(config("[env]\nKEY = { value = \"dir\", relative = true }\n").is_err());
    assert!(config("[env]\nCARGO_HOME = \"home\"\n").is_err());
    assert!(config("[target.'cfg(unix)']\nlinker = \"clang\"\n").is_err());
    assert!(config("[build]\nrustdocflags = [\"--cfg=docs\"]\n").is_err());
    assert!(config("[registry]\nglobal-min-publish-age = \"7 days\"\n").is_ok());
}

#[test]
fn an_empty_config_has_no_flags() {
    let config = config("").expect("a config");
    assert!(
        config
            .rustflags(TRIPLE, Some(&unix()))
            .expect("flags")
            .is_empty()
    );
}

#[test]
fn env_only_overrides_what_is_set_when_forced() {
    let config = config(
        "[env]\n\
         PLAIN = \"plain\"\n\
         SET = \"config\"\n\
         FORCED = { value = \"forced\", force = true }\n",
    )
    .expect("a config");
    let env = config.env(|name| matches!(name, "SET" | "FORCED"));
    assert_eq!(
        env.into_iter().collect::<Vec<_>>(),
        [
            ("FORCED".to_owned(), "forced".to_owned()),
            ("PLAIN".to_owned(), "plain".to_owned()),
        ]
    );
}
