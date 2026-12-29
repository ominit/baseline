use crate::Build;

fn fixture(host: &str, target: &str) -> String {
    let paths = ["/b", "/c", "/a"]
        .map(|out| format!("-L native={out}/fallback -L native={out}/primary"))
        .join(" ");
    format!(
        "Running `CARGO_PKG_NAME=beta CARGO_PKG_VERSION=1 OUT_DIR=/a build-script-build`
Running `CARGO_PKG_NAME=alpha CARGO_PKG_VERSION=1 OPT_LEVEL=0 OUT_DIR={host} build-script-build`
Running `CARGO_PKG_NAME=alpha CARGO_PKG_VERSION=1 OPT_LEVEL=1 OUT_DIR={target} build-script-build`
Running `CARGO_PKG_NAME=alpha CARGO_PKG_VERSION=1 OUT_DIR={target} rustdoc --test lib.rs {paths} -L dependency=/deps`
"
    )
}

#[test]
fn only_generated_doctests_can_follow_different_hash_orders() {
    let cargo = fixture("/b", "/c");
    let baseline = fixture("/c", "/b");
    let strict = Build::parse(&cargo).expect("cargo");
    assert_eq!(
        strict
            .compare(&Build::parse(&baseline).expect("baseline"))
            .differences,
        1
    );

    let generated = Build::parse_generated(&cargo).expect("cargo");
    let other = Build::parse_generated(&baseline).expect("baseline");
    assert_eq!(generated.compare(&other).matching, 4);
    let wrong = baseline.replace("OUT_DIR=/b rustdoc", "OUT_DIR=/c rustdoc");
    assert_eq!(
        generated
            .compare(&Build::parse_generated(&wrong).expect("baseline"))
            .differences,
        1
    );
}

#[test]
fn generated_doctests_require_every_directory_in_physical_order_per_package() {
    let log = fixture("/c", "/b");
    let paths = "-L native=/b/fallback -L native=/b/primary";
    for wrong in [
        log.replace(paths, ""),
        log.replace(paths, &format!("{paths} {paths}")),
        log.replace(paths, "-L native=/b/primary -L native=/b/fallback"),
        log.replace("/b/", "/other/"),
        log.replace("/b/", "/tmp/")
            .replace("/c/", "/b/")
            .replace("/tmp/", "/c/"),
        log.replace("/a/", "/tmp/")
            .replace("/b/", "/a/")
            .replace("/tmp/", "/b/"),
    ] {
        let error = Build::parse_generated(&wrong).err().expect("invalid paths");
        assert!(error.contains("search path"), "{error}");
    }
}
