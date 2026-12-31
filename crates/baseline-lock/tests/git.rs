use std::fs;
use std::os::unix::fs::symlink;
use std::path::Path;
use std::process::Command;

fn vendor(out: &Path, version: &str, source: &str, crates: &[&str]) {
    fs::create_dir(out.join("crates")).unwrap();
    let status = Command::new(env!("CARGO_BIN_EXE_baseline-lock"))
        .arg("--vendor-git")
        .arg(out)
        .args([version, source])
        .args(crates)
        .status()
        .unwrap();
    assert!(status.success());
}

fn manifest(dir: &Path) -> toml::Table {
    fs::read_to_string(dir.join("Cargo.toml"))
        .unwrap()
        .parse()
        .unwrap()
}

#[test]
fn git_crates_keep_their_workspace_and_relative_files() {
    let temp = tempfile::tempdir().unwrap();
    let out = temp.path();
    let checkout = out.join("checkout");
    let nested = checkout.join("nested dir");
    let child = nested.join("lib\n");
    let explicit = nested.join("other");
    fs::create_dir_all(&child).unwrap();
    fs::create_dir_all(&explicit).unwrap();
    let root = "[package]\nname = 'root'\n[workspace]\n[workspace.package]\nversion = '1.0.0'\n";
    fs::write(checkout.join("Cargo.toml"), root).unwrap();
    fs::write(
        nested.join("Cargo.toml"),
        "[workspace]\n[workspace.package]\nversion = '2.0.0'",
    )
    .unwrap();
    fs::write(nested.join("asset"), "value").unwrap();
    fs::write(
        child.join("Cargo.toml"),
        "[package]\nname = 'child'\nversion.workspace = true",
    )
    .unwrap();
    fs::write(
        explicit.join("Cargo.toml"),
        "[package]\nname = 'other'\nversion.workspace = true\nworkspace = '../..'",
    )
    .unwrap();
    vendor(
        out,
        "4",
        "git+https://example.com/repo#abc",
        &["root@1.0.0", "child@2.0.0", "other@1.0.0"],
    );

    let crates = out.join("crates");
    assert_eq!(
        fs::read_to_string(crates.join("root-1.0.0/Cargo.toml")).unwrap(),
        root
    );
    for (name, workspace) in [("child-2.0.0", nested), ("other-1.0.0", checkout)] {
        let dir = crates.join(name);
        let manifest = manifest(&dir);
        assert_eq!(
            manifest["package"]["workspace"].as_str(),
            workspace.to_str()
        );
        assert_eq!(
            manifest["package"]["version"]["workspace"].as_bool(),
            Some(true)
        );
        assert_eq!(fs::read_to_string(dir.join("../asset")).unwrap(), "value");
        assert_eq!(
            fs::read_to_string(dir.join(".cargo-checksum.json")).unwrap(),
            r#"{"files":{},"package":null}"#
        );
    }
}

#[test]
fn inherited_files_follow_a_symlinked_workspace_member() {
    let temp = tempfile::tempdir().unwrap();
    let checkout = temp.path().join("checkout");
    let member = checkout.join("member");
    fs::create_dir_all(member.join("src")).unwrap();
    fs::write(member.join("src/lib.rs"), "").unwrap();
    symlink("member", checkout.join("alias")).unwrap();
    fs::write(
        checkout.join("Cargo.toml"),
        "[workspace]\nmembers = ['alias']\n[workspace.package]\nreadme = 'README.md'\nlicense-file = 'LICENSE'\n",
    )
    .unwrap();
    fs::write(
        member.join("Cargo.toml"),
        "[package]\nname = 'member'\nversion = '1.0.0'\nreadme.workspace = true\nlicense-file.workspace = true\n",
    )
    .unwrap();
    vendor(
        temp.path(),
        "4",
        "git+https://example.com/repo#abc",
        &["member@1.0.0"],
    );
    let package = &manifest(&member)["package"];
    assert_eq!(package["readme"].as_str(), Some("../README.md"));
    assert_eq!(package["license-file"].as_str(), Some("../LICENSE"));
}

#[test]
fn git_source_config_decodes_only_v4_queries() {
    for (version, kind, expected) in [
        ("3", "branch", "work%2F%2B%C3%A9&more#v1"),
        ("4", "branch", "work/+é"),
        ("4", "tag", "work/+é"),
        ("4", "rev", "work/+é"),
    ] {
        let temp = tempfile::tempdir().unwrap();
        let out = temp.path();
        let checkout = out.join("checkout");
        fs::create_dir(&checkout).unwrap();
        fs::write(checkout.join("Cargo.toml"), "[package]\nname = 'pkg'").unwrap();
        let query = if version == "3" {
            expected
        } else {
            "work%2F%2B%C3%A9"
        };
        let source = format!("git+https://example.com/repo?{kind}={query}#abc");
        vendor(out, version, &source, &["pkg@1.0.0"]);
        let config: toml::Table = fs::read_to_string(out.join("config.toml"))
            .unwrap()
            .parse()
            .unwrap();
        let entry = &config["source"][&source];
        assert_eq!(entry["git"].as_str(), Some("https://example.com/repo"));
        assert_eq!(entry[kind].as_str(), Some(expected));
        let replacement = entry["replace-with"].as_str().unwrap();
        assert_eq!(
            config["source"][replacement]["directory"].as_str(),
            out.join("crates").to_str()
        );
    }
}
