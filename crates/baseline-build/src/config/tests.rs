use std::fs;

use super::Config;
use crate::cfg::Cfg;

const TRIPLE: &str = "x86_64-unknown-linux-gnu";

fn config(text: &str) -> std::io::Result<Config> {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let path = dir.path().join("config.toml");
    fs::write(&path, text).expect("written");
    Config::read(Some(&path))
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
        config.rustflags(TRIPLE, &unix()).expect("flags"),
        ["-C", "target-cpu=native"]
    );

    let config = config_with_target();
    assert_eq!(
        config.rustflags(TRIPLE, &unix()).expect("flags"),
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
    assert!(config("[env]\nKEY = \"value\"\n").is_err());
    assert!(config("[target.'cfg(unix)']\nlinker = \"clang\"\n").is_err());
    assert!(config("[registry]\nglobal-min-publish-age = \"7 days\"\n").is_ok());
}

#[test]
fn no_config_has_no_flags() {
    let config = Config::read(None).expect("a config");
    assert!(config.rustflags(TRIPLE, &unix()).expect("flags").is_empty());
}
