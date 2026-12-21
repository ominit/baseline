use std::collections::BTreeMap;
use std::fmt::Write as _;

use super::{bin_name, name, quoted};
use crate::workspace::{
    Dep, DepKind, Enable, Lib, Member, Override, Package, Platform, Profile, Workspace,
};

fn feature_list(features: &[usize]) -> String {
    quoted(features.iter().map(|feature| format!("f{feature}")))
}

fn dep_line(dep: &Dep, workspace_features: &[usize]) -> String {
    let mut fields = Vec::new();
    if dep.workspace {
        let extra: Vec<usize> = dep
            .features
            .iter()
            .copied()
            .filter(|feature| !workspace_features.contains(feature))
            .collect();
        if !extra.is_empty() {
            fields.push(format!("features = {}", feature_list(&extra)));
        }
        if dep.enabled_by.is_some() {
            fields.push("optional = true".to_owned());
        }
        if fields.is_empty() {
            return format!("{}.workspace = true", name(dep.target));
        }
        fields.push("workspace = true".to_owned());
    } else {
        if !dep.default_features {
            fields.push("default-features = false".to_owned());
        }
        if !dep.features.is_empty() {
            fields.push(format!("features = {}", feature_list(&dep.features)));
        }
        if dep.enabled_by.is_some() {
            fields.push("optional = true".to_owned());
        }
        fields.push(format!("path = \"../{}\"", name(dep.target)));
    }
    format!("{} = {{ {} }}", name(dep.target), fields.join(", "))
}

fn deps_tables(out: &mut String, kind: &str, deps: &[Dep], workspace_features: &[Vec<usize>]) {
    let mut tables: BTreeMap<Platform, Vec<&Dep>> = BTreeMap::new();
    for dep in deps {
        tables.entry(dep.platform).or_default().push(dep);
    }
    for (platform, mut deps) in tables {
        match platform.cfg() {
            None => {
                let _ = writeln!(out, "\n[{kind}]");
            }
            Some(cfg) => {
                let _ = writeln!(out, "\n[target.'{cfg}'.{kind}]");
            }
        }
        deps.sort_by_key(|dep| dep.target);
        for dep in deps {
            let _ = writeln!(out, "{}", dep_line(dep, &workspace_features[dep.target]));
        }
    }
}

pub fn member(index: usize, member: &Member, workspace_features: &[Vec<usize>]) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "[package]");
    let _ = writeln!(out, "edition.workspace = true");
    let _ = writeln!(out, "name = \"{}\"", name(index));
    let _ = writeln!(out, "publish.workspace = true");
    let _ = writeln!(out, "version.workspace = true");

    match member.lib {
        Lib::Rlib => {}
        Lib::Cdylib => {
            let _ = writeln!(out, "\n[lib]\ncrate-type = [\"cdylib\", \"rlib\"]");
        }
        Lib::ProcMacro => {
            let _ = writeln!(out, "\n[lib]\nproc-macro = true");
        }
    }

    for (bin, spec) in member.bins.iter().enumerate() {
        if spec.explicit {
            let bin = bin_name(index, bin);
            let _ = writeln!(
                out,
                "\n[[bin]]\nname = \"{bin}\"\npath = \"src/bin/{bin}.rs\""
            );
            if !spec.required.is_empty() {
                let _ = writeln!(out, "required-features = {}", feature_list(&spec.required));
            }
        }
    }

    let table = member.feature_table();
    if !table.is_empty() {
        let _ = writeln!(out, "\n[features]");
        for (feature, enables) in table {
            let enables = enables.into_iter().map(|enable| match enable {
                Enable::Feature(name) => name,
                Enable::Dep(dep) => format!("dep:{}", name(member.deps[dep].target)),
                Enable::Forward { kind, dep, feature } => {
                    let dep = &member.deps_of(kind)[dep];
                    let weak = if kind == DepKind::Normal && dep.enabled_by.is_some() {
                        "?"
                    } else {
                        ""
                    };
                    format!("{}{weak}/f{feature}", name(dep.target))
                }
            });
            let _ = writeln!(out, "{feature} = {}", quoted(enables));
        }
    }

    deps_tables(&mut out, "dependencies", &member.deps, workspace_features);
    deps_tables(
        &mut out,
        "dev-dependencies",
        &member.dev_deps,
        workspace_features,
    );
    deps_tables(
        &mut out,
        "build-dependencies",
        &member.build_deps,
        workspace_features,
    );
    let _ = writeln!(out, "\n[lints]\nworkspace = true");
    out
}

