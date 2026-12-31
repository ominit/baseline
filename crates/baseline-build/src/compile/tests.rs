use std::path::Path;

use serde_json::json;

use super::{
    allows_unused_pub, applies_to, assertion_args, codegen_args, configure_outputs, doctest_paths,
    files, has_link_directives, library_paths, proc_macro_env, record_runtime_dirs, search_paths,
    strip_args,
};
use crate::host::DYLIB_PATH;
use crate::info::Dep;
use crate::output::LinkArgTarget;
use crate::process::Process;
use crate::unit::{Kind, Mode, Target};

fn release() -> serde_json::Value {
    json!({"debug_assertions": false, "debuginfo": 0, "lto": "false", "opt_level": "3",
           "overflow_checks": false, "panic": "unwind", "rpath": false,
           "strip": {"resolved": {"Named": "debuginfo"}}, "trim_paths": "none"})
}

#[test]
fn profiles_become_codegen_flags_like_cargo_passes_them() {
    let embed = ["embed-bitcode=no".to_owned()];
    assert_eq!(
        codegen_args(&release(), &embed).expect("flags"),
        ["-C", "opt-level=3", "-C", "embed-bitcode=no"]
    );
    let mut dev = release();
    dev["opt_level"] = "0".into();
    dev["debuginfo"] = "line-tables-only".into();
    dev["codegen_units"] = 1.into();
    dev["panic"] = "abort".into();
    assert_eq!(
        codegen_args(&dev, &["lto".to_owned()]).expect("flags"),
        [
            "-C",
            "panic=abort",
            "-C",
            "lto",
            "-C",
            "codegen-units=1",
            "-C",
            "debuginfo=line-tables-only"
        ]
    );
    dev["trim_paths"] = "all".into();
    assert!(codegen_args(&dev, &embed).is_err());
}

#[test]
fn assertions_are_only_passed_where_they_differ_from_the_opt_level() {
    let mut profile = release();
    assert!(assertion_args(&profile).is_empty());
    profile["overflow_checks"] = true.into();
    assert_eq!(assertion_args(&profile), ["-C", "overflow-checks=on"]);
    profile["opt_level"] = "0".into();
    assert_eq!(
        assertion_args(&profile),
        ["-C", "debug-assertions=off", "-C", "overflow-checks=on"]
    );
    profile["debug_assertions"] = true.into();
    assert!(assertion_args(&profile).is_empty());
}

#[test]
fn only_named_strip_settings_are_passed() {
    assert_eq!(strip_args(&release()), ["-C", "strip=debuginfo"]);
    assert!(strip_args(&json!({"strip": {"deferred": "None"}})).is_empty());
}

fn target(kind: Kind, name: &str, crate_types: &[&str]) -> Target {
    Target {
        kind,
        name: name.to_owned(),
        crate_types: crate_types.iter().map(|kind| (*kind).to_owned()).collect(),
        path: String::new(),
        edition: "2021".to_owned(),
    }
}

#[test]
fn link_arguments_reach_the_targets_they_name() {
    let tool = target(Kind::Bin, "tool", &["bin"]);
    let lib = target(Kind::Lib, "lib", &["cdylib", "rlib"]);
    assert!(applies_to(
        &LinkArgTarget::SingleBin("tool".to_owned()),
        &tool,
        false
    ));
    assert!(!applies_to(
        &LinkArgTarget::SingleBin("other".to_owned()),
        &tool,
        false
    ));
    assert!(applies_to(&LinkArgTarget::Cdylib, &lib, false));
    assert!(!applies_to(&LinkArgTarget::Cdylib, &lib, true));
    assert!(!applies_to(&LinkArgTarget::Bin, &lib, false));
    assert!(applies_to(&LinkArgTarget::All, &lib, true));
}

#[test]
fn only_library_tests_allow_unused_public_items() {
    let lib = target(Kind::Lib, "lib", &["lib"]);
    assert!(allows_unused_pub(&lib, true));
    assert!(allows_unused_pub(
        &target(Kind::Lib, "macros", &["proc-macro"]),
        true
    ));
    assert!(!allows_unused_pub(&lib, false));
    for kind in [Kind::Bin, Kind::Test, Kind::Bench, Kind::Example] {
        assert!(!allows_unused_pub(&target(kind, "tool", &["bin"]), true));
    }
}

#[test]
fn only_libraries_without_embedded_metadata_emit_a_sidecar() {
    let outputs = |target: &Target, mode, embed| {
        let mut rustc = Process::new("rustc", ".".into());
        let separate = configure_outputs(&mut rustc, target, mode, embed);
        (separate, rustc.args)
    };
    let link = (false, vec!["--emit=dep-info,link".to_owned()]);
    let separate = (
        true,
        vec![
            "--emit=dep-info,metadata,link".to_owned(),
            "-Z".to_owned(),
            "embed-metadata=no".to_owned(),
        ],
    );
    for lib in [
        target(Kind::Lib, "lib", &["lib"]),
        target(Kind::Lib, "lib", &["rlib"]),
        target(Kind::Lib, "lib", &["dylib"]),
        target(Kind::Lib, "lib", &["cdylib", "rlib"]),
        target(Kind::Example, "example", &["rlib", "staticlib"]),
    ] {
        assert_eq!(outputs(&lib, Mode::Build, true), link);
        assert_eq!(outputs(&lib, Mode::Build, false), separate);
        assert_eq!(outputs(&lib, Mode::Test, false), link);
    }
    for other in [
        target(Kind::Lib, "macros", &["proc-macro"]),
        target(Kind::Lib, "ffi", &["cdylib", "staticlib"]),
        target(Kind::Bin, "tool", &["bin"]),
    ] {
        assert_eq!(outputs(&other, Mode::Build, false), link);
    }
}

