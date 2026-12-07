use std::collections::{BTreeMap, BTreeSet};

use crate::rng::Rng;

pub struct Workspace {
    pub members: Vec<Member>,
    pub env: Vec<EnvVar>,
}

pub struct EnvVar {
    pub name: String,
    pub value: String,
    pub force: bool,
}

pub struct Member {
    pub features: usize,
    pub defaults: Vec<usize>,
    pub implies: Vec<(usize, usize)>,
    pub deps: Vec<Dep>,
    pub dev_deps: Vec<Dep>,
    pub forwards: Vec<Forward>,
}

pub struct Dep {
    pub target: usize,
    pub enabled_by: Option<usize>,
    pub default_features: bool,
    pub features: Vec<usize>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Normal,
    Dev,
}

pub struct Forward {
    pub feature: usize,
    pub kind: Kind,
    pub dep: usize,
    pub dep_feature: usize,
}

pub enum Enable {
    Feature(String),
    Dep(usize),
    Forward {
        kind: Kind,
        dep: usize,
        feature: usize,
    },
}

impl Member {
    pub fn dep(&self, kind: Kind, index: usize) -> &Dep {
        match kind {
            Kind::Normal => &self.deps[index],
            Kind::Dev => &self.dev_deps[index],
        }
    }

    pub fn feature_table(&self) -> Vec<(String, Vec<Enable>)> {
        if self.features == 0 {
            return Vec::new();
        }
        let mut table = vec![(
            "default".to_owned(),
            self.defaults
                .iter()
                .map(|feature| Enable::Feature(feature_name(*feature)))
                .collect(),
        )];
        for feature in 0..self.features {
            let mut enables = Vec::new();
            for (index, dep) in self.deps.iter().enumerate() {
                if dep.enabled_by == Some(feature) {
                    enables.push(Enable::Dep(index));
                }
            }
            for forward in &self.forwards {
                if forward.feature == feature {
                    enables.push(Enable::Forward {
                        kind: forward.kind,
                        dep: forward.dep,
                        feature: forward.dep_feature,
                    });
                }
            }
            for (from, to) in &self.implies {
                if *from == feature {
                    enables.push(Enable::Feature(feature_name(*to)));
                }
            }
            table.push((feature_name(feature), enables));
        }
        table
    }
}

pub fn feature_name(feature: usize) -> String {
    format!("f{feature}")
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
                    kind: Kind::Dev, ..
                } => return false,
                Enable::Forward {
                    kind: Kind::Normal,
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

fn pick_targets(rng: &mut Rng, index: usize, taken: &[usize]) -> Vec<usize> {
    let mut targets = Vec::new();
    if index > 0 {
        for _ in 0..rng.below(index.min(4) + 1) {
            let target = rng.below(index);
            if !targets.contains(&target) && !taken.contains(&target) {
                targets.push(target);
            }
        }
    }
    targets
}

fn pick_forwards(
    rng: &mut Rng,
    features: usize,
    kind: Kind,
    deps: &[Dep],
    members: &[Member],
    allowed: impl Fn(usize, usize) -> bool,
) -> Vec<Forward> {
    let mut forwards = Vec::new();
    if features > 0 {
        for (dep, Dep { target, .. }) in deps.iter().enumerate() {
            let dep_features = members[*target].features;
            if dep_features > 0 && rng.one_in(3) {
                let forward = Forward {
                    feature: rng.below(features),
                    kind,
                    dep,
                    dep_feature: rng.below(dep_features),
                };
                if allowed(*target, forward.dep_feature) {
                    forwards.push(forward);
                }
            }
        }
    }
    forwards
}

pub fn generate(rng: &mut Rng, count: usize) -> Workspace {
    let mut members: Vec<Member> = Vec::with_capacity(count);
    for index in 0..count {
        let features = rng.below(4);

        let targets = pick_targets(rng, index, &[]);
        let deps: Vec<Dep> = targets
            .iter()
            .map(|&target| Dep {
                target,
                enabled_by: (features > 0 && rng.one_in(3)).then(|| rng.below(features)),
                default_features: !rng.one_in(4),
                features: (0..members[target].features)
                    .filter(|_| rng.one_in(2))
                    .collect(),
            })
            .collect();

        let dev_deps: Vec<Dep> = pick_targets(rng, index, &targets)
            .into_iter()
            .map(|target| Dep {
                target,
                enabled_by: None,
                default_features: !rng.one_in(4),
                features: (0..members[target].features)
                    .filter(|_| rng.one_in(3))
                    .collect(),
            })
            .collect();

        let mut forwards = pick_forwards(rng, features, Kind::Normal, &deps, &members, |_, _| true);
        // cargo test --workspace compiles a crate with a feature that a dev-dependency forward
        // enabled but without the optional dependencies that feature turns on, so dev-dependency
        // forwards only go to features that can never turn one on.
        forwards.extend(pick_forwards(
            rng,
            features,
            Kind::Dev,
            &dev_deps,
            &members,
            |target, feature| enables_no_optional_dep(&members, target, &feature_name(feature)),
        ));

        let defaults = (0..features).filter(|_| rng.one_in(3)).collect();
        let mut implies = Vec::new();
        for feature in 1..features {
            if rng.one_in(3) {
                implies.push((feature, rng.below(feature)));
            }
        }

        members.push(Member {
            features,
            defaults,
            implies,
            deps,
            dev_deps,
            forwards,
        });
    }

    let env = (0..rng.below(3))
        .map(|index| EnvVar {
            name: format!("BASELINE_GEN_{index}"),
            value: format!("value-{}", rng.below(1000)),
            force: rng.one_in(2),
        })
        .collect();

    Workspace { members, env }
}
