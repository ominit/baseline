use std::collections::BTreeSet;
use std::fmt::Write as _;

use super::{bin_name, ident};
use crate::resolve::{Resolved, Side};
use crate::workspace::{DepKind, EnvVar, Lib, Member, Workspace};

fn value(index: usize, member: &Member, members: &[Member]) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "fn value() -> u64 {{");
    let _ = writeln!(out, "    let mut value: u64 = {index};");
    let _ = writeln!(out, "    value = value.rotate_left(1);");
    for dep in &member.deps {
        let call = if members[dep.target].lib == Lib::ProcMacro {
            format!("{}::report!().len() as u64", ident(dep.target))
        } else {
            format!("{}::value()", ident(dep.target))
        };
        let mut cfgs = Vec::new();
        if let Some(cfg) = dep.platform.cfg() {
            cfgs.push(format!("#[{cfg}]"));
        }
        if let Some(feature) = dep.enabled_by {
            cfgs.push(format!("#[cfg(feature = \"f{feature}\")]"));
        }
        for cfg in cfgs {
            let _ = writeln!(out, "    {cfg}");
        }
        let _ = writeln!(out, "    {{");
        let _ = writeln!(out, "        value = value.wrapping_add({call});");
        let _ = writeln!(out, "    }}");
    }
    for feature in 0..member.features {
        let _ = writeln!(out, "    #[cfg(feature = \"f{feature}\")]");
        let _ = writeln!(out, "    {{");
        let _ = writeln!(out, "        value = value.wrapping_add({});", feature + 1);
        let _ = writeln!(out, "    }}");
    }
    let _ = writeln!(out, "    value");
    let _ = writeln!(out, "}}");
    out
}

fn report(member: &Member, name: &str) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "fn features() -> Vec<&'static str> {{");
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
    let build = if member.build_script {
        r#"concat!(include!(concat!(env!("OUT_DIR"), "/env.rs")), env!("BASELINE_GEN_BUILD"))"#
    } else {
        r#"option_env!("BASELINE_GEN_BUILD").unwrap_or("none")"#
    };
    let _ = write!(
        out,
        r#"
fn overflow_checks() -> bool {{
    let hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(|_| {{}}));
    let overflowed =
        std::panic::catch_unwind(|| std::hint::black_box(u8::MAX) + std::hint::black_box(1)).is_err();
    std::panic::set_hook(hook);
    overflowed
}}

{name} {{
    format!(
        "features={{}} debug_assertions={{}} overflow_checks={{}} config_cfg={{}} profile_cfg={{}} build={{}}",
        features().join(","),
        cfg!(debug_assertions),
        overflow_checks(),
        cfg!(baseline_gen_config),
        cfg!(baseline_gen_profile),
        {build},
    )
}}
"#
    );
    out
}

pub fn lib(index: usize, member: &Member, members: &[Member]) -> String {
    match member.lib {
        Lib::ProcMacro => format!(
            "use proc_macro::TokenStream;\n\n{}\n{}\n#[proc_macro]\npub fn report(_: TokenStream) -> TokenStream {{\n    let _ = std::hint::black_box(value());\n    format!(\"{{:?}}\", report_text()).parse().expect(\"a string literal\")\n}}\n",
            value(index, member, members),
            report(member, "fn report_text() -> String"),
        ),
        Lib::Rlib | Lib::Cdylib => format!(
            "pub {}\n{}\n#[cfg(test)]\nmod tests;\n",
            value(index, member, members),
            report(member, "pub fn report() -> String"),
        ),
    }
}

pub fn build_script(member: &Member, env: &[EnvVar]) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "fn main() {{");
    let _ = writeln!(
        out,
        "    let mut features: Vec<String> = std::env::vars()\n        .filter_map(|(key, _)| key.strip_prefix(\"CARGO_FEATURE_\").map(str::to_lowercase))\n        .collect();"
    );
    let _ = writeln!(out, "    features.sort();");
    let _ = writeln!(
        out,
        "    let var = |name: &str| std::env::var(name).unwrap_or_default();"
    );
    let _ = writeln!(
        out,
        "    let mut report = format!(\n        \"{{{{features={{}};profile={{}}\",\n        features.join(\",\"),\n        var(\"PROFILE\"),\n    );"
    );
    out.push_str("    let mut env = var(\"CARGO_PKG_NAME\");\n");
    for var in env {
        let name = &var.name;
        let _ = writeln!(
            out,
            r#"    println!("cargo::rerun-if-env-changed={name}");
    env.push_str(&format!(";{name}={{}}", var("{name}")));"#
        );
    }
    out.push_str(
        r#"    env.push(':');
    let out = std::path::PathBuf::from(std::env::var_os("OUT_DIR").unwrap());
    std::fs::write(out.join("env.rs"), format!("{env:?}")).unwrap();
    for dir in ["primary", "fallback"] {
        let path = out.join(dir);
        std::fs::create_dir_all(&path).unwrap();
        println!("cargo::rustc-link-search=native={}", path.display());
    }
    for lib in ["m", "c", "m"] {
        println!("cargo::rustc-link-lib={lib}");
    }
    for arg in ["--push-state", "--as-needed", "--pop-state"] {
        println!("cargo::rustc-link-arg=-Wl,{arg}");
    }
"#,
    );
    for dep in &member.build_deps {
        let _ = writeln!(
            out,
            "    report.push_str(&format!(\";{0}=({{}})\", {0}::report()));",
            ident(dep.target)
        );
    }
    let _ = writeln!(out, "    report.push('}}');");
    let _ = writeln!(
        out,
        "    println!(\n        \"cargo:rustc-env=BASELINE_GEN_PROFILE=debug={{}} opt_level={{}}\",\n        var(\"DEBUG\"),\n        var(\"OPT_LEVEL\"),\n    );"
    );
    let _ = writeln!(
        out,
        "    println!(\"cargo:rustc-env=BASELINE_GEN_BUILD={{report}}\");"
    );
    let _ = writeln!(out, "}}");
    out
}

