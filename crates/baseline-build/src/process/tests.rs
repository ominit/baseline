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

#[test]
fn compiler_messages_keep_diagnostics_and_non_json_output_separate_from_unused_externs() {
    let stderr = br#"{"$message_type":"unused_extern","lint_level":"force-warn","unused_extern_names":["cli"]}
{"$message_type":"diagnostic","rendered":"warning: unused variable\n"}
linker output
{"$message_type":"diagnostic","rendered":"error: failed to link\n"}
"#;
    let mut rendered = Vec::new();
    let unused = super::diagnostics(stderr.as_slice(), &mut rendered).expect("diagnostics");
    assert_eq!(unused, ["cli"]);
    assert_eq!(
        rendered,
        b"warning: unused variable\nlinker output\nerror: failed to link\n"
    );
}
