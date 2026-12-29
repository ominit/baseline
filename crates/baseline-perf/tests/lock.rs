use std::fmt::Write as _;
use std::fs;
use std::path::Path;

use baseline_lock::lock::{Graphs, Sources, plan};
use serde_json::json;

const PACKAGES: usize = 60;
const MANIFESTS: usize = 150;
const DIRS: usize = 2000;
const URL: &str = "https://example.com/repo";
const REV: &str = "0123456789abcdef0123456789abcdef01234567";

fn write(path: &Path, text: &str) {
    fs::create_dir_all(path.parent().expect("a parent")).expect("created");
    fs::write(path, text).expect("written");
}

fn package(dir: &Path, name: &str) {
    write(
        &dir.join("Cargo.toml"),
        &format!("[package]\nname = \"{name}\"\nversion = \"1.0.0\"\nedition = \"2024\"\n"),
    );
    write(&dir.join("src/lib.rs"), "");
}

fn workspace(root: &Path) {
    let source = format!("git+{URL}?rev={REV}#{REV}");
    let mut manifest = "[package]\nname = \"app\"\nversion = \"1.0.0\"\nedition = \"2024\"\n\n\
                        [dependencies]\n"
        .to_owned();
    let mut packages = String::new();
    let mut names = String::new();
    for index in 0..PACKAGES {
        let name = format!("package-{index:03}");
        let _ = writeln!(manifest, "{name} = {{ git = \"{URL}\", rev = \"{REV}\" }}");
        let _ = write!(
            packages,
            "\n[[package]]\nname = \"{name}\"\nversion = \"1.0.0\"\nsource = \"{source}\"\n"
        );
        let _ = writeln!(names, " \"{name}\",");
        let vendored = root.join("vendor").join(&name);
        package(&vendored, &name);
        write(
            &vendored.join(".cargo-checksum.json"),
            "{\"files\":{},\"package\":null}",
        );
    }
    write(&root.join("app/Cargo.toml"), &manifest);
    write(&root.join("app/src/lib.rs"), "");
    write(
        &root.join("app/Cargo.lock"),
        &format!(
            "version = 4\n\n[[package]]\nname = \"app\"\nversion = \"1.0.0\"\n\
             dependencies = [\n{names}]\n{packages}"
        ),
    );
    write(
        &root.join("config.toml"),
        &format!(
            "[source.\"git+{URL}?rev={REV}\"]\ngit = \"{URL}\"\nrev = \"{REV}\"\n\
             replace-with = \"vendored\"\n\n[source.vendored]\ndirectory = {:?}\n",
            root.join("vendor")
        ),
    );
    let checkout = root.join("checkout");
    for index in 0..MANIFESTS {
        let name = format!("package-{index:03}");
        package(&checkout.join("crates").join(&name), &name);
    }
    for index in 0..DIRS {
        write(&checkout.join(format!("assets/{index}/file")), "");
    }
    write(
        &root.join("git.json"),
        &json!({source: checkout}).to_string(),
    );
}

#[test]
fn plan_workspace_with_git_packages() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let root = dir.path().canonicalize().expect("canonical");
    workspace(&root);
    let sources = Sources::read(&root).expect("sources");
    let app = root.join("app");
    let planned = baseline_perf::section(|| {
        plan(
            &app,
            Some(&sources),
            Graphs::Workspace {
                perf: &[],
                features: &[],
            },
        )
    })
    .expect("a plan");
    assert_eq!(
        planned["dirs"].as_object().expect("dirs").len(),
        PACKAGES + 1
    );
}
