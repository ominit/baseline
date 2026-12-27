use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use serde_json::{Value, json};

const UNITS: usize = 560;
const DIRECT: usize = 24;
const SCRIPTS: usize = 65;

fn write(path: &Path, text: &str) {
    fs::create_dir_all(path.parent().expect("a parent")).expect("created");
    fs::write(path, text).expect("written");
}

fn record(out: &Path, info: &Value) {
    write(
        &out.join("nix-support/baseline-unit.json"),
        &info.to_string(),
    );
}

fn output(root: &Path, name: &str) -> PathBuf {
    root.join(format!("store/{:032}-{name}", 0))
}

fn library(root: &Path, index: usize) -> Value {
    let name = format!("dependency_{index}");
    let out = output(root, &name);
    let paths: Vec<PathBuf> = (0..index)
        .step_by(UNITS / 70)
        .map(|index| output(root, &format!("dependency_{index}")))
        .collect();
    let scripts: Vec<PathBuf> = (index % 4..SCRIPTS)
        .step_by(4)
        .map(|index| output(root, &format!("script_{index}")))
        .collect();
    json!({
        "package": format!("{name}@1.0.0"), "packageName": name, "kind": "lib", "name": name,
        "crateName": name, "forHost": false, "procMacro": false,
        "linkable": [out.join(format!("lib{name}.rlib"))],
        "files": [["lib", out.join(format!("lib{name}.rlib"))]],
        "searchPaths": paths, "toLink": scripts, "testEnv": {},
    })
}

fn workspace(root: &Path) -> PathBuf {
    write(
        &root.join("app/Cargo.toml"),
        "[package]\nname = \"app\"\nversion = \"1.0.0\"\nedition = \"2024\"\n",
    );
    write(&root.join("app/src/lib.rs"), "");
    let rustc = root.join("bin/rustc");
    write(&rustc, "#!/bin/sh\n");
    fs::set_permissions(&rustc, fs::Permissions::from_mode(0o755)).expect("executable");
    write(
        &root.join("config.toml"),
        &format!(
            "[env]\nPATH = {{ value = {:?}, force = true }}\n",
            root.join("bin")
        ),
    );
    write(
        &root.join("host.json"),
        &json!({"triple": "x86_64-unknown-linux-gnu", "nightly": false, "cfgs": "unix",
                "rustflags": [], "targetLibdir": "/lib"})
        .to_string(),
    );
    for index in 0..SCRIPTS {
        let name = format!("script_{index}");
        let out = output(root, &name);
        record(
            &out,
            &json!({"package": format!("{name}@1.0.0"), "packageName": name, "kind": "run",
                    "outDir": out.join("out"), "libraryPaths": [], "libraryLinks": [],
                    "linkerArgs": [], "cfgs": [], "checkCfgs": [], "env": []}),
        );
    }
    let mut deps = serde_json::Map::new();
    for index in UNITS - DIRECT..UNITS {
        let name = format!("dependency_{index}");
        let out = output(root, &name);
        record(&out, &library(root, index));
        deps.insert(format!("{name}@1.0.0 lib"), json!(out));
    }
    let unit = root.join("unit.json");
    write(
        &unit,
        &json!({"key": "app lib", "entry": {"profile": "release-0"},
                "profile": {"opt_level": "3"}, "dir": root.join("app"), "root": root,
                "primary": true, "config": root.join("config.toml"), "deps": deps})
        .to_string(),
    );
    unit
}

#[test]
fn compile_unit_with_many_dependencies() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let root = dir.path();
    let unit = workspace(root);
    let host = root.join("host.json");
    let outputs: Vec<_> = (0..30)
        .map(|index| root.join(format!("out-{index}")))
        .collect();
    baseline_perf::section(|| {
        for out in &outputs {
            baseline_build::build(&unit, &host, out).expect("compiled");
        }
    });
    for out in outputs {
        assert!(out.join("nix-support/baseline-unit.json").is_file());
    }
}