fn settings(out: &mut String, header: &str, settings: &[(&str, Option<String>)]) {
    let settings: Vec<_> = settings
        .iter()
        .filter_map(|(key, value)| value.as_ref().map(|value| format!("{key} = {value}")))
        .collect();
    if !settings.is_empty() {
        let _ = writeln!(out, "\n[{header}]\n{}", settings.join("\n"));
    }
}

fn override_settings(settings: &Override) -> Vec<(&'static str, Option<String>)> {
    vec![
        ("debug", settings.debug.map(str::to_owned)),
        (
            "debug-assertions",
            settings.debug_assertions.map(|v| v.to_string()),
        ),
        ("opt-level", settings.opt_level.map(str::to_owned)),
        (
            "overflow-checks",
            settings.overflow_checks.map(|v| v.to_string()),
        ),
    ]
}

fn profile(out: &mut String, name: &str, profile: &Profile) {
    settings(
        out,
        &format!("profile.{name}"),
        &[
            (
                "codegen-units",
                profile.codegen_units.map(|v| v.to_string()),
            ),
            ("debug", profile.debug.map(str::to_owned)),
            (
                "debug-assertions",
                profile.debug_assertions.map(|v| v.to_string()),
            ),
            ("lto", profile.lto.map(str::to_owned)),
            ("opt-level", profile.opt_level.map(str::to_owned)),
            (
                "overflow-checks",
                profile.overflow_checks.map(|v| v.to_string()),
            ),
            ("strip", profile.strip.map(str::to_owned)),
        ],
    );
    for (package, values) in &profile.packages {
        let package = match package {
            Package::All => "\"*\"".to_owned(),
            Package::Member(index) => super::name(*index),
        };
        settings(
            out,
            &format!("profile.{name}.package.{package}"),
            &override_settings(values),
        );
    }
}

pub fn root(workspace: &Workspace) -> String {
    let count = workspace.members.len();
    let members = quoted((0..count).map(|index| format!("crates/{}", name(index))));
    let mut out = format!(
        "[workspace]\nmembers = {members}\nresolver = \"3\"\n\n[workspace.package]\nedition = \"2024\"\npublish = false\nversion = \"0.1.0\"\n"
    );
    if !workspace.workspace_deps.is_empty() {
        let _ = writeln!(out, "\n[workspace.dependencies]");
        for (target, dep) in &workspace.workspace_deps {
            let mut fields = Vec::new();
            if !dep.default_features {
                fields.push("default-features = false".to_owned());
            }
            if !dep.features.is_empty() {
                fields.push(format!("features = {}", feature_list(&dep.features)));
            }
            fields.push(format!("path = \"crates/{}\"", name(*target)));
            let _ = writeln!(out, "{} = {{ {} }}", name(*target), fields.join(", "));
        }
    }
    out.push_str(
        r#"
[workspace.lints.rust]
unused = { level = "deny", priority = -1 }
unused_variables = { level = "allow", priority = 1 }
unexpected_cfgs = { check-cfg = ["cfg(baseline_gen_config)", "cfg(baseline_gen_profile)"], level = "warn" }
"#,
    );
    profile(&mut out, "dev", &workspace.dev);
    profile(&mut out, "release", &workspace.release);
    out
}