#[test]
fn files_are_named_like_rustc_names_them() {
    let out = Path::new("/out");
    let lib = target(Kind::Lib, "my-lib", &["cdylib", "rlib"]);
    assert_eq!(
        files(&lib, false, out, "h"),
        [
            ("cdylib".to_owned(), out.join("libmy_lib-h.so")),
            ("rlib".to_owned(), out.join("libmy_lib-h.rlib")),
        ]
    );
    assert_eq!(
        files(&lib, true, out, "h"),
        [("bin".to_owned(), out.join("my_lib-h"))]
    );
}

fn dep(out: &str, info: serde_json::Value) -> Dep {
    Dep {
        key: out.into(),
        out: out.into(),
        info,
    }
}

#[test]
fn build_scripts_load_rust_dylibs_through_rlibs_and_only_internal_native_dirs() {
    let mut leaf = dep("leaf", json!({}));
    let dylib = target(Kind::Lib, "leaf", &["dylib"]);
    record_runtime_dirs(&mut leaf.info, &dylib, Some(Path::new(&leaf.out)), &[], &[]);
    let mut bridge = dep("bridge", json!({}));
    let rlib = target(Kind::Lib, "bridge", &["rlib"]);
    record_runtime_dirs(&mut bridge.info, &rlib, None, &[&leaf], &[]);
    let runs = [dep(
        "run",
        json!({
            "packageName": "leaf",
            "outDir": "run/out",
            "libraryPaths": ["native=run/out/lib", "native=run/outside", "native=/shared"],
        }),
    )];
    let script = target(Kind::BuildScript, "build", &["bin"]);
    for deps in [vec![&leaf], vec![&bridge], vec![&bridge, &leaf]] {
        let mut info = json!({});
        record_runtime_dirs(&mut info, &script, None, &deps, &library_paths(&runs));
        assert_eq!(info["dylibDirs"], json!(["leaf"]));
        assert_eq!(info["nativeDirs"], json!(["run/out/lib"]));
    }
}

#[test]
fn rustc_loads_proc_macros_with_their_internal_native_libraries() {
    let runs = [dep(
        "run",
        json!({
            "packageName": "macros",
            "outDir": "run/out",
            "libraryPaths": ["native=run/out/lib", "native=/shared"],
        }),
    )];
    let mut macros = dep("macros", json!({"procMacro": true}));
    let target = target(Kind::Lib, "macros", &["proc-macro"]);
    record_runtime_dirs(&mut macros.info, &target, None, &[], &library_paths(&runs));

    let mut rustc = Process::new("rustc", ".".into());
    rustc.env(DYLIB_PATH, "existing");
    let script = dep("script", json!({"nativeDirs": ["script/out"]}));
    proc_macro_env(&mut rustc, &[&script, &macros]).unwrap();
    assert_eq!(rustc.env[DYLIB_PATH], "existing:run/out/lib");
}

#[test]
fn only_link_directives_need_to_reach_dependents() {
    let mut run = dep(
        "run",
        json!({
            "cfgs": ["configured"],
            "env": [["VERSION", "1"]],
            "metadata": [["include", "out/include"]],
            "libraryPaths": [],
            "libraryLinks": [],
            "linkerArgs": [],
        }),
    );
    assert!(!has_link_directives(&run));
    for (key, values) in [
        ("libraryPaths", json!(["native=out/lib"])),
        ("libraryLinks", json!(["static=helper"])),
        ("linkerArgs", json!([["cdylib", "-Wl,--as-needed"]])),
    ] {
        run.info[key] = values;
        assert!(has_link_directives(&run));
        run.info[key] = json!([]);
    }
}

#[test]
fn search_paths_keep_the_first_occurrence_in_dependency_order() {
    let lib = dep("lib", json!({"searchPaths": ["shared", "other"]}));
    let other = dep("other", json!({"searchPaths": ["shared", "last"]}));
    let script = dep("script", json!({"kind": "build-script"}));
    let proc_macro = dep("macro", json!({"procMacro": true, "searchPaths": ["host"]}));
    assert_eq!(
        search_paths(&[&lib, &script, &proc_macro, &other]),
        ["lib", "shared", "other", "macro", "last"]
    );
}

#[test]
fn doctests_order_native_paths_by_package_not_store_hash() {
    let script = |package: &str, out: &str| Dep {
        key: package.into(),
        out: out.into(),
        info: json!({
            "packageName": package,
            "outDir": out,
            "libraryPaths": [
                format!("native={out}/primary"),
                format!("native={out}/fallback"),
                "native=shared",
            ],
        }),
    };
    let scripts = [script("beta", "aaa"), script("alpha", "zzz")];
    let paths = library_paths(&scripts);
    assert_eq!(paths[0].value, "native=aaa/primary");
    assert_eq!(paths[1].value, "native=aaa/fallback");
    assert_eq!(
        doctest_paths(&paths),
        [
            "native=zzz/fallback",
            "native=zzz/primary",
            "native=aaa/fallback",
            "native=aaa/primary",
            "native=shared",
        ]
    );
}
