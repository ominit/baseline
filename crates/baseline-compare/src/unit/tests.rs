use super::{Sequence, units};
use crate::log::parse;

fn build(workspace: &str, target: &str, hash: &str, opt_level: &str) -> String {
    let env = |package: &str, dir: &str| {
        format!(
            "CARGO={target}/cargo CARGO_PKG_NAME={package} CARGO_PKG_VERSION=1.0.0 CARGO_MANIFEST_DIR={dir} NUM_JOBS=4"
        )
    };
    let dep = env("dep", &format!("{target}/registry/dep-1.0.0"));
    let app = env("app", workspace);
    format!(
        "     Running `{dep} rustc --crate-name dep --edition=2021 {target}/registry/dep-1.0.0/src/lib.rs --error-format=json --crate-type lib --emit=dep-info,metadata,link -C opt-level={opt_level} -C metadata={hash} -C extra-filename=-{hash} --out-dir {target}/deps -L dependency={target}/deps`
     Running `{app} rustc --crate-name build_script_build --edition=2021 build.rs --crate-type bin --emit=dep-info,link -C metadata={hash} --out-dir {target}/build/app-{hash}`
     Running `{app} OUT_DIR={target}/build/app-{hash}2/out {target}/build/app-{hash}/build-script-build`
     Running `{app} OUT_DIR={target}/build/app-{hash}2/out rustc --crate-name app --edition=2021 src/main.rs --crate-type bin -C incremental={target}/incremental --out-dir {target}/deps -L dependency={target}/deps --extern dep={target}/deps/libdep-{hash}.rmeta -L native={target}/build/app-{hash}2/out`
"
    )
}

#[test]
fn builds_of_the_same_units_in_different_places_are_equal() {
    let a = units(&parse(&build("/ws", "/a/target", "1111", "3")).expect("parsed")).expect("units");
    let b = units(&parse(&build("/other", "/b", "2222", "3")).expect("parsed")).expect("units");
    assert_eq!(a, b);
}

#[test]
fn paths_name_the_unit_or_package_they_point_into() {
    let units = units(&parse(&build("/ws", "/t", "1111", "3")).expect("parsed")).expect("units");
    let keys: Vec<&str> = units.iter().map(|unit| unit.key.as_str()).collect();
    assert_eq!(
        keys,
        [
            "dep@1.0.0 lib <dep@1.0.0>/src/lib.rs",
            "app@1.0.0 bin build.rs",
            "app@1.0.0 run build.rs",
            "app@1.0.0 bin src/main.rs",
        ]
    );
    assert_eq!(
        units[3].args.iter().map(String::as_str).collect::<Vec<_>>(),
        [
            "--crate-name app",
            "--crate-type bin",
            "--edition 2021",
            "--extern dep=<dep@1.0.0 lib <dep@1.0.0>/src/lib.rs>",
            "src/main.rs",
        ]
    );
    assert_eq!(
        units[3].ordered[&Sequence::SearchPaths],
        ["-L native=<app@1.0.0 OUT_DIR>"]
    );
    assert_eq!(units[3].env["OUT_DIR"], "<app@1.0.0 OUT_DIR>");
    assert!(!units[3].env.contains_key("CARGO"));
}

#[test]
fn perf_keeps_symbols_only_for_test_executables() {
    for (command, changed) in [
        ("rustc --test", true),
        ("rustc --cfg test --crate-type bin", true),
        ("rustc --crate-type lib", false),
        ("rustc --crate-type bin", false),
        ("rustdoc --test", false),
    ] {
        let build = |strip: &str| {
            crate::Build::parse(&format!(
                "     Running `CARGO_PKG_NAME=app CARGO_PKG_VERSION=1.0.0 {command} src/lib.rs -Cstrip={strip}`\n"
            )).expect("parsed")
        };
        let mut cargo = build("symbols");
        assert_eq!(cargo.compare(&build("debuginfo")).differences, 1);
        cargo.expect_perf_symbols();
        assert_eq!(
            cargo.compare(&build("debuginfo")).matching,
            usize::from(changed)
        );
        assert_eq!(
            cargo.compare(&build("symbols")).differences,
            usize::from(changed)
        );
        let mut unstripped = build("none");
        unstripped.expect_perf_symbols();
        assert_eq!(unstripped.compare(&build("none")).matching, 1);
    }
}

#[test]
fn a_different_flag_is_kept() {
    let a = units(&parse(&build("/ws", "/t", "1111", "3")).expect("parsed")).expect("units");
    let b = units(&parse(&build("/ws", "/t", "1111", "0")).expect("parsed")).expect("units");
    let level = Sequence::Codegen("opt-level".into());
    assert_eq!(a[0].ordered[&level], ["-C opt-level=3"]);
    assert_eq!(b[0].ordered[&level], ["-C opt-level=0"]);
}

