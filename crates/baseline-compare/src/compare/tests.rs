use std::collections::BTreeMap;

use super::compare;
use crate::unit::Unit;

fn unit(key: &str, args: &[&str], env: &[(&str, &str)]) -> Unit {
    Unit {
        key: key.to_owned(),
        args: args.iter().map(|arg| (*arg).to_owned()).collect(),
        env: env
            .iter()
            .map(|(name, value)| ((*name).to_owned(), (*value).to_owned()))
            .collect::<BTreeMap<_, _>>(),
    }
}

#[test]
fn equal_units_match() {
    let units = [unit("a", &["--cfg x"], &[("A", "1")])];
    let report = compare(&units, &units);
    assert_eq!((report.matching, report.differences), (1, 0));
    assert_eq!(report.text, "");
}

#[test]
fn differences_are_listed_by_unit() {
    let cargo = [
        unit(
            "a",
            &["--cfg x", "-C opt-level=3"],
            &[("A", "1"), ("B", "2")],
        ),
        unit("only-cargo", &[], &[]),
    ];
    let baseline = [
        unit(
            "a",
            &["--cfg x", "-C opt-level=0"],
            &[("A", "1"), ("C", "3")],
        ),
        unit("only-baseline", &[], &[]),
    ];
    let report = compare(&cargo, &baseline);
    assert_eq!((report.matching, report.differences), (0, 3));
    assert_eq!(
        report.text,
        "a\n  + -C opt-level=0\n  - -C opt-level=3\n  - B=2\n  + C=3\n\
         only-baseline\n  only baseline runs it\n\
         only-cargo\n  only cargo runs it\n"
    );
}

#[test]
fn units_with_the_same_key_pair_with_their_closest_match() {
    let cargo = [
        unit("a", &["-C opt-level=0"], &[]),
        unit("a", &["-C opt-level=3"], &[]),
    ];
    let baseline = [
        unit("a", &["-C opt-level=3"], &[]),
        unit("a", &["-C opt-level=0"], &[]),
    ];
    let report = compare(&cargo, &baseline);
    assert_eq!((report.matching, report.differences), (2, 0));
}

#[test]
fn a_command_run_twice_is_one_unit() {
    let once = [unit("a", &["--cfg x"], &[])];
    let twice = [unit("a", &["--cfg x"], &[]), unit("a", &["--cfg x"], &[])];
    let report = compare(&twice, &once);
    assert_eq!((report.matching, report.differences), (1, 0));
}
