use std::collections::BTreeSet;
use std::fmt::Write as _;

use crate::workspace::{Dep, Enable, EnvVar, Kind, Member};

pub fn name(index: usize) -> String {
    format!("crate-{index:04}")
}

fn ident(index: usize) -> String {
    name(index).replace('-', "_")
}

fn quoted(items: impl IntoIterator<Item = String>) -> String {
    let items: Vec<String> = items
        .into_iter()
        .map(|item| format!("\"{item}\""))
        .collect();
    format!("[{}]", items.join(", "))
}

fn deps_table(out: &mut String, header: &str, deps: &[Dep]) {
    if deps.is_empty() {
        return;
    }
    let _ = writeln!(out, "\n[{header}]");
    let mut deps: Vec<&Dep> = deps.iter().collect();
    deps.sort_by_key(|dep| dep.target);
    for dep in deps {
        let mut fields = Vec::new();
        if !dep.default_features {
            fields.push("default-features = false".to_owned());
        }
        if !dep.features.is_empty() {
            fields.push(format!(
                "features = {}",
                quoted(dep.features.iter().map(|f| format!("f{f}")))
            ));
        }
        if dep.enabled_by.is_some() {
            fields.push("optional = true".to_owned());
        }
        fields.push(format!("path = \"../{}\"", name(dep.target)));
        let _ = writeln!(out, "{} = {{ {} }}", name(dep.target), fields.join(", "));
    }
}

pub fn manifest(index: usize, member: &Member) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "[package]");
    let _ = writeln!(out, "edition.workspace = true");
    let _ = writeln!(out, "name = \"{}\"", name(index));
    let _ = writeln!(out, "publish.workspace = true");
    let _ = writeln!(out, "version.workspace = true");

    let table = member.feature_table();
    if !table.is_empty() {
        let _ = writeln!(out, "\n[features]");
        for (feature, enables) in table {
            let enables = enables.into_iter().map(|enable| match enable {
                Enable::Feature(name) => name,
                Enable::Dep(dep) => format!("dep:{}", name(member.deps[dep].target)),
                Enable::Forward { kind, dep, feature } => {
                    let dep = member.dep(kind, dep);
                    let weak = if kind == Kind::Normal && dep.enabled_by.is_some() {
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

    deps_table(&mut out, "dependencies", &member.deps);
    deps_table(&mut out, "dev-dependencies", &member.dev_deps);
    out
}

pub fn source(index: usize, member: &Member) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "pub fn value() -> u64 {{");
    let _ = writeln!(out, "    let mut value: u64 = {index};");
    let _ = writeln!(out, "    value = value.rotate_left(1);");
    for dep in &member.deps {
        let call = format!(
            "value = value.wrapping_add({}::value());",
            ident(dep.target)
        );
        match dep.enabled_by {
            Some(feature) => {
                let _ = writeln!(out, "    #[cfg(feature = \"f{feature}\")]");
                let _ = writeln!(out, "    {{");
                let _ = writeln!(out, "        {call}");
                let _ = writeln!(out, "    }}");
            }
            None => {
                let _ = writeln!(out, "    {call}");
            }
        }
    }
    for feature in 0..member.features {
        let _ = writeln!(out, "    #[cfg(feature = \"f{feature}\")]");
        let _ = writeln!(out, "    {{");
        let _ = writeln!(out, "        value = value.wrapping_add({});", feature + 1);
        let _ = writeln!(out, "    }}");
    }
    let _ = writeln!(out, "    value");
    let _ = writeln!(out, "}}");

    let _ = writeln!(out, "\npub fn features() -> Vec<&'static str> {{");
    let table = member.feature_table();
    if table.is_empty() {
        let _ = writeln!(out, "    Vec::new()");
    } else {
        let _ = writeln!(out, "    [");
        for (feature, _) in table {
            let _ = writeln!(
                out,
                "        (\"{feature}\", cfg!(feature = \"{feature}\")),"
            );
        }
        let _ = writeln!(out, "    ]");
        let _ = writeln!(out, "    .into_iter()");
        let _ = writeln!(
            out,
            "    .filter_map(|(name, enabled)| enabled.then_some(name))"
        );
        let _ = writeln!(out, "    .collect()");
    }
    let _ = writeln!(out, "}}");

    let _ = writeln!(out, "\n#[cfg(test)]\nmod tests;");
    out
}

fn expected(features: &BTreeSet<String>) -> String {
    format!("&{} as &[&str]", quoted(features.iter().cloned()))
}

pub fn tests(
    index: usize,
    features: &[BTreeSet<String>],
    linked: &[usize],
    env: &[EnvVar],
) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "#[test]");
    let _ = writeln!(out, "fn features_match_cargo() {{");
    let _ = writeln!(
        out,
        "    assert_eq!(super::features(), {});",
        expected(&features[index])
    );
    for &target in linked {
        let _ = writeln!(
            out,
            "    assert_eq!({}::features(), {});",
            ident(target),
            expected(&features[target])
        );
    }
    let _ = writeln!(out, "}}");

    if !env.is_empty() {
        let _ = writeln!(out, "\n#[test]");
        let _ = writeln!(out, "fn cargo_config_env_is_set() {{");
        for var in env {
            let _ = writeln!(
                out,
                "    assert_eq!(env!(\"{}\"), \"{}\");",
                var.name, var.value
            );
            let _ = writeln!(
                out,
                "    assert_eq!(std::env::var(\"{}\").as_deref(), Ok(\"{}\"));",
                var.name, var.value
            );
        }
        let _ = writeln!(out, "}}");
    }
    out
}

pub fn cargo_config(env: &[EnvVar]) -> String {
    let mut out = String::from("[env]\n");
    for var in env {
        if var.force {
            let _ = writeln!(
                out,
                "{} = {{ value = \"{}\", force = true }}",
                var.name, var.value
            );
        } else {
            let _ = writeln!(out, "{} = \"{}\"", var.name, var.value);
        }
    }
    out
}

pub fn root_manifest(count: usize) -> String {
    let members = quoted((0..count).map(|index| format!("crates/{}", name(index))));
    format!(
        "[workspace]\nmembers = {members}\nresolver = \"3\"\n\n[workspace.package]\nedition = \"2024\"\npublish = false\nversion = \"0.1.0\"\n"
    )
}

pub fn flake(baseline: &str) -> String {
    format!(
        r#"{{
  outputs = inputs:
    inputs.baseline.lib.mkFlake {{inherit inputs;}} {{
      systems = ["x86_64-linux"];
      imports = [
        {{
          baseline.rust.enable = true;
          perSystem = {{
            baseline,
            pkgs,
            ...
          }}: {{
            packages = baseline.crates;
            checks.cargo-test = pkgs.runCommand "cargo-test" {{nativeBuildInputs = [baseline.rust.toolchain];}} ''
              cp -r ${{./.}} workspace
              chmod -R +w workspace
              cd workspace
              HOME="$TMPDIR" CARGO_TARGET_DIR="$TMPDIR/target" cargo test --workspace --offline
              touch "$out"
            '';
          }};
        }}
      ];
    }};

  inputs = {{
    baseline.url = "{baseline}";
    nixpkgs.follows = "baseline/nixpkgs";
  }};
}}
"#
    )
}
