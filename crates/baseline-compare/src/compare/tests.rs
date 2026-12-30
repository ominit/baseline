mod variants;

use super::compare;
use crate::log::parse;
use crate::unit::{Unit, units};

fn commands(lines: &[&str]) -> Vec<Unit> {
    let log = lines
        .iter()
        .map(|line| format!("     Running `CARGO_PKG_NAME=app CARGO_PKG_VERSION=1.0.0 {line}`\n"))
        .collect::<String>();
    units(&parse(&log).expect("parsed")).expect("units")
}

fn command(line: &str) -> Vec<Unit> {
    commands(&[line])
}

#[test]
fn differences_are_listed_by_unit() {
    let cargo = commands(&[
        "A=1 B=2 rustc a.rs --cfg x -C opt-level=3",
        "rustc only-cargo.rs",
    ]);
    let baseline = commands(&[
        "A=1 C=3 rustc a.rs --cfg x -C opt-level=0",
        "rustc only-baseline.rs",
    ]);
    let report = compare(&cargo, &baseline);
    assert_eq!((report.matching, report.differences), (0, 3));
    assert_eq!(
        report.text,
        "app@1.0.0 bin a.rs\n  - -C opt-level=3\n  + -C opt-level=0\n  - B=2\n  + C=3\n\
         app@1.0.0 bin only-baseline.rs\n  only baseline runs it\n\
         app@1.0.0 bin only-cargo.rs\n  only cargo runs it\n"
    );
}

#[test]
fn units_with_the_same_key_pair_with_their_closest_match() {
    let debug = "rustc a.rs -C opt-level=0";
    let release = "rustc a.rs -C opt-level=3";
    let report = compare(&commands(&[debug, release]), &commands(&[release, debug]));
    assert_eq!((report.matching, report.differences), (2, 0));
    assert_eq!(report.text, "");
}

#[test]
fn a_command_run_twice_is_one_unit() {
    let script = "build-script-build";
    let report = compare(&commands(&[script, script]), &command(script));
    assert_eq!((report.matching, report.differences), (1, 0));
}

#[test]
fn reports_positions_of_reordered_and_missing_libraries() {
    let cargo = command("rustc src/main.rs -l a -lb -la");
    let baseline = command("rustc src/main.rs -lb -l a");
    let report = compare(&cargo, &baseline);
    assert_eq!((report.matching, report.differences), (0, 1));
    assert_eq!(
        report.text,
        "app@1.0.0 bin src/main.rs\n  - [1] -l a\n  + [1] -l b\n  - [2] -l b\n  + [2] -l a\n  - [3] -l a\n"
    );
}

#[test]
fn order_matters_within_a_sequence() {
    for (first, second) in [
        ("-L native=a", "-Lnative=b"),
        ("-C link-arg=a", "-Clink-arg=b"),
        ("-C link-args=a", "-C link-arg=b"),
        ("--codegen=opt-level=1", "-Copt-level=3"),
        ("-O", "-C opt-level=0"),
        ("--deny=unused", "-A unused_imports"),
        ("--cap-lints=warn", "--cap-lints deny"),
        ("--remap-path-prefix=a=b", "--remap-path-prefix=a=c"),
    ] {
        let cargo = command(&format!("rustc src/main.rs {first} {second}"));
        let baseline = command(&format!("rustc src/main.rs {second} {first}"));
        assert_eq!(
            compare(&cargo, &baseline).differences,
            1,
            "{first} {second}"
        );
    }
}

#[test]
fn only_the_builders_workspace_remaps_are_ignored() {
    let cargo = command("rustc src/lib.rs -Copt-level=3");
    let flags = "--remap-path-prefix=/workspace=/workspace \
                 --remap-path-prefix=/workspace/crates=/workspace/crates";
    let baseline = command(&format!("rustc src/lib.rs {flags} -Copt-level=3"));
    assert_eq!(compare(&cargo, &baseline).differences, 0);
    for user in [
        "--remap-path-prefix=/workspace/crates=/other -Copt-level=3",
        "-Copt-level=3 --remap-path-prefix=/workspace/src=/workspace/src",
    ] {
        let baseline = command(&format!("rustc src/lib.rs {flags} {user}"));
        assert_eq!(compare(&cargo, &baseline).differences, 1);
    }
}

