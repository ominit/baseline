use std::collections::{BTreeMap, HashMap};

use super::{Command, Paths, Rustc, Unit};

type Producers = HashMap<String, Vec<usize>>;

fn split<K: Ord>(
    groups: &mut Producers,
    key: impl Fn(usize) -> K,
    suffix: impl Fn(usize, K) -> String,
) -> Vec<(String, Vec<usize>)> {
    let mut variants = Vec::new();
    groups.retain(|name, group| {
        let mut by_key: BTreeMap<K, Vec<usize>> = BTreeMap::new();
        for &i in group.iter() {
            by_key.entry(key(i)).or_default().push(i);
        }
        if by_key.len() == 1 {
            return true;
        }
        for (n, (key, indices)) in by_key.into_iter().enumerate() {
            variants.push((format!("{name} {}", suffix(n, key)), indices));
        }
        false
    });
    variants
}

impl Paths {
    pub(super) fn record_variants(
        &mut self,
        mut groups: Producers,
        commands: &[Command],
        rustc: &[Option<Rustc>],
        unit: impl Fn(usize, &Paths) -> Unit,
    ) {
        groups.retain(|_, group| group.len() > 1);
        let mut variants = split(
            &mut groups,
            |i| match &rustc[i] {
                Some(rustc) => rustc.features().into_iter().collect::<Vec<_>>().join(","),
                None => commands[i]
                    .env
                    .get("CARGO_CFG_FEATURE")
                    .cloned()
                    .unwrap_or_default(),
            },
            |_, features| format!("features=[{features}]"),
        );
        loop {
            for (name, group) in variants {
                for &i in &group {
                    self.outputs[i] = format!("<{name}>");
                }
                if group.len() > 1 {
                    groups.insert(name, group);
                }
            }
            variants = split(
                &mut groups,
                |i| unit(i, self),
                |n, _| format!("variant={}", n + 1),
            );
            if variants.is_empty() {
                break;
            }
        }
    }
}
