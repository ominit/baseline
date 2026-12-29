use std::collections::{BTreeMap, BTreeSet};

use crate::rng::Rng;
use crate::workspace::{
    Bin, Config, Dep, DepKind, Enable, EnvVar, Forward, Lib, Member, Override, Package, Platform,
    Profile, Rustflags, Workspace, WorkspaceDep, feature_name,
};

fn subset(rng: &mut Rng, count: usize, one_in: usize) -> Vec<usize> {
    (0..count).filter(|_| rng.one_in(one_in)).collect()
}

fn pick<T: Copy>(rng: &mut Rng, items: &[T]) -> T {
    items[rng.below(items.len())]
}

fn pick_targets(rng: &mut Rng, index: usize, allowed: impl Fn(usize) -> bool) -> Vec<usize> {
    let mut targets = Vec::new();
    if index > 0 {
        for _ in 0..rng.below(index.min(4) + 1) {
            let target = rng.below(index);
            if !targets.contains(&target) && allowed(target) {
                targets.push(target);
            }
        }
    }
    targets
}

struct Deps<'a> {
    members: &'a [Member],
    workspace_deps: &'a mut BTreeMap<usize, WorkspaceDep>,
}

impl Deps<'_> {
    fn dep(
        &mut self,
        rng: &mut Rng,
        target: usize,
        enabled_by: Option<usize>,
        platform: Platform,
    ) -> Dep {
        let available = self.members[target].features;
        if rng.one_in(2) {
            let entry = self
                .workspace_deps
                .entry(target)
                .or_insert_with(|| WorkspaceDep {
                    default_features: !rng.one_in(4),
                    features: subset(rng, available, 3),
                });
            let mut features: BTreeSet<usize> = entry.features.iter().copied().collect();
            features.extend(subset(rng, available, 3));
            Dep {
                target,
                enabled_by,
                default_features: entry.default_features,
                features: features.into_iter().collect(),
                platform,
                workspace: true,
            }
        } else {
            Dep {
                target,
                enabled_by,
                default_features: !rng.one_in(4),
                features: subset(rng, available, 2),
                platform,
                workspace: false,
            }
        }
    }
}

fn enables_no_optional_dep(members: &[Member], index: usize, feature: &str) -> bool {
    let member = &members[index];
    let table: BTreeMap<String, Vec<Enable>> = member.feature_table().into_iter().collect();
    let mut seen = BTreeSet::from([feature.to_owned()]);
    let mut pending = vec![feature.to_owned()];
    while let Some(feature) = pending.pop() {
        for enable in &table[&feature] {
            match enable {
                Enable::Feature(name) => {
                    if seen.insert(name.clone()) {
                        pending.push(name.clone());
                    }
                }
                Enable::Dep(_)
                | Enable::Forward {
                    kind: DepKind::Dev | DepKind::Build,
                    ..
                } => return false,
                Enable::Forward {
                    kind: DepKind::Normal,
                    dep,
                    feature,
                } => {
                    if !enables_no_optional_dep(
                        members,
                        member.deps[*dep].target,
                        &feature_name(*feature),
                    ) {
                        return false;
                    }
                }
            }
        }
    }
    true
}

fn pick_forwards(
    rng: &mut Rng,
    features: usize,
    kind: DepKind,
    deps: &[Dep],
    members: &[Member],
    allowed: impl Fn(&Dep, usize) -> bool,
) -> Vec<Forward> {
    let mut forwards = Vec::new();
    if features > 0 {
        for (index, dep) in deps.iter().enumerate() {
            let dep_features = members[dep.target].features;
            if dep.platform == Platform::Any && dep_features > 0 && rng.one_in(3) {
                let forward = Forward {
                    feature: rng.below(features),
                    kind,
                    dep: index,
                    dep_feature: rng.below(dep_features),
                };
                if allowed(dep, forward.dep_feature) {
                    forwards.push(forward);
                }
            }
        }
    }
    forwards
}

fn platform(rng: &mut Rng) -> Platform {
    if rng.one_in(4) {
        pick(rng, &[Platform::Unix, Platform::Linux, Platform::Windows])
    } else {
        Platform::Any
    }
}