pub fn bin(index: usize) -> String {
    format!(
        "fn main() {{\n    println!(\"{{}} {{}}\", {}::report(), option_env!(\"BASELINE_GEN_PROFILE\").unwrap_or(\"none\"));\n}}\n",
        ident(index)
    )
}

fn checks(out: &mut String, checks: &[(String, String, String)]) {
    let _ = writeln!(out, "    let checks: Vec<(&str, String, &str)> = vec![");
    for (label, actual, expected) in checks {
        let _ = writeln!(out, "        ({label:?}, {actual}, {expected:?}),");
    }
    let _ = writeln!(out, "    ];");
    let _ = writeln!(
        out,
        "    let wrong: Vec<_> = checks.iter().filter(|(_, actual, expected)| actual != expected).collect();"
    );
    let _ = writeln!(out, "    assert!(wrong.is_empty(), \"{{wrong:#?}}\");");
}

pub fn tests(workspace: &Workspace, resolved: &Resolved, index: usize) -> Option<String> {
    let member = &workspace.members[index];
    if member.lib == Lib::ProcMacro {
        return None;
    }
    let mut expected = vec![(
        "self".to_owned(),
        "super::report()".to_owned(),
        resolved.report(workspace, (Side::Target, index)),
    )];
    if member.build_script {
        expected.push((
            "build script profile".to_owned(),
            "env!(\"BASELINE_GEN_PROFILE\").to_owned()".to_owned(),
            resolved.build_script_profile(workspace, index),
        ));
    }
    let mut linked = BTreeSet::new();
    for edge in resolved.edges((Side::Target, index)) {
        if edge.kind != DepKind::Build {
            linked.insert(edge.unit);
        }
    }
    for (side, target) in linked {
        let call = match side {
            Side::Target => format!("{}::report()", ident(target)),
            Side::Host => format!("{}::report!().to_owned()", ident(target)),
        };
        expected.push((
            ident(target),
            call,
            resolved.report(workspace, (side, target)),
        ));
    }
    for var in &workspace.config.env {
        expected.push((
            format!("env!({})", var.name),
            format!("env!({:?}).to_owned()", var.name),
            var.value.clone(),
        ));
        expected.push((
            format!("std::env::var({})", var.name),
            format!("std::env::var({:?}).unwrap_or_default()", var.name),
            var.value.clone(),
        ));
    }
    let mut out = String::new();
    let _ = writeln!(out, "#[test]");
    let _ = writeln!(out, "fn matches_cargo() {{");
    checks(&mut out, &expected);
    let _ = writeln!(out, "}}");
    Some(out)
}

pub fn integration_test(workspace: &Workspace, resolved: &Resolved, index: usize) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "#[test]");
    let _ = writeln!(out, "fn matches_cargo() {{");
    checks(
        &mut out,
        &[(
            ident(index),
            format!("{}::report()", ident(index)),
            resolved.report(workspace, (Side::Target, index)),
        )],
    );
    for (bin, spec) in workspace.members[index].bins.iter().enumerate() {
        let name = bin_name(index, bin);
        let _ = writeln!(
            out,
            r#"    let exe = env!("CARGO_BIN_EXE_{name}");
    assert_eq!(std::env::var("CARGO_BIN_EXE_{name}").as_deref(), Ok(exe), "CARGO_BIN_EXE_{name}");
    let path = std::path::Path::new(exe);
    assert!(path.is_absolute() && path.ends_with("{name}"), "{{exe}}");"#
        );
        if resolved.bin_enabled(index, spec) {
            out.push_str("    assert!(path.is_file(), \"missing binary: {exe}\");\n");
        }
    }
    let _ = writeln!(out, "}}");
    out
}
