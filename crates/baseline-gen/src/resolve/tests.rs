use std::collections::BTreeSet;

use super::{Mode, Resolver, Side};
use crate::workspace::{Bin, Dep, DepKind, Forward, Lib, Member, Platform};

fn member(features: usize) -> Member {
    Member {
        lib: Lib::Rlib,
        features,
        defaults: Vec::new(),
        implies: Vec::new(),
        deps: Vec::new(),
        dev_deps: Vec::new(),
        build_deps: Vec::new(),
        build_script: false,
        forwards: Vec::new(),
        bins: Vec::new(),
        integration_test: false,
    }
}

fn dep(enabled_by: Option<usize>) -> Dep {
    Dep {
        target: 0,
        enabled_by,
        default_features: false,
        features: Vec::new(),
        platform: Platform::Any,
        workspace: false,
    }
}

#[test]
fn a_dev_dependency_can_enable_a_binary_only_during_tests() {
    let bin = Bin {
        explicit: true,
        required: vec![0, 1],
    };
    let members = [
        Member {
            defaults: vec![0],
            ..member(2)
        },
        Member {
            dev_deps: vec![Dep {
                features: vec![1],
                ..dep(None)
            }],
            ..member(0)
        },
    ];
    let resolver = Resolver::new(&members);
    assert!(resolver.resolve(Mode::Test).bin_enabled(0, &bin));
    assert!(!resolver.resolve(Mode::Release).bin_enabled(0, &bin));
}

fn dependent(kind: DepKind) -> Member {
    Member {
        defaults: vec![0],
        build_deps: vec![dep(None)],
        build_script: true,
        forwards: vec![Forward {
            feature: 0,
            kind,
            dep: 0,
            dep_feature: 0,
        }],
        ..member(2)
    }
}

fn build_dependency_features(dependent: Member, mode: Mode) -> BTreeSet<String> {
    Resolver::new(&[member(1), dependent])
        .resolve(mode)
        .features((Side::Host, 0))
        .clone()
}

#[test]
fn forward_to_a_dependency_reaches_the_build_dependency_on_the_same_crate() {
    let normal = || Member {
        deps: vec![dep(None)],
        ..dependent(DepKind::Normal)
    };
    let dev = Member {
        dev_deps: vec![dep(None)],
        ..dependent(DepKind::Dev)
    };
    let expected = BTreeSet::from(["f0".to_owned()]);
    assert_eq!(build_dependency_features(normal(), Mode::Test), expected);
    assert_eq!(build_dependency_features(normal(), Mode::Release), expected);
    assert_eq!(build_dependency_features(dev, Mode::Test), expected);
}

#[test]
fn weak_forward_to_a_disabled_dependency_reaches_the_build_dependency_on_the_same_crate() {
    let weak = Member {
        deps: vec![dep(Some(1))],
        ..dependent(DepKind::Normal)
    };
    assert_eq!(
        build_dependency_features(weak, Mode::Test),
        BTreeSet::from(["f0".to_owned()])
    );
}
