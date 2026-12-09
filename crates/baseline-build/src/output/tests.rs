use super::{LinkArgTarget, Output};

#[test]
fn both_syntaxes_are_read() {
    let output = Output::parse(
        "noise\n\
         cargo:rustc-link-lib=z\n\
         cargo::rustc-link-search=native=/lib\n\
         cargo:rustc-cfg=has_z\n\
         cargo::rustc-check-cfg=cfg(has_z)\n\
         cargo:rustc-env=VERSION=1=2\n\
         cargo:include=/include\n\
         cargo::metadata=root=/root\n\
         cargo::rustc-link-arg-bin=tool=-Wl,-z\n\
         cargo:rustc-flags=-l ssl -L/ssl/lib\n\
         cargo::rerun-if-changed=build.rs\n\
         cargo::warning=careful  \n",
    )
    .expect("parsed");
    assert_eq!(
        output,
        Output {
            library_paths: vec!["native=/lib".to_owned(), "/ssl/lib".to_owned()],
            library_links: vec!["z".to_owned(), "ssl".to_owned()],
            linker_args: vec![(
                LinkArgTarget::SingleBin("tool".to_owned()),
                "-Wl,-z".to_owned()
            )],
            cfgs: vec!["has_z".to_owned()],
            check_cfgs: vec!["cfg(has_z)".to_owned()],
            env: vec![("VERSION".to_owned(), "1=2".to_owned())],
            metadata: vec![
                ("include".to_owned(), "/include".to_owned()),
                ("root".to_owned(), "/root".to_owned()),
            ],
            warnings: vec!["careful".to_owned()],
            errors: Vec::new(),
        }
    );
}

#[test]
fn unknown_directives_are_an_error() {
    assert!(Output::parse("cargo::rustc-unknown=1\n").is_err());
    assert!(Output::parse("cargo:rustc-flags=-C opt-level=3\n").is_err());
}

#[test]
fn link_arg_targets_survive_json() {
    for target in [
        LinkArgTarget::All,
        LinkArgTarget::Cdylib,
        LinkArgTarget::Bin,
        LinkArgTarget::SingleBin("tool".to_owned()),
        LinkArgTarget::Test,
        LinkArgTarget::Bench,
        LinkArgTarget::Example,
    ] {
        let json = target.to_json();
        assert_eq!(
            LinkArgTarget::from_json(json.as_str().expect("a string")).expect("parsed"),
            target
        );
    }
}