#[test]
fn a_dependency_passed_as_rlib_and_rmeta_counts_once() {
    let log = |extra: &str| {
        format!(
            "     Running `CARGO_PKG_NAME=dep CARGO_PKG_VERSION=1.0.0 rustc --crate-name dep src/lib.rs --crate-type lib -C extra-filename=-1 --out-dir /t`
     Running `CARGO_PKG_NAME=app CARGO_PKG_VERSION=1.0.0 rustc --crate-name app src/main.rs --extern dep=/t/libdep-1.rlib{extra}`
"
        )
    };
    let once = units(&parse(&log("")).expect("parsed")).expect("units");
    let twice =
        units(&parse(&log(" --extern dep=/t/libdep-1.rmeta")).expect("parsed")).expect("units");
    assert_eq!(once, twice);
}

#[test]
fn tests_compare_binary_names_but_not_build_directories() {
    let log = |dir: &str| {
        format!(
            "     Running `CARGO_BIN_EXE_my-app={dir}/my-app CARGO_PKG_NAME=app CARGO_PKG_VERSION=1.0.0 CARGO_TARGET_TMPDIR={dir}/tmp rustc --test tests/a.rs`\n"
        )
    };
    let a = units(&parse(&log("/a")).expect("parsed")).expect("units");
    let b = units(&parse(&log("/b")).expect("parsed")).expect("units");
    assert_eq!(a, b);
    assert_eq!(a[0].env["CARGO_TARGET_TMPDIR"], "<CARGO_TARGET_TMPDIR>");
    assert_eq!(a[0].env["CARGO_BIN_EXE_my-app"], "my-app");
    let wrong = log("/a").replace("/my-app", "/my_app-123");
    assert_ne!(a, units(&parse(&wrong).expect("parsed")).expect("units"));
}

#[test]
fn doctests_are_keyed_by_their_library_and_listing_them_is_left_out() {
    let log = |dir: &str, extra: &str| {
        format!(
            "     Running `CARGO_PKG_NAME=dep CARGO_PKG_VERSION=1.0.0 CARGO_MANIFEST_DIR={dir}/dep rustc --crate-name dep dep/src/lib.rs --crate-type lib -C extra-filename=-1 --out-dir {dir}/t`
     Running `CARGO_PKG_NAME=dep CARGO_PKG_VERSION=1.0.0 CARGO_MANIFEST_DIR={dir}/dep rustdoc --edition=2021 --crate-type lib --crate-name dep --test dep/src/lib.rs --test-run-directory {dir}/dep{extra} --extern dep={dir}/t/libdep-1.rlib --error-format human`
"
        )
    };
    let cargo = units(&parse(&log("/a", " --test-args --list")).expect("parsed")).expect("units");
    let baseline = units(&parse(&log("/b", "")).expect("parsed")).expect("units");
    assert_eq!(cargo, baseline);
    assert_eq!(cargo[1].key, "dep@1.0.0 doctest dep/src/lib.rs");
    assert_eq!(
        cargo[1].args.iter().map(String::as_str).collect::<Vec<_>>(),
        [
            "--crate-name dep",
            "--crate-type lib",
            "--edition 2021",
            "--extern dep=<dep@1.0.0 lib dep/src/lib.rs>",
            "--test",
            "--test-run-directory <dep@1.0.0>",
            "dep/src/lib.rs",
        ]
    );
}

#[test]
fn normalization_replaces_nested_directories_before_their_parents() {
    let log = "     Running `CARGO_MANIFEST_DIR=/ws CARGO_PKG_NAME=root CARGO_PKG_VERSION=1.0.0 rustc src/lib.rs`
     Running `CARGO_MANIFEST_DIR=/ws/sub CARGO_PKG_NAME=sub CARGO_PKG_VERSION=1.0.0 SEARCH=/ws/sub/a:/ws/b:/ws/sub/c rustc /ws/sub/src/lib.rs`
";
    let units = units(&parse(log).expect("parsed")).expect("units");
    assert_eq!(units[0].env["CARGO_MANIFEST_DIR"], "<root@1.0.0>");
    assert_eq!(units[1].env["CARGO_MANIFEST_DIR"], "<sub@1.0.0>");
    assert_eq!(
        units[1].env["SEARCH"],
        "<sub@1.0.0>/a:<root@1.0.0>/b:<sub@1.0.0>/c"
    );
}
