use std::collections::{BTreeMap, BTreeSet};

use crate::workspace::{Bin, Dep, DepKind, Enable, Lib, Member, Workspace, feature_name};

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
    pub unit: Unit,
    pub requests: Vec<String>,
}

pub struct Resolved<'a> {
    resolver: &'a Resolver<'a>,
    mode: Mode,
    units: BTreeMap<Unit, BTreeSet<String>>,
}

type Table = BTreeMap<String, Vec<Enable>>;

pub struct Resolver<'a> {
    members: &'a [Member],
    tables: Vec<Table>,
}

fn defaults(table: &Table) -> BTreeSet<String> {
    table
        .keys()
        .filter(|name| *name == "default")
        .cloned()
        .collect()
}

fn expand(
    resolver: &Resolver,
    mode: Mode,
    (side, index): Unit,
    requested: &BTreeSet<String>,
) -> (BTreeSet<String>, Vec<Edge>) {
    let Resolver { members, tables } = resolver;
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
    let mut add = |kind: DepKind, spec: &Dep| {
        let host = kind == DepKind::Build || members[spec.target].lib == Lib::ProcMacro;
        let mut requests: Vec<String> = spec.features.iter().map(|f| feature_name(*f)).collect();
        if spec.default_features {
            requests.extend(defaults(&tables[spec.target]));
        }
        edges.push(Edge {
            kind,
            unit: (if host { Side::Host } else { side }, spec.target),
            requests,
        });
    };
    for (dep, spec) in member.deps.iter().enumerate() {
        if spec.platform.active() && (spec.enabled_by.is_none() || enabled[dep]) {
            add(DepKind::Normal, spec);
        }
    }
    if mode == Mode::Test {
        for spec in &member.dev_deps {
            if spec.platform.active() {
                add(DepKind::Dev, spec);
            }
        }
    }
    for spec in &member.build_deps {
        add(DepKind::Build, spec);
    }
    for (kind, dep, feature) in forwards {
        let target = member.deps_of(kind)[dep].target;
        for edge in edges.iter_mut().filter(|edge| edge.unit.1 == target) {
            edge.requests.push(feature_name(feature));
        }
    }
    (features, edges)
}

impl<'a> Resolver<'a> {
    pub fn new(members: &'a [Member]) -> Self {
        let tables = members
            .iter()
            .map(|member| member.feature_table().into_iter().collect())
            .collect();
        Self { members, tables }
    }

    pub fn resolve(&self, mode: Mode) -> Resolved<'_> {
        let mut units = BTreeMap::new();
        for (index, member) in self.members.iter().enumerate() {
            let roots = defaults(&self.tables[index]);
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
                let (features, edges) = expand(self, mode, unit, &units[&unit]);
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
        Resolved {
            resolver: self,
            mode,
            units,
        }
    }
}

impl Resolved<'_> {
    pub fn features(&self, unit: Unit) -> &BTreeSet<String> {
        &self.units[&unit]
    }

    pub fn bin_enabled(&self, index: usize, bin: &Bin) -> bool {
        let features = self.features((Side::Target, index));
        bin.required
            .iter()
            .all(|feature| features.contains(&feature_name(*feature)))
    }

    pub fn edges(&self, unit: Unit) -> Vec<Edge> {
        expand(self.resolver, self.mode, unit, self.features(unit)).1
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
            let mut build = crate::render::name(index);
            for var in &workspace.config.env {
                build.push_str(&format!(";{}={}", var.name, var.value));
            }
            build.push_str(&format!(
                ":{{features={};profile={debug}",
                features.iter().cloned().collect::<Vec<_>>().join(","),
            ));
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

#[cfg(test)]
mod tests;
