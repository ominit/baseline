use std::fs;

use baseline_gen::{audit, generate, write};

#[test]
fn render_large_workspace() {
    const MEMBERS: usize = 200;
    let workspace = generate(0, MEMBERS);
    let dir = tempfile::tempdir().expect("temporary workspace");
    let root = dir.path();
    baseline_perf::section(|| write(root, &workspace, "github:example/baseline"))
        .expect("rendered");

    for index in 0..MEMBERS {
        let member = root.join(format!("crates/crate-{index:04}"));
        assert!(member.join("Cargo.toml").is_file());
        assert!(member.join("src/lib.rs").is_file());
    }
    let tests = fs::read_to_string(root.join("crates/crate-0199/src/tests.rs")).expect("tests");
    assert!(tests.contains(r#"crate_0166::report(), "features=default,f0,f1,f2 "#));
    assert!(tests.contains(r#"crate_0069::report!().to_owned(), "features=default,f0 "#));
    let report = audit(root).expect("audited");
    assert!(report.unsupported.is_empty(), "{:?}", report.unsupported);
}
