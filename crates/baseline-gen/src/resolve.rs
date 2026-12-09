use std::collections::{BTreeMap, BTreeSet};

use crate::workspace::{Dep, DepKind, Enable, Lib, Member, Workspace, feature_name};

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Test,
    Release,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Side {
    Target,
    Host,
}

pub type Unit = (Side, usize);

pub struct Edge {
    pub kind: DepKind,
    pub dep: usize,
    pub unit: Unit,
    pub requests: Vec<String>,
}

pub struct Resolved {
    pub mode: Mode,
    pub units: BTreeMap<Unit, BTreeSet<String>>,
}

type Table = BTreeMap<String, Vec<Enable>>;

fn tables(members: &[Member]) -> Vec<Table> {
    members
        .iter()
        .map(|member| member.feature_table().into_iter().collect())
        .collect()
}

fn defaults(table: &Table) -> BTreeSet<String> {
    table
        .keys()
        .filter(|name| *name == "default")
        .cloned()
        .collect()
}

fn expand(
    members: &[Member],
    tables: &[Table],
    mode: Mode,
    (side, index): Unit,
    requested: &BTreeSet<String>,
) -> (BTreeSet<String>, Vec<Edge>) {
    let member = &members[index];
    let mut features = requested.clone();
    let mut enabled = vec![false; member.deps.len()];
    let mut forwards = Vec::new();
    let mut pending: Vec<String> = features.iter().cloned().collect();
    while let Some(feature) = pending.pop() {
        for enable in &tables[index][&feature] {
            match enable {
                Enable::Feature(name) => {
                    if features.insert(name.clone()) {
                        pending.push(name.clone());
                    }
                }
                Enable::Dep(dep) => enabled[*dep] = true,
                Enable::Forward { kind, dep, feature } => forwards.push((*kind, *dep, *feature)),
            }
        }
    }

    let mut edges = Vec::new();
    let mut add = |kind: DepKind, dep: usize, spec: &Dep| {
        let host = kind == DepKind::Build || members[spec.target].lib == Lib::ProcMacro;
        let mut requests: Vec<String> = spec.features.iter().map(|f| feature_name(*f)).collect();
        if spec.default_features {
            requests.extend(defaults(&tables[spec.target]));
        }
        edges.push(Edge {
            kind,
            dep,
            unit: (if host { Side::Host } else { side }, spec.target),
            requests,
        });
    };
    for (dep, spec) in member.deps.iter().enumerate() {
        if spec.platform.active() && (spec.enabled_by.is_none() || enabled[dep]) {
            add(DepKind::Normal, dep, spec);
        }
    }
    if mode == Mode::Test {
        for (dep, spec) in member.dev_deps.iter().enumerate() {
            if spec.platform.active() {
                add(DepKind::Dev, dep, spec);
            }
        }
    }
    for (dep, spec) in member.build_deps.iter().enumerate() {
        add(DepKind::Build, dep, spec);
    }
    for (kind, dep, feature) in forwards {
        if let Some(edge) = edges
            .iter_mut()
            .find(|edge| edge.kind == kind && edge.dep == dep)
        {
            edge.requests.push(feature_name(feature));
        }
    }
    (features, edges)
}

pub fn resolve(members: &[Member], mode: Mode) -> Resolved {
    let tables = tables(members);
    let mut units = BTreeMap::new();
    for (index, member) in members.iter().enumerate() {
        let roots = defaults(&tables[index]);
        if member.lib == Lib::ProcMacro {
            units.insert((Side::Host, index), roots.clone());
            units.insert((Side::Target, index), roots);
        } else {
            units.insert((Side::Target, index), roots);
        }
    }

    loop {
        let mut changed = false;
        let keys: Vec<Unit> = units.keys().copied().collect();
        for unit in keys {
            let (features, edges) = expand(members, &tables, mode, unit, &units[&unit]);
            let current = units.get_mut(&unit).expect("unit was listed");
            for feature in features {
                changed |= current.insert(feature);
            }
            for edge in edges {
                let target = units.entry(edge.unit).or_insert_with(|| {
                    changed = true;
                    BTreeSet::new()
                });
                for feature in edge.requests {
                    changed |= target.insert(feature);
                }
            }
        }
        if !changed {
            break;
        }
    }
    Resolved { mode, units }
}

impl Resolved {
    pub fn features(&self, unit: Unit) -> &BTreeSet<String> {
        &self.units[&unit]
    }

    pub fn edges(&self, members: &[Member], unit: Unit) -> Vec<Edge> {
        expand(
            members,
            &tables(members),
            self.mode,
            unit,
            self.features(unit),
        )
        .1
    }

    pub fn build_script_profile(&self, workspace: &Workspace, index: usize) -> String {
        if !workspace.members[index].build_script {
            return "none".to_owned();
        }
        let (profile, debug, opt_level) = match self.mode {
            Mode::Test => (&workspace.dev, true, "0"),
            Mode::Release => (&workspace.release, false, "3"),
        };
        format!(
            "debug={} opt_level={}",
            profile.debug(index, debug),
            profile.opt_level(index, opt_level).trim_matches('"'),
        )
    }

    pub fn report(&self, workspace: &Workspace, (side, index): Unit) -> String {
        let (profile, debug, assertions) = match self.mode {
            Mode::Test => (&workspace.dev, "debug", true),
            Mode::Release => (&workspace.release, "release", false),
        };
        let features = self.features((side, index));
        let member = &workspace.members[index];
        let build = if member.build_script {
            let mut build = format!(
                "{{features={};profile={debug}",
                features.iter().cloned().collect::<Vec<_>>().join(","),
            );
            for dep in &member.build_deps {
                build.push_str(&format!(
                    ";{}=({})",
                    crate::render::ident(dep.target),
                    self.report(workspace, (Side::Host, dep.target))
                ));
            }
            build.push('}');
            build
        } else {
            "none".to_owned()
        };
        let profile_rustflags = match self.mode {
            Mode::Test => workspace.config.dev_rustflags,
            Mode::Release => workspace.config.release_rustflags,
        };
        format!(
            "features={} debug_assertions={} overflow_checks={} config_cfg={} profile_cfg={} build={build}",
            features.iter().cloned().collect::<Vec<_>>().join(","),
            profile.debug_assertions(index, assertions),
            profile.overflow_checks(index, assertions),
            workspace.config.rustflags_active(),
            profile_rustflags,
        )
    }
}
