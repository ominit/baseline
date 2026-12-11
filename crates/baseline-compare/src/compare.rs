#[cfg(test)]
mod tests;

use std::collections::BTreeMap;
use std::fmt::Write as _;

use crate::unit::Unit;

pub struct Report {
    pub text: String,
    pub matching: usize,
    pub differences: usize,
}

/// The units each side runs that the other doesn't, and the arguments and environment variables
/// that differ between the units both run. Lines starting with `-` are cargo's, `+` baseline's. A
/// side that runs the same command twice runs one unit, as when cargo reruns a build script.
pub fn compare(cargo: &[Unit], baseline: &[Unit]) -> Report {
    let mut groups: BTreeMap<&str, (Vec<&Unit>, Vec<&Unit>)> = BTreeMap::new();
    for unit in cargo {
        let group = &mut groups.entry(&unit.key).or_default().0;
        if !group.contains(&unit) {
            group.push(unit);
        }
    }
    for unit in baseline {
        let group = &mut groups.entry(&unit.key).or_default().1;
        if !group.contains(&unit) {
            group.push(unit);
        }
    }
    let mut report = Report {
        text: String::new(),
        matching: 0,
        differences: 0,
    };
    for (key, (mut cargo, mut baseline)) in groups {
        while !cargo.is_empty() && !baseline.is_empty() {
            let (i, j, lines) = (0..cargo.len())
                .flat_map(|i| (0..baseline.len()).map(move |j| (i, j)))
                .map(|(i, j)| (i, j, diff(cargo[i], baseline[j])))
                .min_by_key(|(_, _, lines)| lines.len())
                .expect("both sides have units");
            if lines.is_empty() {
                report.matching += 1;
            } else {
                report.differences += 1;
                let _ = writeln!(report.text, "{key}");
                for line in lines {
                    let _ = writeln!(report.text, "  {line}");
                }
            }
            cargo.swap_remove(i);
            baseline.swap_remove(j);
        }
        for _ in cargo {
            report.differences += 1;
            let _ = writeln!(report.text, "{key}\n  only cargo runs it");
        }
        for _ in baseline {
            report.differences += 1;
            let _ = writeln!(report.text, "{key}\n  only baseline runs it");
        }
    }
    report
}

fn diff(cargo: &Unit, baseline: &Unit) -> Vec<String> {
    let mut lines = Vec::new();
    let (mut i, mut j) = (0, 0);
    while i < cargo.args.len() || j < baseline.args.len() {
        match (cargo.args.get(i), baseline.args.get(j)) {
            (Some(a), Some(b)) if a == b => {
                i += 1;
                j += 1;
            }
            (Some(a), Some(b)) if a < b => {
                lines.push(format!("- {a}"));
                i += 1;
            }
            (Some(a), None) => {
                lines.push(format!("- {a}"));
                i += 1;
            }
            (_, Some(b)) => {
                lines.push(format!("+ {b}"));
                j += 1;
            }
            (None, None) => unreachable!(),
        }
    }
    let mut names: Vec<&String> = cargo.env.keys().chain(baseline.env.keys()).collect();
    names.sort();
    names.dedup();
    for name in names {
        let (a, b) = (cargo.env.get(name), baseline.env.get(name));
        if a != b {
            if let Some(a) = a {
                lines.push(format!("- {name}={a}"));
            }
            if let Some(b) = b {
                lines.push(format!("+ {name}={b}"));
            }
        }
    }
    lines
}
