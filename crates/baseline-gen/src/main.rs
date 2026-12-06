use std::fmt::Write as _;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use clap::Parser;

/// Writes a seeded, randomly shaped Cargo workspace that builds with baseline.
#[derive(Parser)]
struct Args {
    /// Seed for every random choice. The same seed writes the same workspace.
    #[arg(long, default_value_t = 0)]
    seed: u64,

    /// Number of workspace members.
    #[arg(long, default_value_t = 10)]
    crates: usize,

    /// Flake reference the workspace takes baseline from.
    #[arg(long, default_value = "github:ominit/baseline")]
    baseline: String,

    /// Directory to write the workspace to.
    out: PathBuf,
}

struct Rng(u64);

impl Rng {
    const fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    const fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }

    const fn one_in(&mut self, n: usize) -> bool {
        self.below(n) == 0
    }
}

struct Dep {
    target: usize,
    enabled_by: Option<usize>,
    default_features: bool,
    features: Vec<usize>,
}

struct Forward {
    feature: usize,
    dep: usize,
    dep_feature: usize,
}

struct Member {
    features: usize,
    defaults: Vec<usize>,
    implies: Vec<(usize, usize)>,
    deps: Vec<Dep>,
    forwards: Vec<Forward>,
}

fn generate(rng: &mut Rng, count: usize) -> Vec<Member> {
    let mut members: Vec<Member> = Vec::with_capacity(count);
    for index in 0..count {
        let features = rng.below(4);

        let mut targets = Vec::new();
        if index > 0 {
            for _ in 0..rng.below(index.min(4) + 1) {
                let target = rng.below(index);
                if !targets.contains(&target) {
                    targets.push(target);
                }
            }
        }

        let deps: Vec<Dep> = targets
            .into_iter()
            .map(|target| Dep {
                target,
                enabled_by: (features > 0 && rng.one_in(3)).then(|| rng.below(features)),
                default_features: !rng.one_in(4),
                features: (0..members[target].features)
                    .filter(|_| rng.one_in(2))
                    .collect(),
            })
            .collect();

        let mut forwards = Vec::new();
        if features > 0 {
            for (dep, Dep { target, .. }) in deps.iter().enumerate() {
                let dep_features = members[*target].features;
                if dep_features > 0 && rng.one_in(3) {
                    forwards.push(Forward {
                        feature: rng.below(features),
                        dep,
                        dep_feature: rng.below(dep_features),
                    });
                }
            }
        }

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
            forwards,
        });
    }
    members
}

fn name(index: usize) -> String {
    format!("crate-{index:04}")
}

fn quoted(items: impl IntoIterator<Item = String>) -> String {
    let items: Vec<String> = items
        .into_iter()
        .map(|item| format!("\"{item}\""))
        .collect();
    format!("[{}]", items.join(", "))
}

fn manifest(index: usize, member: &Member) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "[package]");
    let _ = writeln!(out, "edition.workspace = true");
    let _ = writeln!(out, "name = \"{}\"", name(index));
    let _ = writeln!(out, "publish.workspace = true");
    let _ = writeln!(out, "version.workspace = true");

    if member.features > 0 {
        let _ = writeln!(out, "\n[features]");
        let _ = writeln!(
            out,
            "default = {}",
            quoted(member.defaults.iter().map(|f| format!("f{f}")))
        );
        for feature in 0..member.features {
            let mut enables = Vec::new();
            for dep in &member.deps {
                if dep.enabled_by == Some(feature) {
                    enables.push(format!("dep:{}", name(dep.target)));
                }
            }
            for forward in &member.forwards {
                if forward.feature == feature {
                    let dep = &member.deps[forward.dep];
                    let optional = if dep.enabled_by.is_some() { "?" } else { "" };
                    enables.push(format!(
                        "{}{optional}/f{}",
                        name(dep.target),
                        forward.dep_feature
                    ));
                }
            }
            for (from, to) in &member.implies {
                if *from == feature {
                    enables.push(format!("f{to}"));
                }
            }
            let _ = writeln!(out, "f{feature} = {}", quoted(enables));
        }
    }

    if !member.deps.is_empty() {
        let _ = writeln!(out, "\n[dependencies]");
        let mut deps: Vec<&Dep> = member.deps.iter().collect();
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
    out
}

fn source(index: usize, member: &Member) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "pub fn value() -> u64 {{");
    let _ = writeln!(out, "    let mut value: u64 = {index};");
    let _ = writeln!(out, "    value = value.rotate_left(1);");
    for dep in &member.deps {
        let call = format!(
            "value = value.wrapping_add({}::value());",
            name(dep.target).replace('-', "_")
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
    out
}

fn root_manifest(count: usize) -> String {
    let members = quoted((0..count).map(|index| format!("crates/{}", name(index))));
    format!(
        "[workspace]\nmembers = {members}\nresolver = \"3\"\n\n[workspace.package]\nedition = \"2024\"\npublish = false\nversion = \"0.1.0\"\n"
    )
}

fn flake(baseline: &str) -> String {
    format!(
        r#"{{
  outputs = inputs:
    inputs.baseline.lib.mkFlake {{inherit inputs;}} {{
      systems = ["x86_64-linux"];
      imports = [
        {{
          baseline.rust.enable = true;
          perSystem = {{baseline, ...}}: {{
            packages = baseline.crates;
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

fn write(path: &Path, contents: &str) -> io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(path, contents)
}

fn main() -> io::Result<()> {
    let args = Args::parse();
    let members = generate(&mut Rng(args.seed), args.crates);

    write(&args.out.join("Cargo.toml"), &root_manifest(args.crates))?;
    write(
        &args.out.join("rust-toolchain.toml"),
        "[toolchain]\nchannel = \"stable\"\ncomponents = [\"clippy\", \"rustfmt\"]\nprofile = \"minimal\"\n",
    )?;
    write(&args.out.join("flake.nix"), &flake(&args.baseline))?;
    write(
        &args.out.join(".gitignore"),
        "target/\n/result\n/result-*\n",
    )?;
    for (index, member) in members.iter().enumerate() {
        let dir = args.out.join("crates").join(name(index));
        write(&dir.join("Cargo.toml"), &manifest(index, member))?;
        write(&dir.join("src/lib.rs"), &source(index, member))?;
    }
    Ok(())
}