#[test]
fn repeats_do_not_disappear() {
    for (program, arg) in [
        ("rustc src/main.rs", "-la"),
        ("rustc src/main.rs", "-C link-arg=a"),
        ("rustdoc --test src/lib.rs", "-L native=a"),
        ("build-script-build", "arg"),
    ] {
        let cargo = command(&format!("{program} {arg} {arg}"));
        let baseline = command(&format!("{program} {arg}"));
        assert_eq!(compare(&cargo, &baseline).differences, 1, "{program} {arg}");
    }
}

#[test]
fn script_arguments_are_positional() {
    let cargo = command("build-script-build a b");
    let baseline = command("build-script-build b a");
    assert_eq!(compare(&cargo, &baseline).differences, 1);
}

#[test]
fn independent_flags_may_move_between_sequences() {
    let cargo = command(
        "rustc src/main.rs -la --cfg x -L native=a --cfg y -C opt-level=3 -lb -C debuginfo=1 --warn=unused --cap-lints warn",
    );
    let baseline = command(
        "rustc src/main.rs --cap-lints=warn -Wunused -Cdebuginfo=1 --cfg y -la -lb -Ldependency=deps -Lnative=a -Copt-level=3 --cfg x",
    );
    assert_eq!(compare(&cargo, &baseline).matching, 1);
}

#[test]
fn externs_distinguish_static_and_dynamic_artifacts() {
    let build = |dir: &str, hash: &str, extensions: &[&str]| {
        let externs = extensions
            .iter()
            .map(|ext| format!(" --extern dep={dir}/libdep-{hash}.{ext}"))
            .collect::<String>();
        commands(&[
            &format!(
                "rustc --crate-name dep src/lib.rs --crate-type rlib --crate-type dylib -C extra-filename=-{hash} --out-dir {dir}"
            ),
            &format!("rustc src/main.rs -Cprefer-dynamic{externs}"),
        ])
    };
    let both = build("/a", "11", &["rlib", "so"]);
    let dynamic = build("/b", "22", &["dylib"]);
    let archive = build("/b", "22", &["rlib"]);
    for (a, b) in [(&both, &archive), (&both, &dynamic), (&archive, &dynamic)] {
        let report = compare(a, b);
        assert_eq!((report.matching, report.differences), (1, 1));
        assert!(report.text.contains("--extern dep="));
    }
    assert_eq!(both, build("/b", "22", &["rmeta", "so", "rlib"]));
    assert_eq!(dynamic, build("/a", "11", &["so", "rmeta"]));
    assert_eq!(archive, build("/a", "11", &["rmeta"]));
}

#[test]
fn externs_distinguish_feature_variants_of_one_library() {
    let plain =
        "rustc --crate-name dep src/lib.rs --crate-type lib -C extra-filename=-1 --out-dir /t";
    let special = "rustc --crate-name dep src/lib.rs --crate-type lib --cfg 'feature=\"special\"' -C extra-filename=-2 --out-dir /t";
    let script = "rustc build.rs --extern dep=/t/libdep-2.rlib";
    let app = "rustc src/main.rs --extern dep=/t/libdep-1.rlib";
    let cargo = commands(&[plain, special, script, app]);
    let reordered = commands(&[special, plain, script, app]);
    assert_eq!(compare(&cargo, &reordered).matching, 4);
    let wrong = commands(&[
        plain,
        special,
        script,
        "rustc src/main.rs --extern dep=/t/libdep-2.rlib",
    ]);
    let report = compare(&cargo, &wrong);
    assert_eq!((report.matching, report.differences), (3, 1));
    assert!(report.text.contains("--extern dep="));
    assert!(report.text.contains("special"));
}
