use std::fmt::Write as _;

use super::{bin_name, ident, name};
use crate::resolve::{Resolved, Side};
use crate::workspace::{Lib, Workspace};

const HELPERS: &str = r#"failed=
check() {
  actual=$("$1" || true)
  if [ "$actual" != "$2" ]; then
    echo "$1 printed '$actual', expected '$2'"
    failed=1
  fi
}
present() {
  if [ ! -e "$1" ]; then
    echo "$1 is missing"
    failed=1
  fi
}
absent() {
  if [ -e "$1" ]; then
    echo "$1 should not be built"
    failed=1
  fi
}
"#;

enum Output {
    Bin(String),
    Cdylib,
}

fn outputs(
    workspace: &Workspace,
    release: &Resolved,
    path: impl Fn(usize, &Output) -> String,
) -> String {
    let mut out = String::from(HELPERS);
    for (index, member) in workspace.members.iter().enumerate() {
        if member.lib == Lib::ProcMacro {
            continue;
        }
        let features = release.features((Side::Target, index));
        let report = format!(
            "{} {}",
            release.report(workspace, (Side::Target, index)),
            release.build_script_profile(workspace, index)
        );
        for (bin, spec) in member.bins.iter().enumerate() {
            let file = path(index, &Output::Bin(bin_name(index, bin)));
            if spec
                .required
                .iter()
                .all(|feature| features.contains(&format!("f{feature}")))
            {
                let _ = writeln!(out, "check {file} '{report}'");
            } else {
                let _ = writeln!(out, "absent {file}");
            }
        }
        if member.lib == Lib::Cdylib {
            let _ = writeln!(out, "present {}", path(index, &Output::Cdylib));
        }
    }
    out.push_str("if [ -n \"$failed\" ]; then\n  exit 1\nfi\n");
    out
}

fn indent(text: &str, by: usize) -> String {
    text.lines()
        .map(|line| {
            if line.is_empty() {
                String::new()
            } else {
                format!("{}{line}\n", " ".repeat(by))
            }
        })
        .collect::<Vec<_>>()
        .join("")
}

pub fn flake(workspace: &Workspace, release: &Resolved, baseline: &str) -> String {
    let cargo = outputs(workspace, release, |index, output| match output {
        Output::Bin(bin) => format!("\"$CARGO_TARGET_DIR/release/{bin}\""),
        Output::Cdylib => format!("\"$CARGO_TARGET_DIR/release/lib{}.so\"", ident(index)),
    });
    let packages = outputs(workspace, release, |index, output| match output {
        Output::Bin(bin) => format!("\"${{crates.\"{}\"}}/bin/{bin}\"", name(index)),
        Output::Cdylib => format!(
            "\"${{crates.\"{}\".lib}}/lib/lib{}.so\"",
            name(index),
            ident(index)
        ),
    });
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
          }}: let
            inherit (baseline) crates;
          in {{
            packages = crates;
            checks.cargo-test = pkgs.runCommand "cargo-test" {{nativeBuildInputs = [baseline.rust.toolchain];}} ''
              cp -r ${{./.}} workspace
              chmod -R +w workspace
              cd workspace
              export HOME="$TMPDIR" CARGO_TARGET_DIR="$TMPDIR/target"
              cargo test --workspace --offline
              cargo build --release --workspace --offline
{cargo}              touch "$out"
            '';
            checks.release-outputs = pkgs.runCommand "release-outputs" {{}} ''
{packages}              touch "$out"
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
"#,
        cargo = indent(&cargo, 14),
        packages = indent(&packages, 14),
    )
}
