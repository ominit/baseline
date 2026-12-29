use super::parse;

#[test]
fn commands_split_into_environment_program_and_arguments() {
    let log = "   Compiling app v0.1.0 (/ws)\n     Running `CARGO_PKG_NAME=app EMPTY='' rustc --crate-name app --cfg 'feature=\"std\"' src/lib.rs`\n[app 0.1.0] cargo:rustc-env=A=B\n";
    let commands = parse(log).expect("parsed");
    assert_eq!(commands.len(), 1);
    assert_eq!(commands[0].program, "rustc");
    assert_eq!(
        commands[0].args,
        [
            "--crate-name",
            "app",
            "--cfg",
            "feature=\"std\"",
            "src/lib.rs"
        ]
    );
    assert_eq!(commands[0].env["CARGO_PKG_NAME"], "app");
    assert_eq!(commands[0].env["EMPTY"], "");
}

#[test]
fn cargo_environment_names_can_include_unicode_and_punctuation() {
    let log = "     Running `CARGO_BIN_EXE_café='/out/café' δ='π' rustc --test tests/test.rs`
     Running `CARGO_FEATURE_A.B=1 CARGO_FEATURE_C++=1 CARGO_FEATURE_CAFÉ=1 /build=dir/build_script_build`
";
    let commands = parse(log).expect("parsed");
    assert_eq!(commands[0].program, "rustc");
    assert_eq!(commands[0].env["CARGO_BIN_EXE_café"], "/out/café");
    assert_eq!(commands[0].env["δ"], "π");
    assert_eq!(commands[1].program, "/build=dir/build_script_build");
    assert_eq!(commands[1].env["CARGO_FEATURE_A.B"], "1");
    assert_eq!(commands[1].env["CARGO_FEATURE_C++"], "1");
    assert_eq!(commands[1].env["CARGO_FEATURE_CAFÉ"], "1");
}

#[test]
fn a_value_can_span_lines() {
    let log = "     Running `DESCRIPTION='two\nlines' /out/build_script_build`\n     Running `rustc a.rs`\n";
    let commands = parse(log).expect("parsed");
    assert_eq!(commands.len(), 2);
    assert_eq!(commands[0].env["DESCRIPTION"], "two\nlines");
    assert_eq!(commands[0].program, "/out/build_script_build");
    assert_eq!(commands[1].args, ["a.rs"]);
}

#[test]
fn output_of_build_scripts_is_not_a_command() {
    let log = "[app 0.1.0] Running `not a command`\n     Running `rustc a.rs`\n";
    assert_eq!(parse(log).expect("parsed").len(), 1);
}

#[test]
fn a_value_can_have_a_backtick_at_the_end_of_a_line() {
    let log = "     Running `DESCRIPTION='uses `defer`\nlater' rustc a.rs`\n";
    let commands = parse(log).expect("parsed");
    assert_eq!(commands.len(), 1);
    assert_eq!(commands[0].env["DESCRIPTION"], "uses `defer`\nlater");
    assert_eq!(commands[0].args, ["a.rs"]);
}
