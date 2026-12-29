use std::fmt::Write as _;

use baseline_compare::Build;

const GROUPS: usize = 25;
const GROUP_SIZE: usize = 8;
const UNITS: usize = GROUPS * (GROUP_SIZE + 3);

const PLAIN: u8 = 0;
const STD: u8 = 1;

fn library(hash: &str, index: usize, variant: u8) -> String {
    format!("libpkg_{index}-{hash}{index:04x}{variant}.rlib")
}

fn workspace_log(root: &str, hash: &str, reverse: bool) -> String {
    let mut log = String::new();
    let target = format!("{root}/target/release");
    let deps = format!("{target}/deps");
    let dependency = |index: usize, variant: u8| {
        format!(
            " --extern pkg_{index}={deps}/{}",
            library(hash, index, variant)
        )
    };
    for index in 0..GROUPS * GROUP_SIZE {
        let package = format!("pkg-{index}");
        let dir = format!("{root}/crates/{package}");
        let env = format!(
            "CARGO_MANIFEST_DIR={dir} CARGO_PKG_NAME={package} CARGO_PKG_VERSION=1.0.0 \
             CARGO_PKG_DESCRIPTION='Workspace package {index}'"
        );
        writeln!(log, "   Compiling {package} v1.0.0 ({dir})").unwrap();
        let mut out_dir = String::new();
        if index % GROUP_SIZE == 1 {
            let build = format!("{target}/build/{package}-{hash}{index:04x}2");
            let out = format!("{target}/build/{package}-{hash}{index:04x}3/out");
            let build_dep = dependency(index - 1, STD);
            writeln!(
                log,
                "     Running `{env} rustc --crate-name build_script_build --edition=2024 \
                 {dir}/build.rs --crate-type bin -C extra-filename=-{hash}{index:04x}2 \
                 --out-dir {build} -L dependency={deps}{build_dep}`"
            )
            .unwrap();
            writeln!(
                log,
                "     Running `{env} OUT_DIR={out} OPT_LEVEL=3 PROFILE=release \
                 {build}/build-script-build`"
            )
            .unwrap();
            out_dir = format!(" OUT_DIR={out}");
        }
        let dep = index
            .checked_sub(1)
            .map(|i| dependency(i, PLAIN))
            .unwrap_or_default();
        let mut variants = vec![(PLAIN, "")];
        if index % GROUP_SIZE == 0 {
            variants.push((STD, " --cfg 'feature=\"std\"'"));
            if reverse {
                variants.reverse();
            }
        }
        for (variant, cfg) in variants {
            let id = format!("{hash}{index:04x}{variant}");
            writeln!(
                log,
                "     Running `{env}{out_dir} rustc --crate-name pkg_{index} --edition=2024 \
                 {dir}/src/lib.rs --crate-type lib --emit=dep-info,metadata,link -C opt-level=3 \
                 -C metadata={id} -C extra-filename=-{id}{cfg} --out-dir {deps} \
                 -L dependency={deps}{dep}`"
            )
            .unwrap();
        }
    }
    log
}

#[test]
fn compare_workspace_logs() {
    let cargo = workspace_log("/cargo", "aaaa", false);
    let baseline = workspace_log("/baseline", "bbbb", true);
    let wrong = baseline.replacen(&library("bbbb", 0, STD), &library("bbbb", 0, PLAIN), 1);
    let (cargo, report) = baseline_perf::section(|| {
        let cargo = Build::parse(&cargo).expect("cargo log");
        let baseline = Build::parse(&wrong).expect("baseline log");
        let report = cargo.compare(&baseline);
        (cargo, report)
    });
    assert_eq!((report.matching, report.differences), (UNITS - 1, 1));
    assert_eq!(
        report.text,
        "pkg-1@1.0.0 bin <pkg-1@1.0.0>/build.rs\n  \
         - --extern pkg_0=<pkg-0@1.0.0 lib <pkg-0@1.0.0>/src/lib.rs features=[\"std\"]>\n  \
         + --extern pkg_0=<pkg-0@1.0.0 lib <pkg-0@1.0.0>/src/lib.rs features=[]>\n"
    );

    let baseline = Build::parse(&baseline).expect("corrected baseline log");
    let report = cargo.compare(&baseline);
    assert_eq!((report.matching, report.differences), (UNITS, 0));
    assert_eq!(report.text, "");
}
