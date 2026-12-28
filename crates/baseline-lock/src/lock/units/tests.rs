use std::collections::HashMap;
use std::fs;
use std::path::Path;

use serde_json::{Map, Value, json};

use super::{Package, graph};

const APP: &str = "path+file:///ws#app@0.1.0";
const DEP: &str = "registry+https://github.com/rust-lang/crates.io-index#dep@1.0.0";

fn packages(root: &Path) -> HashMap<String, Package> {
    let package = |key: &str, name: &str, dir: &str| Package {
        key: key.to_owned(),
        name: name.to_owned(),
        edition: "2021".to_owned(),
        dir: root.join(dir),
    };
    HashMap::from([
        (APP.to_owned(), package("app", "app", "app")),
        (DEP.to_owned(), package("dep@1.0.0", "dep", "dep")),
    ])
}

fn workspace() -> tempfile::TempDir {
    let dir = tempfile::tempdir().expect("a temporary directory");
    for file in [
        "app/src/main.rs",
        "app/build.rs",
        "dep/src/lib.rs",
        "dep/build.rs",
        "dep/lib.rs",
    ] {
        let path = dir.path().join(file);
        fs::create_dir_all(path.parent().expect("a parent")).expect("created");
        fs::write(path, "").expect("written");
    }
    dir
}

fn unit(root: &Path, package: &str, kind: &str, name: &str, path: &str) -> Value {
    let crate_type = if kind == "lib" { "lib" } else { "bin" };
    json!({
        "pkg_id": package,
        "target": {"kind": [kind], "crate_types": [crate_type], "name": name,
                   "src_path": root.join(path), "edition": "2021"},
        "profile": {"name": "release", "opt_level": "3", "codegen_backend": null},
        "platform": null,
        "mode": "build",
        "features": [],
        "dependencies": [],
    })
}

fn depend(unit: &mut Value, index: usize, extern_crate_name: &str) {
    unit["dependencies"]
        .as_array_mut()
        .expect("dependencies")
        .push(
            json!({"index": index, "extern_crate_name": extern_crate_name,
                     "public": false, "noprelude": false, "nounused": false}),
        );
}

/// An app with a build script that depends on `dep`, which the app also depends on with other
/// features.
fn build(root: &Path) -> Value {
    let mut app = unit(root, APP, "bin", "app", "app/src/main.rs");
    let mut compile = unit(
        root,
        APP,
        "custom-build",
        "build-script-build",
        "app/build.rs",
    );
    let mut run = unit(
        root,
        APP,
        "custom-build",
        "build-script-build",
        "app/build.rs",
    );
    run["mode"] = "run-custom-build".into();
    let host_dep = unit(root, DEP, "lib", "dep", "dep/src/lib.rs");
    let mut dep = unit(root, DEP, "lib", "dep", "dep/src/lib.rs");
    dep["features"] = json!(["std"]);
    depend(&mut app, 2, "build_script_build");
    depend(&mut app, 4, "dep");
    depend(&mut compile, 3, "dep");
    depend(&mut run, 1, "build_script_build");
    json!({"version": 1, "units": [app, compile, run, host_dep, dep], "roots": [0]})
}

#[test]
fn units_are_keyed_by_package_target_mode_and_whether_they_run_in_the_build() {
    let dir = workspace();
    let root = dir.path().canonicalize().expect("canonical");
    let mut profiles = Map::new();
    let graph = graph(&build(&root), &packages(&root), &mut profiles).expect("a graph");
    let keys: Vec<&String> = graph["units"].as_object().expect("units").keys().collect();
    assert_eq!(
        keys,
        [
            "app bin:app",
            "app build-script",
            "app build-script run",
            "dep@1.0.0 lib",
            "dep@1.0.0 lib host",
        ]
    );
    assert_eq!(graph["roots"], json!(["app bin:app"]));
    assert_eq!(
        graph["units"]["app bin:app"]["deps"],
        json!(["app build-script run", "dep@1.0.0 lib"])
    );
    assert_eq!(graph["units"]["dep@1.0.0 lib"]["features"], json!(["std"]));
}

#[test]
fn what_cargo_assumes_is_left_out() {
    let dir = workspace();
    let root = dir.path().canonicalize().expect("canonical");
    let mut units = build(&root);
    let mut profiles = Map::new();
    let packages = packages(&root);
    let default = graph(&units, &packages, &mut profiles).expect("a graph");
    assert_eq!(
        default["units"]["dep@1.0.0 lib"],
        json!({"profile": "release-142374a2", "features": ["std"]})
    );
    assert_eq!(
        default["units"]["app build-script run"],
        json!({"profile": "release-142374a2", "deps": ["app build-script"]})
    );

    units["units"][4]["target"]["name"] = "renamed".into();
    units["units"][4]["target"]["crate_types"] = json!(["cdylib", "rlib"]);
    units["units"][4]["target"]["src_path"] = root.join("dep/lib.rs").to_string_lossy().into();
    units["units"][4]["target"]["edition"] = "2018".into();
    units["units"][0]["dependencies"][1]["extern_crate_name"] = "other".into();
    let changed = graph(&units, &packages, &mut profiles).expect("a graph");
    assert_eq!(
        changed["units"]["dep@1.0.0 lib"],
        json!({"profile": "release-142374a2", "features": ["std"], "name": "renamed",
               "crateTypes": ["cdylib", "rlib"], "path": "lib.rs", "edition": "2018"})
    );
    assert_eq!(
        changed["units"]["app bin:app"]["externs"],
        json!({"dep@1.0.0 lib": "other"})
    );
}

