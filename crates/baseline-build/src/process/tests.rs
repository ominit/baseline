use std::path::PathBuf;

use super::Process;

#[test]
fn the_line_drops_control_characters_like_cargo_does() {
    let mut process = Process::new("script", PathBuf::from("/"));
    process.env("CARGO_ENCODED_RUSTFLAGS", "--cfg\x1fname");
    assert_eq!(
        process.line(),
        "     Running `CARGO_ENCODED_RUSTFLAGS='--cfgname' script`"
    );
}
