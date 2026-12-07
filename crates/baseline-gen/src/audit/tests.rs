use std::collections::BTreeSet;
use std::fs;

use super::audit;
use crate::construct::Construct;
use crate::generate::generate;
use crate::render;
use crate::rng::Rng;

#[test]
fn generated_workspaces_use_every_generated_construct_and_nothing_else() {
    let mut seen = BTreeSet::new();
    for seed in 0..40 {
        let dir = tempfile::tempdir().expect("a temporary directory");
        let workspace = generate(&mut Rng(seed), 12);
        render::write(dir.path(), &workspace, "github:example/baseline").expect("written");
        let report = audit(dir.path()).expect("audited");
        assert_eq!(report.unsupported, Vec::<String>::new(), "seed {seed}");
        seen.extend(report.constructs);
    }
    let generated: BTreeSet<Construct> = Construct::ALL
        .into_iter()
        .filter(|construct| construct.generated())
        .collect();
    assert_eq!(seen, generated);
}

#[test]
fn reports_constructs_outside_the_list() {
    let dir = tempfile::tempdir().expect("a temporary directory");
    let root = dir.path();
    fs::create_dir_all(root.join("a/src")).expect("created");
    fs::create_dir_all(root.join("a/examples")).expect("created");
    fs::write(
        root.join("Cargo.toml"),
        "[workspace]\nmembers = [\"a\"]\n\n[patch.crates-io]\nserde = { git = \"https://example.com/serde\" }\n",
    )
    .expect("written");
    fs::write(
        root.join("a/Cargo.toml"),
        "[package]\nname = \"a\"\nlinks = \"z\"\n\n[dependencies]\nserde = \"1.0.0\"\nrune = { git = \"https://example.com/rune\", rev = \"abc\" }\nrenamed = { package = \"b\", path = \"../b\" }\n",
    )
    .expect("written");

    let report = audit(root).expect("audited");
    assert_eq!(
        report.constructs,
        BTreeSet::from([
            Construct::RegistryDependency,
            Construct::GitDependency,
            Construct::GitPatch,
            Construct::PathDependency
        ])
    );
    assert_eq!(
        report.unsupported,
        [
            "a/Cargo.toml: dependencies.renamed.package",
            "a/Cargo.toml: package.links",
            "a/Cargo.toml: examples/",
        ]
    );
}