#[test]
fn units_with_the_same_settings_share_a_profile() {
    let dir = workspace();
    let root = dir.path().canonicalize().expect("canonical");
    let mut units = build(&root);
    units["units"][3]["profile"]["opt_level"] = "0".into();
    let mut profiles = Map::new();
    let graph = graph(&units, &packages(&root), &mut profiles).expect("a graph");
    assert_eq!(
        profiles,
        json!({
            "release-142374a2": {"opt_level": "3"},
            "release-7d0a6a0b": {"opt_level": "0"},
        })
        .as_object()
        .expect("an object")
        .clone()
    );
    assert_eq!(
        graph["units"]["dep@1.0.0 lib host"]["profile"],
        "release-7d0a6a0b"
    );
}

#[test]
fn whether_units_build_incrementally_is_left_out() {
    let dir = workspace();
    let root = dir.path().canonicalize().expect("canonical");
    let mut units = build(&root);
    units["units"][3]["profile"]["incremental"] = true.into();
    units["units"][4]["profile"]["incremental"] = false.into();
    let mut profiles = Map::new();
    graph(&units, &packages(&root), &mut profiles).expect("a graph");
    assert_eq!(
        profiles,
        json!({"release-142374a2": {"opt_level": "3"}})
            .as_object()
            .expect("an object")
            .clone()
    );
}

#[test]
fn doctests_are_units_that_depend_on_their_library() {
    let dir = workspace();
    let root = dir.path().canonicalize().expect("canonical");
    let mut units = build(&root);
    let mut doctest = units["units"][4].clone();
    doctest["mode"] = "doctest".into();
    depend(&mut doctest, 4, "dep");
    units["units"].as_array_mut().expect("units").push(doctest);
    units["roots"] = json!([0, 5]);
    let graph = graph(&units, &packages(&root), &mut Map::new()).expect("a graph");
    assert_eq!(
        graph["roots"],
        json!(["app bin:app", "dep@1.0.0 lib doctest"])
    );
    assert_eq!(
        graph["units"]["dep@1.0.0 lib doctest"],
        json!({"profile": "release-142374a2", "features": ["std"], "deps": ["dep@1.0.0 lib"]})
    );
}

#[test]
fn units_that_would_share_a_key_are_an_error() {
    let dir = workspace();
    let root = dir.path().canonicalize().expect("canonical");
    let mut units = build(&root);
    let mut other = units["units"][4].clone();
    other["features"] = json!(["alloc"]);
    units["units"].as_array_mut().expect("units").push(other);
    assert!(graph(&units, &packages(&root), &mut Map::new()).is_err());
}

#[test]
fn a_proc_macro_member_and_its_host_build_use_separate_build_script_runs() {
    let dir = workspace();
    let root = dir.path().canonicalize().expect("canonical");
    let mut app = unit(&root, APP, "bin", "app", "app/src/main.rs");
    let mut dependency = unit(&root, DEP, "proc-macro", "dep", "dep/src/lib.rs");
    dependency["target"]["crate_types"] = json!(["proc-macro"]);
    let mut member = dependency.clone();
    dependency["profile"]["opt_level"] = "0".into();
    let mut compile = unit(
        &root,
        DEP,
        "custom-build",
        "build-script-build",
        "dep/build.rs",
    );
    compile["profile"]["opt_level"] = "0".into();
    let mut host_run = compile.clone();
    host_run["mode"] = "run-custom-build".into();
    depend(&mut host_run, 3, "build_script_build");
    let mut member_run = host_run.clone();
    member_run["profile"]["opt_level"] = "3".into();
    depend(&mut app, 1, "dep");
    depend(&mut dependency, 4, "build_script_build");
    depend(&mut member, 5, "build_script_build");
    let units = json!({
        "version": 1,
        "units": [app, dependency, member, compile, host_run, member_run],
        "roots": [0, 2]
    });
    let graph = graph(&units, &packages(&root), &mut Map::new()).expect("a graph");
    assert_eq!(
        graph["units"]["app bin:app"]["deps"],
        json!(["dep@1.0.0 lib host"])
    );
    assert_eq!(graph["roots"], json!(["app bin:app", "dep@1.0.0 lib"]));
    assert_eq!(
        graph["units"]["dep@1.0.0 lib host"]["deps"],
        json!(["dep@1.0.0 build-script run host"])
    );
    assert_eq!(
        graph["units"]["dep@1.0.0 lib"]["deps"],
        json!(["dep@1.0.0 build-script run"])
    );
}

#[test]
fn units_for_another_platform_are_an_error() {
    let dir = workspace();
    let root = dir.path().canonicalize().expect("canonical");
    let mut units = build(&root);
    units["units"][0]["platform"] = "aarch64-unknown-linux-gnu".into();
    assert!(graph(&units, &packages(&root), &mut Map::new()).is_err());
}

#[test]
fn units_linked_into_a_binary_with_lto_only_carry_bitcode() {
    let dir = workspace();
    let root = dir.path().canonicalize().expect("canonical");
    let mut units = build(&root);
    for unit in units["units"].as_array_mut().expect("units") {
        unit["profile"]["lto"] = "true".into();
    }
    let graph = graph(&units, &packages(&root), &mut Map::new()).expect("a graph");
    let lto = |key: &str| graph["units"][key].get("lto").cloned();
    assert_eq!(lto("app bin:app"), Some(json!(["lto"])));
    assert_eq!(lto("dep@1.0.0 lib"), Some(json!(["linker-plugin-lto"])));
    assert_eq!(lto("app build-script"), None);
    assert_eq!(lto("dep@1.0.0 lib host"), None);
    assert_eq!(lto("app build-script run"), None);
}
