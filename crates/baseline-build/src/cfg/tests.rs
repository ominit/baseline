use super::{Cfg, matches};

fn linux() -> Vec<Cfg> {
    [
        "unix",
        "target_os=\"linux\"",
        "target_env=\"gnu\"",
        "target_feature=\"sse2\"",
    ]
    .into_iter()
    .map(|line| Cfg::parse_line(line).expect("a cfg"))
    .collect()
}

#[test]
fn expressions_are_evaluated_against_the_target() {
    let cfgs = linux();
    assert!(matches("cfg(true)", &cfgs).expect("parsed"));
    assert!(!matches("cfg(false)", &cfgs).expect("parsed"));
    assert!(matches("cfg(all(not(false), true))", &cfgs).expect("parsed"));
    assert!(matches("cfg(unix)", &cfgs).expect("parsed"));
    assert!(!matches("cfg(windows)", &cfgs).expect("parsed"));
    assert!(matches("cfg(target_os = \"linux\")", &cfgs).expect("parsed"));
    assert!(!matches("cfg(all(windows, target_env = \"msvc\"))", &cfgs).expect("parsed"));
    assert!(matches("cfg(any(windows, target_feature = \"sse2\",))", &cfgs).expect("parsed"));
    assert!(matches("cfg(not(target_os = \"macos\"))", &cfgs).expect("parsed"));
}

#[test]
fn malformed_expressions_are_an_error() {
    assert!(matches("cfg(unix", &linux()).is_err());
    assert!(matches("unix", &linux()).is_err());
    assert!(matches("cfg(unix, windows)", &linux()).is_err());
    assert!(Cfg::parse_line("target_os=linux").is_err());
}
