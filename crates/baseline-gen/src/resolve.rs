use std::collections::{BTreeMap, BTreeSet};

use crate::workspace::{Enable, Kind, Member, feature_name};

pub struct Resolved {
    pub features: Vec<BTreeSet<String>>,
    pub linked: Vec<Vec<usize>>,
}

struct Expanded {
    features: BTreeSet<String>,
    linked: Vec<usize>,
    requests: Vec<(usize, String)>,
}

fn expand(
    member: &Member,
    table: &BTreeMap<String, Vec<Enable>>,
    tables: &[BTreeMap<String, Vec<Enable>>],
    requested: &BTreeSet<String>,
) -> Expanded {
    let mut features = requested.clone();
    let mut active: Vec<bool> = member
        .deps
        .iter()
        .map(|dep| dep.enabled_by.is_none())
        .collect();
    let mut forwards = Vec::new();
    let mut pending: Vec<String> = features.iter().cloned().collect();
    while let Some(feature) = pending.pop() {
        for enable in &table[&feature] {
            match enable {
                Enable::Feature(name) => {
                    if features.insert(name.clone()) {
                        pending.push(name.clone());
                    }
                }
                Enable::Dep(index) => active[*index] = true,
                Enable::Forward { kind, dep, feature } => forwards.push((*kind, *dep, *feature)),
            }
        }
    }

    let edges = member
        .deps
        .iter()
        .zip(&active)
        .filter(|(_, active)| **active)
        .map(|(dep, _)| dep)
        .chain(&member.dev_deps);
    let mut requests = Vec::new();
    let mut linked = Vec::new();
    for dep in edges {
        linked.push(dep.target);
        if dep.default_features && tables[dep.target].contains_key("default") {
            requests.push((dep.target, "default".to_owned()));
        }
        requests.extend(dep.features.iter().map(|f| (dep.target, feature_name(*f))));
    }
    for (kind, index, feature) in forwards {
        if kind == Kind::Dev || active[index] {
            requests.push((member.dep(kind, index).target, feature_name(feature)));
        }
    }
    linked.sort_unstable();

    Expanded {
        features,
        linked,
        requests,
    }
}

pub fn resolve(members: &[Member]) -> Resolved {
    let tables: Vec<BTreeMap<String, Vec<Enable>>> = members
        .iter()
        .map(|member| member.feature_table().into_iter().collect())
        .collect();
    let mut features: Vec<BTreeSet<String>> = tables
        .iter()
        .map(|table| {
            table
                .keys()
                .filter(|name| *name == "default")
                .cloned()
                .collect()
        })
        .collect();

    loop {
        let mut changed = false;
        for (index, member) in members.iter().enumerate() {
            let expanded = expand(member, &tables[index], &tables, &features[index]);
            for feature in expanded.features {
                changed |= features[index].insert(feature);
            }
            for (target, feature) in expanded.requests {
                changed |= features[target].insert(feature);
            }
        }
        if !changed {
            break;
        }
    }

    let linked = members
        .iter()
        .enumerate()
        .map(|(index, member)| expand(member, &tables[index], &tables, &features[index]).linked)
        .collect();
    Resolved { features, linked }
}
