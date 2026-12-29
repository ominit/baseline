use super::{commands, compare};

#[test]
fn externs_distinguish_build_overrides_with_the_same_features() {
    let build = |dir: &str, host: &str, target: &str, linked: &str| {
        commands(&[
            &format!(
                "rustc --crate-name dep src/lib.rs --crate-type lib -C debug-assertions=off \
                 -C extra-filename=-{host} --out-dir {dir}"
            ),
            &format!(
                "rustc --crate-name dep src/lib.rs --crate-type lib \
                 -C extra-filename=-{target} --out-dir {dir}"
            ),
            &format!("rustc build.rs --extern dep={dir}/libdep-{host}.rlib"),
            &format!("rustc src/main.rs --extern dep={dir}/libdep-{linked}.rlib"),
        ])
    };
    let cargo = build("/a", "11", "22", "22");
    let baseline = build("/b", "44", "33", "33");
    assert_eq!(compare(&cargo, &baseline).matching, 4);
    let report = compare(&cargo, &build("/b", "44", "33", "44"));
    assert_eq!((report.matching, report.differences), (3, 1));
    assert!(report.text.contains("--extern dep="));
}

#[test]
fn out_dirs_distinguish_runs_of_the_same_package() {
    let build = |root: &str, plain: &str, special: &str, selected: &str| {
        commands(&[
            &format!("rustc --crate-name build_script_build build.rs --out-dir {root}/a"),
            &format!(
                "rustc --crate-name build_script_build build.rs \
                 --cfg 'feature=\"special\"' --out-dir {root}/b"
            ),
            &format!("CARGO_CFG_FEATURE='' OUT_DIR={root}/{plain}/out {root}/a/build_script_build"),
            &format!(
                "CARGO_CFG_FEATURE=special OUT_DIR={root}/{special}/out {root}/b/build_script_build"
            ),
            &format!(
                "OUT_DIR={root}/{selected}/out rustc src/lib.rs --crate-type lib \
                 -L native={root}/{selected}/out/lib"
            ),
            &format!(
                "OUT_DIR={root}/{special}/out rustc src/lib.rs --crate-type lib \
                 --cfg 'feature=\"special\"'"
            ),
        ])
    };
    let cargo = build("/a", "11", "22", "11");
    let baseline = build("/b", "44", "33", "44");
    assert_eq!(compare(&cargo, &baseline).matching, 6);
    let report = compare(&cargo, &build("/b", "44", "33", "33"));
    assert_eq!((report.matching, report.differences), (5, 1));
    assert!(report.text.contains("- OUT_DIR="));
    assert!(report.text.contains("- -L native="));
}

#[test]
fn script_outputs_follow_the_compiled_program() {
    let plain = "rustc --crate-name build_script_build build.rs --out-dir /t/plain";
    let optimized =
        "rustc --crate-name build_script_build build.rs --out-dir /t/opt -C opt-level=3";
    let run = "OUT_DIR=/t/a/out /t/plain/build_script_build";
    let other = "OUT_DIR=/t/b/out /t/opt/build_script_build";
    let lib = "OUT_DIR=/t/a/out rustc src/lib.rs";
    let cargo = commands(&[plain, optimized, run, other, lib]);
    let reversed = commands(&[lib, other, run, optimized, plain]);
    assert_eq!(compare(&cargo, &reversed).matching, 5);
    let wrong = commands(&[
        plain,
        optimized,
        run,
        other,
        "OUT_DIR=/t/b/out rustc src/lib.rs",
    ]);
    let report = compare(&cargo, &wrong);
    assert_eq!((report.matching, report.differences), (4, 1));
    assert!(report.text.contains("- OUT_DIR="));
}

#[test]
fn equivalent_producers_still_count_once() {
    let first = "rustc --crate-name dep lib.rs -C extra-filename=-1 -C metadata=1 --out-dir /a";
    let second = "NUM_JOBS=2 rustc lib.rs --crate-name=dep -Cextra-filename=-2 --out-dir /b";
    let app = "rustc main.rs --extern dep=/a/libdep-1.rlib";
    let cargo = commands(&[
        first,
        second,
        "rustc main.rs --extern dep=/b/libdep-2.rmeta",
    ]);
    let report = compare(&cargo, &commands(&[first, app]));
    assert_eq!((report.matching, report.differences), (2, 0));
}

#[test]
fn native_search_order_distinguishes_script_profiles() {
    let host = "OPT_LEVEL=0 OUT_DIR=/host/out build-script-build";
    let target = "OPT_LEVEL=1 OUT_DIR=/target/out build-script-build";
    let build = |first: &str, second: &str| {
        commands(&[
            host,
            target,
            &format!("rustdoc --test lib.rs -L native=/{first}/out -L native=/{second}/out"),
        ])
    };
    let report = compare(&build("host", "target"), &build("target", "host"));
    assert_eq!((report.matching, report.differences), (2, 1));
    assert!(report.text.contains("- [1] -L native="));
}