fn member(
    rng: &mut Rng,
    index: usize,
    members: &[Member],
    workspace_deps: &mut BTreeMap<usize, WorkspaceDep>,
) -> Member {
    let lib = match rng.below(8) {
        0 => Lib::ProcMacro,
        1 => Lib::Cdylib,
        _ => Lib::Rlib,
    };
    let features = rng.below(4);
    let proc_macro = |target: usize| members[target].lib == Lib::ProcMacro;
    let mut deps_of = Deps {
        members,
        workspace_deps,
    };

    let normal = pick_targets(rng, index, |_| true);
    let mut deps = Vec::new();
    for &target in &normal {
        let platform = platform(rng);
        let enabled_by = (platform == Platform::Any && features > 0 && rng.one_in(3))
            .then(|| rng.below(features));
        deps.push(deps_of.dep(rng, target, enabled_by, platform));
    }

    let mut dev_deps = Vec::new();
    let mut overlaps = Vec::new();
    if lib != Lib::ProcMacro {
        for target in pick_targets(rng, index, |target| !normal.contains(&target)) {
            let platform = if rng.one_in(4) {
                pick(rng, &[Platform::Unix, Platform::Windows])
            } else {
                Platform::Any
            };
            dev_deps.push(deps_of.dep(rng, target, None, platform));
        }
        for dep in &deps {
            if dep.enabled_by.is_none()
                && dep.platform == Platform::Any
                && !proc_macro(dep.target)
                && rng.one_in(4)
            {
                overlaps.push(dep.target);
            }
        }
        for target in &overlaps {
            dev_deps.push(deps_of.dep(rng, *target, None, Platform::Any));
        }
    }

    let build_script = lib != Lib::ProcMacro && rng.one_in(4);
    let mut build_deps = Vec::new();
    if build_script {
        for target in pick_targets(rng, index, |target| !proc_macro(target)) {
            build_deps.push(deps_of.dep(rng, target, None, Platform::Any));
        }
    }

    let mut forwards = pick_forwards(rng, features, DepKind::Normal, &deps, members, |_, _| true);
    // cargo test --workspace compiles a crate with a feature that a dev-dependency forward
    // enabled but without the optional dependencies that feature turns on, so dev-dependency
    // forwards only go to features that can never turn one on.
    forwards.extend(pick_forwards(
        rng,
        features,
        DepKind::Dev,
        &dev_deps,
        members,
        |dep, feature| {
            !overlaps.contains(&dep.target)
                && enables_no_optional_dep(members, dep.target, &feature_name(feature))
        },
    ));

    let defaults = subset(rng, features, 3);
    if let Some(&feature) = defaults.first() {
        for (dep, spec) in build_deps.iter().enumerate() {
            if deps
                .iter()
                .chain(&dev_deps)
                .any(|other| other.target == spec.target)
            {
                continue;
            }
            let target = &members[spec.target];
            if let Some(dep_feature) = (0..target.features).find(|f| {
                !spec.features.contains(f)
                    && !(spec.default_features && target.defaults.contains(f))
            }) {
                forwards.push(Forward {
                    feature,
                    kind: DepKind::Build,
                    dep,
                    dep_feature,
                });
            }
        }
    }
    let mut implies = Vec::new();
    for feature in 1..features {
        if rng.one_in(3) {
            implies.push((feature, rng.below(feature)));
        }
    }

    let mut bins = Vec::new();
    if lib != Lib::ProcMacro {
        for _ in 0..rng.below(3) {
            let explicit = !rng.one_in(3);
            let required = if explicit && features > 0 && rng.one_in(2) {
                subset(rng, features, 2)
            } else {
                Vec::new()
            };
            bins.push(Bin { explicit, required });
        }
    }

    Member {
        lib,
        features,
        defaults,
        implies,
        deps,
        dev_deps,
        build_deps,
        build_script,
        forwards,
        bins,
        integration_test: lib != Lib::ProcMacro && rng.one_in(4),
    }
}

fn package_override(rng: &mut Rng) -> Override {
    Override {
        debug: rng.one_in(3).then(|| pick(rng, &["false", "true"])),
        opt_level: rng
            .one_in(2)
            .then(|| pick(rng, &["0", "1", "2", "3", "\"s\""])),
        debug_assertions: rng.one_in(2).then(|| rng.one_in(2)),
        overflow_checks: rng.one_in(2).then(|| rng.one_in(2)),
    }
}

fn packages(rng: &mut Rng, count: usize) -> Vec<(Package, Override)> {
    let mut packages = Vec::new();
    if rng.one_in(3) {
        packages.push((Package::All, package_override(rng)));
    }
    if rng.one_in(2) {
        packages.push((Package::Member(rng.below(count)), package_override(rng)));
    }
    packages
}

fn dev_profile(rng: &mut Rng, count: usize) -> Profile {
    Profile {
        opt_level: rng.one_in(3).then(|| pick(rng, &["0", "1", "2"])),
        debug: rng
            .one_in(3)
            .then(|| pick(rng, &["false", "true", "\"line-tables-only\""])),
        debug_assertions: rng.one_in(4).then(|| rng.one_in(2)),
        overflow_checks: rng.one_in(4).then(|| rng.one_in(2)),
        packages: packages(rng, count),
        ..Profile::default()
    }
}

fn release_profile(rng: &mut Rng, count: usize) -> Profile {
    Profile {
        opt_level: rng
            .one_in(3)
            .then(|| pick(rng, &["1", "2", "3", "\"s\"", "\"z\""])),
        debug: rng.one_in(4).then(|| pick(rng, &["false", "1"])),
        debug_assertions: rng.one_in(4).then(|| rng.one_in(2)),
        overflow_checks: rng.one_in(4).then(|| rng.one_in(2)),
        lto: rng
            .one_in(3)
            .then(|| pick(rng, &["true", "false", "\"thin\""])),
        codegen_units: rng.one_in(3).then(|| pick(rng, &[1, 16])),
        strip: rng
            .one_in(3)
            .then(|| pick(rng, &["true", "false", "\"debuginfo\""])),
        packages: packages(rng, count),
    }
}

fn config(rng: &mut Rng) -> Config {
    let env = (0..rng.below(3))
        .map(|index| EnvVar {
            name: format!("BASELINE_GEN_{index}"),
            value: format!("value-{}", rng.below(1000)),
            force: rng.one_in(2),
        })
        .collect();
    let rustflags = match rng.below(4) {
        0 => Rustflags::Build,
        1 => Rustflags::Target(pick(rng, &[Platform::Unix, Platform::Windows])),
        _ => Rustflags::None,
    };
    Config {
        env,
        rustflags,
        dev_rustflags: rng.one_in(3),
        release_rustflags: rng.one_in(3),
    }
}

pub fn generate(seed: u64, count: usize) -> Workspace {
    let rng = &mut Rng(seed);
    let mut members: Vec<Member> = Vec::with_capacity(count);
    let mut workspace_deps = BTreeMap::new();
    for index in 0..count {
        let member = member(rng, index, &members, &mut workspace_deps);
        members.push(member);
    }
    Workspace {
        members,
        workspace_deps,
        dev: dev_profile(rng, count),
        release: release_profile(rng, count),
        config: config(rng),
    }
}
